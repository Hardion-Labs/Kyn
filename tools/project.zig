//! Reading and creating Kyn projects.
//!
//! A *project* is a directory with a `kyn.build` file. That file already had a
//! real format — `kyn-build` parses it, and `examples/hybrid` uses it — but
//! nothing in the toolchain could find one, describe it, or create one. This
//! module is the missing piece: it locates the file by walking upwards, reads
//! the `project` name and the target names out of it, and writes a new project
//! whose files are valid for the existing format.
//!
//! The reader here is deliberately a *locator*, not a second parser. It
//! understands exactly the two declarations `kyn new` and `kyn verify` need (the
//! project name and the target names) and leaves everything else to
//! `kyn-build`, which remains the authority on what the format means and
//! reports unknown keys itself. Two independent parsers would eventually
//! disagree about the same file; one parser plus a narrow reader cannot.

const std = @import("std");

pub const Error = error{
    /// No `kyn.build` exists in this directory or any parent.
    NoBuildFile,
    /// A `kyn.build` exists but does not declare a `project` name.
    MissingProjectName,
    /// A `kyn.build` exists but declares no `target` block.
    NoTargets,
    /// The project name or a target name is not a quoted string.
    MalformedDeclaration,
} || std.mem.Allocator.Error;

pub const DEFAULT_BUILD_FILE = "kyn.build";

/// How far up the tree `find` is willing to walk. A bound matters: without one
/// a mistyped path climbs to `/` and then reports a very confusing result.
const max_parents = 64;

/// A located project: the absolute directory holding `kyn.build`, and the file.
pub const Located = struct {
    directory: []const u8,
    build_file: []const u8,
};

/// One `target "name" { ... }` block, as far as the tool needs to know it.
pub const Target = struct {
    name: []const u8,
};

pub const Project = struct {
    name: []const u8,
    targets: []const Target,

    pub fn targetNamed(self: Project, name: []const u8) ?Target {
        for (self.targets) |target| {
            if (std.mem.eql(u8, target.name, name)) return target;
        }
        return null;
    }
};

/// Walks upwards from `start` looking for `kyn.build`.
///
/// `start` is resolved against the current directory first, so a caller may
/// pass a relative path. The returned directory and build file are absolute, so
/// nothing downstream has to guess what they are relative to.
pub fn find(arena: std.mem.Allocator, io: std.Io, start: []const u8, explicit_file: ?[]const u8) !Located {
    // The filesystem errors are left in the set rather than folded into
    // `Error`: a caller must be able to tell "there is no project here" from
    // "the directory could not be read", because those need different replies.
    const cwd = try std.process.currentPathAlloc(io, arena);

    // An explicit `--file` wins and is never searched for: the user said exactly
    // which file they mean, so a missing one is their answer, not a reason to
    // keep climbing and find a different project.
    if (explicit_file) |file| {
        const absolute = try std.fs.path.resolve(arena, &.{ cwd, file });
        if (!fileExists(io, absolute)) return error.NoBuildFile;
        const directory = std.fs.path.dirname(absolute) orelse cwd;
        return .{ .directory = try arena.dupe(u8, directory), .build_file = absolute };
    }

    var directory = try std.fs.path.resolve(arena, &.{ cwd, start });
    var hops: usize = 0;
    while (hops <= max_parents) : (hops += 1) {
        const candidate = try std.fs.path.join(arena, &.{ directory, DEFAULT_BUILD_FILE });
        if (fileExists(io, candidate)) {
            return .{ .directory = directory, .build_file = candidate };
        }
        const parent = std.fs.path.dirname(directory) orelse break;
        if (std.mem.eql(u8, parent, directory)) break;
        directory = try arena.dupe(u8, parent);
    }
    return error.NoBuildFile;
}

fn fileExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Reads the project name and the target names out of `kyn.build` text.
///
/// This accepts anything `kyn-build` accepts, in the same shapes: the
/// declarations are recognised by their leading keyword, comments and blank
/// lines are skipped, and only quoted strings are treated as names.
pub fn parse(arena: std.mem.Allocator, text: []const u8) Error!Project {
    var name: ?[]const u8 = null;
    var targets: std.ArrayList(Target) = .empty;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = trimComment(raw);
        if (line.len == 0) continue;

        if (keyword(line, "project")) |rest| {
            name = quotedPrefix(rest) orelse return error.MalformedDeclaration;
            continue;
        }
        if (keyword(line, "target")) |rest| {
            const label = quotedPrefix(rest) orelse return error.MalformedDeclaration;
            try targets.append(arena, .{ .name = label });
            continue;
        }
    }

    const project_name = name orelse return error.MissingProjectName;
    if (targets.items.len == 0) return error.NoTargets;
    return .{ .name = project_name, .targets = try targets.toOwnedSlice(arena) };
}

