// Home Audio Library - Full MP3 Decoder
// Complete MPEG Audio Layer III decoder implementation
// Based on ISO/IEC 11172-3 (MPEG-1), ISO/IEC 13818-3 (MPEG-2), and MPEG 2.5

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;

const mp3 = @import("../formats/mp3.zig");
const frame_mod = @import("../core/frame.zig");
const err_mod = @import("../core/error.zig");
const tables = @import("mp3_tables.zig");

pub const Mp3FrameHeader = mp3.Mp3FrameHeader;
pub const MpegVersion = mp3.MpegVersion;
pub const MpegLayer = mp3.MpegLayer;
pub const ChannelMode = mp3.ChannelMode;
pub const AudioFrame = frame_mod.AudioFrame;
pub const AudioError = err_mod.AudioError;

// ============================================================================
// Constants
// ============================================================================

const MAX_CHANNELS = 2;
const MAX_GRANULES = 2;
const MAX_SAMPLES = 576; // Per granule
const SBLIMIT = 32; // Subbands
const SSLIMIT = 18; // Subband samples
const MAX_RESERVOIR = 4096;
const SEARCH_LIMIT: usize = 64 * 1024;
const SQRT1_2: f64 = 1.0 / @sqrt(2.0);

/// Decoder filterbank delay (528 samples + 1), matching LAME/Apple decoders.
pub const DECODER_DELAY: usize = 529;

// ============================================================================
// Frame Header Parser (MPEG-1, MPEG-2, MPEG-2.5)
// ============================================================================

pub const ParsedFrameHeader = struct {
    version: MpegVersion,
    layer: u8, // 1, 2, or 3
    has_crc: bool,
    bitrate: u32, // bits per second; 0 for free format
    sample_rate: u32,
    rate_index: u8, // 0-2 MPEG-1, 3-5 MPEG-2, 6-8 MPEG-2.5
    padding: bool,
    mode: u2, // 0 stereo, 1 joint stereo, 2 dual channel, 3 mono
    mode_extension: u2,
    channels: u8, // 1 or 2
    frame_length: usize, // bytes including 4-byte header; 0 for free format
    samples: usize, // samples per channel (1152, 576, or 384)
    raw_header: Mp3FrameHeader,
};

pub fn parseFrameHeader(bytes: []const u8, at: usize) ?ParsedFrameHeader {
    if (at + 4 > bytes.len or bytes[at] != 0xFF or (bytes[at + 1] & 0xE0) != 0xE0) {
        return null;
    }
    const b1 = bytes[at + 1];
    const b2 = bytes[at + 2];
    const b3 = bytes[at + 3];

    const version_bits: u2 = @truncate((b1 >> 3) & 0x03);
    const layer_bits: u2 = @truncate((b1 >> 1) & 0x03);
    const bitrate_index: u4 = @truncate(b2 >> 4);
    const rate_bits: u2 = @truncate((b2 >> 2) & 0x03);

    if (version_bits == 1 or layer_bits == 0 or bitrate_index == 15 or rate_bits == 3 or (b3 & 0x03) == 2) {
        return null;
    }

    const version: MpegVersion = @fromBackingInt(version_bits);
    const layer: u8 = 4 - @as(u8, layer_bits);
    const rate_base: u8 = switch (version) {
        .mpeg1 => 0,
        .mpeg2 => 3,
        .mpeg25 => 6,
        .reserved => return null,
    };
    const rate_index: u8 = rate_base + @as(u8, rate_bits);
    const sample_rate = tables.SAMPLE_RATES[rate_index];
    const kbps: u32 = if (version == .mpeg1)
        tables.BITRATES_V1[layer - 1][bitrate_index]
    else
        tables.BITRATES_V2[layer - 1][bitrate_index];
    const bitrate: u32 = kbps * 1000;
    const padding = ((b2 >> 1) & 1) != 0;
    const mode: u2 = @truncate(b3 >> 6);
    const mode_extension: u2 = @truncate((b3 >> 4) & 0x03);
    const channels: u8 = if (mode == 3) 1 else 2;
    const samples: usize = if (layer == 1) 384 else if (layer == 3 and version != .mpeg1) 576 else 1152;

    var frame_length: usize = 0;
    if (bitrate > 0) {
        const pad: usize = if (padding) 1 else 0;
        frame_length = if (layer == 1)
            ((12 * @as(usize, bitrate)) / sample_rate + pad) * 4
        else
            ((samples / 8) * @as(usize, bitrate)) / sample_rate + pad;
    }

    const raw_header = Mp3FrameHeader{
        .version = version,
        .layer = @fromBackingInt(layer_bits),
        .has_crc = (b1 & 0x01) == 0,
        .bitrate_index = bitrate_index,
        .sample_rate_index = rate_bits,
        .padding = padding,
        .private = (b2 & 0x01) != 0,
        .channel_mode = @fromBackingInt(mode),
        .mode_extension = mode_extension,
        .copyright = (b3 & 0x08) != 0,
        .original = (b3 & 0x04) != 0,
        .emphasis = @fromBackingInt(@as(u2, @truncate(b3 & 0x03))),
    };

    return ParsedFrameHeader{
        .version = version,
        .layer = layer,
        .has_crc = (b1 & 0x01) == 0,
        .bitrate = bitrate,
        .sample_rate = sample_rate,
        .rate_index = rate_index,
        .padding = padding,
        .mode = mode,
        .mode_extension = mode_extension,
        .channels = channels,
        .frame_length = frame_length,
        .samples = samples,
        .raw_header = raw_header,
    };
}

pub fn sideInfoLength(header: ParsedFrameHeader) usize {
    if (header.version == .mpeg1) {
        return if (header.channels == 1) 17 else 32;
    }
    return if (header.channels == 1) 9 else 17;
}

// ============================================================================
// Bit Stream Readers
// ============================================================================

/// Checked bit reader (preserved for existing public/unit-test compatibility).
const BitStream = struct {
    data: []const u8,
    byte_pos: usize,
    bit_pos: u3,

    const Self = @This();

    pub fn init(data: []const u8) Self {
        return Self{
            .data = data,
            .byte_pos = 0,
            .bit_pos = 0,
        };
    }

    pub fn readBits(self: *Self, n: u5) !u32 {
        if (n == 0) return 0;

        var result: u32 = 0;
        var bits_read: u5 = 0;

        while (bits_read < n) {
            if (self.byte_pos >= self.data.len) {
                return error.EndOfStream;
            }

            const bits_available: u8 = 8 - @as(u8, self.bit_pos);
            const bits_needed: u8 = n - bits_read;
            const bits_to_read: u8 = @min(bits_needed, bits_available);

            const shift_amount: u3 = @intCast(bits_available - bits_to_read);
            const mask: u8 = if (bits_to_read == 8) 0xFF else (@as(u8, 1) << @as(u3, @intCast(bits_to_read))) - 1;
            const bits: u8 = (self.data[self.byte_pos] >> shift_amount) & mask;

            result = (result << @as(u5, @intCast(bits_to_read))) | @as(u32, bits);

            const new_bit_pos_u8: u8 = @as(u8, self.bit_pos) + bits_to_read;
            if (new_bit_pos_u8 >= 8) {
                self.bit_pos = 0;
                self.byte_pos += 1;
            } else {
                self.bit_pos = @intCast(new_bit_pos_u8);
            }

            bits_read += @as(u5, @intCast(bits_to_read));
        }

        return result;
    }

    pub fn readBit(self: *Self) !u1 {
        return @intCast(try self.readBits(1));
    }

    pub fn alignByte(self: *Self) void {
        if (self.bit_pos != 0) {
            self.bit_pos = 0;
            self.byte_pos += 1;
        }
    }

    pub fn skip(self: *Self, bits: usize) !void {
        var remaining = bits;
        while (remaining > 0) {
            const chunk = @min(remaining, 31);
            _ = try self.readBits(@intCast(chunk));
            remaining -= chunk;
        }
    }
};

