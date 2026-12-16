//! kyn-build: project orchestration for Kyn, C and Zig.
//!
//! The build file is intentionally small and declarative:
//!
//!   project "hello"
//!   target "hello" {
//!       kind: "exe"
//!       sources: ["src/main.kyn"]
//!       c_sources: ["src/helper.c"]
//!       zig_sources: ["zig/math.zig"]
//!       include_dirs: ["include"]
//!       libs: ["m"]
//!       profile: "safe"
//!   }
//!
//! Build incrementality is content based: a target is skipped only when the
//! SHA-256 of its configuration and every input file matches the stored stamp.

const std = @import("std");
const compiler_frontend = @import("kyn_compiler_frontend");
const source_mod = compiler_frontend.source;
const diagnostics_mod = compiler_frontend.diagnostics;
const lexer_mod = compiler_frontend.lexer;
const parser_mod = compiler_frontend.parser;
const cli = compiler_frontend.cli;

const version = "0.1.0-alpha.6";

const Kind = enum {
    exe,
    staticlib,
    sharedlib,

    fn parse(text: []const u8) ?Kind {
        if (std.mem.eql(u8, text, "exe")) return .exe;
        if (std.mem.eql(u8, text, "staticlib")) return .staticlib;
        if (std.mem.eql(u8, text, "sharedlib")) return .sharedlib;
        return null;
    }
};

const Target = struct {
    name: []const u8,
    kind: Kind = .exe,
    kyn_sources: std.ArrayList([]const u8) = .empty,
    c_sources: std.ArrayList([]const u8) = .empty,
    zig_sources: std.ArrayList([]const u8) = .empty,
    include_dirs: std.ArrayList([]const u8) = .empty,
    libs: std.ArrayList([]const u8) = .empty,
    lib_dirs: std.ArrayList([]const u8) = .empty,
    cflags: std.ArrayList([]const u8) = .empty,
    profile: ?[]const u8 = null,
    output: ?[]const u8 = null,
};

const Config = struct {
    project: []const u8 = "kyn-project",
    targets: std.ArrayList(*Target) = .empty,
};

const BuildError = error{
    InvalidConfig,
    MissingTarget,
    BuildFailed,
    OutOfMemory,
};

const ParseResult = union(enum) {
    options: Options,
    help,
    version,
    /// A usage failure, already rendered: it names the offending argument.
    failure: []const u8,
};

const Options = struct {
    file: []const u8 = "kyn.build",
    target: ?[]const u8 = null,
    profile: ?[]const u8 = null,
    kync: ?[]const u8 = null,
    cc: []const u8 = "clang",
    zig: []const u8 = "zig",
    clean: bool = false,
    force: bool = false,
    verbose: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout_file.interface;

    const parsed = parseArgs(arena, args) catch |err| {
        try out.print("kyn-build: {s}\n\n{s}", .{ @errorName(err), usage_text });
        try out.flush();
        return 2;
    } orelse {
        try out.writeAll(usage_text);
        try out.flush();
        return 0;
    };
    const opts: Options = switch (parsed) {
        .options => |value| value,
        .help => {
            try out.writeAll(usage_text);
            try out.flush();
            return 0;
        },
        .version => {
            try out.print("kyn-build {s}\n", .{version});
            try out.flush();
            return 0;
        },
        .failure => |message| {
            try out.print("kyn-build: {s}\n\n{s}", .{ message, usage_text });
            try out.flush();
            return 2;
        },
    };

    const cwd = try std.process.currentPathAlloc(io, arena);
    const config_dir = std.fs.path.dirname(opts.file) orelse ".";
    const project_dir = try std.fs.path.resolve(arena, &.{ cwd, config_dir });
    const config_path = try std.fs.path.resolve(arena, &.{ cwd, opts.file });

    if (opts.clean) {
        const build_dir = try std.fs.path.join(arena, &.{ project_dir, "build" });
        std.Io.Dir.cwd().deleteTree(io, build_dir) catch {};
    }

    const config_text = std.Io.Dir.cwd().readFileAlloc(io, config_path, arena, .limited(4 * 1024 * 1024)) catch |err| {
        std.debug.print("kyn-build: cannot read '{s}': {s}\n", .{ opts.file, @errorName(err) });
        return 2;
    };

    var config = Config{};
    parseConfig(arena, config_text, opts.file, &config) catch {
        return 2;
    };

    const kync = resolveKync(arena, io, opts.kync) catch "kync";
    const build_root = try std.fs.path.join(arena, &.{ project_dir, "build" });
    try std.Io.Dir.cwd().createDirPath(io, build_root);

    var built: usize = 0;
    for (config.targets.items) |target| {
        if (opts.target) |wanted| {
            if (!std.mem.eql(u8, wanted, target.name)) continue;
        }
        const profile_text = opts.profile orelse target.profile orelse "safe";
        const profile = parseProfile(profile_text) orelse {
            std.debug.print("kyn-build: invalid profile '{s}'\n", .{profile_text});
            return 2;
        };

        const ok = buildTarget(
            arena,
            io,
            project_dir,
            build_root,
            kync,
            opts,
            target,
            profile,
            out,
        ) catch |err| {
            std.debug.print("kyn-build: target '{s}' failed: {s}\n", .{ target.name, @errorName(err) });
            return 3;
        };
        if (!ok) return 3;
        built += 1;
    }

    if (built == 0) {
        std.debug.print("kyn-build: no target matched\n", .{});
        return 2;
    }
    try out.flush();
    return 0;
}

