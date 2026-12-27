// Home Audio Library - FLAC Format
// Free Lossless Audio Codec decoder/encoder

const pcm_output = @import("../core/pcm_sink.zig");
const std = @import("std");
const types = @import("../core/types.zig");
const frame_mod = @import("../core/frame.zig");
const err = @import("../core/error.zig");

pub const AudioFrame = frame_mod.AudioFrame;
pub const SampleFormat = types.SampleFormat;
pub const ChannelLayout = types.ChannelLayout;
pub const Timestamp = types.Timestamp;
pub const Duration = types.Duration;
pub const Metadata = types.Metadata;
pub const AudioError = err.AudioError;

// ============================================================================
// FLAC Constants
// ============================================================================

const FLAC_MAGIC = "fLaC".*;

/// Metadata block types
pub const MetadataBlockType = enum(u7) {
    streaminfo = 0,
    padding = 1,
    application = 2,
    seektable = 3,
    vorbis_comment = 4,
    cuesheet = 5,
    picture = 6,
    invalid = 127,
    _,
};

/// Channel assignment
pub const ChannelAssignment = enum(u4) {
    independent = 0, // Independent channels
    left_side = 1, // Left + Side
    right_side = 2, // Right + Side
    mid_side = 3, // Mid + Side
    _,
};

// ============================================================================
// FLAC Stream Info
// ============================================================================

pub const StreamInfo = struct {
    /// Minimum block size (in samples)
    min_block_size: u16,

    /// Maximum block size (in samples)
    max_block_size: u16,

    /// Minimum frame size (in bytes, 0 = unknown)
    min_frame_size: u24,

    /// Maximum frame size (in bytes, 0 = unknown)
    max_frame_size: u24,

    /// Sample rate in Hz
    sample_rate: u20,

    /// Number of channels (1-8)
    channels: u3,

    /// Bits per sample (4-32)
    bits_per_sample: u5,

    /// Total samples (0 = unknown)
    total_samples: u36,

    /// MD5 signature of unencoded audio
    md5_signature: [16]u8,

    const Self = @This();

    /// Parse from 34-byte STREAMINFO block
    pub fn parse(data: []const u8) !Self {
        if (data.len < 34) return AudioError.TruncatedData;
        const packed_stream_info = std.mem.readInt(u32, data[10..14], .big);

        return Self{
            .min_block_size = std.mem.readInt(u16, data[0..2], .big),
            .max_block_size = std.mem.readInt(u16, data[2..4], .big),
            .min_frame_size = @truncate(std.mem.readInt(u24, data[4..7], .big)),
            .max_frame_size = @truncate(std.mem.readInt(u24, data[7..10], .big)),
            .sample_rate = @truncate(packed_stream_info >> 12),
            .channels = @truncate((packed_stream_info >> 9) & 0x07),
            .bits_per_sample = @truncate((packed_stream_info >> 4) & 0x1F),
            .total_samples = @truncate((@as(u64, packed_stream_info & 0x0F) << 32) |
                std.mem.readInt(u32, data[14..18], .big)),
            .md5_signature = data[18..34].*,
        };
    }

    /// Get duration in seconds
    pub fn getDuration(self: Self) f64 {
        if (self.total_samples == 0 or self.sample_rate == 0) return 0;
        return @as(f64, @floatFromInt(self.total_samples)) / @as(f64, @floatFromInt(self.sample_rate));
    }

    /// Get sample format
    pub fn getSampleFormat(self: Self) SampleFormat {
        const bps = @as(u8, self.bits_per_sample) + 1;
        if (bps <= 8) return .u8;
        if (bps <= 16) return .s16le;
        if (bps <= 24) return .s24le;
        return .s32le;
    }

    /// Get channel count
    pub fn getChannelCount(self: Self) u8 {
        return @as(u8, self.channels) + 1;
    }
};

// ============================================================================
// Vorbis Comment
// ============================================================================

