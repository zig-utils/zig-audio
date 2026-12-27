// Home Audio Library - Matroska/WebM Format
// MKA (Matroska audio) and WebM audio container reader

const std = @import("std");
const Allocator = std.mem.Allocator;

const types = @import("../core/types.zig");
const SampleFormat = types.SampleFormat;
const ChannelLayout = types.ChannelLayout;
const Duration = types.Duration;

const audio_error = @import("../core/error.zig");
const AudioError = audio_error.AudioError;

/// Matroska codec IDs
pub const MatroskaCodec = enum {
    opus,
    vorbis,
    aac,
    mp3,
    flac,
    alac,
    ac3,
    dts,
    pcm_s16le,
    pcm_s24le,
    pcm_s32le,
    pcm_f32le,
    unknown,

    pub fn fromCodecId(id: []const u8) MatroskaCodec {
        if (std.mem.eql(u8, id, "A_OPUS")) return .opus;
        if (std.mem.eql(u8, id, "A_VORBIS")) return .vorbis;
        if (std.mem.eql(u8, id, "A_AAC")) return .aac;
        if (std.mem.startsWith(u8, id, "A_AAC/")) return .aac;
        if (std.mem.eql(u8, id, "A_MPEG/L3")) return .mp3;
        if (std.mem.eql(u8, id, "A_FLAC")) return .flac;
        if (std.mem.eql(u8, id, "A_ALAC")) return .alac;
        if (std.mem.eql(u8, id, "A_AC3")) return .ac3;
        if (std.mem.eql(u8, id, "A_DTS")) return .dts;
        if (std.mem.eql(u8, id, "A_PCM/INT/LIT")) return .pcm_s16le;
        if (std.mem.eql(u8, id, "A_PCM/FLOAT/IEEE")) return .pcm_f32le;
        return .unknown;
    }

    pub fn toString(self: MatroskaCodec) []const u8 {
        return switch (self) {
            .opus => "Opus",
            .vorbis => "Vorbis",
            .aac => "AAC",
            .mp3 => "MP3",
            .flac => "FLAC",
            .alac => "Apple Lossless",
            .ac3 => "AC-3",
            .dts => "DTS",
            .pcm_s16le => "PCM S16LE",
            .pcm_s24le => "PCM S24LE",
            .pcm_s32le => "PCM S32LE",
            .pcm_f32le => "PCM Float",
            .unknown => "Unknown",
        };
    }
};

/// EBML element IDs
const EBML_ID = 0x1A45DFA3;
const SEGMENT_ID = 0x18538067;
const INFO_ID = 0x1549A966;
const TRACKS_ID = 0x1654AE6B;
const TRACK_ENTRY_ID = 0xAE;
const TRACK_TYPE_ID = 0x83;
const CODEC_ID_ID = 0x86;
const AUDIO_ID = 0xE1;
const SAMPLING_FREQ_ID = 0xB5;
const CHANNELS_ID = 0x9F;
const BIT_DEPTH_ID = 0x6264;
const DURATION_ID = 0x4489;
const TIMECODE_SCALE_ID = 0x2AD7B1;
const TITLE_ID = 0x7BA9;
const CLUSTER_ID = 0x1F43B675;

