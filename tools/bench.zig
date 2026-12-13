//! Repeated timed runs of a program, with a stable report format.
//!
//! `kyn run` answers "does it work". This answers "how long does it take, and
//! is that number trustworthy", which is a different question with a different
//! failure mode: a single timing is almost always wrong, because the first run
//! pays for cold caches and page faults, and because a scheduler that preempts
//! during one run moves that run and not the others.
//!
//! Three decisions follow from that, and they are the whole design:
//!
//! 1. **Report the distribution, not one number.** With `n` runs there is a
//!    minimum, a median, a maximum and a spread. The minimum is the closest
//!    thing to the cost of the work when nothing interfered; the median is
//!    what a typical run costs; the difference between them is how much the
//!    environment got in the way. Printing only the mean hides all three.
//! 2. **Measure what the OS can actually attribute.** Wall time includes time
//!    the process was not running. Where the platform can report the child's
//!    own CPU time, that is measured too and reported next to the wall time, so
//!    a noisy machine is visible rather than merely disappointing.
//! 3. **Keep the format stable.** The report is parsed by people and, later, by
//!    scripts comparing one build against another. Column meanings do not move
//!    between runs.
//!
//! This module contains no process-spawning and no clock reads. It takes the
//! samples it is given and turns them into statistics and a report, which is
//! what makes it testable without timing anything.

const std = @import("std");

/// One measured run.
pub const Sample = struct {
    /// Elapsed wall time for the run.
    wall_ns: u64,
    /// CPU time the child process consumed, when the platform reported it.
    /// `null` means "not available here", never "zero".
    cpu_ns: ?u64 = null,
};

pub const Error = error{
    /// No samples were supplied; there is nothing to summarize.
    NoSamples,
} || std.mem.Allocator.Error;

/// A summary of one batch of runs.
pub const Statistics = struct {
    count: usize,
    /// Fastest observed run. Closest to the cost of the work itself.
    min_ns: u64,
    /// Slowest observed run. Its distance from `min_ns` is the noise floor.
    max_ns: u64,
    /// Middle value: the lower of the two middle samples for an even count.
    /// Deliberately not the mean, which one slow run drags arbitrarily.
    median_ns: u64,
    /// Arithmetic mean, printed because it is what most people expect to see
    /// and because comparing it with the median shows skew.
    mean_ns: u64,
    /// `max_ns - min_ns`, the spread. A large spread means the timings do not
    /// describe the program so much as the machine.
    spread_ns: u64,
    /// Number of samples that carried CPU time.
    cpu_samples: usize,
    /// Fastest CPU time observed, when available.
    cpu_min_ns: ?u64,
    /// Median CPU time observed, when available.
    cpu_median_ns: ?u64,
};

/// Summarizes the samples. `samples` is not modified.
///
/// A copy is sorted, because the caller's order is the run order and that is
/// worth keeping (a monotonic drift across runs is a fact about the run, not
/// about this function).
pub fn summarize(arena: std.mem.Allocator, samples: []const Sample) Error!Statistics {
    if (samples.len == 0) return error.NoSamples;

    // Fill first, then sort. Sorting before filling sorted uninitialized
    // memory and then overwrote it, which the overflow panic in a test caught:
    // the "maximum" was whatever garbage had been in the allocation.
    const walls = try arena.alloc(u64, samples.len);
    for (samples, 0..) |sample, index| walls[index] = sample.wall_ns;
    std.mem.sort(u64, walls, {}, std.sort.asc(u64));

    var total: u64 = 0;
    for (walls) |wall| total += wall;

    var cpu_count: usize = 0;
    var cpu_values = try arena.alloc(u64, samples.len);
    for (samples) |sample| {
        if (sample.cpu_ns) |cpu| {
            cpu_values[cpu_count] = cpu;
            cpu_count += 1;
        }
    }

    var cpu_min: ?u64 = null;
    var cpu_median: ?u64 = null;
    if (cpu_count > 0) {
        const cpus = cpu_values[0..cpu_count];
        std.mem.sort(u64, cpus, {}, std.sort.asc(u64));
        cpu_min = cpus[0];
        cpu_median = cpus[(cpu_count - 1) / 2];
    }

    return .{
        .count = samples.len,
        .min_ns = walls[0],
        .max_ns = walls[walls.len - 1],
        .median_ns = walls[(walls.len - 1) / 2],
        .mean_ns = total / samples.len,
        .spread_ns = walls[walls.len - 1] - walls[0],
        .cpu_samples = cpu_count,
        .cpu_min_ns = cpu_min,
        .cpu_median_ns = cpu_median,
    };
}

