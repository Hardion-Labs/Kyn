//! Abstract syntax tree for Kyn.
//!
//! Expressions and statements are tagged structs: `span` and the resolved
//! `ty` live on the outer node, keeping semantic annotations simple and
//! uniform across all node kinds.

const source = @import("source.zig");
const types = @import("types.zig");
const symbol = @import("symbol.zig");

pub const Span = source.Span;
pub const Type = types.Type;

pub const Program = struct {
    decls: []*Decl,
    imports: []ImportDecl = &.{},
};

pub const ImportDecl = struct {
    span: Span,
    path: []const u8,
    alias: ?[]const u8 = null,
    target_module_id: u32 = 0,
};

pub const Decl = struct {
    span: Span,
    is_public: bool = true,
    kind: Kind,

    pub const Kind = union(enum) {
        var_decl: *VarDecl,
        fn_decl: *FnDecl,
        struct_decl: *StructDecl,
        enum_decl: *EnumDecl,
        /// `_Static_assert(condition, "message");` -- a declaration that emits
        /// nothing. The condition is evaluated at compile time.
        static_assert: *StaticAssert,
    };

    pub const StaticAssert = struct {
        span: Span,
        condition: *Expr,
        message: []const u8,
    };
};

pub const VarDecl = struct {
    span: Span,
    name: []const u8,
    mutable: bool,
    is_global: bool,
    /// True for a `const` declaration. Only these may be compile-time values; a
    /// `let` or `var` is never folded, even when its initializer is constant.
    is_const: bool = false,
    /// True for `export var`/`export let`/`export const`: the variable is
    /// emitted under its source name so a C object can link against it.
    is_export: bool = false,
    ty_expr: ?*TypeExpr,
    init: ?*Expr,
    ty: ?*Type = null,
    sym: ?*symbol.Symbol = null,
};

pub const Param = struct {
    span: Span,
    name: []const u8,
    ty_expr: *TypeExpr,
    ty: ?*Type = null,
    sym: ?*symbol.Symbol = null,
};

pub const FnDecl = struct {
    span: Span,
    name: []const u8,
    params: []Param,
    /// True for an `extern fn name(fixed: T, ...) R;` declaration, whose extra
    /// arguments are supplied positionally at each call and default-promoted.
    /// Only a C boundary can be variadic, so the flag lives on the declaration
    /// rather than in the function type.
    is_variadic: bool = false,
    ret_expr: ?*TypeExpr,
    /// `throws E` after the return type: the enum the function may fail with.
    /// Resolved by `sema` to `throws_ty`; the physical return is the internal
    /// outcome transport, not this clause.
    throws_expr: ?*TypeExpr = null,
    /// The resolved error enum of the `throws E` clause, filled by `sema`.
    throws_ty: ?*Type = null,
    /// The internal outcome transport (`Ok(T)`/`Err(E)`) this function's
    /// success and error values travel in. Compiler-created, not a source type;
    /// filled by `sema` for fallible functions only.
    outcome_ty: ?*Type = null,
    body: ?*Block,
    is_extern: bool,
    is_export: bool,
    /// `noreturn fn ...` — the function never gives control back to its
    /// caller. Checked by `sema` (the body must not return, raise, or reach
    /// its end) and carried into the LLVM `noreturn` attribute.
    is_noreturn: bool = false,
    ty: ?*Type = null,
    sym: ?*symbol.Symbol = null,
};

pub const StructField = struct {
    span: Span,
    /// Empty for an anonymous member, whose own fields are promoted into the
    /// enclosing aggregate's scope.
    name: []const u8,
    ty_expr: *TypeExpr,
    ty: ?*Type = null,
};