/// Every Kyn source the build file lists, in declaration order.
///
/// Only `sources: [...]` counts: `c_sources` and `zig_sources` name other
/// languages, and passing them to a Kyn type-checker would be a category error.
/// A file with no `sources` key yields an empty list, which the caller reports
/// as its own problem rather than pretending the project compiles.
pub fn listSources(arena: std.mem.Allocator, text: []const u8) Error![]const []const u8 {
    var sources: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = trimComment(raw);
        if (line.len == 0) continue;
        // `sources` here is a *key*, followed by `:`, so the word-boundary
        // helper used for the `project`/`target` declarations does not apply:
        // it would require whitespace after the word. Matching `sources:`
        // exactly is also what keeps `c_sources` and `zig_sources` out.
        if (!std.mem.startsWith(u8, line, "sources:")) continue;
        try appendQuoted(arena, &sources, std.mem.trim(u8, line["sources:".len..], " \t"));
    }
    return sources.toOwnedSlice(arena);
}

/// Reads `["a", "b"]` with the same tolerance `kyn-build` has: stray spaces and
/// a trailing comma are fine, anything unquoted is not.
fn appendQuoted(arena: std.mem.Allocator, out: *std.ArrayList([]const u8), value: []const u8) Error!void {
    if (value.len < 2 or value[0] != '[' or value[value.len - 1] != ']') return error.MalformedDeclaration;
    const inner = value[1 .. value.len - 1];
    var index: usize = 0;
    while (index < inner.len) {
        const byte = inner[index];
        if (byte == ' ' or byte == '\t' or byte == ',') {
            index += 1;
            continue;
        }
        if (byte != '"') return error.MalformedDeclaration;
        const close = std.mem.indexOfScalarPos(u8, inner, index + 1, '"') orelse return error.MalformedDeclaration;
        try out.append(arena, inner[index + 1 .. close]);
        index = close + 1;
    }
}

/// `keyword` returns the trimmed remainder when `line` starts with `word`
/// followed by whitespace. It matches on a word boundary so that a future
/// `projects` key would not be read as `project`.
fn keyword(line: []const u8, word: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, word)) return null;
    if (line.len == word.len) return "";
    const next = line[word.len];
    if (next != ' ' and next != '\t') return null;
    return std.mem.trim(u8, line[word.len..], " \t");
}

/// The leading quoted string in `text`, or null when it does not start with one.
fn quotedPrefix(text: []const u8) ?[]const u8 {
    if (text.len == 0 or text[0] != '"') return null;
    const close = std.mem.indexOfScalarPos(u8, text, 1, '"') orelse return null;
    return text[1..close];
}

/// Strips a `#` comment, respecting quotes so a `#` inside a name is kept.
fn trimComment(line: []const u8) []const u8 {
    var in_string = false;
    for (line, 0..) |byte, index| {
        if (byte == '"') in_string = !in_string;
        if (byte == '#' and !in_string) return std.mem.trimEnd(u8, line[0..index], " \t\r");
    }
    return std.mem.trim(u8, line, " \t\r");
}

// ---------------------------------------------------------------------------
// Creating a project
// ---------------------------------------------------------------------------

/// What `kyn new` was asked to create.
/// A source language a generated project can use besides Kyn itself.
///
/// `kyn-build` already handles all three through the same `kyn.build` target
/// (`sources`, `c_sources`, `zig_sources`); `examples/hybrid` proves it. The
/// generator simply had no way to ask for the other two.
pub const Language = enum {
    c,
    zig,

    pub fn name(language: Language) []const u8 {
        return switch (language) {
            .c => "c",
            .zig => "zig",
        };
    }

    /// The directory each language's source lives in, matching the layout
    /// `examples/hybrid` established: C beside the Kyn sources, Zig under
    /// `zig/`.
    pub fn sourceDir(language: Language) []const u8 {
        return switch (language) {
            .c => "src",
            .zig => "zig",
        };
    }

    pub fn sourceFile(language: Language) []const u8 {
        return switch (language) {
            .c => "src/math.c",
            .zig => "zig/math.zig",
        };
    }

    pub fn sourceContents(language: Language) []const u8 {
        return switch (language) {
            // The same shape `examples/hybrid/src/math.c` uses: a plain
            // C function the Kyn side declares `extern` and calls.
            .c =>
            \\// Called from Kyn through the C ABI declared in src/main.kyn.
            \\int c_add(int a, int b) {
            \\    return a + b;
            \\}
            \\
            ,
            // Exported so the symbol is visible to the linker, the same
            // convention `examples/hybrid/zig/math.zig` follows.
            .zig =>
            \\// Exported to the C ABI so src/main.kyn can call it.
            \\export fn zig_mul(a: i32, b: i32) i32 {
            \\    return a * b;
            \\}
            \\
            ,
        };
    }
};