/// Fast MSB-first bit reader for MP3 main data & side info (reads zeros past EOF).
const Mp3BitReader = struct {
    data: []const u8,
    pos: usize = 0,

    fn init(data: []const u8) Mp3BitReader {
        return .{ .data = data, .pos = 0 };
    }

    inline fn byteAt(self: *const Mp3BitReader, idx: usize) u64 {
        return if (idx < self.data.len) self.data[idx] else 0;
    }

    fn read(self: *Mp3BitReader, n: u6) u32 {
        if (n == 0) return 0;
        const p = self.pos;
        const byte_idx = p >> 3;
        const bit_off: u6 = @intCast(p & 7);
        const word: u64 = (self.byteAt(byte_idx) << 56) |
            (self.byteAt(byte_idx + 1) << 48) |
            (self.byteAt(byte_idx + 2) << 40) |
            (self.byteAt(byte_idx + 3) << 32) |
            (self.byteAt(byte_idx + 4) << 24);
        self.pos = p + n;
        const rshift: u6 = @intCast(64 - @as(u7, n));
        return @intCast((word << bit_off) >> rshift);
    }

    inline fn bit(self: *Mp3BitReader) u1 {
        const p = self.pos;
        self.pos = p + 1;
        const byte_idx = p >> 3;
        if (byte_idx >= self.data.len) return 0;
        const shift: u3 = @intCast(7 - (p & 7));
        return @truncate(self.data[byte_idx] >> shift);
    }
};

fn decodeTree(tree: *const [tables.MAX_TREE_SLOTS]i16, reader: *Mp3BitReader) !u8 {
    var node: usize = 0;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        const slot = node * 2 + @as(usize, reader.bit());
        if (slot >= tables.MAX_TREE_SLOTS) return AudioError.InvalidBitstream;
        const child = tree[slot];
        if (child < 0) return @intCast(-child - 1);
        if (child == 0) return AudioError.InvalidBitstream;
        node = @intCast(child);
    }
    return AudioError.InvalidBitstream;
}

// ============================================================================
// Side Information & Scale Factors
// ============================================================================

const GranuleChannel = struct {
    part2_3_length: u16,
    big_values: u16,
    global_gain: u8,
    scalefac_compress: u16,
    window_switching: bool,
    block_type: u2,
    mixed: bool,
    table_select: [3]u5,
    subblock_gain: [3]u3,
    region0_count: u8,
    region1_count: u8,
    preflag: bool,
    scalefac_scale: bool,
    count1_table: u1,
};

const SideInfo = struct {
    main_data_begin: u16,
    scfsi: [MAX_CHANNELS][4]u1,
    granules: [MAX_GRANULES][MAX_CHANNELS]GranuleChannel,
    num_granules: usize,
};

const ScaleFactors = struct {
    long: [22]i32 = @splat(0),
    short: [39]i32 = @splat(0),
    illegal_long: [22]u8 = @splat(0),
    illegal_short: [39]u8 = @splat(0),
};

const Band = struct {
    start: usize,
    end: usize,
    sfb: usize,
    short: bool,
    window: usize,
};

fn listGranuleBands(info: *const GranuleChannel, header: ParsedFrameHeader, out: *[40]Band) usize {
    const long_bands = &tables.LONG_BANDS[header.rate_index];
    const short_bands = &tables.SHORT_BANDS[header.rate_index];
    const is_short = info.window_switching and info.block_type == 2;
    var count: usize = 0;

    if (!is_short or info.mixed) {
        const last: usize = if (is_short)
            (if (header.version == .mpeg1) 8 else 6)
        else
            22;
        for (0..last) |sfb| {
            out[count] = .{
                .start = long_bands[sfb],
                .end = long_bands[sfb + 1],
                .sfb = sfb,
                .short = false,
                .window = 0,
            };
            count += 1;
        }
    }

    if (is_short) {
        const first_sfb: usize = if (info.mixed) 3 else 0;
        for (first_sfb..13) |sfb| {
            const width: usize = short_bands[sfb + 1] - short_bands[sfb];
            for (0..3) |w| {
                const start = @as(usize, short_bands[sfb]) * 3 + w * width;
                out[count] = .{
                    .start = start,
                    .end = start + width,
                    .sfb = sfb,
                    .short = true,
                    .window = w,
                };
                count += 1;
            }
        }
    }

    return count;
}

fn readSideInfo(reader: *Mp3BitReader, header: ParsedFrameHeader) !SideInfo {
    const mpeg1 = header.version == .mpeg1;
    const channels: usize = header.channels;
    var side: SideInfo = std.mem.zeroes(SideInfo);

    side.main_data_begin = @intCast(reader.read(if (mpeg1) 9 else 8));
    _ = reader.read(if (mpeg1)
        (if (channels == 1) @as(u6, 5) else 3)
    else
        (if (channels == 1) @as(u6, 1) else 2));

    for (0..channels) |ch| {
        if (mpeg1) {
            for (0..4) |band| {
                side.scfsi[ch][band] = reader.bit();
            }
        }
    }

    side.num_granules = if (mpeg1) 2 else 1;
    for (0..side.num_granules) |gr| {
        for (0..channels) |ch| {
            var info = &side.granules[gr][ch];
            info.part2_3_length = @intCast(reader.read(12));
            info.big_values = @intCast(reader.read(9));
            info.global_gain = @intCast(reader.read(8));
            info.scalefac_compress = @intCast(reader.read(if (mpeg1) 4 else 9));
            info.window_switching = reader.bit() == 1;

            if (info.window_switching) {
                info.block_type = @intCast(reader.read(2));
                info.mixed = reader.bit() == 1;
                info.table_select[0] = @intCast(reader.read(5));
                info.table_select[1] = @intCast(reader.read(5));
                info.table_select[2] = 0;
                for (0..3) |w| {
                    info.subblock_gain[w] = @intCast(reader.read(3));
                }
                info.region0_count = if (info.block_type == 2 and !info.mixed) 8 else 7;
                info.region1_count = 36;
            } else {
                info.block_type = 0;
                info.mixed = false;
                for (0..3) |i| {
                    info.table_select[i] = @intCast(reader.read(5));
                }
                info.region0_count = @intCast(reader.read(4));
                info.region1_count = @intCast(reader.read(3));
                info.subblock_gain = @splat(0);
            }

            info.preflag = if (mpeg1) (reader.bit() == 1) else false;
            info.scalefac_scale = reader.bit() == 1;
            info.count1_table = reader.bit();

            if (info.big_values > 288) return AudioError.InvalidBitstream;
            if (info.window_switching and info.block_type == 0) return AudioError.InvalidBitstream;
        }
    }

    return side;
}

