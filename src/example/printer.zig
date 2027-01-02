pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const aa = init.arena.allocator();
    const args = try init.minimal.args.toSlice(aa);
    std.log.info("hello, printer here: {s}", .{args[1]});

    const file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);

    const exe_path = if (builtin.os.tag == .windows)
        args[2]
    else
        args[1];

    const lookup = try defmt.lookup_from_file(aa, io, file, "mz_defmt");
    if (lookup.len == 0) {
        std.log.err("Failed to get any print info", .{});
        return error.NoPrintInfo;
    }

    var child = try std.process.spawn(io, .{
        .argv = &.{exe_path},
        .stderr = .pipe,
    });

    var bufs: [2][4096]u8 = undefined;
    var child_stderr = child.stderr.?.reader(io, &bufs[0]);
    var stdout = std.Io.File.stdout().writer(io, &bufs[1]);
    var printer: defmt.Printer = .{
        .reader = &child_stderr.interface,
        .lookup = lookup,
    };

    const writer = &stdout.interface;
    while (true) {
        printer.process_record(writer) catch |err| switch (err) {
            error.EndOfStream => break,
            else => |e| return e,
        };

        try writer.writeByte('\n');
        try writer.flush();
    }

    const term = try child.wait(io);
    if (term != .exited or term.exited != 0)
        std.log.err("term: {}", .{term});
}

const defmt = @import("defmt");
const builtin = @import("builtin");

const std = @import("std");
const elf = std.elf;
