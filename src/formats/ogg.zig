// Home Audio Library - OGG/Vorbis Format
// OGG container and Vorbis audio codec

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
// OGG Constants
// ============================================================================

const OGG_MAGIC = "OggS".*;

/// OGG page header type flags
pub const PageFlags = packed struct {
    continuation: bool,
    bos: bool, // Beginning of stream
    eos: bool, // End of stream
    _padding: u5 = 0,
};

// ============================================================================
// OGG Page
// ============================================================================

pub const OggPage = struct {
    /// Version (always 0)
    version: u8,

    /// Header type flags
    flags: PageFlags,

    /// Absolute granule position
    granule_position: i64,

    /// Stream serial number
    serial_number: u32,

    /// Page sequence number
    page_number: u32,

    /// CRC checksum
    crc: u32,

    /// Number of segments
    segment_count: u8,

    /// Segment table
    segment_table: []const u8,

    /// Page data
    data: []const u8,

    /// Total page size (header + data)
    total_size: usize,

    const Self = @This();

    /// Parse OGG page from data
    pub fn parse(data: []const u8) !Self {
        if (data.len < 27) return AudioError.TruncatedData;

        // Check magic
        if (!std.mem.eql(u8, data[0..4], &OGG_MAGIC)) {
            return AudioError.SyncLost;
        }

        const version = data[4];
        if (version != 0) return AudioError.UnsupportedFormat;

        const flags: PageFlags = @bitCast(data[5]);
        const granule_position = std.mem.readInt(i64, data[6..14], .little);
        const serial_number = std.mem.readInt(u32, data[14..18], .little);
        const page_number = std.mem.readInt(u32, data[18..22], .little);
        const crc = std.mem.readInt(u32, data[22..26], .little);
        const segment_count: usize = data[26];

        if (data.len < 27 + segment_count) return AudioError.TruncatedData;

        const segment_table = data[27..][0..segment_count];

        // Calculate total data size from segment table
        var data_size: usize = 0;
        for (segment_table) |seg| {
            data_size += seg;
        }

        const header_size = 27 + segment_count;
        if (data.len < header_size + data_size) return AudioError.TruncatedData;

        return Self{
            .version = version,
            .flags = flags,
            .granule_position = granule_position,
            .serial_number = serial_number,
            .page_number = page_number,
            .crc = crc,
            .segment_count = @intCast(segment_count),
            .segment_table = segment_table,
            .data = data[header_size..][0..data_size],
            .total_size = header_size + data_size,
        };
    }

    /// Check if this is the first page of the stream
    pub fn isFirstPage(self: Self) bool {
        return self.flags.bos;
    }

    /// Check if this is the last page of the stream
    pub fn isLastPage(self: Self) bool {
        return self.flags.eos;
    }
};

// ============================================================================
// Vorbis Identification Header
// ============================================================================

pub const VorbisIdHeader = struct {
    /// Vorbis version (always 0)
    version: u32,

    /// Number of audio channels
    channels: u8,

    /// Sample rate in Hz
    sample_rate: u32,

    /// Maximum bitrate (0 = unset)
    bitrate_max: i32,

    /// Nominal bitrate (0 = unset)
    bitrate_nominal: i32,

    /// Minimum bitrate (0 = unset)
    bitrate_min: i32,

    /// Block size exponents
    blocksize_0: u4,
    blocksize_1: u4,

    const Self = @This();

    /// Parse from packet data
    pub fn parse(data: []const u8) !Self {
        if (data.len < 30) return AudioError.TruncatedData;

        // Check packet type (1 = identification header)
        if (data[0] != 1) return AudioError.InvalidHeader;

        // Check "vorbis" magic
        if (!std.mem.eql(u8, data[1..7], "vorbis")) {
            return AudioError.InvalidFormat;
        }

        const version = std.mem.readInt(u32, data[7..11], .little);
        if (version != 0) return AudioError.UnsupportedFormat;

        const channels = data[11];
        if (channels == 0) return AudioError.InvalidHeader;

        const sample_rate = std.mem.readInt(u32, data[12..16], .little);
        if (sample_rate == 0) return AudioError.InvalidHeader;

        const bitrate_max = std.mem.readInt(i32, data[16..20], .little);
        const bitrate_nominal = std.mem.readInt(i32, data[20..24], .little);
        const bitrate_min = std.mem.readInt(i32, data[24..28], .little);

        const blocksizes = data[28];
        const blocksize_0: u4 = @truncate(blocksizes & 0x0F);
        const blocksize_1: u4 = @truncate((blocksizes >> 4) & 0x0F);

        // Validate block sizes (must be powers of 2, 64-8192)
        if (blocksize_0 < 6 or blocksize_0 > 13 or blocksize_1 < 6 or blocksize_1 > 13) {
            return AudioError.InvalidHeader;
        }

        // blocksize_0 <= blocksize_1
        if (blocksize_0 > blocksize_1) {
            return AudioError.InvalidHeader;
        }

        // Framing bit
        if ((data[29] & 0x01) != 1) {
            return AudioError.InvalidHeader;
        }

        return Self{
            .version = version,
            .channels = channels,
            .sample_rate = sample_rate,
            .bitrate_max = bitrate_max,
            .bitrate_nominal = bitrate_nominal,
            .bitrate_min = bitrate_min,
            .blocksize_0 = blocksize_0,
            .blocksize_1 = blocksize_1,
        };
    }

    /// Get nominal bitrate in kbps
    pub fn getNominalBitrateKbps(self: Self) u32 {
        if (self.bitrate_nominal > 0) {
            return @intCast(@divFloor(self.bitrate_nominal, 1000));
        }
        return 0;
    }
};

