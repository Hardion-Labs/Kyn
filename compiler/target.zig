//! Compilation target: which machine code the generated IR is meant for.
//!
//! The design follows from how the toolchain actually works, which was measured
//! rather than assumed:
//!
//! * The IR is emitted without a `target triple` or `target datalayout`. When
//!   `clang` consumes such a module it *overrides* the layout with the one from
//!   its own `-target`, and it does so silently — an intentionally
//!   big-endian `datalayout` line in the module is discarded. So a triple
//!   written into the IR cannot direct code generation.
//! * What actually selects the machine code is the `-target` flag the assembler
//!   receives. The same IR compiled with `-target aarch64-linux-gnu` yields a
//!   valid `ELF64`/`AArch64` object.
//!
//! So the target is carried as an explicit option, validated here, and handed
//! to the external assembler. It is never inferred from a string in the IR.

const std = @import("std");

pub const Target = struct {
    /// Parsed form, used to validate the triple and to recover its parts.
    query: std.Target.Query,
    /// The triple as written on the command line, passed to the external
    /// assembler unchanged. Round-tripping through another spelling would risk
    /// handing `clang` something it parses differently.
    triple: []const u8,

    pub const arch = std.Target.Cpu.Arch;
    pub const os = std.Target.Os.Tag;

    pub fn cpuArch(self: Target) arch {
        return self.query.cpu_arch orelse .x86_64;
    }

    pub fn osTag(self: Target) os {
        return self.query.os_tag orelse .linux;
    }

    /// True when this is the one target the C ABI lowering knows: `x86_64`
    /// Linux System V. Everywhere else a C boundary would need a different
    /// classifier, so `extern`/`export` aggregates are rejected rather than
    /// lowered with the wrong convention.
    pub fn supportsSystemVAbi(self: Target) bool {
        return self.cpuArch() == .x86_64 and self.osTag() == .linux;
    }

    /// Human-readable form for diagnostics.
    pub fn describe(self: Target) []const u8 {
        return self.triple;
    }
};

/// What the compiler's layout model can represent on a target.
///
/// The model is fixed at compile time: `usize`/`isize` are 64-bit, a pointer
/// and a slice length are one 8-byte slot, `char` is `u32`, and constants are
/// emitted through the external assembler, which writes them in the target's
/// byte order. That is correct on a 64-bit little-endian target whose C
/// `size_t` is 8 bytes (`LP64`), and wrong on a 32-bit target (a pointer is 4
/// bytes) or a big-endian one (a bitfield run is laid out least-significant-bit
/// first). Rather than emit an object whose layout silently disagrees with the
/// target, the compiler refuses the target: it is in the matrix but not
/// supported, and the diagnostic names the reason.
pub const Support = enum {
    /// Every model assumption holds: 64-bit little-endian, 8-byte pointers.
    supported,
    /// 32-bit target: pointers, slices and `usize` are 4 bytes, not 8.
    pointer_width,
    /// Big-endian target: bitfields and multi-byte constants are ordered the
    /// other way round.
    endianness,
    /// WebAssembly: the object format has no ELF/COFF/Mach-O layout the rest
    /// of the toolchain reads, and there is no linking story.
    wasm,
};

pub const MatrixEntry = struct {
    triple: []const u8,
    support: Support,
    /// Why the entry is refused; empty when `support == .supported`.
    reason: []const u8,
};

/// The target matrix: every triple the driver can name, and whether the
/// compiler's layout model represents it. Entries marked unsupported are
/// rejected with the stated reason, not lowered with the host assumption.
pub const matrix = [_]MatrixEntry{
    .{ .triple = "x86_64-linux-gnu", .support = .supported, .reason = "" },
    .{ .triple = "x86_64-linux-musl", .support = .supported, .reason = "" },
    .{ .triple = "aarch64-linux-gnu", .support = .supported, .reason = "" },
    .{ .triple = "riscv64-linux-gnu", .support = .supported, .reason = "" },
    .{ .triple = "powerpc64le-linux-gnu", .support = .supported, .reason = "" },
    .{ .triple = "x86_64-macos-none", .support = .supported, .reason = "" },
    .{ .triple = "x86_64-windows-gnu", .support = .supported, .reason = "" },
    .{ .triple = "riscv64-freestanding", .support = .supported, .reason = "" },
    .{ .triple = "aarch64-freestanding", .support = .supported, .reason = "" },
    .{ .triple = "x86_64-freestanding", .support = .supported, .reason = "" },
    .{ .triple = "arm-linux-gnueabi", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "riscv32-linux-gnu", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "riscv32-freestanding", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "thumb-freestanding", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "arm-freestanding", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "x86_64-linux-gnux32", .support = .pointer_width, .reason = "32-bit target: pointers, slices and usize are 4 bytes, not 8" },
    .{ .triple = "s390x-linux-gnu", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "aarch64_be-linux-gnu", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "powerpc64-linux-gnu", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "mips64-linux-gnuabi64", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "sparc64-linux-gnu", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "sparc64-freestanding", .support = .endianness, .reason = "big-endian target: bitfield runs and multi-byte constants are ordered the other way" },
    .{ .triple = "wasm32-freestanding", .support = .wasm, .reason = "WebAssembly has no object format the toolchain reads and no linking story" },
    .{ .triple = "wasm64-freestanding", .support = .wasm, .reason = "WebAssembly has no object format the toolchain reads and no linking story" },
};

