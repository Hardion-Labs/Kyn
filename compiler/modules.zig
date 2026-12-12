//! Shared lexer/parser/source frontend modules for project dependency scanning.

pub const source = @import("source.zig");
pub const diagnostics = @import("diagnostics.zig");
pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");

/// The command-line option parser, shared by both CLIs so that `kync` and
/// `kyn-build` accept and reject options the same way and report the same
/// failures. It has no dependencies beyond `std`.
pub const cli = @import("cli.zig");