pub const VorbisComment = struct {
    vendor: []const u8,
    comments: std.ArrayList(Comment),
    allocator: std.mem.Allocator,

    pub const Comment = struct {
        field: []const u8,
        value: []const u8,
    };

    const Self = @This();

    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Self {
        if (data.len < 8) return AudioError.TruncatedData;

        var pos: usize = 0;

        // Vendor length (little-endian)
        const vendor_len = std.mem.readInt(u32, data[pos..][0..4], .little);
        pos += 4;

        if (pos + vendor_len > data.len) return AudioError.TruncatedData;
        const vendor = try allocator.dupe(u8, data[pos..][0..vendor_len]);
        errdefer allocator.free(vendor);
        pos += vendor_len;

        // Comment count
        if (pos + 4 > data.len) return AudioError.TruncatedData;
        const comment_count = std.mem.readInt(u32, data[pos..][0..4], .little);
        pos += 4;

        var comments: std.ArrayList(Comment) = .empty;
        errdefer {
            for (comments.items) |c| {
                allocator.free(c.field);
                allocator.free(c.value);
            }
            comments.deinit(allocator);
        }

        for (0..comment_count) |_| {
            if (pos + 4 > data.len) break;

            const comment_len = std.mem.readInt(u32, data[pos..][0..4], .little);
            pos += 4;

            if (pos + comment_len > data.len) break;
            const comment_data = data[pos..][0..comment_len];
            pos += comment_len;

            // Find '=' separator
            if (std.mem.indexOf(u8, comment_data, "=")) |eq_pos| {
                const field = try allocator.dupe(u8, comment_data[0..eq_pos]);
                errdefer allocator.free(field);
                const value = try allocator.dupe(u8, comment_data[eq_pos + 1 ..]);
                errdefer allocator.free(value);
                try comments.append(allocator, .{ .field = field, .value = value });
            }
        }

        return Self{
            .vendor = vendor,
            .comments = comments,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.vendor);
        for (self.comments.items) |c| {
            self.allocator.free(c.field);
            self.allocator.free(c.value);
        }
        self.comments.deinit(self.allocator);
    }

    /// Get a field value (case-insensitive)
    pub fn get(self: *const Self, field: []const u8) ?[]const u8 {
        for (self.comments.items) |c| {
            if (std.ascii.eqlIgnoreCase(c.field, field)) {
                return c.value;
            }
        }
        return null;
    }

    /// Convert to Metadata
    pub fn toMetadata(self: *const Self) Metadata {
        var meta = Metadata{};

        meta.title = self.get("TITLE");
        meta.artist = self.get("ARTIST");
        meta.album = self.get("ALBUM");
        meta.album_artist = self.get("ALBUMARTIST");
        meta.genre = self.get("GENRE");
        meta.comment = self.get("COMMENT");

        if (self.get("DATE") orelse self.get("YEAR")) |year_str| {
            meta.year = std.fmt.parseInt(u16, year_str[0..@min(4, year_str.len)], 10) catch null;
        }

        if (self.get("TRACKNUMBER")) |track_str| {
            meta.track_number = std.fmt.parseInt(u16, track_str, 10) catch null;
        }

        return meta;
    }
};

// ============================================================================
// FLAC Frame Header
// ============================================================================

pub const FlacFrameHeader = struct {
    /// Variable block size (vs fixed)
    variable_block_size: bool,

    /// Block size in samples
    block_size: u16,

    /// Sample rate (0 = use streaminfo)
    sample_rate: u32,

    /// Channel assignment
    channel_assignment: u4,

    /// Bits per sample (0 = use streaminfo)
    bits_per_sample: u8,

    /// Frame or sample number
    frame_or_sample_number: u64,

    /// CRC-8 of header
    crc8: u8,

    const Self = @This();

    pub fn parse(data: []const u8) !Self {
        if (data.len < 4) return AudioError.TruncatedData;

        // Sync code (14 bits: 0x3FFE)
        if (data[0] != 0xFF or (data[1] & 0xFC) != 0xF8) {
            return AudioError.SyncLost;
        }

        const variable = (data[1] & 0x01) != 0;
        const block_size_code: u4 = @truncate(data[2] >> 4);
        const sample_rate_code: u4 = @truncate(data[2]);
        const channel_assignment: u4 = @truncate((data[3] >> 4) & 0x0F);
        const bits_per_sample_code: u3 = @truncate(data[3] >> 1);

        // Decode block size
        const block_size: u16 = switch (block_size_code) {
            0 => return AudioError.InvalidFrameData,
            1 => 192,
            2...5 => |c| @as(u16, 576) << @intCast(c - 2),
            6 => 0, // Get from end of header (8-bit)
            7 => 0, // Get from end of header (16-bit)
            8...15 => |c| @as(u16, 256) << @intCast(c - 8),
        };

        // Decode sample rate
        const sample_rate: u32 = switch (sample_rate_code) {
            0 => 0, // Use streaminfo
            1 => 88200,
            2 => 176400,
            3 => 192000,
            4 => 8000,
            5 => 16000,
            6 => 22050,
            7 => 24000,
            8 => 32000,
            9 => 44100,
            10 => 48000,
            11 => 96000,
            12...14 => 0, // Get from end of header
            15 => return AudioError.InvalidFrameData,
        };

        // Decode bits per sample
        const bits_per_sample: u8 = switch (bits_per_sample_code) {
            0 => 0, // Use streaminfo
            1 => 8,
            2 => 12,
            3 => return AudioError.InvalidFrameData,
            4 => 16,
            5 => 20,
            6 => 24,
            7 => 32,
        };

        return Self{
            .variable_block_size = variable,
            .block_size = block_size,
            .sample_rate = sample_rate,
            .channel_assignment = channel_assignment,
            .bits_per_sample = bits_per_sample,
            .frame_or_sample_number = 0,
            .crc8 = 0,
        };
    }

    pub fn getChannels(self: Self) u8 {
        return switch (self.channel_assignment) {
            0...7 => self.channel_assignment + 1,
            8, 9, 10 => 2, // Stereo with side coding
            else => 2,
        };
    }
};