fn buildTarget(
    arena: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    build_root: []const u8,
    kync: []const u8,
    opts: Options,
    target: *Target,
    profile: Profile,
    out: *std.Io.Writer,
) !bool {
    const target_dir = try std.fs.path.join(arena, &.{ build_root, target.name });
    try std.Io.Dir.cwd().createDirPath(io, target_dir);

    const output = try outputPath(arena, project_dir, target_dir, target);
    const stamp_path = try std.fs.path.join(arena, &.{ target_dir, ".kyn-stamp" });

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update(target.name);
    hasher.update(@tagName(target.kind));
    hasher.update(@tagName(profile));
    for (target.kyn_sources.items) |source| {
        hasher.update(source);
        try hashFile(arena, io, &hasher, project_dir, source);
        var visited = std.StringHashMap(void).init(arena);
        const absolute = try std.fs.path.resolve(arena, &.{ project_dir, source });
        try hashKynImports(arena, io, &hasher, absolute, &visited, false);
    }
    for (target.c_sources.items) |source| {
        hasher.update(source);
        try hashFile(arena, io, &hasher, project_dir, source);
        // A header is an input too: editing one used to leave the previous
        // object in place and report "up to date", which is a stale binary
        // rather than a slow build. Resolved the way the C compiler resolves
        // it — quoted includes relative to the including file first, then the
        // target's include_dirs — so the digest follows the real dependency,
        // not a guess at it.
        var includes = std.StringHashMap(void).init(arena);
        try hashCIncludes(arena, io, &hasher, project_dir, try std.fs.path.resolve(arena, &.{ project_dir, source }), target.include_dirs.items, &includes);
    }
    for (target.zig_sources.items) |source| {
        hasher.update(source);
        try hashFile(arena, io, &hasher, project_dir, source);
    }
    for (target.cflags.items) |flag| hasher.update(flag);
    for (target.include_dirs.items) |dir| hasher.update(dir);
    for (target.libs.items) |lib| hasher.update(lib);
    for (target.lib_dirs.items) |dir| hasher.update(dir);
    try hashTool(arena, io, &hasher, kync);
    try hashTool(arena, io, &hasher, opts.cc);
    try hashTool(arena, io, &hasher, opts.zig);
    var digest: [32]u8 = undefined;
    hasher.final(&digest);
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    const stamp = try std.fmt.allocPrint(arena, "{s}\n", .{digest_hex});

    const cached = !opts.force and fileExists(io, stamp_path) and fileExists(io, output);
    if (cached) {
        const previous = std.Io.Dir.cwd().readFileAlloc(io, stamp_path, arena, .limited(256)) catch "";
        if (std.mem.eql(u8, previous, stamp)) {
            try out.print("  {s}: up to date\n", .{target.name});
            return true;
        }
    }

    try out.print("  {s}: building ({s})\n", .{ target.name, @tagName(profile) });
    try out.flush();

    var objects: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;

    for (target.kyn_sources.items) |source| {
        const object = try std.fmt.allocPrint(arena, "{s}/kyn-{d}.o", .{ target_dir, index });
        index += 1;
        const source_abs = try std.fs.path.join(arena, &.{ project_dir, source });
        const argv = &.{
            kync,        "emit-obj",     source_abs, "-o",    object,
            "--profile", profile.name(), "--cc",     opts.cc,
        };
        if (!(try run(arena, io, project_dir, argv, opts.verbose))) return false;
        try objects.append(arena, object);
    }

    for (target.c_sources.items) |source| {
        const object = try std.fmt.allocPrint(arena, "{s}/c-{d}.o", .{ target_dir, index });
        index += 1;
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ opts.cc, "-c", source, "-o", object });
        try argv.appendSlice(arena, profile.clangFlags());
        try argv.append(arena, "-fno-strict-aliasing");
        try argv.append(arena, "-fPIC");
        for (target.include_dirs.items) |dir| {
            try argv.append(arena, try std.fmt.allocPrint(arena, "-I{s}", .{dir}));
        }
        for (target.cflags.items) |flag| try argv.append(arena, flag);
        if (!(try run(arena, io, project_dir, argv.items, opts.verbose))) return false;
        try objects.append(arena, object);
    }

    for (target.zig_sources.items) |source| {
        const object = try std.fmt.allocPrint(arena, "{s}/zig-{d}.o", .{ target_dir, index });
        index += 1;
        const argv = &.{
            opts.zig,                                                   "build-obj", source,
            try std.fmt.allocPrint(arena, "-femit-bin={s}", .{object}), "-O",        profile.zigMode(),
            "-fPIC",
        };
        if (!(try run(arena, io, project_dir, argv, opts.verbose))) return false;
        try objects.append(arena, object);
    }

    if (objects.items.len == 0) {
        std.debug.print("kyn-build: target '{s}' has no sources\n", .{target.name});
        return false;
    }

    switch (target.kind) {
        .exe, .sharedlib => {
            var argv: std.ArrayList([]const u8) = .empty;
            if (target.zig_sources.items.len > 0) {
                try argv.append(arena, opts.zig);
                try argv.append(arena, "cc");
            } else {
                try argv.append(arena, opts.cc);
            }
            if (target.kind == .sharedlib) try argv.append(arena, "-shared");
            try argv.appendSlice(arena, objects.items);
            try argv.appendSlice(arena, &.{ "-o", output });
            try argv.append(arena, "-fno-strict-aliasing");
            for (target.lib_dirs.items) |dir| {
                try argv.append(arena, try std.fmt.allocPrint(arena, "-L{s}", .{dir}));
            }
            for (target.libs.items) |lib| {
                try argv.append(arena, try std.fmt.allocPrint(arena, "-l{s}", .{lib}));
            }
            if (!(try run(arena, io, project_dir, argv.items, opts.verbose))) return false;
        },
        .staticlib => {
            var argv: std.ArrayList([]const u8) = .empty;
            try argv.append(arena, "ar");
            try argv.append(arena, "rcs");
            try argv.append(arena, output);
            try argv.appendSlice(arena, objects.items);
            if (!(try run(arena, io, project_dir, argv.items, opts.verbose))) return false;
        },
    }

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stamp_path, .data = stamp }) catch |err| {
        std.debug.print("kyn-build: cannot write stamp: {s}\n", .{@errorName(err)});
        return false;
    };
    try out.print("  {s}: {s}\n", .{ target.name, output });
    return true;
}