pub const NewOptions = struct {
    name: []const u8,
    /// Create the directory even when it already exists.
    force: bool = false,
    /// Overwrite files that are already there.
    overwrite: bool = false,
    /// Extra languages to scaffold next to Kyn. Empty by default, because a
    /// plain `kyn new` project should stay a single-language project unless
    /// the user asked for more.
    languages: []const Language = &.{},
};

pub const NewOutcome = struct {
    directory: []const u8,
    /// The files actually written, in the order they were created.
    written: []const []const u8,
    /// Files that already existed and were kept because `--overwrite` was off.
    kept: []const []const u8,
    build_file: []const u8,
    source_file: []const u8,
};

/// A name usable as a directory and as a target is a plain identifier: it may
/// contain letters, digits, `_` and `-`, and must not start with `-`.
///
/// Rejecting anything else keeps the generated `kyn.build` valid — a name with a
/// quote in it would produce a file the format cannot express — and stops a name
/// that looks like an option from being re-read as one.
pub fn validateName(name: []const u8) ?[]const u8 {
    if (name.len == 0) return "a project name cannot be empty";
    if (std.mem.startsWith(u8, name, "-") or std.mem.startsWith(u8, name, ".")) {
        return "a project name cannot start with '-' or '.'";
    }
    for (name) |byte| {
        const ok = std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-';
        if (!ok) return "a project name may only contain letters, digits, '_' and '-'";
    }
    return null;
}

/// The file contents `kyn new` writes. Kept here, next to the reader, so the
/// template and the parser cannot drift apart without a test noticing.
pub fn buildFileContents(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return buildFileContentsFor(arena, name, &.{});
}

/// The build file with the requested languages wired in.
///
/// The `c_sources` and `zig_sources` lines are emitted only when the
/// corresponding source is also written: a build file naming a file that does
/// not exist fails at build time, so the two must be produced together.
pub fn buildFileContentsFor(arena: std.mem.Allocator, name: []const u8, languages: []const Language) ![]const u8 {
    var extra: std.ArrayList(u8) = .empty;
    for (languages) |language| {
        const key = switch (language) {
            .c => "c_sources",
            .zig => "zig_sources",
        };
        try extra.appendSlice(arena, try std.fmt.allocPrint(arena, "    {s}: [\"{s}\"]\n", .{ key, language.sourceFile() }));
    }

    return std.fmt.allocPrint(arena,
        \\// Build file for the "{s}" project.
        \\
        \\project "{s}"
        \\
        \\target "{s}" {{
        \\    kind: "exe"
        \\    sources: ["src/main.kyn"]
        \\{s}    profile: "safe"
        \\}}
        \\
    , .{ name, name, name, extra.items });
}

pub fn sourceFileContents(arena: std.mem.Allocator) ![]const u8 {
    return sourceFileContentsFor(arena, &.{});
}

/// The Kyn entry point. It declares and calls the C and Zig helpers only when
/// those sources exist, so the generated project compiles as written in every
/// combination of languages.
pub fn sourceFileContentsFor(arena: std.mem.Allocator, languages: []const Language) ![]const u8 {
    var declarations: std.ArrayList(u8) = .empty;
    var calls: std.ArrayList(u8) = .empty;

    for (languages) |language| {
        switch (language) {
            .c => {
                try declarations.appendSlice(arena, "extern fn c_add(a: i32, b: i32) i32;\n");
                try calls.appendSlice(arena, "c_add(2, 3)");
            },
            .zig => {
                try declarations.appendSlice(arena, "extern fn zig_mul(a: i32, b: i32) i32;\n");
                try calls.appendSlice(arena, "zig_mul(4, 5)");
            },
        }
        for (languages, 0..) |item, index| {
            if (item == language and index + 1 < languages.len) {
                try calls.appendSlice(arena, " + ");
            }
        }
    }

    // No helper language: return 0, exactly as the plain template always has.
    if (calls.items.len == 0) {
        return std.fmt.allocPrint(arena,
            \\// The entry point `kyn run` builds and executes.
            \\extern fn puts(s: *const u8) i32;
            \\
            \\fn main() i32 {{
            \\    puts("Hello from Kyn!");
            \\    return 0;
            \\}}
            \\
        , .{});
    }

    return std.fmt.allocPrint(arena,
        \\// The entry point `kyn run` builds and executes.
        \\extern fn puts(s: *const u8) i32;
        \\{s}
        \\fn main() i32 {{
        \\    puts("Hello from Kyn!");
        \\    return {s};
        \\}}
        \\
    , .{ declarations.items, calls.items });
}