// ============================================================================
// FLAC Reader
// ============================================================================

pub const FlacReader = struct {
    data: []const u8,
    pos: usize,
    stream_info: StreamInfo,
    vorbis_comment: ?VorbisComment,
    audio_data_start: usize,
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Create reader from memory buffer
    pub fn fromMemory(allocator: std.mem.Allocator, data: []const u8) !Self {
        return initReader(allocator, data, true);
    }

    fn initReader(allocator: std.mem.Allocator, data: []const u8, read_comments: bool) !Self {
        if (data.len < 42) return AudioError.TruncatedData;

        // Verify FLAC magic
        if (!std.mem.eql(u8, data[0..4], &FLAC_MAGIC)) {
            return AudioError.InvalidFormat;
        }

        var reader = Self{
            .data = data,
            .pos = 4,
            .stream_info = undefined,
            .vorbis_comment = null,
            .audio_data_start = 0,
            .allocator = allocator,
        };

        errdefer reader.deinit();
        try reader.parseMetadata(read_comments);
        return reader;
    }

    fn parseMetadata(self: *Self, read_comments: bool) !void {
        var found_streaminfo = false;

        while (self.pos + 4 <= self.data.len) {
            const header = self.data[self.pos];
            const is_last = (header & 0x80) != 0;
            const block_type: MetadataBlockType = @fromBackingInt(@intCast(header & 0x7F));
            self.pos += 1;

            const block_size = std.mem.readInt(u24, self.data[self.pos..][0..3], .big);
            self.pos += 3;

            if (self.pos + block_size > self.data.len) {
                return AudioError.TruncatedData;
            }

            const block_data = self.data[self.pos..][0..block_size];

            switch (block_type) {
                .streaminfo => {
                    self.stream_info = try StreamInfo.parse(block_data);
                    found_streaminfo = true;
                },
                .vorbis_comment => if (read_comments) {
                    if (self.vorbis_comment != null) return AudioError.InvalidHeader;
                    self.vorbis_comment = try VorbisComment.parse(self.allocator, block_data);
                },
                else => {},
            }

            self.pos += block_size;

            if (is_last) break;
        }

        if (!found_streaminfo) return AudioError.InvalidHeader;
        self.audio_data_start = self.pos;
    }

    pub fn deinit(self: *Self) void {
        if (self.vorbis_comment) |*vc| {
            vc.deinit();
        }
    }

    /// Get sample rate
    pub fn getSampleRate(self: *const Self) u32 {
        return self.stream_info.sample_rate;
    }

    /// Get number of channels
    pub fn getChannels(self: *const Self) u8 {
        return self.stream_info.getChannelCount();
    }

    /// Get bits per sample
    pub fn getBitsPerSample(self: *const Self) u8 {
        return @as(u8, self.stream_info.bits_per_sample) + 1;
    }

    /// Get duration in seconds
    pub fn getDuration(self: *const Self) f64 {
        return self.stream_info.getDuration();
    }

    /// Get total samples
    pub fn getTotalSamples(self: *const Self) u64 {
        return self.stream_info.total_samples;
    }

    /// Get metadata
    pub fn getMetadata(self: *const Self) ?Metadata {
        if (self.vorbis_comment) |*vc| {
            return vc.toMetadata();
        }
        return null;
    }
};

