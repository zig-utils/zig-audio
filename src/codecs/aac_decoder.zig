// Home Audio Library - Full AAC-LC & M4A Decoder
// Spec-compliant ISO/IEC 14496-3 AAC-LC decoder (ADTS & raw MP4 access units)
// plus MP4/M4A container sample extraction (AAC, ALAC, and raw PCM).

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;

const aac = @import("../formats/aac.zig");
const AdtsHeader = aac.AdtsHeader;
const AudioObjectType = aac.AudioObjectType;

const frame_mod = @import("../core/frame.zig");
const AudioFrame = frame_mod.AudioFrame;

const err_mod = @import("../core/error.zig");
const AudioError = err_mod.AudioError;

const tables = @import("aac_tables.zig");

// ============================================================================
// Constants
// ============================================================================

const MAX_CHANNELS = 8;
pub const FRAME_LEN_LONG = 1024;
const FRAME_LEN_SHORT = 128;
const MAX_WINDOWS = 8;
const MAX_SFB_LONG = 51;
const MAX_SFB_SHORT = 15;
const MAX_BANDS_TOTAL = 128; // max 8 groups * 15 sfb = 120
const MAX_TNS_FILTERS = 3;
const MAX_TNS_ORDER = 12;

const ONLY_LONG_SEQUENCE: u2 = 0;
const LONG_START_SEQUENCE: u2 = 1;
const EIGHT_SHORT_SEQUENCE: u2 = 2;
const LONG_STOP_SEQUENCE: u2 = 3;

const ZERO_HCB: u8 = 0;
const ESC_HCB: u8 = 11;
const NOISE_HCB: u8 = 13;
const INTENSITY_HCB2: u8 = 14;
const INTENSITY_HCB: u8 = 15;

const ID_SCE: u32 = 0;
const ID_CPE: u32 = 1;
const ID_CCE: u32 = 2;
const ID_LFE: u32 = 3;
const ID_DSE: u32 = 4;
const ID_PCE: u32 = 5;
const ID_FIL: u32 = 6;
const ID_END: u32 = 7;

// ============================================================================
// Bitstream Reader (MSB-first)
// ============================================================================

const BitReader = struct {
    data: []const u8,
    position: usize,
    end: usize,

    fn init(data: []const u8) BitReader {
        return .{
            .data = data,
            .position = 0,
            .end = data.len * 8,
        };
    }

    fn bitsRemaining(self: *const BitReader) usize {
        return self.end -| self.position;
    }

    fn bit(self: *BitReader) !u1 {
        if (self.position >= self.end) return AudioError.TruncatedData;
        const byte = self.data[self.position >> 3];
        const shift: u3 = @intCast(7 - (self.position & 7));
        self.position += 1;
        return @truncate(byte >> shift);
    }

    fn read(self: *BitReader, count: u6) !u32 {
        if (count == 0) return 0;
        if (self.position + count > self.end) return AudioError.TruncatedData;
        var value: u32 = 0;
        var remaining: usize = count;
        while (remaining > 0) {
            const offset: usize = self.position & 7;
            const take: usize = @min(remaining, 8 - offset);
            const byte: u32 = self.data[self.position >> 3];
            const shift: u5 = @intCast(8 - offset - take);
            const mask: u32 = (@as(u32, 1) << @intCast(take)) - 1;
            const bits = (byte >> shift) & mask;
            value = (value << @intCast(take)) | bits;
            self.position += take;
            remaining -= take;
        }
        return value;
    }

    fn skip(self: *BitReader, count: usize) !void {
        if (self.position + count > self.end) return AudioError.TruncatedData;
        self.position += count;
    }

    fn byteAlign(self: *BitReader) void {
        self.position = (self.position + 7) & ~@as(usize, 7);
    }
};

// ============================================================================
// AudioSpecificConfig Parser (ISO/IEC 14496-3 section 1.6)
// ============================================================================

pub const ParsedAudioSpecificConfig = struct {
    audio_object_type: u8,
    sampling_frequency_index: u8,
    sampling_frequency: u32,
    channel_configuration: u8,
    channels: u8,
    frame_length_flag: bool = false,
    depends_on_core_coder: bool = false,
    extension_flag: bool = false,
    sbr_present: bool = false,
    ps_present: bool = false,
    extension_audio_object_type: u8 = 0,
    extension_sampling_frequency_index: u8 = 0,
    extension_sampling_frequency: u32 = 0,
};

fn readAscObjectType(reader: *BitReader) u8 {
    const value = reader.read(5) catch return 0;
    if (value == 31) {
        const ext = reader.read(6) catch return 31;
        return @intCast(32 + ext);
    }
    return @intCast(value);
}

fn readAscSamplingFrequency(reader: *BitReader) struct { index: u8, frequency: u32 } {
    const index: u8 = @intCast(reader.read(4) catch return .{ .index = 0, .frequency = 0 });
    if (index == 15) {
        const freq = reader.read(24) catch 0;
        return .{ .index = 15, .frequency = freq };
    }
    const freq: u32 = if (index < tables.SAMPLE_RATES.len) tables.SAMPLE_RATES[index] else 0;
    return .{ .index = index, .frequency = freq };
}

pub fn parseAudioSpecificConfig(data: []const u8) !ParsedAudioSpecificConfig {
    if (data.len < 2) return AudioError.TruncatedData;
    var reader = BitReader.init(data);

    var aot = readAscObjectType(&reader);
    const sr = readAscSamplingFrequency(&reader);
    const ch_cfg: u8 = @intCast(reader.read(4) catch 0);

    var cfg = ParsedAudioSpecificConfig{
        .audio_object_type = aot,
        .sampling_frequency_index = sr.index,
        .sampling_frequency = sr.frequency,
        .channel_configuration = ch_cfg,
        .channels = if (ch_cfg < tables.CHANNEL_CONFIGS.len) tables.CHANNEL_CONFIGS[ch_cfg] else ch_cfg,
    };

    // Explicit HE-AAC (SBR = 5, PS = 29)
    if (aot == 5 or aot == 29) {
        cfg.extension_audio_object_type = aot;
        cfg.sbr_present = true;
        if (aot == 29) cfg.ps_present = true;
        const ext_sr = readAscSamplingFrequency(&reader);
        cfg.extension_sampling_frequency_index = ext_sr.index;
        cfg.extension_sampling_frequency = ext_sr.frequency;
        aot = readAscObjectType(&reader);
        cfg.audio_object_type = aot;
        if (aot == 22) {
            _ = reader.read(4) catch {};
        }
    }

    // GASpecificConfig for GA object types
    const is_ga = switch (aot) {
        1, 2, 3, 4, 6, 7, 17, 19, 20, 21, 22, 23 => true,
        else => false,
    };
    if (is_ga and reader.bitsRemaining() >= 3) {
        cfg.frame_length_flag = (reader.read(1) catch 0) == 1;
        cfg.depends_on_core_coder = (reader.read(1) catch 0) == 1;
        if (cfg.depends_on_core_coder) {
            _ = reader.read(14) catch {};
        }
        cfg.extension_flag = (reader.read(1) catch 0) == 1;
    }

    // Implicit SBR/PS trailing sync word
    if (reader.bitsRemaining() >= 11) {
        const sync = reader.read(11) catch 0;
        if (sync == 0x2B7) {
            const ext_type = readAscObjectType(&reader);
            cfg.extension_audio_object_type = ext_type;
            if (ext_type == 5 or ext_type == 29) {
                cfg.sbr_present = (reader.read(1) catch 0) == 1;
                if (cfg.sbr_present) {
                    const ext_sr = readAscSamplingFrequency(&reader);
                    cfg.extension_sampling_frequency_index = ext_sr.index;
                    cfg.extension_sampling_frequency = ext_sr.frequency;
                }
                if (ext_type == 29) {
                    cfg.ps_present = (reader.read(1) catch 0) == 1;
                } else if (cfg.sbr_present and reader.bitsRemaining() >= 12) {
                    const ps_sync = reader.read(11) catch 0;
                    if (ps_sync == 0x548) {
                        cfg.ps_present = (reader.read(1) catch 0) == 1;
                    }
                }
            }
        }
    }

    return cfg;
}

// ============================================================================
// Internal AAC-LC Decoder Structures
// ============================================================================

const IcsInfo = struct {
    window_sequence: u2,
    window_shape: u1,
    max_sfb: u8,
    num_groups: usize,
    group_lengths: [MAX_WINDOWS]u8,
    windows: u8, // 1 or 8
    swb_offsets: []const u16,
    band_count: usize,
};

const TnsFilter = struct {
    start: usize,
    end: usize,
    direction: u1,
    order: usize,
    lpc: [MAX_TNS_ORDER + 1]f64,
};

const TnsWindowFilters = struct {
    count: usize,
    filters: [MAX_TNS_FILTERS]TnsFilter,
};

const TnsData = struct {
    present: bool,
    windows: [MAX_WINDOWS]TnsWindowFilters,
};

const PulseData = struct {
    count: usize,
    start: usize,
    offsets: [4]u8,
    amplitudes: [4]u8,
};

const ChannelStream = struct {
    info: IcsInfo,
    codebooks: [MAX_BANDS_TOTAL]u8,
    scales: [MAX_BANDS_TOTAL]i32,
    spectrum: [FRAME_LEN_LONG]f32,
    tns: TnsData,
};

const ChannelState = struct {
    overlap: [FRAME_LEN_LONG]f32,
    previous_shape: u1,

    fn init() ChannelState {
        return .{
            .overlap = @splat(0),
            .previous_shape = 0,
        };
    }
};

// ============================================================================
// Huffman Decoding
// ============================================================================

fn readSymbol(bits: *BitReader, tree: *const tables.HuffmanTree) !usize {
    var node: usize = 0;
    while (true) {
        const b: usize = try bits.bit();
        const next = tree.nodes[2 * node + b];
        if (next < 0) return @intCast(-next - 1);
        if (next == 0) return AudioError.InvalidBitstream;
        node = @intCast(next);
    }
}

fn readSpectralBand(
    bits: *BitReader,
    codebook: u8,
    runtime: *const tables.AacRuntimeTables,
    out: *[FRAME_LEN_LONG]i32,
    base: usize,
    width: usize,
) !void {
    const layout = tables.SPECTRAL_LAYOUT[codebook] orelse return AudioError.InvalidBitstream;
    const tree = &runtime.spectral_trees[codebook];
    const dim: usize = layout.dimension;
    const modulo: usize = layout.modulo;

    var k: usize = 0;
    while (k < width) : (k += dim) {
        const index = try readSymbol(bits, tree);
        var values: [4]i32 = @splat(0);
        if (dim == 4) {
            values[0] = @intCast(index / 27);
            values[1] = @intCast((index / 9) % 3);
            values[2] = @intCast((index / 3) % 3);
            values[3] = @intCast(index % 3);
        } else {
            values[0] = @intCast(index / modulo);
            values[1] = @intCast(index % modulo);
        }

        for (0..dim) |i| {
            var v = values[i] - layout.offset;
            if (layout.is_unsigned and v != 0) {
                if ((try bits.bit()) == 1) v = -v;
            }
            values[i] = v;
        }

        if (codebook == ESC_HCB) {
            for (0..2) |i| {
                if (values[i] == 16 or values[i] == -16) {
                    var exponent: u6 = 4;
                    while ((try bits.bit()) == 1) {
                        exponent += 1;
                        if (exponent > 12) return AudioError.InvalidBitstream;
                    }
                    const extra = try bits.read(exponent);
                    const magnitude: i32 = (@as(i32, 1) << @intCast(exponent)) + @as(i32, @intCast(extra));
                    values[i] = if (values[i] < 0) -magnitude else magnitude;
                }
            }
        }

        for (0..dim) |i| {
            const v = values[i];
            if (v > 8191 or v < -8191) return AudioError.InvalidBitstream;
            if (base + k + i < FRAME_LEN_LONG) {
                out[base + k + i] = v;
            }
        }
    }
}

// ============================================================================
// Stereo Processing (M/S & Intensity Stereo)
// ============================================================================

fn applyStereo(
    left: *ChannelStream,
    right: *ChannelStream,
    ms_mask_present: u32,
    ms_used: *const [MAX_BANDS_TOTAL]u1,
) void {
    const info = &left.info;
    const is_long = info.windows == 1;
    var window: usize = 0;

    for (0..info.num_groups) |g| {
        const group_len = info.group_lengths[g];
        for (0..info.max_sfb) |sfb| {
            const band = g * info.max_sfb + sfb;
            const right_cb = right.codebooks[band];
            const left_cb = left.codebooks[band];
            const used = (ms_mask_present == 2) or (ms_mask_present == 1 and ms_used[band] == 1);
            const is_intensity = (right_cb == INTENSITY_HCB) or (right_cb == INTENSITY_HCB2);

            for (0..group_len) |w| {
                const base = (window + w) * (if (is_long) @as(usize, FRAME_LEN_LONG) else @as(usize, FRAME_LEN_SHORT));
                const from = base + info.swb_offsets[sfb];
                const to = base + info.swb_offsets[sfb + 1];

                if (is_intensity) {
                    const cb_sign: f64 = if (right_cb == INTENSITY_HCB) 1.0 else -1.0;
                    const ms_sign: f64 = if (ms_mask_present == 1 and used) -1.0 else 1.0;
                    const scale = cb_sign * ms_sign * @exp2(-0.25 * @as(f64, @floatFromInt(right.scales[band])));
                    for (from..to) |k| {
                        right.spectrum[k] = @floatCast(@as(f64, left.spectrum[k]) * scale);
                    }
                } else if (used and left_cb != NOISE_HCB and right_cb != NOISE_HCB) {
                    for (from..to) |k| {
                        const mid = left.spectrum[k];
                        const side = right.spectrum[k];
                        left.spectrum[k] = mid + side;
                        right.spectrum[k] = mid - side;
                    }
                }
            }
        }
        window += group_len;
    }
}

// ============================================================================
// Temporal Noise Shaping (TNS)
// ============================================================================

fn tnsLpc(coefficients: []const i32, resolution_bits: u32, lpc_out: *[MAX_TNS_ORDER + 1]f64) void {
    const half: f64 = @floatFromInt(@as(u32, 1) << @intCast(resolution_bits - 1));
    const positive = (half - 0.5) / (math.pi / 2.0);
    const negative = (half + 0.5) / (math.pi / 2.0);
    const order = coefficients.len;

    var scratch: [MAX_TNS_ORDER + 1]f64 = @splat(0);
    lpc_out.* = @splat(0);
    lpc_out[0] = 1.0;

    for (1..order + 1) |m| {
        const value = coefficients[m - 1];
        const denom = if (value >= 0) positive else negative;
        const reflection = @sin(@as(f64, @floatFromInt(value)) / denom);
        for (1..m) |i| {
            scratch[i] = lpc_out[i] + reflection * lpc_out[m - i];
        }
        for (1..m) |i| {
            lpc_out[i] = scratch[i];
        }
        lpc_out[m] = reflection;
    }
}

fn applyTnsFilter(spectrum: *[FRAME_LEN_LONG]f32, offset: usize, filt: *const TnsFilter) void {
    const order = filt.order;
    if (order == 0 or filt.end <= filt.start) return;
    const start = offset + filt.start;
    const end = offset + filt.end;
    if (end > FRAME_LEN_LONG) return;

    var state: [MAX_TNS_ORDER]f64 = @splat(0);
    const count = end - start;
    var k: usize = if (filt.direction == 1) end - 1 else start;

    for (0..count) |_| {
        var y: f64 = spectrum[k];
        for (0..order) |i| {
            y -= state[i] * filt.lpc[i + 1];
        }
        var i: usize = order - 1;
        while (i > 0) : (i -= 1) {
            state[i] = state[i - 1];
        }
        state[0] = y;
        spectrum[k] = @floatCast(y);

        if (filt.direction == 1) {
            if (k == 0) break;
            k -= 1;
        } else {
            k += 1;
        }
    }
}

