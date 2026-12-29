//! A small, dependency-free command-line option parser.
//!
//! The parser is *declarative*: a caller lists the options it accepts in a
//! `Spec` table and reads the result by `id`. Adding an option is one table
//! entry rather than another branch in a hand-written loop, and the same
//! implementation serves `kync` and `kyn-build`, which previously carried two
//! divergent hand-rolled parsers (one of which reported failures as raw Zig
//! error names).
//!
//! Deliberately not implemented, because no current caller needs them and an
//! unused parser is a place for silent bugs to live:
//!
//! - `--name=value` and `-ovalue` joined forms (both CLIs spell `-o value`);
//! - clusterded short flags (`-abc`) and a combined `-h`/`--help` family;
//! - subcommand routing (`kync` parses its command word itself, before this
//!   parser sees the rest).
//!
//! Repeating an option is implemented, but opt-in: a `Spec` with
//! `repeatable = true` collects every occurrence in argv order and reads it
//! back with `Parsed.valuesFor`, while a plain `.value` option keeps the last
//! value, which is what the single-valued options rely on. A `.flag` cannot be
//! repeatable -- its value is its presence -- and a table that marks one is
//! refused as a caller bug rather than silently ignored.
//!
//! Adding anything else above is a separate increment with its own fixtures.

const std = @import("std");

/// Whether an option carries a value.
pub const Arity = enum {
    /// A presence-only option: `--keep-ir`.
    flag,
    /// An option that consumes the following argument: `-o path`.
    value,
};

/// One accepted option.
///
/// At least one of `long`/`short` must be present; `long` is spelled without
/// the leading `--` and `short` without the leading `-`. `id` is the caller's
/// handle for reading the result and must be unique within a table -- both
/// properties are pinned by unit tests rather than by types, because making
/// them types would force callers into a comptime-verifiable shape for no
/// benefit at this size.
pub const Spec = struct {
    long: ?[]const u8 = null,
    short: ?[]const u8 = null,
    arity: Arity = .flag,
    id: u16,
    /// When true, every occurrence of this `.value` option is kept in argv
    /// order and read back with `Parsed.valuesFor`, instead of the last one
    /// winning. For options that name a set of things (link inputs such as
    /// `--lib`). Meaningless on a `.flag` -- a flag's value is its presence --
    /// so the parse refuses a spec that combines them.
    repeatable: bool = false,
};

/// What happens at the `--` terminator.
pub const Trailing = enum {
    /// `--` and everything after it are unexpected positional arguments. For a
    /// command whose argument list is fully described by the spec.
    reject,
    /// Everything after `--` is captured verbatim in `Parsed.trailing` and is
    /// not inspected again. For `kync run`, where the tail is the program's own
    /// argument vector.
    capture,
};

pub const FailureKind = enum {
    unknown_option,
    missing_value,
    unexpected_positional,
    /// A spec table error: `repeatable` on a `.flag`. This reports a bug in the
    /// caller's table, not a mistake in `argv`, but it surfaces through the
    /// same channel so no caller can silently ignore it.
    bad_spec,
};

/// Why a parse failed, and which argument caused it.
pub const Failure = struct {
    kind: FailureKind,
    /// The offending token, as it appeared in `argv`. For `missing_value` this
    /// is the option that wanted one, not the (absent) value. For `bad_spec`
    /// this is the option's primary spelling, taken from the spec table rather
    /// than from `argv`.
    argument: []const u8,
    /// The spec the failure refers to, when one matched: a `missing_value` names
    /// the option, an `unknown_option` names nothing.
    spec_id: ?u16 = null,

    /// Renders the failure as a one-line message, without a trailing newline or
    /// a program prefix, so each caller can format it in its own voice.
    pub fn message(self: Failure, buffer: []u8) []const u8 {
        return switch (self.kind) {
            .unknown_option => std.fmt.bufPrint(buffer, "unknown option '{s}'", .{self.argument}) catch "unknown option",
            .missing_value => std.fmt.bufPrint(buffer, "option '{s}' needs a value", .{self.argument}) catch "option needs a value",
            .unexpected_positional => std.fmt.bufPrint(buffer, "unexpected argument '{s}'", .{self.argument}) catch "unexpected argument",
            .bad_spec => std.fmt.bufPrint(buffer, "internal: option '{s}' is repeatable but takes no value", .{self.argument}) catch "internal: bad option spec",
        };
    }
};