// ============================================================================
// FLAC Writer
// ============================================================================

pub const FlacWriter = struct {
    buffer: std.ArrayList(u8),
    channels: u8,
    sample_rate: u32,
    bits_per_sample: u8,
    total_samples: u64,
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Initialize a new FLAC writer
    pub fn init(
        allocator: std.mem.Allocator,
        channels: u8,
        sample_rate: u32,
        bits_per_sample: u8,
    ) !Self {
        var writer = Self{
            .buffer = .empty,
            .channels = channels,
            .sample_rate = sample_rate,
            .bits_per_sample = bits_per_sample,
            .total_samples = 0,
            .allocator = allocator,
        };
        errdefer writer.buffer.deinit(allocator);

        // Write magic and placeholder STREAMINFO
        try writer.buffer.appendSlice(allocator, &FLAC_MAGIC);
        // Placeholder for metadata blocks
        try writer.writeStreamInfoPlaceholder();

        return writer;
    }

    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
    }

    fn writeStreamInfoPlaceholder(self: *Self) !void {
        // Last metadata block flag + STREAMINFO type
        try self.buffer.append(self.allocator, 0x80); // Last block, type 0

        // Block size: 34 bytes
        try self.buffer.append(self.allocator, 0);
        try self.buffer.append(self.allocator, 0);
        try self.buffer.append(self.allocator, 34);

        // Placeholder STREAMINFO (34 bytes)
        try self.buffer.appendNTimes(self.allocator, 0, 34);
    }

    /// Finalize and get the FLAC data
    pub fn finalize(self: *Self) ![]u8 {
        // Update STREAMINFO block
        // This is a simplified version - full implementation would compute MD5
        const info_start: usize = 8; // After magic + header

        // Min/max block size (use 4096)
        std.mem.writeInt(u16, self.buffer.items[info_start..][0..2], 4096, .big);
        std.mem.writeInt(u16, self.buffer.items[info_start + 2 ..][0..2], 4096, .big);

        // Sample rate, channels, bits per sample, total samples
        const sample_rate_bits: u32 = @as(u32, self.sample_rate) << 12;
        const channels_bits: u32 = (@as(u32, self.channels) - 1) << 9;
        const bps_bits: u32 = (@as(u32, self.bits_per_sample) - 1) << 4;
        const samples_high: u32 = @truncate(self.total_samples >> 32);

        std.mem.writeInt(u32, self.buffer.items[info_start + 10 ..][0..4], sample_rate_bits | channels_bits | bps_bits | samples_high, .big);

        const samples_low: u32 = @truncate(self.total_samples);
        std.mem.writeInt(u32, self.buffer.items[info_start + 14 ..][0..4], samples_low, .big);

        return try self.allocator.dupe(u8, self.buffer.items);
    }
};

// ============================================================================
// Helper Functions
// ============================================================================

/// Check if data is a FLAC file
pub fn isFlac(data: []const u8) bool {
    if (data.len < 4) return false;
    return std.mem.eql(u8, data[0..4], "fLaC");
}

