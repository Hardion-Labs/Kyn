//! Kyn semantic IR.
//!
//! The IR is a typed, control-flow-graph representation lowered from the
//! checked AST. It is deliberately simple:
//!   - locals are stack slots (LLVM's optimizers promote them);
//!   - temporaries are SSA values;
//!   - blocks are explicit and every block is terminated by a branch, return
//!     or unreachable instruction.
//!
//! The backend consumes this IR without depending on AST details.

const std = @import("std");
const types = @import("types.zig");

pub const Type = types.Type;

/// Runtime checks promised by the selected compiler profile. Profiles currently
/// keep every implemented check enabled; policy is explicit so future changes
/// cannot silently alter language behavior during lowering.
pub const RuntimeCheckPolicy = struct {
    bounds: bool = true,
    integer_overflow: bool = true,
    division: bool = true,
    shifts: bool = true,
    null_dereference: bool = true,

    pub const all: RuntimeCheckPolicy = .{};
};

pub const Value = union(enum) {
    none,
    int: i128,
    float: f64,
    boolean: bool,
    null_ptr,
    local: u32,
    global: u32,
    string: u32,
    reg: u32,
    param: u32,
    /// The address of a function, either a declared one or an arbitrary symbol
    /// name. Function values are plain pointers at the ABI level, so this is
    /// the only new value kind a first-class function needs.
    func: []const u8,
};

pub const Linkage = enum {
    internal,
    external,
    declaration,
};

pub const Global = struct {
    name: []const u8,
    ty: *Type,
    init: Constant,
    mutable: bool,
};

pub const StringConst = struct {
    bytes: []const u8,
    index: u32,
};

pub const Param = struct {
    local: u32,
    ty: *Type,
    byval_type: ?*types.StructInfo = null,
};

pub const Local = struct {
    id: u32,
    name: []const u8,
    ty: *Type,
    padding: u16 = 0,
    /// True for the storage `va_start` fills. It is not a Kyn value: it has no
    /// type the language can name, so the back end allocates it with the size
    /// and alignment the target's `va_list` requires.
    is_va_list: bool = false,
};

pub const UnOp = enum {
    negate,
    logical_not,
    bit_not,
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    bit_and,
    bit_or,
    bit_xor,
    shl,
    shr,
};

pub const CmpOp = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
};

pub const CastKind = enum {
    trunc,
    zext,
    sext,
    fptrunc,
    fpext,
    sitofp,
    uitofp,
    fptosi,
    fptoui,
    ptrtoint,
    inttoptr,
    bitcast,
    int_to_bool,
    bool_to_int,
    /// `f != 0`, ordered so a NaN converts to true as C's `(_Bool)` does.
    float_to_bool,
    /// Widen the bit to `i32` and convert unsigned, since no conversion
    /// instruction accepts an `i1` operand.
    bool_to_float,
};

/// A store through a bitfield `field_ptr` names this rather than the field, so
/// the write merges bits into the storage unit instead of overwriting it.
pub const BitfieldRef = struct {
    /// The unit's integer type, as emitted.
    unit: *types.Type,
    bit_offset: u32,
    /// The field's own width and signedness, for the narrowing cast.
    width: u16,
    signed: bool,
};