/// The result of a successful parse.
pub const Parsed = struct {
    specs: []const Spec,
    /// Parallel to `specs`: the value supplied for a `.value` option, or null.
    /// For a repeated non-repeatable option this is the last value; for a
    /// repeatable option it is the first one (see `valuesFor` for all).
    values: []const ?[]const u8,
    /// Parallel to `specs`: every value supplied for a repeatable option, in
    /// argv order. Empty for an option that did not appear and for a
    /// non-repeatable one (whose occurrences are governed by `values`).
    lists: []const []const []const u8,
    /// Parallel to `specs`: whether the option appeared at all. Kept separately
    /// from `values` so a flag and a value option read the same way.
    seen: []const bool,
    /// Arguments that matched no option, in order.
    positionals: []const []const u8,
    /// The tail after `--`, when `Trailing.capture` was in effect.
    trailing: []const []const u8,

    fn indexOf(self: Parsed, id: u16) ?usize {
        for (self.specs, 0..) |spec, i| {
            if (spec.id == id) return i;
        }
        return null;
    }

    /// Whether the option with `id` appeared. False for an id the table does
    /// not declare, so a typo in a caller is a plain "not supplied" rather than
    /// an out-of-bounds read.
    pub fn has(self: Parsed, id: u16) bool {
        const i = self.indexOf(id) orelse return false;
        return self.seen[i];
    }

    /// The value supplied for the option with `id`, or null when it did not
    /// appear. For a repeatable option this is its first value; a caller that
    /// wants all of them reads `valuesFor`.
    pub fn value(self: Parsed, id: u16) ?[]const u8 {
        const i = self.indexOf(id) orelse return null;
        return self.values[i];
    }

    /// Every value supplied for the repeatable option with `id`, in argv order.
    /// Empty when the option did not appear, and also for an id the table does
    /// not declare -- the same forgiving reading as `has`/`value`.
    pub fn valuesFor(self: Parsed, id: u16) []const []const u8 {
        const i = self.indexOf(id) orelse return &.{};
        return self.lists[i];
    }
};

pub const Outcome = union(enum) {
    parsed: Parsed,
    failure: Failure,
};

/// Parses `argv`, which includes the program name at index 0. The program name
/// is skipped; it is never interpreted as an option or a positional.
///
/// Every returned slice aliases `argv`; only the per-spec bookkeeping and the
/// positional/trailing lists are allocated, and they live in `allocator`.
pub fn parse(allocator: std.mem.Allocator, argv: []const []const u8) error{OutOfMemory}!Outcome {
    return parseWith(allocator, argv, &.{}, .reject);
}

/// The full form: `specs` declares the accepted options and `trailing` decides
/// what `--` means.
pub fn parseWith(
    allocator: std.mem.Allocator,
    argv: []const []const u8,
    specs: []const Spec,
    trailing: Trailing,
) error{OutOfMemory}!Outcome {
    // A table that marks a `.flag` repeatable is a caller bug; refusing it here
    // turns it into the same visible usage failure as everything else rather
    // than a silent no-op. The primary spelling names it.
    for (specs) |spec| {
        if (spec.repeatable and spec.arity != .value) return .{ .failure = .{
            .kind = .bad_spec,
            .argument = spec.long orelse spec.short orelse "?",
        } };
    }

    const values = try allocator.alloc(?[]const u8, specs.len);
    @memset(values, null);
    const seen = try allocator.alloc(bool, specs.len);
    @memset(seen, false);
    var lists = try allocator.alloc(std.ArrayList([]const u8), specs.len);
    for (lists) |*list| list.* = .empty;
    var positionals: std.ArrayList([]const u8) = .empty;
    var tail: std.ArrayList([]const u8) = .empty;

    var i: usize = 1; // argv[0] is the program name.
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];

        if (std.mem.eql(u8, arg, "--")) {
            const rest = argv[i + 1 ..];
            switch (trailing) {
                .capture => try tail.appendSlice(allocator, rest),
                .reject => if (rest.len > 0) return .{ .failure = .{
                    .kind = .unexpected_positional,
                    .argument = rest[0],
                } },
            }
            break;
        }

        if (isLongOption(arg)) {
            const name = arg[2..];
            const slot = findLong(specs, name) orelse return .{ .failure = .{
                .kind = .unknown_option,
                .argument = arg,
            } };
            seen[slot] = true;
            if (specs[slot].arity == .value) {
                if (i + 1 >= argv.len) return .{ .failure = .{
                    .kind = .missing_value,
                    .argument = arg,
                    .spec_id = specs[slot].id,
                } };
                i += 1;
                try recordValue(allocator, &values[slot], &lists[slot], specs[slot].repeatable, argv[i]);
            }
            continue;
        }

        if (isShortOption(arg)) {
            const slot = findShort(specs, arg[1..]) orelse return .{ .failure = .{
                .kind = .unknown_option,
                .argument = arg,
            } };
            seen[slot] = true;
            if (specs[slot].arity == .value) {
                if (i + 1 >= argv.len) return .{ .failure = .{
                    .kind = .missing_value,
                    .argument = arg,
                    .spec_id = specs[slot].id,
                } };
                i += 1;
                try recordValue(allocator, &values[slot], &lists[slot], specs[slot].repeatable, argv[i]);
            }
            continue;
        }

        // Anything else beginning with `-` looks like an option but matches no
        // spec: a lone `-`, a clustered `-vv`, or a joined `--name=value`.
        // Rejecting it is what both CLIs did before this module existed, and it
        // is more honest than silently treating it as a positional file name.
        if (arg.len > 0 and arg[0] == '-') return .{ .failure = .{
            .kind = .unknown_option,
            .argument = arg,
        } };

        try positionals.append(allocator, arg);
    }

    const list_slices = try allocator.alloc([]const []const u8, specs.len);
    for (lists, list_slices, 0..) |*list, *slice, index| {
        if (specs[index].repeatable) {
            slice.* = try list.toOwnedSlice(allocator);
        } else {
            // A non-repeatable slot never appends, so there is nothing to
            // deinit; doing it unconditionally keeps the cleanup honest if the
            // rule ever changes.
            list.deinit(allocator);
            slice.* = &.{};
        }
    }
    allocator.free(lists);

    return .{ .parsed = .{
        .specs = specs,
        .values = values,
        .lists = list_slices,
        .seen = seen,
        .positionals = try positionals.toOwnedSlice(allocator),
        .trailing = try tail.toOwnedSlice(allocator),
    } };
}