/// Full pure-Zig FLAC bitstream reader (MSB-first).
const BitReader = struct {
    input: *std.Io.Reader,
    current: u8 = 0,
    bit_pos: u4 = 0,

    fn alignToByte(self: *BitReader) void {
        self.bit_pos = 0;
    }

    fn readByte(self: *BitReader) !u8 {
        self.alignToByte();
        return self.input.takeByte() catch |e| switch (e) {
            error.EndOfStream => AudioError.TruncatedData,
            else => e,
        };
    }

    fn readBits(self: *BitReader, n: u6) !u64 {
        if (n == 0) return 0;
        if (n > 57) return AudioError.InvalidFrameData;
        var out: u64 = 0;
        var left: u6 = n;
        while (left > 0) {
            if (self.bit_pos == 0) self.current = try self.readByte();
            const avail: u6 = @intCast(8 - @as(u8, self.bit_pos));
            const take: u6 = @min(left, avail);
            const shift: u3 = @intCast(avail - take);
            const mask: u8 = if (take == 8) 0xFF else (@as(u8, 1) << @intCast(take)) - 1;
            const bits: u8 = (self.current >> shift) & mask;
            out = (out << take) | bits;
            left -= take;
            self.bit_pos += @intCast(take);
            if (self.bit_pos >= 8) {
                self.bit_pos = 0;
            }
        }
        return out;
    }

    fn readSignedBits(self: *BitReader, n: u6) !i64 {
        if (n == 0) return 0;
        const raw = try self.readBits(n);
        const sign_bit = @as(u64, 1) << @intCast(n - 1);
        if ((raw & sign_bit) != 0) {
            const ext_mask = ~((@as(u64, 1) << @intCast(n)) - 1);
            return @bitCast(raw | ext_mask);
        }
        return @intCast(raw);
    }

    fn readUnaryZeros(self: *BitReader) !u32 {
        var count: u32 = 0;
        while (true) {
            if (self.bit_pos == 0) self.current = try self.readByte();
            const b = self.current;
            const shift: u3 = @intCast(7 - self.bit_pos);
            const bit = (b >> shift) & 1;
            self.bit_pos += 1;
            if (self.bit_pos >= 8) {
                self.bit_pos = 0;
            }
            if (bit == 1) return count;
            count += 1;
            if (count > 1_000_000) return AudioError.InvalidFrameData;
        }
    }

    fn readUtf8Number(self: *BitReader) !u64 {
        const first = try self.readByte();
        if ((first & 0x80) == 0) return first;
        var extra: u8 = 0;
        var val: u64 = 0;
        if ((first & 0xE0) == 0xC0) {
            extra = 1;
            val = first & 0x1F;
        } else if ((first & 0xF0) == 0xE0) {
            extra = 2;
            val = first & 0x0F;
        } else if ((first & 0xF8) == 0xF0) {
            extra = 3;
            val = first & 0x07;
        } else if ((first & 0xFC) == 0xF8) {
            extra = 4;
            val = first & 0x03;
        } else if ((first & 0xFE) == 0xFC) {
            extra = 5;
            val = first & 0x01;
        } else if (first == 0xFE) {
            extra = 6;
            val = 0;
        } else {
            return AudioError.InvalidFrameData;
        }
        for (0..extra) |_| {
            const c = try self.readByte();
            if ((c & 0xC0) != 0x80) return AudioError.InvalidFrameData;
            val = (val << 6) | (c & 0x3F);
        }
        return val;
    }
};

fn decodeResidual(br: *BitReader, block_size: usize, pred_order: usize, out: []i64) !void {
    const coding_method = try br.readBits(2);
    if (coding_method > 1) return AudioError.InvalidFrameData;
    const param_bits: u6 = if (coding_method == 0) 4 else 5;
    const escape_code: u64 = if (coding_method == 0) 15 else 31;

    const part_order: u5 = @intCast(try br.readBits(4));
    const num_partitions: usize = @as(usize, 1) << part_order;
    if (block_size % num_partitions != 0) return AudioError.InvalidFrameData;
    const base_samples = block_size / num_partitions;

    var sample_idx: usize = pred_order;
    for (0..num_partitions) |p| {
        const count = if (p == 0) blk: {
            if (base_samples < pred_order) return AudioError.InvalidFrameData;
            break :blk base_samples - pred_order;
        } else base_samples;

        const rice_param = try br.readBits(param_bits);
        if (rice_param == escape_code) {
            const raw_bits: u6 = @intCast(try br.readBits(5));
            for (0..count) |_| {
                if (sample_idx >= block_size) return AudioError.InvalidFrameData;
                out[sample_idx] = if (raw_bits == 0) 0 else try br.readSignedBits(raw_bits);
                sample_idx += 1;
            }
        } else {
            const k: u6 = @intCast(rice_param);
            for (0..count) |_| {
                if (sample_idx >= block_size) return AudioError.InvalidFrameData;
                const q = try br.readUnaryZeros();
                const r = try br.readBits(k);
                const folded: u64 = (@as(u64, q) << k) | r;
                // Zigzag unmap: 0 -> 0, 1 -> -1, 2 -> 1, 3 -> -2 ...
                const signed_val: i64 = @as(i64, @intCast(folded >> 1)) ^ -@as(i64, @intCast(folded & 1));
                out[sample_idx] = signed_val;
                sample_idx += 1;
            }
        }
    }
}