/// Formats nanoseconds as a fixed-width, unit-scaled string.
///
/// One unit is chosen for the whole batch rather than per value, so a column of
/// numbers can be compared by eye: `[1200 µs, 1300 µs]` reads better than
/// `[1.2 ms, 1.3 ms]` only in that it keeps the magnitudes on one scale, and
/// mixing units inside a column is how a 10x regression looks like a 1x one.
pub fn formatScaled(buffer: []u8, value_ns: u64, unit_ns: u64, unit: []const u8) []const u8 {
    if (unit_ns == 0) return std.fmt.bufPrint(buffer, "{d} ns", .{value_ns}) catch "?";
    // Three significant decimals at most: more would imply a precision the
    // clock does not have, and fewer would hide a small but real change.
    const whole = value_ns / unit_ns;
    if (whole >= 100) {
        return std.fmt.bufPrint(buffer, "{d} {s}", .{ whole, unit }) catch "?";
    }
    const thousandths = (value_ns % unit_ns) * 1000 / unit_ns;
    return std.fmt.bufPrint(buffer, "{d}.{d:0>3} {s}", .{ whole, thousandths, unit }) catch "?";
}

/// The largest unit in which `largest_ns` still has a whole part, so every
/// value in a batch is printed on the same scale.
pub fn chooseUnit(largest_ns: u64) struct { unit_ns: u64, name: []const u8 } {
    const ns_per_us = 1_000;
    const ns_per_ms = 1_000_000;
    const ns_per_s = 1_000_000_000;
    if (largest_ns >= ns_per_s) return .{ .unit_ns = ns_per_s, .name = "s" };
    if (largest_ns >= ns_per_ms) return .{ .unit_ns = ns_per_ms, .name = "ms" };
    if (largest_ns >= ns_per_us) return .{ .unit_ns = ns_per_us, .name = "µs" };
    return .{ .unit_ns = 1, .name = "ns" };
}

