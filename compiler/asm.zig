//! Inline assembly: the per-target vocabulary the checker validates
//! against, the template scan it validates against it, and the conversion
//! from the source spelling to the LLVM string. Shared by `sema`
//! (validation) and the LLVM emitter (conversion), so the two can never
//! disagree about what a template means.
//!
//! Design: `docs/development/INLINE_ASSEMBLY_DESIGN.md` (§2 measurements,
//! §5 mapping, §6 diagnostics). Every rule here rests on a measurement
//! recorded in §2: this toolchain's LLVM rejects bare `a`/`b`/`c`/`d`
//! constraints and the `g` class, has no `+` modifier (clang emulates it
//! with a tie), and accepts `cc`/`flags`/`memory` plus register names as
//! clobbers.

const std = @import("std");
const target_mod = @import("target.zig");

/// True when `arch` has a constraint table. v1 is `x86_64` only (design §8);
/// another target arrives with its own table and its own fixtures, and until
/// then `asm` on it is `E0547`.
pub fn supported(arch: target_mod.Target.arch) bool {
    return arch == .x86_64;
}

/// An output constraint: `=` (write-only) or `+` (read-write), an optional
/// `&` (early clobber) in any later position, then exactly one class letter.
/// The classes are the register classes and only those: a memory output
/// would need its address passed as an argument and an immediate output
/// cannot be allocated (both measured), and LLVM's x86 backend rejects `g`
/// outright, so none of the three is in v1 (design §6, narrowed by
/// measurement).
pub fn validOutputConstraint(c: []const u8) bool {
    if (c.len < 2) return false;
    if (c[0] != '=' and c[0] != '+') return false;
    var class: ?u8 = null;
    for (c[1..]) |ch| {
        if (ch == '&') continue;
        if (class != null) return false;
        class = ch;
    }
    const cl = class orelse return false;
    return switch (cl) {
        'r', 'a', 'b', 'c', 'd' => true,
        else => false,
    };
}

/// An input constraint: one class letter, no modifiers. `m` takes the
/// address (the argument is a pointer value), `i` takes an immediate (the
/// argument must be a literal — the checker enforces that separately).
pub fn validInputConstraint(c: []const u8) bool {
    if (c.len != 1) return false;
    return switch (c[0]) {
        'r', 'a', 'b', 'c', 'd', 'm', 'i' => true,
        else => false,
    };
}

/// True when the output constraint is read-write (`+`), which the emitter
/// turns into an output plus a tied input: LLVM has no `+` (measured —
/// `"+r"` is rejected as "without outputs"), so the current value is passed
/// as an extra argument tied to the output's operand index.
pub fn isReadWrite(c: []const u8) bool {
    return c.len > 0 and c[0] == '+';
}

/// The clobber vocabulary: `memory`, `cc`, `flags`, the general-purpose
/// registers in their four widths, and `xmm0`..`xmm15`. The stack pointer
/// is deliberately absent in every width — a template that clobbers it has
/// no meaning the compiler can emit.
pub fn validClobber(name: []const u8) bool {
    if (std.mem.eql(u8, name, "memory") or std.mem.eql(u8, name, "cc") or std.mem.eql(u8, name, "flags")) {
        return true;
    }
    const gpr64 = [_][]const u8{
        "rax", "rbx", "rcx", "rdx", "rsi", "rdi", "rbp",
        "r8",  "r9",  "r10", "r11", "r12", "r13", "r14",
        "r15",
    };
    const gpr32 = [_][]const u8{
        "eax",  "ebx", "ecx",  "edx",  "esi",  "edi",  "ebp",
        "r8d",  "r9d", "r10d", "r11d", "r12d", "r13d", "r14d",
        "r15d",
    };
    const gpr16 = [_][]const u8{
        "ax",   "bx",  "cx",   "dx",   "si",   "di",   "bp",
        "r8w",  "r9w", "r10w", "r11w", "r12w", "r13w", "r14w",
        "r15w",
    };
    const gpr8 = [_][]const u8{
        "al",   "bl",  "cl",   "dl",   "sil",  "dil",  "bpl",
        "r8b",  "r9b", "r10b", "r11b", "r12b", "r13b", "r14b",
        "r15b",
    };
    for (gpr64) |n| if (std.mem.eql(u8, name, n)) return true;
    for (gpr32) |n| if (std.mem.eql(u8, name, n)) return true;
    for (gpr16) |n| if (std.mem.eql(u8, name, n)) return true;
    for (gpr8) |n| if (std.mem.eql(u8, name, n)) return true;
    // xmm0–xmm15: the name carries one or two digits (xmm10 and up are
    // five bytes long).
    if (name.len >= 4 and name.len <= 5 and std.mem.startsWith(u8, name, "xmm")) {
        const n = std.fmt.parseInt(u8, name[3..], 10) catch return false;
        return n < 16;
    }
    return false;
}

