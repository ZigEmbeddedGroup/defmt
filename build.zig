/// This mode is compile-time configuration for this package when you use it for
/// logging in your application. It defines the selection logic around
/// std-based custom formatting code and deferred formatting
pub const StdFormatMode = enum {
    /// `{f}` with no `deferred_format` declaration on a type results in a compiler
    /// error
    disabled,
    /// `{f}` on a type with no `deferred_format` declaration is replaced with:
    ///
    /// `<custom format() dropped>`
    dropped,
    /// `{f}` on a type with no `deferred_format` will fall back to `format()`.
    /// The application performs the formatting and streams it along with the
    /// other records. This will pull formatting code into your application,
    /// which is one of the problems this package is trying to solve.
    reluctant,
    /// All `{f}`s will prefer `format()` over `deferred_format`, streaming
    /// the result with all the other records. This will pull formatting code
    /// into your application, which is one of the problems this package is
    /// trying to solve.
    preferred,
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const std_format_mode = b.option(StdFormatMode, "std_format_mode", "") orelse .disabled;
    const section_name = b.option([]const u8, "section_name", "") orelse "mz_defmt";
    const print_info_size_max = b.option(u32, "print_info_size_max", "") orelse (4 * 1024 * 1024);
    const eval_branch_quota = b.option(u32, "eval_branch_quota", "") orelse 100_000;

    const config = b.addOptions();
    config.addOption([]const u8, "section_name", section_name);
    config.addOption(u32, "print_info_size_max", print_info_size_max);
    config.addOption(u32, "eval_branch_quota", eval_branch_quota);
    config.addOption(StdFormatMode, "std_format_mode", std_format_mode);

    const defmt = b.addModule("defmt", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
        .use_llvm = true,
        .use_lld = true,
        .imports = &.{
            .{ .name = "config", .module = config.createModule() },
        },
    });

    const unit_test = b.addTest(.{
        .root_module = defmt,
    });
    const unit_test_run = b.addRunArtifact(unit_test);
    const test_step = b.step("test", "");
    test_step.dependOn(&unit_test_run.step);

    const integration_test = b.step("integration", "");
    const example_app = b.addExecutable(.{
        .name = "example_app",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/example/app.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "defmt", .module = defmt },
            },
            .strip = false,
        }),
    });
    b.installArtifact(example_app);

    const example_printer = b.addExecutable(.{
        .name = "example_printer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/example/printer.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "defmt", .module = defmt },
            },
        }),
    });
    b.installArtifact(example_printer);

    const example_printer_run = b.addRunArtifact(example_printer);

    if (target.result.os.tag == .windows)
        example_printer_run.addFileArg(example_app.getEmittedPdb());

    example_printer_run.addFileArg(example_app.getEmittedBin());
    integration_test.dependOn(&example_printer_run.step);

    const test_config = b.addOptions();
    test_config.addOptionPath("integration_stdout", example_printer_run.captureStdOut(.{}));

    const snapshot = b.createModule(.{
        .root_source_file = b.path("src/snapshot.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
        .imports = &.{
            .{ .name = "config", .module = test_config.createModule() },
        },
    });

    const snapshot_test = b.addTest(.{
        .root_module = snapshot,
    });

    const ci_step = b.step("ci", "");
    ci_step.dependOn(integration_test);
    ci_step.dependOn(test_step);
    ci_step.dependOn(&snapshot_test.step);
}

const std = @import("std");