fn skipProgramConfig(bits: *BitReader) !void {
    try bits.skip(4 + 2 + 4);
    const front = try bits.read(4);
    const side = try bits.read(4);
    const back = try bits.read(4);
    const lfe = try bits.read(2);
    const assoc = try bits.read(3);
    const cc = try bits.read(4);
    if ((try bits.bit()) == 1) try bits.skip(4);
    if ((try bits.bit()) == 1) try bits.skip(4);
    if ((try bits.bit()) == 1) try bits.skip(3);
    try bits.skip(@as(usize, front + side + back) * 5 + @as(usize, lfe) * 4 + @as(usize, assoc) * 4 + @as(usize, cc) * 5);
    bits.byteAlign();
    const comment_len = try bits.read(8);
    try bits.skip(@as(usize, comment_len) * 8);
}

// ============================================================================
// AAC-LC Decoder
// ============================================================================

pub const AacDecoder = struct {
    allocator: Allocator,

    // Configuration
    sample_rate: u32,
    channels: u8,
    profile: AudioObjectType,
    sample_rate_index: usize,

    // Heap-allocated tables (Huffman trees, POW43, windows, IMDCT plans)
    runtime: *tables.AacRuntimeTables,

    // Per-channel overlap-add state
    channel_states: [MAX_CHANNELS]ChannelState,
    noise_seed: i32,

    const Self = @This();

    pub fn init(allocator: Allocator, sample_rate: u32, channels: u8, profile: AudioObjectType) !Self {
        const runtime = try allocator.create(tables.AacRuntimeTables);
        runtime.initInto();

        const sr_idx = tables.sampleRateIndex(sample_rate) orelse blk: {
            // Pick closest standard rate index if a non-standard rate is passed
            var best_idx: usize = 4; // 44100 default
            var best_diff: u64 = math.maxInt(u64);
            for (tables.SAMPLE_RATES[0..12], 0..) |rate, idx| {
                const diff: u64 = if (rate >= sample_rate) rate - sample_rate else sample_rate - rate;
                if (diff < best_diff) {
                    best_diff = diff;
                    best_idx = idx;
                }
            }
            break :blk best_idx;
        };

        var states: [MAX_CHANNELS]ChannelState = undefined;
        for (0..MAX_CHANNELS) |i| {
            states[i] = ChannelState.init();
        }

        return Self{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .channels = channels,
            .profile = profile,
            .sample_rate_index = @min(sr_idx, 11),
            .runtime = runtime,
            .channel_states = states,
            .noise_seed = 0x1F2E3D4C,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.destroy(self.runtime);
    }

    pub fn reset(self: *Self) void {
        for (0..MAX_CHANNELS) |i| {
            self.channel_states[i] = ChannelState.init();
        }
        self.noise_seed = 0x1F2E3D4C;
    }

    /// Decode one AAC frame (ADTS or raw access unit) into interleaved f32 samples.
    /// Returns total samples written (samples_per_channel * decoded_channels).
    pub fn decodeFrame(self: *Self, frame_data: []const u8, output: []f32) !usize {
        if (frame_data.len == 0) return 0;
        const raw = stripAdtsIfExact(frame_data);

        var ch_bufs: [MAX_CHANNELS][FRAME_LEN_LONG]f32 = undefined;
        const ch_count = try self.decodeRawBlock(raw, &ch_bufs);
        if (ch_count == 0) return 0;

        const total_samples = FRAME_LEN_LONG * ch_count;
        const limit = @min(output.len, total_samples);
        var out_idx: usize = 0;
        for (0..FRAME_LEN_LONG) |s| {
            for (0..ch_count) |ch| {
                if (out_idx >= limit) return out_idx;
                output[out_idx] = ch_bufs[ch][s];
                out_idx += 1;
            }
        }
        return out_idx;
    }

    /// Decode one raw_data_block into planar channel buffers (each 1024 samples in -1..1).
    /// Returns the number of channels produced.
    pub fn decodeRawBlock(self: *Self, raw_data: []const u8, out_channels: *[MAX_CHANNELS][FRAME_LEN_LONG]f32) !usize {
        var bits = BitReader.init(raw_data);
        var channel: usize = 0;

        while (true) {
            const id = try bits.read(3);
            if (id == ID_END) break;

            switch (id) {
                ID_SCE, ID_LFE => {
                    try bits.skip(4); // element_instance_tag
                    var stream: ChannelStream = undefined;
                    try self.readChannelStream(&bits, null, &stream);
                    if (channel < MAX_CHANNELS) {
                        self.synthesize(&stream, channel, &out_channels[channel]);
                        channel += 1;
                    }
                },
                ID_CPE => {
                    try bits.skip(4); // element_instance_tag
                    const common_window = try bits.bit();
                    var shared_info: IcsInfo = undefined;
                    var has_shared = false;
                    var ms_mask_present: u32 = 0;
                    var ms_used: [MAX_BANDS_TOTAL]u1 = @splat(0);

                    if (common_window == 1) {
                        shared_info = try self.readIcsInfo(&bits);
                        has_shared = true;
                        ms_mask_present = try bits.read(2);
                        if (ms_mask_present == 1) {
                            const total_bands = shared_info.num_groups * shared_info.max_sfb;
                            for (0..total_bands) |i| {
                                ms_used[i] = try bits.bit();
                            }
                        }
                    }

                    var left: ChannelStream = undefined;
                    var right: ChannelStream = undefined;
                    try self.readChannelStream(&bits, if (has_shared) &shared_info else null, &left);
                    try self.readChannelStream(&bits, if (has_shared) &shared_info else null, &right);

                    if (common_window == 1) {
                        applyStereo(&left, &right, ms_mask_present, &ms_used);
                    }

                    if (channel < MAX_CHANNELS) {
                        self.synthesize(&left, channel, &out_channels[channel]);
                        channel += 1;
                    }
                    if (channel < MAX_CHANNELS) {
                        self.synthesize(&right, channel, &out_channels[channel]);
                        channel += 1;
                    }
                },
                ID_CCE => return AudioError.UnsupportedFormat,
                ID_DSE => {
                    try bits.skip(4);
                    const align_flag = try bits.bit();
                    var count = try bits.read(8);
                    if (count == 255) count += try bits.read(8);
                    if (align_flag == 1) bits.byteAlign();
                    try bits.skip(@as(usize, count) * 8);
                },
                ID_PCE => {
                    try skipProgramConfig(&bits);
                },
                ID_FIL => {
                    var count = try bits.read(4);
                    if (count == 15) count = count + (try bits.read(8)) - 1;
                    try bits.skip(@as(usize, count) * 8);
                },
                else => return AudioError.InvalidBitstream,
            }
        }

        return channel;
    }

    fn readIcsInfo(self: *const Self, bits: *BitReader) !IcsInfo {
        try bits.skip(1); // ics_reserved_bit
        const window_sequence: u2 = @intCast(try bits.read(2));
        const window_shape: u1 = try bits.bit();

        if (window_sequence == EIGHT_SHORT_SEQUENCE) {
            const max_sfb: u8 = @intCast(try bits.read(4));
            const grouping = try bits.read(7);
            var group_lengths: [MAX_WINDOWS]u8 = @splat(0);
            var num_groups: usize = 1;
            group_lengths[0] = 1;
            var i: usize = 7;
            while (i > 0) {
                i -= 1;
                if (((grouping >> @intCast(i)) & 1) != 0) {
                    group_lengths[num_groups - 1] += 1;
                } else {
                    group_lengths[num_groups] = 1;
                    num_groups += 1;
                }
            }
            const swb_offsets = tables.SWB_OFFSETS_SHORT[self.sample_rate_index];
            const band_count = swb_offsets.len - 1;
            if (max_sfb > band_count) return AudioError.InvalidBitstream;
            return IcsInfo{
                .window_sequence = window_sequence,
                .window_shape = window_shape,
                .max_sfb = max_sfb,
                .num_groups = num_groups,
                .group_lengths = group_lengths,
                .windows = 8,
                .swb_offsets = swb_offsets,
                .band_count = band_count,
            };
        }

        const max_sfb: u8 = @intCast(try bits.read(6));
        if ((try bits.bit()) == 1) {
            // Predictor data (Main / LTP profiles) not supported in AAC-LC
            return AudioError.UnsupportedFormat;
        }
        const swb_offsets = tables.SWB_OFFSETS_LONG[self.sample_rate_index];
        const band_count = swb_offsets.len - 1;
        if (max_sfb > band_count) return AudioError.InvalidBitstream;

        var group_lengths: [MAX_WINDOWS]u8 = @splat(0);
        group_lengths[0] = 1;
        return IcsInfo{
            .window_sequence = window_sequence,
            .window_shape = window_shape,
            .max_sfb = max_sfb,
            .num_groups = 1,
            .group_lengths = group_lengths,
            .windows = 1,
            .swb_offsets = swb_offsets,
            .band_count = band_count,
        };
    }

    fn readChannelStream(self: *Self, bits: *BitReader, shared: ?*const IcsInfo, out: *ChannelStream) !void {
        const global_gain: i32 = @intCast(try bits.read(8));
        out.info = if (shared) |s| s.* else try self.readIcsInfo(bits);
        const info = &out.info;
        const is_long = info.windows == 1;
        const total_bands = info.num_groups * info.max_sfb;

        // 1. Section data
        out.codebooks = @splat(0);
        const section_bits: u6 = if (is_long) 5 else 3;
        const escape: u32 = (@as(u32, 1) << @intCast(section_bits)) - 1;
        for (0..info.num_groups) |g| {
            var k: usize = 0;
            while (k < info.max_sfb) {
                const cb: u8 = @intCast(try bits.read(4));
                if (cb == 12) return AudioError.InvalidBitstream;
                var length: usize = 0;
                while (true) {
                    const inc = try bits.read(section_bits);
                    length += inc;
                    if (inc != escape) break;
                }
                if (k + length > info.max_sfb) return AudioError.InvalidBitstream;
                @memset(out.codebooks[g * info.max_sfb + k .. g * info.max_sfb + k + length], cb);
                k += length;
            }
        }

        // 2. Scale factors, intensity stereo positions, and PNS noise energies
        out.scales = @splat(0);
        var sf: i32 = global_gain;
        var intensity: i32 = 0;
        var noise: i32 = global_gain - 90;
        var first_noise = true;

        for (0..total_bands) |i| {
            const cb = out.codebooks[i];
            if (cb == ZERO_HCB) continue;
            if (cb == INTENSITY_HCB or cb == INTENSITY_HCB2) {
                const sym = try readSymbol(bits, &self.runtime.sf_tree);
                intensity += @as(i32, @intCast(sym)) - 60;
                out.scales[i] = intensity;
            } else if (cb == NOISE_HCB) {
                if (first_noise) {
                    first_noise = false;
                    noise += @as(i32, @intCast(try bits.read(9))) - 256;
                } else {
                    const sym = try readSymbol(bits, &self.runtime.sf_tree);
                    noise += @as(i32, @intCast(sym)) - 60;
                }
                out.scales[i] = noise;
            } else {
                const sym = try readSymbol(bits, &self.runtime.sf_tree);
                sf += @as(i32, @intCast(sym)) - 60;
                if (sf < 0 or sf > 255) return AudioError.InvalidBitstream;
                out.scales[i] = sf;
            }
        }

        // 3. Pulse data
        var pulse_data: ?PulseData = null;
        if ((try bits.bit()) == 1) {
            if (!is_long) return AudioError.InvalidBitstream;
            const count: usize = @as(usize, try bits.read(2)) + 1;
            const start: usize = try bits.read(6);
            if (start >= info.band_count) return AudioError.InvalidBitstream;
            var pd = PulseData{
                .count = count,
                .start = start,
                .offsets = @splat(0),
                .amplitudes = @splat(0),
            };
            for (0..count) |i| {
                pd.offsets[i] = @intCast(try bits.read(5));
                pd.amplitudes[i] = @intCast(try bits.read(4));
            }
            pulse_data = pd;
        }

        // 4. TNS data
        if ((try bits.bit()) == 1) {
            out.tns = try self.readTns(bits, info);
        } else {
            out.tns = .{
                .present = false,
                .windows = undefined,
            };
        }

        // 5. Gain control (SSR not supported)
        if ((try bits.bit()) == 1) return AudioError.UnsupportedFormat;

        // 6. Spectral data (Huffman)
        var quantised: [FRAME_LEN_LONG]i32 = @splat(0);
        var window: usize = 0;
        for (0..info.num_groups) |g| {
            const group_len = info.group_lengths[g];
            for (0..info.max_sfb) |sfb| {
                const cb = out.codebooks[g * info.max_sfb + sfb];
                if (cb == ZERO_HCB or cb >= NOISE_HCB) continue;
                const width: usize = info.swb_offsets[sfb + 1] - info.swb_offsets[sfb];
                for (0..group_len) |w| {
                    const base = (window + w) * (if (is_long) @as(usize, FRAME_LEN_LONG) else @as(usize, FRAME_LEN_SHORT)) + info.swb_offsets[sfb];
                    try readSpectralBand(bits, cb, self.runtime, &quantised, base, width);
                }
            }
            window += group_len;
        }

        // Apply pulses
        if (pulse_data) |pd| {
            var k: usize = info.swb_offsets[pd.start];
            for (0..pd.count) |i| {
                k += pd.offsets[i];
                if (k >= FRAME_LEN_LONG) return AudioError.InvalidBitstream;
                const amp: i32 = pd.amplitudes[i];
                quantised[k] += if (quantised[k] > 0) amp else -amp;
            }
        }

        // 7. Inverse quantization & Perceptual Noise Substitution (PNS)
        out.spectrum = @splat(0);
        window = 0;
        for (0..info.num_groups) |g| {
            const group_len = info.group_lengths[g];
            for (0..info.max_sfb) |sfb| {
                const band = g * info.max_sfb + sfb;
                const cb = out.codebooks[band];
                const from: usize = info.swb_offsets[sfb];
                const to: usize = info.swb_offsets[sfb + 1];
                for (0..group_len) |w| {
                    const base = (window + w) * (if (is_long) @as(usize, FRAME_LEN_LONG) else @as(usize, FRAME_LEN_SHORT));
                    if (cb == NOISE_HCB) {
                        self.fillNoise(&out.spectrum, base + from, base + to, out.scales[band]);
                    } else if (cb != ZERO_HCB and cb != INTENSITY_HCB and cb != INTENSITY_HCB2) {
                        const gain = @exp2(0.25 * @as(f64, @floatFromInt(out.scales[band] - 100)));
                        for (base + from..base + to) |k| {
                            const q = quantised[k];
                            if (q == 0) {
                                out.spectrum[k] = 0;
                            } else if (q > 0) {
                                out.spectrum[k] = @floatCast(self.runtime.pow43[@intCast(q)] * gain);
                            } else {
                                out.spectrum[k] = @floatCast(-self.runtime.pow43[@intCast(-q)] * gain);
                            }
                        }
                    }
                }
            }
            window += group_len;
        }
    }

    fn readTns(self: *const Self, bits: *BitReader, info: *const IcsInfo) !TnsData {
        const is_long = info.windows == 1;
        const max_order: usize = if (is_long) 12 else 7;
        const tns_max_band: usize = if (is_long)
            tables.TNS_MAX_BANDS_LONG[self.sample_rate_index]
        else
            tables.TNS_MAX_BANDS_SHORT[self.sample_rate_index];
        const max_bands = @min(@as(usize, info.max_sfb), tns_max_band);

        var tns = TnsData{
            .present = true,
            .windows = undefined,
        };

        for (0..info.windows) |w| {
            tns.windows[w].count = 0;
            const n_filt: usize = try bits.read(if (is_long) 2 else 1);
            const resolution: u32 = if (n_filt > 0) try bits.bit() else 0;
            var top: usize = info.band_count;

            for (0..n_filt) |_| {
                const length: usize = try bits.read(if (is_long) 6 else 4);
                const order: usize = try bits.read(if (is_long) 5 else 3);
                const bottom: usize = top -| length;

                if (order > 0) {
                    const direction: u1 = try bits.bit();
                    const compress: u32 = try bits.bit();
                    const coef_bits: u6 = @intCast(resolution + 3 - compress);
                    if (order > max_order) return AudioError.InvalidBitstream;

                    var coeffs: [MAX_TNS_ORDER]i32 = @splat(0);
                    const half_range: i32 = @as(i32, 1) << @intCast(coef_bits - 1);
                    const full_range: i32 = half_range * 2;
                    for (0..order) |i| {
                        const raw: i32 = @intCast(try bits.read(coef_bits));
                        coeffs[i] = if (raw >= half_range) raw - full_range else raw;
                    }

                    const start: usize = info.swb_offsets[@min(bottom, max_bands)];
                    const end: usize = info.swb_offsets[@min(top, max_bands)];
                    if (end > start and tns.windows[w].count < MAX_TNS_FILTERS) {
                        var filt = TnsFilter{
                            .start = start,
                            .end = end,
                            .direction = direction,
                            .order = order,
                            .lpc = @splat(0),
                        };
                        tnsLpc(coeffs[0..order], resolution + 3, &filt.lpc);
                        tns.windows[w].filters[tns.windows[w].count] = filt;
                        tns.windows[w].count += 1;
                    }
                }
                top = bottom;
            }
        }

        return tns;
    }

    fn fillNoise(self: *Self, spectrum: *[FRAME_LEN_LONG]f32, from: usize, to: usize, energy: i32) void {
        var sum: f64 = 0.0;
        for (from..to) |k| {
            self.noise_seed = (self.noise_seed *% 1664525) +% 1013904223;
            const v: f64 = @floatFromInt(self.noise_seed);
            spectrum[k] = @floatCast(v);
            sum += v * v;
        }
        const scale: f64 = if (sum > 0.0)
            @exp2(0.25 * @as(f64, @floatFromInt(energy))) / @sqrt(sum)
        else
            0.0;
        for (from..to) |k| {
            spectrum[k] = @floatCast(@as(f64, spectrum[k]) * scale);
        }
    }

    fn synthesize(self: *Self, stream: *ChannelStream, channel: usize, out: *[FRAME_LEN_LONG]f32) void {
        const info = &stream.info;
        if (stream.tns.present) {
            for (0..info.windows) |w| {
                const offset = w * (if (info.windows == 1) @as(usize, FRAME_LEN_LONG) else @as(usize, FRAME_LEN_SHORT));
                const wf = &stream.tns.windows[w];
                for (0..wf.count) |f| {
                    applyTnsFilter(&stream.spectrum, offset, &wf.filters[f]);
                }
            }
        }

        self.filterBank(&stream.spectrum, info.window_sequence, info.window_shape, &self.channel_states[channel], out);
        for (0..FRAME_LEN_LONG) |i| {
            out[i] /= 32768.0;
        }
    }

    fn filterBank(
        self: *const Self,
        spectrum: *const [FRAME_LEN_LONG]f32,
        sequence: u2,
        shape: u1,
        state: *ChannelState,
        out: *[FRAME_LEN_LONG]f32,
    ) void {
        const prev = state.previous_shape;
        if (sequence == EIGHT_SHORT_SEQUENCE) {
            var buffer: [2048]f32 = @splat(0);
            const rising = &self.runtime.short_windows[shape];
            for (0..8) |w| {
                var short_in: [128]f32 = undefined;
                var samples: [256]f32 = undefined;
                @memcpy(&short_in, spectrum[w * 128 ..][0..128]);
                self.runtime.imdct_short.compute(&short_in, &samples);

                const left = if (w == 0) &self.runtime.short_windows[prev] else rising;
                const offset = 448 + w * 128;
                for (0..128) |n| {
                    buffer[offset + n] += samples[n] * left[n];
                    buffer[offset + 128 + n] += samples[128 + n] * rising[127 - n];
                }
            }
            for (0..1024) |n| {
                out[n] = state.overlap[n] + buffer[n];
                state.overlap[n] = buffer[1024 + n];
            }
        } else {
            var samples: [2048]f32 = undefined;
            self.runtime.imdct_long.compute(spectrum, &samples);

            if (sequence == LONG_STOP_SEQUENCE) {
                const left = &self.runtime.short_windows[prev];
                for (0..448) |n| out[n] = state.overlap[n];
                for (0..128) |n| out[448 + n] = state.overlap[448 + n] + samples[448 + n] * left[n];
                for (576..1024) |n| out[n] = state.overlap[n] + samples[n];
            } else {
                const left = &self.runtime.long_windows[prev];
                for (0..1024) |n| out[n] = state.overlap[n] + samples[n] * left[n];
            }

            if (sequence == LONG_START_SEQUENCE) {
                const right = &self.runtime.short_windows[shape];
                for (0..448) |n| state.overlap[n] = samples[1024 + n];
                for (0..128) |n| state.overlap[448 + n] = samples[1472 + n] * right[127 - n];
                @memset(state.overlap[576..1024], 0);
            } else {
                const right = &self.runtime.long_windows[shape];
                for (0..1024) |n| state.overlap[n] = samples[1024 + n] * right[1023 - n];
            }
        }
        state.previous_shape = shape;
    }

    /// 1024-input fast IMDCT helper (computes the first 1024 time samples of the 2048-point IMDCT).
    fn imdct1024(self: *const Self, spectrum: *const [FRAME_LEN_LONG]f32, time_data: *[FRAME_LEN_LONG]f32) void {
        var full: [2048]f32 = undefined;
        self.runtime.imdct_long.compute(spectrum, &full);
        @memcpy(time_data, full[0..FRAME_LEN_LONG]);
    }
};

// ============================================================================
// ADTS Helpers & High-Level Decoding Functions
// ============================================================================

/// Strip an ADTS header (7 or 9 bytes) only if its declared frame length exactly equals `data.len`.
fn stripAdtsIfExact(data: []const u8) []const u8 {
    if (data.len < 7) return data;
    if (data[0] != 0xFF or (data[1] & 0xF0) != 0xF0) return data;
    const layer = (data[1] >> 1) & 0x03;
    if (layer != 0) return data;
    const frame_len: usize = ((@as(usize, data[3] & 0x03)) << 11) |
        (@as(usize, data[4]) << 3) |
        ((@as(usize, data[5]) >> 5) & 0x07);
    if (frame_len != data.len) return data;
    const protection_absent = (data[1] & 0x01) == 1;
    const hdr_len: usize = if (protection_absent) 7 else 9;
    if (hdr_len > data.len) return data;
    return data[hdr_len..];
}

const ParsedAdts = struct {
    id: u1,
    profile: u2,
    sr_idx: u4,
    ch_cfg: u3,
    protection_absent: bool,
    frame_length: usize,
    num_raw_blocks: u2,
};

fn parseAdtsAt(data: []const u8, at: usize) ?ParsedAdts {
    if (at + 7 > data.len) return null;
    if (data[at] != 0xFF or (data[at + 1] & 0xF0) != 0xF0) return null;
    const b1 = data[at + 1];
    const b2 = data[at + 2];
    const b3 = data[at + 3];
    const b4 = data[at + 4];
    const b5 = data[at + 5];
    const b6 = data[at + 6];

    const layer = (b1 >> 1) & 0x03;
    if (layer != 0) return null;

    const sr_idx: u4 = @truncate((b2 >> 2) & 0x0F);
    if (sr_idx > 12) return null;

    const protection_absent = (b1 & 0x01) == 1;
    const frame_length: usize = ((@as(usize, b3 & 0x03)) << 11) |
        (@as(usize, b4) << 3) |
        ((@as(usize, b5) >> 5) & 0x07);
    const min_len: usize = if (protection_absent) 7 else 9;
    if (frame_length < min_len) return null;

    return ParsedAdts{
        .id = @truncate((b1 >> 3) & 0x01),
        .profile = @truncate((b2 >> 6) & 0x03),
        .sr_idx = sr_idx,
        .ch_cfg = @truncate(((b2 & 0x01) << 2) | ((b3 >> 6) & 0x03)),
        .protection_absent = protection_absent,
        .frame_length = frame_length,
        .num_raw_blocks = @truncate(b6 & 0x03),
    };
}

fn sameAdtsStream(a: ParsedAdts, b: ParsedAdts) bool {
    return a.id == b.id and a.profile == b.profile and a.sr_idx == b.sr_idx and a.ch_cfg == b.ch_cfg;
}

fn confirmedAdtsHeader(data: []const u8, at: usize) ?ParsedAdts {
    const hdr = parseAdtsAt(data, at) orelse return null;
    const next = at + hdr.frame_length;
    if (next > data.len) return null;
    if (next + 7 > data.len) return hdr;
    const following = parseAdtsAt(data, next) orelse return null;
    return if (sameAdtsStream(hdr, following)) hdr else null;
}

fn skipId3v2(data: []const u8) usize {
    var at: usize = 0;
    while (at + 10 <= data.len and std.mem.eql(u8, data[at..][0..3], "ID3")) {
        const flags = data[at + 5];
        const size: usize = (@as(usize, data[at + 6] & 0x7F) << 21) |
            (@as(usize, data[at + 7] & 0x7F) << 14) |
            (@as(usize, data[at + 8] & 0x7F) << 7) |
            @as(usize, data[at + 9] & 0x7F);
        const footer: usize = if ((flags & 0x10) != 0) 10 else 0;
        const total = 10 + size + footer;
        if (at + total > data.len) break;
        at += total;
    }
    return at;
}

const pcm_output = @import("../core/pcm_sink.zig");

/// Decode raw AAC-LC frames (e.g. from MP4/M4A/Matroska) into an interleaved f32le AudioFrame.
pub fn decodeRawFrames(
    allocator: Allocator,
    sample_rate: u32,
    channels: u8,
    frames: []const []const u8,
) !AudioFrame {
    if (frames.len == 0) return AudioError.TruncatedData;

    var iter = pcm_output.PacketSlice{ .packets = frames };
    var output = pcm_output.Collector{ .allocator = allocator };
    defer output.deinit();
    const format = try decodeRawTo(allocator, sample_rate, channels, &iter, output.sink());
    return output.finish(format);
}

fn decodeRawTo(allocator: Allocator, sample_rate: u32, channels: u8, frames: anytype, sink: pcm_output.Sink) !pcm_output.Format {
    const initial_ch: u8 = if (channels > 0) channels else 2;
    var decoder = try AacDecoder.init(allocator, sample_rate, initial_ch, .aac_lc);
    defer decoder.deinit();

    var format = pcm_output.Format{ .sample_rate = sample_rate, .channels = initial_ch };
    var decoded_frames: usize = 0;
    var damaged: usize = 0;
    var pending_silence: usize = 0;
    var locked = false;
    var ch_bufs: [MAX_CHANNELS][FRAME_LEN_LONG]f32 = undefined;
    var interleaved: [MAX_CHANNELS * FRAME_LEN_LONG]f32 = undefined;
    const silence: [MAX_CHANNELS * FRAME_LEN_LONG]f32 = @splat(0);

    while (try frames.next()) |pkt| {
        if (@TypeOf(frames) == *Mp4Iterator) try frames.before(format, sink, FRAME_LEN_LONG);
        decoded_frames += 1;
        const raw = stripAdtsIfExact(pkt);
        const n_ch = decoder.decodeRawBlock(raw, &ch_bufs) catch |e| {
            damaged += 1;
            if (damaged > @max(@as(usize, 3), decoded_frames / 20)) return e;
            decoder.reset();
            pending_silence += 1;
            continue;
        };
        if (n_ch == 0) continue;
        if (!locked) {
            format.channels = @intCast(n_ch);
            locked = true;
        }
        const target_ch: usize = format.channels;
        while (pending_silence > 0) : (pending_silence -= 1) {
            try sink.write(silence[0 .. FRAME_LEN_LONG * target_ch], format);
        }
        for (0..FRAME_LEN_LONG) |idx| {
            for (0..target_ch) |c| {
                const sample = if (c < n_ch) ch_bufs[c][idx] else if (n_ch == 1) ch_bufs[0][idx] else 0.0;
                interleaved[idx * target_ch + c] = math.clamp(sample, -1.0, 1.0);
            }
        }
        try sink.write(interleaved[0 .. FRAME_LEN_LONG * target_ch], format);
    }
    if (decoded_frames == 0) return AudioError.TruncatedData;
    if (format.channels > MAX_CHANNELS) return AudioError.UnsupportedChannelCount;
    while (pending_silence > 0) : (pending_silence -= 1) {
        try sink.write(silence[0 .. FRAME_LEN_LONG * @as(usize, format.channels)], format);
    }
    return format;
}

const AdtsIterator = struct {
    data: []const u8,
    first: ParsedAdts,
    synced: bool = true,

    fn next(self: *AdtsIterator) !?[]const u8 {
        while (self.data.len >= 7) {
            const hdr_opt = if (self.synced) parseAdtsAt(self.data, 0) else confirmedAdtsHeader(self.data, 0);
            if (hdr_opt) |hdr| {
                if (sameAdtsStream(hdr, self.first)) {
                    if (hdr.frame_length > self.data.len) break;
                    const hdr_size: usize = if (hdr.protection_absent) 7 else 9;
                    const payload = self.data[hdr_size..hdr.frame_length];
                    self.data = self.data[hdr.frame_length..];
                    self.synced = true;
                    if (payload.len != 0) return payload;
                    continue;
                }
            }
            self.synced = false;
            self.data = self.data[1..];
        }
        return null;
    }
};

pub fn decodeAdts(allocator: Allocator, data: []const u8) !AudioFrame {
    return pcm_output.collect(allocator, data, decodeAdtsTo);
}

pub fn decodeAdtsTo(allocator: Allocator, data: []const u8, sink: pcm_output.Sink) !pcm_output.Format {
    const start = skipId3v2(data);
    const search_end = @min(data.len, start + 64 * 1024);

    var first_at: ?usize = null;
    var first_hdr: ParsedAdts = undefined;
    var at = start;
    while (at + 7 <= search_end) : (at += 1) {
        if (data[at] != 0xFF) continue;
        if (confirmedAdtsHeader(data, at)) |hdr| {
            first_at = at;
            first_hdr = hdr;
            break;
        }
    }

    const stream_start = first_at orelse return AudioError.SyncLost;
    var frames = AdtsIterator{ .data = data[stream_start..], .first = first_hdr };
    return decodeAdtsFrames(allocator, first_hdr, &frames, sink);
}

const AdtsReader = struct {
    input: *std.Io.Reader,
    first: ParsedAdts,
    packet: [8191]u8 = undefined,

    fn next(self: *AdtsReader) !?[]const u8 {
        if (!try @import("../core/encoded.zig").more(self.input)) return null;
        const hdr = parseAdtsAt(try self.input.peek(7), 0) orelse return AudioError.SyncLost;
        if (!sameAdtsStream(hdr, self.first)) return AudioError.InvalidFrameData;
        const offset: usize = if (hdr.protection_absent) 7 else 9;
        self.input.toss(7);
        if (offset > 7) try self.input.discardAll(2);
        if (hdr.frame_length == offset) return AudioError.InvalidFrameData;
        const payload = self.packet[0 .. hdr.frame_length - offset];
        try self.input.readSliceAll(payload);
        return payload;
    }
};

pub fn decodeAdtsReader(allocator: Allocator, input: *std.Io.Reader, sink: pcm_output.Sink) !pcm_output.Format {
    const first = parseAdtsAt(try input.peek(7), 0) orelse return AudioError.SyncLost;
    var frames = AdtsReader{ .input = input, .first = first };
    return decodeAdtsFrames(allocator, first, &frames, sink);
}

fn decodeAdtsFrames(allocator: Allocator, first_hdr: ParsedAdts, frames: anytype, sink: pcm_output.Sink) !pcm_output.Format {
    if (first_hdr.profile != 1) return AudioError.UnsupportedCodec;
    const sample_rate = tables.SAMPLE_RATES[first_hdr.sr_idx];
    const channels: u8 = if (first_hdr.ch_cfg < tables.CHANNEL_CONFIGS.len and tables.CHANNEL_CONFIGS[first_hdr.ch_cfg] > 0)
        tables.CHANNEL_CONFIGS[first_hdr.ch_cfg]
    else
        2;

    return decodeRawTo(allocator, sample_rate, channels, frames, sink);
}

// ============================================================================
// MP4 / M4A Container Extraction (AAC, ALAC, and Raw PCM)
// ============================================================================

const Mp4Codec = enum {
    unknown,
    aac,
    alac,
    pcm_s16le,
    pcm_s16be,
    pcm_s24le,
    pcm_s24be,
    pcm_s32le,
    pcm_s32be,
    pcm_f32le,
    pcm_f32be,
    pcm_f64le,
    pcm_f64be,
    pcm_u8,
};

// Large seekable tables are addressed in the original file. The movie
// skeleton keeps just their FullBox headers. Each cursor owns one page.
const TableRef = struct { header: usize, offset: u64, len: u64, file: *std.Io.File.Reader };
const Page = struct { bytes: [4096]u8 = undefined, at: usize = 0, used: usize = 0 };
const Table = struct {
    bytes: []const u8 = &.{},
    remote: ?TableRef = null,
    len: usize = 0,

    fn init(data: []const u8, refs: []const TableRef, header: usize, needed: u64) !Table {
        const len = std.math.cast(usize, needed) orelse return error.IndexTooLarge;
        for (refs) |ref| if (ref.header == header) {
            if (needed > ref.len) return AudioError.TruncatedData;
            return .{ .remote = ref, .len = len };
        };
        if (data.len < len) return AudioError.TruncatedData;
        return .{ .bytes = data[0..len], .len = len };
    }

    fn int(self: Table, comptime T: type, at: usize, page: *Page) !T {
        const n = @sizeOf(T);
        if (at > self.len or n > self.len - at) return AudioError.TruncatedData;
        const ref = self.remote orelse return std.mem.readInt(T, self.bytes[at..][0..n], .big);
        if (at < page.at or at + n > page.at + page.used) {
            page.at = at;
            page.used = @min(self.len - at, page.bytes.len);
            if (try ref.file.file.readPositionalAll(ref.file.io, page.bytes[0..page.used], ref.offset + at) != page.used) return AudioError.TruncatedData;
        }
        return std.mem.readInt(T, page.bytes[at - page.at ..][0..n], .big);
    }
};

const Mp4AudioTrack = struct {
    id: u32 = 0,
    codec: Mp4Codec = .unknown,
    sample_rate: u32 = 44100,
    channels: u8 = 2,
    bits_per_sample: u8 = 16,
    timescale: u32 = 0,
    asc_bytes: ?[]const u8 = null,
    alac_cookie: ?[]const u8 = null,
    uniform_sample_size: u32 = 0,
    sample_count: u32 = 0,
    sample_sizes: Table = .{},
    size_bits: u8 = 32,
    descriptions: []const u8 = &.{},
    description: u32 = 1,

    stsc_entries: Table = .{},
    chunk_offsets: Table = .{},
    offset_width: usize = 4,
    movie_scale: u32 = 0,
    edits: []const u8 = &.{},
    fn sampleSize(t: *const Mp4AudioTrack, i: usize, page: *Page) !usize {
        if (t.uniform_sample_size != 0) return t.uniform_sample_size;
        return switch (t.size_bits) {
            4 => blk: {
                const pair = try t.sample_sizes.int(u8, i / 2, page);
                break :blk if (i % 2 == 0) pair >> 4 else pair & 15;
            },
            8 => try t.sample_sizes.int(u8, i, page),
            16 => try t.sample_sizes.int(u16, i * 2, page),
            else => try t.sample_sizes.int(u32, i * 4, page),
        };
    }

    fn entry(t: *const Mp4AudioTrack, index: u32) !Mp4Box {
        if (index == 0 or t.descriptions.len < 8 or index > std.mem.readInt(u32, t.descriptions[4..8], .big)) return AudioError.InvalidHeader;
        var pos: usize = 8;
        var n: u32 = 1;
        while (true) : (n += 1) {
            const e = readMp4Box(t.descriptions, pos, t.descriptions.len) orelse return AudioError.TruncatedData;
            if (n == index) return e;
            pos = e.box_end;
        }
    }

    fn checkDescription(t: *const Mp4AudioTrack, index: u32) !void {
        if (index == t.description) return;
        var next: Mp4AudioTrack = .{};
        parseSampleEntry(t.descriptions, try t.entry(index), &next);
        if (next.codec != t.codec or next.sample_rate != t.sample_rate or next.channels != t.channels or next.bits_per_sample != t.bits_per_sample or !std.mem.eql(u8, next.asc_bytes orelse &.{}, t.asc_bytes orelse &.{}) or !std.mem.eql(u8, next.alac_cookie orelse &.{}, t.alac_cookie orelse &.{})) return error.StreamFormatChanged;
    }
};

/// Walk stsc, stsz and stco/co64 in place. All table slices borrow the container.
const Mp4Iterator = struct {
    offsets: Page = .{},
    chunks: Page = .{},
    sizes: Page = .{},
    track: *const Mp4AudioTrack,
    stream: ?*Mp4Stream = null,
    data: []const u8,
    pcm: bool,
    sample: usize = 0,
    chunk: usize = 0,
    entry: usize = 0,
    left: usize = 0,
    offset: usize = 0,

    fn before(self: *Mp4Iterator, format: pcm_output.Format, sink: pcm_output.Sink, n: usize) !void {
        const stream = self.stream orelse return;
        if (!stream.fragmented) return;
        if (!stream.in_fragment) {
            stream.ordinary_frames = try math.add(u64, stream.ordinary_frames, n);
            return;
        }
        if (stream.gap == 0) return;
        const scale = self.track.timescale;
        if (scale == 0) return AudioError.InvalidHeader;
        var left = (@as(u128, stream.gap) * format.sample_rate + scale / 2) / scale;
        stream.gap = 0;
        const zero: [4096]f32 = @splat(0);
        while (left > 0) {
            const frames: usize = @intCast(@min(left, zero.len / format.channels));
            try sink.write(zero[0 .. frames * format.channels], format);
            left -= frames;
        }
    }

    fn next(self: *Mp4Iterator) !?[]const u8 {
        const t = self.track;
        if (self.sample >= t.sample_count) {
            if (self.stream) |stream| if (stream.fragmented or t.sample_count == 0) {
                if (!stream.in_fragment) {
                    if (t.sample_rate == 0) return AudioError.InvalidHeader;
                    stream.clock = @intCast(@as(u128, stream.ordinary_frames) * t.timescale / t.sample_rate);
                    stream.in_fragment = true;
                }
                return stream.fragmentPacket(t.id);
            };
            return null;
        }
        if (self.left == 0) {
            const pos = self.chunk * t.offset_width;
            if (pos >= t.chunk_offsets.len) return AudioError.TruncatedData;
            const offset: u64 = if (t.offset_width == 8)
                try t.chunk_offsets.int(u64, pos, &self.offsets)
            else
                try t.chunk_offsets.int(u32, pos, &self.offsets);
            if (offset > math.maxInt(usize)) return AudioError.TruncatedData;
            self.offset = @intCast(offset);
            self.chunk += 1;
            while (self.entry + 12 < t.stsc_entries.len and
                try t.stsc_entries.int(u32, self.entry + 12, &self.chunks) <= self.chunk) self.entry += 12;
            if (self.chunk == 1 and try t.stsc_entries.int(u32, 0, &self.chunks) != 1) return AudioError.InvalidHeader;
            try t.checkDescription(try t.stsc_entries.int(u32, self.entry + 8, &self.chunks));
            self.left = try t.stsc_entries.int(u32, self.entry + 4, &self.chunks);
            if (self.left == 0) return AudioError.InvalidFrameData;
        }
        const size = try t.sampleSize(self.sample, &self.sizes);
        if (size == 0) return AudioError.InvalidFrameData;
        const count = if (self.pcm and t.uniform_sample_size != 0) @min(self.left, t.sample_count - self.sample, @max(1, 65536 / size)) else 1;
        const n = count * size;
        if (n > math.maxInt(usize) - self.offset) return AudioError.TruncatedData;
        if (self.data.len == 0 and self.stream.?.fragmented) {
            const stream = self.stream.?;
            // Do not interpret another track's tail in this mdat as a box header.
            while (self.offset >= stream.position and self.offset >= stream.media_end) {
                if (stream.media_end != 0) try stream.skipTo(stream.media_end);
                const b = try stream.box();
                if (std.mem.eql(u8, &b.kind, "mdat")) stream.media_end = b.end else {
                    stream.media_end = 0;
                    try stream.skipTo(b.end);
                }
            }
        }
        const bytes = if (self.data.len == 0) try self.stream.?.readAt(self.offset, n) else blk: {
            if (self.offset + n > self.data.len) return AudioError.TruncatedData;
            break :blk self.data[self.offset..][0..n];
        };
        self.offset += bytes.len;
        self.sample += count;
        self.left -= count;
        return bytes;
    }
};

const Mp4Box = struct {
    box_type: [4]u8,
    data_start: usize,
    box_end: usize,
};

fn readMp4Box(data: []const u8, pos: usize, limit: usize) ?Mp4Box {
    if (pos + 8 > limit) return null;
    const size32 = std.mem.readInt(u32, data[pos..][0..4], .big);
    const box_type = data[pos + 4 ..][0..4].*;
    if (size32 == 1) {
        if (pos + 16 > limit) return null;
        const size64 = std.mem.readInt(u64, data[pos + 8 ..][0..8], .big);
        if (size64 < 16) return null;
        const end = @min(limit, pos +| @as(usize, @intCast(@min(size64, math.maxInt(usize)))));
        return Mp4Box{ .box_type = box_type, .data_start = pos + 16, .box_end = end };
    } else if (size32 == 0) {
        return Mp4Box{ .box_type = box_type, .data_start = pos + 8, .box_end = limit };
    } else {
        if (size32 < 8) return null;
        const end = @min(limit, pos + size32);
        return Mp4Box{ .box_type = box_type, .data_start = pos + 8, .box_end = end };
    }
}

fn parseEsdsBox(data: []const u8, start: usize, end: usize, track: *Mp4AudioTrack) void {
    var pos = start + 4; // skip version/flags
    while (pos < end) {
        const tag = data[pos];
        pos += 1;

        var length: usize = 0;
        for (0..4) |_| {
            if (pos >= end) return;
            const b = data[pos];
            pos += 1;
            length = (length << 7) | (b & 0x7F);
            if ((b & 0x80) == 0) break;
        }
        const desc_end = @min(end, pos + length);

        if (tag == 0x03) {
            // ES_Descriptor
            if (pos + 3 > desc_end) return;
            const flags = data[pos + 2];
            pos += 3;
            if ((flags & 0x80) != 0) pos += 2; // streamDependenceFlag
            if ((flags & 0x40) != 0) {
                // URL_Flag
                if (pos >= desc_end) return;
                pos += 1 + data[pos];
            }
            if ((flags & 0x20) != 0) pos += 2; // OCRstreamFlag
        } else if (tag == 0x04) {
            // DecoderConfigDescriptor
            if (pos + 13 > desc_end) return;
            const obj_type = data[pos];
            if (obj_type == 0x40 or obj_type == 0x67) {
                track.codec = .aac;
            }
            pos += 13;
        } else if (tag == 0x05) {
            // DecoderSpecificInfo (AudioSpecificConfig)
            if (desc_end > pos) {
                track.asc_bytes = data[pos..desc_end];
                if (parseAudioSpecificConfig(data[pos..desc_end])) |asc| {
                    if (asc.sampling_frequency > 0) track.sample_rate = asc.sampling_frequency;
                    if (asc.channels > 0) track.channels = asc.channels;
                    track.codec = .aac;
                } else |_| {}
            }
            pos = desc_end;
        } else {
            pos = desc_end;
        }
    }
}

fn parseAlacCookie(cookie: []const u8, track: *Mp4AudioTrack) void {
    if (cookie.len < 24) return;
    track.alac_cookie = cookie;
    track.bits_per_sample = cookie[5];
    if (cookie[9] > 0) track.channels = cookie[9];
    const sr = std.mem.readInt(u32, cookie[20..24], .big);
    if (sr > 0) track.sample_rate = sr;
}

fn parseSampleEntry(data: []const u8, entry: Mp4Box, track: *Mp4AudioTrack) void {
    const start = entry.data_start;
    const end = entry.box_end;
    if (start + 28 > end) return;

    const version = std.mem.readInt(u16, data[start + 8 ..][0..2], .big);
    var child_pos: usize = start + 28;

    if (version == 2 and start + 64 <= end) {
        const sr_f64: f64 = @bitCast(std.mem.readInt(u64, data[start + 32 ..][0..8], .big));
        if (sr_f64 > 0 and sr_f64 <= math.maxInt(u32)) track.sample_rate = @intFromFloat(sr_f64);
        const ch = std.mem.readInt(u32, data[start + 40 ..][0..4], .big);
        if (ch > 0 and ch <= 8) track.channels = @intCast(ch);
        const bits = std.mem.readInt(u32, data[start + 48 ..][0..4], .big);
        if (bits > 0 and bits <= 64) track.bits_per_sample = @intCast(bits);
        const lpcm_flags = std.mem.readInt(u32, data[start + 52 ..][0..4], .big);
        child_pos = start + 64;

        if (std.mem.eql(u8, &entry.box_type, "lpcm")) {
            const is_float = (lpcm_flags & 1) != 0;
            const is_big = (lpcm_flags & 2) != 0;
            const is_signed = (lpcm_flags & 4) != 0;
            if (is_float) {
                track.codec = if (bits == 64) (if (is_big) .pcm_f64be else .pcm_f64le) else (if (is_big) .pcm_f32be else .pcm_f32le);
            } else if (bits == 8 and !is_signed) {
                track.codec = .pcm_u8;
            } else if (bits == 16) {
                track.codec = if (is_big) .pcm_s16be else .pcm_s16le;
            } else if (bits == 24) {
                track.codec = if (is_big) .pcm_s24be else .pcm_s24le;
            } else if (bits == 32) {
                track.codec = if (is_big) .pcm_s32be else .pcm_s32le;
            }
        }
    } else {
        const ch = std.mem.readInt(u16, data[start + 16 ..][0..2], .big);
        const bits = std.mem.readInt(u16, data[start + 18 ..][0..2], .big);
        const sr_fixed = std.mem.readInt(u32, data[start + 24 ..][0..4], .big);
        if (ch > 0 and ch <= 8) track.channels = @intCast(ch);
        if (bits > 0 and bits <= 64) track.bits_per_sample = @intCast(bits);
        if ((sr_fixed >> 16) > 0) track.sample_rate = sr_fixed >> 16;
        if (version == 1) child_pos = start + 44;
    }

    if (std.mem.eql(u8, &entry.box_type, "mp4a")) {
        track.codec = .aac;
    } else if (std.mem.eql(u8, &entry.box_type, "alac")) {
        track.codec = .alac;
    } else if (std.mem.eql(u8, &entry.box_type, "sowt")) {
        track.codec = .pcm_s16le;
    } else if (std.mem.eql(u8, &entry.box_type, "twos")) {
        track.codec = .pcm_s16be;
    } else if (std.mem.eql(u8, &entry.box_type, "in24")) {
        track.codec = .pcm_s24be;
    } else if (std.mem.eql(u8, &entry.box_type, "in32")) {
        track.codec = .pcm_s32be;
    } else if (std.mem.eql(u8, &entry.box_type, "fl32")) {
        track.codec = .pcm_f32be;
    } else if (std.mem.eql(u8, &entry.box_type, "fl64")) {
        track.codec = .pcm_f64be;
    } else if (std.mem.eql(u8, &entry.box_type, "raw ")) {
        track.codec = .pcm_u8;
    }

    // Parse child boxes (esds, alac, wave, enda)
    var pos = child_pos;
    while (readMp4Box(data, pos, end)) |child| {
        if (std.mem.eql(u8, &child.box_type, "esds")) {
            parseEsdsBox(data, child.data_start, child.box_end, track);
        } else if (std.mem.eql(u8, &child.box_type, "alac")) {
            track.codec = .alac;
            if (child.data_start + 4 + 24 <= child.box_end) {
                parseAlacCookie(data[child.data_start + 4 .. child.box_end], track);
            } else if (child.data_start + 24 <= child.box_end) {
                parseAlacCookie(data[child.data_start..child.box_end], track);
            }
        } else if (std.mem.eql(u8, &child.box_type, "wave")) {
            var wpos = child.data_start;
            while (readMp4Box(data, wpos, child.box_end)) |wchild| {
                if (std.mem.eql(u8, &wchild.box_type, "esds")) {
                    parseEsdsBox(data, wchild.data_start, wchild.box_end, track);
                } else if (std.mem.eql(u8, &wchild.box_type, "alac")) {
                    track.codec = .alac;
                    if (wchild.data_start + 4 + 24 <= wchild.box_end) {
                        parseAlacCookie(data[wchild.data_start + 4 .. wchild.box_end], track);
                    }
                } else if (std.mem.eql(u8, &wchild.box_type, "enda")) {
                    if (wchild.data_start + 2 <= wchild.box_end) {
                        const little = std.mem.readInt(u16, data[wchild.data_start..][0..2], .big) != 0;
                        if (little) {
                            if (track.codec == .pcm_s24be) track.codec = .pcm_s24le;
                            if (track.codec == .pcm_s32be) track.codec = .pcm_s32le;
                            if (track.codec == .pcm_f32be) track.codec = .pcm_f32le;
                            if (track.codec == .pcm_f64be) track.codec = .pcm_f64le;
                        }
                    }
                }
                if (wchild.box_end <= wpos) break;
                wpos = wchild.box_end;
            }
        }
        if (child.box_end <= pos) break;
        pos = child.box_end;
    }
}

fn parseStbl(data: []const u8, start: usize, end: usize, track: *Mp4AudioTrack, refs: []const TableRef) !void {
    var pos = start;
    while (readMp4Box(data, pos, end)) |box| {
        if (std.mem.eql(u8, &box.box_type, "stsd")) {
            track.descriptions = data[box.data_start..box.box_end];
        } else if (std.mem.eql(u8, &box.box_type, "stsz") or std.mem.eql(u8, &box.box_type, "stz2")) {
            const d = data[box.data_start..box.box_end];
            if (d.len < 12) return AudioError.TruncatedData;
            const compact = box.box_type[2] == 'z';
            if (compact and d[7] != 4 and d[7] != 8 and d[7] != 16) return AudioError.InvalidHeader;
            track.size_bits = if (compact) d[7] else 32;
            track.uniform_sample_size = if (compact) 0 else std.mem.readInt(u32, d[4..8], .big);
            track.sample_count = std.mem.readInt(u32, d[8..12], .big);
            if (track.uniform_sample_size == 0) {
                const needed = (@as(u64, track.sample_count) * track.size_bits + 7) / 8;
                track.sample_sizes = try Table.init(d[12..], refs, box.data_start, needed);
            }
        } else if (std.mem.eql(u8, &box.box_type, "stsc") or std.mem.eql(u8, &box.box_type, "stco") or std.mem.eql(u8, &box.box_type, "co64")) {
            if (box.box_end - box.data_start < 8) return AudioError.TruncatedData;
            const table = data[box.data_start + 8 .. box.box_end];
            const count: usize = std.mem.readInt(u32, data[box.data_start + 4 ..][0..4], .big);
            const is_stsc = std.mem.eql(u8, &box.box_type, "stsc");
            const width: usize = if (is_stsc) 12 else if (std.mem.eql(u8, &box.box_type, "co64")) 8 else 4;
            const tab = try Table.init(table, refs, box.data_start, @as(u64, count) * width);
            if (is_stsc) {
                track.stsc_entries = tab;
            } else {
                track.chunk_offsets = tab;
                track.offset_width = width;
            }
        }
        if (box.box_end <= pos) break;
        pos = box.box_end;
    }
}

fn parseTrakForAudio(data: []const u8, start: usize, end: usize, refs: []const TableRef) !?Mp4AudioTrack {
    var track = Mp4AudioTrack{};

    var is_audio = false;
    var pos = start;
    while (readMp4Box(data, pos, end)) |box| {
        if (std.mem.eql(u8, &box.box_type, "tkhd") and box.data_start < box.box_end) {
            const offset = box.data_start + @as(usize, if (data[box.data_start] == 1) 20 else 12);
            if (offset + 4 <= box.box_end) track.id = std.mem.readInt(u32, data[offset..][0..4], .big);
        } else if (std.mem.eql(u8, &box.box_type, "edts")) {
            var epos = box.data_start;
            while (readMp4Box(data, epos, box.box_end)) |ebox| {
                if (std.mem.eql(u8, &ebox.box_type, "elst") and ebox.data_start + 8 <= ebox.box_end) {
                    track.edits = data[ebox.data_start..ebox.box_end];
                }
                if (ebox.box_end <= epos) break;
                epos = ebox.box_end;
            }
        } else if (std.mem.eql(u8, &box.box_type, "mdia")) {
            var mpos = box.data_start;
            var minf_box: ?Mp4Box = null;
            while (readMp4Box(data, mpos, box.box_end)) |mbox| {
                if (std.mem.eql(u8, &mbox.box_type, "mdhd") and mbox.data_start + 20 <= mbox.box_end) {
                    const ver = data[mbox.data_start];
                    if (ver == 0) {
                        track.timescale = std.mem.readInt(u32, data[mbox.data_start + 12 ..][0..4], .big);
                    } else if (mbox.data_start + 28 <= mbox.box_end) {
                        track.timescale = std.mem.readInt(u32, data[mbox.data_start + 20 ..][0..4], .big);
                    }
                } else if (std.mem.eql(u8, &mbox.box_type, "hdlr") and mbox.data_start + 12 <= mbox.box_end) {
                    if (std.mem.eql(u8, data[mbox.data_start + 8 ..][0..4], "soun")) {
                        is_audio = true;
                    }
                } else if (std.mem.eql(u8, &mbox.box_type, "minf")) {
                    minf_box = mbox;
                }
                if (mbox.box_end <= mpos) break;
                mpos = mbox.box_end;
            }
            if (is_audio) {
                if (minf_box) |minf| {
                    var ipos = minf.data_start;
                    while (readMp4Box(data, ipos, minf.box_end)) |ibox| {
                        if (std.mem.eql(u8, &ibox.box_type, "stbl")) {
                            try parseStbl(data, ibox.data_start, ibox.box_end, &track, refs);
                        }
                        if (ibox.box_end <= ipos) break;
                        ipos = ibox.box_end;
                    }
                }
            }
        }
        if (box.box_end <= pos) break;
        pos = box.box_end;
    }

    if (!is_audio) {
        return null;
    }
    if (track.descriptions.len != 0) {
        var page: Page = .{};
        if (track.stsc_entries.len >= 12) track.description = try track.stsc_entries.int(u32, 8, &page);
        parseSampleEntry(track.descriptions, try track.entry(track.description), &track);
    }
    if (track.sample_rate == 0 and track.timescale > 0) {
        track.sample_rate = track.timescale;
    }
    return track;
}

// ============================================================================
// Pure-Zig ALAC Decoder (for ALAC-in-M4A)
// ============================================================================

const AlacConfig = struct {
    frame_length: u32,
    bit_depth: u8,
    pb: u8,
    mb: u8,
    kb: u8,
    channels: u8,
    sample_rate: u32,

    fn parse(cookie: []const u8) !AlacConfig {
        if (cookie.len < 24) return AudioError.InvalidHeader;
        return AlacConfig{
            .frame_length = std.mem.readInt(u32, cookie[0..4], .big),
            .bit_depth = cookie[5],
            .pb = cookie[6],
            .mb = cookie[7],
            .kb = cookie[8],
            .channels = cookie[9],
            .sample_rate = std.mem.readInt(u32, cookie[20..24], .big),
        };
    }
};

fn signExtend32(val: u32, bits: u6) i32 {
    if (bits == 0 or bits >= 32) return @bitCast(val);
    const shift: u5 = @intCast(32 - bits);
    const shifted: i32 = @bitCast(val << shift);
    return shifted >> shift;
}

fn alacDynDecomp(
    bits: *BitReader,
    out: []i32,
    num_samples: usize,
    chan_bits: u6,
    pb: u32,
    mb_init: u32,
    kb: u32,
) !void {
    var history: u32 = mb_init;
    var sign_modifier: u32 = 0;
    var i: usize = 0;

    while (i < num_samples) {
        // Compute Rice parameter k from history
        const log_h: u32 = if (history == 0) 0 else 31 - @as(u32, @clz((history >> 9) + 3));
        var k: u32 = log_h;
        if (k > kb) k = kb;

        // Read unary prefix (up to 9 ones)
        var x: u32 = 0;
        while (x < 9) {
            if ((try bits.bit()) == 0) break;
            x += 1;
        }

        var value: u32 = 0;
        if (x >= 9) {
            // Escape: raw chan_bits value
            value = try bits.read(chan_bits);
        } else if (k <= 1) {
            value = x;
        } else {
            const k_clamped: u5 = @intCast(@min(k, 31));
            const extra_bits: u6 = @intCast(k_clamped);
            const limit_val: u32 = (@as(u32, 1) << k_clamped) - 1;
            const rem = try bits.read(extra_bits);
            if (rem <= 1) {
                bits.position -= 1;
                value = x * limit_val;
            } else {
                value = x * limit_val + (rem - 1);
            }
        }

        value +%= sign_modifier;
        sign_modifier = 0;

        // Unfold sign-magnitude to signed
        const signed_val: i32 = if ((value & 1) != 0)
            ~@as(i32, @intCast(value >> 1))
        else
            @as(i32, @intCast(value >> 1));
        out[i] = signExtend32(@bitCast(signed_val), chan_bits);
        i += 1;

        // Update history
        if (value > 0xFFFF) {
            history = 0xFFFF;
        } else {
            history +%= (value *% pb) -% ((history *% pb) >> 9);
            if (value > 0xFFFF) history = 0xFFFF;
        }

        // Zero-run block if history is very low
        if (history < 128 and i < num_samples) {
            const k_zero_raw: u32 = if (history == 0) 7 else 7 - (31 - @as(u32, @clz(history)));
            const k_zero: u32 = @min(kb, k_zero_raw + ((history + 16) >> 6));
            var z_x: u32 = 0;
            while (z_x < 9) {
                if ((try bits.bit()) == 0) break;
                z_x += 1;
            }
            var run_len: u32 = 0;
            if (z_x >= 9) {
                run_len = try bits.read(16);
            } else if (k_zero <= 1) {
                run_len = z_x;
            } else {
                const kz_clamped: u5 = @intCast(@min(k_zero, 31));
                const limit_z: u32 = (@as(u32, 1) << kz_clamped) - 1;
                const rem = try bits.read(@intCast(kz_clamped));
                if (rem <= 1) {
                    bits.position -= 1;
                    run_len = z_x * limit_z;
                } else {
                    run_len = z_x * limit_z + (rem - 1);
                }
            }
            if (run_len > num_samples - i) return AudioError.InvalidFrameData;
            const actual_run: usize = run_len;
            @memset(out[i .. i + actual_run], 0);
            i += actual_run;
            // Only the 16-bit run escape suppresses the next sign modifier.
            // The cookie's maxRun field can be zero even for compressed ALAC.
            if (run_len < 0xffff) sign_modifier = 1;
            history = 0;
        }
    }
}

fn alacUnpcBlock(
    pc: []const i32,
    out: []i32,
    num: usize,
    coefs_in: []i16,
    den_shift: u5,
    chan_bits: u6,
    mode: u32,
) void {
    const num_active = coefs_in.len;
    if (num == 0) return;

    if (num_active == 0) {
        @memcpy(out[0..num], pc[0..num]);
        return;
    }

    if (num_active == 31 or mode == 15) {
        out[0] = pc[0];
        for (1..num) |i| {
            out[i] = signExtend32(@bitCast(out[i - 1] +% pc[i]), chan_bits);
        }
        return;
    }

    out[0] = pc[0];
    const init_end = @min(num, num_active + 1);
    for (1..init_end) |i| {
        out[i] = signExtend32(@bitCast(out[i - 1] +% pc[i]), chan_bits);
    }

    const den_half: i32 = if (den_shift > 0) @as(i32, 1) << @intCast(den_shift - 1) else 0;
    for (init_end..num) |i| {
        const top = out[i - num_active - 1];
        var sum1: i32 = den_half;
        for (0..num_active) |j| {
            const diff = out[i - 1 - j] -% top;
            sum1 +%= diff *% @as(i32, coefs_in[j]);
        }
        const predicted = top +% (sum1 >> den_shift);
        var val = pc[i];
        const sample = signExtend32(@bitCast(predicted +% val), chan_bits);
        out[i] = sample;

        if (val > 0) {
            var j: usize = 0;
            while (j < num_active and val > 0) : (j += 1) {
                const diff = top -% out[i - num_active + j];
                const sgn: i32 = if (diff > 0) 1 else if (diff < 0) -1 else 0;
                coefs_in[num_active - 1 - j] -%= @intCast(sgn);
                val -%= ((diff *% sgn) >> den_shift) *% @as(i32, @intCast(j + 1));
            }
        } else if (val < 0) {
            var j: usize = 0;
            while (j < num_active and val < 0) : (j += 1) {
                const diff = top -% out[i - num_active + j];
                const sgn: i32 = if (diff > 0) 1 else if (diff < 0) -1 else 0;
                coefs_in[num_active - 1 - j] +%= @intCast(sgn);
                // For a negative residual the adjustment must also be
                // negative before the arithmetic shift, preserving rounding.
                val -%= ((diff *% -sgn) >> den_shift) *% @as(i32, @intCast(j + 1));
            }
        }
    }
}

fn decodeAlacFrames(
    allocator: Allocator,
    cookie: []const u8,
    frames: *Mp4Iterator,
    sink: pcm_output.Sink,
) !pcm_output.Format {
    const cfg = try AlacConfig.parse(cookie);
    if (cfg.channels == 0 or cfg.channels > 8) return AudioError.UnsupportedChannelCount;
    if (cfg.bit_depth != 16 and cfg.bit_depth != 24 and cfg.bit_depth != 32) return AudioError.UnsupportedBitDepth;

    const format = pcm_output.Format{ .channels = cfg.channels, .sample_rate = cfg.sample_rate };
    if (cfg.frame_length > 65536) return AudioError.InvalidFrameData;
    const max_len: usize = @max(@as(usize, cfg.frame_length), 4096);
    const interleaved = try allocator.alloc(f32, try std.math.mul(usize, max_len, cfg.channels));
    defer allocator.free(interleaved);
    const pred_buf0 = try allocator.alloc(i32, max_len);
    defer allocator.free(pred_buf0);
    const pred_buf1 = try allocator.alloc(i32, max_len);
    defer allocator.free(pred_buf1);
    const out_buf0 = try allocator.alloc(i32, max_len);
    defer allocator.free(out_buf0);
    const out_buf1 = try allocator.alloc(i32, max_len);
    defer allocator.free(out_buf1);
    const extra0 = try allocator.alloc(u32, max_len);
    defer allocator.free(extra0);
    const extra1 = try allocator.alloc(u32, max_len);
    defer allocator.free(extra1);

    const scale: f32 = 1.0 / @as(f32, @floatFromInt(@as(u64, 1) << @intCast(cfg.bit_depth - 1)));

    while (try frames.next()) |pkt| {
        var channel: usize = 0;
        var frame_samples: usize = 0;
        var bits = BitReader.init(pkt);
        while (bits.bitsRemaining() >= 3) {
            const tag = try bits.read(3);
            if (tag == 7) break; // ID_END
            if (tag == 4) {
                // DSE
                _ = try bits.read(4);
                const align_flag = try bits.bit();
                var count = try bits.read(8);
                if (count == 255) count += try bits.read(8);
                if (align_flag == 1) bits.byteAlign();
                try bits.skip(@as(usize, count) * 8);
                continue;
            }
            if (tag == 6) {
                // FIL
                var count = try bits.read(4);
                if (count == 15) count = count + (try bits.read(8)) - 1;
                try bits.skip(@as(usize, count) * 8);
                continue;
            }
            if (tag != 0 and tag != 1) break;
            const elem_ch: usize = if (tag == 0) 1 else 2;

            _ = try bits.read(4); // tag instance
            _ = try bits.read(12); // unused
            const has_size = (try bits.bit()) == 1;
            const unused_bytes: u32 = try bits.read(2);
            const is_uncompressed = (try bits.bit()) == 1;
            const num_samples: usize = if (has_size) try bits.read(32) else cfg.frame_length;
            if (num_samples == 0 or num_samples > max_len) return AudioError.InvalidFrameData;

            if (is_uncompressed) {
                for (0..num_samples) |s| {
                    for (0..elem_ch) |c| {
                        const raw = try bits.read(@intCast(cfg.bit_depth));
                        const sv = signExtend32(raw, @intCast(cfg.bit_depth));
                        if (c == 0) out_buf0[s] = sv else out_buf1[s] = sv;
                    }
                }
            } else {
                const mix_bits_raw = try bits.read(8);
                if (mix_bits_raw > 31) return AudioError.InvalidFrameData;
                const mix_bits: u5 = @intCast(mix_bits_raw);
                const mix_res: i32 = @as(i8, @bitCast(@as(u8, @intCast(try bits.read(8)))));

                var modes: [2]u32 = .{ 0, 0 };
                var den_shifts: [2]u5 = .{ 0, 0 };
                var pb_factors: [2]u32 = .{ 0, 0 };
                var num_coefs: [2]usize = .{ 0, 0 };
                var coefs: [2][32]i16 = undefined;

                for (0..elem_ch) |c| {
                    modes[c] = try bits.read(4);
                    den_shifts[c] = @intCast(try bits.read(4));
                    pb_factors[c] = try bits.read(3);
                    num_coefs[c] = try bits.read(5);
                    for (0..num_coefs[c]) |j| {
                        coefs[c][j] = @bitCast(@as(u16, @intCast(try bits.read(16))));
                    }
                }

                const shift_bits: u5 = @intCast(unused_bytes * 8);
                if (unused_bytes > 0) {
                    for (0..num_samples) |s| {
                        extra0[s] = try bits.read(shift_bits);
                        if (elem_ch == 2) extra1[s] = try bits.read(shift_bits);
                    }
                }

                const chan_bits: u6 = @intCast(@min(@as(u32, 32), @as(u32, cfg.bit_depth) -| @as(u32, shift_bits) + @as(u32, if (elem_ch == 2) 1 else 0)));
                for (0..elem_ch) |c| {
                    const pbuf = if (c == 0) pred_buf0 else pred_buf1;
                    const obuf = if (c == 0) out_buf0 else out_buf1;
                    const pb_eff = (@as(u32, cfg.pb) * pb_factors[c]) >> 2;
                    try alacDynDecomp(&bits, pbuf, num_samples, chan_bits, pb_eff, cfg.mb, cfg.kb);
                    alacUnpcBlock(pbuf, obuf, num_samples, coefs[c][0..num_coefs[c]], den_shifts[c], chan_bits, modes[c]);
                }

                if (elem_ch == 2 and mix_res != 0) {
                    for (0..num_samples) |s| {
                        const mid = out_buf0[s];
                        const side = out_buf1[s];
                        const right = mid -% ((side *% mix_res) >> mix_bits);
                        const left = right +% side;
                        out_buf0[s] = left;
                        out_buf1[s] = right;
                    }
                }

                if (unused_bytes > 0) {
                    for (0..num_samples) |s| {
                        out_buf0[s] = @bitCast((@as(u32, @bitCast(out_buf0[s])) << shift_bits) | extra0[s]);
                        if (elem_ch == 2) {
                            out_buf1[s] = @bitCast((@as(u32, @bitCast(out_buf1[s])) << shift_bits) | extra1[s]);
                        }
                    }
                }
            }

            if (channel + elem_ch > cfg.channels or (channel != 0 and frame_samples != num_samples)) return AudioError.InvalidFrameData;
            frame_samples = num_samples;
            for (0..num_samples) |idx| {
                const base = idx * cfg.channels + channel;
                interleaved[base] = math.clamp(@as(f32, @floatFromInt(out_buf0[idx])) * scale, -1.0, 1.0);
                if (elem_ch == 2) interleaved[base + 1] = math.clamp(@as(f32, @floatFromInt(out_buf1[idx])) * scale, -1.0, 1.0);
            }
            channel += elem_ch;
        }
        if (channel != cfg.channels) return AudioError.InvalidFrameData;
        try frames.before(format, sink, frame_samples);
        try sink.write(interleaved[0 .. frame_samples * cfg.channels], format);
    }
    return format;
}

fn decodeMp4Pcm(codec: Mp4Codec, sample_rate: u32, channels: u8, chunks: *Mp4Iterator, sink: pcm_output.Sink) !pcm_output.Format {
    const bps: usize = switch (codec) {
        .pcm_u8 => 1,
        .pcm_s16le, .pcm_s16be => 2,
        .pcm_s24le, .pcm_s24be => 3,
        .pcm_s32le, .pcm_s32be, .pcm_f32le, .pcm_f32be => 4,
        .pcm_f64le, .pcm_f64be => 8,
        else => return AudioError.UnsupportedCodec,
    };

    if (channels == 0) return AudioError.UnsupportedChannelCount;
    const format = pcm_output.Format{ .channels = channels, .sample_rate = sample_rate };
    var samples: [8192]f32 = undefined;
    const capacity = samples.len - samples.len % channels;
    var used: usize = 0;
    while (try chunks.next()) |chunk| {
        if (chunk.len % bps != 0) return AudioError.InvalidFrameData;
        const count = chunk.len / bps;
        if (chunks.stream != null and chunks.stream.?.gap != 0 and used != 0) {
            try sink.write(samples[0..used], format);
            used = 0;
        }
        try chunks.before(format, sink, count / channels);
        var pos: usize = 0;
        for (0..count) |_| {
            const sample: f32 = switch (codec) {
                .pcm_u8 => (@as(f32, @floatFromInt(chunk[pos])) - 128.0) / 128.0,
                .pcm_s16le => @as(f32, @floatFromInt(std.mem.readInt(i16, chunk[pos..][0..2], .little))) / 32768.0,
                .pcm_s16be => @as(f32, @floatFromInt(std.mem.readInt(i16, chunk[pos..][0..2], .big))) / 32768.0,
                .pcm_s24le => blk: {
                    var b: [4]u8 = .{ chunk[pos], chunk[pos + 1], chunk[pos + 2], 0 };
                    if ((b[2] & 0x80) != 0) b[3] = 0xFF;
                    break :blk @as(f32, @floatFromInt(std.mem.readInt(i32, &b, .little))) / 8388608.0;
                },
                .pcm_s24be => blk: {
                    var b: [4]u8 = .{ 0, chunk[pos], chunk[pos + 1], chunk[pos + 2] };
                    if ((b[1] & 0x80) != 0) b[0] = 0xFF;
                    break :blk @as(f32, @floatFromInt(std.mem.readInt(i32, &b, .big))) / 8388608.0;
                },
                .pcm_s32le => @as(f32, @floatFromInt(std.mem.readInt(i32, chunk[pos..][0..4], .little))) / 2147483648.0,
                .pcm_s32be => @as(f32, @floatFromInt(std.mem.readInt(i32, chunk[pos..][0..4], .big))) / 2147483648.0,
                .pcm_f32le => @bitCast(std.mem.readInt(u32, chunk[pos..][0..4], .little)),
                .pcm_f32be => @bitCast(std.mem.readInt(u32, chunk[pos..][0..4], .big)),
                .pcm_f64le => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, chunk[pos..][0..8], .little)))),
                .pcm_f64be => @floatCast(@as(f64, @bitCast(std.mem.readInt(u64, chunk[pos..][0..8], .big)))),
                else => 0.0,
            };
            samples[used] = math.clamp(sample, -1.0, 1.0);
            used += 1;
            if (used == capacity) {
                try sink.write(samples[0..used], format);
                used = 0;
            }
            pos += bps;
        }
    }

    try sink.write(samples[0..used], format);
    return format;
}