const Profile = enum {
    debug,
    safe,
    release,
    fast,

    fn name(self: Profile) []const u8 {
        return @tagName(self);
    }

    fn clangFlags(self: Profile) []const []const u8 {
        return switch (self) {
            .debug => &.{ "-O0", "-g" },
            .safe => &.{"-O2"},
            .release => &.{"-O3"},
            .fast => &.{"-O3"},
        };
    }

    fn zigMode(self: Profile) []const u8 {
        return switch (self) {
            .debug => "Debug",
            .safe => "ReleaseSafe",
            .release, .fast => "ReleaseFast",
        };
    }
};

fn parseProfile(text: []const u8) ?Profile {
    if (std.mem.eql(u8, text, "debug")) return .debug;
    if (std.mem.eql(u8, text, "safe")) return .safe;
    if (std.mem.eql(u8, text, "release")) return .release;
    if (std.mem.eql(u8, text, "fast")) return .fast;
    return null;
}

fn outputPath(
    arena: std.mem.Allocator,
    project_dir: []const u8,
    target_dir: []const u8,
    target: *Target,
) ![]const u8 {
    if (target.output) |output| {
        return std.fs.path.resolve(arena, &.{ project_dir, output });
    }
    return switch (target.kind) {
        .exe => std.fs.path.join(arena, &.{ target_dir, target.name }),
        .staticlib => std.fmt.allocPrint(arena, "{s}/lib{s}.a", .{ target_dir, target.name }),
        .sharedlib => std.fmt.allocPrint(arena, "{s}/lib{s}.so", .{ target_dir, target.name }),
    };
}