pub const StructDecl = struct {
    span: Span,
    name: []const u8,
    fields: []StructField,
    /// A `union`: every member starts at offset 0 and the size is the largest
    /// member's, so only one is live at a time. The program owns that choice;
    /// there is no tag.
    is_union: bool = false,
    /// A `packed struct`/`packed union`: no padding between members and an
    /// alignment of 1, which is what makes it cross the C ABI by memory.
    is_packed: bool = false,
    /// `align(N)`: the aggregate is at least `N`-aligned, and its size is rounded
    /// up to a multiple of it. Zero means absent. It never *lowers* an alignment,
    /// matching C's `aligned` attribute, and it wins over `packed` when the two
    /// disagree because the maximum of the two requirements is what both the
    /// measured layout and the emitted type use.
    explicit_align: u32 = 0,
    ty: ?*Type = null,
    sym: ?*symbol.Symbol = null,
};

pub const EnumVariantDecl = struct {
    span: Span,
    name: []const u8,
    value_expr: ?*Expr,
    value: i128 = 0,
    /// The type this variant carries, or null for a plain variant.
    ///
    /// A variant with a payload turns the enum into a **tagged union**: the
    /// value is the discriminator plus a union of every variant's payload, and
    /// an explicit value (`Blue = 4`) is not allowed on such a variant because
    /// the discriminant is not the program's to choose -- see `sema`.
    payload_expr: ?*TypeExpr = null,
};

pub const EnumDecl = struct {
    span: Span,
    name: []const u8,
    backing_expr: ?*TypeExpr,
    variants: []EnumVariantDecl,
    ty: ?*Type = null,
    sym: ?*symbol.Symbol = null,
};

pub const TypeExpr = struct {
    span: Span,
    resolved: ?*Type = null,
    kind: Kind,

    /// One parameter of a function type. A function *type* names no parameters,
    /// only their types, so this carries no name.
    pub const ParamType = struct {
        span: Span,
        ty_expr: *TypeExpr,
    };

    pub const Kind = union(enum) {
        name: []const u8,
        pointer: Pointer,
        array: Array,
        slice: Slice,
        /// `fn(i32, i32) i32` — the signature of a first-class function value.
        fn_type: FnType,
        /// An aggregate written inline where a type is expected, which is only an
        /// anonymous member: `struct { y: i32 }` inside another aggregate. Its
        /// declaration has an empty name and is not registered in any scope, so
        /// it can be reached only through the member it belongs to.
        inline_aggregate: *StructDecl,

        pub const FnType = struct {
            params: []ParamType,
            /// Null for a `void` return.
            ret: ?*TypeExpr,
            /// `throws E` after the return type, or null.
            throws: ?*TypeExpr = null,
        };

        pub const Pointer = struct {
            elem: *TypeExpr,
            is_const: bool,
            /// `*volatile T`: every access through the pointer is an observable
            /// access that the optimizer must keep (MMIO, signal-visible state).
            is_volatile: bool = false,
        };

        pub const Array = struct {
            elem: *TypeExpr,
            /// Null for an inferred-length array; currently only used in types.
            len: ?*Expr,
        };

        pub const Slice = struct {
            elem: *TypeExpr,
            is_const: bool,
        };
    };
};

pub const Block = struct {
    span: Span,
    stmts: []*Stmt,
};

