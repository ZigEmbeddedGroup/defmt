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
    const section_name = b.option([]const u8, "section_name", "") orelse "microzig_defmt";
    const print_info_size_max = b.option(u32, "print_info_size_max", "") orelse (4 * 1024 * 1024);
    const eval_branch_quota = b.option(u32, "eval_branch_quota", "") orelse 100_000;

    // For embedded applications, you control the linkerscript so you need to
    // create them. On Linux, the default linker script creates these marker
    // symbols for us.
    const section_marker_start = b.option([]const u8, "section_marker_start", "") orelse
        b.fmt("__start_{s}", .{section_name});

    const section_marker_end = b.option([]const u8, "section_marker_end", "") orelse
        b.fmt("__end_{s}", .{section_name});

    const config = b.addOptions();
    config.addOption([]const u8, "section_name", section_name);
    config.addOption([]const u8, "section_marker_start", section_marker_start);
    config.addOption([]const u8, "section_marker_end", section_marker_end);
    config.addOption(u32, "print_info_size_max", print_info_size_max);
    config.addOption(u32, "eval_branch_quota", eval_branch_quota);
    config.addOption(StdFormatMode, "std_format_mode", std_format_mode);

    const defmt = b.addModule("defmt", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .strip = false,
        .imports = &.{
            .{ .name = "config", .module = config.createModule() },
        },
    });

    const unit_tests = b.addTest(.{
        .root_module = defmt,
    });
    const unit_tests_run = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "");
    test_step.dependOn(&unit_tests_run.step);

    const integration_test = b.step("integration", "");
    // Only going to work for targets that output ELF, for now.
    if (target.result.os.tag == .linux) {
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
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "defmt", .module = defmt },
                },
            }),
        });
        b.installArtifact(example_printer);

        const example_printer_run = b.addRunArtifact(example_printer);
        example_printer_run.addArtifactArg(example_app);
        integration_test.dependOn(&example_printer_run.step);
        integration_test.dependOn(b.getInstallStep());
    }
}

const std = @import("std");