/// Extract audio samples from an MP4/M4A container (`stsz`/`stco`/`co64`/`stsc`/`esds`/`alac`/raw PCM)
/// and decode them to an interleaved f32le AudioFrame.
pub fn decodeM4a(allocator: Allocator, data: []const u8) !AudioFrame {
    return pcm_output.collect(allocator, data, decodeM4aTo);
}

pub fn decodeM4aTo(allocator: Allocator, data: []const u8, sink: pcm_output.Sink) !pcm_output.Format {
    if (data.len < 8) return AudioError.TruncatedData;

    var pos: usize = 0;
    while (readMp4Box(data, pos, data.len)) |top| {
        if (std.mem.eql(u8, &top.box_type, "moov")) {
            const movie = data[top.data_start..top.box_end];
            const track = try audioTrack(movie, sink.track_id, &.{});
            var reader = std.Io.Reader.fixed(data[top.box_end..]);
            var stream = Mp4Stream{ .a = allocator, .input = &reader, .position = top.box_end };
            defer stream.packet.deinit(allocator);
            defer stream.fragment.deinit(allocator);
            stream.defaults(movie, track.id);
            return decodeTrack(allocator, track, data, &stream, sink);
        }
        pos = top.box_end;
    }
    return AudioError.InvalidFormat;
}

