//! `kyn` — the user-facing entry point of the Kyn toolchain.
//!
//! The toolchain already has the pieces: `kync` compiles and links, `kyn-build`
//! orchestrates multi-language projects, `kyn-elf` inspects what came out. What
//! it did not have was an answer to "how do I start a Kyn project?". The
//! documented path was `./zig-out/bin/kync build examples/hello.kyn -o /tmp/x`,
//! which names a build-tree path and offers `emit-llvm` next to `build` — none
//! of that is Kyn's own vocabulary.
//!
//! `kyn` is that answer, and it is deliberately small:
//!
//!   kyn new <name>     create a project
//!   kyn build          build the current project
//!   kyn run [-- args]  build and execute it
//!   kyn verify         type-check every source the project lists
//!   kyn inspect        report the built artifact (`kyn-elf`)
//!   kyn size           attribute the artifact's bytes to symbols
//!   kyn bench          time the built program over repeated runs
//!   kyn help           list everything, including the low-level commands
//!
//! The first six are the *friendly* surface. They only ever do what the tools
//! they delegate to already do; the raw commands stay reachable through
//! `kyn help all` because hiding a diagnostic command such as `emit-llvm` from a
//! compiler would not make it go away, it would only make it undiscoverable.
//!
//! Delegation is by sibling executable resolved from this binary's own
//! directory, the same way `kyn-build` finds `kync`. `KYNC` and `KYN_BUILD`
//! override it. There is no shared library and no second copy of the compiler
//! arguments here: one implementation per behaviour.

const std = @import("std");
const cli = @import("kyn_cli");
const project = @import("project.zig");
const bench = @import("bench.zig");

const version = "0.1.0-alpha.6";

const usage_text =
    \\kyn — build and run Kyn projects
    \\
    \\Usage:
    \\  kyn <command> [options]
    \\
    \\Getting started:
    \\  new <name>         Create a project in ./<name> (--c / --zig to add sources)
    \\  build              Build the project in the current directory
    \\  run [-- args]      Build the project and run it, forwarding args
    \\  verify             Type-check every source the project lists
    \\  inspect            Report sections and symbols of the built binary
    \\  size [--compare <old>]
    \\                     Attribute bytes to symbols, or diff against <old>
    \\  bench [--runs <n>] Time the built program and report the distribution
    \\  help [command]     Show this help, or help for one command
    \\
    \\Low-level commands:
    \\  check | emit-llvm | emit-obj | clean   Passed through to the compiler
    \\  kyn help all       Show every command and every option
    \\
    \\Options:
    \\  --profile <name>   debug | safe | release | fast (default: project or safe)
    \\  --target <name>    Build only this target
    \\  --file <path>      Build file (default: kyn.build, searched upwards)
    \\  --compare <old>    kyn size: compare against a previous artifact
    \\  --runs <n>         kyn bench: how many timed runs (default: 10)
    \\  --force            kyn new: proceed despite an existing directory
    \\  --overwrite        kyn new: replace existing files
    \\  -h, --help         Show this help
    \\  --version          Show version
    \\
    \\Run `kyn help all` for the full list, and `kyn help <command>` for details.
    \\
;

const help_all_text =
    \\kyn — build and run Kyn projects
    \\
    \\Every command, with the tool it delegates to:
    \\
    \\  Friendly commands (operate on a project)
    \\    kyn new <name>        kyn: writes kyn.build and src/main.kyn
    \\    kyn new <name> --c --zig   also scaffolds src/math.c and zig/math.zig
    \\    kyn build             kyn-build: builds the project
    \\    kyn run [-- args]     kyn-build, then executes the artifact
    \\    kyn verify            kync check on every listed source
    \\    kyn inspect           kyn-elf on the built artifact
    \\    kyn size              kyn-elf size, or size compare with --compare
    \\    kyn bench             runs the artifact and reports the timings
    \\    kyn clean             removes the project's build directory
    \\
    \\  Compiler commands (one file, unchanged from kync)
    \\    kyn check <file>      kync check
    \\    kyn emit-llvm <file>  kync emit-llvm
    \\    kyn emit-obj <file>   kync emit-obj
    \\
    \\  Options
    \\    --profile <name>   debug | safe | release | fast
    \\    --target <name>    Build only one target
    \\    --file <path>      Build file (default: kyn.build, searched upwards)
    \\    --cc <path>        C compiler used for assembly and linking
    \\    --compare <old>    kyn size: compare the artifact against <old>
    \\    --runs <n>         kyn bench: number of timed runs (default: 10)
    \\    -o <path>          Output path (compiler commands)
    \\    --force            kyn new: proceed despite an existing directory
    \\    --overwrite        kyn new: replace existing files
    \\    --c, --zig         kyn new: scaffold a C or Zig helper source
    \\    --lang <list>      kyn new: same, comma separated (c,zig)
    \\    -h, --help         This help, or help for one command
    \\    --version          Version
    \\
    \\The friendly commands are the recommended way to use Kyn. The compiler
    \\commands remain available because they are how the build system itself
    \\invokes the compiler, and because a diagnostic view of one file is
    \\sometimes exactly what is needed.
    \\
;

const Command = enum {
    new,
    build,
    run,
    verify,
    inspect,
    size,
    bench,
    clean,
    check,
    emit_llvm,
    emit_obj,
    help,
};

const command_help = struct {
    name: []const u8,
    text: []const u8,
};