pub const Inst = union(enum) {
    checked_binary: struct {
        dst: u32,
        overflow: u32,
        op: BinaryOp,
        ty: *Type,
        lhs: Value,
        rhs: Value,
    },
    binary: struct {
        dst: u32,
        op: BinaryOp,
        ty: *Type,
        lhs: Value,
        rhs: Value,
    },
    unary: struct {
        dst: u32,
        op: UnOp,
        ty: *Type,
        operand: Value,
    },
    icmp: struct {
        dst: u32,
        op: CmpOp,
        ty: *Type,
        lhs: Value,
        rhs: Value,
    },
    fcmp: struct {
        dst: u32,
        op: CmpOp,
        ty: *Type,
        lhs: Value,
        rhs: Value,
    },
    cast: struct {
        dst: u32,
        kind: CastKind,
        from: *Type,
        to: *Type,
        value: Value,
    },
    /// Reads `width` bits at `bit_offset` from an integer storage unit, zero- or
    /// sign-extending to the destination integer type. `value` is the loaded
    /// unit, so a bitfield read is one load plus this instruction.
    bit_extract: struct {
        dst: u32,
        value: Value,
        unit: *Type,
        bit_offset: u32,
        width: u16,
        signed: bool,
    },
    /// Returns `unit` with `width` bits at `bit_offset` replaced by the low bits
    /// of `value`; every other bit of the unit is preserved. A bitfield write is
    /// one load, this instruction and one store, which is what keeps the
    /// neighbouring fields intact.
    bit_insert: struct {
        dst: u32,
        /// The unit's current contents, whose unrelated bits are preserved.
        current: Value,
        /// The new field value, already narrowed/zero-extended to `unit`.
        value: Value,
        unit: *Type,
        bit_offset: u32,
        width: u16,
    },
    byte_offset: struct {
        dst: u32,
        base: Value,
        offset: u64,
    },
    copy_bytes: struct {
        destination: Value,
        source: Value,
        length: u32,
    },
    /// Initialises this function's `va_list` from the argument registers the C
    /// caller filled. Emitted once, at function entry.
    va_start: void,
    // `sizeof`, `alignof` and `offsetof` are deliberately absent from this
    // instruction set: the checker answers them from the one frontend layout
    // model, so they reach lowering as `ir.Value` integers, never as a
    // backend query (docs/development/TECHNICAL_DEBT.md, TD-2).

    /// Retrieves one argument the C caller appended after the fixed parameters.
    va_arg: struct {
        dst: u32,
        ty: *Type,
    },
    /// Frees the bookkeeping `va_start` created. Emitted before every `return`
    /// and on the trap path, so the programmer never writes it.
    va_end: void,
    call: struct {
        dst: ?u32,
        name: []const u8,
        /// Set for an indirect call: the callee is this value, not `name`. The
        /// target carries its own signature, so the emitted call spells out the
        /// return and parameter types instead of relying on a declaration.
        callee: ?Value = null,
        args: []Value,
        arg_types: []*Type,
        ret: *Type,
        sret: bool = false,
        sret_type: ?*types.StructInfo = null,
        byval_types: []const ?*types.StructInfo = &.{},
    },
    slice_field_ptr: struct {
        dst: u32,
        base: Value,
        field: u32,
    },
    field_ptr: struct {
        dst: u32,
        base: Value,
        struct_ty: *types.StructInfo,
        /// Non-null when the field is a bitfield: the pointer names the storage
        /// unit and a store through it must merge the bits rather than overwrite
        /// the unit. Carried here because this is the instruction that resolves a
        /// field to its storage, so it is also the one that knows the offset.
        bitfield: ?BitfieldRef = null,
        /// The field's index in the declaration, which is what field lookup and
        /// diagnostics use. A union is emitted as a struct with a single member,
        /// so the emitted index is 0 for every member; the emitter resolves that
        /// from `struct_ty.is_union` instead of every producer remembering it.
        field: u32,
    },
    elem_ptr: struct {
        dst: u32,
        base: Value,
        container: *Type,
        index: Value,
        index_ty: *Type,
        is_array: bool,
    },
    load: struct {
        dst: u32,
        ptr: Value,
        ty: *Type,
        /// A load through `*volatile T`: it must stay an access the optimizer cannot remove or merge.
        is_volatile: bool = false,
        /// Set for an atomic load; null is a plain access.
        ordering: ?types.MemoryOrder = null,
    },
    store: struct {
        ptr: Value,
        value: Value,
        ty: *Type,
        /// A store through `*volatile T`; see `load.is_volatile`.
        is_volatile: bool = false,
        /// Set for an atomic store; null is a plain access.
        ordering: ?types.MemoryOrder = null,
    },
    /// An atomic read-modify-write: `atomicrmw` in LLVM, with the result the
    /// value that was in memory before the operation.
    atomic_rmw: struct {
        dst: u32,
        op: types.AtomicRmwOp,
        ptr: Value,
        value: Value,
        ty: *Type,
        /// Every ordering is legal for a read-modify-write: it reads and
        /// writes.
        ordering: types.MemoryOrder,
        /// A read-modify-write through `*volatile T`: both properties are
        /// kept, like `load.is_volatile` for an atomic load.
        is_volatile: bool = false,
    },
    /// An atomic compare-exchange: `cmpxchg` in LLVM. `dst` receives the value
    /// that was in memory, `ok` whether it matched the comparison value.
    cmpxchg: struct {
        dst: u32,
        ok: u32,
        ptr: Value,
        /// The comparison value, loaded from the expected pointer by the
        /// lowering; the observed value is written back to that pointer after
        /// the instruction.
        cmp: Value,
        desired: Value,
        ty: *Type,
        success: types.MemoryOrder,
        failure: types.MemoryOrder,
        is_volatile: bool = false,
    },
    /// An atomic thread fence. A relaxed fence emits no instruction — it
    /// orders nothing, and emitting a stronger one would invent an ordering.
    fence: struct {
        ordering: types.MemoryOrder,
    },
    /// An inline-assembly statement: one `call ... asm sideeffect` in the
    /// emitted IR, plus one `extractvalue` per result when there is more
    /// than one output. LLVM has no `+` modifier (measured — `"+r"` is
    /// rejected as "without outputs"), so a read-write output arrives as an
    /// output plus a tied input; the emitter builds that encoding from
    /// `out_constraints` (docs/development/INLINE_ASSEMBLY_DESIGN.md §5).
    asm_call: struct {
        /// The call's own result register when there is more than one
        /// output: the struct-typed value the `extractvalue` instructions
        /// read. Null for zero or one output (one output *is* the call's
        /// result).
        call_dst: ?u32,
        /// One register per output, in source order — where each output's
        /// result lands.
        dsts: []u32,
        /// The type of each output, in the same order. Together they are
        /// the call's result: void (none), the scalar (one), or the struct
        /// literal the emitter prints for more (N).
        result_tys: []*Type,
        /// The source template (`%N` references); the emitter converts it
        /// to LLVM's spelling and escapes it as a string literal.
        template: []const u8,
        /// Output constraints exactly as written, source order.
        out_constraints: []const []const u8,
        /// Input constraints exactly as written, source order.
        in_constraints: []const []const u8,
        /// The call's arguments: each input's value in source order, then
        /// the current value of each read-write output (its tied input) in
        /// output order. The emitter walks `out_constraints` for `+` to
        /// place the ties, so this order is fixed to match.
        arg_values: []Value,
        arg_types: []*Type,
        /// Clobber names as written; the emitter spells `~{name}`.
        clobbers: []const []const u8,
    },
    br: struct {
        target: u32,
    },
    cbr: struct {
        cond: Value,
        then_block: u32,
        else_block: u32,
    },
    ret: struct {
        value: ?Value,
    },
    trap_: void,
    unreachable_: void,
};