fn supported(track: Mp4AudioTrack) bool {
    if (track.codec == .unknown or track.channels == 0) return false;
    if (track.codec == .aac) {
        if (track.channels > 2) return false;
        if (track.asc_bytes) |b| {
            const asc = parseAudioSpecificConfig(b) catch return false;
            if (asc.frame_length_flag or asc.audio_object_type != 2 or asc.sbr_present or asc.ps_present or asc.depends_on_core_coder) return false;
        }
    }
    return track.codec != .alac or track.alac_cookie != null;
}

fn audioTrack(movie: []const u8, selected: ?u64, refs: []const TableRef) !Mp4AudioTrack {
    var unsupported: ?Mp4AudioTrack = null;
    var pos: usize = 0;
    while (readMp4Box(movie, pos, movie.len)) |box| {
        if (std.mem.eql(u8, &box.box_type, "trak")) {
            if (try parseTrakForAudio(movie, box.data_start, box.box_end, refs)) |found| {
                if (selected != null and found.id != selected.?) {
                    pos = box.box_end;
                    continue;
                }
                if (!supported(found)) {
                    unsupported = found;
                    pos = box.box_end;
                    continue;
                }
                var track = found;
                if (Mp4Stream.child(movie, "mvhd")) |header| {
                    if (header.len < 16 or header[0] > 1) return AudioError.InvalidHeader;
                    const at: usize = if (header[0] == 1) 20 else 12;
                    if (header.len < at + 4) return AudioError.InvalidHeader;
                    track.movie_scale = std.mem.readInt(u32, header[at..][0..4], .big);
                }
                return track;
            }
        }
        pos = box.box_end;
    }
    if (unsupported) |track| return track;
    if (selected != null) return error.TrackNotFound;
    return AudioError.InvalidFormat;
}