pub const Stmt = struct {
    span: Span,
    kind: Kind,

    pub const Kind = union(enum) {
        expr: *Expr,
        var_decl: *VarDecl,
        block: *Block,
        if_stmt: *IfStmt,
        while_stmt: *WhileStmt,
        return_stmt: *ReturnStmt,
        break_stmt: void,
        continue_stmt: void,
        match_stmt: *MatchStmt,
        for_stmt: *ForStmt,
        defer_stmt: *DeferStmt,
        /// `errdefer { body }` -- the same registration as `defer`, but the body
        /// runs only when an error leaves the owning block while propagating out
        /// of the function; a normal exit disarms it.
        errdefer_stmt: *DeferStmt,
        /// `raise expr;` -- exits the current function with an error of exactly
        /// the type the signature declares in its `throws E` clause.
        raise_stmt: *RaiseStmt,
        /// `asm("template" : outputs : inputs : clobbers);` -- inline
        /// assembly. Statement-shaped and always opaque to the optimizer
        /// (design: docs/development/INLINE_ASSEMBLY_DESIGN.md).
        asm_stmt: *AsmStmt,
        empty: void,
    };

    /// One `asm` statement: the template plus the three colon-separated
    /// sections. The constraint strings are kept exactly as written; `sema`
    /// validates them against the target's vocabulary and the emitter maps
    /// them to LLVM's spelling.
    pub const AsmStmt = struct {
        span: Span,
        /// The decoded template string, in the source spelling (`%N`
        /// references, `%%` for a literal percent).
        template: []const u8,
        outputs: []AsmOperand,
        inputs: []AsmOperand,
        clobbers: []const []const u8,
    };

    pub const AsmOperand = struct {
        /// The source constraint, e.g. `"=r"` or `"m"`.
        constraint: []const u8,
        constraint_span: Span,
        value: *Expr,
    };

    /// `defer { body }` -- runs when the enclosing block is left, however it is
    /// left: falling off the end, `return`, `break` or `continue`.
    ///
    /// The body is a block, not an expression, so a `defer` cannot silently drop
    /// the value of a call the way a bare expression statement might tempt a
    /// reader into believing.
    pub const DeferStmt = struct {
        span: Span,
        body: *Block,
    };

    /// `raise expression;`. The expression is checked against the function's
    /// declared error type; the lowering returns it as the function's error
    /// outcome, after error cleanup has run.
    pub const RaiseStmt = struct {
        span: Span,
        expr: *Expr,
    };

    /// `for (init; cond; step) { body }`. Every clause is optional.
    ///
    /// The init runs once and its variable is scoped to the whole statement --
    /// condition, step and body -- so the loop names its counter without leaking
    /// it afterwards. `cond` omitted means "always", which is how an intentional
    /// infinite loop is written; `break` is then the only exit.
    pub const ForStmt = struct {
        span: Span,
        /// A `let`/`var`/`const` declaration or an expression, or null.
        init: ?*Stmt,
        cond: ?*Expr,
        step: ?*Expr,
        body: *Block,
    };

    /// `match (value) { pattern => { body }, ... , _ => { body } }`.
    ///
    /// One arm per pattern, and at least one pattern must be the wildcard or the
    /// match is not exhaustive -- a match without one would silently do nothing for
    /// a value no arm names, which is the kind of hole Kyn refuses elsewhere.
    pub const MatchStmt = struct {
        span: Span,
        value: *Expr,
        arms: []MatchArm,
    };

    pub const MatchArm = struct {
        span: Span,
        /// Null for the wildcard arm `_`.
        pattern: ?*Expr,
        /// The name the payload is bound to, or null when the arm binds nothing.
        /// Filled from `Variant(name)`; a plain `Variant` arm binds nothing, and a
        /// wildcard can bind nothing because it names no variant to read from.
        binding: ?Binding = null,
        body: *Block,
    };

    pub const Binding = struct {
        span: Span,
        name: []const u8,
        /// The payload's type, filled by sema from the variant.
        ty: ?*Type = null,
        sym: ?*symbol.Symbol = null,
    };

    pub const IfStmt = struct {
        cond: *Expr,
        then_branch: *Block,
        else_branch: ?*Stmt,
    };

    pub const WhileStmt = struct {
        cond: *Expr,
        body: *Block,
    };

    pub const ReturnStmt = struct {
        value: ?*Expr,
    };
};

pub const UnaryOp = enum {
    negate,
    logical_not,
    bit_not,
    address_of,
    dereference,
};

pub const BinaryOp = enum {
    add,
    sub,
    mul,
    div,
    mod,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    shl,
    shr,
    bit_and,
    bit_or,
    bit_xor,
    logical_and,
    logical_or,
};

