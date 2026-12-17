//! The one implementation of Kyn's compile-time evaluation rules.
//!
//! Every place that needs the value of a constant expression calls this module:
//! `sema` (array lengths, enum discriminants, match patterns, `_Static_assert`,
//! global constants), the flow analyzer (facts about provably constant
//! operands), and the backend (constant initialisers). They agree because they
//! share these functions, not because they copy them.
//!
//! The evaluator runs on an expression that has been type-checked (`expr.ty` is
//! set), and it never runs code. It allocates nothing: a value is a small tagged
//! union returned by value.
//!
//! Rules (documented in `docs/constant-expressions.md`):
//! - Integers are evaluated in the expression's own type. A result that does not
//!   fit that type is `overflow`. Nothing wraps silently.
//! - Division or remainder by zero is `division_by_zero` / `remainder_by_zero`.
//!   `minInt / -1` is `overflow`.
//! - A shift amount outside `0..bits` of the left operand's type is
//!   `shift_out_of_range`. A left shift that drops set bits is `overflow`.
//!   An untyped integer literal has no width and is evaluated in 128 bits.
//! - An integer cast wraps to the target width, as the runtime `as` does.
//! - `&&` and `||` do not evaluate the right operand when the left one decides.
//! - A reference to a global constant is its value, as resolved by `sema`
//!   (`Symbol.const_value`). A global that is not constant is `not_constant`.
//! - Anything that needs a run-time value (a call, a load, a `var`) is
//!   `not_constant`. The caller chooses the diagnostic.

const std = @import("std");
const ast = @import("ast.zig");
const types = @import("types.zig");

pub const Value = union(enum) {
    int: i128,
    boolean: bool,
};