/// Stores one occurrence of a value option. A repeatable option appends to its
/// list and keeps `single` at the first value (so `value()` stays meaningful);
/// a non-repeatable one overwrites, which is the last-value-wins rule the
/// single-valued options rely on.
fn recordValue(
    allocator: std.mem.Allocator,
    single: *?[]const u8,
    list: *std.ArrayList([]const u8),
    repeatable: bool,
    value: []const u8,
) !void {
    if (repeatable) {
        try list.append(allocator, value);
        // `value()` stays meaningful for a repeatable option: it reports the
        // first occurrence, and `valuesFor()` reports all of them.
        if (single.* == null) single.* = value;
        return;
    }
    single.* = value;
}

/// `--name`. A bare `--` is the terminator and is handled before this.
fn isLongOption(arg: []const u8) bool {
    return arg.len > 2 and std.mem.startsWith(u8, arg, "--");
}

/// `-x` with exactly one character after the dash. `-` alone and `-abc` are
/// *not* options: the language has no notion of a lone `-` (stdin) or of
/// clustered short flags, and treating them as unknown is more honest than
/// silently inventing a meaning.
fn isShortOption(arg: []const u8) bool {
    return arg.len == 2 and arg[0] == '-';
}

fn findLong(specs: []const Spec, name: []const u8) ?usize {
    for (specs, 0..) |spec, i| {
        const long = spec.long orelse continue;
        if (std.mem.eql(u8, long, name)) return i;
    }
    return null;
}

fn findShort(specs: []const Spec, name: []const u8) ?usize {
    for (specs, 0..) |spec, i| {
        const short = spec.short orelse continue;
        if (std.mem.eql(u8, short, name)) return i;
    }
    return null;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

const TestOpt = enum(u16) {
    output,
    profile,
    verbose,
};

const test_specs = [_]Spec{
    .{ .short = "o", .arity = .value, .id = @backingInt(TestOpt.output) },
    .{ .long = "profile", .arity = .value, .id = @backingInt(TestOpt.profile) },
    .{ .long = "verbose", .arity = .flag, .id = @backingInt(TestOpt.verbose) },
};

/// A second table exercises `Spec.repeatable` without changing the semantics
/// the other tests pin: `--lib` collects every occurrence, `--verbose` stays a
/// plain flag.
const RepeatOpt = enum(u16) {
    lib,
    verbose,
};

const repeat_specs = [_]Spec{
    .{ .long = "lib", .arity = .value, .repeatable = true, .id = @backingInt(RepeatOpt.lib) },
    .{ .long = "verbose", .arity = .flag, .id = @backingInt(RepeatOpt.verbose) },
};

fn expectParsed(outcome: Outcome) !Parsed {
    return switch (outcome) {
        .parsed => |p| p,
        .failure => |f| {
            var buf: [128]u8 = undefined;
            std.debug.print("unexpected parse failure: {s}\n", .{f.message(&buf)});
            return error.TestUnexpectedFailure;
        },
    };
}

fn expectFailure(outcome: Outcome, kind: FailureKind, argument: []const u8) !void {
    switch (outcome) {
        .parsed => return error.TestExpectedFailure,
        .failure => |f| {
            try testing.expectEqual(kind, f.kind);
            try testing.expectEqualStrings(argument, f.argument);
        },
    }
}

test "parses short and long value options and a flag" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "-o", "out.bin", "--profile", "safe", "--verbose" };
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .reject));

    try testing.expectEqualStrings("out.bin", parsed.value(@backingInt(TestOpt.output)).?);
    try testing.expectEqualStrings("safe", parsed.value(@backingInt(TestOpt.profile)).?);
    try testing.expect(parsed.has(@backingInt(TestOpt.verbose)));
    try testing.expectEqual(@as(usize, 0), parsed.positionals.len);
}

