//! Versioned C99 ABI (`_v1` symbols) for `zig-audio`.
const std = @import("std");
const audio = @import("audio");

pub const Status = enum(c_int) {
    ok = 0,
    invalid_argument = 1,
    io_error = 2,
    invalid_format = 3,
    unsupported_format = 4,
    out_of_memory = 5,
};

pub const PcmF32 = extern struct {
    samples: ?[*]f32,
    sample_count: usize,
    sample_rate: u32,
    channels: u16,
};

threadlocal var last_err_buf: [256]u8 = @splat(0);

fn setLastError(msg: []const u8) void {
    const n = @min(msg.len, last_err_buf.len - 1);
    @memcpy(last_err_buf[0..n], msg[0..n]);
    last_err_buf[n] = 0;
}

fn clearLastError() void {
    last_err_buf[0] = 0;
}

fn capiAllocator() std.mem.Allocator {
    return std.heap.smp_allocator;
}

fn mapError(e: anyerror) Status {
    setLastError(@errorName(e));
    return switch (e) {
        error.OutOfMemory => .out_of_memory,
        error.UnsupportedFormat => .unsupported_format,
        error.InvalidFormat, error.InvalidHeader, error.TruncatedData, error.CorruptedData => .invalid_format,
        else => .io_error,
    };
}

export fn zig_audio_version_v1() u32 {
    const v = audio.version;
    return @intCast(v.major * 10_000 + v.minor * 100 + v.patch);
}

export fn zig_audio_last_error_v1() [*:0]const u8 {
    return @ptrCast(&last_err_buf);
}

export fn zig_audio_decode_mono16k_bytes_v1(
    bytes: ?[*]const u8,
    len: usize,
    out_pcm: ?*PcmF32,
) Status {
    clearLastError();
    const out = out_pcm orelse return .invalid_argument;
    const b = bytes orelse return .invalid_argument;
    if (len == 0) return .invalid_argument;

    const a = capiAllocator();
    var loaded = audio.Audio.loadFromMemory(a, b[0..len]) catch |e| return mapError(e);
    defer loaded.deinit();

    const total: usize = @intCast(loaded.totalSamples());
    if (total == 0 or loaded.sample_rate == 0 or loaded.channels == 0) return .invalid_format;

    const mono = a.alloc(f32, total) catch return .out_of_memory;
    const ch_f: f32 = @floatFromInt(loaded.channels);
    var idx: usize = 0;
    for (loaded.frames.items) |*f| {
        for (0..@as(usize, @intCast(f.num_samples))) |s| {
            var acc: f32 = 0;
            for (0..loaded.channels) |ch| {
                acc += f.getSampleF32(s, @intCast(ch));
            }
            mono[idx] = acc / ch_f;
            idx += 1;
        }
    }

    if (loaded.sample_rate == 16_000) {
        out.* = .{
            .samples = mono.ptr,
            .sample_count = mono.len,
            .sample_rate = 16_000,
            .channels = 1,
        };
        return .ok;
    }

    defer a.free(mono);
    const resampled = audio.processing.resample(a, mono, loaded.sample_rate, 16_000, 1, .best) catch |e| return mapError(e);
    out.* = .{
        .samples = resampled.ptr,
        .sample_count = resampled.len,
        .sample_rate = 16_000,
        .channels = 1,
    };
    return .ok;
}

export fn zig_audio_pcm_free_v1(pcm: ?*PcmF32) void {
    const p = pcm orelse return;
    if (p.samples) |ptr| {
        if (p.sample_count > 0) {
            capiAllocator().free(ptr[0..p.sample_count]);
        }
    }
    p.* = .{ .samples = null, .sample_count = 0, .sample_rate = 0, .channels = 0 };
}

test "C ABI version and invalid input handling" {
    const packed_version = zig_audio_version_v1();
    try std.testing.expectEqual(audio.VERSION.MAJOR, packed_version / 10_000);
    try std.testing.expectEqual(audio.VERSION.MINOR, packed_version / 100 % 100);
    try std.testing.expectEqual(audio.VERSION.PATCH, packed_version % 100);
    var pcm: PcmF32 = .{ .samples = null, .sample_count = 0, .sample_rate = 0, .channels = 0 };
    try std.testing.expectEqual(Status.invalid_argument, zig_audio_decode_mono16k_bytes_v1(null, 0, &pcm));
}