/// Matroska/WebM audio reader
pub const MatroskaReader = struct {
    data: []const u8,
    pos: usize,
    allocator: Allocator,

    // Track info
    codec: MatroskaCodec,
    codec_id: ?[]const u8,
    sample_rate: f64,
    channels: u8,
    bit_depth: u8,

    // File info
    duration_ns: u64,
    timecode_scale: u64,
    title: ?[]const u8,

    // First cluster position (for audio data)
    cluster_offset: u64,

    // DocType
    is_webm: bool,

    const Self = @This();

    /// Create reader from memory buffer
    pub fn fromMemory(allocator: Allocator, data: []const u8) !Self {
        var self = Self{
            .data = data,
            .pos = 0,
            .allocator = allocator,
            .codec = .unknown,
            .codec_id = null,
            .sample_rate = 44100,
            .channels = 2,
            .bit_depth = 16,
            .duration_ns = 0,
            .timecode_scale = 1000000, // Default 1ms
            .title = null,
            .cluster_offset = 0,
            .is_webm = false,
        };

        try self.parse();
        return self;
    }

    pub fn deinit(self: *Self) void {
        if (self.codec_id) |id| self.allocator.free(id);
        if (self.title) |t| self.allocator.free(t);
    }

    /// Read EBML variable-size integer
    fn readVint(self: *Self) ?u64 {
        if (self.pos >= self.data.len) return null;

        const first = self.data[self.pos];
        if (first == 0) return null;

        // Count leading zeros to determine size
        const size: u8 = @intCast(@clz(first) + 1);
        if (self.pos + size > self.data.len) return null;

        var value: u64 = if (size >= 8) 0 else first & (@as(u8, 0xFF) >> @intCast(size));
        for (1..size) |i| {
            value = (value << 8) | self.data[self.pos + i];
        }

        self.pos += size;
        return value;
    }

    /// Read EBML element ID
    fn readElementId(self: *Self) ?u32 {
        if (self.pos >= self.data.len) return null;

        const first = self.data[self.pos];
        if (first == 0) return null;

        const size: u8 = @intCast(@clz(first) + 1);
        if (size > 4 or self.pos + size > self.data.len) return null;

        var value: u32 = first;
        for (1..size) |i| {
            value = (value << 8) | self.data[self.pos + i];
        }

        self.pos += size;
        return value;
    }

    fn skip(self: *Self, count: u64) bool {
        if (self.pos + count > self.data.len) return false;
        self.pos += @intCast(count);
        return true;
    }

    fn readU64(self: *Self, size: usize) ?u64 {
        if (self.pos + size > self.data.len) return null;
        var value: u64 = 0;
        for (0..size) |i| {
            value = (value << 8) | self.data[self.pos + i];
        }
        self.pos += size;
        return value;
    }

    fn readF64(self: *Self, size: usize) ?f64 {
        if (size == 4) {
            const u = self.readU64(4) orelse return null;
            return @floatCast(@as(f32, @bitCast(@as(u32, @truncate(u)))));
        } else if (size == 8) {
            const u = self.readU64(8) orelse return null;
            return @bitCast(u);
        }
        return null;
    }

    fn readString(self: *Self, size: usize) ?[]const u8 {
        if (self.pos + size > self.data.len) return null;
        const result = self.data[self.pos..][0..size];
        self.pos += size;
        return result;
    }

    fn parse(self: *Self) !void {
        // Parse EBML header
        const ebml_id = self.readElementId() orelse return AudioError.InvalidFormat;
        if (ebml_id != EBML_ID) return AudioError.InvalidFormat;

        const ebml_size = self.readVint() orelse return AudioError.TruncatedData;
        const ebml_end = self.pos + @as(usize, @intCast(ebml_size));

        // Check DocType
        while (self.pos < ebml_end) {
            const id = self.readElementId() orelse break;
            const size = self.readVint() orelse break;

            if (id == 0x4282) { // DocType
                const doc_type = self.readString(@intCast(size)) orelse break;
                self.is_webm = std.mem.eql(u8, doc_type, "webm");
            } else {
                if (!self.skip(size)) break;
            }
        }
        self.pos = ebml_end;

        // Parse Segment
        const segment_id = self.readElementId() orelse return AudioError.TruncatedData;
        if (segment_id != SEGMENT_ID) return AudioError.InvalidFormat;

        _ = self.readVint(); // Segment size (often unknown)

        // Parse Segment children
        while (self.pos < self.data.len) {
            const start_pos = self.pos;
            const id = self.readElementId() orelse break;
            const size = self.readVint() orelse break;

            if (id == INFO_ID) {
                try self.parseInfo(@intCast(size));
            } else if (id == TRACKS_ID) {
                try self.parseTracks(@intCast(size));
            } else if (id == CLUSTER_ID) {
                self.cluster_offset = start_pos;
                break; // Stop at first cluster
            } else {
                if (!self.skip(size)) break;
            }
        }
    }

    fn parseInfo(self: *Self, size: usize) !void {
        const end_pos = self.pos + size;

        while (self.pos < end_pos) {
            const id = self.readElementId() orelse break;
            const elem_size = self.readVint() orelse break;

            if (id == TIMECODE_SCALE_ID) {
                self.timecode_scale = self.readU64(@intCast(elem_size)) orelse 1000000;
            } else if (id == DURATION_ID) {
                const dur = self.readF64(@intCast(elem_size)) orelse 0;
                self.duration_ns = @intFromFloat(dur * @as(f64, @floatFromInt(self.timecode_scale)));
            } else if (id == TITLE_ID) {
                const title_str = self.readString(@intCast(elem_size)) orelse continue;
                self.title = try self.allocator.dupe(u8, title_str);
            } else {
                if (!self.skip(elem_size)) break;
            }
        }

        self.pos = end_pos;
    }

    fn parseTracks(self: *Self, size: usize) !void {
        const end_pos = self.pos + size;

        while (self.pos < end_pos) {
            const id = self.readElementId() orelse break;
            const elem_size = self.readVint() orelse break;

            if (id == TRACK_ENTRY_ID) {
                try self.parseTrackEntry(@intCast(elem_size));
            } else {
                if (!self.skip(elem_size)) break;
            }
        }

        self.pos = end_pos;
    }

    fn parseTrackEntry(self: *Self, size: usize) !void {
        const end_pos = self.pos + size;
        var track_type: u8 = 0;

        while (self.pos < end_pos) {
            const id = self.readElementId() orelse break;
            const elem_size = self.readVint() orelse break;

            if (id == TRACK_TYPE_ID) {
                track_type = @intCast(self.readU64(@intCast(elem_size)) orelse 0);
            } else if (id == CODEC_ID_ID) {
                const codec_str = self.readString(@intCast(elem_size)) orelse continue;
                self.codec = MatroskaCodec.fromCodecId(codec_str);
                self.codec_id = try self.allocator.dupe(u8, codec_str);
            } else if (id == AUDIO_ID) {
                try self.parseAudio(@intCast(elem_size));
            } else {
                if (!self.skip(elem_size)) break;
            }
        }

        // Only care about audio tracks (type 2)
        // track_type == 2 means audio track
        if (track_type != 2) {
            // Non-audio track, but we still parsed it
            self.codec = .unknown;
        }
        self.pos = end_pos;
    }

    fn parseAudio(self: *Self, size: usize) !void {
        const end_pos = self.pos + size;

        while (self.pos < end_pos) {
            const id = self.readElementId() orelse break;
            const elem_size = self.readVint() orelse break;

            if (id == SAMPLING_FREQ_ID) {
                self.sample_rate = self.readF64(@intCast(elem_size)) orelse 44100;
            } else if (id == CHANNELS_ID) {
                self.channels = @intCast(self.readU64(@intCast(elem_size)) orelse 2);
            } else if (id == BIT_DEPTH_ID) {
                self.bit_depth = @intCast(self.readU64(@intCast(elem_size)) orelse 16);
            } else {
                if (!self.skip(elem_size)) break;
            }
        }

        self.pos = end_pos;
    }

    /// Get channel layout
    pub fn getChannelLayout(self: *const Self) ChannelLayout {
        return ChannelLayout.fromChannelCount(self.channels);
    }

    /// Get duration
    pub fn getDuration(self: *const Self) Duration {
        return Duration.fromMicroseconds(self.duration_ns / 1000);
    }

    /// Get sample rate
    pub fn getSampleRate(self: *const Self) u32 {
        return @intFromFloat(self.sample_rate);
    }

    /// Get codec name
    pub fn getCodecName(self: *const Self) []const u8 {
        return self.codec.toString();
    }

    /// Check if this is WebM
    pub fn isWebM(self: *const Self) bool {
        return self.is_webm;
    }
};