fn decodeSubframe(br: *BitReader, block_size: usize, bps_in: u8, out: []i64) !void {
    const zero_pad = try br.readBits(1);
    if (zero_pad != 0) return AudioError.InvalidFrameData;
    const sf_type = try br.readBits(6);
    var wasted: u6 = 0;
    if ((try br.readBits(1)) != 0) {
        wasted = @intCast(1 + try br.readUnaryZeros());
        if (wasted >= bps_in) return AudioError.InvalidFrameData;
    }
    const bps: u6 = @intCast(bps_in - @as(u8, wasted));

    if (sf_type == 0) {
        // CONSTANT
        const val = try br.readSignedBits(bps);
        @memset(out[0..block_size], val);
    } else if (sf_type == 1) {
        // VERBATIM
        for (0..block_size) |i| {
            out[i] = try br.readSignedBits(bps);
        }
    } else if (sf_type >= 8 and sf_type <= 12) {
        // FIXED predictor (orders 0..4)
        const order: usize = @intCast(sf_type - 8);
        if (order > block_size) return AudioError.InvalidFrameData;
        for (0..order) |i| {
            out[i] = try br.readSignedBits(bps);
        }
        try decodeResidual(br, block_size, order, out);
        switch (order) {
            0 => {},
            1 => {
                for (1..block_size) |i| out[i] +%= out[i - 1];
            },
            2 => {
                for (2..block_size) |i| out[i] +%= (2 *% out[i - 1]) -% out[i - 2];
            },
            3 => {
                for (3..block_size) |i| out[i] +%= (3 *% out[i - 1]) -% (3 *% out[i - 2]) +% out[i - 3];
            },
            4 => {
                for (4..block_size) |i| out[i] +%= (4 *% out[i - 1]) -% (6 *% out[i - 2]) +% (4 *% out[i - 3]) -% out[i - 4];
            },
            else => unreachable,
        }
    } else if (sf_type >= 32 and sf_type <= 63) {
        // FIR LPC predictor (orders 1..32)
        const order: usize = @intCast(sf_type - 31);
        if (order > block_size) return AudioError.InvalidFrameData;
        for (0..order) |i| {
            out[i] = try br.readSignedBits(bps);
        }
        const qlp_prec_raw = try br.readBits(4);
        if (qlp_prec_raw == 15) return AudioError.InvalidFrameData;
        const qlp_prec: u6 = @intCast(qlp_prec_raw + 1);
        const qlp_shift_raw = try br.readSignedBits(5);
        if (qlp_shift_raw < 0) return AudioError.InvalidFrameData;
        const qlp_shift: u6 = @intCast(qlp_shift_raw);

        var coeffs: [32]i64 = undefined;
        for (0..order) |j| {
            coeffs[j] = try br.readSignedBits(qlp_prec);
        }
        try decodeResidual(br, block_size, order, out);
        for (order..block_size) |i| {
            var sum: i64 = 0;
            for (0..order) |j| {
                sum +%= coeffs[j] *% out[i - 1 - j];
            }
            out[i] +%= (sum >> qlp_shift);
        }
    } else {
        return AudioError.InvalidFrameData;
    }

    if (wasted > 0) {
        for (out[0..block_size]) |*s| s.* <<= wasted;
    }
}

/// Decode complete FLAC file from memory into interleaved f32le AudioFrame.
pub fn decode(allocator: std.mem.Allocator, data: []const u8) !AudioFrame {
    return pcm_output.collect(allocator, data, decodeTo);
}

pub fn decodeTo(allocator: std.mem.Allocator, data: []const u8, sink: pcm_output.Sink) !pcm_output.Format {
    var reader = try FlacReader.initReader(allocator, data, false);
    defer reader.deinit();

    var input = std.Io.Reader.fixed(data[reader.audio_data_start..]);
    return decodeFrames(allocator, &input, reader.stream_info, sink);
}

/// Consume FLAC metadata without retaining pictures, comments or seek tables.
pub fn decodeReader(allocator: std.mem.Allocator, input: *std.Io.Reader, sink: pcm_output.Sink) !pcm_output.Format {
    if (!std.mem.eql(u8, try input.take(4), "fLaC")) return AudioError.InvalidHeader;
    const first = try input.takeByte();
    if (first & 127 != 0 or try input.takeInt(u24, .big) != 34) return AudioError.InvalidHeader;
    var info_bytes: [34]u8 = undefined;
    try input.readSliceAll(&info_bytes);
    const info = try StreamInfo.parse(&info_bytes);
    var last = first & 128 != 0;
    while (!last) {
        const kind = try input.takeByte();
        last = kind & 128 != 0;
        if (kind & 127 == 127 or kind & 127 == 0) return AudioError.InvalidHeader;
        try input.discardAll(try input.takeInt(u24, .big));
    }
    return decodeFrames(allocator, input, info, sink);
}