/// The result of scanning a source template for operand references.
pub const Scan = struct {
    /// The largest `%N` index found, or -1 when there is none.
    max_ref: i64 = -1,
    /// How many `%N` references there are in total (`%%` does not count).
    refs: usize = 0,
};

/// Scan the source template the way the checker validates it: `%N` is an
/// operand reference, `%%` is a literal percent, and anything else after a
/// `%` is left alone (design §6 — the template must reference an operand
/// that exists, and must reference one when operands exist).
pub fn scanTemplate(template: []const u8) Scan {
    var scan: Scan = .{};
    var i: usize = 0;
    while (i < template.len) : (i += 1) {
        if (template[i] != '%') continue;
        if (i + 1 < template.len and template[i + 1] == '%') {
            i += 1;
            continue;
        }
        var j = i + 1;
        while (j < template.len and template[j] >= '0' and template[j] <= '9') j += 1;
        if (j == i + 1) continue;
        const n = std.fmt.parseInt(i64, template[i + 1 .. j], 10) catch {
            // A reference too large to parse cannot name an operand; record
            // it as out of range so the checker rejects it.
            scan.max_ref = std.math.maxInt(i64);
            scan.refs += 1;
            i = j - 1;
            continue;
        };
        scan.max_ref = @max(scan.max_ref, n);
        scan.refs += 1;
        i = j - 1;
    }
    return scan;
}

/// The LLVM spelling of a register-class letter, as this toolchain requires:
/// bare `a`/`b`/`c`/`d` are rejected ("couldn't allocate … for constraint
/// 'a'") and the braced register names are accepted (design §2, follow-up
/// measurements).
fn writeClass(writer: anytype, class: u8) !void {
    switch (class) {
        'r', 'm', 'i' => try writer.writeByte(class),
        'a' => try writer.writeAll("{ax}"),
        'b' => try writer.writeAll("{bx}"),
        'c' => try writer.writeAll("{cx}"),
        'd' => try writer.writeAll("{dx}"),
        else => unreachable,
    }
}

/// Write an output constraint in LLVM's spelling: `+` becomes `=` (LLVM has
/// no `+`; the read-write half arrives as a tied input, see
/// `isReadWrite`), the class is mapped, `&` passes through.
pub fn writeOutputConstraint(writer: anytype, constraint: []const u8) !void {
    try writer.writeByte(if (constraint[0] == '+') '=' else constraint[0]);
    for (constraint[1..]) |ch| {
        if (ch == '&') {
            try writer.writeByte('&');
        } else {
            try writeClass(writer, ch);
        }
    }
}

/// Write an input constraint in LLVM's spelling: the class is mapped, and
/// `m`/`i` pass through unchanged.
pub fn writeInputConstraint(writer: anytype, constraint: []const u8) !void {
    try writeClass(writer, constraint[0]);
}

/// Convert the source template to the LLVM string, the measured rules of
/// design §2.4: `%N` (operand reference) becomes `$N`, `%%` becomes `%`,
/// every other `$` becomes `$$`. A `%` followed by anything else is copied
/// as-is — only digits after a `%` start an operand reference.
pub fn llvmTemplate(template: []const u8, allocator: std.mem.Allocator) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    var i: usize = 0;
    while (i < template.len) {
        const ch = template[i];
        if (ch == '%') {
            if (i + 1 < template.len and template[i + 1] == '%') {
                try out.append(allocator, '%');
                i += 2;
                continue;
            }
            var j = i + 1;
            while (j < template.len and template[j] >= '0' and template[j] <= '9') j += 1;
            if (j > i + 1) {
                try out.append(allocator, '$');
                try out.appendSlice(allocator, template[i + 1 .. j]);
                i = j;
                continue;
            }
            try out.append(allocator, '%');
            i += 1;
            continue;
        }
        if (ch == '$') {
            try out.appendSlice(allocator, "$$");
            i += 1;
            continue;
        }
        try out.append(allocator, ch);
        i += 1;
    }
    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

