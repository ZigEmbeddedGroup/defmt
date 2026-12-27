reader: *std.Io.Reader,
lookup: []const PrintInfo,

/// Process a single record, flushes the writer.
pub fn process_record(p: *Printer, w: *std.Io.Writer) !void {
    const id = try p.reader.takeLeb128(u32);
    log.info("read id: {}", .{id});
    if (id >= p.lookup.len)
        return error.InvalidID;

    try format_stream(&p.lookup[id], p.reader, w);
}

pub fn format_stream(
    print_info: *const PrintInfo,
    r: *std.Io.Reader,
    w: *std.Io.Writer,
) !void {
    if (print_info.level) |level| {
        const level_str: []const u8 = switch (level) {
            .err => "[ERROR] ",
            .warn => "[WARN ] ",
            .info => "[INFO ] ",
            .debug => "[DEBUG] ",
        };

        try w.writeAll(level_str);
    }

    if (print_info.scope) |scope|
        try w.print("({s}) ", .{scope});

    for (print_info.instructions) |insn| {
        switch (insn) {
            .text => |str| try w.writeAll(str),
            .value => |value| switch (value.wire_info) {
                .int => |int| {
                    const specifier_arg = value.placeholder.specifier_arg;
                    const mode: std.fmt.Number.Mode, const case: std.fmt.Case = switch (specifier_arg.len) {
                        0 => .{ .decimal, .lower },
                        1 => switch (specifier_arg[0]) {
                            'd' => .{ .decimal, .lower },
                            'x' => .{ .hex, .lower },
                            'X' => .{ .hex, .upper },
                            'b' => .{ .binary, .lower },
                            'o' => .{ .octal, .lower },
                            else => @panic("TODO: int fmt"),
                        },
                        else => @panic("TODO: more than one fmt char"),
                    };
                    const options: std.fmt.Number = .{
                        .mode = mode,
                        .case = case,
                        .fill = value.placeholder.fill,
                        .alignment = value.placeholder.alignment,
                    };

                    const byte_count = @divCeil(int.bits, 8);
                    const buf = try r.peek(byte_count);
                    try print_int(w, int, buf, options);
                    r.toss(byte_count);
                },
                .float => |float| {
                    const specifier_arg = value.placeholder.specifier_arg;
                    const mode: std.fmt.Number.Mode, const case: std.fmt.Case = switch (specifier_arg.len) {
                        0 => .{ .decimal, .lower },
                        1 => switch (specifier_arg[0]) {
                            'd' => .{ .decimal, .lower },
                            //'x' => .{ .hex, .lower },
                            //'X' => .{ .hex, .upper },
                            'e' => .{ .scientific, .lower },
                            'E' => .{ .scientific, .upper },
                            else => {
                                std.log.err("float fmt: {c}", .{specifier_arg[0]});
                                @panic("TODO: float fmt");
                            },
                        },
                        else => @panic("TODO: more than one fmt char"),
                    };
                    const options: std.fmt.Number = .{
                        .mode = mode,
                        .case = case,
                        .fill = value.placeholder.fill,
                        .alignment = value.placeholder.alignment,
                    };
                    const byte_count = @divCeil(float.bits, 8);
                    const buf = try r.peek(byte_count);
                    try print_float(w, float, buf, options);
                },
                else => {
                    @panic("TODO: value variant");
                },
            },
        }
    }
}

fn Float(comptime bits: usize) type {
    return switch (bits) {
        16 => f16,
        32 => f32,
        64 => f64,
        80 => f80,
        128 => f128,
        else => unreachable,
    };
}

fn print_float(
    w: *std.Io.Writer,
    type_info: std.lang.Type.Float,
    /// Always little endian
    buffer: []const u8,
    num_options: std.fmt.Number,
) !void {
    var reader: std.Io.Reader = .fixed(buffer);
    inline for (&.{ 16, 32, 64, 80, 128 }) |float_bits| {
        if (type_info.bits == float_bits) {
            const F = Float(float_bits);
            const value = try reader.takeArray(@divExact(float_bits, 8));
            try w.printFloat(@as(F, @bitCast(value.*)), num_options);
            return;
        }
    }
}

fn print_int(
    w: *std.Io.Writer,
    type_info: std.lang.Type.Int,
    /// Always little endian
    buffer: []const u8,
    num_options: std.fmt.Number,
) !void {
    const options = std.fmt.Options{
        .precision = num_options.precision,
        .width = num_options.width,
        .alignment = num_options.alignment,
        .fill = num_options.fill,
    };

    const base = num_options.mode.base() orelse 10;
    var reader: std.Io.Reader = .fixed(buffer);
    inline for (&.{ .signed, .unsigned }) |signedness| {
        inline for (1..65) |bits| {
            if (type_info.signedness == signedness and type_info.bits == bits) {
                const wire_bits = @divCeil(bits, 8) * 8;
                const WireInt = @Int(signedness, wire_bits);

                std.log.info("reader: {}", .{reader.end});
                const value = reader.takeInt(WireInt, .little) catch |err| {
                    std.log.err("failed takeInt: signedness={} bits={} wire_bits={}", .{ signedness, bits, wire_bits });
                    return err;
                };
                std.log.info("just read: {}", .{value});

                try w.printInt(@as(@Int(signedness, bits), @truncate(value)), base, num_options.case, options);
                return;
            }
        }
    }

    @panic("TODO: arbitrary sized integers");
}

const Printer = @This();

const defmt = @import("root.zig");
const PrintInfo = defmt.PrintInfo;

const std = @import("std");
const log = std.log.scoped(.printer);