// Map movie presentation intervals onto decoded PCM. Empty edits advance
// the presentation clock without consuming media. Backward edits need seek.
const Presentation = struct {
    target: pcm_output.Sink,
    track: *const Mp4AudioTrack,
    source: u64 = 0,
    ticks: u64 = 0,
    from: u64 = 0,
    left: u64 = 0,
    index: usize = 0,

    fn frames(t: u64, rate: u32, scale: u32) !u64 {
        if (scale == 0) return AudioError.InvalidHeader;
        return math.cast(u64, (@as(u128, t) * rate + scale / 2) / scale) orelse AudioError.InvalidHeader;
    }
    fn next(self: *Presentation, fmt: pcm_output.Format) !bool {
        const e = self.track.edits;
        if (e.len < 8 or e[0] > 1) return AudioError.InvalidHeader;
        const stride: usize = if (e[0] == 1) 20 else 12;
        const n = std.mem.readInt(u32, e[4..8], .big);
        if (n > (e.len - 8) / stride) return AudioError.TruncatedData;
        while (self.index < n) {
            const entry = e[8 + self.index * stride ..][0..stride];
            self.index += 1;
            const duration: u64 = if (e[0] == 1) std.mem.readInt(u64, entry[0..8], .big) else std.mem.readInt(u32, entry[0..4], .big);
            const at: i64 = if (e[0] == 1) std.mem.readInt(i64, entry[8..16], .big) else std.mem.readInt(i32, entry[4..8], .big);
            if (std.mem.readInt(u32, entry[stride - 4 ..][0..4], .big) != 65536) return AudioError.UnsupportedFormat;
            const start = try frames(self.ticks, fmt.sample_rate, self.track.movie_scale);
            self.ticks = try math.add(u64, self.ticks, duration);
            var count = try frames(self.ticks, fmt.sample_rate, self.track.movie_scale) - start;
            if (at == -1) {
                const zeros: [4096]f32 = @splat(0);
                while (count != 0) {
                    const take: usize = @intCast(@min(count, zeros.len / @as(usize, fmt.channels)));
                    try self.target.write(zeros[0 .. take * fmt.channels], fmt);
                    count -= take;
                }
                continue;
            }
            if (at < 0) return AudioError.InvalidHeader;
            self.from = try frames(@intCast(at), fmt.sample_rate, self.track.timescale);
            if (self.from < self.source) return error.SeekRequired;
            self.left = if (duration == 0 and self.index == n) math.maxInt(u64) else count;
            if (self.left != 0) return true;
        }
        return false;
    }
    fn write(ctx: *anyopaque, pcm: []const f32, fmt: pcm_output.Format) !void {
        const self: *Presentation = @ptrCast(@alignCast(ctx));
        var rest = pcm;
        while (rest.len != 0) {
            if (self.left == 0 and !try self.next(fmt)) return;
            const skip: usize = @intCast(@min(rest.len / fmt.channels, self.from -| self.source));
            self.source += skip;
            rest = rest[skip * fmt.channels ..];
            const count: usize = @intCast(@min(rest.len / fmt.channels, self.left));
            try self.target.write(rest[0 .. count * fmt.channels], fmt);
            rest = rest[count * fmt.channels ..];
            self.source += count;
            self.left -= count;
        }
    }
};