pub const Block = struct {
    id: u32,
    insts: std.ArrayList(Inst) = .empty,
    terminated: bool = false,
};

pub const Function = struct {
    name: []const u8,
    params: []Param,
    ret: *Type,
    linkage: Linkage,
    /// True for a function whose signature ends in `...`: a C declaration Kyn
    /// calls, or an `export` definition C calls. The marker is emitted in both
    /// cases, because it is what makes the trailing arguments well defined.
    variadic: bool = false,
    /// `noreturn` — the function never gives control back to its caller.
    /// Printed as the LLVM `noreturn` attribute on `define` and `declare`.
    noreturn: bool = false,
    /// The local that holds this function's `va_list`. Only a variadic
    /// *definition* has one: a declaration has no body to walk it.
    va_list_local: ?u32 = null,
    sret: bool = false,
    sret_type: ?*types.StructInfo = null,
    byval_params: []bool = &.{},
    locals: std.ArrayList(Local) = .empty,
    blocks: std.ArrayList(*Block) = .empty,
    current: usize = 0,

    pub fn addLocal(self: *Function, allocator: std.mem.Allocator, id: u32, name: []const u8, ty: *Type, padding: u16) !void {
        for (self.locals.items) |local| {
            if (local.id == id) return;
        }
        try self.locals.append(allocator, .{ .id = id, .name = name, .ty = ty, .padding = padding });
    }

    pub fn block(self: *Function, id: u32) *Block {
        return self.blocks.items[id];
    }
};