// ============================================================================
// Vorbis Comment Header
// ============================================================================

pub const VorbisCommentHeader = struct {
    vendor: []const u8,
    comments: std.ArrayList(Comment),
    allocator: std.mem.Allocator,

    pub const Comment = struct {
        field: []const u8,
        value: []const u8,
    };

    const Self = @This();

    /// Parse from packet data
    pub fn parse(allocator: std.mem.Allocator, data: []const u8) !Self {
        if (data.len < 7) return AudioError.TruncatedData;

        // Check packet type (3 = comment header)
        if (data[0] != 3) return AudioError.InvalidHeader;

        // Check "vorbis" magic
        if (!std.mem.eql(u8, data[1..7], "vorbis")) {
            return AudioError.InvalidFormat;
        }

        var pos: usize = 7;

        // Vendor length
        if (pos + 4 > data.len) return AudioError.TruncatedData;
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
// OGG/Vorbis Reader
// ============================================================================

pub const OggReader = struct {
    data: []const u8,
    pos: usize,
    id_header: VorbisIdHeader,
    comment_header: ?VorbisCommentHeader,
    audio_data_start: usize,
    last_granule: i64,
    allocator: std.mem.Allocator,

    const Self = @This();

    /// Create reader from memory buffer
    pub fn fromMemory(allocator: std.mem.Allocator, data: []const u8) !Self {
        if (data.len < 28) return AudioError.TruncatedData;

        var reader = Self{
            .data = data,
            .pos = 0,
            .id_header = undefined,
            .comment_header = null,
            .audio_data_start = 0,
            .last_granule = 0,
            .allocator = allocator,
        };

        try reader.parseHeaders();
        return reader;
    }

    fn parseHeaders(self: *Self) !void {
        // First page: identification header
        const first_page = try OggPage.parse(self.data[self.pos..]);
        if (!first_page.isFirstPage()) return AudioError.InvalidFormat;

        self.id_header = try VorbisIdHeader.parse(first_page.data);
        self.pos += first_page.total_size;

        // Second page: comment header
        if (self.pos < self.data.len) {
            const second_page = try OggPage.parse(self.data[self.pos..]);
            self.comment_header = VorbisCommentHeader.parse(self.allocator, second_page.data) catch null;
            self.pos += second_page.total_size;
        }

        // Skip setup header page
        if (self.pos < self.data.len) {
            const third_page = try OggPage.parse(self.data[self.pos..]);
            self.pos += third_page.total_size;
        }

        self.audio_data_start = self.pos;

        // Find last granule position for duration
        self.findLastGranule();
    }

    fn findLastGranule(self: *Self) void {
        var pos = self.data.len;

        // Search backwards for last page
        while (pos > 27) {
            pos -= 1;
            if (pos + 4 <= self.data.len and std.mem.eql(u8, self.data[pos..][0..4], &OGG_MAGIC)) {
                if (OggPage.parse(self.data[pos..])) |page| {
                    if (page.isLastPage() and page.granule_position >= 0) {
                        self.last_granule = page.granule_position;
                        return;
                    }
                } else |_| {}
            }
        }
    }

    pub fn deinit(self: *Self) void {
        if (self.comment_header) |*ch| {
            ch.deinit();
        }
    }

    /// Get sample rate
    pub fn getSampleRate(self: *const Self) u32 {
        return self.id_header.sample_rate;
    }

    /// Get number of channels
    pub fn getChannels(self: *const Self) u8 {
        return self.id_header.channels;
    }

    /// Get bitrate in kbps
    pub fn getBitrate(self: *const Self) u32 {
        return self.id_header.getNominalBitrateKbps();
    }

    /// Get duration in seconds
    pub fn getDuration(self: *const Self) f64 {
        if (self.last_granule > 0 and self.id_header.sample_rate > 0) {
            return @as(f64, @floatFromInt(self.last_granule)) / @as(f64, @floatFromInt(self.id_header.sample_rate));
        }
        return 0;
    }

    /// Get total samples
    pub fn getTotalSamples(self: *const Self) u64 {
        if (self.last_granule > 0) {
            return @intCast(self.last_granule);
        }
        return 0;
    }

    /// Get metadata
    pub fn getMetadata(self: *const Self) ?Metadata {
        if (self.comment_header) |*ch| {
            return ch.toMetadata();
        }
        return null;
    }
};

// ============================================================================
// OGG Page Writer
// ============================================================================

pub const OggPageWriter = struct {
    buffer: std.ArrayList(u8),
    serial_number: u32,
    page_number: u32,
    allocator: std.mem.Allocator,

    const Self = @This();

    pub fn init(allocator: std.mem.Allocator, serial_number: u32) Self {
        return Self{
            .buffer = .empty,
            .serial_number = serial_number,
            .page_number = 0,
            .allocator = allocator,
        };
    }

    pub fn deinit(self: *Self) void {
        self.buffer.deinit(self.allocator);
    }

    /// Write a page with given data
    pub fn writePage(
        self: *Self,
        data: []const u8,
        granule_position: i64,
        flags: PageFlags,
    ) !void {
        // Create segment table
        var segments: std.ArrayList(u8) = .empty;
        defer segments.deinit(self.allocator);

        var remaining = data.len;
        while (remaining > 0) {
            const seg_size: u8 = @min(255, @as(u8, @intCast(remaining)));
            try segments.append(self.allocator, seg_size);
            remaining -= seg_size;
            if (seg_size == 255 and remaining == 0) {
                try segments.append(self.allocator, 0); // Terminating zero for exact multiple
            }
        }

        // Write OGG magic
        try self.buffer.appendSlice(self.allocator, &OGG_MAGIC);

        // Version
        try self.buffer.append(self.allocator, 0);

        // Flags
        try self.buffer.append(self.allocator, @bitCast(flags));

        // Granule position
        var gp_bytes: [8]u8 = undefined;
        std.mem.writeInt(i64, &gp_bytes, granule_position, .little);
        try self.buffer.appendSlice(self.allocator, &gp_bytes);

        // Serial number
        var sn_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &sn_bytes, self.serial_number, .little);
        try self.buffer.appendSlice(self.allocator, &sn_bytes);

        // Page number
        var pn_bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &pn_bytes, self.page_number, .little);
        try self.buffer.appendSlice(self.allocator, &pn_bytes);
        self.page_number += 1;

        // CRC placeholder (will be computed later)
        try self.buffer.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });

        // Segment count
        try self.buffer.append(self.allocator, @intCast(segments.items.len));

        // Segment table
        try self.buffer.appendSlice(self.allocator, segments.items);

        // Data
        try self.buffer.appendSlice(self.allocator, data);

        // Compute CRC
        const page_start = self.buffer.items.len - (27 + segments.items.len + data.len);
        const crc = computeOggCrc(self.buffer.items[page_start..]);
        std.mem.writeInt(u32, self.buffer.items[page_start + 22 ..][0..4], crc, .little);
    }

    /// Get the written data
    pub fn getData(self: *const Self) []const u8 {
        return self.buffer.items;
    }
};

