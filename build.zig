const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const exe = b.addExecutable(.{
        .name = "kync",
        .root_module = b.createModule(.{
            .root_source_file = b.path("compiler/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(exe);

    const builder_module = b.createModule(.{
        .root_source_file = b.path("build-system/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    builder_module.addImport("kyn_compiler_frontend", b.createModule(.{
        .root_source_file = b.path("compiler/modules.zig"),
        .target = target,
        .optimize = optimize,
    }));
    const builder = b.addExecutable(.{ .name = "kyn-build", .root_module = builder_module });
    b.installArtifact(builder);

    // `kyn-elf` is an inspection tool, not part of the compile path: it reads
    // what `kync emit-obj` produced and reports it. `tools/main.zig` and its
    // library modules live in `tools/`, so no compiler module is linked in.
    // One `Module` for the shared option parser, imported by both tools under
    // the same name, so there is exactly one copy of `cli.zig` in the repo and
    // no tool reaches across into `compiler/` by a relative path.
    const cli_module = b.createModule(.{
        .root_source_file = b.path("compiler/cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    const elf_tool = b.addExecutable(.{
        .name = "kyn-elf",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kyn_cli", .module = cli_module }},
        }),
    });
    b.installArtifact(elf_tool);

    // `kyn` is the user-facing entry point. It owns no compilation logic: it
    // resolves the sibling tools and delegates, so an installed prefix needs
    // only these four binaries and there is one implementation per behaviour.
    const kyn_tool = b.addExecutable(.{
        .name = "kyn",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/kyn.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kyn_cli", .module = cli_module }},
        }),
    });
    b.installArtifact(kyn_tool);

    // The tool library and the shared option parser are also tested on their
    // own: `tools/elf.zig` and `compiler/cli.zig` are library code with no
    // `main`, so without this step their unit tests would only run when a
    // binary happened to exercise them.
    const tool_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "kyn_cli", .module = cli_module }},
        }),
    });
    const run_tool_tests = b.addRunArtifact(tool_tests);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the Kyn compiler");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("compiler/tests.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run compiler and tool unit tests");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&run_tool_tests.step);

    const integration = b.addSystemCommand(&.{ "bash", "tests/integration/run.sh", "--no-build" });
    integration.step.dependOn(b.getInstallStep());
    const integration_step = b.step("integration", "Run end-to-end integration tests");
    integration_step.dependOn(&integration.step);
}