/// Hashes a tool so that replacing its binary invalidates the cache. A bare
/// name (found through PATH) has no file to read here, so its name is the best
/// identity available and is recorded as such.
fn hashTool(
    arena: std.mem.Allocator,
    io: std.Io,
    hasher: *std.crypto.hash.sha2.Sha256,
    tool: []const u8,
) !void {
    hasher.update("Tool\x00");
    hasher.update(tool);
    if (std.fs.path.dirname(tool) == null) return;
    const data = std.Io.Dir.cwd().readFileAlloc(io, tool, arena, .limited(256 * 1024 * 1024)) catch |err| {
        std.debug.print("kyn-build: cannot read tool '{s}': {s}\n", .{ tool, @errorName(err) });
        return error.FileNotFound;
    };
    hasher.update(data);
}

fn hashFile(
    arena: std.mem.Allocator,
    io: std.Io,
    hasher: *std.crypto.hash.sha2.Sha256,
    base: []const u8,
    relative: []const u8,
) !void {
    const path = try std.fs.path.resolve(arena, &.{ base, relative });
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |err| {
        std.debug.print("kyn-build: cannot read '{s}': {s}\n", .{ path, @errorName(err) });
        return error.FileNotFound;
    };
    hasher.update(data);
}

fn hashKynImports(
    arena: std.mem.Allocator,
    io: std.Io,
    hasher: *std.crypto.hash.sha2.Sha256,
    path: []const u8,
    visited: *std.StringHashMap(void),
    hash_self: bool,
) !void {
    if (visited.contains(path)) return;
    try visited.put(path, {});
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |err| {
        std.debug.print("kyn-build: cannot read Kyn source '{s}': {s}\n", .{ path, @errorName(err) });
        return error.FileNotFound;
    };
    if (hash_self) {
        hasher.update(path);
        hasher.update(text);
    }
    const src = try source_mod.Source.init(arena, path, text);
    const reporter = try arena.create(diagnostics_mod.Reporter);
    reporter.* = diagnostics_mod.Reporter.init(arena, &src);
    var lex = lexer_mod.Lexer.init(arena, &src, reporter);
    const tokens = try lex.tokenize();
    var parser = parser_mod.Parser.init(arena, tokens, reporter);
    const program = try parser.parse();
    // The real kync invocation remains responsible for reporting source errors.
    // Continue with imports recovered by the parser so diagnostics are not masked.
    const dir = std.fs.path.dirname(path) orelse ".";
    for (program.imports) |imp| {
        const imported = try std.fs.path.resolve(arena, &.{ dir, imp.path });
        hasher.update("KynImport\x00");
        hasher.update(imported);
        try hashKynImports(arena, io, hasher, imported, visited, true);
    }
}