pub const BlockIterator = struct {
    data: []const u8,
    pos: usize,

    pub fn init(data: []const u8, start_offset: u64) BlockIterator {
        return .{ .data = data, .pos = @intCast(@min(start_offset, data.len)) };
    }

    pub fn next(self: *BlockIterator) !?[]const u8 {
        const data = self.data;
        var pos = self.pos;
        defer self.pos = pos;
        while (pos < data.len) {
            const id_r = readEbmlId(data, pos) orelse break;
            pos = id_r.next;
            const sz_r = readEbmlSize(data, pos) orelse break;
            pos = sz_r.next;

            // Descend into Segment (0x18538067), Cluster (0x1F43B675), and BlockGroup (0xA0)
            if (id_r.val == SEGMENT_ID or id_r.val == CLUSTER_ID or id_r.val == 0xA0) {
                continue;
            }
            const elem_len: usize = if (sz_r.unknown) data.len - pos else @intCast(@min(sz_r.val, data.len - pos));
            const elem = data[pos .. pos + elem_len];
            pos += elem_len;

            // SimpleBlock (0xA3) or Block (0xA1): track_vint + i16 timecode + u8 flags + packet payload
            if ((id_r.val == 0xA3 or id_r.val == 0xA1) and elem.len > 4) {
                const trk = readEbmlSize(elem, 0) orelse continue;
                const hdr_end = trk.next + 3; // 2-byte timecode + 1-byte flags
                if (hdr_end < elem.len) {
                    const flags = elem[trk.next + 2];
                    const lacing = (flags >> 1) & 0x03;
                    if (lacing == 0) {
                        return elem[hdr_end..];
                    }
                }
            }
        }
        return null;
    }
};

