//! `kync` command line interface.

const std = @import("std");
const source = @import("source.zig");
const diagnostics = @import("diagnostics.zig");
const driver = @import("driver.zig");
const target_mod = @import("target.zig");
const ast = @import("ast.zig");
const cli = @import("cli.zig");

const version = "0.1.0-alpha.6";

const Command = enum {
    check,
    emit_llvm,
    emit_obj,
    build,
    run,
};

const ParseResult = union(enum) {
    options: Options,
    help,
    version,
    /// A usage failure, already rendered for the user: the message names the
    /// offending argument, which is what a raw `@errorName` could not do.
    failure: []const u8,
};

const usage_text =
    \\Kyn compiler
    \\
    \\Usage:
    \\  kync <command> [options] <file.kyn>
    \\
    \\Commands:
    \\  check       Parse and type-check only
    \\  emit-llvm   Emit textual LLVM IR
    \\  emit-obj    Emit a native object file
    \\  build       Build a native executable (default)
    \\  run         Build and execute a native executable
    \\
    \\Options:
    \\  -o <path>          Output path
    \\  --profile <name>   debug | safe | release | fast (default: safe)
    \\  --cc <path>        C compiler used to assemble the module (default: clang)
    \\  --target <triple>  Code-generation target, e.g. x86_64-linux-gnu (default: native).
    \\                     Only confirmed 64-bit little-endian targets are accepted.
    \\                     Only x86_64 Linux lowers aggregate C ABI boundaries.
    \\  --keep-ir          Keep the generated .ll file
    \\  --entry <symbol>   Entry symbol of a freestanding executable (default: _start)
    \\  --link-script <f>  Linker script for an executable, passed to the linker with -T
    \\  --lib <input>      Extra link input: object, archive or -l/-L flag; repeatable
    \\  --linker <path>    Linker driver for build/run (default: the --cc value)
    \\  --                 Pass the remaining arguments to the program (run)
    \\  -h, --help         Show this help
    \\  --version          Show compiler version
    \\
;

const Options = struct {
    command: Command = .build,
    file: ?[]const u8 = null,
    output: ?[]const u8 = null,
    profile: driver.Profile = .safe,
    cc: []const u8 = "clang",
    target: ?[]const u8 = null,
    keep_ir: bool = false,
    /// Entry symbol of a freestanding executable (default `_start`).
    entry: ?[]const u8 = null,
    /// Linker script passed to the linker with `-T`.
    link_script: ?[]const u8 = null,
    /// Extra link inputs in argv order: object files, archives, or `-l`/`-L`
    /// flags, passed verbatim to the linker after the module's own object.
    libs: []const []const u8 = &.{},
    /// Linker driver for `build`/`run`; defaults to `cc`.
    linker: ?[]const u8 = null,
    program_args: []const []const u8 = &.{},
};

/// Writes one line of diagnostics to stderr. Used for option errors, which
/// are reported before any compilation starts.
fn writeError(io: std.Io, message: []const u8) !void {
    var buffer: [512]u8 = undefined;
    var writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
    try writer.interface.writeAll(message);
    try writer.interface.flush();
}

/// True when the emitted module defines a function called `name`. The emitter
/// writes one `define` line per function body, so a line that starts with
/// `define` and names `@name(` is that definition; declarations do not count.
fn definesFunction(ll: []const u8, name: []const u8) bool {
    var lines = std.mem.splitScalar(u8, ll, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "define ")) continue;
        var needle_buffer: [256]u8 = undefined;
        const needle = std.fmt.bufPrint(&needle_buffer, "@{s}(", .{name}) catch return false;
        if (std.mem.indexOf(u8, line, needle) != null) return true;
    }
    return false;
}