pub const Module = struct {
    allocator: std.mem.Allocator,
    functions: std.ArrayList(*Function) = .empty,
    globals: std.ArrayList(Global) = .empty,
    strings: std.ArrayList(StringConst) = .empty,
    structs: std.ArrayList(*types.StructInfo) = .empty,
    enums: std.ArrayList(*types.EnumInfo) = .empty,
    next_temp: u32 = 1,
    next_label: u32 = 1,
    ephemeral_id: u32 = 100_000,
    reg_types: std.AutoHashMap(u32, *Type),

    pub fn init(allocator: std.mem.Allocator) Module {
        return .{
            .allocator = allocator,
            .reg_types = std.AutoHashMap(u32, *Type).init(allocator),
        };
    }

    pub fn temp(self: *Module) u32 {
        const id = self.next_temp;
        self.next_temp += 1;
        return id;
    }

    pub fn ephemeral(self: *Module) u32 {
        const id = self.ephemeral_id;
        self.ephemeral_id += 1;
        return id;
    }

    pub fn label(self: *Module) u32 {
        const id = self.next_label;
        self.next_label += 1;
        return id;
    }

    pub fn setRegType(self: *Module, id: u32, ty: *Type) !void {
        try self.reg_types.put(id, ty);
    }

    pub fn regType(self: *const Module, id: u32) ?*Type {
        return self.reg_types.get(id);
    }

    pub fn addString(self: *Module, bytes: []const u8) !u32 {
        for (self.strings.items) |string| {
            if (std.mem.eql(u8, string.bytes, bytes)) return string.index;
        }
        const index: u32 = @intCast(self.strings.items.len);
        try self.strings.append(self.allocator, .{ .bytes = bytes, .index = index });
        return index;
    }

    pub fn addStruct(self: *Module, info: *types.StructInfo) !void {
        for (self.structs.items) |existing| {
            if (existing == info) return;
        }
        try self.structs.append(self.allocator, info);
    }

    pub fn addEnum(self: *Module, info: *types.EnumInfo) !void {
        for (self.enums.items) |existing| {
            if (existing == info) return;
        }
        try self.enums.append(self.allocator, info);
    }
};

const testing = std.testing;

test "module interns constant strings" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var module = Module.init(arena.allocator());

    const first = try module.addString("hello");
    const repeated = try module.addString("hello");
    const second = try module.addString("world");

    try testing.expectEqual(first, repeated);
    try testing.expectEqual(first + 1, second);
    try testing.expectEqual(@as(usize, 2), module.strings.items.len);
}

test "module deduplicates struct and enum metadata" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var module = Module.init(a);
    const prims = try types.Primitives.init(a);

    var struct_info: types.StructInfo = .{ .name = "Point", .fields = &.{}, .complete = true, .resolving = false };
    try module.addStruct(&struct_info);
    try module.addStruct(&struct_info);
    try testing.expectEqual(@as(usize, 1), module.structs.items.len);

    var enum_info: types.EnumInfo = .{
        .name = "Color",
        .backing = prims.u8,
        .variants = &.{},
        .complete = true,
    };
    try module.addEnum(&enum_info);
    try module.addEnum(&enum_info);
    try testing.expectEqual(@as(usize, 1), module.enums.items.len);
}

test "module assigns monotonically increasing temporaries and labels" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var module = Module.init(a);
    const prims = try types.Primitives.init(a);

    const reg = module.temp();
    try testing.expectEqual(@as(u32, 1), reg);
    try testing.expectEqual(@as(u32, 2), module.temp());

    try module.setRegType(reg, prims.i32);
    const stored = module.regType(reg).?;
    try testing.expect(stored == prims.i32);
    try testing.expect(module.regType(reg + 100) == null);

    try testing.expectEqual(@as(u32, 1), module.label());
    try testing.expectEqual(@as(u32, 2), module.label());
}

pub const Constant = union(enum) {
    scalar: Value,
    array: []Constant,
    struct_fields: []Constant,
};