test "the program name is never read as an option or a positional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A program named like an option must not be interpreted as one.
    const argv = [_][]const u8{ "--verbose", "file.kyn" };
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .reject));
    try testing.expect(!parsed.has(@backingInt(TestOpt.verbose)));
    try testing.expectEqual(@as(usize, 1), parsed.positionals.len);
    try testing.expectEqualStrings("file.kyn", parsed.positionals[0]);
}

test "an absent option reads as absent, and an unknown id does not crash" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{"prog"};
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .reject));
    try testing.expect(!parsed.has(@backingInt(TestOpt.verbose)));
    try testing.expectEqual(@as(?[]const u8, null), parsed.value(@backingInt(TestOpt.profile)));
    // An id the table never declares: "not supplied", never a panic.
    try testing.expect(!parsed.has(999));
    try testing.expectEqual(@as(?[]const u8, null), parsed.value(999));
}

test "an unknown option names itself in the failure" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "--nope" };
    try expectFailure(try parseWith(a, &argv, &test_specs, .reject), .unknown_option, "--nope");

    var buf: [128]u8 = undefined;
    const f: Failure = .{ .kind = .unknown_option, .argument = "--nope" };
    try testing.expectEqualStrings("unknown option '--nope'", f.message(&buf));
}

test "a value option at the end reports a missing value, naming the option" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The distinction that motivated the module: a hand-rolled parser that just
    // returns `error.MissingValue` cannot tell the user *which* option it was.
    const argv = [_][]const u8{ "prog", "--profile" };
    const outcome = try parseWith(a, &argv, &test_specs, .reject);
    try expectFailure(outcome, .missing_value, "--profile");
    try testing.expectEqual(
        @as(?u16, @backingInt(TestOpt.profile)),
        outcome.failure.spec_id,
    );

    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "option '--profile' needs a value",
        outcome.failure.message(&buf),
    );
}

test "a short option at the end also reports a missing value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "-o" };
    try expectFailure(try parseWith(a, &argv, &test_specs, .reject), .missing_value, "-o");
}

test "a repeated option keeps the last value" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "--profile", "debug", "--profile", "fast" };
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .reject));
    try testing.expectEqualStrings("fast", parsed.value(@backingInt(TestOpt.profile)).?);
}

test "a repeatable option collects every value in argv order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "--lib", "a.o", "--verbose", "--lib", "b.a", "--lib", "c.o" };
    const parsed = try expectParsed(try parseWith(a, &argv, &repeat_specs, .reject));

    const libs = parsed.valuesFor(@backingInt(RepeatOpt.lib));
    try testing.expectEqual(@as(usize, 3), libs.len);
    try testing.expectEqualStrings("a.o", libs[0]);
    try testing.expectEqualStrings("b.a", libs[1]);
    try testing.expectEqualStrings("c.o", libs[2]);
    try testing.expect(parsed.has(@backingInt(RepeatOpt.verbose)));
    // The position of the option in argv does not reorder the values.
    try testing.expectEqual(@as(usize, 0), parsed.positionals.len);
}

test "value() reads the first occurrence of a repeatable option" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "--lib", "first.o", "--lib", "second.o" };
    const parsed = try expectParsed(try parseWith(a, &argv, &repeat_specs, .reject));
    try testing.expectEqualStrings("first.o", parsed.value(@backingInt(RepeatOpt.lib)).?);
}