// ============================================================================
// MP3 Decoder State
// ============================================================================

pub const Mp3Decoder = struct {
    allocator: Allocator,

    // Frame info (preserved public fields)
    header: Mp3FrameHeader,
    sample_rate: u32,
    channels: u8,

    // Bit reservoir & reusable main-data buffer
    reservoir: [MAX_RESERVOIR]u8,
    reservoir_len: usize,
    main_buf: std.ArrayList(u8),

    // IMDCT overlap & polyphase synthesis filterbank history
    overlap: [MAX_CHANNELS][MAX_SAMPLES]f64,
    history: [MAX_CHANNELS][1024]f64,
    history_offset: [MAX_CHANNELS]usize,

    // Per-frame scratch state
    scalefactors: [MAX_CHANNELS]ScaleFactors,
    values: [MAX_CHANNELS][MAX_SAMPLES]i32,
    xr: [MAX_CHANNELS][MAX_SAMPLES]f64,
    counts: [MAX_CHANNELS]usize,

    const Self = @This();

    pub fn init(allocator: Allocator, header: Mp3FrameHeader) !Self {
        _ = tables.getPow43Table();

        return Self{
            .allocator = allocator,
            .header = header,
            .sample_rate = header.getSampleRate(),
            .channels = header.getChannels(),
            .reservoir = @splat(0),
            .reservoir_len = 0,
            .main_buf = .empty,
            .overlap = std.mem.zeroes([MAX_CHANNELS][MAX_SAMPLES]f64),
            .history = std.mem.zeroes([MAX_CHANNELS][1024]f64),
            .history_offset = @splat(0),
            .scalefactors = .{ .{}, .{} },
            .values = std.mem.zeroes([MAX_CHANNELS][MAX_SAMPLES]i32),
            .xr = std.mem.zeroes([MAX_CHANNELS][MAX_SAMPLES]f64),
            .counts = @splat(0),
        };
    }

    pub fn deinit(self: *Self) void {
        self.main_buf.deinit(self.allocator);
    }

    /// Decode one MP3 Layer III frame into interleaved PCM samples.
    /// Returns the number of f32 sample values written (`samples_per_channel * channels`).
    pub fn decodeFrame(self: *Self, frame_data: []const u8, output: []f32) !usize {
        const hdr = parseFrameHeader(frame_data, 0) orelse return AudioError.InvalidFrameData;
        if (hdr.layer != 3) return AudioError.UnsupportedCodec;

        const side_start: usize = 4 + (if (hdr.has_crc) @as(usize, 2) else 0);
        const side_len = sideInfoLength(hdr);
        if (frame_data.len < side_start + side_len) return AudioError.TruncatedData;

        var side_reader = Mp3BitReader.init(frame_data[side_start .. side_start + side_len]);
        var side = try readSideInfo(&side_reader, hdr);

        const own = frame_data[side_start + side_len ..];
        const available = self.reservoir_len >= side.main_data_begin;

        const prefix_len: usize = if (available) side.main_data_begin else 0;
        self.main_buf.clearRetainingCapacity();
        try self.main_buf.ensureUnusedCapacity(self.allocator, prefix_len + own.len + 4);
        if (available and prefix_len > 0) {
            try self.main_buf.appendSlice(
                self.allocator,
                self.reservoir[self.reservoir_len - prefix_len .. self.reservoir_len],
            );
        }
        try self.main_buf.appendSlice(self.allocator, own);
        try self.main_buf.appendSlice(self.allocator, &[_]u8{ 0, 0, 0, 0 });

        // Update bit reservoir (keep up to 4096 bytes for future frames).
        const keep_len: usize = @min(self.reservoir_len + own.len, MAX_RESERVOIR);
        var next_res: [MAX_RESERVOIR]u8 = undefined;
        if (own.len >= keep_len) {
            @memcpy(next_res[0..keep_len], own[own.len - keep_len .. own.len]);
        } else {
            const from_old = keep_len - own.len;
            @memcpy(
                next_res[0..from_old],
                self.reservoir[self.reservoir_len - from_old .. self.reservoir_len],
            );
            @memcpy(next_res[from_old..keep_len], own);
        }
        @memcpy(self.reservoir[0..keep_len], next_res[0..keep_len]);
        self.reservoir_len = keep_len;

        const ch_count: usize = hdr.channels;
        var planar: [MAX_CHANNELS][1152]f32 = std.mem.zeroes([MAX_CHANNELS][1152]f32);
        var main_reader = Mp3BitReader.init(self.main_buf.items);

        for (0..side.num_granules) |gr| {
            for (0..ch_count) |ch| {
                const info = &side.granules[gr][ch];
                if (!available) {
                    @memset(&self.values[ch], 0);
                    self.counts[ch] = 0;
                    @memset(&self.xr[ch], 0.0);
                    continue;
                }
                const start_pos = main_reader.pos;
                if (hdr.version == .mpeg1) {
                    self.readScaleFactors(&main_reader, info, side.scfsi[ch], gr, ch);
                } else {
                    self.readLsfScaleFactors(&main_reader, info, ch, hdr);
                }
                try self.readHuffman(&main_reader, info, hdr, start_pos + info.part2_3_length, ch);
                main_reader.pos = start_pos + info.part2_3_length;
                try self.requantize(info, hdr, ch);
            }

            if (available and ch_count == 2 and hdr.mode == 1) {
                try self.stereo(&side.granules[gr], hdr);
            }

            for (0..ch_count) |ch| {
                self.synthesize(&side.granules[gr][ch], hdr, ch, planar[ch][gr * 576 ..][0..576]);
            }
        }

        // Interleave decoded samples into output.
        const max_out = @min(hdr.samples * ch_count, output.len);
        var out_idx: usize = 0;
        for (0..hdr.samples) |s| {
            for (0..ch_count) |ch| {
                if (out_idx >= max_out) return out_idx;
                output[out_idx] = planar[ch][s];
                out_idx += 1;
            }
        }
        return out_idx;
    }

    fn readScaleFactors(
        self: *Self,
        reader: *Mp3BitReader,
        info: *const GranuleChannel,
        scfsi: [4]u1,
        gr: usize,
        ch: usize,
    ) void {
        const sf = &self.scalefactors[ch];
        const slen = tables.SLEN[info.scalefac_compress & 0x0F];
        const slen1: u6 = slen[0];
        const slen2: u6 = slen[1];

        if (info.window_switching and info.block_type == 2) {
            if (info.mixed) {
                for (0..8) |sfb| {
                    sf.long[sfb] = @intCast(reader.read(slen1));
                }
                for (3..12) |sfb| {
                    const bits: u6 = if (sfb < 6) slen1 else slen2;
                    for (0..3) |w| {
                        sf.short[sfb * 3 + w] = @intCast(reader.read(bits));
                    }
                }
            } else {
                for (0..12) |sfb| {
                    const bits: u6 = if (sfb < 6) slen1 else slen2;
                    for (0..3) |w| {
                        sf.short[sfb * 3 + w] = @intCast(reader.read(bits));
                    }
                }
            }
            sf.short[36] = 0;
            sf.short[37] = 0;
            sf.short[38] = 0;
            return;
        }

        const groups = [5]usize{ 0, 6, 11, 16, 21 };
        for (0..4) |g| {
            if (gr == 1 and scfsi[g] != 0) continue;
            const bits: u6 = if (g < 2) slen1 else slen2;
            for (groups[g]..groups[g + 1]) |sfb| {
                sf.long[sfb] = @intCast(reader.read(bits));
            }
        }
        sf.long[21] = 0;
    }

    fn readLsfScaleFactors(
        self: *Self,
        reader: *Mp3BitReader,
        info: *GranuleChannel,
        ch: usize,
        header: ParsedFrameHeader,
    ) void {
        const sf = &self.scalefactors[ch];
        const intensity_right = ch == 1 and header.mode == 1 and (header.mode_extension & 1) == 1;
        var sfc: u32 = info.scalefac_compress;
        var slen: [4]u6 = .{ 0, 0, 0, 0 };
        var table_idx: usize = 0;

        if (!intensity_right) {
            if (sfc < 400) {
                slen = .{
                    @intCast((sfc >> 4) / 5),
                    @intCast((sfc >> 4) % 5),
                    @intCast((sfc & 15) >> 2),
                    @intCast(sfc & 3),
                };
                table_idx = 0;
            } else if (sfc < 500) {
                sfc -= 400;
                slen = .{
                    @intCast((sfc >> 2) / 5),
                    @intCast((sfc >> 2) % 5),
                    @intCast(sfc & 3),
                    0,
                };
                table_idx = 1;
            } else {
                sfc -= 500;
                slen = .{
                    @intCast(sfc / 3),
                    @intCast(sfc % 3),
                    0,
                    0,
                };
                table_idx = 2;
                info.preflag = true;
            }
        } else {
            sfc >>= 1;
            if (sfc < 180) {
                slen = .{
                    @intCast(sfc / 36),
                    @intCast((sfc % 36) / 6),
                    @intCast((sfc % 36) % 6),
                    0,
                };
                table_idx = 3;
            } else if (sfc < 244) {
                sfc -= 180;
                slen = .{
                    @intCast((sfc & 63) >> 4),
                    @intCast((sfc & 15) >> 2),
                    @intCast(sfc & 3),
                    0,
                };
                table_idx = 4;
            } else {
                sfc -= 244;
                slen = .{
                    @intCast(sfc / 3),
                    @intCast(sfc % 3),
                    0,
                    0,
                };
                table_idx = 5;
            }
        }

        const kind: usize = if (info.window_switching and info.block_type == 2)
            (if (info.mixed) 2 else 1)
        else
            0;
        const counts = tables.LSF_PARTITIONS[table_idx][kind];

        @memset(&sf.long, 0);
        @memset(&sf.short, 0);
        @memset(&sf.illegal_long, 0);
        @memset(&sf.illegal_short, 0);

        var entry: usize = 0;
        for (0..4) |part| {
            const bits = slen[part];
            const max_val: u32 = (@as(u32, 1) << @as(u5, @intCast(bits))) - 1;
            for (0..counts[part]) |_| {
                const val = reader.read(bits);
                const illegal: u8 = if (val == max_val) 1 else 0;
                if (kind == 0) {
                    if (entry < sf.long.len) {
                        sf.long[entry] = @intCast(val);
                        sf.illegal_long[entry] = illegal;
                    }
                } else if (kind == 1) {
                    if (entry < sf.short.len) {
                        sf.short[entry] = @intCast(val);
                        sf.illegal_short[entry] = illegal;
                    }
                } else if (entry < 6) {
                    sf.long[entry] = @intCast(val);
                    sf.illegal_long[entry] = illegal;
                } else {
                    const idx = entry - 6 + 9;
                    if (idx < sf.short.len) {
                        sf.short[idx] = @intCast(val);
                        sf.illegal_short[idx] = illegal;
                    }
                }
                entry += 1;
            }
        }
    }

    fn readHuffman(
        self: *Self,
        reader: *Mp3BitReader,
        info: *const GranuleChannel,
        header: ParsedFrameHeader,
        end: usize,
        ch: usize,
    ) !void {
        const vals = &self.values[ch];
        @memset(vals, 0);

        const big_end: usize = @as(usize, info.big_values) * 2;
        var region1: usize = 0;
        var region2: usize = 0;

        if (info.window_switching) {
            var band_buf: [40]Band = undefined;
            const band_count = listGranuleBands(info, header, &band_buf);
            const limit = @min(@as(usize, info.region0_count) + 1, band_count);
            for (0..limit) |b| {
                region1 += band_buf[b].end - band_buf[b].start;
            }
            region2 = 576;
        } else {
            const long_bands = &tables.LONG_BANDS[header.rate_index];
            region1 = long_bands[@min(@as(usize, info.region0_count) + 1, 22)];
            region2 = long_bands[@min(@as(usize, info.region0_count) + @as(usize, info.region1_count) + 2, 22)];
        }

        var i: usize = 0;
        while (i < big_end) : (i += 2) {
            const region_idx: usize = if (i < region1) 0 else if (i < region2) 1 else 2;
            const table_num: usize = info.table_select[region_idx];
            if (table_num == 0) continue;

            const tree = tables.getPairTree(table_num) orelse return AudioError.InvalidBitstream;
            const linbits: u6 = tables.LINBITS[table_num];
            const pair = try decodeTree(tree, reader);

            var x: i32 = @intCast(pair >> 4);
            var y: i32 = @intCast(pair & 0x0F);

            if (linbits != 0 and x == 15) x += @intCast(reader.read(linbits));
            if (x != 0 and reader.bit() == 1) x = -x;
            if (linbits != 0 and y == 15) y += @intCast(reader.read(linbits));
            if (y != 0 and reader.bit() == 1) y = -y;

            vals[i] = x;
            vals[i + 1] = y;
        }

        // Count1 region: quadruples of -1, 0, or 1 until granule bits are exhausted.
        while (i + 4 <= 576 and reader.pos < end) {
            const quad: u8 = if (info.count1_table != 0)
                @intCast(15 - reader.read(4))
            else
                try decodeTree(&tables.QUAD_TREE_A, reader);

            var v: i32 = 0;
            var w: i32 = 0;
            var x: i32 = 0;
            var y: i32 = 0;

            if ((quad & 8) != 0) v = if (reader.bit() == 1) -1 else 1;
            if ((quad & 4) != 0) w = if (reader.bit() == 1) -1 else 1;
            if ((quad & 2) != 0) x = if (reader.bit() == 1) -1 else 1;
            if ((quad & 1) != 0) y = if (reader.bit() == 1) -1 else 1;

            if (reader.pos > end) break;

            vals[i] = v;
            vals[i + 1] = w;
            vals[i + 2] = x;
            vals[i + 3] = y;
            i += 4;
        }

        self.counts[ch] = i;
    }

    fn requantize(self: *Self, info: *const GranuleChannel, header: ParsedFrameHeader, ch: usize) !void {
        const pow43 = tables.getPow43Table();
        const vals = &self.values[ch];
        const xr = &self.xr[ch];
        const sf = &self.scalefactors[ch];
        const count = self.counts[ch];

        @memset(xr, 0.0);

        const multiplier: f64 = if (info.scalefac_scale) 1.0 else 0.5;
        const gain: f64 = 0.25 * (@as(f64, @floatFromInt(info.global_gain)) - 210.0);
        const long_bands = &tables.LONG_BANDS[header.rate_index];
        const short_bands = &tables.SHORT_BANDS[header.rate_index];
        const is_short = info.window_switching and info.block_type == 2;

        var line: usize = 0;
        if (!is_short or info.mixed) {
            const last_long: usize = if (is_short)
                (if (header.version == .mpeg1) 8 else 6)
            else
                22;
            for (0..last_long) |sfb| {
                if (line >= count) break;
                const pre: i32 = if (info.preflag) tables.PRETAB[sfb] else 0;
                const exponent = gain - multiplier * @as(f64, @floatFromInt(sf.long[sfb] + pre));
                const scale = math.pow(f64, 2.0, exponent);
                const band_end = @min(@as(usize, long_bands[sfb + 1]), count);
                while (line < band_end) : (line += 1) {
                    const is_val = vals[line];
                    if (is_val != 0) {
                        const abs_idx: usize = @min(@as(usize, @intCast(@abs(is_val))), 8206);
                        const mag = pow43[abs_idx] * scale;
                        xr[line] = if (is_val < 0) -mag else mag;
                    }
                }
            }
        }

        if (is_short) {
            if (info.mixed and header.rate_index == 8) {
                return AudioError.UnsupportedFormat;
            }
            const first_sfb: usize = if (info.mixed) 3 else 0;
            for (first_sfb..13) |sfb| {
                if (line >= count) break;
                const width: usize = short_bands[sfb + 1] - short_bands[sfb];
                for (0..3) |w| {
                    const exponent = gain - 2.0 * @as(f64, @floatFromInt(info.subblock_gain[w])) -
                        multiplier * @as(f64, @floatFromInt(sf.short[sfb * 3 + w]));
                    const scale = math.pow(f64, 2.0, exponent);
                    var k: usize = 0;
                    while (k < width and line < count) : ({
                        k += 1;
                        line += 1;
                    }) {
                        const is_val = vals[line];
                        if (is_val != 0) {
                            const abs_idx: usize = @min(@as(usize, @intCast(@abs(is_val))), 8206);
                            const mag = pow43[abs_idx] * scale;
                            xr[line] = if (is_val < 0) -mag else mag;
                        }
                    }
                }
            }
        }
    }

    fn stereo(self: *Self, granule: *const [MAX_CHANNELS]GranuleChannel, header: ParsedFrameHeader) !void {
        const left = &self.xr[0];
        const right = &self.xr[1];
        const ms = (header.mode_extension & 2) != 0;
        const intensity = (header.mode_extension & 1) != 0;
        const end = @max(self.counts[0], self.counts[1]);

        if (!intensity) {
            if (ms) {
                for (0..end) |i| {
                    const m = left[i];
                    const s = right[i];
                    left[i] = (m + s) * SQRT1_2;
                    right[i] = (m - s) * SQRT1_2;
                }
            }
            return;
        }

        const info = &granule[1];
        if (granule[0].block_type != info.block_type or
            granule[0].mixed != info.mixed or
            granule[0].window_switching != info.window_switching)
        {
            return AudioError.InvalidBitstream;
        }

        var band_buf: [40]Band = undefined;
        const band_count = listGranuleBands(info, header, &band_buf);
        const bands = band_buf[0..band_count];
        var intensity_band: [40]bool = @splat(false);

        const is_short = info.window_switching and info.block_type == 2;
        if (is_short) {
            for (0..3) |w| {
                var b = band_count;
                while (b > 0) {
                    b -= 1;
                    const band = bands[b];
                    if (!band.short or band.window != w) continue;
                    if (!isZeroSlice(right[band.start..band.end])) break;
                    intensity_band[b] = true;
                }
            }
            if (info.mixed) {
                var short_silent = true;
                for (bands, 0..) |band, b| {
                    if (band.short and !intensity_band[b]) {
                        short_silent = false;
                        break;
                    }
                }
                if (short_silent) {
                    var b = band_count;
                    while (b > 0) {
                        b -= 1;
                        const band = bands[b];
                        if (band.short) continue;
                        if (!isZeroSlice(right[band.start..band.end])) break;
                        intensity_band[b] = true;
                    }
                }
            }
        } else {
            var b = band_count;
            while (b > 0) {
                b -= 1;
                const band = bands[b];
                if (!isZeroSlice(right[band.start..band.end])) break;
                intensity_band[b] = true;
            }
        }

        const sf = &self.scalefactors[1];
        const mpeg1 = header.version == .mpeg1;
        const lsf_scale: f64 = if ((info.scalefac_compress & 1) != 0) SQRT1_2 else math.pow(f64, 2.0, -0.25);

        for (bands, 0..) |band, b| {
            var position: i32 = -1;
            if (intensity_band[b]) {
                if (mpeg1) {
                    const index = if (band.short)
                        @min(band.sfb, 11) * 3 + band.window
                    else
                        @min(band.sfb, 20);
                    const val = if (band.short) sf.short[index] else sf.long[index];
                    if (val != 7) position = val;
                } else {
                    const index = if (band.short) band.sfb * 3 + band.window else band.sfb;
                    const illegal = if (band.short) sf.illegal_short[index] else sf.illegal_long[index];
                    if (illegal == 0) {
                        position = if (band.short) sf.short[index] else sf.long[index];
                    }
                }
            }

            if (position < 0) {
                if (ms) {
                    for (band.start..band.end) |i| {
                        const m = left[i];
                        const s = right[i];
                        left[i] = (m + s) * SQRT1_2;
                        right[i] = (m - s) * SQRT1_2;
                    }
                }
                continue;
            }

            var kl: f64 = 1.0;
            var kr: f64 = 1.0;
            if (mpeg1) {
                if (position == 6) {
                    kl = 1.0;
                    kr = 0.0;
                } else {
                    const ratio = @tan(@as(f64, @floatFromInt(position)) * math.pi / 12.0);
                    kl = ratio / (1.0 + ratio);
                    kr = 1.0 / (1.0 + ratio);
                }
            } else if (position == 0) {
                kl = 1.0;
                kr = 1.0;
            } else if ((position & 1) != 0) {
                const exp_val: f64 = @floatFromInt(@divTrunc(position + 1, 2));
                kl = math.pow(f64, lsf_scale, exp_val);
                kr = 1.0;
            } else {
                const exp_val: f64 = @floatFromInt(@divTrunc(position, 2));
                kl = 1.0;
                kr = math.pow(f64, lsf_scale, exp_val);
            }

            for (band.start..band.end) |i| {
                const m = left[i];
                left[i] = m * kl;
                right[i] = m * kr;
            }
        }

        self.counts[0] = 576;
        self.counts[1] = 576;
    }

    fn synthesize(
        self: *Self,
        info: *const GranuleChannel,
        header: ParsedFrameHeader,
        ch: usize,
        out: []f32,
    ) void {
        var reordered: [MAX_SAMPLES]f64 = undefined;
        const is_short = info.window_switching and info.block_type == 2;
        const xr: *[MAX_SAMPLES]f64 = if (is_short) blk: {
            const short_bands = &tables.SHORT_BANDS[header.rate_index];
            const first_short: usize = if (info.mixed) 3 else 0;
            const long_end: usize = if (info.mixed) 36 else 0;
            @memcpy(reordered[0..long_end], self.xr[ch][0..long_end]);
            for (first_short..13) |sfb| {
                const start: usize = short_bands[sfb];
                const width: usize = short_bands[sfb + 1] - short_bands[sfb];
                for (0..3) |w| {
                    for (0..width) |k| {
                        reordered[3 * (start + k) + w] = self.xr[ch][3 * start + w * width + k];
                    }
                }
            }
            break :blk &reordered;
        } else &self.xr[ch];

        // Alias reduction between long-block subbands (or first 2 subbands of mixed blocks).
        const alias_limit: usize = if (is_short) (if (info.mixed) 2 else 0) else 32;
        var sb: usize = 1;
        while (sb < alias_limit) : (sb += 1) {
            for (0..8) |i| {
                const lo = 18 * sb - 1 - i;
                const hi = 18 * sb + i;
                const a = xr[lo];
                const b = xr[hi];
                xr[lo] = a * tables.ALIAS_CS[i] - b * tables.ALIAS_CA[i];
                xr[hi] = b * tables.ALIAS_CS[i] + a * tables.ALIAS_CA[i];
            }
        }

        var subbands: [MAX_SAMPLES]f64 = undefined;
        var z: [36]f64 = undefined;
        var short_y: [12]f64 = undefined;
        const overlap = &self.overlap[ch];

        for (0..SBLIMIT) |s| {
            const base = s * 18;
            var silent = true;
            for (0..18) |k| {
                if (xr[base + k] != 0.0) {
                    silent = false;
                    break;
                }
            }

            const btype: u2 = if (info.window_switching and !(info.mixed and s < 2)) info.block_type else 0;
            if (silent) {
                @memset(&z, 0.0);
            } else if (btype == 2) {
                @memset(&z, 0.0);
                for (0..3) |w| {
                    for (0..12) |i| {
                        var sum: f64 = 0.0;
                        const row = i * 6;
                        for (0..6) |k| {
                            sum += xr[base + 3 * k + w] * tables.COS12[row + k];
                        }
                        short_y[i] = sum * tables.IMDCT_WIN_SHORT[i];
                    }
                    for (0..12) |i| {
                        z[6 + 6 * w + i] += short_y[i];
                    }
                }
            } else {
                const win: *const [36]f64 = switch (btype) {
                    0 => &tables.IMDCT_WIN_NORMAL,
                    1 => &tables.IMDCT_WIN_START,
                    3 => &tables.IMDCT_WIN_STOP,
                    2 => unreachable,
                };
                for (0..36) |i| {
                    var sum: f64 = 0.0;
                    const row = i * 18;
                    for (0..18) |k| {
                        sum += xr[base + k] * tables.COS36[row + k];
                    }
                    z[i] = sum * win[i];
                }
            }

            for (0..18) |i| {
                var sample = z[i] + overlap[base + i];
                overlap[base + i] = z[i + 18];
                if ((s & i & 1) != 0) sample = -sample;
                subbands[i * 32 + s] = sample;
            }
        }

        for (0..18) |t| {
            self.synthesisSlot(ch, subbands[t * 32 ..][0..32], out[t * 32 ..][0..32]);
        }
    }

    fn synthesisSlot(self: *Self, ch: usize, input: *const [32]f64, out: []f32) void {
        var x: [32]f64 = undefined;
        dct32(input, &x);

        const v = &self.history[ch];
        self.history_offset[ch] = (self.history_offset[ch] -% 64) & 1023;
        const o = self.history_offset[ch];

        for (0..16) |i| v[o + i] = x[i + 16];
        v[o + 16] = 0.0;
        for (17..48) |i| v[o + i] = -x[48 - i];
        for (48..64) |i| v[o + i] = -x[i - 48];

        for (0..32) |j| {
            var sum: f64 = 0.0;
            for (0..8) |m| {
                sum += tables.SYNTHESIS_WINDOW[j + 64 * m] * v[(o + 128 * m + j) & 1023];
                sum += tables.SYNTHESIS_WINDOW[j + 64 * m + 32] * v[(o + 128 * m + 96 + j) & 1023];
            }
            out[j] = @floatCast(sum);
        }
    }
};

