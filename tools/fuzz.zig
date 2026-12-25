const std = @import("std");
const audio = @import("audio");

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const iterations = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 10_000;
    const seed = if (args.len > 2) try std.fmt.parseInt(u64, args[2], 10) else 0x5eed_5eed;

    var prng = std.Random.DefaultPrng.init(seed);
    const rng = prng.random();
    var buf: [512]u8 = undefined;

    for (0..iterations) |_| {
        const len = rng.uintLessThan(usize, buf.len + 1);
        rng.bytes(buf[0..len]);
        if (audio.Audio.loadFromMemory(a, buf[0..len])) |loaded| {
            var tmp = loaded;
            tmp.deinit();
        } else |_| {}
    }
    std.debug.print("fuzz: {d} cases, seed {d}, ok\n", .{ iterations, seed });
}