const command_helps = [_]command_help{
    .{ .name = "new", .text =
    \\kyn new <name> [--c] [--zig] [--lang c,zig] [--force] [--overwrite]
    \\
    \\Creates ./<name>/kyn.build and ./<name>/src/main.kyn, and prints how to
    \\continue. Existing files are kept unless --overwrite is given, so running
    \\`kyn new` twice cannot silently discard work.
    \\
    \\--c or --zig also scaffolds a helper in that language (src/math.c,
    \\zig/math.zig) and wires it into kyn.build. The generated main.kyn declares
    \\and calls the helpers, so the project builds and runs as written; the C
    \\and Zig files follow the same ABI convention examples/hybrid uses.
    \\
    },
    .{ .name = "build", .text =
    \\kyn build [--profile <name>] [--target <name>] [--file <path>]
    \\
    \\Builds the project in the current directory. `kyn.build` is searched for
    \\in this directory and every parent, so the command works from anywhere
    \\inside a project. A build file may name several targets; --target builds
    \\one of them.
    \\
    },
    .{ .name = "run", .text =
    \\kyn run [-- <program args>] [--profile <name>] [--target <name>]
    \\
    \\Builds the project and executes the resulting binary. Everything after
    \\`--` is the program's own argument vector and is passed through untouched.
    \\The exit status is the program's exit status.
    \\
    },
    .{ .name = "verify", .text =
    \\kyn verify [--file <path>]
    \\
    \\Type-checks every source file the project lists, without producing an
    \\artifact. This is the check a commit hook or editor would run.
    \\
    },
    .{ .name = "inspect", .text =
    \\kyn inspect [--target <name>]
    \\
    \\Reports the sections, symbols and size summary of the project's built
    \\binary, using the same tool as `kyn-elf`. Build first.
    \\
    },
    .{ .name = "size", .text =
    \\kyn size [--compare <old>] [--target <name>]
    \\\\
    \\Attributes the bytes of the project's built artifact to the symbols and
    \\sections that own them, largest first, and reports the bytes no symbol
    \\claims. Names that do not appear are usually functions the compiler inlined,
    \\not symbols it failed to account for.
    \\\\
    \\With --compare <old>, the current artifact is compared against a previous
    \\one: which symbols grew, shrank, appeared or disappeared, and by how much.
    \\\\
    },
    .{ .name = "bench", .text =
    \\kyn bench [--runs <n>] [--target <name>] [-- <program args>]
    \\
    \\Runs the project's built artifact several times and reports the timing
    \\distribution: minimum, median, mean and maximum wall time, the child's
    \\own CPU time where the platform reports it, and the spread as a
    \\percentage of the median.
    \\
    \\A single timing is almost never the answer to a performance question: the
    \\first run pays for cold caches, and one preempted run moves the mean
    \\without the program having changed. The minimum is the closest thing to
    \\the cost of the work; the spread says how much the machine interfered.
    \\
    \\The program's output goes to the terminal as it runs, so redirect it if a
    \\noisy program would bury the report.
    \\
    },
    .{ .name = "clean", .text =
    \\kyn clean [--file <path>]
    \\
    \\Removes the project's build directory. Nothing else is touched.
    \\
    },
    .{ .name = "check", .text =
    \\kyn check <file.kyn> — passed through to `kync check`.
    \\
    },
    .{ .name = "emit-llvm", .text =
    \\kyn emit-llvm <file.kyn> [-o <path>] — passed through to `kync`.
    \\
    },
    .{ .name = "emit-obj", .text =
    \\kyn emit-obj <file.kyn> [-o <path>] — passed through to `kync`.
    \\
    },
};

/// Which option a `cli.Spec.id` refers to.
const Opt = enum(u16) {
    profile,
    target,
    file,
    cc,
    output,
    compare,
    runs,
    c,
    zig,
    lang,
    force,
    overwrite,
    help,
    version,
};

const option_specs = [_]cli.Spec{
    .{ .long = "profile", .arity = .value, .id = @backingInt(Opt.profile) },
    .{ .long = "target", .arity = .value, .id = @backingInt(Opt.target) },
    .{ .long = "file", .arity = .value, .id = @backingInt(Opt.file) },
    .{ .long = "cc", .arity = .value, .id = @backingInt(Opt.cc) },
    .{ .short = "o", .arity = .value, .id = @backingInt(Opt.output) },
    .{ .long = "compare", .arity = .value, .id = @backingInt(Opt.compare) },
    .{ .long = "runs", .arity = .value, .id = @backingInt(Opt.runs) },
    .{ .long = "c", .arity = .flag, .id = @backingInt(Opt.c) },
    .{ .long = "zig", .arity = .flag, .id = @backingInt(Opt.zig) },
    .{ .long = "lang", .arity = .value, .id = @backingInt(Opt.lang) },
    .{ .long = "force", .arity = .flag, .id = @backingInt(Opt.force) },
    .{ .long = "overwrite", .arity = .flag, .id = @backingInt(Opt.overwrite) },
    .{ .short = "h", .long = "help", .arity = .flag, .id = @backingInt(Opt.help) },
    .{ .long = "version", .arity = .flag, .id = @backingInt(Opt.version) },
};