fn isZeroSlice(slice: []const f64) bool {
    for (slice) |v| {
        if (v != 0.0) return false;
    }
    return true;
}

/// Fast DCT-II (Lee's halving) for N = 2, 4, 8, 16, 32.
fn dctN(comptime n: usize, x: *const [n]f64, y: *[n]f64) void {
    if (n == 1) {
        y[0] = x[0];
        return;
    }
    const h = n / 2;
    const coeff = switch (n) {
        2 => &tables.DCT_COEFF_2,
        4 => &tables.DCT_COEFF_4,
        8 => &tables.DCT_COEFF_8,
        16 => &tables.DCT_COEFF_16,
        32 => &tables.DCT_COEFF_32,
        else => @compileError("unsupported DCT size"),
    };
    var even_in: [h]f64 = undefined;
    var odd_in: [h]f64 = undefined;
    for (0..h) |k| {
        const p = x[k];
        const q = x[n - 1 - k];
        even_in[k] = p + q;
        odd_in[k] = (p - q) * coeff[k];
    }
    var even_out: [h]f64 = undefined;
    var odd_out: [h]f64 = undefined;
    dctN(h, &even_in, &even_out);
    dctN(h, &odd_in, &odd_out);

    for (0..h) |m| {
        y[2 * m] = even_out[m];
    }
    for (0..h - 1) |m| {
        y[2 * m + 1] = odd_out[m] + odd_out[m + 1];
    }
    y[n - 1] = odd_out[h - 1];
}