fn decodeFrames(allocator: std.mem.Allocator, input: *std.Io.Reader, info: StreamInfo, sink: pcm_output.Sink) !pcm_output.Format {
    const default_sr = info.sample_rate;
    const default_ch = info.getChannelCount();
    const default_bps = @as(u8, info.bits_per_sample) + 1;
    if (default_sr == 0 or default_ch == 0 or default_ch > 8 or default_bps > 32) return AudioError.InvalidHeader;
    var br = BitReader{ .input = input };
    const format = pcm_output.Format{ .sample_rate = default_sr, .channels = default_ch };
    var out_samples: [8192]f32 = undefined;

    const max_bs: usize = @max(@as(usize, info.max_block_size), 4096);

    var ch_bufs: [8][]i64 = undefined;
    var alloc_ch: usize = 0;
    defer for (0..alloc_ch) |c| allocator.free(ch_bufs[c]);
    for (0..default_ch) |c| {
        ch_bufs[c] = try allocator.alloc(i64, max_bs);
        alloc_ch += 1;
    }

    const scale_denom: f64 = @floatFromInt(@as(u64, 1) << @intCast(default_bps - 1));
    var total_frames_decoded: u64 = 0;

    while (true) {
        const sync = input.takeByte() catch |e| switch (e) {
            error.EndOfStream => break,
            else => return e,
        };
        if (sync != 0xff or (try br.readByte() & 0xfc) != 0xf8) {
            if (total_frames_decoded > 0) break;
            return AudioError.SyncLost;
        }
        const b2 = try br.readByte();
        const b3 = try br.readByte();
        const bs_code: u4 = @truncate((b2 >> 4) & 0x0F);
        const sr_code: u4 = @truncate(b2 & 0x0F);
        const ch_assign: u4 = @truncate((b3 >> 4) & 0x0F);
        const bps_code: u3 = @truncate((b3 >> 1) & 0x07);
        if ((b3 & 1) != 0) return AudioError.InvalidFrameData;

        // UTF-8 coded frame or sample number
        _ = try br.readUtf8Number();

        // Block size
        const block_size: usize = switch (bs_code) {
            0 => return AudioError.InvalidFrameData,
            1 => 192,
            2 => 576,
            3 => 1152,
            4 => 2304,
            5 => 4608,
            6 => @as(usize, try br.readByte()) + 1,
            7 => blk: {
                const hi = try br.readByte();
                const lo = try br.readByte();
                break :blk ((@as(usize, hi) << 8) | lo) + 1;
            },
            8...15 => @as(usize, 256) << @intCast(bs_code - 8),
        };
        if (block_size == 0 or block_size > max_bs) return AudioError.InvalidFrameData;

        // Sample rate (skip optional trailing header bytes)
        switch (sr_code) {
            12 => _ = try br.readByte(),
            13, 14 => {
                _ = try br.readByte();
                _ = try br.readByte();
            },
            15 => return AudioError.InvalidFrameData,
            else => {},
        }

        // Frame header CRC-8
        _ = try br.readByte();

        // Bits per sample for this frame
        const frame_bps: u8 = switch (bps_code) {
            0 => default_bps,
            1 => 8,
            2 => 12,
            3 => return AudioError.InvalidFrameData,
            4 => 16,
            5 => 20,
            6 => 24,
            7 => 32,
        };

        const frame_ch: usize = if (ch_assign <= 7) @as(usize, ch_assign) + 1 else if (ch_assign <= 10) 2 else return AudioError.InvalidFrameData;
        if (frame_ch != default_ch) return AudioError.InvalidFrameData;

        // Decode subframes (side channel in stereo modes carries +1 bit per sample)
        for (0..frame_ch) |ch| {
            var ch_bps = frame_bps;
            if ((ch_assign == 8 and ch == 1) or
                (ch_assign == 9 and ch == 0) or
                (ch_assign == 10 and ch == 1))
            {
                ch_bps += 1;
            }
            try decodeSubframe(&br, block_size, ch_bps, ch_bufs[ch]);
        }

        // Stereo decorrelation
        if (ch_assign == 8) {
            // Left + Side -> Right = Left - Side
            for (0..block_size) |i| ch_bufs[1][i] = ch_bufs[0][i] -% ch_bufs[1][i];
        } else if (ch_assign == 9) {
            // Side + Right -> Left = Side + Right
            for (0..block_size) |i| ch_bufs[0][i] = ch_bufs[0][i] +% ch_bufs[1][i];
        } else if (ch_assign == 10) {
            // Mid + Side -> M = (M << 1) | (S & 1); L = (M + S) >> 1; R = (M - S) >> 1
            for (0..block_size) |i| {
                const s = ch_bufs[1][i];
                const m = (ch_bufs[0][i] << 1) | (s & 1);
                ch_bufs[0][i] = (m +% s) >> 1;
                ch_bufs[1][i] = (m -% s) >> 1;
            }
        }

        // Frame footer: zero-pad to byte boundary + 16-bit CRC
        br.alignToByte();
        _ = try br.readByte();
        _ = try br.readByte();

        var start: usize = 0;
        while (start < block_size) {
            const count = @min(block_size - start, out_samples.len / frame_ch);
            for (0..count) |i| {
                for (0..frame_ch) |ch| {
                    out_samples[i * frame_ch + ch] = @floatCast(@as(f64, @floatFromInt(ch_bufs[ch][start + i])) / scale_denom);
                }
            }
            try sink.write(out_samples[0 .. count * frame_ch], format);
            start += count;
        }
        total_frames_decoded += block_size;
    }
    if (total_frames_decoded == 0) return AudioError.InvalidFrameData;
    return format;
}

