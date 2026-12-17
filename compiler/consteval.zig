//! Compile-time evaluation of Kyn constant expressions.
//!
//! This is the one place where a constant expression is given a value. It runs
//! after `sema` has typed the expression (`expr.ty` is set) and before any
//! backend exists, so it never depends on LLVM and never emits code. It performs
//! no allocation: a value is a small tagged union and the result is returned by
//! value.
//!
//! Rules (documented in `docs/constant-expressions.md`):
//! - Integers are evaluated in the expression's own type. An arithmetic result
//!   that does not fit its type is `overflow`; nothing wraps silently.
//! - Division or remainder by zero is `division_by_zero` (`remainder_by_zero`
//!   for `%`). `minInt / -1` is `overflow`.
//! - A shift amount outside `0..bits` of the left operand's type is
//!   `shift_out_of_range`; a left shift whose result does not fit is `overflow`.
//! - An integer cast wraps to the target width, as the runtime `as` does, so a
//!   constant cast has the same value the program would compute.
//! - `&&` and `||` short-circuit: the right operand is not evaluated when the left
//!   one decides the result, as at run time.
//! - Identifiers, calls, memory access and anything else that needs a runtime
//!   value are `not_constant`; the caller decides the diagnostic.
//!
//! Only the callers that need a value run this. A `_Static_assert` condition, for
//! example, is checked here and nowhere else.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");

pub const Value = union(enum) {
    int: i128,
    boolean: bool,
};

pub const Failure = enum {
    /// The expression needs a runtime value: an identifier, a call, a load.
    not_constant,
    /// The result does not fit the type of the expression.
    overflow,
    division_by_zero,
    remainder_by_zero,
    shift_out_of_range,
    /// An operand has a type the operator does not take. `sema` reports these
    /// first, so reaching one means the expression was not type-checked.
    incompatible,
};

pub const Outcome = union(enum) {
    value: Value,
    failed: Failure,
};

/// The layout of a type as the compiler knows it: byte size and alignment.
/// `Layout` is supplied by the caller so this module does not depend on `sema`.
pub const LayoutFn = *const fn (ty: *types.Type) ?types.AggregateLayoutValue;

/// Evaluates `expr`. `layout` answers `sizeof`/`alignof` queries. Returns
/// `failed(.not_constant)` for anything that needs a runtime value.
pub fn eval(expr: *ast.Expr, layout: LayoutFn) Outcome {
    return switch (expr.kind) {
        .int_lit => |lit| if (lit.value <= @as(u128, @intCast(std.math.maxInt(i128))))
            .{ .value = .{ .int = @intCast(lit.value) } }
        else
            .{ .failed = .overflow },
        .bool_lit => |value| .{ .value = .{ .boolean = value } },
        .char_lit => |value| .{ .value = .{ .int = @intCast(value) } },
        .layout_query => |query| blk: {
            const ty = query.ty orelse break :blk .{ .failed = .incompatible };
            const measured = layout(ty) orelse break :blk .{ .failed = .incompatible };
            const value: i128 = @intCast(if (query.is_align) measured.align_ else measured.size);
            break :blk .{ .value = .{ .int = value } };
        },
        .offset_query => |query| blk: {
            const offset = query.offset orelse break :blk .{ .failed = .incompatible };
            break :blk .{ .value = .{ .int = @intCast(offset) } };
        },
        .unary => |unary| evalUnary(unary, expr, layout),
        .binary => |binary| evalBinary(binary, expr, layout),
        .cast => |cast| evalCast(cast, expr, layout),
        .field => |field| if (field.is_enum_variant)
            .{ .value = .{ .int = field.variant_value } }
        else
            .{ .failed = .not_constant },
        else => .{ .failed = .not_constant },
    };
}

/// Checks a value against an integer type. Booleans are never integers here.
fn checkedInt(value: i128, ty: *types.Type) Outcome {
    if (!ty.isInteger() or ty.* == .comptime_int) return .{ .value = .{ .int = value } };
    if (!ty.intInfo().fits(value)) return .{ .failed = .overflow };
    return .{ .value = .{ .int = value } };
}