/// OGG CRC-32 polynomial
const OGG_CRC_POLY: u32 = 0x04C11DB7;

fn computeOggCrc(data: []const u8) u32 {
    return extendCrc(0, data);
}

fn extendCrc(initial: u32, data: []const u8) u32 {
    var crc = initial;

    for (data) |byte| {
        // Skip the CRC field itself (bytes 22-25)
        crc ^= @as(u32, byte) << 24;
        for (0..8) |_| {
            if (crc & 0x80000000 != 0) {
                crc = (crc << 1) ^ OGG_CRC_POLY;
            } else {
                crc <<= 1;
            }
        }
    }

    return crc;
}

// ============================================================================
// Helper Functions
// ============================================================================

/// Check if data is an OGG file
pub fn isOgg(data: []const u8) bool {
    if (data.len < 4) return false;
    return std.mem.eql(u8, data[0..4], "OggS");
}

/// Check if data is an OGG Vorbis file
pub fn isVorbis(data: []const u8) bool {
    if (!isOgg(data)) return false;

    // Parse first page and check for Vorbis identification header
    const page = OggPage.parse(data) catch return false;
    if (page.data.len < 7) return false;

    return page.data[0] == 1 and std.mem.eql(u8, page.data[1..7], "vorbis");
}

/// Decode OGG/Vorbis from memory
pub fn decode(allocator: std.mem.Allocator, data: []const u8) !AudioFrame {
    _ = allocator;
    _ = data;
    // Full Vorbis decoding is complex and requires implementing:
    // - Vorbis codebook decoding
    // - Floor/residue decoding
    // - Inverse MDCT
    // - Window overlap-add
    return AudioError.NotImplemented;
}

