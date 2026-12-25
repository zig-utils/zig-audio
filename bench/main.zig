const std = @import("std");
const bench = @import("bench");
const audio = @import("audio");

var pcm_48k: [4800]f32 = undefined;
var pcm_16k: [1600]f32 = undefined;
var resampler: audio.Resampler = undefined;
var sink: f32 = 0;

fn benchResample100ms() void {
    resampler.resample(&pcm_48k, &pcm_16k);
    sink += pcm_16k[0];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const out_path = if (args.len > 1) args[1] else "zig-out/bench.json";
    if (std.fs.path.dirname(out_path)) |dir| try std.Io.Dir.cwd().createDirPath(init.io, dir);

    for (&pcm_48k, 0..) |*s, i| s.* = @sin(2.0 * std.math.pi * 440.0 * @as(f32, @floatFromInt(i)) / 48000.0);
    resampler = try audio.Resampler.init(init.gpa, 48_000, 16_000, 1, .best);
    defer resampler.deinit();

    var suite = bench.BenchmarkSuite.init(init.gpa, init.io);
    defer suite.deinit();
    try suite.add("resample 48k->16k 100ms (32-tap sinc)", benchResample100ms);
    suite.setBaseline(out_path);
    try suite.run();
    std.mem.doNotOptimizeAway(sink);
}