/// Encode to FLAC format
pub fn encode(allocator: std.mem.Allocator, audio_frame: *const AudioFrame) ![]u8 {
    _ = allocator;
    _ = audio_frame;
    // Full FLAC encoding is complex
    return AudioError.NotImplemented;
}

// ============================================================================
// Tests
// ============================================================================

test "FLAC detection" {
    const flac_data = [_]u8{ 'f', 'L', 'a', 'C', 0x80, 0, 0, 34 } ++ @as([34]u8, @splat(0));
    try std.testing.expect(isFlac(&flac_data));

    const not_flac = [_]u8{ 'R', 'I', 'F', 'F' };
    try std.testing.expect(!isFlac(&not_flac));
}

test "Vorbis comments use allocator-explicit storage" {
    const data = [_]u8{ 4, 0, 0, 0 } ++ "home" ++
        [_]u8{ 1, 0, 0, 0, 10, 0, 0, 0 } ++ "TITLE=Song";
    var comments = try VorbisComment.parse(std.testing.allocator, data);
    defer comments.deinit();

    try std.testing.expectEqualStrings("home", comments.vendor);
    try std.testing.expectEqualStrings("Song", comments.get("title").?);
}

test "StreamInfo getSampleFormat" {
    var info = StreamInfo{
        .min_block_size = 4096,
        .max_block_size = 4096,
        .min_frame_size = 0,
        .max_frame_size = 0,
        .sample_rate = 44100,
        .channels = 1, // 2 channels (1 + 1)
        .bits_per_sample = 15, // 16 bits (15 + 1)
        .total_samples = 0,
        .md5_signature = @splat(0),
    };

    try std.testing.expectEqual(SampleFormat.s16le, info.getSampleFormat());
    try std.testing.expectEqual(@as(u8, 2), info.getChannelCount());
}

test "FLAC writer uses allocator-explicit storage" {
    const allocator = std.testing.allocator;
    var writer = try FlacWriter.init(allocator, 2, 44100, 16);
    defer writer.deinit();

    const data = try writer.finalize();
    defer allocator.free(data);
    var reader = try FlacReader.fromMemory(allocator, data);
    defer reader.deinit();
    try std.testing.expectEqual(@as(u32, 44100), reader.getSampleRate());
    try std.testing.expectEqual(@as(u8, 2), reader.getChannels());
    try std.testing.expectEqual(@as(u8, 16), reader.getBitsPerSample());
}

test "32-bit FLAC frame precision" {
    const header = try FlacFrameHeader.parse(&.{ 0xff, 0xf8, 0xaa, 0xae, 0, 0x8b });
    try std.testing.expectEqual(32, header.bits_per_sample);
}

test "32-bit mid-side FLAC tracks both reference tones" {
    var decoded = try decode(std.testing.allocator, @embedFile("../fixtures/tone.flac"));
    defer decoded.deinit();
    for (0..14880) |i| {
        const phase: f64 = 2 * std.math.pi * @as(f64, @floatFromInt(i)) / 48000;
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(0.25 * @sin(440 * phase))), decoded.getSampleF32(i, 0), 1e-7);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(0.125 * @sin(660 * phase))), decoded.getSampleF32(i, 1), 1e-7);
    }
}