/// Reads `#include` directives out of a C source or header and hashes every
/// header reachable from it, transitively. Only the `"..."` form is followed:
/// an angle-bracket include names a system header, which belongs to the
/// toolchain rather than to the project.
fn hashCIncludes(
    arena: std.mem.Allocator,
    io: std.Io,
    hasher: *std.crypto.hash.sha2.Sha256,
    project_dir: []const u8,
    path: []const u8,
    search_dirs: []const []const u8,
    visited: *std.StringHashMap(void),
) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |err| {
        // A missing header is the compiler's diagnostic to report, not ours: a
        // build that would fail anyway must not fail earlier and differently.
        std.debug.print("kyn-build: cannot read C include '{s}': {s}\n", .{ path, @errorName(err) });
        return error.FileNotFound;
    };
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const include = parseQuotedInclude(line) orelse continue;
        const resolved = try resolveInclude(arena, io, project_dir, path, include, search_dirs);
        if (visited.contains(resolved)) continue;
        try visited.put(resolved, {});
        if (!fileExists(io, resolved)) {
            // A missing include is the compiler's diagnostic to report. It may sit
            // in a branch the preprocessor never takes (`#if 0`), so the build must
            // not fail here. The miss is recorded in the digest instead.
            hasher.update("CMissingInclude\x00");
            hasher.update(include);
            continue;
        }
        hasher.update("CInclude\x00");
        hasher.update(resolved);
        try hashFile(arena, io, hasher, ".", resolved);
        try hashCIncludes(arena, io, hasher, project_dir, resolved, search_dirs, visited);
    }
}

/// Extracts the header name from a `#include "..."` line, or null for any other
/// line. Leading whitespace and `#  include` are both accepted, as the
/// preprocessor accepts them.
fn parseQuotedInclude(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trimStart(u8, line, " \t");
    if (trimmed.len == 0 or trimmed[0] != '#') return null;
    const rest = std.mem.trimStart(u8, trimmed[1..], " \t");
    if (!std.mem.startsWith(u8, rest, "include")) return null;
    const after = std.mem.trimStart(u8, rest["include".len..], " \t");
    if (after.len < 2 or after[0] != '"') return null;
    const end = std.mem.indexOfScalar(u8, after[1..], '"') orelse return null;
    if (end == 0) return null;
    return after[1 .. 1 + end];
}