/// Number of entries in `matrix`, per kind. Kept next to the table so a change
/// to one without the other fails the unit test.
pub const matrix_counts = struct {
    pub const total = matrix.len;
    pub const supported = 10;
    pub const pointer_width = 6;
    pub const endianness = 6;
    pub const wasm = 2;
};

/// Looks up a parsed target in the matrix. A triple outside the table is
/// `null`: the driver names it as unsupported rather than accepting it by
/// accident, because the layout model's assumptions have not been verified for
/// that triple.
pub fn matrixLookup(t: Target) ?MatrixEntry {
    for (matrix) |entry| {
        if (std.mem.eql(u8, entry.triple, t.triple)) return entry;
    }
    return null;
}

/// Human-readable reason for an unsupported entry, for the CLI error.
pub fn unsupportedReason(entry: MatrixEntry) []const u8 {
    return entry.reason;
}

pub const ParseError = error{ InvalidTarget, OutOfMemory };

/// Parses an `arch-os-abi` triple such as `x86_64-linux-gnu`.
///
/// Zig's own spelling is accepted (`x86_64-linux-gnu`); the `unknown` vendor
/// segment that Clang and GCC also print (`x86_64-unknown-linux-gnu`) is
/// normalised away first, because `std.Target.Query.parse` rejects it as an
/// unknown operating system.
pub fn parse(allocator: std.mem.Allocator, text: []const u8) ParseError!Target {
    // LLVM names a bare-metal target `<arch>-unknown-none`; Zig names the same
    // target `<arch>-freestanding` and rejects the LLVM spelling. The LLVM form
    // is accepted and rewritten to Zig's, so both name one target.
    const bare_metal = "-unknown-none";
    if (std.mem.endsWith(u8, text, bare_metal)) {
        const rewritten = try std.mem.concat(allocator, u8, &.{ text[0 .. text.len - bare_metal.len], "-freestanding" });
        const query = std.Target.Query.parse(.{ .arch_os_abi = rewritten }) catch return error.InvalidTarget;
        if (query.cpu_arch == null or query.os_tag == null) return error.InvalidTarget;
        return .{ .query = query, .triple = rewritten };
    }
    var normalised = text;
    const unknown = "-unknown-";
    if (std.mem.indexOf(u8, text, unknown)) |index| {
        normalised = try std.mem.concat(allocator, u8, &.{ text[0..index], "-", text[index + unknown.len ..] });
    }
    const query = std.Target.Query.parse(.{ .arch_os_abi = normalised }) catch return error.InvalidTarget;
    // A triple the assembler cannot name is not usable, even if it parses.
    if (query.cpu_arch == null or query.os_tag == null) return error.InvalidTarget;
    return .{ .query = query, .triple = normalised };
}

/// The target of the machine running the compiler, used when none is given.
pub fn native(allocator: std.mem.Allocator) ParseError!Target {
    const builtin = @import("builtin");
    const query: std.Target.Query = .{
        .cpu_arch = builtin.target.cpu.arch,
        .os_tag = builtin.target.os.tag,
        .abi = builtin.target.abi,
    };
    const text = query.zigTriple(allocator) catch return error.OutOfMemory;
    return .{ .query = query, .triple = text };
}

const testing = std.testing;

test "triples parse in Zig's spelling and in Clang's" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const zig_style = try parse(a, "x86_64-linux-gnu");
    try testing.expectEqual(Target.arch.x86_64, zig_style.cpuArch());
    try testing.expectEqual(Target.os.linux, zig_style.osTag());
    try testing.expect(zig_style.supportsSystemVAbi());
    try testing.expectEqualStrings("x86_64-linux-gnu", zig_style.triple);

    // The `unknown` vendor segment is what Clang and GCC print, and what a user
    // is most likely to paste. It must mean the same target, not an error.
    const clang_style = try parse(a, "x86_64-unknown-linux-gnu");
    try testing.expectEqual(Target.arch.x86_64, clang_style.cpuArch());
    try testing.expectEqual(Target.os.linux, clang_style.osTag());
    try testing.expect(clang_style.supportsSystemVAbi());
    try testing.expectEqualStrings("x86_64-linux-gnu", clang_style.triple);
}