/// Creates the project tree. Every file is written explicitly, so a caller can
/// report exactly what happened and `--force` never silently overwrites work.
pub fn create(
    arena: std.mem.Allocator,
    io: std.Io,
    cwd: []const u8,
    options: NewOptions,
) !NewOutcome {
    const directory = try std.fs.path.resolve(arena, &.{ cwd, options.name });
    const build_file = try std.fs.path.join(arena, &.{ directory, DEFAULT_BUILD_FILE });
    const source_dir = try std.fs.path.join(arena, &.{ directory, "src" });
    const source_file = try std.fs.path.join(arena, &.{ source_dir, "main.kyn" });

    try std.Io.Dir.cwd().createDirPath(io, source_dir);

    var written: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList([]const u8) = .empty;

    var files: std.ArrayList(struct { path: []const u8, contents: []const u8 }) = .empty;
    try files.append(arena, .{
        .path = build_file,
        .contents = try buildFileContentsFor(arena, options.name, options.languages),
    });
    try files.append(arena, .{
        .path = source_file,
        .contents = try sourceFileContentsFor(arena, options.languages),
    });

    // Each extra language's source, and the directory it lives in. Writing the
    // file without creating its directory first would fail for `zig/`, which
    // has no sibling next to `src/`.
    for (options.languages) |language| {
        const target = try std.fs.path.join(arena, &.{ directory, language.sourceFile() });
        const parent = std.fs.path.dirname(target) orelse directory;
        try std.Io.Dir.cwd().createDirPath(io, parent);
        try files.append(arena, .{ .path = target, .contents = language.sourceContents() });
    }

    for (files.items) |file| {
        if (fileExists(io, file.path) and !options.overwrite) {
            try kept.append(arena, file.path);
            continue;
        }
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file.path, .data = file.contents }) catch |err| {
            return err;
        };
        try written.append(arena, file.path);
    }

    // `force` only affects the directory-creation decision, which
    // `createDirPath` already made non-destructive; the flag exists in the
    // public API so a caller can report having used it.
    _ = options.force;

    return .{
        .directory = directory,
        .written = try written.toOwnedSlice(arena),
        .kept = try kept.toOwnedSlice(arena),
        .build_file = build_file,
        .source_file = source_file,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const text_only = struct {
    fn buildFile() []const u8 {
        return
        \\// A comment line.
        \\project "hybrid"
        \\
        \\target "hybrid" {
        \\    kind: "exe"
        \\    sources: ["src/main.kyn"]
        \\}
        \\
        \\target "helper" {
        \\    kind: "staticlib"
        \\}
        \\
        ;
    }
};

test "reads the project name and every target" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try parse(arena, text_only.buildFile());

    try testing.expectEqualStrings("hybrid", project.name);
    try testing.expectEqual(@as(usize, 2), project.targets.len);
    try testing.expectEqualStrings("hybrid", project.targets[0].name);
    try testing.expectEqualStrings("helper", project.targets[1].name);
    try testing.expect(project.targetNamed("helper") != null);
    try testing.expect(project.targetNamed("absent") == null);
}

test "a comment after a name is not part of the name" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try parse(arena,
        \\project "app" # the visible name
        \\target "app" { # the binary
        \\}
    );
    try testing.expectEqualStrings("app", project.name);
    try testing.expectEqualStrings("app", project.targets[0].name);
}

test "a '#' inside a quoted name is kept" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const project = try parse(arena,
        \\project "a#b"
        \\target "a#b" {
        \\}
    );
    try testing.expectEqualStrings("a#b", project.name);
}

test "keys read as project or target keywords are matched on a word boundary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // `projects` and `targets` are not `project`/`target`, so this file declares
    // nothing and must be rejected rather than half-read.
    try testing.expectError(error.MissingProjectName, parse(arena,
        \\projects "nope"
        \\targets "nope" {
        \\}
    ));
}