/// Extract raw audio packet slices from Matroska/WebM Cluster SimpleBlock (0xA3) & Block (0xA1) elements.
pub fn extractBlocks(allocator: Allocator, data: []const u8, start_offset: u64) ![]const []const u8 {
    var pkts: std.ArrayList([]const u8) = .empty;
    errdefer pkts.deinit(allocator);

    var iter = BlockIterator.init(data, start_offset);
    while (try iter.next()) |packet| try pkts.append(allocator, packet);
    return pkts.toOwnedSlice(allocator);
}

fn readEbmlId(data: []const u8, start: usize) ?struct { val: u32, next: usize } {
    if (start >= data.len) return null;
    const first = data[start];
    if (first == 0) return null;
    var width: usize = 1;
    var mask: u8 = 0x80;
    while (width <= 4 and (first & mask) == 0) : (width += 1) mask >>= 1;
    if (width > 4 or start + width > data.len) return null;
    var val: u32 = 0;
    for (0..width) |i| val = (val << 8) | data[start + i];
    return .{ .val = val, .next = start + width };
}

fn readEbmlSize(data: []const u8, start: usize) ?struct { val: u64, unknown: bool, next: usize } {
    if (start >= data.len) return null;
    const first = data[start];
    if (first == 0) return null;
    var width: usize = 1;
    var mask: u8 = 0x80;
    while (width <= 8 and (first & mask) == 0) : (width += 1) mask >>= 1;
    if (width > 8 or start + width > data.len) return null;
    var val: u64 = first & (mask - 1);
    var all_ones = (val == (mask - 1));
    for (1..width) |i| {
        const b = data[start + i];
        if (b != 0xFF) all_ones = false;
        val = (val << 8) | b;
    }
    return .{ .val = val, .unknown = all_ones, .next = start + width };
}

/// Detect if data is Matroska/WebM format
pub fn isMatroska(data: []const u8) bool {
    if (data.len < 4) return false;
    // EBML header ID
    return data[0] == 0x1A and data[1] == 0x45 and data[2] == 0xDF and data[3] == 0xA3;
}

/// Detect if data is WebM specifically
pub fn isWebM(data: []const u8) bool {
    if (!isMatroska(data)) return false;
    // Quick check for "webm" DocType
    if (data.len < 40) return false;
    for (0..data.len - 4) |i| {
        if (std.mem.eql(u8, data[i..][0..4], "webm")) return true;
    }
    return false;
}

// ============================================================================
// Tests
// ============================================================================

test "MatroskaCodec fromCodecId" {
    try std.testing.expectEqual(MatroskaCodec.opus, MatroskaCodec.fromCodecId("A_OPUS"));
    try std.testing.expectEqual(MatroskaCodec.vorbis, MatroskaCodec.fromCodecId("A_VORBIS"));
    try std.testing.expectEqual(MatroskaCodec.aac, MatroskaCodec.fromCodecId("A_AAC"));
    try std.testing.expectEqual(MatroskaCodec.flac, MatroskaCodec.fromCodecId("A_FLAC"));
}

test "Matroska detection" {
    const mkv_magic = [_]u8{ 0x1A, 0x45, 0xDF, 0xA3 };
    try std.testing.expect(isMatroska(&mkv_magic));

    const not_mkv = [_]u8{ 0x00, 0x00, 0x00, 0x00 };
    try std.testing.expect(!isMatroska(&not_mkv));
}