/// The stable report.
///
/// Shape:
///
///     Bench: <name> (n runs)
///       wall    min <a>  median <b>  mean <c>  max <d>
///       cpu     min <e>  median <f>            (or "unavailable")
///       spread  <g> (<p>% of median)
///
/// `spread` as a percentage is the part that matters: an absolute spread means
/// nothing without the magnitude next to it.
pub fn printReport(
    out: anytype,
    name: []const u8,
    stats: Statistics,
) !void {
    const unit = chooseUnit(stats.max_ns);

    var buffers: [6][32]u8 = undefined;

    try out.print("Bench: {s} ({d} run{s})\n", .{
        name, stats.count, if (stats.count == 1) "" else "s",
    });
    try out.print("  wall    min {s:>12}  median {s:>12}  mean {s:>12}  max {s:>12}\n", .{
        formatScaled(&buffers[0], stats.min_ns, unit.unit_ns, unit.name),
        formatScaled(&buffers[1], stats.median_ns, unit.unit_ns, unit.name),
        formatScaled(&buffers[2], stats.mean_ns, unit.unit_ns, unit.name),
        formatScaled(&buffers[3], stats.max_ns, unit.unit_ns, unit.name),
    });

    if (stats.cpu_min_ns) |cpu_min| {
        const cpu_median = stats.cpu_median_ns orelse cpu_min;
        try out.print("  cpu     min {s:>12}  median {s:>12}\n", .{
            formatScaled(&buffers[4], cpu_min, unit.unit_ns, unit.name),
            formatScaled(&buffers[5], cpu_median, unit.unit_ns, unit.name),
        });
    } else {
        // Saying "unavailable" is the honest answer; printing 0 would read as
        // "the program used no CPU", which is never true.
        try out.print("  cpu     unavailable on this platform\n", .{});
    }

    // Percent of the median. When the median is zero the ratio is undefined,
    // and a fabricated number there would be worse than a dash.
    if (stats.median_ns > 0) {
        const percent = stats.spread_ns * 100 / stats.median_ns;
        try out.print("  spread  {s} ({d}% of median)\n", .{
            formatScaled(&buffers[0], stats.spread_ns, unit.unit_ns, unit.name), percent,
        });
    } else {
        try out.print("  spread  {s} (median is zero)\n", .{
            formatScaled(&buffers[0], stats.spread_ns, unit.unit_ns, unit.name),
        });
    }
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn wallOnly(values: []const u64) []Sample {
    // Test-only helper: the samples live in a fixed array the caller owns.
    const Holder = struct {
        var samples: [8]Sample = undefined;
    };
    std.debug.assert(values.len <= Holder.samples.len);
    for (values, 0..) |value, index| Holder.samples[index] = .{ .wall_ns = value };
    return Holder.samples[0..values.len];
}

test "summarize reports min, median, mean and spread from the sorted values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Deliberately unsorted, and with one slow outlier: the mean must move and
    // the median must not.
    const samples = [_]Sample{
        .{ .wall_ns = 300 },
        .{ .wall_ns = 100 },
        .{ .wall_ns = 200 },
        .{ .wall_ns = 1000 },
    };
    const stats = try summarize(arena, &samples);

    try testing.expectEqual(@as(usize, 4), stats.count);
    try testing.expectEqual(@as(u64, 100), stats.min_ns);
    try testing.expectEqual(@as(u64, 1000), stats.max_ns);
    // Lower middle for an even count: 100, 200, 300, 1000 -> 200.
    try testing.expectEqual(@as(u64, 200), stats.median_ns);
    try testing.expectEqual(@as(u64, 400), stats.mean_ns);
    try testing.expectEqual(@as(u64, 900), stats.spread_ns);
}

test "the median is not the mean when one run is an outlier" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Nine fast runs and one that took ten times as long: a scheduler hiccup.
    // A mean-based report would show a 90% regression that did not happen.
    var samples: [10]Sample = undefined;
    for (&samples, 0..) |*sample, index| {
        sample.* = .{ .wall_ns = if (index == 9) 10_000 else 1_000 };
    }
    const stats = try summarize(arena, &samples);

    try testing.expectEqual(@as(u64, 1_000), stats.median_ns);
    try testing.expectEqual(@as(u64, 1_900), stats.mean_ns);
    try testing.expect(stats.mean_ns > stats.median_ns);
}

test "cpu statistics are computed only from samples that carried them" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const samples = [_]Sample{
        .{ .wall_ns = 500, .cpu_ns = 300 },
        .{ .wall_ns = 600, .cpu_ns = null },
        .{ .wall_ns = 700, .cpu_ns = 200 },
    };
    const stats = try summarize(arena, &samples);

    try testing.expectEqual(@as(usize, 2), stats.cpu_samples);
    try testing.expectEqual(@as(?u64, 200), stats.cpu_min_ns);
    // Sorted CPU values are 200, 300; lower middle is 200.
    try testing.expectEqual(@as(?u64, 200), stats.cpu_median_ns);
    // Wall statistics still use all three samples.
    try testing.expectEqual(@as(usize, 3), stats.count);
    try testing.expectEqual(@as(u64, 700), stats.max_ns);
}

test "with no sample carrying CPU time the cpu fields are null, not zero" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stats = try summarize(arena, wallOnly(&.{ 10, 20 }));
    try testing.expectEqual(@as(usize, 0), stats.cpu_samples);
    try testing.expect(stats.cpu_min_ns == null);
    try testing.expect(stats.cpu_median_ns == null);
}

test "one sample summarizes to itself and has no spread" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stats = try summarize(arena, wallOnly(&.{42}));
    try testing.expectEqual(@as(usize, 1), stats.count);
    try testing.expectEqual(@as(u64, 42), stats.min_ns);
    try testing.expectEqual(@as(u64, 42), stats.median_ns);
    try testing.expectEqual(@as(u64, 42), stats.max_ns);
    try testing.expectEqual(@as(u64, 0), stats.spread_ns);
}

