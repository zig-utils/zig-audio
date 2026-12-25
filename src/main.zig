const std = @import("std");
const audio = @import("audio");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var stdout_buf: [4096]u8 = undefined;
    var stdout_w = std.Io.File.stdout().writer(io, &stdout_buf);
    const out = &stdout_w.interface;

    if (args.len < 2 or std.mem.eql(u8, args[1], "-h") or std.mem.eql(u8, args[1], "--help")) {
        try out.print("zig-audio {f} (cpu: {s})\nUsage: zig-audio <info|version> [file]\n", .{ audio.version, @tagName(audio.cpu.detect()) });
        try out.flush();
        return;
    }

    if (std.mem.eql(u8, args[1], "version") or std.mem.eql(u8, args[1], "--version") or std.mem.eql(u8, args[1], "-V")) {
        try out.print("zig-audio {f} (cpu: {s})\n", .{ audio.version, @tagName(audio.cpu.detect()) });
        try out.flush();
        return;
    }

    if (std.mem.eql(u8, args[1], "info") and args.len >= 3) {
        var loaded = try audio.Audio.loadWithIo(gpa, io, args[2]);
        defer loaded.deinit();
        try out.print("sample_rate={d} channels={d} samples={d} duration_s={d:.3}\n", .{
            loaded.sample_rate,
            loaded.channels,
            loaded.totalSamples(),
            loaded.duration(),
        });
        try out.flush();
        return;
    }

    try out.print("zig-audio {f}: unknown command '{s}'\n", .{ audio.version, args[1] });
    try out.flush();
    std.process.exit(2);
}