fn decodeTrack(allocator: Allocator, track: Mp4AudioTrack, data: []const u8, stream: ?*Mp4Stream, target: pcm_output.Sink) !pcm_output.Format {
    var timeline = Presentation{ .track = &track, .target = target };
    const sink = if (track.edits.len >= 8 and std.mem.readInt(u32, track.edits[4..8], .big) != 0) pcm_output.Sink{ .context = &timeline, .writeFn = Presentation.write } else target;
    if (track.codec == .unknown) return AudioError.UnsupportedCodec;
    if (track.sample_count == 0) {
        if (stream == null or track.id == 0) return AudioError.TruncatedData;
    } else if (track.chunk_offsets.len == 0 or track.stsc_entries.len == 0) return AudioError.TruncatedData;

    // For raw PCM tracks with uniform sample size (e.g. 2 or 4 bytes per sample), extract chunk slices directly.
    const is_pcm = switch (track.codec) {
        .pcm_u8, .pcm_s16le, .pcm_s16be, .pcm_s24le, .pcm_s24be, .pcm_s32le, .pcm_s32be, .pcm_f32le, .pcm_f32be, .pcm_f64le, .pcm_f64be => true,
        else => false,
    };

    if (stream) |st| st.track = &track;
    var frames = Mp4Iterator{ .stream = stream, .data = data, .track = &track, .pcm = is_pcm };
    if (is_pcm) return decodeMp4Pcm(track.codec, track.sample_rate, track.channels, &frames, sink);
    if (track.codec == .alac) {
        const cookie = track.alac_cookie orelse return AudioError.InvalidHeader;
        return decodeAlacFrames(allocator, cookie, &frames, sink);
    }

    // AAC-LC
    if (track.asc_bytes) |asc_bytes| {
        const asc = try parseAudioSpecificConfig(asc_bytes);
        if (asc.frame_length_flag) return AudioError.UnsupportedFormat;
        if (asc.audio_object_type != 2 or asc.sbr_present or asc.ps_present or asc.depends_on_core_coder) return AudioError.UnsupportedCodec;
    }

    return decodeRawTo(allocator, track.sample_rate, track.channels, &frames, sink);
}