fn dct32(x: *const [32]f64, y: *[32]f64) void {
    dctN(32, x, y);
}

// ============================================================================
// Full-File MP3 Decoding (ID3v2/v1 skip, Xing/Info/VBRI skip, Gapless Trim)
// ============================================================================

const StreamInfo = struct {
    delay: usize = 0,
    padding: usize = 0,
    has_gapless: bool = false,
};

fn id3v2Length(bytes: []const u8, at: usize) usize {
    if (at + 10 > bytes.len or bytes[at] != 'I' or bytes[at + 1] != 'D' or bytes[at + 2] != '3') {
        return 0;
    }
    const size: usize = (@as(usize, bytes[at + 6] & 0x7F) << 21) |
        (@as(usize, bytes[at + 7] & 0x7F) << 14) |
        (@as(usize, bytes[at + 8] & 0x7F) << 7) |
        @as(usize, bytes[at + 9] & 0x7F);
    const footer: usize = if ((bytes[at + 5] & 0x10) != 0) 10 else 0;
    return 10 + size + footer;
}

fn skipId3v2(bytes: []const u8) usize {
    var at: usize = 0;
    while (at < bytes.len) {
        const len = id3v2Length(bytes, at);
        if (len == 0) break;
        if (at + len > bytes.len) return bytes.len;
        at += len;
    }
    return at;
}