test "output constraints: modifiers and register classes only" {
    try testing.expect(validOutputConstraint("=r"));
    try testing.expect(validOutputConstraint("=&r"));
    try testing.expect(validOutputConstraint("+r"));
    try testing.expect(validOutputConstraint("+&a"));
    try testing.expect(validOutputConstraint("=d"));
    // Measured rejections, mirrored: memory and immediate outputs cannot be
    // allocated, `g` is unknown to LLVM's x86 backend.
    try testing.expect(!validOutputConstraint("=m"));
    try testing.expect(!validOutputConstraint("=i"));
    try testing.expect(!validOutputConstraint("=g"));
    try testing.expect(!validOutputConstraint("r"));
    try testing.expect(!validOutputConstraint("="));
    try testing.expect(!validOutputConstraint("=rr"));
    try testing.expect(!validOutputConstraint("=rm"));
}

test "input constraints: one class letter" {
    try testing.expect(validInputConstraint("r"));
    try testing.expect(validInputConstraint("m"));
    try testing.expect(validInputConstraint("i"));
    try testing.expect(validInputConstraint("a"));
    try testing.expect(!validInputConstraint("=r"));
    try testing.expect(!validInputConstraint("+r"));
    try testing.expect(!validInputConstraint("g"));
    try testing.expect(!validInputConstraint(""));
    try testing.expect(!validInputConstraint("rr"));
}

test "the read-write marker is the first character" {
    try testing.expect(isReadWrite("+r"));
    try testing.expect(isReadWrite("+&a"));
    try testing.expect(!isReadWrite("=r"));
    try testing.expect(!isReadWrite("r"));
}

test "the clobber vocabulary" {
    try testing.expect(validClobber("memory"));
    try testing.expect(validClobber("cc"));
    try testing.expect(validClobber("flags"));
    try testing.expect(validClobber("rax"));
    try testing.expect(validClobber("eax"));
    try testing.expect(validClobber("al"));
    try testing.expect(validClobber("r15"));
    try testing.expect(validClobber("r15b"));
    try testing.expect(validClobber("xmm0"));
    try testing.expect(validClobber("xmm15"));
    // The stack pointer is not a clobber in any width.
    try testing.expect(!validClobber("rsp"));
    try testing.expect(!validClobber("esp"));
    try testing.expect(!validClobber("sp"));
    try testing.expect(!validClobber("spl"));
    try testing.expect(!validClobber("xmm16"));
    try testing.expect(!validClobber("memory "));
    try testing.expect(!validClobber(""));
}

test "scanning a template for operand references" {
    const plain = scanTemplate("nop");
    try testing.expectEqual(@as(i64, -1), plain.max_ref);
    try testing.expectEqual(@as(usize, 0), plain.refs);

    const two = scanTemplate("movl %1, %0");
    try testing.expectEqual(@as(i64, 1), two.max_ref);
    try testing.expectEqual(@as(usize, 2), two.refs);

    // `%%` is a literal percent, never a reference.
    const escaped = scanTemplate("mov %%rax, %0");
    try testing.expectEqual(@as(i64, 0), escaped.max_ref);
    try testing.expectEqual(@as(usize, 1), escaped.refs);

    // Two-digit references are one reference, not two.
    const wide = scanTemplate("mov %10, %1");
    try testing.expectEqual(@as(i64, 10), wide.max_ref);
    try testing.expectEqual(@as(usize, 2), wide.refs);

    // A `%` before a non-digit is not a reference.
    const passthrough = scanTemplate("movl %eax, %0");
    try testing.expectEqual(@as(i64, 0), passthrough.max_ref);
    try testing.expectEqual(@as(usize, 1), passthrough.refs);
}

test "converting a template to the LLVM spelling" {
    const a = try llvmTemplate("movl %1, %0", testing.allocator);
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("movl $1, $0", a);

    const b = try llvmTemplate("mov %%rax, %0", testing.allocator);
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("mov %rax, $0", b);

    // A literal `$` (an AT&T immediate) doubles; `%%0` is a literal `%0`
    // text, which LLVM passes through because only `$` starts a reference.
    const c = try llvmTemplate("addq $1, %%0", testing.allocator);
    defer testing.allocator.free(c);
    try testing.expectEqualStrings("addq $$1, %0", c);

    const d = try llvmTemplate("nop", testing.allocator);
    defer testing.allocator.free(d);
    try testing.expectEqualStrings("nop", d);
}

test "constraints arrive in LLVM's spelling" {
    var w: std.Io.Writer.Allocating = .init(testing.allocator);
    defer w.deinit();
    try writeOutputConstraint(&w.writer, "=a");
    try writeOutputConstraint(&w.writer, "+&b");
    try writeInputConstraint(&w.writer, "d");
    try writeInputConstraint(&w.writer, "m");
    try writeInputConstraint(&w.writer, "i");
    try testing.expectEqualStrings("={ax}=&{bx}{dx}mi", w.written());
}