// ============================================================================
// Tests
// ============================================================================

test "AacDecoder init" {
    const allocator = std.testing.allocator;

    var decoder = try AacDecoder.init(allocator, 44100, 2, .aac_lc);
    defer decoder.deinit();

    try std.testing.expectEqual(@as(u32, 44100), decoder.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), decoder.channels);
}

test "IMDCT 1024" {
    const allocator = std.testing.allocator;

    var decoder = try AacDecoder.init(allocator, 44100, 2, .aac_lc);
    defer decoder.deinit();

    var spectrum: [FRAME_LEN_LONG]f32 = @splat(0);
    var time_data: [FRAME_LEN_LONG]f32 = undefined;

    spectrum[0] = 1.0; // DC component

    decoder.imdct1024(&spectrum, &time_data);

    // Check output is not all zeros
    var non_zero = false;
    for (time_data) |sample| {
        if (sample != 0) {
            non_zero = true;
            break;
        }
    }
    try std.testing.expect(non_zero);
}

test "AudioSpecificConfig parsing" {
    // AAC-LC (2), 44100 Hz (index 4), stereo (2): 00010 0100 0010 000 -> 0x12 0x10
    const asc = try parseAudioSpecificConfig(&[_]u8{ 0x12, 0x10 });
    try std.testing.expectEqual(@as(u8, 2), asc.audio_object_type);
    try std.testing.expectEqual(@as(u32, 44100), asc.sampling_frequency);
    try std.testing.expectEqual(@as(u8, 2), asc.channels);
}

test "AAC silent raw frame decode" {
    const allocator = std.testing.allocator;
    // Minimal silent mono AAC-LC raw_data_block:
    // ID_SCE (000) | tag (0000) | global_gain (00000000) | ics_reserved (0) |
    // window_seq (00) | window_shape (0) | max_sfb (000000) | predictor (0) |
    // pulse (0) | tns (0) | gain_ctrl (0) | ID_END (111)
    // Total = 32 bits -> 0x00, 0x00, 0x00, 0x07
    const silent_frame = [_]u8{ 0x00, 0x00, 0x00, 0x07 };
    const frames = [_][]const u8{&silent_frame};
    var frame = try decodeRawFrames(allocator, 44100, 1, &frames);
    defer frame.deinit();

    try std.testing.expectEqual(@as(u64, 1024), frame.num_samples);
    try std.testing.expectEqual(@as(u8, 1), frame.channels);
    try std.testing.expectEqual(@as(u32, 44100), frame.sample_rate);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), frame.getSampleF32(0, 0), 0.0001);
}

/// Explicitly allow temporary storage for media preceding the movie index
/// on a non-seekable input. No directory is opened for an indexed stream.
pub const ReplayStats = struct { stored_bytes: u64 = 0, reads: u64 = 0 };

pub const Mp4PipeOptions = struct {
    /// Total file size including the extent headers. Unlimited unless set.
    storage_limit: u64 = math.maxInt(u64),
    stats: ?*ReplayStats = null,
    io: std.Io,
    temp_dir: ?[]const u8 = null,
    cancelled: ?*const std.atomic.Value(bool) = null,

    fn check(self: Mp4PipeOptions) !void {
        if (self.cancelled) |flag| if (flag.load(.acquire)) return error.Cancelled;
        try self.io.checkCancel();
    }

    fn create(self: Mp4PipeOptions, a: Allocator) !std.Io.File {
        const temp = @import("../io/temporary.zig");
        if (self.temp_dir) |path| return temp.create(self.io, path);
        if (@import("builtin").os.tag == .windows) {
            const env = std.process.Environ{ .block = .global };
            const path = try env.getAlloc(a, "TEMP");
            defer a.free(path);
            return temp.create(self.io, path);
        }
        return temp.create(self.io, "/tmp");
    }
};

/// Store the extent directory alongside each payload. Only the current
/// mapping and read-ahead block are resident, even for millions of boxes.
const SavedMedia = struct {
    file: std.Io.File,
    length: u64 = 0,
    base: u64 = 0,
    end: u64 = 0,
    disk: u64 = 0,
    cached: u64 = 0,
    valid: usize = 0,

    fn locate(self: *SavedMedia, options: Mp4PipeOptions, offset: u64) !void {
        if (offset < self.base) {
            self.disk = 0;
            self.end = 0;
        }
        while (offset >= self.end) {
            try options.check();
            if (self.end != 0) self.disk += self.end - self.base;
            var header: [16]u8 = undefined;
            if (self.disk >= self.length or try self.file.readPositionalAll(options.io, &header, self.disk) != header.len) return AudioError.TruncatedData;
            self.base = std.mem.readInt(u64, header[0..8], .little);
            self.end = std.mem.readInt(u64, header[8..16], .little);
            self.disk += header.len;
        }
        if (offset < self.base) return AudioError.TruncatedData;
    }
};