const Options = struct {
    command: Command = .build,
    positionals: []const []const u8 = &.{},
    trailing: []const []const u8 = &.{},
    profile: ?[]const u8 = null,
    target: ?[]const u8 = null,
    file: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    output: ?[]const u8 = null,
    /// `kyn size --compare <old>`: a previous artifact to diff against.
    compare: ?[]const u8 = null,
    /// `kyn bench --runs <n>`: how many timed runs to take.
    runs: ?[]const u8 = null,
    /// `kyn new --c / --zig`: extra languages to scaffold.
    with_c: bool = false,
    with_zig: bool = false,
    /// `kyn new --lang c,zig`: the same, comma separated.
    languages: ?[]const u8 = null,
    force: bool = false,
    overwrite: bool = false,
};

const ParseResult = union(enum) {
    options: Options,
    help: ?[]const u8,
    version,
    failure: []const u8,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    // `initStreaming`, not `init`: this process shares stdout and stderr with
    // the tools and programs it launches, and `init`'s default positional mode
    // keeps its own offset and writes with pwrite, so its writes landed on top
    // of a child's rather than after them. Streaming writes advance the shared
    // file offset, which is the only mode in which a parent and its child can
    // both write to the same redirected file without corrupting each other.
    var stdout_buffer: [8192]u8 = undefined;
    var stdout_file: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout_file.interface;
    var stderr_buffer: [2048]u8 = undefined;
    var stderr_file: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const err = &stderr_file.interface;

    const parsed = try parseArgs(arena, args);
    const opts: Options = switch (parsed) {
        .options => |value| value,
        .help => |subject| {
            if (subject) |name| {
                try out.writeAll(try helpFor(name));
            } else {
                try out.writeAll(usage_text);
            }
            try out.flush();
            return 0;
        },
        .version => {
            try out.print("kyn {s}\n", .{version});
            try out.flush();
            return 0;
        },
        .failure => |message| {
            try err.print("kyn: {s}\n\n{s}", .{ message, usage_text });
            try err.flush();
            return 2;
        },
    };

    return dispatch(arena, io, init.environ_map, out, err, opts);
}

fn helpFor(name: []const u8) ![]const u8 {
    if (std.mem.eql(u8, name, "all")) return help_all_text;
    for (command_helps) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.text;
    }
    return usage_text;
}

fn dispatch(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    return switch (opts.command) {
        .help => blk: {
            try out.writeAll(usage_text);
            try out.flush();
            break :blk 0;
        },
        .new => createProject(arena, io, out, err, opts),
        .build => buildProject(arena, io, env, out, err, opts),
        .run => runProject(arena, io, env, out, err, opts),
        .verify => verifyProject(arena, io, env, out, err, opts),
        .inspect => inspectProject(arena, io, env, out, err, opts),
        .size => sizeProject(arena, io, env, out, err, opts),
        .bench => benchProject(arena, io, out, err, opts),
        .clean => cleanProject(arena, io, out, opts),
        // Pass-through commands keep `kync`'s own behaviour, including its exit
        // status and its messages. Re-deriving them here would create a second
        // definition of what `emit-llvm` means.
        .check, .emit_llvm, .emit_obj => forward(arena, io, env, out, err, .kync, opts),
    };
}

// ---------------------------------------------------------------------------
// Project commands
// ---------------------------------------------------------------------------

fn createProject(
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    if (opts.positionals.len != 1) {
        try err.print("kyn: new needs exactly one project name\n\n{s}", .{usage_text});
        try err.flush();
        return 2;
    }
    const name = opts.positionals[0];
    if (project.validateName(name)) |reason| {
        try err.print("kyn: invalid project name '{s}': {s}\n", .{ name, reason });
        try err.flush();
        return 2;
    }

    const languages = try parseLanguages(arena, err, opts);
    if (languages == null) return 2;

    const cwd = try std.process.currentPathAlloc(io, arena);
    const outcome = project.create(arena, io, cwd, .{
        .name = name,
        .force = opts.force,
        .overwrite = opts.overwrite,
        .languages = languages.?,
    }) catch |write_err| {
        try err.print("kyn: cannot create '{s}': {s}\n", .{ name, @errorName(write_err) });
        try err.flush();
        return 2;
    };

    for (outcome.written) |path| {
        try out.print("  created {s}\n", .{path});
    }
    for (outcome.kept) |path| {
        try out.print("  kept    {s} (already existed; --overwrite replaces it)\n", .{path});
    }
    try out.print("\nNext:\n  cd {s}\n  kyn run\n", .{name});
    try out.flush();
    return 0;
}

fn resolveProject(
    arena: std.mem.Allocator,
    io: std.Io,
    err: *std.Io.Writer,
    opts: Options,
) !?project.Project {
    const located = project.find(arena, io, ".", opts.file) catch |find_err| switch (find_err) {
        error.NoBuildFile => {
            if (opts.file) |file| {
                try err.print("kyn: no build file at '{s}'\n", .{file});
            } else {
                try err.print("kyn: no kyn.build here or in any parent directory\n\nRun `kyn new <name>` to create a project.\n", .{});
            }
            try err.flush();
            return null;
        },
        else => {
            try err.print("kyn: cannot read the project: {s}\n", .{@errorName(find_err)});
            try err.flush();
            return null;
        },
    };

    const text = std.Io.Dir.cwd().readFileAlloc(io, located.build_file, arena, .limited(1 << 20)) catch |read_err| {
        try err.print("kyn: cannot read '{s}': {s}\n", .{ located.build_file, @errorName(read_err) });
        try err.flush();
        return null;
    };

    // A `kyn.build` that `kyn-build` accepts but this reader cannot summarise is
    // still a project: only the name is needed here, and the build itself is
    // handed to `kyn-build`, which will report a real syntax problem in its own
    // words with a line number. Failing here would be a worse message.
    const parsed = project.parse(arena, text) catch |parse_err| switch (parse_err) {
        error.MalformedDeclaration, error.MissingProjectName, error.NoTargets => {
            try err.print("kyn: '{s}' could not be summarised: {s}\n", .{ located.build_file, describeProjectError(parse_err) });
            try err.flush();
            return null;
        },
        else => return null,
    };
    return parsed;
}

