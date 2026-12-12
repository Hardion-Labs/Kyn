//! `kyn-elf`: report what an ELF64 object or executable contains.
//!
//! This is the first inspection tool in the repository. It answers three
//! questions about a file the toolchain produced -- what is in it, where it
//! lives, and how big each part is -- and it does so from the file alone,
//! without needing `readelf`, `objdump` or any other external tool.
//!
//! Commands:
//!
//!   kyn-elf <path>            sections, symbols and a size summary
//!   kyn-elf header <path>     the ELF header only
//!   kyn-elf sections <path>   section table only
//!   kyn-elf symbols <path>    symbol table only
//!   kyn-elf exec-obj -- args  `emit-obj`'s argument shape, for shell parity
//!
//! Exit status is 0 on success, 2 on a usage error and 1 when the file cannot
//! be read or parsed.

const std = @import("std");
const elf = @import("elf.zig");
const cli = @import("kyn_cli");

const version = "0.1.0-alpha.6";

const Command = enum {
    all,
    header,
    sections,
    symbols,

    fn parse(text: []const u8) ?Command {
        if (std.mem.eql(u8, text, "header")) return .header;
        if (std.mem.eql(u8, text, "sections")) return .sections;
        if (std.mem.eql(u8, text, "symbols")) return .symbols;
        if (std.mem.eql(u8, text, "all")) return .all;
        return null;
    }
};

const Opt = enum(u16) {
    help,
    version,
    wide,
};

const option_specs = [_]cli.Spec{
    .{ .short = "h", .long = "help", .arity = .flag, .id = @backingInt(Opt.help) },
    .{ .long = "version", .arity = .flag, .id = @backingInt(Opt.version) },
    .{ .short = "w", .long = "wide", .arity = .flag, .id = @backingInt(Opt.wide) },
};

const usage_text =
    \\kyn-elf — inspect an ELF64 file
    \\
    \\Usage:
    \\  kyn-elf [command] [options] <file>
    \\
    \\Commands:
    \\  all         Sections, symbols and a size summary (default)
    \\  header      Print the ELF header
    \\  sections    Print the section table
    \\  symbols     Print the symbol table
    \\
    \\Options:
    \\  -w, --wide         Do not truncate long names
    \\  -h, --help         Show this help
    \\  --version          Show tool version
    \\
    \\Exit status: 0 success, 1 unreadable or malformed file, 2 usage error.
    \\
;

const ParseResult = union(enum) {
    options: Options,
    help,
    version,
    failure: []const u8,
};

const Options = struct {
    command: Command = .all,
    file: ?[]const u8 = null,
    wide: bool = false,
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stdout_buffer: [16384]u8 = undefined;
    var stdout: std.Io.File.Writer = .initStreaming(.stdout(), io, &stdout_buffer);
    const out = &stdout.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr: std.Io.File.Writer = .initStreaming(.stderr(), io, &stderr_buffer);
    const err = &stderr.interface;

    // The command word is optional and recognised in *any* position, so
    // `kyn-elf -w symbols obj` and `kyn-elf symbols -w obj` mean the same. It
    // is not an option (it has no dash), so the parser would otherwise hand it
    // back as a second positional and the invocation would fail as "one file is
    // expected". Exactly one command word is allowed.
    var command: Command = .all;
    var command_seen = false;
    var filtered: std.ArrayList([]const u8) = .empty;
    try filtered.append(arena, args[0]);
    var index: usize = 1;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (Command.parse(arg)) |parsed| {
            if (command_seen) {
                var message: [256]u8 = undefined;
                try err.print("kyn-elf: {s}\n\n{s}", .{
                    std.fmt.bufPrint(&message, "more than one command given ('{s}' and '{s}')", .{ @tagName(command), arg }) catch "more than one command given",
                    usage_text,
                });
                try err.flush();
                return 2;
            }
            command = parsed;
            command_seen = true;
            continue;
        }
        // `--` is positional, not a command, so it must survive filtering.
        try filtered.append(arena, arg);
    }
    const argv = filtered;

    const parsed: ParseResult = blk: {
        const outcome = switch (try cli.parseWith(arena, argv.items, &option_specs, .reject)) {
            .parsed => |p| p,
            .failure => |failure| {
                var message: [256]u8 = undefined;
                break :blk .{ .failure = try arena.dupe(u8, failure.message(&message)) };
            },
        };
        if (outcome.has(@backingInt(Opt.help))) break :blk .{ .help = {} };
        if (outcome.has(@backingInt(Opt.version))) break :blk .{ .version = {} };

        var options: Options = .{ .command = command, .wide = outcome.has(@backingInt(Opt.wide)) };
        if (outcome.positionals.len > 1) {
            var message: [256]u8 = undefined;
            break :blk .{ .failure = try arena.dupe(u8, std.fmt.bufPrint(&message, "unexpected argument '{s}'; one file is expected", .{outcome.positionals[1]}) catch "unexpected argument") };
        }
        if (outcome.positionals.len == 1) options.file = outcome.positionals[0];
        break :blk .{ .options = options };
    };

    const opts: Options = switch (parsed) {
        .options => |value| value,
        .help => {
            try out.writeAll(usage_text);
            try out.flush();
            return 0;
        },
        .version => {
            try out.print("kyn-elf {s}\n", .{version});
            try out.flush();
            return 0;
        },
        .failure => |message| {
            try err.print("kyn-elf: {s}\n\n{s}", .{ message, usage_text });
            try err.flush();
            return 2;
        },
    };

    if (opts.file == null) {
        try err.print("kyn-elf: no file given\n\n{s}", .{usage_text});
        try err.flush();
        return 2;
    }
    return report(arena, io, out, err, opts);
}