fn evalUnary(unary: ast.Expr.Kind.Unary, expr: *ast.Expr, layout: LayoutFn) Outcome {
    const operand = switch (eval(unary.operand, layout)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    return switch (unary.op) {
        .negate => switch (operand) {
            .int => |v| if (v == std.math.minInt(i128))
                .{ .failed = .overflow }
            else
                checkedInt(-v, expr.ty orelse return .{ .failed = .incompatible }),
            .boolean => .{ .failed = .incompatible },
        },
        .bit_not => switch (operand) {
            .int => |v| checkedInt(~v, expr.ty orelse return .{ .failed = .incompatible }),
            .boolean => .{ .failed = .incompatible },
        },
        .logical_not => switch (operand) {
            .boolean => |v| .{ .value = .{ .boolean = !v } },
            .int => .{ .failed = .incompatible },
        },
        else => .{ .failed = .incompatible },
    };
}

fn evalBinary(binary: ast.Expr.Kind.Binary, expr: *ast.Expr, layout: LayoutFn) Outcome {
    // Short-circuit operators decide on the left operand alone when they can.
    if (binary.op == .logical_and or binary.op == .logical_or) {
        const lhs = switch (eval(binary.lhs, layout)) {
            .value => |v| v,
            .failed => |f| return .{ .failed = f },
        };
        const a = switch (lhs) {
            .boolean => |b| b,
            .int => return .{ .failed = .incompatible },
        };
        if (binary.op == .logical_and and !a) return .{ .value = .{ .boolean = false } };
        if (binary.op == .logical_or and a) return .{ .value = .{ .boolean = true } };
        return switch (eval(binary.rhs, layout)) {
            .value => |v| switch (v) {
                .boolean => |b| .{ .value = .{ .boolean = b } },
                .int => .{ .failed = .incompatible },
            },
            .failed => |f| .{ .failed = f },
        };
    }

    const lhs = switch (eval(binary.lhs, layout)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    const rhs = switch (eval(binary.rhs, layout)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };

    // Equality is the only operator that takes booleans.
    if (lhs == .boolean or rhs == .boolean) {
        if (lhs != .boolean or rhs != .boolean) return .{ .failed = .incompatible };
        return switch (binary.op) {
            .eq => .{ .value = .{ .boolean = lhs.boolean == rhs.boolean } },
            .ne => .{ .value = .{ .boolean = lhs.boolean != rhs.boolean } },
            else => .{ .failed = .incompatible },
        };
    }

    const a = lhs.int;
    const b = rhs.int;
    const ty = expr.ty orelse return .{ .failed = .incompatible };
    return switch (binary.op) {
        .add => checkedInt(std.math.add(i128, a, b) catch return .{ .failed = .overflow }, ty),
        .sub => checkedInt(std.math.sub(i128, a, b) catch return .{ .failed = .overflow }, ty),
        .mul => checkedInt(std.math.mul(i128, a, b) catch return .{ .failed = .overflow }, ty),
        .div => if (b == 0)
            .{ .failed = .division_by_zero }
        else
            checkedInt(std.math.divTrunc(i128, a, b) catch return .{ .failed = .overflow }, ty),
        .mod => if (b == 0)
            .{ .failed = .remainder_by_zero }
        else
            checkedInt(@rem(a, b), ty),
        .shl, .shr => shift(binary.op, a, b, ty),
        .bit_and => .{ .value = .{ .int = a & b } },
        .bit_or => .{ .value = .{ .int = a | b } },
        .bit_xor => .{ .value = .{ .int = a ^ b } },
        .eq => .{ .value = .{ .boolean = a == b } },
        .ne => .{ .value = .{ .boolean = a != b } },
        .lt => .{ .value = .{ .boolean = a < b } },
        .le => .{ .value = .{ .boolean = a <= b } },
        .gt => .{ .value = .{ .boolean = a > b } },
        .ge => .{ .value = .{ .boolean = a >= b } },
        .logical_and, .logical_or => .{ .failed = .incompatible },
    };
}

/// A shift by `0..bits` of the left operand's type. The amount is checked against
/// the width the left operand has, which is the width the result has.
fn shift(op: ast.BinaryOp, a: i128, b: i128, ty: *types.Type) Outcome {
    // An untyped integer literal has no width of its own; it is evaluated in
    // the evaluator's 128-bit range, the widest value this module can hold.
    const bits: i128 = if (ty.isInteger() and ty.* != .comptime_int) @as(i128, ty.intInfo().bits) else 128;
    if (b < 0 or b >= bits) return .{ .failed = .shift_out_of_range };
    const amount: u7 = @intCast(b);
    if (op == .shr) return .{ .value = .{ .int = a >> amount } };
    // A left shift that drops set bits is an overflow, not a wrap.
    const shifted = a << amount;
    if ((shifted >> amount) != a) return .{ .failed = .overflow };
    return checkedInt(shifted, ty);
}

fn evalCast(cast: ast.Expr.Kind.Cast, expr: *ast.Expr, layout: LayoutFn) Outcome {
    const operand = switch (eval(cast.operand, layout)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    const target = expr.ty orelse return .{ .failed = .incompatible };
    if (target.* == .bool) {
        return switch (operand) {
            .boolean => |v| .{ .value = .{ .boolean = v } },
            .int => .{ .failed = .incompatible },
        };
    }
    if (!target.isInteger()) return .{ .failed = .incompatible };
    const v = switch (operand) {
        .int => |i| i,
        .boolean => |b| @as(i128, @intFromBool(b)),
    };
    const info = target.intInfo();
    if (info.bits >= 128) return .{ .value = .{ .int = v } };
    // Wrap to the target width, as the runtime conversion does.
    const bits: u7 = @intCast(info.bits);
    const mask = (@as(i128, 1) << bits) - 1;
    var wrapped = v & mask;
    if (info.signed and (wrapped & (@as(i128, 1) << (bits - 1))) != 0) {
        wrapped -= @as(i128, 1) << bits;
    }
    return .{ .value = .{ .int = wrapped } };
}

test "integer arithmetic is checked in the expression's type" {
    // The evaluator needs `ty` and AST nodes, which the parser builds; the
    // end-to-end cases live in tests/integration/errors and cases. Here we check
    // the pure helpers the evaluator relies on.
    var prims_i8 = types.Type{ .int = .{ .bits = 8, .signed = true } };
    const r = checkedInt(128, &prims_i8);
    try std.testing.expectEqual(Failure.overflow, r.failed);
    const ok = checkedInt(127, &prims_i8);
    try std.testing.expectEqual(@as(i128, 127), ok.value.int);
}

test "a shift by the full width or more is out of range" {
    var ty = types.Type{ .int = .{ .bits = 32, .signed = false } };
    try std.testing.expectEqual(Failure.shift_out_of_range, shift(.shl, 1, 32, &ty).failed);
    var untyped = types.Type{ .comptime_int = {} };
    try std.testing.expectEqual(@as(i128, 8), shift(.shl, 1, 3, &untyped).value.int);
    try std.testing.expectEqual(Failure.shift_out_of_range, shift(.shr, 1, -1, &ty).failed);
    try std.testing.expectEqual(Failure.overflow, shift(.shl, 1 << 31, 1, &ty).failed);
    try std.testing.expectEqual(@as(i128, 1 << 30), shift(.shl, 1, 30, &ty).value.int);
}