pub const AssignOp = enum {
    assign,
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

pub const Expr = struct {
    span: Span,
    ty: ?*Type = null,
    kind: Kind,

    pub const Kind = union(enum) {
        int_lit: IntLit,
        float_lit: FloatLit,
        bool_lit: bool,
        char_lit: u32,
        string_lit: StringLit,
        null_lit: void,
        ident: Ident,
        unary: Unary,
        binary: Binary,
        assign: Assign,
        call: Call,
        cast: Cast,
        field: Field,
        index: Index,
        slice: SliceAccess,
        struct_init: StructInit,
        array_lit: []*Expr,
        /// `va_arg()` — a builtin expression, not a call: there is no callee
        /// symbol, and its type is decided by the expected type.
        va_arg: VaArg,
        /// `atomic_load(p, order)` -- a builtin atomic read of `*p`, not a call. The
        /// order is a bare name read by the parser (see `atomicAccess`), so no word
        /// is reserved. Its type is the pointee's.
        atomic_load: AtomicLoad,
        /// `atomic_store(p, v, order)` -- a builtin atomic write of `v` to `*p`.
        atomic_store: AtomicStore,
        /// `atomic_exchange(p, v, order)` -- a builtin read-modify-write that
        /// swaps `v` into `*p` and returns the previous value. Its type is the
        /// pointee's.
        atomic_exchange: AtomicExchange,
        /// `atomic_compare_exchange(p, &expected, desired, success, failure)` --
        /// a builtin that compares `*p` with `*expected`: on success it stores
        /// `desired`, on failure it stores the value it observed into
        /// `*expected`. Its type is `bool`.
        atomic_compare_exchange: AtomicCompareExchange,
        /// `atomic_fetch_add(p, v, order)` and the other `atomic_fetch_*`
        /// builtins -- a read-modify-write that applies the operation to `*p`
        /// and returns the previous value. Its type is the pointee's.
        atomic_fetch: AtomicFetch,
        /// `atomic_fence(order)` -- a builtin atomic thread fence. It has no
        /// operands and its type is void.
        atomic_fence: AtomicFence,
        /// `sizeof(T)` and `alignof(T)` -- a builtin constant of type `usize`
        /// whose value the target's layout decides. The operand is a type, not
        /// an expression, so it is parsed by the postfix rule that names the
        /// builtin and never reaches expression checking.
        layout_query: LayoutQuery,
        /// `offsetof(T, member)` -- the byte offset of a direct member of the
        /// struct or union `T`, as a `usize` constant. Like `sizeof`, the operands
        /// name a type and a member, not an expression.
        offset_query: OffsetQuery,
        /// `try expr` -- evaluates a fallible call exactly once; on failure it
        /// returns that same error from the current function. Binds tighter than
        /// every binary operator.
        try_expr: TryExpr,
        /// `expr catch name => handler` -- the lowest-precedence expression form,
        /// right-associative. On success it produces the operand's value; on
        /// failure it binds the error payload to `name`, evaluates `handler` and
        /// produces the handler's value. The name is scoped to the handler only.
        catch_expr: CatchExpr,

        pub const IntLit = struct {
            value: u128,
        };

        pub const FloatLit = struct {
            value: f64,
        };

        pub const StringLit = struct {
            bytes: []const u8,
        };

        pub const Ident = struct {
            name: []const u8,
            sym: ?*symbol.Symbol = null,
        };

        pub const Unary = struct {
            op: UnaryOp,
            operand: *Expr,
        };

        pub const Binary = struct {
            op: BinaryOp,
            lhs: *Expr,
            rhs: *Expr,
        };

        pub const Assign = struct {
            op: AssignOp,
            target: *Expr,
            value: *Expr,
        };

        pub const Call = struct {
            callee: *Expr,
            args: []*Expr,
            /// Filled by the checker when the callee's signature declares
            /// `throws E`: the call's type is then the internal outcome
            /// transport, and the call may only be consumed by `try` or
            /// `catch`.
            is_fallible: bool = false,
            /// The error enum of a fallible call, filled by the checker.
            throws_ty: ?*Type = null,
            /// The declared success type of the call, filled by the checker.
            ret_ty: ?*Type = null,
            /// Filled by the analyzer when the callee is a variadic `extern`
            /// function, so the back end knows the tail arguments carry their
            /// promoted types rather than declared parameter types.
            is_variadic: bool = false,
            /// Per-argument type the call passes, taken from the declaration for
            /// a fixed parameter and from the C default promotions for a
            /// variadic one. Empty until the analyzer fills it. The back end
            /// converts each argument to this type, so the conversion is written
            /// once in the analyzer instead of being re-derived from the
            /// expression's own type on every emission path.
            arg_types: []*Type = &.{},
        };

        pub const Cast = struct {
            operand: *Expr,
            target: *TypeExpr,
        };

        /// `va_arg()` — retrieve the next argument a C caller passed to a
        /// variadic `export fn`. It carries no type of its own: the type comes
        /// from the expected type at the position where it is written, the same
        /// way an integer literal or a `null` takes its type from context.
        pub const OffsetQuery = struct {
            type_expr: *TypeExpr,
            member: []const u8,
            member_span: Span,
            /// Filled by the checker: the aggregate, the index of the member in
            /// its field list, and the member's byte offset in the layout.
            ty: ?*Type = null,
            field_index: u32 = 0,
            offset: ?u64 = null,
            /// True when the member is promoted out of an anonymous member, so
            /// `offset` is a sum along the path and `field_index` names the
            /// anonymous member at the top level.
            nested: bool = false,
        };

        pub const LayoutQuery = struct {
            type_expr: *TypeExpr,
            is_align: bool,
            /// Filled by the checker: the type whose layout is queried.
            ty: ?*Type = null,
        };

        pub const AtomicLoad = struct {
            ptr: *Expr,
            order: types.MemoryOrder,
        };

        pub const AtomicStore = struct {
            ptr: *Expr,
            value: *Expr,
            order: types.MemoryOrder,
        };

        pub const AtomicExchange = struct {
            ptr: *Expr,
            value: *Expr,
            order: types.MemoryOrder,
        };

        pub const AtomicCompareExchange = struct {
            ptr: *Expr,
            /// The pointer to the comparison value: it holds what `*p` is
            /// compared against and receives the observed value on failure.
            expected: *Expr,
            desired: *Expr,
            success: types.MemoryOrder,
            failure: types.MemoryOrder,
        };

        pub const AtomicFetch = struct {
            op: types.AtomicRmwOp,
            ptr: *Expr,
            value: *Expr,
            order: types.MemoryOrder,
        };

        pub const AtomicFence = struct {
            order: types.MemoryOrder,
        };

        pub const VaArg = struct {
            /// Filled by the checker: the type the caller passed, which is what
            /// the retrieval instruction names.
            ty: ?*Type = null,
        };

        pub const TryExpr = struct {
            operand: *Expr,
        };

        pub const CatchExpr = struct {
            operand: *Expr,
            /// The name the error payload is bound to inside the handler.
            name: []const u8,
            handler: *Expr,
            /// The binding's symbol, filled by the checker; visible only inside
            /// the handler, like a match arm's payload binding.
            sym: ?*symbol.Symbol = null,
        };

        pub const Field = struct {
            base: *Expr,
            name: []const u8,
            /// Resolved struct field index, or enum variant value.
            field_index: u32 = 0,
            /// The chain of field indices to walk to reach the accessed field.
            /// One element for an ordinary field; more when the name was promoted
            /// out of one or more anonymous members. `field_index` is its last
            /// element, which is the field the access names.
            field_path: []const u32 = &.{},
            is_enum_variant: bool = false,
            variant_value: i128 = 0,
            through_pointer: bool = false,
            sym: ?*symbol.Symbol = null,
        };

        pub const Index = struct {
            base: *Expr,
            index: *Expr,
        };

        pub const SliceAccess = struct {
            base: *Expr,
            start: ?*Expr,
            end: ?*Expr,
        };

        pub const StructInit = struct {
            type_expr: *TypeExpr,
            fields: []InitField,
        };

        pub const InitField = struct {
            span: Span,
            name: []const u8,
            value: *Expr,
            index: u32 = 0,
            /// The chain of field indices the promoted name resolves through, so
            /// the emitter can build the nested value the anonymous member needs.
            field_path: []const u32 = &.{},
        };
    };
};

pub fn exprSpan(expr: *const Expr) Span {
    return expr.span;
}

pub fn stmtSpan(stmt: *const Stmt) Span {
    return stmt.span;
}