test "a repeatable option that does not appear reads as empty, and so does an unknown id" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{"prog"};
    const parsed = try expectParsed(try parseWith(a, &argv, &repeat_specs, .reject));
    try testing.expectEqual(@as(usize, 0), parsed.valuesFor(@backingInt(RepeatOpt.lib)).len);
    try testing.expectEqual(@as(usize, 0), parsed.valuesFor(999).len);
    try testing.expectEqual(@as(?[]const u8, null), parsed.value(@backingInt(RepeatOpt.lib)));
}

test "a repeatable flag is a caller bug and is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bad_specs = [_]Spec{.{ .long = "lib", .arity = .flag, .repeatable = true, .id = 1 }};
    const argv = [_][]const u8{ "prog", "--lib" };
    try expectFailure(try parseWith(a, &argv, &bad_specs, .reject), .bad_spec, "lib");

    var buf: [128]u8 = undefined;
    const f: Failure = .{ .kind = .bad_spec, .argument = "lib" };
    try testing.expectEqualStrings(
        "internal: option 'lib' is repeatable but takes no value",
        f.message(&buf),
    );
}

test "positionals are collected in order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "one", "-o", "x", "two" };
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .reject));
    try testing.expectEqual(@as(usize, 2), parsed.positionals.len);
    try testing.expectEqualStrings("one", parsed.positionals[0]);
    try testing.expectEqualStrings("two", parsed.positionals[1]);
}

test "trailing arguments are captured verbatim and not re-inspected" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The tail belongs to the program being run, so `--verbose` and `-o` after
    // `--` must not be consumed as options of the parser itself.
    const argv = [_][]const u8{ "prog", "--verbose", "--", "--verbose", "-o", "x", "positional" };
    const parsed = try expectParsed(try parseWith(a, &argv, &test_specs, .capture));
    try testing.expect(parsed.has(@backingInt(TestOpt.verbose)));
    // Four tokens follow `--`, and all four belong to the program.
    try testing.expectEqual(@as(usize, 4), parsed.trailing.len);
    try testing.expectEqualStrings("--verbose", parsed.trailing[0]);
    try testing.expectEqualStrings("-o", parsed.trailing[1]);
    try testing.expectEqualStrings("x", parsed.trailing[2]);
    try testing.expectEqualStrings("positional", parsed.trailing[3]);
    try testing.expectEqual(@as(usize, 0), parsed.positionals.len);
}

test "with Trailing.reject, a bare -- with arguments after it is an unexpected positional" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const argv = [_][]const u8{ "prog", "--", "extra" };
    try expectFailure(try parseWith(a, &argv, &test_specs, .reject), .unexpected_positional, "extra");

    // A trailing `--` with nothing after it is harmless.
    const empty = [_][]const u8{ "prog", "--" };
    const parsed = try expectParsed(try parseWith(a, &empty, &test_specs, .reject));
    try testing.expectEqual(@as(usize, 0), parsed.positionals.len);
}

test "a lone dash and clustered short flags are unknown options, not positional ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lone = [_][]const u8{ "prog", "-" };
    try expectFailure(try parseWith(a, &lone, &test_specs, .reject), .unknown_option, "-");

    const clustered = [_][]const u8{ "prog", "-vv" };
    try expectFailure(try parseWith(a, &clustered, &test_specs, .reject), .unknown_option, "-vv");
}

test "the joined --name=value form is not accepted" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Documented as out of scope: accepting it would make `--profile=safe` and
    // `--profile safe` two spellings to test, and no caller writes the first.
    const argv = [_][]const u8{ "prog", "--profile=safe" };
    try expectFailure(try parseWith(a, &argv, &test_specs, .reject), .unknown_option, "--profile=safe");
}

test "spec table invariants: identifiers are unique and options are reachable" {
    // A duplicate id would make `has`/`value` read the wrong slot, and an option
    // with neither spelling could never be reached. Both are cheap to pin here
    // and expensive to debug at a call site.
    for (test_specs, 0..) |spec, i| {
        try testing.expect(spec.long != null or spec.short != null);
        if (spec.short) |short| try testing.expectEqual(@as(usize, 1), short.len);
        for (test_specs[i + 1 ..]) |other| {
            try testing.expect(spec.id != other.id);
            if (spec.long != null and other.long != null) {
                try testing.expect(!std.mem.eql(u8, spec.long.?, other.long.?));
            }
            if (spec.short != null and other.short != null) {
                try testing.expect(!std.mem.eql(u8, spec.short.?, other.short.?));
            }
        }
    }
}