// ============================================================================
// Tests
// ============================================================================

test "OGG detection" {
    const ogg_data = [_]u8{ 'O', 'g', 'g', 'S', 0, 0x02 } ++ @as([22]u8, @splat(0));
    try std.testing.expect(isOgg(&ogg_data));

    const not_ogg = [_]u8{ 'R', 'I', 'F', 'F' };
    try std.testing.expect(!isOgg(&not_ogg));
}

test "OGG page parsing" {
    // Minimal valid OGG page
    var page_data: [28]u8 = undefined;
    @memcpy(page_data[0..4], "OggS");
    page_data[4] = 0; // Version
    page_data[5] = 0x02; // BOS flag
    @memset(page_data[6..26], 0); // Granule, serial, page#, CRC
    page_data[26] = 1; // 1 segment
    page_data[27] = 0; // Empty segment

    const page = try OggPage.parse(&page_data);
    try std.testing.expect(page.isFirstPage());
    try std.testing.expect(!page.isLastPage());
}

test "Vorbis comment headers use allocator-explicit storage" {
    const data = [_]u8{3} ++ "vorbis" ++ [_]u8{ 4, 0, 0, 0 } ++ "home" ++
        [_]u8{ 1, 0, 0, 0, 10, 0, 0, 0 } ++ "TITLE=Song";
    var comments = try VorbisCommentHeader.parse(std.testing.allocator, data);
    defer comments.deinit();

    try std.testing.expectEqualStrings("home", comments.vendor);
    try std.testing.expectEqualStrings("Song", comments.get("title").?);
}

test "OGG page writer uses allocator-explicit storage" {
    var writer = OggPageWriter.init(std.testing.allocator, 42);
    defer writer.deinit();
    try writer.writePage("home", 4, .{ .continuation = false, .bos = true, .eos = true });

    const page = try OggPage.parse(writer.getData());
    try std.testing.expectEqual(@as(u32, 42), page.serial_number);
    try std.testing.expect(page.isFirstPage());
    try std.testing.expect(page.isLastPage());
    try std.testing.expectEqualStrings("home", page.data);
}