/// Read absolute sample offsets in forward order. Only the movie index, one
/// fragment index and one codec access unit can be resident at a time.
const Mp4Stream = struct {
    a: Allocator,
    input: *std.Io.Reader,
    file: ?*std.Io.File.Reader = null,
    pipe: ?Mp4PipeOptions = null,
    saved: ?SavedMedia = null,
    position: u64 = 0,
    packet: std.ArrayList(u8) = .empty,
    fragment: std.ArrayList(u8) = .empty,
    fragmented: bool = false,
    track: ?*const Mp4AudioTrack = null,
    mvex: []const u8 = &.{},
    in_fragment: bool = false,
    ordinary_frames: u64 = 0,
    clock: u64 = 0,
    gap: u64 = 0,
    duration: u32 = 0,
    explicit_duration: bool = false,
    media_end: u64 = 0,
    runs: []const u8 = &.{},
    base: u64 = 0,
    offset: u64 = 0,
    sample_size: u32 = 0,
    remaining: u32 = 0,
    entries: []const u8 = &.{},
    stride: usize = 0,
    size_at: ?usize = null,

    const Box = struct { kind: [4]u8, start: u64, end: u64 };

    fn check(self: *const Mp4Stream) !void {
        if (self.pipe) |options| try options.check();
    }

    fn saveMedia(self: *Mp4Stream, end: u64) !void {
        if (end == self.position) return;
        const options = self.pipe orelse return error.SeekRequired;
        // A size-zero mdat extends to EOF, leaving no space for a later moov.
        if (end == math.maxInt(u64)) return AudioError.InvalidHeader;
        try options.check();
        const previous = if (self.saved) |saved| saved.length else 0;
        if (options.storage_limit -| previous < 16 or end - self.position > options.storage_limit - previous - 16) return error.TemporaryStorageLimit;
        if (self.saved == null) {
            // Finish the fallible open before assigning the optional. A partial
            // result location would let readMovie close an uninitialized handle.
            const file = try options.create(self.a);
            self.saved = .{ .file = file };
        }
        const saved = &self.saved.?;
        var header: [16]u8 = undefined;
        std.mem.writeInt(u64, header[0..8], self.position, .little);
        std.mem.writeInt(u64, header[8..16], end, .little);
        try saved.file.writePositionalAll(options.io, &header, saved.length);
        saved.length += header.len;
        if (options.stats) |stats| stats.stored_bytes = saved.length;
        while (self.position < end) {
            try options.check();
            if (self.input.bufferedLen() == 0) try self.input.fillMore();
            const n: usize = @intCast(@min(end - self.position, self.input.bufferedLen(), 65536));
            try options.check();
            try saved.file.writePositionalAll(options.io, self.input.buffered()[0..n], saved.length);
            saved.length += n;
            if (options.stats) |stats| stats.stored_bytes = saved.length;
            self.input.toss(n);
            self.position += n;
        }
    }

    fn box(self: *Mp4Stream) !Box {
        try self.check();
        const start = self.position;
        var size: u64 = try self.input.takeInt(u32, .big);
        const kind = (try self.input.takeArray(4)).*;
        if (size == 1) {
            size = try self.input.takeInt(u64, .big);
            self.position = try std.math.add(u64, start, 16);
        } else {
            self.position = try std.math.add(u64, start, 8);
        }
        const end = if (size == 0) math.maxInt(u64) else try math.add(u64, start, size);
        if (end < self.position) return AudioError.InvalidHeader;
        return .{ .kind = kind, .start = start, .end = end };
    }

    fn skipTo(self: *Mp4Stream, target: u64) !void {
        if (target == self.position) return;
        if (self.file) |file| {
            if (target > try file.getSize()) return AudioError.TruncatedData;
            try file.seekTo(target);
        } else {
            if (target < self.position) return error.SeekRequired;
            while (target > self.position) {
                try self.check();
                const n = @min(target - self.position, 65536);
                try self.input.discardAll64(n);
                self.position += n;
            }
        }
        self.position = target;
    }

    // Retain only boxes used by track selection, edits and decoding. Skip
    // artwork and unrelated metadata in place, including on non-seekable input.
    fn movieChildren(self: *Mp4Stream, end: u64, dest: *std.ArrayList(u8), refs: *std.ArrayList(TableRef), depth: u8) anyerror!void {
        if (depth > 6) return AudioError.InvalidHeader;
        const limit = 16 * 1024 * 1024;
        while (self.position < end) {
            if (end == math.maxInt(u64) and !try @import("../core/encoded.zig").more(self.input)) break;
            if (end - self.position < 8) return AudioError.TruncatedData;
            var b = try self.box();
            if (b.end == math.maxInt(u64)) b.end = end;
            if (b.end > end or self.position > b.end) return AudioError.TruncatedData;
            const k = std.mem.readInt(u32, &b.kind, .big);
            const nested = switch (k) {
                tag("trak"), tag("mdia"), tag("minf"), tag("stbl"), tag("edts"), tag("mvex") => true,
                tag("tkhd"), tag("mdhd"), tag("hdlr"), tag("mvhd"), tag("elst"), tag("stsd"), tag("stsz"), tag("stz2"), tag("stco"), tag("co64"), tag("stsc"), tag("trex") => false,
                else => {
                    try self.skipTo(b.end);
                    continue;
                },
            };
            if (dest.items.len > limit - 8) return error.IndexTooLarge;
            const pos = dest.items.len;
            try dest.appendSlice(self.a, &.{ 0, 0, 0, 0 });
            try dest.appendSlice(self.a, &b.kind);
            if (nested) {
                try self.movieChildren(b.end, dest, refs, depth + 1);
            } else {
                var n = b.end - self.position;
                const header: usize = switch (k) {
                    tag("stsz"), tag("stz2") => 12,
                    tag("stco"), tag("co64"), tag("stsc") => 8,
                    else => 0,
                };
                if (self.file != null and header != 0 and n > 4096) {
                    try refs.append(self.a, .{ .header = pos + 8, .offset = self.position + header, .len = n - header, .file = self.file.? });
                    n = header;
                }
                if (n > limit - dest.items.len) return error.IndexTooLarge;
                const buf = try dest.addManyAsSlice(self.a, @intCast(n));
                try self.input.readSliceAll(buf);
                self.position += n;
                try self.skipTo(b.end);
            }
            std.mem.writeInt(u32, dest.items[pos..][0..4], @intCast(dest.items.len - pos), .big);
        }
    }

    fn tag(comptime name: *const [4]u8) u32 {
        return std.mem.readInt(u32, name, .big);
    }

    fn readIndex(self: *Mp4Stream, end: u64, dest: *std.ArrayList(u8)) !void {
        const limit = 16 * 1024 * 1024;
        if (end == math.maxInt(u64)) {
            // A final size-zero moov extends to EOF. Grow only the index,
            // subject to the same bound as explicitly sized movie boxes.
            dest.clearRetainingCapacity();
            while (true) {
                try self.check();
                if (self.input.bufferedLen() == 0) self.input.fillMore() catch |e| switch (e) {
                    error.EndOfStream => return,
                    else => return e,
                };
                const bytes = self.input.buffered();
                if (bytes.len > limit - dest.items.len) return error.IndexTooLarge;
                try dest.appendSlice(self.a, bytes);
                self.input.toss(bytes.len);
                self.position = try math.add(u64, self.position, bytes.len);
            }
        }
        const len = end - self.position;
        if (len > limit) return error.IndexTooLarge;
        try dest.resize(self.a, @intCast(len));
        var offset: usize = 0;
        while (offset < dest.items.len) {
            try self.check();
            const n = @min(dest.items.len - offset, 65536);
            try self.input.readSliceAll(dest.items[offset..][0..n]);
            offset += n;
        }
        self.position = end;
    }

    fn readAt(self: *Mp4Stream, offset: u64, len: usize) ![]const u8 {
        if (len == 0 or len > 16 * 1024 * 1024) return error.PacketTooLarge;
        try self.check();
        if (self.saved) |*saved| {
            if (offset < self.position) {
                const options = self.pipe.?;
                try saved.locate(options, offset);
                if (len > saved.end - offset) return AudioError.TruncatedData;
                const within = offset -| saved.cached;
                if (offset >= saved.cached and within <= saved.valid and len <= saved.valid - within)
                    return self.packet.items[@intCast(within)..][0..len];
                const size: usize = @intCast(@min(saved.end - offset, @max(len, 32768)));
                try self.packet.resize(self.a, size);
                const n = try saved.file.readPositionalAll(options.io, self.packet.items, saved.disk + (offset - saved.base));
                if (options.stats) |stats| stats.reads += 1;
                if (n != size) return AudioError.TruncatedData;
                saved.cached = offset;
                saved.valid = n;
                return self.packet.items[0..len];
            }
            saved.valid = 0;
        }
        try self.skipTo(offset);
        try self.packet.resize(self.a, len);
        try self.input.readSliceAll(self.packet.items);
        self.position = try math.add(u64, offset, len);
        return self.packet.items;
    }

    fn child(data: []const u8, kind: *const [4]u8) ?[]const u8 {
        var pos: usize = 0;
        while (readMp4Box(data, pos, data.len)) |b| {
            if (std.mem.eql(u8, &b.box_type, kind)) return data[b.data_start..b.box_end];
            pos = b.box_end;
        }
        return null;
    }

    fn defaults(self: *Mp4Stream, movie: []const u8, _: u32) void {
        self.mvex = child(movie, "mvex") orelse return;
        self.fragmented = true;
    }

    const Defaults = struct { size: u32 = 0, duration: u32 = 0, description: u32 = 1 };
    fn lookup(self: *Mp4Stream, id: u32) Defaults {
        var pos: usize = 0;
        while (readMp4Box(self.mvex, pos, self.mvex.len)) |b| {
            pos = b.box_end;
            if (!std.mem.eql(u8, &b.box_type, "trex")) continue;
            const d = self.mvex[b.data_start..b.box_end];
            if (d.len >= 24 and std.mem.readInt(u32, d[4..8], .big) == id) return .{
                .description = std.mem.readInt(u32, d[8..12], .big),
                .duration = std.mem.readInt(u32, d[12..16], .big),
                .size = std.mem.readInt(u32, d[16..20], .big),
            };
        }
        return .{};
    }

    fn findRuns(self: *Mp4Stream, moof: Box, track_id: u32) !void {
        try self.readIndex(moof.end, &self.fragment);
        const data = self.fragment.items;
        var previous_end = moof.start;
        var pos: usize = 0;
        while (readMp4Box(data, pos, data.len)) |b| {
            pos = b.box_end;
            if (!std.mem.eql(u8, &b.box_type, "traf")) continue;
            const traf = data[b.data_start..b.box_end];
            const tfhd = child(traf, "tfhd") orelse return AudioError.InvalidHeader;
            var r = std.Io.Reader.fixed(tfhd);
            if (tfhd.len < 8) return AudioError.InvalidHeader;
            const flags = try r.takeInt(u32, .big);
            const id = try r.takeInt(u32, .big);
            const def = self.lookup(id);
            self.base = if (flags & 1 != 0) try r.takeInt(u64, .big) else if (flags & 0x20000 != 0) moof.start else previous_end;
            const desc = if (flags & 2 != 0) try r.takeInt(u32, .big) else def.description;
            self.duration = if (flags & 8 != 0) try r.takeInt(u32, .big) else def.duration;
            self.sample_size = if (flags & 16 != 0) try r.takeInt(u32, .big) else def.size;
            self.runs = traf;
            self.offset = self.base;
            if (id != track_id) {
                // A following traf may inherit the end of this track's data.
                while (try self.nextRun()) {
                    if (self.size_at) |at| {
                        for (0..self.remaining) |i| {
                            const n = std.mem.readInt(u32, self.entries[i * self.stride + at ..][0..4], .big);
                            self.offset = try math.add(u64, self.offset, n);
                        }
                    } else self.offset = try math.add(u64, self.offset, @as(u64, self.sample_size) * self.remaining);
                    self.remaining = 0;
                }
                previous_end = self.offset;
                continue;
            }
            if (self.track) |track| try track.checkDescription(desc);
            if (child(traf, "tfdt")) |d| {
                if (d.len < 8 or d[0] > 1 or (d[0] == 1 and d.len < 12)) return AudioError.InvalidHeader;
                const t: u64 = if (d[0] == 1) std.mem.readInt(u64, d[4..12], .big) else std.mem.readInt(u32, d[4..8], .big);
                if (t < self.clock) return error.UnsupportedTimeline;
                self.gap = t - self.clock;
                self.clock = t;
            }
            return;
        }
    }

    fn nextRun(self: *Mp4Stream) !bool {
        while (readMp4Box(self.runs, 0, self.runs.len)) |b| {
            const data = self.runs[b.data_start..b.box_end];
            self.runs = self.runs[b.box_end..];
            if (!std.mem.eql(u8, &b.box_type, "trun")) continue;
            if (data.len < 8) return AudioError.InvalidHeader;
            var r = std.Io.Reader.fixed(data);
            const flags = try r.takeInt(u32, .big);
            self.remaining = try r.takeInt(u32, .big);
            if (flags & 1 != 0) {
                const delta = try r.takeInt(i32, .big);
                self.offset = std.math.cast(u64, @as(i128, self.base) + delta) orelse return AudioError.InvalidHeader;
            }
            if (flags & 4 != 0) try r.discardAll(4);
            self.stride = @as(usize, @popCount(flags & 0xf00)) * 4;
            self.explicit_duration = flags & 0x100 != 0;
            self.size_at = if (flags & 0x200 != 0) (if (flags & 0x100 != 0) @as(usize, 4) else 0) else null;
            self.entries = r.buffered();
            if (self.stride != 0 and self.remaining > self.entries.len / self.stride) return AudioError.TruncatedData;
            if (self.remaining > 0) return true;
        }
        self.runs = &.{};
        return false;
    }

    fn fragmentPacket(self: *Mp4Stream, track_id: u32) !?[]const u8 {
        while (self.remaining == 0) {
            if (self.media_end != 0) {
                if (try self.nextRun()) break;
                if (self.media_end == math.maxInt(u64)) return null;
                try self.skipTo(self.media_end);
                self.media_end = 0;
            }
            if (!try @import("../core/encoded.zig").more(self.input)) {
                if (self.runs.len != 0) return AudioError.TruncatedData;
                return null;
            }
            const b = try self.box();
            if (std.mem.eql(u8, &b.kind, "moof")) {
                if (self.runs.len != 0) return AudioError.TruncatedData;
                try self.findRuns(b, track_id);
            } else if (std.mem.eql(u8, &b.kind, "mdat") and self.runs.len > 0) {
                self.media_end = b.end;
            } else try self.skipTo(b.end);
        }
        const size = if (self.size_at) |at| std.mem.readInt(u32, self.entries[at..][0..4], .big) else self.sample_size;
        if (self.offset > self.media_end or size > self.media_end - self.offset) return AudioError.TruncatedData;
        const duration = if (self.explicit_duration) std.mem.readInt(u32, self.entries[0..4], .big) else self.duration;
        if (duration == 0) return error.UnsupportedTimeline;
        self.clock = try math.add(u64, self.clock, duration);
        const bytes = try self.readAt(self.offset, size);
        self.entries = self.entries[self.stride..];
        self.offset += size;
        self.remaining -= 1;
        return bytes;
    }
};

pub fn decodeM4aReader(a: Allocator, input: *std.Io.Reader, sink: pcm_output.Sink) !pcm_output.Format {
    return readMovie(a, input, null, null, sink);
}

/// Decode non-seekable MP4. Only mdat payloads before moov go to disk.
/// Reading stops at the last required sample, without waiting for EOF.
pub fn decodeM4aPipe(a: Allocator, input: *std.Io.Reader, options: Mp4PipeOptions, sink: pcm_output.Sink) !pcm_output.Format {
    if (options.stats) |stats| stats.* = .{};
    if (options.cancelled) |flag| return @import("../io/interruptible.zig").run(options.io, flag, readMovie, .{ a, input, null, options, sink });
    return readMovie(a, input, null, options, sink);
}

/// Use positional access for files whose movie index follows the media.
pub fn decodeM4aFile(a: Allocator, file: *std.Io.File.Reader, sink: pcm_output.Sink) !pcm_output.Format {
    _ = try file.getSize();
    try file.seekTo(0);
    return readMovie(a, &file.interface, file, null, sink);
}

fn readMovie(a: Allocator, input: *std.Io.Reader, file: ?*std.Io.File.Reader, pipe: ?Mp4PipeOptions, sink: pcm_output.Sink) anyerror!pcm_output.Format {
    if (input.buffer.len < 12) return error.BufferTooSmall;
    var stream = Mp4Stream{ .a = a, .input = input, .file = file, .pipe = pipe };
    defer if (stream.saved) |saved| saved.file.close(pipe.?.io);
    defer stream.packet.deinit(a);
    defer stream.fragment.deinit(a);
    var movie: std.ArrayList(u8) = .empty;
    defer movie.deinit(a);
    while (true) {
        const b = try stream.box();
        if (file == null and std.mem.eql(u8, &b.kind, "mdat")) {
            try stream.saveMedia(b.end);
            continue;
        }
        if (std.mem.eql(u8, &b.kind, "moov")) {
            var refs: std.ArrayList(TableRef) = .empty;
            defer refs.deinit(a);
            const end = if (b.end == math.maxInt(u64) and file != null) try file.?.getSize() else b.end;
            try stream.movieChildren(end, &movie, &refs, 0);
            const track = try audioTrack(movie.items, sink.track_id, refs.items);
            stream.defaults(movie.items, track.id);
            return decodeTrack(a, track, &.{}, &stream, sink);
        }
        try stream.skipTo(b.end);
    }
}

test "late MP4 leaves replay storage unowned when opening the directory fails" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const missing = try std.fs.path.join(a, &.{ root, "missing" });
    defer a.free(missing);
    var input = std.Io.Reader.fixed("payload");
    var stream = Mp4Stream{
        .a = a,
        .input = &input,
        .pipe = .{ .io = io, .temp_dir = missing },
    };
    try std.testing.expectError(error.FileNotFound, stream.saveMedia(7));
    try std.testing.expect(stream.saved == null);
    try std.testing.expectEqual(0, stream.position);
}

test "compact sample sizes include odd trailing nibbles" {
    for ([_]u8{ 4, 8, 16 }) |bits| {
        var table: [26]u8 = @splat(0);
        std.mem.writeInt(u32, table[0..4], table.len, .big);
        @memcpy(table[4..8], "stz2");
        table[15] = bits;
        table[19] = 3;
        switch (bits) {
            4 => @memcpy(table[20..22], &[_]u8{ 0x12, 0x30 }),
            8 => @memcpy(table[20..23], &[_]u8{ 1, 2, 3 }),
            else => @memcpy(table[20..26], &[_]u8{ 0, 1, 0, 2, 0, 3 }),
        }
        var track: Mp4AudioTrack = .{};
        try parseStbl(&table, 0, table.len, &track, &.{});
        var page: Page = .{};
        for (0..3) |i| try std.testing.expectEqual(i + 1, try track.sampleSize(i, &page));
    }
}

test "MP4 selection never silently substitutes another track" {
    const data = @embedFile("../fixtures/tone.m4a");
    var output = pcm_output.Collector{ .allocator = std.testing.allocator };
    defer output.deinit();
    var sink = output.sink();
    sink.track_id = 999;
    try std.testing.expectError(error.TrackNotFound, decodeM4aTo(std.testing.allocator, data, sink));
}

test "seekable table pages cross boundaries without disturbing the media cursor" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const file = try tmp.dir.createFile(io, "index", .{ .read = true });
    defer file.close(io);
    var bytes: [8192]u8 = @splat(0);
    std.mem.writeInt(u32, bytes[4094..4098], 998, .big);
    try file.writeStreamingAll(io, &bytes);
    var buf: [128]u8 = undefined;
    var reader = file.reader(io, &buf);
    const table = try Table.init(&.{}, &.{.{ .file = &reader, .header = 8, .offset = 0, .len = bytes.len }}, 8, bytes.len);
    var page: Page = .{};
    try std.testing.expectEqual(0, try table.int(u32, 0, &page));
    try std.testing.expectEqual(998, try table.int(u32, 4094, &page));
    try std.testing.expectEqual(0, reader.logicalPos());
}

test "fragment decode-time gaps insert silence before the next packet" {
    const a = std.testing.allocator;
    const original = @embedFile("../fixtures/tone.fragmented.m4a");
    const bytes = try a.dupe(u8, original);
    defer a.free(bytes);
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, bytes, pos, "tfdt")) |at| {
        pos = at + 16;
        const t = std.mem.readInt(u64, bytes[at + 8 ..][0..8], .big);
        if (t > 0) std.mem.writeInt(u64, bytes[at + 8 ..][0..8], t + 4800, .big);
    }
    var base = try decodeM4a(a, original);
    defer base.deinit();
    var gap = try decodeM4a(a, bytes);
    defer gap.deinit();
    try std.testing.expectEqual(base.num_samples + 4800, gap.num_samples);
    const stride = @as(usize, 4) * base.channels;
    try std.testing.expect(std.mem.allEqual(u8, gap.data[4096 * stride .. 8896 * stride], 0));
}

test "implicit second traf starts at the end of the preceding track" {
    const bytes = "\x00\x00\x00\x6c\x6d\x6f\x6f\x66\x00\x00\x00\x34\x74\x72\x61\x66\x00\x00\x00\x18\x74\x66\x68\x64\x00\x02\x00\x18\x00\x00\x00\x02\x00\x00\x04\x00\x00\x00\x00\x03\x00\x00\x00\x14\x74\x72\x75\x6e\x00\x00\x00\x01\x00\x00\x00\x01\x00\x00\x00\x74\x00\x00\x00\x30\x74\x72\x61\x66\x00\x00\x00\x18\x74\x66\x68\x64\x00\x00\x00\x18\x00\x00\x00\x01\x00\x00\x04\x00\x00\x00\x00\x02\x00\x00\x00\x10\x74\x72\x75\x6e\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00\x00\x0d\x6d\x64\x61\x74\x78\x79\x7a\x75\x76";
    var input = std.Io.Reader.fixed(bytes);
    const a = std.testing.allocator;
    var stream = Mp4Stream{ .a = a, .input = &input };
    defer stream.packet.deinit(a);
    defer stream.fragment.deinit(a);
    try std.testing.expectEqualSlices(u8, "uv", (try stream.fragmentPacket(1)).?);
}