/// True when `text` is a C-style identifier: the form a linker accepts as a
/// symbol name, so it can never be mistaken for an option or a path.
fn isSymbolName(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text, 0..) |byte, index| {
        const alpha = (byte >= 'a' and byte <= 'z') or (byte >= 'A' and byte <= 'Z') or byte == '_';
        const digit = byte >= '0' and byte <= '9';
        if (index == 0 and !alpha) return false;
        if (!alpha and !digit) return false;
    }
    return true;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [4096]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    // Errors and usage failures go to stderr so `kync ... > file` and pipes stay clean.
    var stderr_buffer: [4096]u8 = undefined;
    var stderr: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const errout = &stderr.interface;

    const parsed = parseArgs(arena, args) catch |err| {
        try errout.print("kyn: {s}\n\n{s}", .{ @errorName(err), usage_text });
        try errout.flush();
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
            try out.print("kync {s}\n", .{version});
            try out.flush();
            return 0;
        },
        .failure => |message| {
            // The message names the offending argument; the usage text follows so
            // the user can see what was expected without a second invocation.
            try errout.print("kyn: {s}\n\n{s}", .{ message, usage_text });
            try errout.flush();
            return 2;
        },
    };
    if (opts.file == null) {
        try errout.print("kyn: no source file given\n\n{s}", .{usage_text});
        try errout.flush();
        return 2;
    }

    // Resolve the target once, so an unusable triple is a clean CLI error
    // rather than a confusing failure from the external assembler. The target
    // matrix decides whether the compiler's layout model represents the triple:
    // a target outside it, or one marked unsupported, is refused here with the
    // reason instead of being lowered with the host's assumptions.
    const target = blk: {
        const resolved: target_mod.Target = if (opts.target) |text| (target_mod.parse(arena, text) catch |err| {
            var err_buffer: [512]u8 = undefined;
            var err_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
            switch (err) {
                error.InvalidTarget => try err_writer.interface.print("kyn: unknown target '{s}'; expected a triple such as x86_64-linux-gnu\n", .{text}),
                else => try err_writer.interface.print("kyn: cannot use target '{s}': {s}\n", .{ text, @errorName(err) }),
            }
            try err_writer.interface.flush();
            return 2;
        }) else (target_mod.native(arena) catch |err| {
            var err_buffer: [512]u8 = undefined;
            var err_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
            try err_writer.interface.print("kyn: cannot determine the native target: {s}\n", .{@errorName(err)});
            try err_writer.interface.flush();
            return 2;
        });
        const entry = target_mod.matrixLookup(resolved) orelse {
            var err_buffer: [512]u8 = undefined;
            var err_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
            try err_writer.interface.print("kyn: unsupported target '{s}': not in the target matrix; supported targets are 64-bit little-endian with 8-byte pointers (for example x86_64-linux-gnu, aarch64-linux-gnu, riscv64-freestanding)\n", .{resolved.triple});
            try err_writer.interface.flush();
            return 2;
        };
        if (entry.support != .supported) {
            var err_buffer: [512]u8 = undefined;
            var err_writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &err_buffer);
            try err_writer.interface.print("kyn: unsupported target '{s}': {s}\n", .{ resolved.triple, entry.reason });
            try err_writer.interface.flush();
            return 2;
        }
        break :blk resolved;
    };

    // Link-time options only mean something for an executable, and the entry
    // symbol only for a freestanding one: a hosted program starts at `main`
    // through the C runtime, and overriding that start code is not this flag.
    const links_executable = opts.command == .build or opts.command == .run;
    if ((opts.entry != null or opts.link_script != null or opts.linker != null or opts.libs.len > 0) and !links_executable) {
        try writeError(io, "kyn: --entry, --link-script, --lib and --linker apply to build and run only\n");
        return 2;
    }
    if (opts.entry != null and target.osTag() != .freestanding) {
        try writeError(io, "kyn: --entry applies only to a freestanding target; a hosted program starts at main\n");
        return 2;
    }
    if (opts.entry) |symbol| {
        if (!isSymbolName(symbol)) {
            var buffer: [512]u8 = undefined;
            var writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
            try writer.interface.print("kyn: --entry '{s}' is not a symbol name\n", .{symbol});
            try writer.interface.flush();
            return 2;
        }
    }

    const path = opts.file.?;
    var src: source.Source = undefined;
    var reporter: diagnostics.Reporter = undefined;
    var program: ?*ast.Program = null;

    const result = driver.compile(arena, io, path, opts.profile, target, &src, &reporter, &program) catch |err| {
        try errout.print("kyn: internal compiler error: {s}\n", .{@errorName(err)});
        try errout.flush();
        return 70;
    };
    if (result == null) return 1;

    if (opts.command == .check) {
        try out.print("ok: {s}\n", .{path});
        try out.flush();
        return 0;
    }

    // A freestanding executable has no start code to fall back on. The linker
    // only warns when its entry symbol is missing, so the program must define
    // the entry itself; the check is made here, where the diagnostic is clear.
    if (target.osTag() == .freestanding and (opts.command == .build or opts.command == .run)) {
        const entry_symbol = opts.entry orelse "_start";
        if (!definesFunction(result.?.ll, entry_symbol)) {
            var buffer: [512]u8 = undefined;
            var writer: std.Io.File.Writer = .initStreaming(.stderr(), io, &buffer);
            try writer.interface.print("kyn: entry symbol '{s}' is not a function defined by '{s}'; a freestanding executable must define its entry (export fn {s}())\n", .{ entry_symbol, path, entry_symbol });
            try writer.interface.flush();
            return 2;
        }
    }

    const stem = driver.defaultStem(arena, path) catch return 2;
    const exe_path = opts.output orelse stem;
    const ll_target = if (opts.command == .emit_llvm)
        (opts.output orelse try std.fmt.allocPrint(arena, "{s}.ll", .{stem}))
    else if (opts.output) |output|
        try std.fmt.allocPrint(arena, "{s}.ll", .{output})
    else
        try std.fmt.allocPrint(arena, "{s}.ll", .{stem});

    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = ll_target, .data = result.?.ll }) catch |err| {
        try errout.print("kyn: cannot write '{s}': {s}\n", .{ ll_target, @errorName(err) });
        try errout.flush();
        return 2;
    };

    if (opts.command == .emit_llvm) {
        try out.print("emitted {s}\n", .{ll_target});
        try out.flush();
        return 0;
    }

    // The module carries no triple or datalayout: the assembler overrides both
    // from its own `-target`, so this flag is what actually selects the machine
    // code. It is passed for every assembly, including the native one, so the
    // code path is identical whatever the target is.
    var assemble_args: std.ArrayList([]const u8) = .empty;
    try assemble_args.append(arena, ll_target);
    try assemble_args.appendSlice(arena, &.{ "-target", target.triple });

    if (opts.command == .emit_obj) {
        const obj_path = opts.output orelse try std.fmt.allocPrint(arena, "{s}.o", .{stem});
        try assemble_args.appendSlice(arena, &.{ "-c", "-o", obj_path });
        try assemble_args.appendSlice(arena, opts.profile.optimizationFlags());
        try assemble_args.append(arena, "-fno-strict-aliasing");
        const tool = try driver.runTool(arena, io, opts.cc, assemble_args.items);
        if (!opts.keep_ir) std.Io.Dir.cwd().deleteFile(io, ll_target) catch {};
        if (!tool.ok) return 3;
        try out.print("emitted {s}\n", .{obj_path});
        try out.flush();
        return 0;
    }

    // `build` and `run` assemble the module first, then link it in a separate
    // invocation, so the linker can be chosen independently of the compiler
    // that assembled it. The intermediate object is removed afterwards, like
    // the .ll file, and its name cannot collide with `emit-obj`'s output.
    const object_path = try std.fmt.allocPrint(arena, "{s}.link.o", .{exe_path});
    try assemble_args.appendSlice(arena, &.{ "-c", "-o", object_path });
    try assemble_args.appendSlice(arena, opts.profile.optimizationFlags());
    try assemble_args.append(arena, "-fno-strict-aliasing");
    const assembled = try driver.runTool(arena, io, opts.cc, assemble_args.items);
    if (!opts.keep_ir) std.Io.Dir.cwd().deleteFile(io, ll_target) catch {};
    if (!assembled.ok) {
        std.Io.Dir.cwd().deleteFile(io, object_path) catch {};
        return 3;
    }

    const linker = opts.linker orelse opts.cc;
    var link_args: std.ArrayList([]const u8) = .empty;
    // With the default driver, a target named on the command line is repeated
    // for the link step so a cross driver still selects that target's
    // libraries and sysroot. An explicit `--linker` is instead responsible for
    // selecting its own target: GCC, for example, does not accept Clang's
    // `-target` option. The assembler always receives `-target` above.
    if (opts.target != null and opts.linker == null) try link_args.appendSlice(arena, &.{ "-target", target.triple });
    try link_args.appendSlice(arena, &.{ "-o", exe_path, object_path });
    // Extra inputs follow the module's own object, so a library is scanned
    // after the object that references it. Their order is the argv order.
    for (opts.libs) |lib| try link_args.append(arena, lib);
    // A freestanding executable links with no C runtime and no start code: the
    // entry symbol is the program's own (`_start` by default).
    if (target.osTag() == .freestanding) {
        try link_args.appendSlice(arena, &.{ "-nostdlib", "-static" });
        try link_args.append(arena, try std.fmt.allocPrint(arena, "-Wl,-e,{s}", .{opts.entry orelse "_start"}));
    }
    if (opts.link_script) |script| try link_args.append(arena, try std.fmt.allocPrint(arena, "-Wl,-T,{s}", .{script}));
    const tool = try driver.runTool(arena, io, linker, link_args.items);
    std.Io.Dir.cwd().deleteFile(io, object_path) catch {};
    if (!tool.ok) return 3;

    if (opts.command == .build) {
        try out.print("built {s}\n", .{exe_path});
        try out.flush();
        return 0;
    }
    const code = try driver.runProgram(arena, io, exe_path, opts.program_args);
    return code;
}