test "an empty batch is an error, not a zero report" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectError(error.NoSamples, summarize(arena, &.{}));
}

test "the caller's sample order is not disturbed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Run order carries information (drift, warm-up) that a caller may want to
    // report; summarize must sort a copy, never the input.
    var samples = [_]Sample{ .{ .wall_ns = 300 }, .{ .wall_ns = 100 }, .{ .wall_ns = 200 } };
    _ = try summarize(arena, &samples);
    try testing.expectEqual(@as(u64, 300), samples[0].wall_ns);
    try testing.expectEqual(@as(u64, 100), samples[1].wall_ns);
    try testing.expectEqual(@as(u64, 200), samples[2].wall_ns);
}

test "formatScaled chooses a scale and keeps three decimals" {
    var buffer: [32]u8 = undefined;

    // 1.5 ms
    try testing.expectEqualStrings("1.500 ms", formatScaled(&buffer, 1_500_000, 1_000_000, "ms"));
    // 250 ns
    try testing.expectEqualStrings("250 ns", formatScaled(&buffer, 250, 1, "ns"));
    // A whole number of microseconds keeps its zeros, so the column aligns.
    try testing.expectEqualStrings("2.000 µs", formatScaled(&buffer, 2_000, 1_000, "µs"));
    // Large values drop the decimals rather than growing the field.
    try testing.expectEqualStrings("1234 ms", formatScaled(&buffer, 1_234_000_000, 1_000_000, "ms"));
}

test "chooseUnit picks the largest unit with a whole part" {
    try testing.expectEqualStrings("ns", chooseUnit(999).name);
    try testing.expectEqualStrings("µs", chooseUnit(1_000).name);
    try testing.expectEqualStrings("ms", chooseUnit(1_000_000).name);
    try testing.expectEqualStrings("s", chooseUnit(1_000_000_000).name);
    // Just below a boundary stays in the smaller unit, so 999.9 µs does not
    // print as 0.999 ms.
    try testing.expectEqual(@as(u64, 1_000), chooseUnit(999_999).unit_ns);
}

test "the report prints every statistic and names an unavailable cpu time" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stats = try summarize(arena, wallOnly(&.{ 1_000_000, 2_000_000 }));

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try printReport(&writer, "demo", stats);
    const text = writer.buffered();

    try testing.expect(std.mem.startsWith(u8, text, "Bench: demo (2 runs)\n"));
    try testing.expect(std.mem.indexOf(u8, text, "wall") != null);
    // Two samples: the lower middle is the minimum, so the median column shows
    // 1 ms while the mean shows 1.5 ms. Asserting the mean's value under the
    // median's name is exactly the confusion this report exists to avoid.
    try testing.expect(std.mem.indexOf(u8, text, "median     1.000 ms") != null);
    try testing.expect(std.mem.indexOf(u8, text, "mean     1.500 ms") != null);
    // No CPU sample was supplied, and the report must say so rather than 0.
    try testing.expect(std.mem.indexOf(u8, text, "cpu     unavailable") != null);
    try testing.expect(std.mem.indexOf(u8, text, "% of median") != null);
}

test "a single run is reported in the singular" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const stats = try summarize(arena, wallOnly(&.{500}));
    var buffer: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try printReport(&writer, "once", stats);
    try testing.expect(std.mem.startsWith(u8, writer.buffered(), "Bench: once (1 run)\n"));
}

test "cpu values are printed when present" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const samples = [_]Sample{
        .{ .wall_ns = 2_000_000, .cpu_ns = 1_500_000 },
        .{ .wall_ns = 2_100_000, .cpu_ns = 1_600_000 },
    };
    const stats = try summarize(arena, &samples);
    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try printReport(&writer, "withcpu", stats);
    const text = writer.buffered();
    try testing.expect(std.mem.indexOf(u8, text, "cpu     min") != null);
    try testing.expect(std.mem.indexOf(u8, text, "unavailable") == null);
}
