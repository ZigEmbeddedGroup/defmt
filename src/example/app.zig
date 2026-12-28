pub const std_options: std.Options = .{ .logFn = log_fn };

var stderr: std.Io.File.Writer = undefined;

fn log_fn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    defmt.log(&stderr.interface, level, scope, fmt, args) catch unreachable;
    stderr.interface.flush() catch unreachable;
}

pub fn main(init: std.process.Init) void {
    stderr = std.Io.File.stderr().writer(init.io, &.{});

    std.log.info("hello world", .{});
    std.log.err("comptime_int is {X}", .{20});
    std.log.err("comptime_float is {}", .{1.5});

    const num1: u32 = 10;
    std.log.warn("runtime 32-bit dec: {}", .{num1});
    std.log.warn("runtime 32-bit bin: 0b{b}", .{num1});
    std.log.warn("runtime 32-bit hex: 0x{x}", .{num1});
    std.log.warn("runtime 32-bit HEX: 0x{X}", .{num1});
    std.log.warn("runtime 32-bit oct: 0o{o}", .{num1});

    const float1: f32 = 15.44;
    std.log.warn("runtime f32: {}", .{float1});
}

const std = @import("std");
const defmt = @import("defmt");