test "a file with no project name, no targets or an unquoted name is refused" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectError(error.MissingProjectName, parse(arena,
        \\target "only" {
        \\}
    ));
    try testing.expectError(error.NoTargets, parse(arena,
        \\project "empty"
    ));
    try testing.expectError(error.MalformedDeclaration, parse(arena,
        \\project bare
        \\target "t" {
        \\}
    ));
}

test "the source list reads only Kyn sources, in order" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const sources = try listSources(arena,
        \\project "mixed"
        \\target "mixed" {
        \\    sources: ["src/main.kyn", "src/util.kyn"]
        \\    c_sources: ["src/math.c"]
        \\    zig_sources: ["zig/helper.zig"]
        \\}
    );
    try testing.expectEqual(@as(usize, 2), sources.len);
    try testing.expectEqualStrings("src/main.kyn", sources[0]);
    try testing.expectEqualStrings("src/util.kyn", sources[1]);

    // A trailing comma and padding are tolerated; an unquoted entry is not.
    const padded = try listSources(arena, "sources: [ \"a.kyn\" , ]");
    try testing.expectEqual(@as(usize, 1), padded.len);
    try testing.expectError(error.MalformedDeclaration, listSources(arena, "sources: [a.kyn]"));
    try testing.expectError(error.MalformedDeclaration, listSources(arena, "sources: a.kyn"));

    // A target with no `sources` key yields nothing rather than an error: the
    // caller decides what an empty list means.
    const none = try listSources(arena, "project \"p\"\ntarget \"p\" {\n}\n");
    try testing.expectEqual(@as(usize, 0), none.len);
}

test "the generated build file lists exactly one Kyn source" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `kyn verify` checks `kyn new` output on its first day, so the template
    // must name a source that the template also writes.
    const text = try buildFileContents(arena, "demo");
    const sources = try listSources(arena, text);
    try testing.expectEqual(@as(usize, 1), sources.len);
    try testing.expectEqualStrings("src/main.kyn", sources[0]);
}

test "names are validated as identifiers" {
    try testing.expect(validateName("hello") == null);
    try testing.expect(validateName("my_app-2") == null);
    try testing.expect(validateName("") != null);
    try testing.expect(validateName("-oops") != null);
    try testing.expect(validateName(".hidden") != null);
    try testing.expect(validateName("has space") != null);
    try testing.expect(validateName("quote\"d") != null);
}

test "the generated build file is readable by this module" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try buildFileContents(arena, "demo");

    const project = try parse(arena, text);
    try testing.expectEqualStrings("demo", project.name);
    try testing.expectEqualStrings("demo", project.targets[0].name);
    // The template must stay a single-target exe project; a template that grew
    // a second target would change what `kyn build` means for a new project.
    try testing.expectEqual(@as(usize, 1), project.targets.len);
}

test "creating a project writes both files and reports them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The directory's *absolute* path, asked of the directory itself.
    // `sub_path` is relative to `parent_dir` (`.zig-cache/tmp`), so resolving it
    // against the current directory put the whole project in the repository root
    // instead -- which is exactly what happened, and what left a directory
    // behind on every run.
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};

    const outcome = try create(arena, testing.io, root, .{ .name = "demo" });
    try testing.expectEqual(@as(usize, 2), outcome.written.len);
    try testing.expectEqual(@as(usize, 0), outcome.kept.len);

    // The files are where the outcome says, and they parse.
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, outcome.build_file, arena, .limited(4096));
    const project = try parse(arena, text);
    try testing.expectEqualStrings("demo", project.name);

    // A second run without `--overwrite` keeps what is there and says so.
    const again = try create(arena, testing.io, root, .{ .name = "demo" });
    try testing.expectEqual(@as(usize, 0), again.written.len);
    try testing.expectEqual(@as(usize, 2), again.kept.len);
}

test "a language adds one source line to the build file and nothing else" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The plain template must stay byte-for-byte what it was: adding an option
    // must not change the output of the command that existed before it.
    const plain = try buildFileContents(arena, "demo");
    try testing.expect(std.mem.indexOf(u8, plain, "c_sources") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "zig_sources") == null);

    const both = try buildFileContentsFor(arena, "demo", &.{ .c, .zig });
    try testing.expect(std.mem.indexOf(u8, both, "    c_sources: [\"src/math.c\"]\n") != null);
    try testing.expect(std.mem.indexOf(u8, both, "    zig_sources: [\"zig/math.zig\"]\n") != null);
    // The rest of the template is unchanged, and it still parses.
    const parsed = try parse(arena, both);
    try testing.expectEqualStrings("demo", parsed.name);
    try testing.expectEqual(@as(usize, 1), parsed.targets.len);
}