fn sameStream(a: ParsedFrameHeader, b: ParsedFrameHeader) bool {
    return a.version == b.version and a.layer == b.layer and a.sample_rate == b.sample_rate;
}

fn confirmedHeader(bytes: []const u8, at: usize) ?ParsedFrameHeader {
    const hdr = parseFrameHeader(bytes, at) orelse return null;
    if (hdr.frame_length == 0) return null;
    const next = at + hdr.frame_length;
    if (next > bytes.len) return null;
    if (next + 4 > bytes.len) return hdr;
    const following = parseFrameHeader(bytes, next) orelse return null;
    return if (sameStream(hdr, following)) hdr else null;
}

fn findFirstFrame(bytes: []const u8, start: usize) ?struct { at: usize, header: ParsedFrameHeader } {
    const limit = @min(if (bytes.len >= 4) bytes.len - 4 else 0, start + SEARCH_LIMIT);
    var at = start;
    while (at <= limit and at + 4 <= bytes.len) : (at += 1) {
        if (bytes[at] != 0xFF) continue;
        if (confirmedHeader(bytes, at)) |hdr| {
            return .{ .at = at, .header = hdr };
        }
    }
    return null;
}

fn isLameTag(tag: []const u8) bool {
    if (tag.len < 4) return false;
    return std.mem.eql(u8, tag[0..4], "LAME") or
        std.mem.eql(u8, tag[0..4], "Lavc") or
        std.mem.eql(u8, tag[0..4], "Lavf") or
        std.mem.eql(u8, tag[0..4], "L3.9");
}