/// Iterate one logical Ogg stream. Only packets crossing a page need scratch space.
/// A returned slice is valid until the next call.
pub const PacketIterator = struct {
    allocator: std.mem.Allocator,
    data: []const u8,
    serial: u32,
    last_granule: ?usize,
    laces: []const u8 = &.{},
    body: []const u8 = &.{},
    pending: std.ArrayList(u8) = .empty,

    pub fn init(allocator: std.mem.Allocator, data: []const u8, signature: []const u8) !PacketIterator {
        if (!isOgg(data)) return AudioError.InvalidFormat;
        var serial: ?u32 = null;
        var granule: ?usize = null;
        var rest = data;
        // Read page headers first so end trimming never needs a PCM backlog.
        while (rest.len >= 27) {
            const page = OggPage.parse(rest) catch |e| switch (e) {
                AudioError.TruncatedData, AudioError.SyncLost => break,
                else => return e,
            };
            rest = rest[page.total_size..];
            if (serial == null and std.mem.startsWith(u8, page.data, signature)) serial = page.serial_number;
            if (serial == page.serial_number and page.granule_position >= 0) {
                granule = std.math.cast(usize, page.granule_position) orelse return AudioError.InvalidFrameData;
            }
        }
        return .{ .allocator = allocator, .data = data, .serial = serial orelse return AudioError.InvalidHeader, .last_granule = granule };
    }

    pub fn deinit(self: *PacketIterator) void {
        self.pending.deinit(self.allocator);
    }

    pub fn next(self: *PacketIterator) !?[]const u8 {
        self.pending.clearRetainingCapacity();
        while (true) {
            while (self.laces.len == 0) {
                const page = OggPage.parse(self.data) catch return null;
                self.data = self.data[page.total_size..];
                if (self.serial != page.serial_number) continue;
                self.laces = page.segment_table;
                self.body = page.data;
            }
            var n: usize = 0;
            var complete = false;
            while (self.laces.len > 0) {
                const len = self.laces[0];
                self.laces = self.laces[1..];
                n += len;
                if (len < 255) {
                    complete = true;
                    break;
                }
            }
            const part = self.body[0..n];
            self.body = self.body[n..];
            if (complete and self.pending.items.len == 0) return part;
            if (part.len > 16 * 1024 * 1024 - self.pending.items.len) return error.PacketTooLarge;
            try self.pending.appendSlice(self.allocator, part);
            if (complete) return self.pending.items;
        }
    }
};

test "packet iterator follows continued packets across multiplexed pages" {
    const first = "OggS" ++ [_]u8{ 0, 2 } ++ @as([8]u8, @splat(0)) ++ [_]u8{1} ++ @as([11]u8, @splat(0)) ++ [_]u8{ 1, 255 } ++ "OpusHead" ++ @as([247]u8, @splat(42));
    const other = "OggS" ++ @as([10]u8, @splat(0)) ++ [_]u8{2} ++ @as([11]u8, @splat(0)) ++ [_]u8{ 1, 1, 9 };
    const last = "OggS" ++ [_]u8{ 0, 5, 17 } ++ @as([7]u8, @splat(0)) ++ [_]u8{1} ++ @as([11]u8, @splat(0)) ++ [_]u8{ 2, 1, 2, 3, 4, 5 };
    var iter = try PacketIterator.init(std.testing.allocator, first ++ other ++ last, "OpusHead");
    defer iter.deinit();
    const packet = (try iter.next()).?;
    try std.testing.expectEqual(256, packet.len);
    try std.testing.expectEqual(3, packet[255]);
    try std.testing.expectEqualSlices(u8, &.{ 4, 5 }, (try iter.next()).?);
    try std.testing.expect(try iter.next() == null);
    try std.testing.expectEqual(17, iter.last_granule.?);
}

