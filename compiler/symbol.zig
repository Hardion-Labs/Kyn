//! Semantic symbols: locals, globals, functions, types and enum variants.

const std = @import("std");
const types = @import("types.zig");
const consteval = @import("consteval.zig");

/// The resolution of a `const` global, so that a reference resolves it once and a
/// cycle is seen while it is still `resolving`.
pub const ConstState = enum { unresolved, resolving, done, failed };

pub const Kind = enum {
    local,
    global,
    function,
    struct_type,
    enum_type,
    enum_variant,
};

pub const Symbol = struct {
    id: u32,
    name: []const u8,
    owner_module_id: u32 = 0,
    is_public: bool = true,
    link_name: []const u8 = "",
    kind: Kind,
    ty: *types.Type,
    /// Whether the binding can be assigned through its own name.
    mutable: bool = true,
    /// For enum variants: the integer value.
    variant_value: i128 = 0,
    /// For a `const` global whose initializer is a constant of integer or
    /// `bool` type: its value, set once by `sema` and read by every evaluator.
    const_value: ?consteval.Value = null,
    /// Where a `const` global is in its own resolution; see `sema.zig`.
    const_state: ConstState = .unresolved,
    /// For functions: whether the symbol is defined in Kyn.
    is_extern: bool = false,
    is_export: bool = false,
    /// For functions: whether the declaration is `noreturn`, so a call to it
    /// never gives control back and the end-reachability analysis may treat
    /// the call as diverging.
    is_noreturn: bool = false,
    /// For `extern` functions: whether the declaration ends in `...`, so calls
    /// may pass more arguments than the fixed parameters.
    is_variadic: bool = false,
};
