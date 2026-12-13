//! Test aggregator for the inspection tools.
//!
//! `tools/` holds library code as well as executables, so its tests need an
//! entry point of their own; importing a module here makes its tests part of
//! `zig build test` the same way `compiler/tests.zig` does for the compiler.

const std = @import("std");

test {
    _ = @import("elf.zig");
    _ = @import("size.zig");
    _ = @import("bench.zig");
    _ = @import("project.zig");
    _ = @import("kyn_cli");
}