fn describeProjectError(err: project.Error) []const u8 {
    return switch (err) {
        error.NoBuildFile => "no kyn.build found",
        error.MissingProjectName => "no `project \"name\"` declaration",
        error.NoTargets => "no `target \"name\" { ... }` block",
        error.MalformedDeclaration => "a project or target name is not a quoted string",
        error.OutOfMemory => "out of memory",
    };
}

fn buildProject(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    const selected = (try resolveProject(arena, io, err, opts)) orelse return 2;
    // Nothing is printed before the delegate runs. The toolchain's own binaries
    // write through `File.Writer.init`, which on a redirected stdout is
    // positional: it writes at offset 0 of the file rather than at the shared
    // offset, so anything this process wrote first is overwritten. In a terminal
    // the offset is ignored and the problem is invisible, which is why it showed
    // up only as `kyn build > log`. Writing after the child exits is correct in
    // both cases.
    const code = try forward(arena, io, env, out, err, .kyn_build, opts);
    if (code != 0) return code;
    // The friendly surface says what to do next, which `kyn-build`'s absolute
    // artifact path does not. Only offered when something was actually built.
    if (try artifactPath(arena, io, opts, selected) != null) {
        try out.print("\nRun it with:\n  kyn run\n\nOr inspect it:\n  kyn inspect\n", .{});
        try out.flush();
    }
    return 0;
}