pub const Failure = enum {
    /// The expression needs a run-time value, or names something that is not a
    /// constant. A reason to report, but not an error in the expression itself.
    not_constant,
    /// The expression is constant but its value is not representable in its type.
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

/// The layout of a type as `sema` knows it. Supplied by the caller: only the
/// checker can answer it before the backend exists.
pub const LayoutFn = *const fn (ty: *types.Type) ?types.AggregateLayoutValue;

/// What the caller can answer beyond the expression itself. The default answers
/// nothing extra, which is what the analyzer and the backend need: they run after
/// `sema`, so names are already resolved onto their symbols.
pub const Env = struct {
    layout: ?LayoutFn = null,
};

/// Evaluates a type-checked expression.
pub fn eval(expr: *ast.Expr, env: Env) Outcome {
    return switch (expr.kind) {
        .int_lit => |lit| if (lit.value <= @as(u128, @intCast(std.math.maxInt(i128))))
            .{ .value = .{ .int = @intCast(lit.value) } }
        else if (expr.ty) |ty| blk: {
            // Above `i128`'s maximum a value is held as its bit pattern, which is
            // only valid for an unsigned 128-bit type. Arithmetic on such a value
            // is not folded (see `checkedInt`), so this is a literal, not a sum.
            if (ty.* == .int and ty.int.bits == 128 and !ty.int.signed)
                break :blk .{ .value = .{ .int = @bitCast(@as(u128, lit.value)) } };
            break :blk .{ .failed = .overflow };
        } else .{ .failed = .overflow },
        .bool_lit => |value| .{ .value = .{ .boolean = value } },
        .char_lit => |value| .{ .value = .{ .int = @intCast(value) } },
        .ident => |ident| if (ident.sym) |sym|
            if (sym.const_value) |value| .{ .value = value } else .{ .failed = .not_constant }
        else
            .{ .failed = .not_constant },
        .layout_query => |query| blk: {
            const ty = query.ty orelse break :blk .{ .failed = .incompatible };
            const layout = env.layout orelse break :blk .{ .failed = .not_constant };
            const measured = layout(ty) orelse break :blk .{ .failed = .incompatible };
            const value: i128 = @intCast(if (query.is_align) measured.align_ else measured.size);
            break :blk .{ .value = .{ .int = value } };
        },
        .offset_query => |query| blk: {
            const offset = query.offset orelse break :blk .{ .failed = .incompatible };
            break :blk .{ .value = .{ .int = @intCast(offset) } };
        },
        .unary => |unary| blk: {
            const operand = switch (eval(unary.operand, env)) {
                .value => |v| v,
                .failed => |f| break :blk Outcome{ .failed = f },
            };
            break :blk applyUnary(unary.op, operand, expr.ty);
        },
        .binary => |binary| evalBinary(binary, expr, env),
        .cast => |cast| blk: {
            const operand = switch (eval(cast.operand, env)) {
                .value => |v| v,
                .failed => |f| break :blk Outcome{ .failed = f },
            };
            break :blk applyCast(operand, expr.ty);
        },
        .field => |field| if (field.is_enum_variant)
            .{ .value = .{ .int = field.variant_value } }
        else if (!field.through_pointer and std.mem.eql(u8, field.name, "len") and field.base.ty != null and field.base.ty.?.* == .array)
            .{ .value = .{ .int = @intCast(field.base.ty.?.array.len) } }
        else
            .{ .failed = .not_constant },
        else => .{ .failed = .not_constant },
    };
}

/// The value of an expression, or null when it is not a constant. The failure
/// reason is dropped, so use `eval` when the reason matters.
pub fn valueOf(expr: *ast.Expr, env: Env) ?Value {
    return switch (eval(expr, env)) {
        .value => |v| v,
        .failed => null,
    };
}

/// An integer constant, or null. Booleans are not integers here.
pub fn intValue(expr: *ast.Expr, env: Env) ?i128 {
    return switch (valueOf(expr, env) orelse return null) {
        .int => |v| v,
        .boolean => null,
    };
}

/// A boolean constant, or null.
pub fn boolValue(expr: *ast.Expr, env: Env) ?bool {
    return switch (valueOf(expr, env) orelse return null) {
        .boolean => |b| b,
        .int => null,
    };
}

/// The failure that this node itself causes, or null. A node causes a failure
/// when its operands are constant and the operation on them is not valid. An
/// operand that is itself the cause is not reported again here: the analyzer
/// visits every node, and this keeps each mistake reported once, at its node.
pub fn nodeFailure(expr: *ast.Expr, env: Env) ?Failure {
    switch (expr.kind) {
        .unary => |unary| {
            const operand = valueOf(unary.operand, env) orelse return null;
            return switch (applyUnary(unary.op, operand, expr.ty)) {
                .failed => |f| f,
                .value => null,
            };
        },
        .binary => |binary| {
            if (binary.op == .logical_and or binary.op == .logical_or) return null;
            const lhs = valueOf(binary.lhs, env) orelse return null;
            const rhs = valueOf(binary.rhs, env) orelse return null;
            return switch (applyBinary(binary.op, lhs, rhs, expr.ty)) {
                .failed => |f| f,
                .value => null,
            };
        },
        else => return null,
    }
}

// ---------------------------------------------------------------------------
// The operations. They are the only place where the rules above are written.
// ---------------------------------------------------------------------------

/// Checks a value against an integer type. An untyped literal is not checked.
fn checkedInt(value: i128, ty: ?*types.Type) Outcome {
    const t = ty orelse return .{ .value = .{ .int = value } };
    if (!t.isInteger() or t.* == .comptime_int) return .{ .value = .{ .int = value } };
    if (!t.intInfo().fits(value)) return .{ .failed = .overflow };
    return .{ .value = .{ .int = value } };
}

fn applyUnary(op: ast.UnaryOp, operand: Value, ty: ?*types.Type) Outcome {
    return switch (op) {
        .negate => switch (operand) {
            .int => |v| if (v == std.math.minInt(i128)) .{ .failed = .overflow } else checkedInt(-v, ty),
            .boolean => .{ .failed = .incompatible },
        },
        .bit_not => switch (operand) {
            .int => |v| checkedInt(~v, ty),
            .boolean => .{ .failed = .incompatible },
        },
        .logical_not => switch (operand) {
            .boolean => |v| .{ .value = .{ .boolean = !v } },
            .int => .{ .failed = .incompatible },
        },
        else => .{ .failed = .incompatible },
    };
}

/// An operand's value, or the failure it carries. A failure is passed up as it
/// is: `10 / (3 - 3) == 0` is reported as the division, not as "not constant".
fn evalOperand(expr: *ast.Expr, env: Env) union(enum) { value: Value, failed: Failure } {
    return switch (eval(expr, env)) {
        .value => |v| .{ .value = v },
        .failed => |f| .{ .failed = f },
    };
}

fn evalBinary(binary: ast.Expr.Kind.Binary, expr: *ast.Expr, env: Env) Outcome {
    if (binary.op == .logical_and or binary.op == .logical_or) {
        const a = switch (evalOperand(binary.lhs, env)) {
            .value => |v| switch (v) {
                .boolean => |b| b,
                .int => return .{ .failed = .incompatible },
            },
            .failed => |f| return .{ .failed = f },
        };
        if (binary.op == .logical_and and !a) return .{ .value = .{ .boolean = false } };
        if (binary.op == .logical_or and a) return .{ .value = .{ .boolean = true } };
        const b = switch (evalOperand(binary.rhs, env)) {
            .value => |v| switch (v) {
                .boolean => |x| x,
                .int => return .{ .failed = .incompatible },
            },
            .failed => |f| return .{ .failed = f },
        };
        return .{ .value = .{ .boolean = b } };
    }
    const lhs = switch (evalOperand(binary.lhs, env)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    const rhs = switch (evalOperand(binary.rhs, env)) {
        .value => |v| v,
        .failed => |f| return .{ .failed = f },
    };
    return applyBinary(binary.op, lhs, rhs, expr.ty);
}

/// A non-short-circuit binary operation on two constant operands. `ty` is the
/// type of the expression, which for arithmetic is the operands' type.
fn applyBinary(op: ast.BinaryOp, lhs: Value, rhs: Value, ty: ?*types.Type) Outcome {
    // Equality is the only operator that takes booleans.
    if (lhs == .boolean or rhs == .boolean) {
        if (lhs != .boolean or rhs != .boolean) return .{ .failed = .incompatible };
        return switch (op) {
            .eq => .{ .value = .{ .boolean = lhs.boolean == rhs.boolean } },
            .ne => .{ .value = .{ .boolean = lhs.boolean != rhs.boolean } },
            else => .{ .failed = .incompatible },
        };
    }
    const a = lhs.int;
    const b = rhs.int;
    return switch (op) {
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
        .shl, .shr => shift(op, a, b, ty),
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

/// A shift by `0..bits` of the left operand's type. An untyped literal has no
/// width, so it is evaluated in the evaluator's 128 bits.
fn shift(op: ast.BinaryOp, a: i128, b: i128, ty: ?*types.Type) Outcome {
    const bits: i128 = if (ty) |t| blk: {
        if (t.isInteger() and t.* != .comptime_int) break :blk @as(i128, t.intInfo().bits);
        break :blk 128;
    } else 128;
    if (b < 0 or b >= bits) return .{ .failed = .shift_out_of_range };
    const amount: u7 = @intCast(b);
    if (op == .shr) return .{ .value = .{ .int = a >> amount } };
    // A left shift that drops set bits is an overflow, not a wrap.
    const shifted = a << amount;
    if ((shifted >> amount) != a) return .{ .failed = .overflow };
    return checkedInt(shifted, ty);
}

/// An integer cast wraps to the target width, as the runtime conversion does.
/// A cast to `bool` takes a `bool` and nothing else.
fn applyCast(operand: Value, ty: ?*types.Type) Outcome {
    const target = ty orelse return .{ .failed = .incompatible };
    if (target.* == .bool) {
        return switch (operand) {
            .boolean => |v| .{ .value = .{ .boolean = v } },
            .int => .{ .failed = .incompatible },
        };
    }
    if (!target.isInteger()) return .{ .failed = .incompatible };
    const v: i128 = switch (operand) {
        .int => |i| i,
        .boolean => |b| @intFromBool(b),
    };
    if (target.* == .comptime_int) return .{ .value = .{ .int = v } };
    const info = target.intInfo();
    if (info.bits >= 128) return .{ .value = .{ .int = v } };
    const bits: u7 = @intCast(info.bits);
    const mask = (@as(i128, 1) << bits) - 1;
    var wrapped = v & mask;
    if (info.signed and (wrapped & (@as(i128, 1) << (bits - 1))) != 0) {
        wrapped -= @as(i128, 1) << bits;
    }
    return .{ .value = .{ .int = wrapped } };
}

test "a shift by the full width or more is out of range" {
    var ty = types.Type{ .int = .{ .bits = 32, .signed = false } };
    try std.testing.expectEqual(Failure.shift_out_of_range, shift(.shl, 1, 32, &ty).failed);
    try std.testing.expectEqual(Failure.shift_out_of_range, shift(.shr, 1, -1, &ty).failed);
    try std.testing.expectEqual(Failure.overflow, shift(.shl, 1 << 31, 1, &ty).failed);
    try std.testing.expectEqual(@as(i128, 1 << 30), shift(.shl, 1, 30, &ty).value.int);
    var untyped = types.Type{ .comptime_int = {} };
    try std.testing.expectEqual(@as(i128, 8), shift(.shl, 1, 3, &untyped).value.int);
}

test "checked arithmetic reports overflow in the operands' type" {
    var i8_ty = types.Type{ .int = .{ .bits = 8, .signed = true } };
    try std.testing.expectEqual(Failure.overflow, checkedInt(128, &i8_ty).failed);
    try std.testing.expectEqual(@as(i128, 127), checkedInt(127, &i8_ty).value.int);
    try std.testing.expectEqual(Failure.overflow, applyBinary(.add, .{ .int = 127 }, .{ .int = 1 }, &i8_ty).failed);
    try std.testing.expectEqual(Failure.division_by_zero, applyBinary(.div, .{ .int = 1 }, .{ .int = 0 }, &i8_ty).failed);
    try std.testing.expectEqual(Failure.remainder_by_zero, applyBinary(.mod, .{ .int = 1 }, .{ .int = 0 }, &i8_ty).failed);
}

test "casts wrap to the target width and bool is not an integer" {
    var u8_ty = types.Type{ .int = .{ .bits = 8, .signed = false } };
    var i8_ty = types.Type{ .int = .{ .bits = 8, .signed = true } };
    try std.testing.expectEqual(@as(i128, 44), applyCast(.{ .int = 300 }, &u8_ty).value.int);
    try std.testing.expectEqual(@as(i128, -1), applyCast(.{ .int = 255 }, &i8_ty).value.int);
    var bool_ty = types.Type{ .bool = {} };
    try std.testing.expectEqual(Failure.incompatible, applyCast(.{ .int = 1 }, &bool_ty).failed);
}