/// Read one logical stream without buffering the page body. Retain only
/// the lacing table and the packet currently crossing page boundaries.
pub const PacketReader = struct {
    input: *std.Io.Reader,
    allocator: std.mem.Allocator,
    serial: ?u32 = null,
    sequence: u32 = 0,
    end: ?usize = null,
    eos: bool = false,
    crc: u32 = 0,
    expected_crc: u32 = 0,
    require_eos: bool = true,
    table: [255]u8 = undefined,
    index: usize = 0,
    count: usize = 0,
    packet: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *PacketReader) void {
        self.packet.deinit(self.allocator);
    }

    fn page(self: *PacketReader, continued: bool) !bool {
        while (!self.eos and try @import("../core/encoded.zig").more(self.input)) {
            var h: [27]u8 = undefined;
            try self.input.readSliceAll(&h);
            if (!std.mem.eql(u8, h[0..4], "OggS") or h[4] != 0) return AudioError.InvalidHeader;
            const flags: PageFlags = @bitCast(h[5]);
            const serial = std.mem.readInt(u32, h[14..18], .little);
            const seq = std.mem.readInt(u32, h[18..22], .little);
            const laces = self.table[0..h[26]];
            try self.input.readSliceAll(laces);
            if (self.serial == null and flags.bos and laces.len > 0 and laces[0] >= 8) {
                const magic = try self.input.peek(8);
                if (std.mem.eql(u8, magic, "OpusHead") or std.mem.startsWith(u8, magic, "\x01vorbis")) {
                    self.serial = serial;
                    self.sequence = seq;
                }
            }
            if (self.serial != serial) {
                var size: usize = 0;
                for (laces) |v| size += v;
                try self.input.discardAll(size);
                continue;
            }
            if (seq != self.sequence or continued != flags.continuation) return AudioError.InvalidFrameData;
            self.sequence +%= 1;
            self.eos = flags.eos;
            const granule = std.mem.readInt(i64, h[6..14], .little);
            if (flags.eos and granule >= 0) self.end = std.math.cast(usize, granule) orelse return AudioError.InvalidFrameData;
            self.expected_crc = std.mem.readInt(u32, h[22..26], .little);
            @memset(h[22..26], 0);
            self.crc = extendCrc(extendCrc(0, &h), laces);
            if (laces.len == 0) {
                if (self.crc != self.expected_crc) return AudioError.InvalidFrameData;
                continue;
            }
            self.count = laces.len;
            self.index = 0;
            return true;
        }
        if (continued or (self.require_eos and self.serial != null and !self.eos)) return AudioError.TruncatedData;
        return false;
    }

    /// Metadata can span arbitrarily many pages. Only its signature matters.
    pub fn readPacket(self: *PacketReader, metadata: bool) !?[]const u8 {
        self.packet.clearRetainingCapacity();
        var continued = false;
        while (true) {
            if (self.index == self.count and !try self.page(continued)) return null;
            var size: usize = 0;
            while (self.index < self.count) {
                const n = self.table[self.index];
                self.index += 1;
                size += n;
                continued = n == 255;
                if (!continued) break;
            }
            const keep = if (metadata) @min(8 - self.packet.items.len, size) else size;
            if (self.packet.items.len + keep > 16 * 1024 * 1024) return error.PacketTooLarge;
            const part = try self.packet.addManyAsSlice(self.allocator, keep);
            try self.input.readSliceAll(part);
            self.crc = extendCrc(self.crc, part);
            var rest = size - keep;
            while (rest != 0) {
                if (self.input.bufferedLen() == 0) try self.input.fillMore();
                const n = @min(rest, self.input.bufferedLen());
                self.crc = extendCrc(self.crc, self.input.buffered()[0..n]);
                self.input.toss(n);
                rest -= n;
            }
            if (self.index == self.count and self.crc != self.expected_crc) return AudioError.InvalidFrameData;
            if (!continued) return self.packet.items;
        }
    }

    pub fn next(self: *PacketReader) !?[]const u8 {
        return self.readPacket(false);
    }
};

const pcm = @import("../core/pcm_sink.zig");

/// Each sequential link has independent headers, granules and predictor state.
/// Ignore multiplexed streams while a selected link is active.
pub fn decodeLinks(a: std.mem.Allocator, input: *std.Io.Reader, sink: pcm.Sink, require_eos: bool) !pcm.Format {
    const Output = struct {
        target: pcm.Sink,
        format: ?pcm.Format = null,
        fn write(ctx: *anyopaque, samples: []const f32, format: pcm.Format) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.format) |prev| if (!std.meta.eql(prev, format)) return AudioError.UnsupportedFormat;
            self.format = format;
            try self.target.write(samples, format);
        }
    };
    var dst = Output{ .target = sink };
    const output = pcm.Sink{ .context = &dst, .writeFn = Output.write };
    while (try @import("../core/encoded.zig").more(input)) {
        var packets = PacketReader{ .allocator = a, .input = input, .require_eos = require_eos };
        defer packets.deinit();
        const head = try packets.next() orelse break;
        if (std.mem.startsWith(u8, head, "OpusHead")) {
            _ = try @import("../codecs/opus_decoder.zig").decodeOggReader(a, &packets, head, output);
        } else {
            _ = try @import("../codecs/vorbis_decoder.zig").decodeOggReader(a, &packets, head, output);
        }
    }
    return dst.format orelse AudioError.InvalidHeader;
}