/// A forward EBML cursor. Master elements are entered in wire order so
/// unknown-sized live Segments and Clusters never require lookahead.
pub const OpusBlocks = struct {
    input: *std.Io.Reader,
    allocator: Allocator,
    buffer: std.ArrayList(u8) = .empty,
    track: u64 = 0,
    channels: u8 = 0,
    skip: u16 = 312,

    const Element = struct { id: u32, size: ?u64 };

    pub fn deinit(self: *OpusBlocks) void {
        self.buffer.deinit(self.allocator);
    }

    fn element(self: *OpusBlocks) !?Element {
        if (!try @import("../core/encoded.zig").more(self.input)) return null;
        const id = readEbmlId(try self.vint(4), 0) orelse return AudioError.InvalidHeader;
        const size = readEbmlSize(try self.vint(8), 0) orelse return AudioError.InvalidHeader;
        return .{ .id = id.val, .size = if (size.unknown) null else size.val };
    }

    fn vint(self: *OpusBlocks, max: usize) ![]const u8 {
        const first = try self.input.peekByte();
        const n = @as(usize, @clz(first)) + 1;
        if (n > max) return AudioError.InvalidHeader;
        return self.input.take(n);
    }

    fn payload(self: *OpusBlocks, n: u64) ![]const u8 {
        if (n > 1024 * 1024) return error.PacketTooLarge;
        try self.buffer.resize(self.allocator, @intCast(n));
        try self.input.readSliceAll(self.buffer.items);
        return self.buffer.items;
    }

    fn inspectTrack(self: *OpusBlocks, data: []const u8) !void {
        var pos: usize = 0;
        var number: u64 = 0;
        var opus = false;
        var config: ?[]const u8 = null;
        while (pos < data.len) {
            const id = readEbmlId(data, pos) orelse return AudioError.InvalidHeader;
            const n = readEbmlSize(data, id.next) orelse return AudioError.InvalidHeader;
            if (n.unknown or n.val > data.len - n.next) return AudioError.InvalidHeader;
            pos = n.next + @as(usize, @intCast(n.val));
            const field = data[n.next..pos];
            switch (id.val) {
                0xd7 => {
                    if (field.len > 8) return AudioError.InvalidHeader;
                    for (field) |v| number = (number << 8) | v;
                },
                CODEC_ID_ID => opus = std.mem.eql(u8, field, "A_OPUS"),
                0x63a2 => config = field,
                else => {},
            }
        }
        if (!opus) return;
        if (number == 0) return AudioError.InvalidHeader;
        const head = try @import("opus.zig").OpusHead.parse(config orelse return AudioError.InvalidHeader);
        if (@backingInt(head.mapping_family) > 1) return AudioError.UnsupportedFormat;
        self.track = number;
        self.channels = head.channels;
        self.skip = head.pre_skip;
    }

    pub fn findTrack(self: *OpusBlocks) !void {
        while (try self.element()) |e| switch (e.id) {
            SEGMENT_ID, TRACKS_ID => continue,
            TRACK_ENTRY_ID => {
                try self.inspectTrack(try self.payload(e.size orelse return AudioError.InvalidHeader));
                if (self.track != 0) return;
            },
            CLUSTER_ID => break,
            else => try self.input.discardAll64(e.size orelse return AudioError.InvalidHeader),
        };
        return AudioError.UnsupportedCodec;
    }

    pub fn next(self: *OpusBlocks) !?[]const u8 {
        while (try self.element()) |e| {
            if (e.id == CLUSTER_ID or e.id == 0xa0) continue;
            const size = e.size orelse return AudioError.InvalidHeader;
            if (e.id != 0xa3 and e.id != 0xa1) {
                try self.input.discardAll64(size);
                continue;
            }
            const track = readEbmlSize(try self.vint(8), 0) orelse return AudioError.InvalidHeader;
            if (size <= track.next + 3) return AudioError.InvalidFrameData;
            if (track.val != self.track) {
                try self.input.discardAll64(size - track.next);
                continue;
            }
            const flags = (try self.input.take(3))[2];
            if (flags & 6 != 0) return AudioError.UnsupportedFormat;
            return try self.payload(size - track.next - 3);
        }
        return null;
    }
};