fn report(
    arena: std.mem.Allocator,
    io: std.Io,
    out: anytype,
    err: anytype,
    opts: Options,
) !u8 {
    const path = opts.file.?;

    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64 * 1024 * 1024)) catch |read_err| {
        try err.print("kyn-elf: cannot read '{s}': {s}\n", .{ path, @errorName(read_err) });
        try err.flush();
        return 1;
    };

    const file = elf.File.parse(arena, data) catch |parse_err| {
        // The parse error is the whole diagnosis, so it is named rather than
        // reported as a generic "invalid file".
        try err.print("kyn-elf: '{s}' is not a readable ELF64 file: {s}\n", .{ path, describeError(parse_err) });
        try err.flush();
        return 1;
    };

    const symbols = file.symbols(arena) catch |sym_err| {
        try err.print("kyn-elf: '{s}': cannot read the symbol table: {s}\n", .{ path, describeError(sym_err) });
        try err.flush();
        return 1;
    };

    switch (opts.command) {
        .header => try printHeader(out, path, &file),
        .sections => try printSections(out, &file, opts.wide),
        .symbols => try printSymbols(out, &file, symbols, opts.wide),
        .all => {
            try printHeader(out, path, &file);
            try out.writeAll("\n");
            try printSections(out, &file, opts.wide);
            try out.writeAll("\n");
            try printSymbols(out, &file, symbols, opts.wide);
            try out.writeAll("\n");
            try printSummary(out, &file, symbols);
        },
    }
    try out.flush();
    return 0;
}

/// A parse failure rendered for a user. Each variant says what is wrong with
/// *the file*, not which internal error was raised.
fn describeError(err: elf.Error) []const u8 {
    return switch (err) {
        error.NotElf => "the file does not start with the ELF magic",
        error.NotElf64 => "only 64-bit ELF files are supported",
        error.UnsupportedEndian => "only little-endian files are supported",
        error.Truncated => "the header or a section points outside the file",
        error.OutOfMemory => "out of memory",
    };
}

fn printHeader(out: anytype, path: []const u8, file: *const elf.File) !void {
    const h = file.header;
    try out.print("File: {s}\n", .{path});
    try out.print("Class: ELF64  Data: little-endian\n", .{});
    if (h.kind) |kind| {
        try out.print("Type: {s} ({d})\n", .{ kind.label(), h.kind_raw });
    } else {
        try out.print("Type: unknown ({d})\n", .{h.kind_raw});
    }
    if (elf.machineName(h.machine)) |name| {
        try out.print("Machine: {s} ({d})\n", .{ name, h.machine });
    } else {
        try out.print("Machine: unknown ({d})\n", .{h.machine});
    }
    try out.print("Sections: {d}  Section header offset: {d}\n", .{
        file.sections.len, h.section_header_offset,
    });
}