test "the generated Kyn source calls a helper only when its source exists" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No languages: the original template, returning 0.
    const plain = try sourceFileContents(arena);
    try testing.expect(std.mem.indexOf(u8, plain, "c_add") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "zig_mul") == null);
    try testing.expect(std.mem.indexOf(u8, plain, "return 0;") != null);

    // A declaration with no call, or a call with no declaration, would not
    // compile; both must appear together, and only for the chosen languages.
    const only_c = try sourceFileContentsFor(arena, &.{.c});
    try testing.expect(std.mem.indexOf(u8, only_c, "extern fn c_add") != null);
    try testing.expect(std.mem.indexOf(u8, only_c, "c_add(2, 3)") != null);
    try testing.expect(std.mem.indexOf(u8, only_c, "zig_mul") == null);
    try testing.expect(std.mem.indexOf(u8, only_c, "return 0;") == null);

    const both = try sourceFileContentsFor(arena, &.{ .c, .zig });
    try testing.expect(std.mem.indexOf(u8, both, "return c_add(2, 3) + zig_mul(4, 5);") != null);
}

test "each language's helper exports a function the Kyn side can call" {
    // `zig` needs `export fn` or the symbol is internal and the link fails;
    // `c` needs a plain non-static definition. The names must match what
    // `sourceFileContentsFor` declares.
    try testing.expect(std.mem.indexOf(u8, Language.c.sourceContents(), "int c_add(int a, int b)") != null);
    try testing.expect(std.mem.indexOf(u8, Language.zig.sourceContents(), "export fn zig_mul") != null);
    // And the paths must match the `kyn.build` lines the template emits.
    try testing.expectEqualStrings("src/math.c", Language.c.sourceFile());
    try testing.expectEqualStrings("zig/math.zig", Language.zig.sourceFile());
    try testing.expectEqualStrings("src", Language.c.sourceDir());
    try testing.expectEqualStrings("zig", Language.zig.sourceDir());
}

test "creating a project with languages writes every source and wires it in" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};

    const outcome = try create(arena, testing.io, root, .{ .name = "demo", .languages = &.{ .c, .zig } });
    // Four files: kyn.build, src/main.kyn, src/math.c, zig/math.zig.
    try testing.expectEqual(@as(usize, 4), outcome.written.len);

    // The Zig source lives in a directory the plain template never creates, so
    // its existence proves the directory was made before the file was written.
    // The path comes from the outcome: `create` puts the project in `root/name`,
    // and rebuilding the path by hand in the test is how the first version of
    // this test looked in the wrong directory.
    const zig_source = outcome.written[3];
    const zig_text = try std.Io.Dir.cwd().readFileAlloc(testing.io, zig_source, arena, .limited(4096));
    try testing.expect(std.mem.indexOf(u8, zig_text, "export fn zig_mul") != null);

    // A second run without --overwrite keeps all four.
    const again = try create(arena, testing.io, root, .{ .name = "demo", .languages = &.{ .c, .zig } });
    try testing.expectEqual(@as(usize, 0), again.written.len);
    try testing.expectEqual(@as(usize, 4), again.kept.len);
}

test "finding a project walks upwards and stops at the root" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The directory's *absolute* path, asked of the directory itself.
    // `sub_path` is relative to `parent_dir` (`.zig-cache/tmp`), so resolving it
    // against the current directory put the whole project in the repository root
    // instead -- which is exactly what happened, and what left a directory
    // behind on every run.
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    defer std.Io.Dir.cwd().deleteTree(testing.io, root) catch {};

    try testing.expectError(error.NoBuildFile, find(arena, testing.io, root, null));

    _ = try create(arena, testing.io, root, .{ .name = "nested" });
    const inner = try std.fs.path.join(arena, &.{ root, "nested", "src" });
    defer arena.free(inner);

    // From `nested/src`, the project is the parent directory: this is what makes
    // `kyn run` usable from anywhere inside a project.
    const located = try find(arena, testing.io, inner, null);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "nested" }), located.directory);

    // An explicit file is used as given and is not searched for.
    const explicit = try find(arena, testing.io, root, located.build_file);
    try testing.expectEqualStrings(located.build_file, explicit.build_file);
    try testing.expectError(error.NoBuildFile, find(arena, testing.io, root, "absent/kyn.build"));
}