/// The first existing candidate among the including file's own directory and
/// the target's `include_dirs`, matching the compiler's search order.
fn resolveInclude(
    arena: std.mem.Allocator,
    io: std.Io,
    project_dir: []const u8,
    including_path: []const u8,
    include: []const u8,
    search_dirs: []const []const u8,
) ![]const u8 {
    const including_dir = std.fs.path.dirname(including_path) orelse project_dir;
    const first = try std.fs.path.resolve(arena, &.{ including_dir, include });
    if (fileExists(io, first)) return first;
    for (search_dirs) |dir| {
        const candidate = try std.fs.path.resolve(arena, &.{ project_dir, dir, include });
        if (fileExists(io, candidate)) return candidate;
    }
    return first;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn run(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    argv: []const []const u8,
    verbose: bool,
) !bool {
    if (verbose) {
        std.debug.print("  $", .{});
        for (argv) |arg| std.debug.print(" {s}", .{arg});
        std.debug.print("\n", .{});
    }
    const result = std.process.run(arena, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
    }) catch |err| {
        std.debug.print("kyn-build: cannot execute '{s}': {s}\n", .{ argv[0], @errorName(err) });
        return false;
    };
    if (result.stdout.len > 0 and verbose) std.debug.print("{s}", .{result.stdout});
    if (result.stderr.len > 0) std.debug.print("{s}", .{result.stderr});
    return switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn resolveKync(arena: std.mem.Allocator, io: std.Io, explicit: ?[]const u8) ![]const u8 {
    if (explicit) |path| return path;
    const exe = std.process.executablePathAlloc(io, arena) catch return "kync";
    const dir = std.fs.path.dirname(exe) orelse return "kync";
    const candidate = try std.fs.path.join(arena, &.{ dir, "kync" });
    if (fileExists(io, candidate)) return candidate;
    return "kync";
}

// ---------------------------------------------------------------------------
// Build file parser
// ---------------------------------------------------------------------------

fn parseConfig(arena: std.mem.Allocator, text: []const u8, path: []const u8, config: *Config) BuildError!void {
    var current: ?*Target = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var line_number: usize = 0;
    while (lines.next()) |raw_line| {
        line_number += 1;
        const line = trimComment(raw_line);
        if (line.len == 0) continue;

        if (std.mem.startsWith(u8, line, "project")) {
            const rest = std.mem.trim(u8, line["project".len..], " \t");
            config.project = unquote(rest) orelse {
                configError(path, line_number, "expected a quoted project name", .{});
                return error.InvalidConfig;
            };
            continue;
        }

        if (std.mem.startsWith(u8, line, "target")) {
            if (current != null) {
                configError(path, line_number, "nested target blocks are not allowed", .{});
                return error.InvalidConfig;
            }
            const rest = std.mem.trim(u8, line["target".len..], " \t");
            const brace = std.mem.indexOfScalar(u8, rest, '{') orelse {
                configError(path, line_number, "expected {{ after target name", .{});
                return error.InvalidConfig;
            };
            const name_text = std.mem.trim(u8, rest[0..brace], " \t");
            const name = unquote(name_text) orelse {
                configError(path, line_number, "expected a quoted target name", .{});
                return error.InvalidConfig;
            };
            const target = try arena.create(Target);
            target.* = .{ .name = name };
            try config.targets.append(arena, target);
            current = target;
            continue;
        }

        if (std.mem.eql(u8, line, "}")) {
            if (current == null) {
                configError(path, line_number, "unexpected }}.", .{});
                return error.InvalidConfig;
            }
            current = null;
            continue;
        }

        const target = current orelse {
            configError(path, line_number, "expected 'project' or 'target'", .{});
            return error.InvalidConfig;
        };

        const separator = std.mem.indexOfAny(u8, line, ":=") orelse {
            configError(path, line_number, "expected 'key: value'", .{});
            return error.InvalidConfig;
        };
        const key = std.mem.trim(u8, line[0..separator], " \t");
        const value = std.mem.trim(u8, line[separator + 1 ..], " \t");

        if (std.mem.eql(u8, key, "kind")) {
            const text_value = unquote(value) orelse value;
            target.kind = Kind.parse(text_value) orelse {
                configError(path, line_number, "unknown target kind '{s}'", .{text_value});
                return error.InvalidConfig;
            };
        } else if (std.mem.eql(u8, key, "sources")) {
            target.kyn_sources = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "c_sources")) {
            target.c_sources = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "zig_sources")) {
            target.zig_sources = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "include_dirs")) {
            target.include_dirs = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "libs")) {
            target.libs = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "lib_dirs")) {
            target.lib_dirs = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "cflags")) {
            target.cflags = try parseList(arena, value, path, line_number);
        } else if (std.mem.eql(u8, key, "profile")) {
            target.profile = unquote(value) orelse value;
        } else if (std.mem.eql(u8, key, "output")) {
            target.output = unquote(value) orelse value;
        } else {
            configError(path, line_number, "unknown key '{s}'", .{key});
            return error.InvalidConfig;
        }
    }

    if (current != null) {
        configError(path, line_number, "unterminated target block", .{});
        return error.InvalidConfig;
    }
    if (config.targets.items.len == 0) {
        configError(path, 0, "no targets defined", .{});
        return error.InvalidConfig;
    }
}

fn parseList(
    arena: std.mem.Allocator,
    value: []const u8,
    path: []const u8,
    line: usize,
) BuildError!std.ArrayList([]const u8) {
    var result: std.ArrayList([]const u8) = .empty;
    const trimmed = std.mem.trim(u8, value, " \t");
    if (!std.mem.startsWith(u8, trimmed, "[") or !std.mem.endsWith(u8, trimmed, "]")) {
        configError(path, line, "expected an array of quoted strings", .{});
        return error.InvalidConfig;
    }
    const inner = trimmed[1 .. trimmed.len - 1];
    var index: usize = 0;
    while (index < inner.len) {
        while (index < inner.len and (inner[index] == ' ' or inner[index] == '\t' or inner[index] == ',')) index += 1;
        if (index >= inner.len) break;
        if (inner[index] != '"') {
            configError(path, line, "expected a quoted string in array", .{});
            return error.InvalidConfig;
        }
        index += 1;
        const start = index;
        while (index < inner.len and inner[index] != '"') index += 1;
        if (index >= inner.len) {
            configError(path, line, "unterminated string in array", .{});
            return error.InvalidConfig;
        }
        try result.append(arena, try arena.dupe(u8, inner[start..index]));
        index += 1;
    }
    return result;
}

fn unquote(text: []const u8) ?[]const u8 {
    if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') return text[1 .. text.len - 1];
    return null;
}