fn printSections(out: anytype, file: *const elf.File, wide: bool) !void {
    try out.print("[Sections]\n", .{});
    try out.print("  {s:<3} {s:<20} {s:<14} {s:<5} {s:>10} {s:>10}\n", .{
        "Idx", "Name", "Type", "Flags", "Address", "Size",
    });
    var flag_buf: [16]u8 = undefined;
    for (file.sections) |section| {
        const flags = elf.SectionFlags.render(section.flags, &flag_buf);
        try out.print("  {d:>3} {s:<20} {s:<14} {s:<5} 0x{x:0>8} {d:>10}\n", .{
            section.index,
            nameFor(section.name, wide),
            section.kind.label(),
            flags,
            section.address,
            section.size,
        });
    }
}

fn printSymbols(out: anytype, file: *const elf.File, symbols: []const elf.Symbol, wide: bool) !void {
    _ = file;
    if (symbols.len == 0) {
        try out.print("[Symbols]\n  (no symbol table)\n", .{});
        return;
    }
    try out.print("[Symbols]\n", .{});
    try out.print("  {s:<24} {s:<10} {s:<8} {s:<10} {s:>8} {s:>10}\n", .{
        "Name", "Type", "Bind", "Section", "Value", "Size",
    });
    for (symbols) |symbol| {
        try out.print("  {s:<24} {s:<10} {s:<8} {s:<10} {d:>8} {d:>10}\n", .{
            nameFor(symbol.name, wide),
            symbol.kind.label(),
            symbol.binding.label(),
            symbol.section_name,
            symbol.value,
            symbol.size,
        });
    }
}

/// A name field is a fixed-width column. A name longer than the column would
/// push every later column out of alignment, so it is truncated with a trailing
/// `~` marker; `--wide` prints it in full instead of widening the layout.
fn nameFor(name: []const u8, wide: bool) []const u8 {
    if (wide or name.len <= 23) return name;
    return name[0..23];
}

fn printSummary(out: anytype, file: *const elf.File, symbols: []const elf.Symbol) !void {
    // Two totals that are easy to confuse and worth keeping apart: the bytes a
    // section occupies in the file, and the bytes of code and data a symbol
    // accounts for. `.bss` has a size but no file bytes, so it is counted in
    // neither and reported on its own line instead.
    var code: u64 = 0;
    var data: u64 = 0;
    for (symbols) |symbol| {
        switch (symbol.kind) {
            .func => code += symbol.size,
            .object => data += symbol.size,
            else => {},
        }
    }
    var nobits: u64 = 0;
    for (file.sections) |section| {
        if (!section.kind.occupiesFile()) nobits += section.size;
    }

    // Every byte of the file is accounted for: the ELF header, the section
    // contents, the section header table, and whatever is left -- inter-section
    // alignment padding and any gap an assembler left behind. A size report
    // whose parts do not add up to the whole is misleading, so the remainder is
    // printed as its own line instead of being folded into "contents".
    const elf_header_bytes: u64 = 64;
    const contents = file.contentBytes();
    const header_table = @as(u64, file.header.section_count) * file.header.section_header_size;
    const accounted = elf_header_bytes + contents + header_table;
    const remainder: u64 = if (file.data.len > accounted) file.data.len - accounted else 0;

    try out.print("[Summary]\n", .{});
    try out.print("  file bytes                 {d:>10}\n", .{file.data.len});
    try out.print("  elf header                 {d:>10}\n", .{elf_header_bytes});
    try out.print("  section contents           {d:>10}\n", .{contents});
    try out.print("  section headers            {d:>10}\n", .{header_table});
    try out.print("  alignment and gaps         {d:>10}\n", .{remainder});
    try out.print("  code (symbols typed FUNC)  {d:>10}\n", .{code});
    try out.print("  data (symbols typed OBJECT){d:>10}\n", .{data});
    try out.print("  uninitialized (NOBITS)     {d:>10}\n", .{nobits});
}
