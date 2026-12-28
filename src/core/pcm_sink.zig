//! Synchronous, interleaved native-f32 output shared by the compressed decoders.
const std = @import("std");
const AudioFrame = @import("frame.zig").AudioFrame;
const Allocator = std.mem.Allocator;

pub const Format = struct { sample_rate: u32, channels: u8 };

/// Samples are borrowed until the callback returns. Returning an error stops decoding.
pub const Sink = struct {
    /// Container track ID (MP4 track_ID or Matroska TrackNumber).
    /// Null selects the first supported audio track.
    track_id: ?u64 = null,
    context: *anyopaque,
    writeFn: *const fn (*anyopaque, []const f32, Format) anyerror!void,

    pub fn write(self: Sink, samples: []const f32, format: Format) !void {
        if (format.channels == 0 or format.sample_rate == 0 or samples.len % format.channels != 0) return error.InvalidFrameData;
        if (samples.len != 0) try self.writeFn(self.context, samples, format);
    }
};

/// All counts are in frames per channel, including when a cut crosses packets.
pub const Trim = struct {
    skip: usize = 0,
    remaining: usize = std.math.maxInt(usize),

    pub fn apply(self: *Trim, samples: []f32, channels: u8) []f32 {
        const frames = samples.len / channels;
        const start = @min(self.skip, frames);
        self.skip -= start;
        const count = @min(frames - start, self.remaining);
        self.remaining -= count;
        return samples[start * channels .. (start + count) * channels];
    }
};

/// Adapter for the owning AudioFrame APIs.
pub const Collector = struct {
    allocator: Allocator,
    bytes: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Collector) void {
        self.bytes.deinit(self.allocator);
    }

    pub fn sink(self: *Collector) Sink {
        return .{ .context = self, .writeFn = append };
    }

    fn append(ctx: *anyopaque, samples: []const f32, _: Format) !void {
        const self: *Collector = @ptrCast(@alignCast(ctx));
        if (@import("builtin").cpu.arch.endian() == .little) {
            try self.bytes.appendSlice(self.allocator, std.mem.sliceAsBytes(samples));
        } else {
            const bytes = try self.bytes.addManyAsSlice(self.allocator, samples.len * 4);
            for (samples, 0..) |v, i| std.mem.writeInt(u32, bytes[i * 4 ..][0..4], @bitCast(v), .little);
        }
    }

    pub fn finish(self: *Collector, format: Format) !AudioFrame {
        if (format.channels == 0 or format.sample_rate == 0) return error.InvalidFrameData;
        const bytes = try self.bytes.toOwnedSlice(self.allocator);
        return AudioFrame.initFromData(self.allocator, bytes, bytes.len / 4 / format.channels, .f32le, format.channels, format.sample_rate);
    }
};

pub fn collect(allocator: Allocator, data: []const u8, comptime decode: anytype) !AudioFrame {
    var output = Collector{ .allocator = allocator };
    defer output.deinit();
    const format = try decode(allocator, data, output.sink());
    return output.finish(format);
}

pub const PacketSlice = struct {
    packets: []const []const u8,
    pub fn next(self: *PacketSlice) !?[]const u8 {
        if (self.packets.len == 0) return null;
        const packet = self.packets[0];
        self.packets = self.packets[1..];
        return packet;
    }
};