fn trimComment(line: []const u8) []const u8 {
    var in_string = false;
    var index: usize = 0;
    while (index < line.len) : (index += 1) {
        if (line[index] == '"') in_string = !in_string;
        if (!in_string and line[index] == '/' and index + 1 < line.len and line[index + 1] == '/') {
            return std.mem.trim(u8, line[0..index], " \t\r");
        }
    }
    return std.mem.trim(u8, line, " \t\r");
}

fn configError(path: []const u8, line: usize, comptime format: []const u8, args: anytype) void {
    std.debug.print("kyn-build: {s}:{d}: error: ", .{ path, line });
    std.debug.print(format, args);
    std.debug.print("\n", .{});
}

// ---------------------------------------------------------------------------
// CLI
// ---------------------------------------------------------------------------

const usage_text =
    \\kyn-build — build Kyn, C and Zig projects
    \\
    \\Usage:
    \\  kyn-build [options]
    \\
    \\Options:
    \\  --file <path>      Build file (default: kyn.build)
    \\  --target <name>    Build only one target
    \\  --profile <name>   debug | safe | release | fast
    \\  --kync <path>      Kyn compiler to use
    \\  --cc <path>        C compiler (default: clang)
    \\  --zig <path>       Zig compiler (default: zig)
    \\  --clean            Remove the build directory first
    \\  --force            Rebuild even when the stamp matches
    \\  --verbose          Print each tool invocation
    \\  -h, --help         Show this help
    \\  --version          Show version
    \\
;

/// Which option a `cli.Spec.id` refers to.
const Opt = enum(u16) {
    file,
    target,
    profile,
    kync,
    cc,
    zig,
    clean,
    force,
    verbose,
    help,
    version,
};

const option_specs = [_]cli.Spec{
    .{ .long = "file", .arity = .value, .id = @backingInt(Opt.file) },
    .{ .long = "target", .arity = .value, .id = @backingInt(Opt.target) },
    .{ .long = "profile", .arity = .value, .id = @backingInt(Opt.profile) },
    .{ .long = "kync", .arity = .value, .id = @backingInt(Opt.kync) },
    .{ .long = "cc", .arity = .value, .id = @backingInt(Opt.cc) },
    .{ .long = "zig", .arity = .value, .id = @backingInt(Opt.zig) },
    .{ .long = "clean", .arity = .flag, .id = @backingInt(Opt.clean) },
    .{ .long = "force", .arity = .flag, .id = @backingInt(Opt.force) },
    .{ .long = "verbose", .arity = .flag, .id = @backingInt(Opt.verbose) },
    .{ .short = "h", .long = "help", .arity = .flag, .id = @backingInt(Opt.help) },
    .{ .long = "version", .arity = .flag, .id = @backingInt(Opt.version) },
};

fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) !?ParseResult {
    const parsed = switch (try cli.parseWith(arena, args, &option_specs, .reject)) {
        .parsed => |p| p,
        .failure => |failure| {
            var message: [256]u8 = undefined;
            return .{ .failure = try arena.dupe(u8, failure.message(&message)) };
        },
    };

    if (parsed.has(@backingInt(Opt.help))) return .{ .help = {} };
    if (parsed.has(@backingInt(Opt.version))) return .{ .version = {} };

    var options: Options = .{};
    if (parsed.value(@backingInt(Opt.file))) |value| options.file = value;
    if (parsed.value(@backingInt(Opt.target))) |value| options.target = value;
    if (parsed.value(@backingInt(Opt.profile))) |value| options.profile = value;
    if (parsed.value(@backingInt(Opt.kync))) |value| options.kync = value;
    if (parsed.value(@backingInt(Opt.cc))) |value| options.cc = value;
    if (parsed.value(@backingInt(Opt.zig))) |value| options.zig = value;
    options.clean = parsed.has(@backingInt(Opt.clean));
    options.force = parsed.has(@backingInt(Opt.force));
    options.verbose = parsed.has(@backingInt(Opt.verbose));

    if (parsed.positionals.len > 0) {
        var message: [256]u8 = undefined;
        return .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unexpected argument '{s}'; use --file <path> to name the build file", .{parsed.positionals[0]}) catch "unexpected argument") };
    }
    return .{ .options = options };
}