fn readInfoFrame(frame: []const u8, header: ParsedFrameHeader) ?StreamInfo {
    if (frame.len >= 40 and std.mem.eql(u8, frame[36..40], "VBRI")) {
        return StreamInfo{};
    }
    const side_len = sideInfoLength(header);
    const offsets = [2]usize{
        4 + side_len,
        4 + (if (header.has_crc) @as(usize, 2) else 0) + side_len,
    };

    var at: usize = 0;
    var found = false;
    for (offsets) |cand| {
        if (cand + 4 <= frame.len and
            (std.mem.eql(u8, frame[cand .. cand + 4], "Xing") or
                std.mem.eql(u8, frame[cand .. cand + 4], "Info")))
        {
            at = cand;
            found = true;
            break;
        }
    }
    if (!found) return null;

    if (at + 8 > frame.len) return StreamInfo{};
    const flags = std.mem.readInt(u32, frame[at + 4 ..][0..4], .big);
    var p = at + 8;
    if ((flags & 1) != 0) p += 4;
    if ((flags & 2) != 0) p += 4;
    if ((flags & 4) != 0) p += 100;
    if ((flags & 8) != 0) p += 4;

    if (p + 24 > frame.len or !isLameTag(frame[p .. p + 4])) {
        return StreamInfo{};
    }
    const delay: usize = (@as(usize, frame[p + 21]) << 4) | (@as(usize, frame[p + 22]) >> 4);
    const padding: usize = (@as(usize, frame[p + 22] & 0x0F) << 8) | @as(usize, frame[p + 23]);
    return StreamInfo{
        .delay = delay,
        .padding = padding,
        .has_gapless = true,
    };
}

const pcm_output = @import("../core/pcm_sink.zig");

const FrameCursor = struct {
    data: []const u8,
    header: ParsedFrameHeader,
    synced: bool = true,

    fn next(self: *FrameCursor) !?[]const u8 {
        while (self.data.len >= 4) {
            const hdr = if (self.synced) parseFrameHeader(self.data, 0) else confirmedHeader(self.data, 0);
            if (hdr) |h| {
                if (h.frame_length > 0 and sameStream(h, self.header)) {
                    if (h.frame_length > self.data.len) return null;
                    const frame = self.data[0..h.frame_length];
                    self.data = self.data[h.frame_length..];
                    self.synced = true;
                    return frame;
                }
            }
            self.synced = false;
            self.data = self.data[1..];
        }
        return null;
    }
};

/// Decode a complete MP3 byte buffer (with ID3v2/v1, Xing/Info/VBRI, gapless trim)
/// into an interleaved `.f32le` `AudioFrame`.
pub fn decodeAll(allocator: Allocator, data: []const u8) !AudioFrame {
    return pcm_output.collect(allocator, data, decodeAllTo);
}

pub fn decodeAllTo(allocator: Allocator, data: []const u8, sink: pcm_output.Sink) !pcm_output.Format {
    const start = skipId3v2(data);
    var audio_end = data.len;
    if (audio_end >= start + 128 and std.mem.eql(u8, data[audio_end - 128 ..][0..3], "TAG")) {
        audio_end -= 128;
    }

    const audio_slice = data[0..audio_end];
    const first = findFirstFrame(audio_slice, start) orelse return AudioError.SyncLost;
    if (first.header.layer != 3) return AudioError.UnsupportedCodec;

    var frames = FrameCursor{ .data = audio_slice[first.at..], .header = first.header };
    return decodeFrames(allocator, &frames, first.header, sink);
}

const ReaderCursor = struct {
    input: *std.Io.Reader,
    header: ParsedFrameHeader,
    frame: [4096]u8 = undefined,

    fn next(self: *ReaderCursor) !?[]const u8 {
        if (!try @import("../core/encoded.zig").more(self.input)) return null;
        const bytes = try self.input.peek(4);
        if (std.mem.eql(u8, bytes[0..3], "TAG")) {
            try self.input.discardAll(128);
            return null;
        }
        const h = parseFrameHeader(bytes, 0) orelse return AudioError.SyncLost;
        if (!sameStream(h, self.header) or h.frame_length < 4 or h.frame_length > self.frame.len) return AudioError.InvalidFrameData;
        const frame = self.frame[0..h.frame_length];
        try self.input.readSliceAll(frame);
        return frame;
    }
};