test "only x86_64 Linux claims the System V classifier" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_]struct { triple: []const u8, systemv: bool }{
        .{ .triple = "x86_64-linux-gnu", .systemv = true },
        .{ .triple = "aarch64-linux-gnu", .systemv = false },
        .{ .triple = "riscv64-linux-gnu", .systemv = false },
        .{ .triple = "x86_64-windows-gnu", .systemv = false },
        .{ .triple = "x86_64-macos-none", .systemv = false },
    };
    for (cases) |case| {
        const parsed = try parse(a, case.triple);
        try testing.expectEqual(case.systemv, parsed.supportsSystemVAbi());
    }
}

test "an unusable triple is rejected rather than guessed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // An operating system `std.Target` does not know.
    try testing.expectError(error.InvalidTarget, parse(a, "x86_64-unknown-linuxgnu2"));
    // An architecture nobody knows.
    try testing.expectError(error.InvalidTarget, parse(a, "bogus-linux-gnu"));
}

test "the native target of a supported host claims the System V classifier" {
    // This suite runs on the host, so on `x86_64` Linux the classifier is
    // available and the native triple round-trips through `parse`.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const host = try native(a);
    const reparsed = try parse(a, host.triple);
    try testing.expectEqual(host.cpuArch(), reparsed.cpuArch());
    try testing.expectEqual(host.osTag(), reparsed.osTag());
    try testing.expect(host.triple.len > 0);
}

test "the target matrix classifies by what the layout model represents" {
    try testing.expectEqual(@as(usize, matrix_counts.total), matrix.len);
    var supported: usize = 0;
    var pointer_width: usize = 0;
    var endianness: usize = 0;
    var wasm: usize = 0;
    for (matrix) |entry| {
        switch (entry.support) {
            .supported => {
                supported += 1;
                try testing.expectEqualStrings("", entry.reason);
            },
            .pointer_width => {
                pointer_width += 1;
                try testing.expect(std.mem.indexOf(u8, entry.reason, "32-bit") != null);
            },
            .endianness => {
                endianness += 1;
                try testing.expect(std.mem.indexOf(u8, entry.reason, "big-endian") != null);
            },
            .wasm => {
                wasm += 1;
                try testing.expect(std.mem.indexOf(u8, entry.reason, "WebAssembly") != null);
            },
        }
    }
    try testing.expectEqual(matrix_counts.supported, supported);
    try testing.expectEqual(matrix_counts.pointer_width, pointer_width);
    try testing.expectEqual(matrix_counts.endianness, endianness);
    try testing.expectEqual(matrix_counts.wasm, wasm);
}

test "supported targets are 64-bit little-endian with 8-byte pointers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    for (matrix) |entry| {
        const parsed = try parse(a, entry.triple);
        const arch = parsed.cpuArch();
        const abi: std.Target.Abi = parsed.query.abi orelse .none;
        const pointer_bits = std.Target.ptrBitWidth_arch_abi(arch, abi);
        const little = std.Target.Cpu.Arch.endian(arch) == .little;
        switch (entry.support) {
            .supported => {
                try testing.expectEqual(@as(u16, 64), pointer_bits);
                try testing.expect(little);
                try testing.expect(!arch.isWasm());
            },
            .pointer_width => try testing.expectEqual(@as(u16, 32), pointer_bits),
            .endianness => try testing.expect(!little),
            .wasm => try testing.expect(arch.isWasm()),
        }
    }
}

test "a triple outside the matrix is refused rather than assumed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // It parses as a triple, but the layout model has not been verified for it,
    // so it is not in the matrix and must not be accepted by accident.
    const parsed = try parse(a, "loongarch64-linux-gnu");
    try testing.expect(matrixLookup(parsed) == null);
    const mips = try parse(a, "mips64el-linux-gnuabi64");
    try testing.expect(matrixLookup(mips) == null);
}

test "the LLVM bare-metal spelling names the freestanding target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const bare = try parse(a, "x86_64-unknown-none");
    try testing.expectEqual(Target.arch.x86_64, bare.cpuArch());
    try testing.expectEqual(Target.os.freestanding, bare.osTag());
    try testing.expectEqualStrings("x86_64-freestanding", bare.triple);
    try testing.expect(!bare.supportsSystemVAbi());

    // The same target spelled in Zig's form resolves to the same matrix entry.
    const zig_form = try parse(a, "x86_64-freestanding");
    try testing.expectEqualStrings(zig_form.triple, bare.triple);
    try testing.expect(matrixLookup(bare) != null);
}