/// Which option a `cli.Spec.id` refers to.
const Opt = enum(u16) {
    output,
    profile,
    cc,
    target,
    keep_ir,
    entry,
    link_script,
    lib,
    linker,
    help,
    version,
};

const option_specs = [_]cli.Spec{
    .{ .short = "o", .arity = .value, .id = @backingInt(Opt.output) },
    .{ .long = "profile", .arity = .value, .id = @backingInt(Opt.profile) },
    .{ .long = "cc", .arity = .value, .id = @backingInt(Opt.cc) },
    .{ .long = "target", .arity = .value, .id = @backingInt(Opt.target) },
    .{ .long = "keep-ir", .arity = .flag, .id = @backingInt(Opt.keep_ir) },
    .{ .long = "entry", .arity = .value, .id = @backingInt(Opt.entry) },
    .{ .long = "link-script", .arity = .value, .id = @backingInt(Opt.link_script) },
    .{ .long = "lib", .arity = .value, .repeatable = true, .id = @backingInt(Opt.lib) },
    .{ .long = "linker", .arity = .value, .id = @backingInt(Opt.linker) },
    .{ .short = "h", .long = "help", .arity = .flag, .id = @backingInt(Opt.help) },
    .{ .long = "version", .arity = .flag, .id = @backingInt(Opt.version) },
};

fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) !?ParseResult {
    // The command word is the first argument only when it names a command, so
    // `kync file.kyn` still means `kync build file.kyn`.
    var command: Command = .build;
    var rest_start: usize = 1;
    if (args.len > 1) {
        if (commandByName(args[1])) |parsed_command| {
            command = parsed_command;
            rest_start = 2;
        }
    }

    // The parser is given an argv-shaped slice: a synthetic program name at
    // index 0 followed by this tool's own arguments. The tail after `--` is the
    // *program's* argument vector and must not be consumed here, which is what
    // `Trailing.capture` means.
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, args[0]);
    try argv.appendSlice(arena, args[rest_start..]);

    const parsed = switch (try cli.parseWith(arena, argv.items, &option_specs, .capture)) {
        .parsed => |p| p,
        .failure => |failure| {
            var message: [256]u8 = undefined;
            return .{ .failure = try arena.dupe(u8, failure.message(&message)) };
        },
    };

    if (parsed.has(@backingInt(Opt.help))) return .{ .help = {} };
    if (parsed.has(@backingInt(Opt.version))) return .{ .version = {} };

    var options: Options = .{ .command = command };
    if (parsed.value(@backingInt(Opt.output))) |value| options.output = value;
    if (parsed.value(@backingInt(Opt.cc))) |value| options.cc = value;
    if (parsed.value(@backingInt(Opt.target))) |value| options.target = value;
    options.keep_ir = parsed.has(@backingInt(Opt.keep_ir));
    if (parsed.value(@backingInt(Opt.entry))) |value| options.entry = value;
    if (parsed.value(@backingInt(Opt.link_script))) |value| options.link_script = value;
    if (parsed.value(@backingInt(Opt.linker))) |value| options.linker = value;
    options.libs = parsed.valuesFor(@backingInt(Opt.lib));
    if (parsed.value(@backingInt(Opt.profile))) |value| {
        options.profile = driver.Profile.parse(value) orelse {
            var message: [256]u8 = undefined;
            return .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unknown profile '{s}'; expected debug, safe, release or fast", .{value}) catch "unknown profile") };
        };
    }

    if (parsed.positionals.len > 1) {
        var message: [256]u8 = undefined;
        return .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unexpected argument '{s}'; one source file is expected", .{parsed.positionals[1]}) catch "unexpected argument") };
    }
    if (parsed.positionals.len == 1) options.file = parsed.positionals[0];

    options.program_args = parsed.trailing;
    return .{ .options = options };
}

fn commandByName(name: []const u8) ?Command {
    if (std.mem.eql(u8, name, "check")) return .check;
    if (std.mem.eql(u8, name, "emit-llvm")) return .emit_llvm;
    if (std.mem.eql(u8, name, "emit-obj")) return .emit_obj;
    if (std.mem.eql(u8, name, "build")) return .build;
    if (std.mem.eql(u8, name, "run")) return .run;
    return null;
}

test "an entry symbol is a C identifier" {
    try std.testing.expect(isSymbolName("_start"));
    try std.testing.expect(isSymbolName("boot_entry2"));
    try std.testing.expect(!isSymbolName(""));
    try std.testing.expect(!isSymbolName("2fast"));
    try std.testing.expect(!isSymbolName("boot;rm"));
    try std.testing.expect(!isSymbolName("-e"));
}

test "a definition is recognised, a declaration is not" {
    const ll =
        \\declare void @kyn_exit(i32)
        \\
        \\define dso_local void @_start() {
        \\  ret void
        \\}
        \\
    ;
    try std.testing.expect(definesFunction(ll, "_start"));
    try std.testing.expect(!definesFunction(ll, "kyn_exit"));
    try std.testing.expect(!definesFunction(ll, "start"));
    try std.testing.expect(!definesFunction(ll, "_star"));
}