fn runProject(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    const selected = (try resolveProject(arena, io, err, opts)) orelse return 2;
    // Nothing is printed before the delegate runs. The toolchain's own binaries
    // write through `File.Writer.init`, which on a redirected stdout is
    // positional: it writes at offset 0 of the file rather than at the shared
    // offset, so anything this process wrote first is overwritten. In a terminal
    // the offset is ignored and the problem is invisible, which is why it showed
    // up only as `kyn build > log`. Writing after the child exits is correct in
    // both cases.
    const code = try forward(arena, io, env, out, err, .kyn_build, opts);
    if (code != 0) return code;

    const artifact = (try artifactPath(arena, io, opts, selected)) orelse {
        try err.print("kyn: the project built, but no executable was found to run\n", .{});
        try err.flush();
        return 2;
    };

    // Same rule as `forward`: the program inherits the terminal (or the file the
    // user redirected to), so its output is never buffered behind this process.
    try flushBeforeDelegate(out, err);
    var child = std.process.spawn(io, .{
        .argv = try flatten(arena, artifact, opts.trailing),
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |run_err| {
        try err.print("kyn: cannot execute '{s}': {s}\n", .{ artifact, @errorName(run_err) });
        try err.flush();
        return 2;
    };
    const term = child.wait(io) catch |wait_err| {
        try err.print("kyn: lost track of '{s}': {s}\n", .{ artifact, @errorName(wait_err) });
        try err.flush();
        return 2;
    };
    return switch (term) {
        .exited => |status| status,
        else => 1,
    };
}

fn verifyProject(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    // `verify` reads the source list, so it needs a little more of the file than
    // the name and targets. It asks the same reader for the target names and
    // then extracts the sources with the same line rules, rather than inventing
    // a third interpretation of the format.
    const located = project.find(arena, io, ".", opts.file) catch |find_err| {
        try err.print("kyn: cannot find a project: {s}\n", .{@errorName(find_err)});
        try err.flush();
        return 2;
    };
    const text = std.Io.Dir.cwd().readFileAlloc(io, located.build_file, arena, .limited(1 << 20)) catch |read_err| {
        try err.print("kyn: cannot read '{s}': {s}\n", .{ located.build_file, @errorName(read_err) });
        try err.flush();
        return 2;
    };

    const sources = project.listSources(arena, text) catch |parse_err| {
        try err.print("kyn: '{s}': {s}\n", .{ located.build_file, describeProjectError(parse_err) });
        try err.flush();
        return 2;
    };
    if (sources.len == 0) {
        try err.print("kyn: '{s}' lists no Kyn sources\n", .{located.build_file});
        try err.flush();
        return 2;
    }

    for (sources) |source| {
        const path = try std.fs.path.resolve(arena, &.{ located.directory, source });
        // One `kync check` per file, with the compiler's own output untouched:
        // this command exists to say "does the project type-check", not to
        // re-render diagnostics.
        const argv = try flatten(arena, try toolPath(arena, io, env, .kync), &.{ "check", path });
        try flushBeforeDelegate(out, err);
        var child = std.process.spawn(io, .{
            .argv = argv,
            .stdin = .inherit,
            .stdout = .inherit,
            .stderr = .inherit,
        }) catch |run_err| {
            try err.print("kyn: cannot run the compiler: {s}\n", .{@errorName(run_err)});
            try err.flush();
            return 2;
        };
        const term = child.wait(io) catch |wait_err| {
            try err.print("kyn: lost track of the compiler: {s}\n", .{@errorName(wait_err)});
            try err.flush();
            return 2;
        };
        const ok = switch (term) {
            .exited => |status| status == 0,
            else => false,
        };
        if (!ok) {
            // The compiler has already printed its diagnostic to the inherited
            // stderr; this line says which source it belongs to.
            try err.print("kyn: {s} failed to check\n", .{source});
            try err.flush();
            return 1;
        }
        // Printed after the child has exited, for the same reason: `kync` uses
        // the positional writer and would overwrite an earlier line.
        try out.print("  ok {s}\n", .{source});
        try out.flush();
    }
    return 0;
}

fn inspectProject(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    const selected = (try resolveProject(arena, io, err, opts)) orelse return 2;
    const artifact = (try artifactPath(arena, io, opts, selected)) orelse {
        try err.print("kyn: no built executable found; run `kyn build` first\n", .{});
        try err.flush();
        return 2;
    };
    const argv = try flatten(arena, try toolPath(arena, io, env, .kyn_elf), &.{artifact});
    try flushBeforeDelegate(out, err);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |run_err| {
        try err.print("kyn: cannot run the inspector: {s}\n", .{@errorName(run_err)});
        try err.flush();
        return 2;
    };
    const term = child.wait(io) catch |wait_err| {
        try err.print("kyn: lost track of the inspector: {s}\n", .{@errorName(wait_err)});
        try err.flush();
        return 2;
    };
    return switch (term) {
        .exited => |status| status,
        else => 1,
    };
}

/// `kyn size`: the artifact's bytes, attributed to symbols and sections.
///
/// Delegates to `kyn-elf` the way `inspect` does. The two differ only in which
/// view they ask for, so the resolution of project, target and artifact stays in
/// one place instead of being reimplemented per view.
fn sizeProject(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    const selected = (try resolveProject(arena, io, err, opts)) orelse return 2;
    const artifact = (try artifactPath(arena, io, opts, selected)) orelse {
        try err.print("kyn: no built executable found; run `kyn build` first\n", .{});
        try err.flush();
        return 2;
    };

    var arguments = std.ArrayList([]const u8).empty;
    defer arguments.deinit(arena);

    if (opts.compare) |old| {
        try arguments.append(arena, "compare");
        try arguments.append(arena, old);
        try arguments.append(arena, artifact);
    } else {
        try arguments.append(arena, "size");
        try arguments.append(arena, artifact);
    }

    const argv = try flatten(arena, try toolPath(arena, io, env, .kyn_elf), arguments.items);
    try flushBeforeDelegate(out, err);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |run_err| {
        try err.print("kyn: cannot run the size analyzer: {s}\n", .{@errorName(run_err)});
        try err.flush();
        return 2;
    };
    const term = child.wait(io) catch |wait_err| {
        try err.print("kyn: lost track of the size analyzer: {s}\n", .{@errorName(wait_err)});
        try err.flush();
        return 2;
    };
    return switch (term) {
        .exited => |status| status,
        else => 1,
    };
}

/// `kyn bench`: time the built artifact over repeated runs.
///
/// The build itself is not timed. A benchmark that includes compilation would
/// answer "how long does it take to build and run", which is a different and
/// much less stable number, and would drown the program's cost in the linker's.
fn benchProject(
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    opts: Options,
) !u8 {
    const runs = try parseRuns(err, opts.runs);
    if (runs == 0) return 2;

    const selected = (try resolveProject(arena, io, err, opts)) orelse return 2;
    const artifact = (try artifactPath(arena, io, opts, selected)) orelse {
        try err.print("kyn: no built executable found; run `kyn build` first\n", .{});
        try err.flush();
        return 2;
    };

    const samples = try arena.alloc(bench.Sample, runs);

    var run: usize = 0;
    while (run < runs) : (run += 1) {
        // Wall time is measured around the spawn and the wait, so it includes
        // process creation -- which is real cost the user pays, and which a
        // measurement started inside the child could not see.
        const started = std.Io.Clock.Timestamp.now(io, .awake);
        var child = std.process.spawn(io, .{
            .argv = try flatten(arena, artifact, opts.trailing),
            .stdin = .inherit,
            // The program's own output is hidden: it is not the measurement,
            // and letting it through makes the report unreadable for anything
            // that prints. `kyn run` remains the command that shows output.
            .stdout = .ignore,
            .stderr = .inherit,
            .request_resource_usage_statistics = true,
        }) catch |run_err| {
            try err.print("kyn: cannot execute '{s}': {s}\n", .{ artifact, @errorName(run_err) });
            try err.flush();
            return 2;
        };
        const term = child.wait(io) catch |wait_err| {
            try err.print("kyn: lost track of '{s}': {s}\n", .{ artifact, @errorName(wait_err) });
            try err.flush();
            return 2;
        };
        const elapsed = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;

        // A run that failed is not a measurement. Timing a program that exited
        // with an error would report the cost of dying.
        switch (term) {
            .exited => |status| if (status != 0) {
                try err.print("kyn: '{s}' exited with {d} on run {d}; timings would describe a failing run\n", .{ artifact, status, run + 1 });
                try err.flush();
                return 1;
            },
            else => {
                try err.print("kyn: '{s}' terminated abnormally on run {d}\n", .{ artifact, run + 1 });
                try err.flush();
                return 1;
            },
        }

        samples[run] = .{
            .wall_ns = nanoseconds(elapsed),
            // `rusage` reports user + system time for the child. Where the
            // platform does not fill it in, `null` -- never a fabricated zero.
            .cpu_ns = childCpu(child.resource_usage_statistics),
        };
    }

    const stats = bench.summarize(arena, samples) catch |summarize_err| {
        try err.print("kyn: cannot summarize the timings: {s}\n", .{@errorName(summarize_err)});
        try err.flush();
        return 2;
    };

    try bench.printReport(out, selected.name, stats);
    try out.flush();
    return 0;
}

/// Converts the duration type to nanoseconds, rejecting a negative value
/// instead of silently wrapping it into a huge positive one.
fn nanoseconds(duration: std.Io.Duration) u64 {
    const ns = duration.toNanoseconds();
    if (ns <= 0) return 0;
    return @intCast(ns);
}

/// User + system CPU time of the child, if the platform reported it.
///
/// The field names differ between platforms by design: POSIX `rusage` spells the
/// CPU fields `utime`/`stime` on Linux, other bindings use `ru_utime`/`ru_stime`,
/// and the Windows record is a different struct entirely. Rather than guess, the
/// shape is detected with `@hasField` at comptime, and a record that is not
/// understood reports "not available" instead of a made-up number.
fn childCpu(stats: std.process.Child.ResourceUsageStatistics) ?u64 {
    const usage = stats.rusage orelse return null;
    const Info = @typeInfo(@TypeOf(usage));
    if (Info != .@"struct") return null;

    const User = @TypeOf(usage);
    const total = if (comptime @hasField(User, "utime") and @hasField(User, "stime"))
        timevalNanoseconds(usage.utime) + timevalNanoseconds(usage.stime)
    else if (comptime @hasField(User, "ru_utime") and @hasField(User, "ru_stime"))
        timevalNanoseconds(usage.ru_utime) + timevalNanoseconds(usage.ru_stime)
    else
        return null;

    return if (total < 0) null else @intCast(total);
}

/// Nanoseconds in a `timeval`-like record, tolerating both spellings of its
/// fields. A record without them contributes nothing rather than aborting.
fn timevalNanoseconds(value: anytype) i64 {
    const Timeval = @TypeOf(value);
    if (comptime !@hasField(Timeval, "sec") and !@hasField(Timeval, "tv_sec")) return 0;

    const seconds: i64 = if (comptime @hasField(Timeval, "sec"))
        @intCast(value.sec)
    else
        @intCast(value.tv_sec);
    const micros: i64 = if (comptime @hasField(Timeval, "usec"))
        @intCast(value.usec)
    else
        @intCast(value.tv_usec);
    return seconds * std.time.ns_per_s + micros * std.time.ns_per_us;
}

/// Parses `--runs <n>`, with a bounded default so a bare `kyn bench` is useful
/// and cannot take forever.
fn parseRuns(err: *std.Io.Writer, text: ?[]const u8) !usize {
    const default_runs: usize = 10;
    const max_runs: usize = 10_000;
    const raw = text orelse return default_runs;
    const value = std.fmt.parseInt(usize, raw, 10) catch {
        try err.print("kyn: --runs expects a positive whole number, got '{s}'\n", .{raw});
        try err.flush();
        return 0;
    };
    if (value == 0) {
        try err.print("kyn: --runs must be at least 1\n", .{});
        try err.flush();
        return 0;
    }
    if (value > max_runs) {
        try err.print("kyn: --runs is capped at {d}; a benchmark longer than that is a soak test\n", .{max_runs});
        try err.flush();
        return 0;
    }
    return value;
}

/// Collects the languages `kyn new` should scaffold, from `--c`, `--zig` and
/// `--lang`. Returns `null` after printing an error, so the caller exits 2.
///
/// Duplicates collapse to one entry: `--c --lang c` asks for the same project
/// as `--c`, not for two copies of `src/math.c`.
fn parseLanguages(arena: std.mem.Allocator, err: *std.Io.Writer, opts: Options) !?[]const project.Language {
    var languages: std.ArrayList(project.Language) = .empty;

    if (opts.with_c) try languages.append(arena, .c);
    if (opts.with_zig) try languages.append(arena, .zig);

    if (opts.languages) |text| {
        var split = std.mem.splitScalar(u8, text, ',');
        while (split.next()) |raw| {
            const name = std.mem.trim(u8, raw, " \t");
            if (name.len == 0) continue;
            if (std.mem.eql(u8, name, "c")) {
                try appendUnique(arena, &languages, .c);
            } else if (std.mem.eql(u8, name, "zig")) {
                try appendUnique(arena, &languages, .zig);
            } else {
                try err.print("kyn: unknown language '{s}'; expected c or zig\n", .{name});
                try err.flush();
                return null;
            }
        }
    }

    return try languages.toOwnedSlice(arena);
}

fn appendUnique(arena: std.mem.Allocator, list: *std.ArrayList(project.Language), value: project.Language) !void {
    for (list.items) |existing| {
        if (existing == value) return;
    }
    try list.append(arena, value);
}

fn cleanProject(
    arena: std.mem.Allocator,
    io: std.Io,
    out: *std.Io.Writer,
    opts: Options,
) !u8 {
    const located = project.find(arena, io, ".", opts.file) catch {
        try out.print("kyn: no project to clean\n", .{});
        try out.flush();
        return 2;
    };
    const build_root = try std.fs.path.join(arena, &.{ located.directory, "build" });
    std.Io.Dir.cwd().deleteTree(io, build_root) catch |del_err| {
        try out.print("kyn: cannot remove '{s}': {s}\n", .{ build_root, @errorName(del_err) });
        try out.flush();
        return 2;
    };
    try out.print("removed {s}\n", .{build_root});
    try out.flush();
    return 0;
}

// ---------------------------------------------------------------------------
// Finding the artifact
// ---------------------------------------------------------------------------

/// The built executable for the selected target, or null when it is not there.
///
/// `kyn-build` writes `<project>/build/<target>/<target>` for an `exe` target.
/// The layout is read from the file rather than assumed: the target name comes
/// from `kyn.build`, and `--target` selects one.
fn artifactPath(
    arena: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    selected: project.Project,
) !?[]const u8 {
    const located = project.find(arena, io, ".", opts.file) catch return null;
    const name = opts.target orelse selected.targets[0].name;
    const path = try std.fs.path.join(arena, &.{ located.directory, "build", name, name });
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return null;
    return path;
}

// ---------------------------------------------------------------------------
// Delegation
// ---------------------------------------------------------------------------

const Tool = enum { kync, kyn_build, kyn_elf };

fn toolPath(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    tool: Tool,
) ![]const u8 {
    // An explicit override wins: CI and packaging need to point at a tool that
    // is not installed next to this binary.
    const variable = switch (tool) {
        .kync => "KYNC",
        .kyn_build => "KYN_BUILD",
        .kyn_elf => "KYN_ELF",
    };
    if (env.get(variable)) |path| return path;

    const name = switch (tool) {
        .kync => "kync",
        .kyn_build => "kyn-build",
        .kyn_elf => "kyn-elf",
    };
    // Sibling of this executable first, so an unpacked tree or an installed
    // prefix works without touching PATH; otherwise the name alone, which lets
    // the operating system's PATH lookup do the rest.
    const exe = std.process.executablePathAlloc(io, arena) catch return arena.dupe(u8, name);
    const dir = std.fs.path.dirname(exe) orelse return arena.dupe(u8, name);
    const candidate = try std.fs.path.join(arena, &.{ dir, name });
    _ = std.Io.Dir.cwd().statFile(io, candidate, .{}) catch return arena.dupe(u8, name);
    return candidate;
}

/// Runs the delegate with `argv` and returns its exit status.
///
/// The delegate's stdout is buffered and re-emitted through this process's
/// writer so that interleaving stays correct, and its exit status is returned
/// unchanged: `kyn build` must fail when `kyn-build` fails, with the same code.
fn forward(
    arena: std.mem.Allocator,
    io: std.Io,
    env: *std.process.Environ.Map,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    tool: Tool,
    opts: Options,
) !u8 {
    const path = try toolPath(arena, io, env, tool);

    var list: std.ArrayList([]const u8) = .empty;
    switch (tool) {
        .kyn_build => {
            try list.append(arena, path);
            if (opts.file) |file| {
                try list.append(arena, "--file");
                try list.append(arena, file);
            }
            if (opts.target) |target| {
                try list.append(arena, "--target");
                try list.append(arena, target);
            }
            if (opts.profile) |profile| {
                try list.append(arena, "--profile");
                try list.append(arena, profile);
            }
            if (opts.cc) |cc| {
                try list.append(arena, "--cc");
                try list.append(arena, cc);
            }
        },
        .kync => {
            // Only the compiler-shaped commands reach `.kync`, and each one is
            // one source file. The trailing program arguments belong to `run`,
            // which is a project command here, so they are not forwarded.
            try list.append(arena, path);
            try list.append(arena, switch (opts.command) {
                .check => "check",
                .emit_llvm => "emit-llvm",
                .emit_obj => "emit-obj",
                else => "build",
            });
            for (opts.positionals) |positional| try list.append(arena, positional);
            if (opts.output) |output| {
                try list.append(arena, "-o");
                try list.append(arena, output);
            }
            if (opts.profile) |profile| {
                try list.append(arena, "--profile");
                try list.append(arena, profile);
            }
            if (opts.cc) |cc| {
                try list.append(arena, "--cc");
                try list.append(arena, cc);
            }
        },
        .kyn_elf => unreachable,
    }

    // The delegate writes through *inherited* descriptors, never through a
    // captured buffer. Capturing and re-emitting looked equivalent in a
    // terminal and was not: this process also owns a buffered stdout writer, so
    // a redirected `kyn build > log` had two writers on one file offset and the
    // delegate's line was overwritten mid-word ("entry: buildi"). Inheriting the
    // streams removes the second writer, the ordering problem and the buffering
    // question at once.
    try flushBeforeDelegate(out, err);

    var child = std.process.spawn(io, .{
        .argv = list.items,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch |run_err| {
        try err.print("kyn: cannot run '{s}': {s}\n", .{ path, @errorName(run_err) });
        try err.flush();
        return 2;
    };
    const term = child.wait(io) catch |wait_err| {
        try err.print("kyn: lost track of '{s}': {s}\n", .{ path, @errorName(wait_err) });
        try err.flush();
        return 2;
    };
    return switch (term) {
        .exited => |status| status,
        else => 1,
    };
}

/// Everything this process has written is pushed out before a delegate runs, so
/// the delegate's own output cannot appear before it.
fn flushBeforeDelegate(out: *std.Io.Writer, err: *std.Io.Writer) !void {
    try out.flush();
    try err.flush();
}

fn flatten(arena: std.mem.Allocator, head: []const u8, tail: []const []const u8) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    try list.append(arena, head);
    try list.appendSlice(arena, tail);
    return list.items;
}

// ---------------------------------------------------------------------------
// Argument parsing
// ---------------------------------------------------------------------------

fn parseArgs(arena: std.mem.Allocator, args: []const []const u8) !ParseResult {
    // The command word is recognised only in first position, so
    // `kyn examples/hello.kyn` cannot silently mean `kyn check examples/...`.
    // Unlike `kync`, there is no default command: bare `kyn` prints help, which
    // is what someone who just installed it needs.
    var command: Command = .help;
    var has_command = false;
    var rest_start: usize = 1;
    if (args.len > 1) {
        if (commandByName(args[1])) |parsed_command| {
            command = parsed_command;
            has_command = true;
            rest_start = 2;
        }
    }

    // `kyn build`, `kyn run`, `kyn new` -- every command is an option-free word,
    // so a first argument without a dash that is not a command is a mistake, not
    // a positional. Treating it as one made `kyn frobnicate` succeed silently,
    // which is the one outcome a typo must never have.
    if (args.len > 1 and !has_command and !std.mem.startsWith(u8, args[1], "-")) {
        var message: [256]u8 = undefined;
        return .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unknown command '{s}'", .{args[1]}) catch "unknown command") };
    }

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

    if (parsed.has(@backingInt(Opt.version))) return .{ .version = {} };
    if (parsed.has(@backingInt(Opt.help))) {
        // `kyn help build` and `kyn build --help` are the same request.
        if (has_command and command != .help) return .{ .help = commandName(command) };
        const subject: ?[]const u8 = if (parsed.positionals.len > 0) parsed.positionals[0] else null;
        return .{ .help = subject };
    }

    var options: Options = .{
        .command = command,
        .positionals = parsed.positionals,
        .trailing = parsed.trailing,
        .force = parsed.has(@backingInt(Opt.force)),
        .overwrite = parsed.has(@backingInt(Opt.overwrite)),
    };
    if (parsed.value(@backingInt(Opt.profile))) |value| options.profile = value;
    if (parsed.value(@backingInt(Opt.target))) |value| options.target = value;
    if (parsed.value(@backingInt(Opt.file))) |value| options.file = value;
    if (parsed.value(@backingInt(Opt.cc))) |value| options.cc = value;
    if (parsed.value(@backingInt(Opt.output))) |value| options.output = value;
    if (parsed.value(@backingInt(Opt.compare))) |value| options.compare = value;
    if (parsed.value(@backingInt(Opt.runs))) |value| options.runs = value;
    if (parsed.value(@backingInt(Opt.lang))) |value| options.languages = value;
    options.with_c = parsed.has(@backingInt(Opt.c));
    options.with_zig = parsed.has(@backingInt(Opt.zig));

    // `--compare` only means something for `kyn size`. Accepting it elsewhere
    // and ignoring it would let a user believe a build or a run was compared.
    if (options.compare != null and options.command != .size) {
        return .{ .failure = try arena.dupe(u8, "--compare is only meaningful for `kyn size`") };
    }
    // Same rule for `--runs`: it reuses the identical name `bench` sets, so a
    // missing wiring here is silent -- the flag parses and then evaporates.
    if (options.runs != null and options.command != .bench) {
        return .{ .failure = try arena.dupe(u8, "--runs is only meaningful for `kyn bench`") };
    }

    if (options.profile) |profile| {
        if (!std.mem.eql(u8, profile, "debug") and !std.mem.eql(u8, profile, "safe") and
            !std.mem.eql(u8, profile, "release") and !std.mem.eql(u8, profile, "fast"))
        {
            var message: [256]u8 = undefined;
            return .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unknown profile '{s}'; expected debug, safe, release or fast", .{profile}) catch "unknown profile") };
        }
    }

    return .{ .options = options };
}

fn commandByName(name: []const u8) ?Command {
    if (std.mem.eql(u8, name, "new")) return .new;
    if (std.mem.eql(u8, name, "build")) return .build;
    if (std.mem.eql(u8, name, "run")) return .run;
    if (std.mem.eql(u8, name, "verify")) return .verify;
    if (std.mem.eql(u8, name, "inspect")) return .inspect;
    if (std.mem.eql(u8, name, "size")) return .size;
    if (std.mem.eql(u8, name, "bench")) return .bench;
    if (std.mem.eql(u8, name, "clean")) return .clean;
    if (std.mem.eql(u8, name, "check")) return .check;
    if (std.mem.eql(u8, name, "emit-llvm")) return .emit_llvm;
    if (std.mem.eql(u8, name, "emit-obj")) return .emit_obj;
    if (std.mem.eql(u8, name, "help")) return .help;
    return null;
}

fn commandName(command: Command) []const u8 {
    return switch (command) {
        .new => "new",
        .build => "build",
        .run => "run",
        .verify => "verify",
        .inspect => "inspect",
        .size => "size",
        .bench => "bench",
        .clean => "clean",
        .check => "check",
        .emit_llvm => "emit-llvm",
        .emit_obj => "emit-obj",
        .help => "help",
    };
}