pub fn decodeReader(allocator: Allocator, input: *std.Io.Reader, sink: pcm_output.Sink) !pcm_output.Format {
    const first = parseFrameHeader(try input.peek(4), 0) orelse return AudioError.SyncLost;
    if (first.layer != 3) return AudioError.UnsupportedCodec;
    var frames = ReaderCursor{ .input = input, .header = first };
    return decodeFrames(allocator, &frames, first, sink);
}

fn decodeFrames(allocator: Allocator, frames: anytype, header: ParsedFrameHeader, sink: pcm_output.Sink) !pcm_output.Format {
    const format = pcm_output.Format{ .channels = header.channels, .sample_rate = header.sample_rate };
    var trim = pcm_output.Trim{ .skip = DECODER_DELAY };
    var packet = try frames.next() orelse return AudioError.InvalidFrameData;
    // LAME padding is a 12-bit frame count. Delay just that suffix instead
    // of counting every packet before allowing the first callback.
    var suffix: usize = 0;
    if (readInfoFrame(packet, header)) |info| {
        if (info.has_gapless) {
            trim.skip += info.delay;
            suffix = (info.padding -| DECODER_DELAY) * format.channels;
        }
        packet = try frames.next() orelse return AudioError.TruncatedData;
    }
    const tail = try allocator.alloc(f32, if (suffix == 0) 0 else suffix + 2304);
    defer allocator.free(tail);
    var held: usize = 0;
    var decoder = try Mp3Decoder.init(allocator, header.raw_header);
    defer decoder.deinit();
    const stream_channels = format.channels;
    var frame_pcm: [1152 * 2]f32 = undefined;
    var damaged: usize = 0;
    var i: usize = 0;
    while (true) : (i += 1) {
        const frm = packet;
        const frm_hdr = parseFrameHeader(frm, 0) orelse header;
        const frm_ch: usize = frm_hdr.channels;
        const frm_samples: usize = frm_hdr.samples;

        const written = decoder.decodeFrame(frm, &frame_pcm) catch |e| switch (e) {
            AudioError.InvalidBitstream,
            AudioError.InvalidFrameData,
            AudioError.TruncatedData,
            AudioError.UnsupportedFormat,
            => blk: {
                damaged += 1;
                const max_damaged = @max(@as(usize, 3), (i + 1) / 20);
                if (damaged > max_damaged) return AudioError.DecodingFailed;
                @memset(frame_pcm[0 .. frm_samples * frm_ch], 0.0);
                break :blk frm_samples * frm_ch;
            },
            else => return e,
        };

        const decoded_samples = written / frm_ch;
        if (frm_ch == 2 and stream_channels == 1) {
            for (0..decoded_samples) |idx| {
                frame_pcm[idx] = (frame_pcm[idx * 2] + frame_pcm[idx * 2 + 1]) * 0.5;
            }
        } else if (frm_ch == 1 and stream_channels == 2) {
            var idx = decoded_samples;
            while (idx > 0) {
                idx -= 1;
                const v = frame_pcm[idx];
                frame_pcm[idx * 2] = v;
                frame_pcm[idx * 2 + 1] = v;
            }
        }
        const samples = trim.apply(frame_pcm[0 .. decoded_samples * stream_channels], stream_channels);
        if (suffix == 0) {
            try sink.write(samples, format);
        } else {
            @memcpy(tail[held..][0..samples.len], samples);
            held += samples.len;
            const ready = held -| suffix;
            try sink.write(tail[0..ready], format);
            held -= ready;
            std.mem.copyForwards(f32, tail[0..held], tail[ready..][0..held]);
        }
        packet = try frames.next() orelse break;
    }
    return format;
}

// ============================================================================
// Tests
// ============================================================================

test "BitStream readBits" {
    const data = [_]u8{ 0b10110101, 0b11001100 };
    var bs = BitStream.init(&data);

    try std.testing.expectEqual(@as(u32, 0b101), try bs.readBits(3));
    try std.testing.expectEqual(@as(u32, 0b10101), try bs.readBits(5));
    try std.testing.expectEqual(@as(u32, 0b11001), try bs.readBits(5));
}

test "Mp3Decoder init" {
    const allocator = std.testing.allocator;

    const header = Mp3FrameHeader{
        .version = .mpeg1,
        .layer = .layer3,
        .has_crc = false,
        .bitrate_index = 9, // 128 kbps
        .sample_rate_index = 0, // 44.1 kHz
        .padding = false,
        .private = false,
        .channel_mode = .stereo,
        .mode_extension = 0,
        .copyright = false,
        .original = true,
        .emphasis = .none,
    };

    var decoder = try Mp3Decoder.init(allocator, header);
    defer decoder.deinit();

    try std.testing.expectEqual(@as(u32, 44100), decoder.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), decoder.channels);
}

test "Mp3Decoder silent MPEG-1 Layer III frame decode" {
    const allocator = std.testing.allocator;

    // 128 kbps, 44.1 kHz, MPEG-1 Layer III, stereo, no CRC -> 417 bytes
    var frame: [417]u8 = @splat(0);
    frame[0] = 0xFF;
    frame[1] = 0xFB;
    frame[2] = 0x90;
    frame[3] = 0x00;

    const hdr = parseFrameHeader(&frame, 0).?;
    try std.testing.expectEqual(@as(usize, 417), hdr.frame_length);
    try std.testing.expectEqual(@as(usize, 1152), hdr.samples);

    var decoder = try Mp3Decoder.init(allocator, hdr.raw_header);
    defer decoder.deinit();

    var pcm: [1152 * 2]f32 = undefined;
    const written = try decoder.decodeFrame(&frame, &pcm);
    try std.testing.expectEqual(@as(usize, 1152 * 2), written);
    for (pcm[0..written]) |s| {
        try std.testing.expectEqual(@as(f32, 0.0), s);
    }
}

test "Mp3BitReader and Huffman tree lookup" {
    // Table 1: value 0 -> code 1 (1 bit), value 16 -> code 01 (2 bits), value 1 -> code 001 (3 bits), value 17 -> code 000 (3 bits)
    const bits = [_]u8{ 0b1_01_001_00, 0b0_0000000 };
    var reader = Mp3BitReader.init(&bits);
    const tree1 = tables.getPairTree(1).?;
    try std.testing.expectEqual(@as(u8, 0), try decodeTree(tree1, &reader));
    try std.testing.expectEqual(@as(u8, 16), try decodeTree(tree1, &reader));
    try std.testing.expectEqual(@as(u8, 1), try decodeTree(tree1, &reader));
    try std.testing.expectEqual(@as(u8, 17), try decodeTree(tree1, &reader));
}
