// Home Audio Library - Full RFC 6716 / RFC 8251 Opus Decoder
// Complete pure-Zig Opus decoder supporting:
// - Range decoder (front symbols + trailing raw bits + Laplace)
// - TOC & multi-frame packet framing (codes 0..3, CBR/VBR/padding)
// - SILK fixed-point speech decoder (8/12/16 kHz -> 48 kHz allpass + 12-phase FIR resampler)
// - CELT floating-point music decoder (48 kHz, PVQ, band energies, mixed-radix FFT IMDCT, comb postfilter)
// - Hybrid mode, mode transitions, and redundancy frames
// - Ogg Opus container demuxing (pre-skip, output gain, end-padding granule trim)
// - Raw packet decoding for WebM/Matroska/RTP

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;

const frame_mod = @import("../core/frame.zig");
const AudioFrame = frame_mod.AudioFrame;

const err_mod = @import("../core/error.zig");
const AudioError = err_mod.AudioError;

const ogg = @import("../formats/ogg.zig");
const opus_fmt = @import("../formats/opus.zig");

const tables = @import("opus_tables.zig");

// ============================================================================
// Constants
// ============================================================================

const MAX_CHANNELS = 2;
const MAX_FRAME_SIZE = 5760; // 120 ms at 48 kHz
const FS: usize = 48000;
const F20: usize = FS / 50; // 960
const F10: usize = F20 >> 1; // 480
const F5: usize = F10 >> 1; // 240
const F2_5: usize = F5 >> 1; // 120

// Range decoder constants
const SYM_BITS: u5 = 8;
const CODE_BITS: i32 = 32;
const SYM_MAX: u32 = 255;
const CODE_TOP: u32 = 1 << 31;
const CODE_BOT: u32 = 1 << 23;
const CODE_EXTRA: u5 = 7;
const UINT_BITS: u32 = 8;
const WINDOW_SIZE: u6 = 32;
const BITRES: u5 = 3;

// SILK constants
const MAX_NB_SUBFR: usize = 4;
const MAX_LPC_ORDER: usize = 16;
const MIN_LPC_ORDER: usize = 10;
const LTP_ORDER: usize = 5;
const MAX_SILK_FRAME_LENGTH: usize = 320;
const MAX_SUB_FRAME_LENGTH: usize = 80;
const SHELL_CODEC_FRAME_LENGTH: usize = 16;
const LOG2_SHELL_CODEC_FRAME_LENGTH: u5 = 4;
const SILK_MAX_PULSES: i32 = 16;
const N_RATE_LEVELS: usize = 10;
const NLSF_QUANT_MAX_AMPLITUDE: i32 = 4;
const N_LEVELS_QGAIN: i32 = 64;
const MAX_DELTA_GAIN_QUANT: i32 = 36;
const MIN_DELTA_GAIN_QUANT: i32 = -4;
const QUANT_LEVEL_ADJUST_Q10: i32 = 80;
const MAX_LPC_STABILIZE_ITERATIONS: usize = 16;
const STEREO_INTERP_LEN_MS: usize = 8;
const BWE_AFTER_LOSS_Q16: i32 = 63570;
const TYPE_NO_VOICE_ACTIVITY: i32 = 0;
const TYPE_VOICED: i32 = 2;
const CODE_INDEPENDENTLY: i32 = 0;
const CODE_INDEPENDENTLY_NO_LTP_SCALING: i32 = 1;
const CODE_CONDITIONALLY: i32 = 2;
const FLAG_DECODE_NORMAL: i32 = 0;
const FLAG_PACKET_LOST: i32 = 1;
const INT32_MAX: i32 = math.maxInt(i32);
const INT32_MIN: i32 = math.minInt(i32);
const OFFSET_GAIN: i32 = @divTrunc(2 * 128, 6) + 16 * 128;
const INV_SCALE_Q16: i32 = @divTrunc(65536 * @divTrunc((88 - 2) * 128, 6), N_LEVELS_QGAIN - 1);
const A_LIMIT: i32 = 16773022; // trunc(0.99975 * (1 << 24) + 0.5)
const INV_GAIN_MIN_Q30: i32 = 107374; // trunc((1 / 1e4) * (1 << 30) + 0.5)
const QA: u5 = 16;

// CELT constants
const NB_EBANDS: usize = 21;
const CELT_FRAME_SIZE: usize = 960;
const OVERLAP: usize = 120;
const SHORT_MDCT_SIZE: usize = 120;
const MAX_LM: usize = 3;
const NB_ALLOC_VECTORS: usize = 11;
const PREEMPH: f32 = 0.85000610;
const DECODE_BUFFER_SIZE: usize = 2048;
const COMBFILTER_MINPERIOD: usize = 15;
const MAX_FINE_BITS: i32 = 8;
const FINE_OFFSET: i32 = 21;
const QTHETA_OFFSET: i32 = 4;
const QTHETA_OFFSET_TWOPHASE: i32 = 16;
const LOG_MAX_PSEUDO: usize = 6;
const ALLOC_STEPS: u5 = 6;
const SPREAD_NONE: usize = 0;
const SPREAD_NORMAL: usize = 2;
const SPREAD_AGGRESSIVE: usize = 3;
const EPSILON: f32 = 1e-15;
const VERY_SMALL: f32 = 1e-30;

// Opus modes & bandwidths
const MODE_NONE: u16 = 0;
const MODE_SILK_ONLY: u16 = 1000;
const MODE_HYBRID: u16 = 1001;
const MODE_CELT_ONLY: u16 = 1002;

const BANDWIDTH_NARROWBAND: u8 = 0;
const BANDWIDTH_MEDIUMBAND: u8 = 1;
const BANDWIDTH_WIDEBAND: u8 = 2;
const BANDWIDTH_SUPERWIDEBAND: u8 = 3;
const BANDWIDTH_FULLBAND: u8 = 4;

// ============================================================================
// Range Decoder (RFC 6716 section 4.1)
// ============================================================================

inline fn ilog(v: u32) u32 {
    return if (v == 0) 0 else 32 - @as(u32, @clz(v));
}

inline fn copyForwards(comptime T: type, dst: []T, src: []const T) void {
    for (0..dst.len) |i| dst[i] = src[i];
}

const RangeDecoder = struct {
    buffer: []const u8,
    storage: usize,
    offset: usize,
    end_offset: usize,
    end_window: u32,
    end_bits: u6,
    nbits_total: i32,
    rng: u32,
    val: u32,
    rem: u32,
    ext: u32,
    had_error: bool,

    fn init(buffer: []const u8, storage: usize) RangeDecoder {
        var self = RangeDecoder{
            .buffer = buffer,
            .storage = @min(storage, buffer.len),
            .offset = 0,
            .end_offset = 0,
            .end_window = 0,
            .end_bits = 0,
            .nbits_total = CODE_BITS + 1 - @divTrunc(CODE_BITS - @as(i32, CODE_EXTRA), @as(i32, SYM_BITS)) * @as(i32, SYM_BITS),
            .rng = @as(u32, 1) << CODE_EXTRA,
            .val = 0,
            .rem = 0,
            .ext = 0,
            .had_error = false,
        };
        self.rem = self.readByte();
        self.val = self.rng - 1 - (self.rem >> (SYM_BITS - CODE_EXTRA));
        self.normalize();
        return self;
    }

    fn readByte(self: *RangeDecoder) u32 {
        if (self.offset < self.storage) {
            const b = self.buffer[self.offset];
            self.offset += 1;
            return b;
        }
        return 0;
    }

    fn readByteFromEnd(self: *RangeDecoder) u32 {
        if (self.end_offset < self.storage) {
            self.end_offset += 1;
            return self.buffer[self.storage - self.end_offset];
        }
        return 0;
    }

    fn normalize(self: *RangeDecoder) void {
        while (self.rng <= CODE_BOT) {
            self.nbits_total += SYM_BITS;
            self.rng <<= SYM_BITS;
            var sym: u32 = self.rem;
            self.rem = self.readByte();
            sym = ((sym << SYM_BITS) | self.rem) >> (SYM_BITS - CODE_EXTRA);
            self.val = ((self.val << SYM_BITS) +% (SYM_MAX & ~sym)) & (CODE_TOP - 1);
        }
    }

    fn decode(self: *RangeDecoder, ft: u32) u32 {
        self.ext = self.rng / ft;
        const s = self.val / self.ext;
        return ft - @min(s + 1, ft);
    }

    fn decodeBin(self: *RangeDecoder, bit_count: u5) u32 {
        self.ext = self.rng >> bit_count;
        const s = self.val / self.ext;
        const total = @as(u32, 1) << bit_count;
        return total - @min(s + 1, total);
    }

    fn update(self: *RangeDecoder, fl: u32, fh: u32, ft: u32) void {
        const s = self.ext *% (ft -% fh);
        self.val -%= s;
        self.rng = if (fl > 0) self.ext *% (fh -% fl) else self.rng -% s;
        self.normalize();
    }

    fn bitLogp(self: *RangeDecoder, logp: u5) u32 {
        const r = self.rng;
        const d = self.val;
        const s = r >> logp;
        const ret: u32 = if (d < s) 1 else 0;
        if (ret == 0) self.val = d -% s;
        self.rng = if (ret != 0) s else r -% s;
        self.normalize();
        return ret;
    }

    fn icdf(self: *RangeDecoder, table: []const u8, ftb: u5) u32 {
        var s = self.rng;
        const d = self.val;
        const r = s >> ftb;
        var ret: usize = 0;
        var t: u32 = s;
        while (true) {
            t = s;
            const entry: u32 = if (ret < table.len) table[ret] else 0;
            s = r *% entry;
            if (d < s and ret + 1 < table.len) {
                ret += 1;
            } else {
                break;
            }
        }
        self.val = d -% s;
        self.rng = t -% s;
        self.normalize();
        return @intCast(ret);
    }

    fn uint(self: *RangeDecoder, ft_in: u32) u32 {
        if (ft_in <= 1) return 0;
        var ft = ft_in - 1;
        var ftb = ilog(ft);
        if (ftb > UINT_BITS) {
            ftb -= UINT_BITS;
            const f = (ft >> @intCast(ftb)) + 1;
            const s = self.decode(f);
            self.update(s, s + 1, f);
            const t = (s << @intCast(ftb)) | self.bits(@intCast(ftb));
            if (t <= ft) return t;
            self.had_error = true;
            return ft;
        }
        ft += 1;
        const s = self.decode(ft);
        self.update(s, s + 1, ft);
        return s;
    }

    fn bits(self: *RangeDecoder, count: u6) u32 {
        if (count == 0) return 0;
        var window = self.end_window;
        var available = self.end_bits;
        if (available < count) {
            while (true) {
                window |= self.readByteFromEnd() << @intCast(available);
                available += SYM_BITS;
                if (available > WINDOW_SIZE - SYM_BITS) break;
            }
        }
        const ret: u32 = if (count == 32)
            window
        else
            window & ((@as(u32, 1) << @intCast(count)) - 1);
        window = if (count == 32) 0 else window >> @intCast(count);
        available -= count;
        self.end_window = window;
        self.end_bits = available;
        self.nbits_total += @intCast(count);
        return ret;
    }

    fn tell(self: *const RangeDecoder) i32 {
        return self.nbits_total - @as(i32, @intCast(ilog(self.rng)));
    }

    fn tellFrac(self: *const RangeDecoder) i32 {
        const correction = [8]u32{ 35733, 38967, 42495, 46340, 50535, 55109, 60097, 65535 };
        const nbits = self.nbits_total * 8;
        var l = ilog(self.rng);
        const shift: u5 = if (l > 16) @intCast(l - 16) else 0;
        const r = self.rng >> shift;
        var b: u32 = (r >> 12) -| 8;
        if (b < 8 and r > correction[b]) b += 1;
        l = l * 8 + b;
        return nbits - @as(i32, @intCast(l));
    }

    fn laplace(self: *RangeDecoder, fs_in: u32, decay: u32) i32 {
        var val: i32 = 0;
        var fs: u32 = fs_in;
        const fm = self.decodeBin(15);
        var fl: u32 = 0;
        if (fm >= fs) {
            val += 1;
            fl = fs;
            fs = laplaceFreq1(fs, decay) + 1;
            while (fs > 1 and fm >= fl + 2 * fs) {
                fs *= 2;
                fl += fs;
                fs = @intCast((@as(u64, fs - 2) * decay) >> 15);
                fs += 1;
                val += 1;
            }
            if (fs <= 1) {
                const di = (fm - fl) >> 1;
                val += @intCast(di);
                fl += 2 * di;
            }
            if (fm < fl + fs) {
                val = -val;
            } else {
                fl += fs;
            }
        }
        self.update(fl, @min(fl + fs, 32768), 32768);
        return val;
    }
};

inline fn laplaceFreq1(fs0: u32, decay: u32) u32 {
    const ft: i32 = 32768 - 32 - @as(i32, @intCast(fs0));
    const res: i32 = @intCast((@as(i64, ft) * @as(i64, 16384 - @as(i32, @intCast(decay)))) >> 15);
    return if (res > 0) @intCast(res) else 0;
}

// ============================================================================
// SILK Fixed-Point Helpers
// ============================================================================

inline fn i16Trunc(x: i32) i16 {
    return @bitCast(@as(u16, @truncate(@as(u32, @bitCast(x)))));
}

inline fn shl32(a: i32, s: u5) i32 {
    return @bitCast(@as(u32, @bitCast(a)) << s);
}

inline fn smulbb(a: i32, b: i32) i32 {
    return @as(i32, i16Trunc(a)) * @as(i32, i16Trunc(b));
}

inline fn smlabb(a: i32, b: i32, c: i32) i32 {
    return a +% smulbb(b, c);
}

inline fn smulwb(a: i32, b: i32) i32 {
    return @intCast((@as(i64, a) * @as(i64, i16Trunc(b))) >> 16);
}

inline fn smlawb(a: i32, b: i32, c: i32) i32 {
    return a +% smulwb(b, c);
}

inline fn rshiftRound(a: i32, shift: u5) i32 {
    return if (shift == 1)
        (a >> 1) +% (a & 1)
    else
        ((a >> (shift - 1)) +% 1) >> 1;
}

inline fn smulww(a: i32, b: i32) i32 {
    return smulwb(a, b) +% (a *% rshiftRound(b, 16));
}

inline fn smlaww(a: i32, b: i32, c: i32) i32 {
    return a +% smulww(b, c);
}

inline fn sat16(x: i32) i16 {
    return @intCast(math.clamp(x, -32768, 32767));
}

inline fn addSat32(a: i32, b: i32) i32 {
    return a +| b;
}

inline fn subSat32(a: i32, b: i32) i32 {
    return a -| b;
}

inline fn limit32(a: i32, lim1: i32, lim2: i32) i32 {
    return if (lim1 > lim2) math.clamp(a, lim2, lim1) else math.clamp(a, lim1, lim2);
}

inline fn lshiftSat32(a: i32, shift: u5) i32 {
    return shl32(limit32(a, INT32_MIN >> shift, INT32_MAX >> shift), shift);
}

inline fn smmul(a: i32, b: i32) i32 {
    return @intCast((@as(i64, a) * @as(i64, b)) >> 32);
}

inline fn rshiftRound64(a: i64, shift: u6) i64 {
    return if (shift == 1)
        (a >> 1) +% (a & 1)
    else
        ((a >> (shift - 1)) +% 1) >> 1;
}

inline fn silkRand(seed: i32) i32 {
    return 907633515 +% (seed *% 196314165);
}

fn inverse32VarQ(b32: i32, qres: i32) i32 {
    if (b32 == 0) return 0;
    const b_abs: u32 = @abs(b32);
    const b_headrm: i32 = @as(i32, @intCast(@clz(b_abs))) - 1;
    const b32_nrm: i32 = if (b_headrm >= 0) shl32(b32, @intCast(b_headrm)) else b32 >> 1;
    const denom = b32_nrm >> 16;
    if (denom == 0) return 0;
    const b32_inv: i32 = @divTrunc(INT32_MAX >> 2, denom);
    var result: i32 = shl32(b32_inv, 16);
    const err_q32: i32 = shl32((@as(i32, 1) << 29) -% smulwb(b32_nrm, b32_inv), 3);
    result = smlaww(result, err_q32, b32_inv);
    const lshift: i32 = 61 - b_headrm - qres;
    if (lshift <= 0) {
        const s: u5 = @intCast(@min(31, -lshift));
        return lshiftSat32(result, s);
    }
    return if (lshift < 32) result >> @intCast(lshift) else 0;
}

fn div32VarQ(a32: i32, b32: i32, qres: i32) i32 {
    if (a32 == 0 or b32 == 0) return 0;
    const a_headrm: i32 = @as(i32, @intCast(@clz(@abs(a32)))) - 1;
    var a32_nrm: i32 = if (a_headrm >= 0) shl32(a32, @intCast(a_headrm)) else a32 >> 1;
    const b_headrm: i32 = @as(i32, @intCast(@clz(@abs(b32)))) - 1;
    const b32_nrm: i32 = if (b_headrm >= 0) shl32(b32, @intCast(b_headrm)) else b32 >> 1;
    const denom = b32_nrm >> 16;
    if (denom == 0) return 0;
    const b32_inv: i32 = @divTrunc(INT32_MAX >> 2, denom);
    var result: i32 = smulwb(a32_nrm, b32_inv);
    a32_nrm -%= shl32(smmul(b32_nrm, result), 3);
    result = smlawb(result, a32_nrm, b32_inv);
    const lshift: i32 = 29 + a_headrm - b_headrm - qres;
    if (lshift < 0) {
        const s: u5 = @intCast(@min(31, -lshift));
        return lshiftSat32(result, s);
    }
    return if (lshift < 32) result >> @intCast(lshift) else 0;
}

fn log2lin(in_log_q7: i32) i32 {
    if (in_log_q7 < 0) return 0;
    if (in_log_q7 >= 3967) return INT32_MAX;
    var out: i32 = shl32(1, @intCast(in_log_q7 >> 7));
    const frac_q7: i32 = in_log_q7 & 0x7F;
    const poly = smlawb(frac_q7, smulbb(frac_q7, 128 - frac_q7), -174);
    if (in_log_q7 < 2048) {
        out +%= (out *% poly) >> 7;
    } else {
        out +%= (out >> 7) *% poly;
    }
    return out;
}

// ============================================================================
// SILK LPC & NLSF
// ============================================================================

fn bwexpander(ar: []i16, d: usize, chirp_in: i32) void {
    var chirp = chirp_in;
    const chirp_minus_one = chirp - 65536;
    for (0..d - 1) |i| {
        ar[i] = @intCast(rshiftRound(chirp *% @as(i32, ar[i]), 16));
        chirp +%= rshiftRound(chirp *% chirp_minus_one, 16);
    }
    ar[d - 1] = @intCast(rshiftRound(chirp *% @as(i32, ar[d - 1]), 16));
}

fn bwexpander32(ar: []i32, d: usize, chirp_in: i32) void {
    var chirp = chirp_in;
    const chirp_minus_one = chirp - 65536;
    for (0..d - 1) |i| {
        ar[i] = smulww(chirp, ar[i]);
        chirp +%= rshiftRound(chirp *% chirp_minus_one, 16);
    }
    ar[d - 1] = smulww(chirp, ar[d - 1]);
}

fn lpcInversePredGainQA(a_qa: []i32, order: usize) i32 {
    var inv_gain_q30: i32 = @as(i32, 1) << 30;
    var k: usize = order - 1;
    while (k > 0) : (k -= 1) {
        if (a_qa[k] > A_LIMIT or a_qa[k] < -A_LIMIT) return 0;
        const rc_q31: i32 = -shl32(a_qa[k], 7);
        const rc_mult1_q30: i32 = (@as(i32, 1) << 30) -% smmul(rc_q31, rc_q31);
        inv_gain_q30 = shl32(smmul(inv_gain_q30, rc_mult1_q30), 2);
        if (inv_gain_q30 < INV_GAIN_MIN_Q30) return 0;
        const mult2_q: i32 = 32 - @as(i32, @intCast(@clz(@abs(rc_mult1_q30))));
        if (mult2_q <= 0 or mult2_q >= 32) return 0;
        const rc_mult2 = inverse32VarQ(rc_mult1_q30, mult2_q + 30);
        for (0..(k + 1) >> 1) |n| {
            const tmp1 = a_qa[n];
            const tmp2 = a_qa[k - n - 1];
            const sub1 = subSat32(tmp1, @intCast(rshiftRound64(@as(i64, tmp2) * @as(i64, rc_q31), 31)));
            const t1 = rshiftRound64(@as(i64, sub1) * @as(i64, rc_mult2), @intCast(mult2_q));
            if (t1 > INT32_MAX or t1 < INT32_MIN) return 0;
            a_qa[n] = @intCast(t1);

            const sub2 = subSat32(tmp2, @intCast(rshiftRound64(@as(i64, tmp1) * @as(i64, rc_q31), 31)));
            const t2 = rshiftRound64(@as(i64, sub2) * @as(i64, rc_mult2), @intCast(mult2_q));
            if (t2 > INT32_MAX or t2 < INT32_MIN) return 0;
            a_qa[k - n - 1] = @intCast(t2);
        }
    }
    if (a_qa[0] > A_LIMIT or a_qa[0] < -A_LIMIT) return 0;
    const rc_q31: i32 = -shl32(a_qa[0], 7);
    const rc_mult1_q30: i32 = (@as(i32, 1) << 30) -% smmul(rc_q31, rc_q31);
    inv_gain_q30 = shl32(smmul(inv_gain_q30, rc_mult1_q30), 2);
    if (inv_gain_q30 < INV_GAIN_MIN_Q30) return 0;
    return inv_gain_q30;
}

fn lpcInversePredGain(a_q12: []const i16, order: usize) i32 {
    var a_qa: [MAX_LPC_ORDER]i32 = @splat(0);
    var dc_resp: i32 = 0;
    for (0..order) |k| {
        dc_resp += a_q12[k];
        a_qa[k] = shl32(a_q12[k], 12);
    }
    if (dc_resp >= 4096) return 0;
    return lpcInversePredGainQA(a_qa[0..order], order);
}

fn lpcFit(a_out: []i16, a_in: []i32, qout: u5, qin: u5, d: usize) void {
    const qdiff: u5 = qin - qout;
    var idx: usize = 0;
    var i: usize = 0;
    while (i < 10) : (i += 1) {
        var maxabs: i32 = 0;
        for (0..d) |k| {
            const absval: i32 = @intCast(@min(@as(u32, INT32_MAX), @abs(a_in[k])));
            if (absval > maxabs) {
                maxabs = absval;
                idx = k;
            }
        }
        maxabs = rshiftRound(maxabs, qdiff);
        if (maxabs > 32767) {
            maxabs = @min(maxabs, 163838);
            const denom = (maxabs *% @as(i32, @intCast(idx + 1))) >> 2;
            const chirp_q16: i32 = 65470 - @divTrunc(shl32(maxabs - 32767, 14), if (denom > 0) denom else 1);
            bwexpander32(a_in, d, chirp_q16);
        } else {
            break;
        }
    }
    if (i == 10) {
        for (0..d) |k| {
            a_out[k] = sat16(rshiftRound(a_in[k], qdiff));
            a_in[k] = shl32(a_out[k], qdiff);
        }
    } else {
        for (0..d) |k| {
            a_out[k] = @intCast(rshiftRound(a_in[k], qdiff));
        }
    }
}

fn nlsf2aFindPoly(out: []i32, c_lsf: []const i32, offset: usize, dd: usize) void {
    out[0] = @as(i32, 1) << QA;
    out[1] = -c_lsf[offset];
    for (1..dd) |k| {
        const ftmp = c_lsf[offset + 2 * k];
        out[k + 1] = shl32(out[k - 1], 1) -% @as(i32, @intCast(rshiftRound64(@as(i64, ftmp) * @as(i64, out[k]), QA)));
        var n: usize = k;
        while (n > 1) : (n -= 1) {
            out[n] = out[n] +% out[n - 2] -% @as(i32, @intCast(rshiftRound64(@as(i64, ftmp) * @as(i64, out[n - 1]), QA)));
        }
        out[1] -%= ftmp;
    }
}

fn nlsf2a(a_q12: []i16, nlsf: []const i16, d: usize) void {
    const ordering: []const usize = if (d == 16) &tables.SILK_ORDERING16 else &tables.SILK_ORDERING10;
    var cos_lsf: [MAX_LPC_ORDER]i32 = @splat(0);
    for (0..d) |k| {
        const f_int: usize = @intCast(math.clamp(@as(i32, nlsf[k]) >> 8, 0, 127));
        const f_frac: i32 = @as(i32, nlsf[k]) - @as(i32, @intCast(f_int << 8));
        const cos_val: i32 = tables.LSFCOSTAB_FIX_Q12[f_int];
        const delta: i32 = @as(i32, tables.LSFCOSTAB_FIX_Q12[f_int + 1]) - cos_val;
        cos_lsf[ordering[k]] = rshiftRound(shl32(cos_val, 8) +% delta *% f_frac, 20 - QA);
    }
    const dd = d >> 1;
    var p: [MAX_LPC_ORDER / 2 + 1]i32 = @splat(0);
    var q: [MAX_LPC_ORDER / 2 + 1]i32 = @splat(0);
    nlsf2aFindPoly(&p, &cos_lsf, 0, dd);
    nlsf2aFindPoly(&q, &cos_lsf, 1, dd);

    var a32: [MAX_LPC_ORDER]i32 = @splat(0);
    for (0..dd) |k| {
        const ptmp = p[k + 1] +% p[k];
        const qtmp = q[k + 1] -% q[k];
        a32[k] = -qtmp -% ptmp;
        a32[d - k - 1] = qtmp -% ptmp;
    }
    lpcFit(a_q12, &a32, 12, QA + 1, d);
    var i: usize = 0;
    while (lpcInversePredGain(a_q12, d) == 0 and i < MAX_LPC_STABILIZE_ITERATIONS) : (i += 1) {
        bwexpander32(&a32, d, 65536 - (@as(i32, 2) << @intCast(i)));
        for (0..d) |k| a_q12[k] = @intCast(rshiftRound(a32[k], QA + 1 - 12));
    }
}

fn nlsfUnpack(ec_ix: []i16, pred_q8: []u8, cb: *const tables.NlsfCodebook, cb1_index: usize) void {
    var sel = (cb1_index * cb.order) / 2;
    var i: usize = 0;
    while (i < cb.order) : (i += 2) {
        const entry = cb.ec_sel[sel];
        sel += 1;
        ec_ix[i] = @intCast(smulbb((entry >> 1) & 7, 2 * NLSF_QUANT_MAX_AMPLITUDE + 1));
        pred_q8[i] = cb.pred_q8[i + @as(usize, entry & 1) * (cb.order - 1)];
        ec_ix[i + 1] = @intCast(smulbb((entry >> 5) & 7, 2 * NLSF_QUANT_MAX_AMPLITUDE + 1));
        pred_q8[i + 1] = cb.pred_q8[i + @as(usize, (entry >> 4) & 1) * (cb.order - 1) + 1];
    }
}

fn nlsfStabilize(nlsf: []i16, delta_min: []const i16, l: usize) void {
    var loops: usize = 0;
    while (loops < 20) : (loops += 1) {
        var min_diff: i32 = @as(i32, nlsf[0]) - @as(i32, delta_min[0]);
        var index: usize = 0;
        for (1..l) |i| {
            const diff: i32 = @as(i32, nlsf[i]) - (@as(i32, nlsf[i - 1]) + @as(i32, delta_min[i]));
            if (diff < min_diff) {
                min_diff = diff;
                index = i;
            }
        }
        const end_diff: i32 = (1 << 15) - (@as(i32, nlsf[l - 1]) + @as(i32, delta_min[l]));
        if (end_diff < min_diff) {
            min_diff = end_diff;
            index = l;
        }
        if (min_diff >= 0) return;

        if (index == 0) {
            nlsf[0] = delta_min[0];
        } else if (index == l) {
            nlsf[l - 1] = @intCast((1 << 15) - @as(i32, delta_min[l]));
        } else {
            var min_center: i32 = 0;
            for (0..index) |k| min_center += delta_min[k];
            min_center += delta_min[index] >> 1;
            var max_center: i32 = 1 << 15;
            var k: usize = l;
            while (k > index) : (k -= 1) max_center -= delta_min[k];
            max_center -= delta_min[index] >> 1;
            const center = limit32(rshiftRound(@as(i32, nlsf[index - 1]) + @as(i32, nlsf[index]), 1), min_center, max_center);
            nlsf[index - 1] = @intCast(center - (delta_min[index] >> 1));
            nlsf[index] = @intCast(@as(i32, nlsf[index - 1]) + @as(i32, delta_min[index]));
        }
    }
    if (loops == 20) {
        std.mem.sort(i16, nlsf[0..l], {}, std.sort.asc(i16));
        nlsf[0] = @max(nlsf[0], delta_min[0]);
        for (1..l) |i| nlsf[i] = @max(nlsf[i], sat16(@as(i32, nlsf[i - 1]) + @as(i32, delta_min[i])));
        nlsf[l - 1] = @min(nlsf[l - 1], @as(i16, @intCast((1 << 15) - @as(i32, delta_min[l]))));
        var i: usize = l - 1;
        while (i > 0) {
            i -= 1;
            nlsf[i] = @min(nlsf[i], sat16(@as(i32, nlsf[i + 1]) - @as(i32, delta_min[i + 1])));
        }
    }
}

fn nlsfDecode(nlsf_q15: []i16, indices: []const i8, cb: *const tables.NlsfCodebook) void {
    var ec_ix: [MAX_LPC_ORDER]i16 = @splat(0);
    var pred_q8: [MAX_LPC_ORDER]u8 = @splat(0);
    const cb1_idx: usize = @intCast(indices[0]);
    nlsfUnpack(&ec_ix, &pred_q8, cb, cb1_idx);

    var res_q10: [MAX_LPC_ORDER]i16 = @splat(0);
    var out_q10: i32 = 0;
    var i: usize = cb.order;
    while (i > 0) {
        i -= 1;
        const pred_q10 = smulbb(out_q10, pred_q8[i]) >> 8;
        out_q10 = shl32(indices[i + 1], 10);
        if (out_q10 > 0) {
            out_q10 -= 102;
        } else if (out_q10 < 0) {
            out_q10 += 102;
        }
        out_q10 = smlawb(pred_q10, out_q10, cb.quant_step_size_q16);
        res_q10[i] = i16Trunc(out_q10);
    }

    const base = cb1_idx * cb.order;
    for (0..cb.order) |j| {
        const tmp = @divTrunc(shl32(res_q10[j], 14), cb.cb1_wght_q9[base + j]) + (@as(i32, cb.cb1_nlsf_q8[base + j]) << 7);
        nlsf_q15[j] = @intCast(limit32(tmp, 0, 32767));
    }
    nlsfStabilize(nlsf_q15, cb.delta_min_q15, cb.order);
}

fn lpcAnalysisFilter(out: []i16, out_offset: usize, input: []const i16, in_offset: usize, b: []const i16, len: usize, d: usize) void {
    for (d..len) |ix| {
        const p = in_offset + ix - 1;
        var out32_q12 = smulbb(input[p], b[0]);
        for (1..d) |j| {
            out32_q12 +%= @as(i32, input[p - j]) * @as(i32, b[j]);
        }
        out32_q12 = shl32(input[p + 1], 12) -% out32_q12;
        out[out_offset + ix] = sat16(rshiftRound(out32_q12, 12));
    }
    @memset(out[out_offset .. out_offset + d], 0);
}

// ============================================================================
// SILK Resampler (8/12/16 kHz -> 48 kHz: 2x Allpass IIR + 12-phase FIR)
// ============================================================================

const SilkResampler = struct {
    s_iir: [6]i32 = @splat(0),
    s_fir: [8]i16 = @splat(0),
    delay_buf: [48]i16 = @splat(0),
    fs_in_khz: usize = 16,
    fs_out_khz: usize = 48,
    input_delay: usize = 7,
    batch_size: usize = 160,
    inv_ratio_q16: i32 = 43691,
    is_copy: bool = false,
    initialized: bool = false,

    fn rateId(r: usize) usize {
        const a = (r >> 12) - @as(usize, if (r > 16000) 1 else 0);
        const b = a >> @as(u1, if (r > 24000) 1 else 0);
        return b - 1;
    }

    fn init(fs_in: usize, fs_out: usize) SilkResampler {
        const delay_matrix = [3][5]usize{
            .{ 4, 0, 2, 0, 0 },
            .{ 0, 9, 4, 7, 4 },
            .{ 0, 3, 12, 7, 7 },
        };
        const fs_in_khz = fs_in / 1000;
        const fs_out_khz = fs_out / 1000;
        const is_copy = fs_out == fs_in;
        const up2x: u5 = if (is_copy) 0 else 1;
        var inv: i32 = @intCast((@divTrunc(fs_in << (14 + up2x), fs_out)) << 2);
        while (smulww(inv, @intCast(fs_out)) < @as(i32, @intCast(fs_in << up2x))) {
            inv += 1;
        }
        return SilkResampler{
            .fs_in_khz = fs_in_khz,
            .fs_out_khz = fs_out_khz,
            .input_delay = delay_matrix[rateId(fs_in)][rateId(fs_out)],
            .batch_size = fs_in_khz * 10,
            .inv_ratio_q16 = inv,
            .is_copy = is_copy,
            .initialized = true,
        };
    }

    fn copyStateFrom(self: *SilkResampler, other: *const SilkResampler) void {
        self.s_iir = other.s_iir;
        self.s_fir = other.s_fir;
        self.delay_buf = other.delay_buf;
    }

    fn process(self: *SilkResampler, out: []i16, out_offset: usize, input: []const i16, in_offset: usize, in_len: usize) void {
        const n_samples = self.fs_in_khz - self.input_delay;
        @memcpy(self.delay_buf[self.input_delay .. self.input_delay + n_samples], input[in_offset .. in_offset + n_samples]);
        if (self.is_copy) {
            @memcpy(out[out_offset .. out_offset + self.fs_in_khz], self.delay_buf[0..self.fs_in_khz]);
            @memcpy(out[out_offset + self.fs_out_khz .. out_offset + self.fs_out_khz + (in_len - n_samples)], input[in_offset + n_samples .. in_offset + in_len]);
        } else {
            self.iirFir(out, out_offset, &self.delay_buf, 0, self.fs_in_khz);
            self.iirFir(out, out_offset + self.fs_out_khz, input, in_offset + n_samples, in_len - self.fs_in_khz);
        }
        @memcpy(self.delay_buf[0..self.input_delay], input[in_offset + in_len - self.input_delay .. in_offset + in_len]);
    }

    fn iirFir(self: *SilkResampler, out: []i16, out_offset_in: usize, input: []const i16, in_offset_in: usize, in_len_in: usize) void {
        var out_offset = out_offset_in;
        var in_offset = in_offset_in;
        var in_len = in_len_in;
        var buf: [2 * 160 + 8]i16 = @splat(0);
        @memcpy(buf[0..8], &self.s_fir);

        var n_samples_in: usize = 0;
        while (true) {
            n_samples_in = @min(in_len, self.batch_size);
            self.up2HQ(&buf, 8, input, in_offset, n_samples_in);
            const max_index_q16: i32 = @intCast(n_samples_in << 17);
            var index: i32 = 0;
            while (index < max_index_q16) : (index += self.inv_ratio_q16) {
                const table: usize = @intCast(smulwb(index & 0xFFFF, 12));
                const p: usize = @intCast(index >> 16);
                var res = smulbb(buf[p], tables.RESAMPLER_FRAC_FIR_12[table * 4]);
                res = smlabb(res, buf[p + 1], tables.RESAMPLER_FRAC_FIR_12[table * 4 + 1]);
                res = smlabb(res, buf[p + 2], tables.RESAMPLER_FRAC_FIR_12[table * 4 + 2]);
                res = smlabb(res, buf[p + 3], tables.RESAMPLER_FRAC_FIR_12[table * 4 + 3]);
                res = smlabb(res, buf[p + 4], tables.RESAMPLER_FRAC_FIR_12[(11 - table) * 4 + 3]);
                res = smlabb(res, buf[p + 5], tables.RESAMPLER_FRAC_FIR_12[(11 - table) * 4 + 2]);
                res = smlabb(res, buf[p + 6], tables.RESAMPLER_FRAC_FIR_12[(11 - table) * 4 + 1]);
                res = smlabb(res, buf[p + 7], tables.RESAMPLER_FRAC_FIR_12[(11 - table) * 4]);
                out[out_offset] = sat16(rshiftRound(res, 15));
                out_offset += 1;
            }
            in_offset += n_samples_in;
            in_len -= n_samples_in;
            if (in_len > 0) {
                copyForwards(i16, buf[0..8], buf[n_samples_in << 1 .. (n_samples_in << 1) + 8]);
            } else {
                break;
            }
        }
        @memcpy(&self.s_fir, buf[n_samples_in << 1 .. (n_samples_in << 1) + 8]);
    }

    fn up2HQ(self: *SilkResampler, out: []i16, out_offset: usize, input: []const i16, in_offset: usize, len: usize) void {
        const s = &self.s_iir;
        for (0..len) |k| {
            const in32 = shl32(input[in_offset + k], 10);
            var y = in32 -% s[0];
            var x = smulwb(y, tables.RESAMPLER_UP2_HQ_0[0]);
            var out1 = s[0] +% x;
            s[0] = in32 +% x;

            y = out1 -% s[1];
            x = smulwb(y, tables.RESAMPLER_UP2_HQ_0[1]);
            var out2 = s[1] +% x;
            s[1] = out1 +% x;

            y = out2 -% s[2];
            x = smlawb(y, y, tables.RESAMPLER_UP2_HQ_0[2]);
            out1 = s[2] +% x;
            s[2] = out2 +% x;
            out[out_offset + 2 * k] = sat16(rshiftRound(out1, 10));

            y = in32 -% s[3];
            x = smulwb(y, tables.RESAMPLER_UP2_HQ_1[0]);
            out1 = s[3] +% x;
            s[3] = in32 +% x;

            y = out1 -% s[4];
            x = smulwb(y, tables.RESAMPLER_UP2_HQ_1[1]);
            out2 = s[4] +% x;
            s[4] = out1 +% x;

            y = out2 -% s[5];
            x = smlawb(y, y, tables.RESAMPLER_UP2_HQ_1[2]);
            out1 = s[5] +% x;
            s[5] = out2 +% x;
            out[out_offset + 2 * k + 1] = sat16(rshiftRound(out1, 10));
        }
    }
};

// ============================================================================
// SILK Channel Decoder
// ============================================================================

const SilkIndices = struct {
    gains_indices: [MAX_NB_SUBFR]i8 = @splat(0),
    ltp_index: [MAX_NB_SUBFR]i8 = @splat(0),
    nlsf_indices: [MAX_LPC_ORDER + 1]i8 = @splat(0),
    lag_index: i32 = 0,
    contour_index: usize = 0,
    signal_type: i32 = 0,
    quant_offset_type: usize = 0,
    nlsf_interp_coef_q2: i32 = 0,
    per_index: usize = 0,
    ltp_scale_index: usize = 0,
    seed: i32 = 0,
};

const SilkFrameControl = struct {
    pitch_l: [MAX_NB_SUBFR]i32 = @splat(0),
    gains_q16: [MAX_NB_SUBFR]i32 = @splat(0),
    pred_coef_q12: [2][MAX_LPC_ORDER]i16 = .{ @splat(0), @splat(0) },
    ltp_coef_q14: [LTP_ORDER * MAX_NB_SUBFR]i16 = @splat(0),
    ltp_scale_q14: i32 = 0,
};

const SilkChannelDecoder = struct {
    prev_gain_q16: i32 = 65536,
    exc_q14: [MAX_SILK_FRAME_LENGTH]i32 = @splat(0),
    s_lpc_q14_buf: [MAX_LPC_ORDER]i32 = @splat(0),
    out_buf: [MAX_SILK_FRAME_LENGTH + 2 * MAX_SUB_FRAME_LENGTH]i16 = @splat(0),
    lag_prev: i32 = 0,
    last_gain_index: i32 = 0,
    fs_khz: usize = 0,
    fs_api_hz: usize = 0,
    nb_subfr: usize = 0,
    frame_length: usize = 0,
    subfr_length: usize = 0,
    ltp_mem_length: usize = 0,
    lpc_order: usize = 0,
    prev_nlsf_q15: [MAX_LPC_ORDER]i16 = @splat(0),
    first_frame_after_reset: i32 = 1,
    pitch_lag_low_bits_icdf: []const u8 = &tables.UNIFORM4_ICDF,
    pitch_contour_icdf: []const u8 = &tables.PITCH_CONTOUR_NB_ICDF,
    n_frames_decoded: usize = 0,
    n_frames_per_packet: usize = 0,
    ec_prev_signal_type: i32 = 0,
    ec_prev_lag_index: i32 = 0,
    vad_flags: [3]u32 = .{ 0, 0, 0 },
    lbrr_flag: u32 = 0,
    lbrr_flags: [3]u32 = .{ 0, 0, 0 },
    resampler: SilkResampler = .{},
    nlsf_cb: *const tables.NlsfCodebook = &tables.NLSF_CB_NB_MB,
    indices: SilkIndices = .{},
    loss_cnt: i32 = 0,
    prev_signal_type: i32 = 0,

    fn reset(self: *SilkChannelDecoder) void {
        self.* = .{};
    }

    fn setFs(self: *SilkChannelDecoder, fs_khz: usize, fs_api_hz: usize) void {
        self.subfr_length = 5 * fs_khz;
        const frame_length = self.nb_subfr * self.subfr_length;
        if (self.fs_khz != fs_khz or self.fs_api_hz != fs_api_hz) {
            self.resampler = SilkResampler.init(fs_khz * 1000, fs_api_hz);
            self.fs_api_hz = fs_api_hz;
        }
        if (self.fs_khz != fs_khz or frame_length != self.frame_length) {
            if (fs_khz == 8) {
                self.pitch_contour_icdf = if (self.nb_subfr == MAX_NB_SUBFR)
                    &tables.PITCH_CONTOUR_NB_ICDF
                else
                    &tables.PITCH_CONTOUR_10_MS_NB_ICDF;
            } else {
                self.pitch_contour_icdf = if (self.nb_subfr == MAX_NB_SUBFR)
                    &tables.PITCH_CONTOUR_ICDF
                else
                    &tables.PITCH_CONTOUR_10_MS_ICDF;
            }
            if (self.fs_khz != fs_khz) {
                self.ltp_mem_length = 20 * fs_khz;
                if (fs_khz == 8 or fs_khz == 12) {
                    self.lpc_order = MIN_LPC_ORDER;
                    self.nlsf_cb = &tables.NLSF_CB_NB_MB;
                } else {
                    self.lpc_order = MAX_LPC_ORDER;
                    self.nlsf_cb = &tables.NLSF_CB_WB;
                }
                self.pitch_lag_low_bits_icdf = if (fs_khz == 16)
                    &tables.UNIFORM8_ICDF
                else if (fs_khz == 12)
                    &tables.UNIFORM6_ICDF
                else
                    &tables.UNIFORM4_ICDF;
                self.first_frame_after_reset = 1;
                self.lag_prev = 100;
                self.last_gain_index = 10;
                self.prev_signal_type = TYPE_NO_VOICE_ACTIVITY;
                self.out_buf = @splat(0);
                self.s_lpc_q14_buf = @splat(0);
            }
            self.fs_khz = fs_khz;
            self.frame_length = frame_length;
        }
    }

    fn decodeIndices(self: *SilkChannelDecoder, dec: *RangeDecoder, frame_index: usize, decode_lbrr: bool, cond_coding: i32) void {
        const ix = &self.indices;
        const index_val: i32 = if (decode_lbrr or self.vad_flags[frame_index] != 0)
            @as(i32, @intCast(dec.icdf(&tables.TYPE_OFFSET_VAD_ICDF, 8))) + 2
        else
            @intCast(dec.icdf(&tables.TYPE_OFFSET_NO_VAD_ICDF, 8));

        ix.signal_type = index_val >> 1;
        ix.quant_offset_type = @intCast(index_val & 1);

        if (cond_coding == CODE_CONDITIONALLY) {
            ix.gains_indices[0] = @intCast(dec.icdf(&tables.DELTA_GAIN_ICDF, 8));
        } else {
            const gain_off: usize = @intCast(ix.signal_type * 8);
            const g_hi: i32 = @intCast(dec.icdf(tables.GAIN_ICDF[gain_off..], 8) << 3);
            const g_lo: i32 = @intCast(dec.icdf(&tables.UNIFORM8_ICDF, 8));
            ix.gains_indices[0] = @intCast(g_hi + g_lo);
        }
        for (1..self.nb_subfr) |i| {
            ix.gains_indices[i] = @intCast(dec.icdf(&tables.DELTA_GAIN_ICDF, 8));
        }

        const cb = self.nlsf_cb;
        const cb1_off: usize = @intCast((ix.signal_type >> 1) * @as(i32, @intCast(cb.n_vectors)));
        ix.nlsf_indices[0] = @intCast(dec.icdf(cb.cb1_icdf[cb1_off..], 8));

        var ec_ix: [MAX_LPC_ORDER]i16 = @splat(0);
        var pred_q8: [MAX_LPC_ORDER]u8 = @splat(0);
        nlsfUnpack(&ec_ix, &pred_q8, cb, @intCast(ix.nlsf_indices[0]));

        for (0..cb.order) |i| {
            var idx: i32 = @intCast(dec.icdf(cb.ec_icdf[@intCast(ec_ix[i])..], 8));
            if (idx == 0) {
                idx -= @intCast(dec.icdf(&tables.NLSF_EXT_ICDF, 8));
            } else if (idx == 2 * NLSF_QUANT_MAX_AMPLITUDE) {
                idx += @intCast(dec.icdf(&tables.NLSF_EXT_ICDF, 8));
            }
            ix.nlsf_indices[i + 1] = @intCast(idx - NLSF_QUANT_MAX_AMPLITUDE);
        }

        ix.nlsf_interp_coef_q2 = if (self.nb_subfr == MAX_NB_SUBFR)
            @intCast(dec.icdf(&tables.NLSF_INTERPOLATION_FACTOR_ICDF, 8))
        else
            4;

        if (ix.signal_type == TYPE_VOICED) {
            var absolute = true;
            if (cond_coding == CODE_CONDITIONALLY and self.ec_prev_signal_type == TYPE_VOICED) {
                var delta: i32 = @intCast(dec.icdf(&tables.PITCH_DELTA_ICDF, 8));
                if (delta > 0) {
                    delta -= 9;
                    ix.lag_index = i16Trunc(self.ec_prev_lag_index + delta);
                    absolute = false;
                }
            }
            if (absolute) {
                const lag_hi: i32 = @as(i32, @intCast(dec.icdf(&tables.PITCH_LAG_ICDF, 8))) * @as(i32, @intCast(self.fs_khz >> 1));
                const lag_lo: i32 = @intCast(dec.icdf(self.pitch_lag_low_bits_icdf, 8));
                ix.lag_index = i16Trunc(lag_hi + lag_lo);
            }
            self.ec_prev_lag_index = ix.lag_index;
            ix.contour_index = @intCast(dec.icdf(self.pitch_contour_icdf, 8));
            ix.per_index = @intCast(dec.icdf(&tables.LTP_PER_INDEX_ICDF, 8));
            const gain_icdf: []const u8 = switch (ix.per_index) {
                0 => &tables.LTP_GAIN_ICDF_0,
                1 => &tables.LTP_GAIN_ICDF_1,
                else => &tables.LTP_GAIN_ICDF_2,
            };
            for (0..self.nb_subfr) |k| {
                ix.ltp_index[k] = @intCast(dec.icdf(gain_icdf, 8));
            }
            ix.ltp_scale_index = if (cond_coding == CODE_INDEPENDENTLY) @intCast(dec.icdf(&tables.LTPSCALE_ICDF, 8)) else 0;
        }
        self.ec_prev_signal_type = ix.signal_type;
        ix.seed = @intCast(dec.icdf(&tables.UNIFORM4_ICDF, 8));
    }

    fn decodeParameters(self: *SilkChannelDecoder, ctrl: *SilkFrameControl, cond_coding: i32) void {
        const ix = &self.indices;
        for (0..self.nb_subfr) |k| {
            if (k == 0 and cond_coding != CODE_CONDITIONALLY) {
                self.last_gain_index = @max(@as(i32, ix.gains_indices[k]), self.last_gain_index - 16);
            } else {
                const ind_tmp: i32 = @as(i32, ix.gains_indices[k]) + MIN_DELTA_GAIN_QUANT;
                const threshold: i32 = 2 * MAX_DELTA_GAIN_QUANT - N_LEVELS_QGAIN + self.last_gain_index;
                if (ind_tmp > threshold) {
                    self.last_gain_index += (ind_tmp << 1) - threshold;
                } else {
                    self.last_gain_index += ind_tmp;
                }
            }
            self.last_gain_index = limit32(self.last_gain_index, 0, N_LEVELS_QGAIN - 1);
            ctrl.gains_q16[k] = log2lin(@min(smulwb(INV_SCALE_Q16, self.last_gain_index) + OFFSET_GAIN, 3967));
        }

        var nlsf_q15: [MAX_LPC_ORDER]i16 = @splat(0);
        nlsfDecode(&nlsf_q15, &ix.nlsf_indices, self.nlsf_cb);
        nlsf2a(&ctrl.pred_coef_q12[1], &nlsf_q15, self.lpc_order);

        if (self.first_frame_after_reset == 1) ix.nlsf_interp_coef_q2 = 4;
        if (ix.nlsf_interp_coef_q2 < 4) {
            var nlsf0: [MAX_LPC_ORDER]i16 = @splat(0);
            for (0..self.lpc_order) |i| {
                const diff: i32 = @as(i32, nlsf_q15[i]) - @as(i32, self.prev_nlsf_q15[i]);
                nlsf0[i] = @intCast(@as(i32, self.prev_nlsf_q15[i]) + ((ix.nlsf_interp_coef_q2 * diff) >> 2));
            }
            nlsf2a(&ctrl.pred_coef_q12[0], &nlsf0, self.lpc_order);
        } else {
            @memcpy(ctrl.pred_coef_q12[0][0..self.lpc_order], ctrl.pred_coef_q12[1][0..self.lpc_order]);
        }
        @memcpy(self.prev_nlsf_q15[0..self.lpc_order], nlsf_q15[0..self.lpc_order]);

        if (self.loss_cnt != 0) {
            bwexpander(&ctrl.pred_coef_q12[0], self.lpc_order, BWE_AFTER_LOSS_Q16);
            bwexpander(&ctrl.pred_coef_q12[1], self.lpc_order, BWE_AFTER_LOSS_Q16);
        }

        if (ix.signal_type == TYPE_VOICED) {
            self.decodePitch(ix.lag_index, ix.contour_index, &ctrl.pitch_l);
            const cbk: []const i8 = switch (ix.per_index) {
                0 => &tables.LTP_GAIN_VQ_0,
                1 => &tables.LTP_GAIN_VQ_1,
                else => &tables.LTP_GAIN_VQ_2,
            };
            for (0..self.nb_subfr) |k| {
                const idx: usize = @intCast(ix.ltp_index[k]);
                for (0..LTP_ORDER) |i| {
                    ctrl.ltp_coef_q14[k * LTP_ORDER + i] = @as(i16, cbk[idx * LTP_ORDER + i]) << 7;
                }
            }
            ctrl.ltp_scale_q14 = tables.LTPSCALES_TABLE_Q14[ix.ltp_scale_index];
        } else {
            @memset(ctrl.pitch_l[0..self.nb_subfr], 0);
            @memset(ctrl.ltp_coef_q14[0 .. LTP_ORDER * self.nb_subfr], 0);
            ix.per_index = 0;
            ctrl.ltp_scale_q14 = 0;
        }
    }

    fn decodePitch(self: *const SilkChannelDecoder, lag_index: i32, contour_index: usize, pitch_lags: *[MAX_NB_SUBFR]i32) void {
        var lag_cb: []const i8 = undefined;
        var cbk_size: usize = undefined;
        if (self.fs_khz == 8) {
            if (self.nb_subfr == MAX_NB_SUBFR) {
                lag_cb = &tables.CB_LAGS_STAGE2;
                cbk_size = 11;
            } else {
                lag_cb = &tables.CB_LAGS_STAGE2_10_MS;
                cbk_size = 3;
            }
        } else if (self.nb_subfr == MAX_NB_SUBFR) {
            lag_cb = &tables.CB_LAGS_STAGE3;
            cbk_size = 34;
        } else {
            lag_cb = &tables.CB_LAGS_STAGE3_10_MS;
            cbk_size = 12;
        }
        const min_lag: i32 = @intCast(2 * self.fs_khz);
        const max_lag: i32 = @intCast(18 * self.fs_khz);
        const lag = min_lag + lag_index;
        for (0..self.nb_subfr) |k| {
            const idx = @min(k * cbk_size + contour_index, lag_cb.len - 1);
            pitch_lags[k] = limit32(lag + lag_cb[idx], min_lag, max_lag);
        }
    }

    fn decodeCore(self: *SilkChannelDecoder, ctrl: *SilkFrameControl, xq: []i16, xq_offset: usize, pulses: []const i16) void {
        const ix = &self.indices;
        var s_ltp: [MAX_SILK_FRAME_LENGTH]i16 = @splat(0);
        var s_ltp_q15: [MAX_SILK_FRAME_LENGTH * 2]i32 = @splat(0);
        var res_q14: [MAX_SUB_FRAME_LENGTH]i32 = @splat(0);
        var s_lpc_q14: [MAX_SUB_FRAME_LENGTH + MAX_LPC_ORDER]i32 = @splat(0);

        const offset_q10 = tables.QUANTIZATION_OFFSETS_Q10[@intCast(ix.signal_type >> 1)][ix.quant_offset_type];
        const nlsf_interp_flag = ix.nlsf_interp_coef_q2 < 4;

        var rand_seed = ix.seed;
        for (0..self.frame_length) |i| {
            rand_seed = silkRand(rand_seed);
            var e = shl32(pulses[i], 14);
            if (e > 0) {
                e -= QUANT_LEVEL_ADJUST_Q10 << 4;
            } else if (e < 0) {
                e += QUANT_LEVEL_ADJUST_Q10 << 4;
            }
            e +%= offset_q10 << 4;
            if (rand_seed < 0) e = -%e;
            self.exc_q14[i] = e;
            rand_seed +%= pulses[i];
        }

        @memcpy(s_lpc_q14[0..MAX_LPC_ORDER], &self.s_lpc_q14_buf);
        var exc_offset: usize = 0;
        var xq_pos = xq_offset;
        var s_ltp_buf_idx = self.ltp_mem_length;
        var lag: usize = 0;
        var a_tmp: [MAX_LPC_ORDER]i16 = @splat(0);

        for (0..self.nb_subfr) |k| {
            const a_q12 = &ctrl.pred_coef_q12[k >> 1];
            @memcpy(a_tmp[0..self.lpc_order], a_q12[0..self.lpc_order]);
            const b_offset = k * LTP_ORDER;
            var signal_type = ix.signal_type;
            const gain_q10 = ctrl.gains_q16[k] >> 6;
            var inv_gain_q31 = inverse32VarQ(ctrl.gains_q16[k], 47);

            var gain_adj_q16: i32 = 1 << 16;
            if (ctrl.gains_q16[k] != self.prev_gain_q16) {
                gain_adj_q16 = div32VarQ(self.prev_gain_q16, ctrl.gains_q16[k], 16);
                for (0..MAX_LPC_ORDER) |i| {
                    s_lpc_q14[i] = smulww(gain_adj_q16, s_lpc_q14[i]);
                }
            }
            self.prev_gain_q16 = ctrl.gains_q16[k];

            if (self.loss_cnt != 0 and self.prev_signal_type == TYPE_VOICED and ix.signal_type != TYPE_VOICED and k < MAX_NB_SUBFR / 2) {
                @memset(ctrl.ltp_coef_q14[b_offset .. b_offset + LTP_ORDER], 0);
                ctrl.ltp_coef_q14[b_offset + (LTP_ORDER / 2)] = 4096;
                signal_type = TYPE_VOICED;
                ctrl.pitch_l[k] = self.lag_prev;
            }

            if (signal_type == TYPE_VOICED) {
                lag = @intCast(ctrl.pitch_l[k]);
                if (k == 0 or (k == 2 and nlsf_interp_flag)) {
                    const start_idx = self.ltp_mem_length - lag - self.lpc_order - (LTP_ORDER >> 1);
                    if (k == 2) {
                        @memcpy(self.out_buf[self.ltp_mem_length .. self.ltp_mem_length + 2 * self.subfr_length], xq[xq_offset .. xq_offset + 2 * self.subfr_length]);
                    }
                    lpcAnalysisFilter(&s_ltp, start_idx, &self.out_buf, start_idx + k * self.subfr_length, a_q12, self.ltp_mem_length - start_idx, self.lpc_order);
                    if (k == 0) {
                        inv_gain_q31 = shl32(smulwb(inv_gain_q31, ctrl.ltp_scale_q14), 2);
                    }
                    for (0..lag + (LTP_ORDER >> 1)) |i| {
                        s_ltp_q15[s_ltp_buf_idx - i - 1] = smulwb(inv_gain_q31, s_ltp[self.ltp_mem_length - i - 1]);
                    }
                } else if (gain_adj_q16 != (1 << 16)) {
                    for (0..lag + (LTP_ORDER >> 1)) |i| {
                        s_ltp_q15[s_ltp_buf_idx - i - 1] = smulww(gain_adj_q16, s_ltp_q15[s_ltp_buf_idx - i - 1]);
                    }
                }
            }

            var res_slice: []const i32 = undefined;
            if (signal_type == TYPE_VOICED) {
                var pred_lag = s_ltp_buf_idx - lag + (LTP_ORDER >> 1);
                const b = &ctrl.ltp_coef_q14;
                for (0..self.subfr_length) |i| {
                    var ltp_pred_q13: i32 = 2;
                    ltp_pred_q13 = smlawb(ltp_pred_q13, s_ltp_q15[pred_lag], b[b_offset]);
                    ltp_pred_q13 = smlawb(ltp_pred_q13, s_ltp_q15[pred_lag - 1], b[b_offset + 1]);
                    ltp_pred_q13 = smlawb(ltp_pred_q13, s_ltp_q15[pred_lag - 2], b[b_offset + 2]);
                    ltp_pred_q13 = smlawb(ltp_pred_q13, s_ltp_q15[pred_lag - 3], b[b_offset + 3]);
                    ltp_pred_q13 = smlawb(ltp_pred_q13, s_ltp_q15[pred_lag - 4], b[b_offset + 4]);
                    pred_lag += 1;
                    res_q14[i] = self.exc_q14[exc_offset + i] +% shl32(ltp_pred_q13, 1);
                    s_ltp_q15[s_ltp_buf_idx] = shl32(res_q14[i], 1);
                    s_ltp_buf_idx += 1;
                }
                res_slice = res_q14[0..self.subfr_length];
            } else {
                res_slice = self.exc_q14[exc_offset .. exc_offset + self.subfr_length];
            }

            for (0..self.subfr_length) |i| {
                var lpc_pred_q10: i32 = @intCast(self.lpc_order >> 1);
                for (0..self.lpc_order) |j| {
                    lpc_pred_q10 = smlawb(lpc_pred_q10, s_lpc_q14[MAX_LPC_ORDER + i - j - 1], a_tmp[j]);
                }
                s_lpc_q14[MAX_LPC_ORDER + i] = addSat32(res_slice[i], lshiftSat32(lpc_pred_q10, 4));
                xq[xq_pos + i] = sat16(rshiftRound(smulww(s_lpc_q14[MAX_LPC_ORDER + i], gain_q10), 8));
            }
            copyForwards(i32, s_lpc_q14[0..MAX_LPC_ORDER], s_lpc_q14[self.subfr_length .. self.subfr_length + MAX_LPC_ORDER]);
            exc_offset += self.subfr_length;
            xq_pos += self.subfr_length;
        }
        @memcpy(&self.s_lpc_q14_buf, s_lpc_q14[0..MAX_LPC_ORDER]);
    }

    fn decodeFrame(self: *SilkChannelDecoder, dec: ?*RangeDecoder, out: []i16, out_offset: usize, lost_flag: i32, cond_coding: i32) usize {
        const l = self.frame_length;
        var ctrl = SilkFrameControl{};
        if (lost_flag == FLAG_DECODE_NORMAL and dec != null) {
            var pulses: [MAX_SILK_FRAME_LENGTH]i16 = @splat(0);
            self.decodeIndices(dec.?, self.n_frames_decoded, false, cond_coding);
            silkDecodePulses(dec.?, &pulses, self.indices.signal_type, self.indices.quant_offset_type, l);
            self.decodeParameters(&ctrl, cond_coding);
            self.decodeCore(&ctrl, out, out_offset, &pulses);
            const mv_len = self.ltp_mem_length - l;
            copyForwards(i16, self.out_buf[0..mv_len], self.out_buf[l .. l + mv_len]);
            @memcpy(self.out_buf[mv_len .. mv_len + l], out[out_offset .. out_offset + l]);
            self.loss_cnt = 0;
            self.prev_signal_type = self.indices.signal_type;
            self.first_frame_after_reset = 0;
        } else {
            @memset(out[out_offset .. out_offset + l], 0);
            const mv_len = self.ltp_mem_length - l;
            copyForwards(i16, self.out_buf[0..mv_len], self.out_buf[l .. l + mv_len]);
            @memset(self.out_buf[mv_len .. mv_len + l], 0);
        }
        self.lag_prev = ctrl.pitch_l[self.nb_subfr - 1];
        return l;
    }
};

fn decodeSplit(out: []i16, child1: usize, child2: usize, dec: *RangeDecoder, p: i32, table: []const u8) void {
    if (p > 0) {
        const off = tables.SHELL_CODE_TABLE_OFFSETS[@intCast(p)];
        out[child1] = @intCast(dec.icdf(table[off..], 8));
        out[child2] = @intCast(p - out[child1]);
    } else {
        out[child1] = 0;
        out[child2] = 0;
    }
}

fn shellDecoder(pulses0: []i16, offset: usize, dec: *RangeDecoder, pulses4: i32) void {
    var p3: [2]i16 = @splat(0);
    var p2: [4]i16 = @splat(0);
    var p1: [8]i16 = @splat(0);
    var p0: [16]i16 = @splat(0);
    decodeSplit(&p3, 0, 1, dec, pulses4, &tables.SHELL_CODE_TABLE3);
    decodeSplit(&p2, 0, 1, dec, p3[0], &tables.SHELL_CODE_TABLE2);
    decodeSplit(&p1, 0, 1, dec, p2[0], &tables.SHELL_CODE_TABLE1);
    decodeSplit(&p0, 0, 1, dec, p1[0], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p0, 2, 3, dec, p1[1], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p1, 2, 3, dec, p2[1], &tables.SHELL_CODE_TABLE1);
    decodeSplit(&p0, 4, 5, dec, p1[2], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p0, 6, 7, dec, p1[3], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p2, 2, 3, dec, p3[1], &tables.SHELL_CODE_TABLE2);
    decodeSplit(&p1, 4, 5, dec, p2[2], &tables.SHELL_CODE_TABLE1);
    decodeSplit(&p0, 8, 9, dec, p1[4], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p0, 10, 11, dec, p1[5], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p1, 6, 7, dec, p2[3], &tables.SHELL_CODE_TABLE1);
    decodeSplit(&p0, 12, 13, dec, p1[6], &tables.SHELL_CODE_TABLE0);
    decodeSplit(&p0, 14, 15, dec, p1[7], &tables.SHELL_CODE_TABLE0);
    @memcpy(pulses0[offset .. offset + 16], &p0);
}

fn silkDecodePulses(dec: *RangeDecoder, pulses: []i16, signal_type: i32, quant_offset_type: usize, frame_length: usize) void {
    const rl_off: usize = @intCast((signal_type >> 1) * 9);
    const rate_level: usize = @intCast(dec.icdf(tables.RATE_LEVELS_ICDF[rl_off..], 8));
    var iter = frame_length >> LOG2_SHELL_CODEC_FRAME_LENGTH;
    if (iter * SHELL_CODEC_FRAME_LENGTH < frame_length) iter += 1;

    var sum_pulses: [20]i32 = @splat(0);
    var n_lshifts: [20]u32 = @splat(0);
    for (0..iter) |i| {
        sum_pulses[i] = @intCast(dec.icdf(tables.PULSES_PER_BLOCK_ICDF[rate_level * 18 ..], 8));
        while (sum_pulses[i] == SILK_MAX_PULSES + 1) {
            n_lshifts[i] += 1;
            const esc_off = (N_RATE_LEVELS - 1) * 18 + @as(usize, if (n_lshifts[i] == 10) 1 else 0);
            sum_pulses[i] = @intCast(dec.icdf(tables.PULSES_PER_BLOCK_ICDF[esc_off..], 8));
        }
    }

    for (0..iter) |i| {
        const base = i * SHELL_CODEC_FRAME_LENGTH;
        if (sum_pulses[i] > 0) {
            shellDecoder(pulses, base, dec, sum_pulses[i]);
        } else {
            @memset(pulses[base .. base + SHELL_CODEC_FRAME_LENGTH], 0);
        }
    }

    for (0..iter) |i| {
        if (n_lshifts[i] > 0) {
            const n_ls = n_lshifts[i];
            const base = i * SHELL_CODEC_FRAME_LENGTH;
            for (0..SHELL_CODEC_FRAME_LENGTH) |k| {
                var abs_q: i32 = pulses[base + k];
                for (0..n_ls) |_| {
                    abs_q = shl32(abs_q, 1) +% @as(i32, @intCast(dec.icdf(&tables.LSB_ICDF, 8)));
                }
                pulses[base + k] = i16Trunc(abs_q);
            }
            sum_pulses[i] |= @intCast(n_ls << 5);
        }
    }

    var sign_icdf_buf = [2]u8{ 0, 0 };
    const sign_base: usize = @intCast(smulbb(7, @as(i32, @intCast(quant_offset_type)) + (signal_type << 1)));
    const length = (frame_length + SHELL_CODEC_FRAME_LENGTH / 2) >> LOG2_SHELL_CODEC_FRAME_LENGTH;
    for (0..length) |i| {
        const p = sum_pulses[i];
        if (p > 0) {
            sign_icdf_buf[0] = tables.SIGN_ICDF[sign_base + @as(usize, @intCast(@min(p & 0x1F, 6)))];
            for (0..SHELL_CODEC_FRAME_LENGTH) |j| {
                const idx = i * SHELL_CODEC_FRAME_LENGTH + j;
                if (pulses[idx] > 0) {
                    const s: i16 = @intCast((@as(i32, @intCast(dec.icdf(&sign_icdf_buf, 8))) << 1) - 1);
                    pulses[idx] = @intCast(@as(i32, pulses[idx]) * @as(i32, s));
                }
            }
        }
    }
}

fn stereoDecodePred(dec: *RangeDecoder, pred_q13: *[2]i32) void {
    var ix: [2][3]usize = .{ .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    const n_sym: usize = @intCast(dec.icdf(&tables.STEREO_PRED_JOINT_ICDF, 8));
    ix[0][2] = n_sym / 5;
    ix[1][2] = n_sym - 5 * ix[0][2];
    for (0..2) |n| {
        ix[n][0] = @intCast(dec.icdf(&tables.UNIFORM3_ICDF, 8));
        ix[n][1] = @intCast(dec.icdf(&tables.UNIFORM5_ICDF, 8));
    }
    for (0..2) |n| {
        ix[n][0] += 3 * ix[n][2];
        const low_q13: i32 = tables.STEREO_PRED_QUANT_Q13[ix[n][0]];
        const step_q13 = smulwb(@as(i32, tables.STEREO_PRED_QUANT_Q13[ix[n][0] + 1]) - low_q13, 6554); // trunc((0.5/5)*65536 + 0.5)
        pred_q13[n] = smlabb(low_q13, step_q13, @intCast(2 * ix[n][1] + 1));
    }
    pred_q13[0] -= pred_q13[1];
}

// ============================================================================
// SILK Multi-Channel Decoder
// ============================================================================

const SilkControl = struct {
    channels_internal: usize,
    internal_sample_rate: usize,
    payload_ms: usize,
};

const SilkDecoder = struct {
    channels: usize = 1,
    channel_states: [2]SilkChannelDecoder = .{ .{}, .{} },
    n_channels_api: usize = 0,
    n_channels_internal: usize = 0,
    prev_decode_only_middle: u32 = 0,
    pred_prev_q13: [2]i32 = .{ 0, 0 },
    s_mid: [2]i16 = .{ 0, 0 },
    s_side: [2]i16 = .{ 0, 0 },
    last_control: ?SilkControl = null,

    fn init(channels: usize) SilkDecoder {
        var s = SilkDecoder{ .channels = channels };
        s.reset();
        return s;
    }

    fn reset(self: *SilkDecoder) void {
        for (&self.channel_states) |*st| {
            st.reset();
            st.first_frame_after_reset = 1;
            st.prev_gain_q16 = 65536;
        }
        self.prev_decode_only_middle = 0;
        self.pred_prev_q13 = .{ 0, 0 };
        self.s_mid = .{ 0, 0 };
        self.s_side = .{ 0, 0 };
    }

    fn decode(
        self: *SilkDecoder,
        dec: ?*RangeDecoder,
        lost_flag: i32,
        new_packet: bool,
        control_in: SilkControl,
        out: []i16,
        out_offset: usize,
    ) !usize {
        const control = if (lost_flag == FLAG_PACKET_LOST and self.last_control != null)
            SilkControl{
                .channels_internal = self.last_control.?.channels_internal,
                .internal_sample_rate = self.last_control.?.internal_sample_rate,
                .payload_ms = control_in.payload_ms,
            }
        else
            control_in;
        self.last_control = control;

        const chs = &self.channel_states;
        const api_rate: usize = FS;
        const n_api = self.channels;
        const n_internal = control.channels_internal;

        if (new_packet) {
            for (0..n_internal) |n| chs[n].n_frames_decoded = 0;
        }
        if (n_internal > self.n_channels_internal and self.n_channels_internal > 0) {
            chs[1].reset();
            chs[1].first_frame_after_reset = 1;
            chs[1].prev_gain_q16 = 65536;
        }

        const stereo_to_mono = n_internal == 1 and self.n_channels_internal == 2 and control.internal_sample_rate == 1000 * chs[0].fs_khz;
        if (chs[0].n_frames_decoded == 0) {
            for (0..n_internal) |n| {
                const ms = control.payload_ms;
                if (ms == 0 or ms == 10) {
                    chs[n].n_frames_per_packet = 1;
                    chs[n].nb_subfr = 2;
                } else if (ms == 20) {
                    chs[n].n_frames_per_packet = 1;
                    chs[n].nb_subfr = 4;
                } else if (ms == 40) {
                    chs[n].n_frames_per_packet = 2;
                    chs[n].nb_subfr = 4;
                } else if (ms == 60) {
                    chs[n].n_frames_per_packet = 3;
                    chs[n].nb_subfr = 4;
                } else {
                    return AudioError.InvalidFrameData;
                }
                const fs_khz = (control.internal_sample_rate >> 10) + 1;
                chs[n].setFs(fs_khz, api_rate);
            }
        }

        if (n_api == 2 and n_internal == 2 and (self.n_channels_api == 1 or self.n_channels_internal == 1)) {
            self.pred_prev_q13 = .{ 0, 0 };
            self.s_side = .{ 0, 0 };
            if (chs[0].resampler.initialized and chs[1].resampler.initialized) {
                chs[1].resampler.copyStateFrom(&chs[0].resampler);
            }
        }
        self.n_channels_api = n_api;
        self.n_channels_internal = n_internal;

        var ms_pred_q13: [2]i32 = .{ 0, 0 };
        var decode_only_middle: u32 = 0;

        if (lost_flag != FLAG_PACKET_LOST and dec != null and chs[0].n_frames_decoded == 0) {
            const d = dec.?;
            for (0..n_internal) |n| {
                for (0..chs[n].n_frames_per_packet) |i| {
                    chs[n].vad_flags[i] = d.bitLogp(1);
                }
                chs[n].lbrr_flag = d.bitLogp(1);
            }
            for (0..n_internal) |n| {
                chs[n].lbrr_flags = .{ 0, 0, 0 };
                if (chs[n].lbrr_flag != 0) {
                    if (chs[n].n_frames_per_packet == 1) {
                        chs[n].lbrr_flags[0] = 1;
                    } else {
                        const lbrr_icdf: []const u8 = if (chs[n].n_frames_per_packet == 2)
                            &tables.LBRR_FLAGS_2_ICDF
                        else
                            &tables.LBRR_FLAGS_3_ICDF;
                        const symbol = d.icdf(lbrr_icdf, 8) + 1;
                        for (0..chs[n].n_frames_per_packet) |i| {
                            chs[n].lbrr_flags[i] = (symbol >> @intCast(i)) & 1;
                        }
                    }
                }
            }
            // Skip LBRR payloads
            for (0..chs[0].n_frames_per_packet) |i| {
                for (0..n_internal) |n| {
                    if (chs[n].lbrr_flags[i] != 0) {
                        if (n_internal == 2 and n == 0) {
                            stereoDecodePred(d, &ms_pred_q13);
                            if (chs[1].lbrr_flags[i] == 0) {
                                decode_only_middle = d.icdf(&tables.STEREO_ONLY_CODE_MID_ICDF, 8);
                            }
                        }
                        const cond_coding: i32 = if (i > 0 and chs[n].lbrr_flags[i - 1] != 0)
                            CODE_CONDITIONALLY
                        else
                            CODE_INDEPENDENTLY;
                        chs[n].decodeIndices(d, i, true, cond_coding);
                        var dummy_pulses: [MAX_SILK_FRAME_LENGTH]i16 = @splat(0);
                        silkDecodePulses(d, &dummy_pulses, chs[n].indices.signal_type, chs[n].indices.quant_offset_type, chs[n].frame_length);
                    }
                }
            }
        }

        if (n_internal == 2) {
            if (lost_flag == FLAG_DECODE_NORMAL and dec != null) {
                const d = dec.?;
                stereoDecodePred(d, &ms_pred_q13);
                if (chs[1].vad_flags[chs[0].n_frames_decoded] == 0) {
                    decode_only_middle = d.icdf(&tables.STEREO_ONLY_CODE_MID_ICDF, 8);
                } else {
                    decode_only_middle = 0;
                }
            } else {
                ms_pred_q13 = self.pred_prev_q13;
            }
        }

        if (n_internal == 2 and decode_only_middle == 0 and self.prev_decode_only_middle == 1) {
            const side = &chs[1];
            side.out_buf = @splat(0);
            side.s_lpc_q14_buf = @splat(0);
            side.lag_prev = 100;
            side.last_gain_index = 10;
            side.prev_signal_type = TYPE_NO_VOICE_ACTIVITY;
            side.first_frame_after_reset = 1;
        }

        const frame_length = chs[0].frame_length;
        var tmp: [2][MAX_SILK_FRAME_LENGTH + 2]i16 = .{ @splat(0), @splat(0) };
        const has_side = if (lost_flag == FLAG_DECODE_NORMAL) decode_only_middle == 0 else self.prev_decode_only_middle == 0;
        var n_samples_out_dec = frame_length;

        for (0..n_internal) |n| {
            if (n == 0 or has_side) {
                const frame_index: i32 = @as(i32, @intCast(chs[0].n_frames_decoded)) - @as(i32, @intCast(n));
                const cond_coding: i32 = if (frame_index <= 0)
                    CODE_INDEPENDENTLY
                else if (n > 0 and self.prev_decode_only_middle != 0)
                    CODE_INDEPENDENTLY_NO_LTP_SCALING
                else
                    CODE_CONDITIONALLY;
                n_samples_out_dec = chs[n].decodeFrame(if (lost_flag == FLAG_DECODE_NORMAL) dec else null, &tmp[n], 2, lost_flag, cond_coding);
            } else {
                @memset(tmp[n][2 .. 2 + n_samples_out_dec], 0);
            }
            chs[n].n_frames_decoded += 1;
        }

        if (n_api == 2 and n_internal == 2) {
            self.msToLr(&tmp[0], &tmp[1], &ms_pred_q13, chs[0].fs_khz, n_samples_out_dec);
        } else {
            @memcpy(tmp[0][0..2], &self.s_mid);
            @memcpy(&self.s_mid, tmp[0][n_samples_out_dec .. n_samples_out_dec + 2]);
        }

        const n_samples_out = (n_samples_out_dec * api_rate) / (chs[0].fs_khz * 1000);
        var resampled: [F20]i16 = @splat(0);
        for (0..@min(n_api, n_internal)) |n| {
            chs[n].resampler.process(&resampled, 0, &tmp[n], 1, n_samples_out_dec);
            for (0..n_samples_out) |i| {
                out[out_offset + n_api * i + n] = resampled[i];
            }
        }
        if (n_api == 2 and n_internal == 1) {
            if (stereo_to_mono and chs[1].resampler.initialized) {
                chs[1].resampler.process(&resampled, 0, &tmp[0], 1, n_samples_out_dec);
                for (0..n_samples_out) |i| {
                    out[out_offset + 2 * i + 1] = resampled[i];
                }
            } else {
                for (0..n_samples_out) |i| {
                    out[out_offset + 2 * i + 1] = out[out_offset + 2 * i];
                }
            }
        }

        if (lost_flag == FLAG_PACKET_LOST) {
            for (0..self.n_channels_internal) |i| chs[i].last_gain_index = 10;
        } else {
            self.prev_decode_only_middle = decode_only_middle;
        }
        return n_samples_out;
    }

    fn msToLr(self: *SilkDecoder, x1: []i16, x2: []i16, pred_q13: *const [2]i32, fs_khz: usize, frame_length: usize) void {
        @memcpy(x1[0..2], &self.s_mid);
        @memcpy(x2[0..2], &self.s_side);
        @memcpy(&self.s_mid, x1[frame_length .. frame_length + 2]);
        @memcpy(&self.s_side, x2[frame_length .. frame_length + 2]);

        var pred0 = self.pred_prev_q13[0];
        var pred1 = self.pred_prev_q13[1];
        const interp_len = STEREO_INTERP_LEN_MS * fs_khz;
        const denom_q16: i32 = @intCast((@as(usize, 1) << 16) / interp_len);
        const delta0 = rshiftRound(smulbb(pred_q13[0] - self.pred_prev_q13[0], denom_q16), 16);
        const delta1 = rshiftRound(smulbb(pred_q13[1] - self.pred_prev_q13[1], denom_q16), 16);

        for (0..interp_len) |n| {
            pred0 +%= delta0;
            pred1 +%= delta1;
            var sum = shl32((@as(i32, x1[n]) + @as(i32, x1[n + 2])) + shl32(x1[n + 1], 1), 9);
            sum = smlawb(shl32(x2[n + 1], 8), sum, pred0);
            sum = smlawb(sum, shl32(x1[n + 1], 11), pred1);
            x2[n + 1] = sat16(rshiftRound(sum, 8));
        }

        pred0 = pred_q13[0];
        pred1 = pred_q13[1];
        for (interp_len..frame_length) |n| {
            var sum = shl32((@as(i32, x1[n]) + @as(i32, x1[n + 2])) + shl32(x1[n + 1], 1), 9);
            sum = smlawb(shl32(x2[n + 1], 8), sum, pred0);
            sum = smlawb(sum, shl32(x1[n + 1], 11), pred1);
            x2[n + 1] = sat16(rshiftRound(sum, 8));
        }

        self.pred_prev_q13 = pred_q13.*;
        for (0..frame_length) |n| {
            const sum: i32 = @as(i32, x1[n + 1]) + @as(i32, x2[n + 1]);
            const diff: i32 = @as(i32, x1[n + 1]) - @as(i32, x2[n + 1]);
            x1[n + 1] = sat16(sum);
            x2[n + 1] = sat16(diff);
        }
    }
};

// ============================================================================
// CELT Helpers & Mixed-Radix FFT (60, 120, 240, 480 points)
// ============================================================================

inline fn fracMul16(a: i32, b: i32) i32 {
    return (16384 +% @as(i32, i16Trunc(a)) * @as(i32, i16Trunc(b))) >> 15;
}

fn bitexactCos(x: i32) i32 {
    const tmp = (4096 +% x *% x) >> 13;
    const x2 = (32767 -% tmp) +% fracMul16(tmp, -7651 +% fracMul16(tmp, 8277 +% fracMul16(-626, tmp)));
    return 1 +% x2;
}

fn bitexactLog2tan(isin_in: i32, icos_in: i32) i32 {
    const lc: i32 = @intCast(ilog(@intCast(icos_in)));
    const ls: i32 = @intCast(ilog(@intCast(isin_in)));
    const icos = shl32(icos_in, @intCast(15 - lc));
    const isin = shl32(isin_in, @intCast(15 - ls));
    return (ls - lc) * 2048 +% fracMul16(isin, fracMul16(isin, -2597) +% 7932) -% fracMul16(icos, fracMul16(icos, -2597) +% 7932);
}

inline fn isqrt32(value: u32) u32 {
    return @intFromFloat(@sqrt(@as(f64, @floatFromInt(value))));
}

inline fn lcgRand(seed: u32) u32 {
    return (1664525 *% seed) +% 1013904223;
}

inline fn pvqU(n: usize, k: usize) u32 {
    return tables.PVQ_U_DATA[tables.PVQ_U_ROWS[@min(n, k)] + @max(n, k)];
}

inline fn pvqRow(row: usize, col: usize) u32 {
    return tables.PVQ_U_DATA[tables.PVQ_U_ROWS[row] + col];
}

const CeltFftTables = struct {
    cos480: [480]f64,
    sin480: [480]f64,

    fn init() CeltFftTables {
        var t: CeltFftTables = undefined;
        for (0..480) |i| {
            const angle = (-2.0 * math.pi * @as(f64, @floatFromInt(i))) / 480.0;
            t.cos480[i] = @cos(angle);
            t.sin480[i] = @sin(angle);
        }
        return t;
    }

    fn fft(self: *const CeltFftTables, re: []f64, im: []f64) void {
        const size = re.len;
        const factors: []const usize = switch (size) {
            480 => &[_]usize{ 4, 4, 2, 3, 5 },
            240 => &[_]usize{ 4, 4, 3, 5 },
            120 => &[_]usize{ 4, 2, 3, 5 },
            60 => &[_]usize{ 4, 3, 5 },
            else => return,
        };
        const base_step = 480 / size;
        var out_re: [480]f64 = undefined;
        var out_im: [480]f64 = undefined;
        self.fftRecurse(factors, base_step, size, re, im, 0, 1, out_re[0..size], out_im[0..size], 0, size, 0);
        @memcpy(re, out_re[0..size]);
        @memcpy(im, out_im[0..size]);
    }

    fn fftRecurse(
        self: *const CeltFftTables,
        factors: []const usize,
        base_step: usize,
        total_size: usize,
        re: []const f64,
        im: []const f64,
        in_offset: usize,
        stride: usize,
        out_re: []f64,
        out_im: []f64,
        out_offset: usize,
        n: usize,
        level: usize,
    ) void {
        if (n == 1) {
            out_re[out_offset] = re[in_offset];
            out_im[out_offset] = im[in_offset];
            return;
        }
        const p = factors[level];
        const m = n / p;
        for (0..p) |j| {
            self.fftRecurse(factors, base_step, total_size, re, im, in_offset + j * stride, stride * p, out_re, out_im, out_offset + j * m, m, level + 1);
        }
        const twiddle_step = (total_size / n) * base_step;
        var sum_re: [5]f64 = undefined;
        var sum_im: [5]f64 = undefined;
        for (0..m) |k| {
            for (0..p) |q| {
                var acc_re: f64 = 0.0;
                var acc_im: f64 = 0.0;
                const index = k + q * m;
                for (0..p) |j| {
                    const t = ((j * index) % n) * twiddle_step;
                    const c = self.cos480[t];
                    const s = self.sin480[t];
                    const xr = out_re[out_offset + j * m + k];
                    const xi = out_im[out_offset + j * m + k];
                    acc_re += xr * c - xi * s;
                    acc_im += xr * s + xi * c;
                }
                sum_re[q] = acc_re;
                sum_im[q] = acc_im;
            }
            for (0..p) |q| {
                out_re[out_offset + k + q * m] = sum_re[q];
                out_im[out_offset + k + q * m] = sum_im[q];
            }
        }
    }
};

fn mdctBackward(
    fft_tables: *const CeltFftTables,
    input: []const f32,
    in_offset: usize,
    out: []f32,
    out_offset: usize,
    shift: usize,
    stride: usize,
) void {
    var n: usize = 1920;
    var trig: usize = 0;
    for (0..shift) |_| {
        n >>= 1;
        trig += n;
    }
    const n2 = n >> 1;
    const n4 = n >> 2;

    var re: [480]f64 = undefined;
    var im: [480]f64 = undefined;

    var xp1 = in_offset;
    var xp2 = in_offset + stride * (n2 - 1);
    for (0..n4) |i| {
        const t0: f64 = tables.MDCT_TWIDDLES[trig + i];
        const t1: f64 = tables.MDCT_TWIDDLES[trig + n4 + i];
        const v1: f64 = input[xp1];
        const v2: f64 = input[xp2];
        const yr = v2 * t0 + v1 * t1;
        const yi = v1 * t0 - v2 * t1;
        re[i] = yi;
        im[i] = yr;
        xp1 += 2 * stride;
        if (i + 1 < n4) xp2 -= 2 * stride;
    }

    fft_tables.fft(re[0..n4], im[0..n4]);

    const base = out_offset + (OVERLAP >> 1);
    for (0..n4) |k| {
        out[base + 2 * k] = @floatCast(re[k]);
        out[base + 2 * k + 1] = @floatCast(im[k]);
    }

    var yp0 = base;
    var yp1 = base + n2 - 2;
    for (0..(n4 + 1) >> 1) |i| {
        var re0 = out[yp0 + 1];
        var im0 = out[yp0];
        var t0 = tables.MDCT_TWIDDLES[trig + i];
        var t1 = tables.MDCT_TWIDDLES[trig + n4 + i];
        var yr = re0 * t0 + im0 * t1;
        var yi = re0 * t1 - im0 * t0;

        re0 = out[yp1 + 1];
        im0 = out[yp1];
        out[yp0] = yr;
        out[yp1 + 1] = yi;

        t0 = tables.MDCT_TWIDDLES[trig + n4 - i - 1];
        t1 = tables.MDCT_TWIDDLES[trig + n2 - i - 1];
        yr = re0 * t0 + im0 * t1;
        yi = re0 * t1 - im0 * t0;
        out[yp1] = yr;
        out[yp0 + 1] = yi;

        yp0 += 2;
        if (yp1 >= 2) yp1 -= 2;
    }

    var x1p = out_offset + OVERLAP - 1;
    var y1p = out_offset;
    for (0..OVERLAP / 2) |i| {
        const w1 = tables.WINDOW[i];
        const w2 = tables.WINDOW[OVERLAP - 1 - i];
        const x1 = out[x1p];
        const x2 = out[y1p];
        out[y1p] = w2 * x2 - w1 * x1;
        out[x1p] = w1 * x2 + w2 * x1;
        y1p += 1;
        x1p -= 1;
    }
}

// ============================================================================
// CELT Bit Allocation
// ============================================================================

fn initCaps(cap: *[NB_EBANDS]i32, lm: usize, channels: usize) void {
    for (0..NB_EBANDS) |i| {
        const n: i32 = (@as(i32, tables.EBANDS[i + 1]) - @as(i32, tables.EBANDS[i])) << @intCast(lm);
        const c_val: i32 = @as(i32, tables.CACHE_CAPS[NB_EBANDS * (2 * lm + channels - 1) + i]) + 64;
        cap[i] = (c_val * @as(i32, @intCast(channels)) * n) >> 2;
    }
}

inline fn getPulses(i: usize) usize {
    return if (i < 8) i else (8 + (i & 7)) << @intCast((i >> 3) - 1);
}

fn bits2pulses(band: usize, lm_in: i32, bits_in: i32) usize {
    const lm: usize = @intCast(lm_in + 1);
    const cache: usize = @intCast(tables.CACHE_INDEX[lm * NB_EBANDS + band]);
    var lo: usize = 0;
    var hi: usize = tables.CACHE_BITS[cache];
    const target = bits_in - 1;
    for (0..LOG_MAX_PSEUDO) |_| {
        const mid = (lo + hi + 1) >> 1;
        if (@as(i32, tables.CACHE_BITS[cache + mid]) >= target) {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    const lo_bits: i32 = if (lo == 0) -1 else @as(i32, tables.CACHE_BITS[cache + lo]);
    const hi_bits: i32 = @as(i32, tables.CACHE_BITS[cache + hi]);
    return if (target - lo_bits <= hi_bits - target) lo else hi;
}

fn pulses2bits(band: usize, lm_in: i32, pulses: usize) i32 {
    if (pulses == 0) return 0;
    const lm: usize = @intCast(lm_in + 1);
    const cache: usize = @intCast(tables.CACHE_INDEX[lm * NB_EBANDS + band]);
    return @as(i32, tables.CACHE_BITS[cache + pulses]) + 1;
}

const Allocation = struct {
    coded_bands: usize,
    intensity: usize,
    dual_stereo: u32,
    balance: i32,
};

fn computeAllocation(
    start: usize,
    end: usize,
    offsets: *const [NB_EBANDS]i32,
    cap: *const [NB_EBANDS]i32,
    alloc_trim: i32,
    total_in: i32,
    pulses: *[NB_EBANDS]i32,
    ebits: *[NB_EBANDS]i32,
    fine_priority: *[NB_EBANDS]i32,
    channels: usize,
    lm: usize,
    dec: *RangeDecoder,
) Allocation {
    var total: i32 = @max(total_in, 0);
    var skip_start = start;
    const skip_rsv: i32 = if (total >= (@as(i32, 1) << BITRES)) @as(i32, 1) << BITRES else 0;
    total -= skip_rsv;

    var intensity_rsv: i32 = 0;
    var dual_stereo_rsv: i32 = 0;
    if (channels == 2) {
        intensity_rsv = tables.LOG2_FRAC_TABLE[end - start];
        if (intensity_rsv > total) {
            intensity_rsv = 0;
        } else {
            total -= intensity_rsv;
            dual_stereo_rsv = if (total >= (@as(i32, 1) << BITRES)) @as(i32, 1) << BITRES else 0;
            total -= dual_stereo_rsv;
        }
    }

    var bits1: [NB_EBANDS]i32 = @splat(0);
    var bits2: [NB_EBANDS]i32 = @splat(0);
    var thresh: [NB_EBANDS]i32 = @splat(0);
    var trim_offset: [NB_EBANDS]i32 = @splat(0);
    const ch_i: i32 = @intCast(channels);
    const lm_i: i32 = @intCast(lm);

    for (start..end) |j| {
        const w: i32 = @as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]);
        thresh[j] = @max(ch_i << BITRES, (3 * w << @intCast(lm + BITRES)) >> 4);
        trim_offset[j] = (ch_i * w * (alloc_trim - 5 - lm_i) * @as(i32, @intCast(end - j - 1)) * (@as(i32, 1) << @intCast(lm + BITRES))) >> 6;
        if ((w << @intCast(lm)) == 1) trim_offset[j] -= ch_i << BITRES;
    }

    var lo: i32 = 1;
    var hi: i32 = NB_ALLOC_VECTORS - 1;
    while (lo <= hi) {
        var done = false;
        var psum: i32 = 0;
        const mid: usize = @intCast((lo + hi) >> 1);
        var j = end;
        while (j > start) {
            j -= 1;
            const n: i32 = @as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]);
            var bitsj: i32 = ((ch_i * n * @as(i32, tables.BAND_ALLOCATION[mid * NB_EBANDS + j])) << @intCast(lm)) >> 2;
            if (bitsj > 0) bitsj = @max(0, bitsj + trim_offset[j]);
            bitsj += offsets[j];
            if (bitsj >= thresh[j] or done) {
                done = true;
                psum += @min(bitsj, cap[j]);
            } else if (bitsj >= (ch_i << BITRES)) {
                psum += ch_i << BITRES;
            }
        }
        if (psum > total) {
            hi = @as(i32, @intCast(mid)) - 1;
        } else {
            lo = @as(i32, @intCast(mid)) + 1;
        }
    }
    hi = lo;
    lo -= 1;
    const lo_u: usize = @intCast(lo);
    const hi_u: usize = @intCast(hi);

    for (start..end) |j| {
        const n: i32 = @as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]);
        var bits1j: i32 = ((ch_i * n * @as(i32, tables.BAND_ALLOCATION[lo_u * NB_EBANDS + j])) << @intCast(lm)) >> 2;
        var bits2j: i32 = if (hi_u >= NB_ALLOC_VECTORS)
            cap[j]
        else
            ((ch_i * n * @as(i32, tables.BAND_ALLOCATION[hi_u * NB_EBANDS + j])) << @intCast(lm)) >> 2;
        if (bits1j > 0) bits1j = @max(0, bits1j + trim_offset[j]);
        if (bits2j > 0) bits2j = @max(0, bits2j + trim_offset[j]);
        if (lo > 0) bits1j += offsets[j];
        bits2j += offsets[j];
        if (offsets[j] > 0) skip_start = j;
        bits2j = @max(0, bits2j - bits1j);
        bits1[j] = bits1j;
        bits2[j] = bits2j;
    }

    return interpBits2Pulses(start, end, skip_start, &bits1, &bits2, &thresh, cap, total, skip_rsv, intensity_rsv, dual_stereo_rsv, pulses, ebits, fine_priority, channels, lm, dec);
}

fn interpBits2Pulses(
    start: usize,
    end: usize,
    skip_start: usize,
    bits1: *const [NB_EBANDS]i32,
    bits2: *const [NB_EBANDS]i32,
    thresh: *const [NB_EBANDS]i32,
    cap: *const [NB_EBANDS]i32,
    total_in: i32,
    skip_rsv: i32,
    intensity_rsv_in: i32,
    dual_stereo_rsv_in: i32,
    bits_out: *[NB_EBANDS]i32,
    ebits: *[NB_EBANDS]i32,
    fine_priority: *[NB_EBANDS]i32,
    channels: usize,
    lm: usize,
    dec: *RangeDecoder,
) Allocation {
    var total = total_in;
    var intensity_rsv = intensity_rsv_in;
    var dual_stereo_rsv = dual_stereo_rsv_in;
    const ch_i: i32 = @intCast(channels);
    const alloc_floor: i32 = ch_i << BITRES;
    const stereo: u5 = if (channels > 1) 1 else 0;
    const log_m: i32 = @as(i32, @intCast(lm)) << BITRES;

    var lo: i32 = 0;
    var hi: i32 = @as(i32, 1) << ALLOC_STEPS;
    for (0..ALLOC_STEPS) |_| {
        const mid = (lo + hi) >> 1;
        var psum: i32 = 0;
        var done = false;
        var j = end;
        while (j > start) {
            j -= 1;
            const tmp = bits1[j] + ((mid * bits2[j]) >> ALLOC_STEPS);
            if (tmp >= thresh[j] or done) {
                done = true;
                psum += @min(tmp, cap[j]);
            } else if (tmp >= alloc_floor) {
                psum += alloc_floor;
            }
        }
        if (psum > total) {
            hi = mid;
        } else {
            lo = mid;
        }
    }

    var psum: i32 = 0;
    var done = false;
    var j_rev = end;
    while (j_rev > start) {
        j_rev -= 1;
        var tmp = bits1[j_rev] + ((lo * bits2[j_rev]) >> ALLOC_STEPS);
        if (tmp < thresh[j_rev] and !done) {
            tmp = if (tmp >= alloc_floor) alloc_floor else 0;
        } else {
            done = true;
        }
        tmp = @min(tmp, cap[j_rev]);
        bits_out[j_rev] = tmp;
        psum += tmp;
    }

    var coded_bands = end;
    while (true) : (coded_bands -= 1) {
        const j = coded_bands - 1;
        if (j <= skip_start) {
            total += skip_rsv;
            break;
        }
        var left = total - psum;
        const span: i32 = @as(i32, tables.EBANDS[coded_bands]) - @as(i32, tables.EBANDS[start]);
        const percoeff = @divFloor(left, span);
        left -= span * percoeff;
        const rem = @max(left - (@as(i32, tables.EBANDS[j]) - @as(i32, tables.EBANDS[start])), 0);
        const band_width: i32 = @as(i32, tables.EBANDS[coded_bands]) - @as(i32, tables.EBANDS[j]);
        var band_bits = bits_out[j] + percoeff * band_width + rem;
        if (band_bits >= @max(thresh[j], alloc_floor + (@as(i32, 1) << BITRES))) {
            if (dec.bitLogp(1) != 0) break;
            psum += @as(i32, 1) << BITRES;
            band_bits -= @as(i32, 1) << BITRES;
        }
        psum -= bits_out[j] + intensity_rsv;
        if (intensity_rsv > 0) intensity_rsv = tables.LOG2_FRAC_TABLE[j - start];
        psum += intensity_rsv;
        if (band_bits >= alloc_floor) {
            psum += alloc_floor;
            bits_out[j] = alloc_floor;
        } else {
            bits_out[j] = 0;
        }
    }

    var intensity: usize = 0;
    if (intensity_rsv > 0) {
        intensity = start + @as(usize, @intCast(dec.uint(@intCast(coded_bands + 1 - start))));
    }
    if (intensity <= start) {
        total += dual_stereo_rsv;
        dual_stereo_rsv = 0;
    }
    const dual_stereo: u32 = if (dual_stereo_rsv > 0) dec.bitLogp(1) else 0;

    var left = total - psum;
    const span_coded: i32 = @as(i32, tables.EBANDS[coded_bands]) - @as(i32, tables.EBANDS[start]);
    const percoeff = @divFloor(left, span_coded);
    left -= span_coded * percoeff;
    for (start..coded_bands) |j| {
        bits_out[j] += percoeff * (@as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]));
    }
    for (start..coded_bands) |j| {
        const tmp = @min(left, @as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]));
        bits_out[j] += tmp;
        left -= tmp;
    }

    var balance: i32 = 0;
    var j: usize = start;
    while (j < coded_bands) : (j += 1) {
        const n0: i32 = @as(i32, tables.EBANDS[j + 1]) - @as(i32, tables.EBANDS[j]);
        const n: i32 = n0 << @intCast(lm);
        const bit = bits_out[j] + balance;
        var excess: i32 = 0;
        if (n > 1) {
            excess = @max(bit - cap[j], 0);
            bits_out[j] = bit - excess;
            const den: i32 = ch_i * n + @as(i32, if (channels == 2 and n > 2 and dual_stereo == 0 and j < intensity) 1 else 0);
            const nclogn: i32 = den * (@as(i32, tables.LOG_N[j]) + log_m);
            var offset: i32 = (nclogn >> 1) - den * FINE_OFFSET;
            if (n == 2) offset += (den << BITRES) >> 2;
            if (bits_out[j] + offset < ((den * 2) << BITRES)) {
                offset += nclogn >> 2;
            } else if (bits_out[j] + offset < ((den * 3) << BITRES)) {
                offset += nclogn >> 3;
            }
            ebits[j] = @max(0, bits_out[j] + offset + (den << (BITRES - 1)));
            ebits[j] = @divFloor(ebits[j], den) >> BITRES;
            if (ch_i * ebits[j] > (bits_out[j] >> BITRES)) {
                ebits[j] = bits_out[j] >> (stereo + BITRES);
            }
            ebits[j] = @min(ebits[j], MAX_FINE_BITS);
            fine_priority[j] = if (ebits[j] * (den << BITRES) >= bits_out[j] + offset) 1 else 0;
            bits_out[j] -= (ch_i * ebits[j]) << BITRES;
        } else {
            excess = @max(0, bit - (ch_i << BITRES));
            bits_out[j] = bit - excess;
            ebits[j] = 0;
            fine_priority[j] = 1;
        }
        if (excess > 0) {
            const extra_fine = @min(excess >> (stereo + BITRES), MAX_FINE_BITS - ebits[j]);
            ebits[j] += extra_fine;
            const extra_bits = (extra_fine * ch_i) << BITRES;
            fine_priority[j] = if (extra_bits >= excess - balance) 1 else 0;
            excess -= extra_bits;
        }
        balance = excess;
    }
    while (j < end) : (j += 1) {
        ebits[j] = bits_out[j] >> (stereo + BITRES);
        bits_out[j] = 0;
        fine_priority[j] = if (ebits[j] < 1) 1 else 0;
    }

    return Allocation{
        .coded_bands = coded_bands,
        .intensity = intensity,
        .dual_stereo = dual_stereo,
        .balance = balance,
    };
}

// ============================================================================
// CELT Band Energy
// ============================================================================

fn unquantCoarseEnergy(start: usize, end: usize, old_ebands: *[2 * NB_EBANDS]f32, intra: u32, dec: *RangeDecoder, channels: usize, lm: usize) void {
    const model = (lm * 2 + @as(usize, intra)) * 42;
    var prev = [2]f32{ 0.0, 0.0 };
    const coef: f32 = if (intra != 0) 0.0 else tables.PRED_COEF[lm];
    const beta: f32 = if (intra != 0) tables.BETA_INTRA else tables.BETA_COEF[lm];
    const budget: i32 = @intCast(dec.storage * 8);

    for (start..end) |i| {
        for (0..channels) |c| {
            const tell = dec.tell();
            var qi: i32 = -1;
            if (budget - tell >= 15) {
                const pi: usize = 2 * @as(usize, @min(i, 20));
                qi = dec.laplace(@as(u32, tables.E_PROB_MODEL[model + pi]) << 7, @as(u32, tables.E_PROB_MODEL[model + pi + 1]) << 6);
            } else if (budget - tell >= 2) {
                const sym: i32 = @intCast(dec.icdf(&tables.SMALL_ENERGY_ICDF, 2));
                qi = (sym >> 1) ^ -(sym & 1);
            } else if (budget - tell >= 1) {
                qi = -@as(i32, @intCast(dec.bitLogp(1)));
            }
            const q: f32 = @floatFromInt(qi);
            const idx = i + c * NB_EBANDS;
            old_ebands[idx] = @max(-9.0, old_ebands[idx]);
            const tmp = coef * old_ebands[idx] + prev[c] + q;
            old_ebands[idx] = tmp;
            prev[c] = prev[c] + q - beta * q;
        }
    }
}

fn unquantFineEnergy(start: usize, end: usize, old_ebands: *[2 * NB_EBANDS]f32, fine_quant: *const [NB_EBANDS]i32, dec: *RangeDecoder, channels: usize) void {
    for (start..end) |i| {
        if (fine_quant[i] <= 0) continue;
        const fq: u6 = @intCast(fine_quant[i]);
        const shift: u5 = @intCast(14 - fine_quant[i]);
        const scale: f32 = @as(f32, @floatFromInt(@as(u32, 1) << shift)) * (1.0 / 16384.0);
        for (0..channels) |c| {
            const q2 = dec.bits(fq);
            const offset: f32 = (@as(f32, @floatFromInt(q2)) + 0.5) * scale - 0.5;
            old_ebands[i + c * NB_EBANDS] += offset;
        }
    }
}

fn unquantEnergyFinalise(start: usize, end: usize, old_ebands: *[2 * NB_EBANDS]f32, fine_quant: *const [NB_EBANDS]i32, fine_priority: *const [NB_EBANDS]i32, bits_left_in: i32, dec: *RangeDecoder, channels: usize) void {
    var bits_left = bits_left_in;
    const ch_i: i32 = @intCast(channels);
    for (0..2) |prio| {
        var i = start;
        while (i < end and bits_left >= ch_i) : (i += 1) {
            if (fine_quant[i] >= MAX_FINE_BITS or fine_priority[i] != @as(i32, @intCast(prio))) continue;
            const shift: u5 = @intCast(14 - fine_quant[i] - 1);
            const scale: f32 = @as(f32, @floatFromInt(@as(u32, 1) << shift)) * (1.0 / 16384.0);
            for (0..channels) |c| {
                const q2 = dec.bits(1);
                const offset: f32 = (@as(f32, @floatFromInt(q2)) - 0.5) * scale;
                old_ebands[i + c * NB_EBANDS] += offset;
                bits_left -= 1;
            }
        }
    }
}

// ============================================================================
// CELT PVQ & Band Reconstruction
// ============================================================================

fn decodePulses(y: []i32, n_in: usize, k_in: usize, dec: *RangeDecoder) f32 {
    const v = pvqU(n_in, k_in) + pvqU(n_in, k_in + 1);
    var index = dec.uint(v);
    var n = n_in;
    var k = k_in;
    var yy: f32 = 0.0;
    var pos: usize = 0;

    while (n > 2) {
        if (k >= n) {
            var p = pvqRow(n, k + 1);
            const s: i32 = if (index >= p) -1 else 0;
            if (s != 0) index -= p;
            const k0 = k;
            const q = pvqRow(n, n);
            if (q > index) {
                k = n;
                while (true) {
                    k -= 1;
                    p = pvqRow(k, n);
                    if (p <= index) break;
                }
            } else {
                p = pvqRow(n, k);
                while (p > index) {
                    k -= 1;
                    p = pvqRow(n, k);
                }
            }
            index -= p;
            const val: i32 = (@as(i32, @intCast(k0 - k)) + s) ^ s;
            y[pos] = val;
            pos += 1;
            const vf: f32 = @floatFromInt(val);
            yy += vf * vf;
        } else {
            var p = pvqRow(k, n);
            const q = pvqRow(k + 1, n);
            if (p <= index and index < q) {
                index -= p;
                y[pos] = 0;
                pos += 1;
            } else {
                const s: i32 = if (index >= q) -1 else 0;
                if (s != 0) index -= q;
                const k0 = k;
                while (true) {
                    k -= 1;
                    p = pvqRow(k, n);
                    if (p <= index) break;
                }
                index -= p;
                const val: i32 = (@as(i32, @intCast(k0 - k)) + s) ^ s;
                y[pos] = val;
                pos += 1;
                const vf: f32 = @floatFromInt(val);
                yy += vf * vf;
            }
        }
        n -= 1;
    }

    const p: u32 = @intCast(2 * k + 1);
    var s: i32 = if (index >= p) -1 else 0;
    if (s != 0) index -= p;
    const k0 = k;
    k = @intCast((index + 1) >> 1);
    if (k != 0) index -= @intCast(2 * k - 1);
    var val: i32 = (@as(i32, @intCast(k0 - k)) + s) ^ s;
    y[pos] = val;
    pos += 1;
    var vf: f32 = @floatFromInt(val);
    yy += vf * vf;

    s = -@as(i32, @intCast(index));
    val = (@as(i32, @intCast(k)) + s) ^ s;
    y[pos] = val;
    vf = @floatFromInt(val);
    yy += vf * vf;
    return yy;
}

fn expRotation1(x: []f32, len: usize, stride: usize, c: f32, s: f32) void {
    const ms = -s;
    for (0..len - stride) |i| {
        const x1 = x[i];
        const x2 = x[i + stride];
        x[i + stride] = c * x2 + s * x1;
        x[i] = c * x1 + ms * x2;
    }
    if (len >= 2 * stride) {
        var i: usize = len - 2 * stride;
        while (i > 0) {
            i -= 1;
            const x1 = x[i];
            const x2 = x[i + stride];
            x[i + stride] = c * x2 + s * x1;
            x[i] = c * x1 + ms * x2;
        }
    }
}

fn expRotation(x: []f32, len_in: usize, dir: i32, stride: usize, k: usize, spread: usize) void {
    if (2 * k >= len_in or spread == SPREAD_NONE) return;
    const factor: f32 = @floatFromInt(tables.SPREAD_FACTOR[spread - 1]);
    const len_f: f32 = @floatFromInt(len_in);
    const gain: f32 = len_f / (len_f + factor * @as(f32, @floatFromInt(k)));
    const theta: f32 = 0.5 * gain * gain;
    const c: f32 = @floatCast(@cos(0.5 * math.pi * @as(f64, theta)));
    const s: f32 = @floatCast(@cos(0.5 * math.pi * (1.0 - @as(f64, theta))));

    var stride2: usize = 0;
    if (len_in >= 8 * stride) {
        stride2 = 1;
        while ((stride2 * stride2 + stride2) * stride + (stride >> 2) < len_in) {
            stride2 += 1;
        }
    }
    const len = len_in / stride;
    for (0..stride) |i| {
        const seg = x[i * len .. (i + 1) * len];
        if (dir < 0) {
            if (stride2 != 0) expRotation1(seg, len, stride2, s, c);
            expRotation1(seg, len, 1, c, s);
        } else {
            expRotation1(seg, len, 1, c, -s);
            if (stride2 != 0) expRotation1(seg, len, stride2, s, -c);
        }
    }
}

fn algUnquant(x: []f32, n: usize, k: usize, spread: usize, b: usize, dec: *RangeDecoder, gain: f32) u32 {
    var iy: [CELT_FRAME_SIZE]i32 = @splat(0);
    const ryy = decodePulses(iy[0..n], n, k, dec);
    const g: f32 = (1.0 / @sqrt(ryy)) * gain;
    for (0..n) |i| x[i] = g * @as(f32, @floatFromInt(iy[i]));
    expRotation(x[0..n], n, -1, b, k, spread);
    if (b <= 1) return 1;
    const n0 = n / b;
    var mask: u32 = 0;
    for (0..b) |i| {
        var any: i32 = 0;
        for (0..n0) |j| any |= iy[i * n0 + j];
        if (any != 0) mask |= @as(u32, 1) << @intCast(i);
    }
    return mask;
}

fn renormaliseVector(x: []f32, n: usize, gain: f32) void {
    var e: f32 = EPSILON;
    for (0..n) |i| e += x[i] * x[i];
    const g: f32 = (1.0 / @sqrt(e)) * gain;
    for (0..n) |i| x[i] *= g;
}

fn haar1(x: []f32, n0_in: usize, stride: usize) void {
    const n0 = n0_in >> 1;
    const r: f32 = 0.70710678;
    for (0..stride) |i| {
        for (0..n0) |j| {
            const a = stride * 2 * j + i;
            const b = stride * (2 * j + 1) + i;
            const tmp1 = r * x[a];
            const tmp2 = r * x[b];
            x[a] = tmp1 + tmp2;
            x[b] = tmp1 - tmp2;
        }
    }
}

fn deinterleaveHadamard(x: []f32, n0: usize, stride: usize, hadamard: bool) void {
    const n = n0 * stride;
    var tmp: [CELT_FRAME_SIZE]f32 = undefined;
    if (hadamard) {
        const ordery = stride - 2;
        for (0..stride) |i| {
            const dst_row = tables.ORDERY_TABLE[ordery + i];
            for (0..n0) |j| tmp[dst_row * n0 + j] = x[j * stride + i];
        }
    } else {
        for (0..stride) |i| {
            for (0..n0) |j| tmp[i * n0 + j] = x[j * stride + i];
        }
    }
    @memcpy(x[0..n], tmp[0..n]);
}

fn interleaveHadamard(x: []f32, n0: usize, stride: usize, hadamard: bool) void {
    const n = n0 * stride;
    var tmp: [CELT_FRAME_SIZE]f32 = undefined;
    if (hadamard) {
        const ordery = stride - 2;
        for (0..stride) |i| {
            const src_row = tables.ORDERY_TABLE[ordery + i];
            for (0..n0) |j| tmp[j * stride + i] = x[src_row * n0 + j];
        }
    } else {
        for (0..stride) |i| {
            for (0..n0) |j| tmp[j * stride + i] = x[i * n0 + j];
        }
    }
    @memcpy(x[0..n], tmp[0..n]);
}

fn computeQn(n: usize, b: i32, offset: i32, pulse_cap: i32, stereo: bool) i32 {
    var n2: i32 = @intCast(2 * n - 1);
    if (stereo and n == 2) n2 -= 1;
    var qb = @divTrunc(b + n2 * offset, n2);
    qb = @min(b - pulse_cap - (@as(i32, 4) << BITRES), qb);
    qb = @min(@as(i32, 8) << BITRES, qb);
    if (qb < ((@as(i32, 1) << BITRES) >> 1)) return 1;
    var qn = tables.EXP2_TABLE8[@intCast(qb & 0x7)] >> @intCast(14 - (qb >> BITRES));
    qn = ((qn + 1) >> 1) << 1;
    return qn;
}

const BandContext = struct {
    i: usize,
    intensity: usize,
    spread: usize,
    tf_change: i32,
    dec: *RangeDecoder,
    remaining_bits: i32,
    seed: u32,
    disable_inv: bool,
    avoid_split_noise: bool,
};

const SplitInfo = struct {
    inv: u32,
    imid: i32,
    iside: i32,
    delta: i32,
    itheta: i32,
    qalloc: i32,
};

fn computeTheta(ctx: *BandContext, n: usize, b: *i32, b_blocks: usize, b0: usize, lm: i32, stereo: bool, fill: *u32) SplitInfo {
    const dec = ctx.dec;
    const i = ctx.i;
    const pulse_cap: i32 = @as(i32, tables.LOG_N[i]) + lm * (@as(i32, 1) << BITRES);
    const offset: i32 = (pulse_cap >> 1) - @as(i32, if (stereo and n == 2) QTHETA_OFFSET_TWOPHASE else QTHETA_OFFSET);
    var qn = computeQn(n, b.*, offset, pulse_cap, stereo);
    if (stereo and i >= ctx.intensity) qn = 1;

    const tell = dec.tellFrac();
    var itheta: i32 = 0;
    var inv: u32 = 0;

    if (qn != 1) {
        if (stereo and n > 2) {
            const p0: u32 = 3;
            const x0: u32 = @intCast(qn >> 1);
            const ft = p0 * (x0 + 1) + x0;
            const fs = dec.decode(ft);
            const x = if (fs < (x0 + 1) * p0) fs / p0 else x0 + 1 + (fs - (x0 + 1) * p0);
            const fl = if (x <= x0) p0 * x else (x - 1 - x0) + (x0 + 1) * p0;
            const fh = if (x <= x0) p0 * (x + 1) else (x - x0) + (x0 + 1) * p0;
            dec.update(fl, fh, ft);
            itheta = @intCast(x);
        } else if (b0 > 1 or stereo) {
            itheta = @intCast(dec.uint(@intCast(qn + 1)));
        } else {
            const half_q: u32 = @intCast(qn >> 1);
            const ft = (half_q + 1) * (half_q + 1);
            const fm = dec.decode(ft);
            var fs_u: u32 = 0;
            var fl_u: u32 = 0;
            if (fm < ((half_q * (half_q + 1)) >> 1)) {
                const it = (isqrt32(8 * fm + 1) - 1) >> 1;
                itheta = @intCast(it);
                fs_u = it + 1;
                fl_u = (it * (it + 1)) >> 1;
            } else {
                const qn_u: u32 = @intCast(qn);
                const it = (2 * (qn_u + 1) - isqrt32(8 * (ft - fm - 1) + 1)) >> 1;
                itheta = @intCast(it);
                fs_u = qn_u + 1 - it;
                fl_u = ft - (((qn_u + 1 - it) * (qn_u + 2 - it)) >> 1);
            }
            dec.update(fl_u, fl_u + fs_u, ft);
        }
        itheta = @divFloor(itheta * 16384, qn);
    } else if (stereo) {
        if (b.* > (@as(i32, 2) << BITRES) and ctx.remaining_bits > (@as(i32, 2) << BITRES)) {
            inv = dec.bitLogp(2);
        }
        if (ctx.disable_inv) inv = 0;
        itheta = 0;
    }

    const qalloc = dec.tellFrac() - tell;
    b.* -= qalloc;
    var imid: i32 = 0;
    var iside: i32 = 0;
    var delta: i32 = 0;
    if (itheta == 0) {
        imid = 32767;
        iside = 0;
        fill.* &= (@as(u32, 1) << @intCast(b_blocks)) - 1;
        delta = -16384;
    } else if (itheta == 16384) {
        imid = 0;
        iside = 32767;
        fill.* &= ((@as(u32, 1) << @intCast(b_blocks)) - 1) << @intCast(b_blocks);
        delta = 16384;
    } else {
        imid = bitexactCos(itheta);
        iside = bitexactCos(16384 - itheta);
        delta = fracMul16(@as(i32, @intCast(n - 1)) << 7, bitexactLog2tan(iside, imid));
    }

    return SplitInfo{
        .inv = inv,
        .imid = imid,
        .iside = iside,
        .delta = delta,
        .itheta = itheta,
        .qalloc = qalloc,
    };
}

fn quantBandN1(ctx: *BandContext, x: []f32, y: ?[]f32, lowband_out: ?[]f32) u32 {
    var sign: u32 = 0;
    if (ctx.remaining_bits >= (@as(i32, 1) << BITRES)) {
        sign = ctx.dec.bits(1);
        ctx.remaining_bits -= @as(i32, 1) << BITRES;
    }
    x[0] = if (sign != 0) -1.0 else 1.0;

    if (y) |ys| {
        var ysign: u32 = 0;
        if (ctx.remaining_bits >= (@as(i32, 1) << BITRES)) {
            ysign = ctx.dec.bits(1);
            ctx.remaining_bits -= @as(i32, 1) << BITRES;
        }
        ys[0] = if (ysign != 0) -1.0 else 1.0;
    }
    if (lowband_out) |lb| lb[0] = x[0];
    return 1;
}

fn quantPartition(
    ctx: *BandContext,
    x: []f32,
    n_in: usize,
    b_in: i32,
    b_blocks_in: usize,
    lowband: ?[]f32,
    lm_in: i32,
    gain: f32,
    fill_in: u32,
) u32 {
    var n = n_in;
    var lm = lm_in;
    var b_blocks = b_blocks_in;
    var fill = fill_in;
    const b0 = b_blocks;
    const i = ctx.i;
    const cache: usize = @intCast(tables.CACHE_INDEX[@as(usize, @intCast(lm + 1)) * NB_EBANDS + i]);
    var cm: u32 = 0;

    if (lm != -1 and b_in > @as(i32, tables.CACHE_BITS[cache + tables.CACHE_BITS[cache]]) + 12 and n > 2) {
        n >>= 1;
        const y = x[n..];
        lm -= 1;
        if (b_blocks == 1) fill = (fill & 1) | (fill << 1);
        b_blocks = (b_blocks + 1) >> 1;
        var b = b_in;
        const split = computeTheta(ctx, n, &b, b_blocks, b0, lm, false, &fill);
        var delta = split.delta;
        const mid: f32 = (1.0 / 32768.0) * @as(f32, @floatFromInt(split.imid));
        const side: f32 = (1.0 / 32768.0) * @as(f32, @floatFromInt(split.iside));

        if (b0 > 1 and (split.itheta & 0x3FFF) != 0) {
            if (split.itheta > 8192) {
                delta -= delta >> @intCast(4 - lm);
            } else {
                delta = @min(0, delta + ((@as(i32, @intCast(n)) << BITRES) >> @intCast(5 - lm)));
            }
        }
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= split.qalloc;
        const next_lb2: ?[]f32 = if (lowband) |lb| lb[n..] else null;
        var rebalance = ctx.remaining_bits;

        if (mbits >= sbits) {
            cm = quantPartition(ctx, x, n, mbits, b_blocks, lowband, lm, gain * mid, fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (@as(i32, 3) << BITRES) and split.itheta != 0) {
                sbits += rebalance - (@as(i32, 3) << BITRES);
            }
            cm |= quantPartition(ctx, y, n, sbits, b_blocks, next_lb2, lm, gain * side, fill >> @intCast(b_blocks)) << @intCast(b0 >> 1);
        } else {
            cm = quantPartition(ctx, y, n, sbits, b_blocks, next_lb2, lm, gain * side, fill >> @intCast(b_blocks)) << @intCast(b0 >> 1);
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (@as(i32, 3) << BITRES) and split.itheta != 16384) {
                mbits += rebalance - (@as(i32, 3) << BITRES);
            }
            cm |= quantPartition(ctx, x, n, mbits, b_blocks, lowband, lm, gain * mid, fill);
        }
        return cm;
    }

    var q = bits2pulses(i, lm, b_in);
    var curr_bits = pulses2bits(i, lm, q);
    ctx.remaining_bits -= curr_bits;
    while (ctx.remaining_bits < 0 and q > 0) {
        ctx.remaining_bits += curr_bits;
        q -= 1;
        curr_bits = pulses2bits(i, lm, q);
        ctx.remaining_bits -= curr_bits;
    }

    if (q != 0) {
        return algUnquant(x, n, getPulses(q), ctx.spread, b_blocks, ctx.dec, gain);
    }

    const cm_mask: u32 = (@as(u32, 1) << @intCast(b_blocks)) - 1;
    fill &= cm_mask;
    if (fill == 0) {
        @memset(x[0..n], 0.0);
        return 0;
    }
    if (lowband) |lb| {
        for (0..n) |j| {
            ctx.seed = lcgRand(ctx.seed);
            const tmp: f32 = if ((ctx.seed & 0x8000) != 0) 1.0 / 256.0 else -1.0 / 256.0;
            x[j] = lb[j] + tmp;
        }
        cm = fill;
    } else {
        for (0..n) |j| {
            ctx.seed = lcgRand(ctx.seed);
            x[j] = @floatFromInt(@as(i32, @bitCast(ctx.seed)) >> 20);
        }
        cm = cm_mask;
    }
    renormaliseVector(x, n, gain);
    return cm;
}

fn quantBand(
    ctx: *BandContext,
    x: []f32,
    n: usize,
    b: i32,
    b_blocks_in: usize,
    lowband_in: ?[]f32,
    lm: i32,
    lowband_out: ?[]f32,
    gain: f32,
    lowband_scratch: ?[]f32,
    fill_in: u32,
) u32 {
    if (n == 1) return quantBandN1(ctx, x, null, lowband_out);
    const n0 = n;
    var b_blocks = b_blocks_in;
    var n_b = n / b_blocks;
    var fill = fill_in;
    var lowband = lowband_in;
    const long_blocks = b_blocks == 1;
    var time_divide: usize = 0;
    var recombine: usize = 0;
    var tf_change = ctx.tf_change;

    if (tf_change > 0) recombine = @intCast(tf_change);
    if (lowband_scratch != null and lowband != null and (recombine > 0 or ((n_b & 1) == 0 and tf_change < 0) or b_blocks > 1)) {
        @memcpy(lowband_scratch.?[0..n], lowband.?[0..n]);
        lowband = lowband_scratch;
    }

    for (0..recombine) |k| {
        if (lowband) |lb| haar1(lb, n >> @intCast(k), @as(usize, 1) << @intCast(k));
        fill = tables.BIT_INTERLEAVE_TABLE[fill & 0xF] | (tables.BIT_INTERLEAVE_TABLE[(fill >> 4) & 0xF] << 2);
    }
    b_blocks >>= @intCast(recombine);
    n_b <<= @intCast(recombine);

    while ((n_b & 1) == 0 and tf_change < 0) {
        if (lowband) |lb| haar1(lb, n_b, b_blocks);
        fill |= fill << @intCast(b_blocks);
        b_blocks <<= 1;
        n_b >>= 1;
        time_divide += 1;
        tf_change += 1;
    }

    const b0 = b_blocks;
    const n_b0 = n_b;
    if (b0 > 1) {
        if (lowband) |lb| deinterleaveHadamard(lb, n_b >> @intCast(recombine), b0 << @intCast(recombine), long_blocks);
    }
    var cm = quantPartition(ctx, x, n, b, b_blocks, lowband, lm, gain, fill);
    if (b0 > 1) {
        interleaveHadamard(x, n_b >> @intCast(recombine), b0 << @intCast(recombine), long_blocks);
    }
    n_b = n_b0;
    b_blocks = b0;
    for (0..time_divide) |_| {
        b_blocks >>= 1;
        n_b <<= 1;
        cm |= cm >> @intCast(b_blocks);
        haar1(x, n_b, b_blocks);
    }
    for (0..recombine) |k| {
        cm = tables.BIT_DEINTERLEAVE_TABLE[cm & 0xF];
        haar1(x, n0 >> @intCast(k), @as(usize, 1) << @intCast(k));
    }
    b_blocks <<= @intCast(recombine);

    if (lowband_out) |lb_out| {
        const scale: f32 = @sqrt(@as(f32, @floatFromInt(n0)));
        for (0..n0) |j| lb_out[j] = scale * x[j];
    }
    cm &= (@as(u32, 1) << @intCast(b_blocks)) - 1;
    return cm;
}

fn stereoMerge(x: []f32, y: []f32, mid: f32, n: usize) void {
    var xp: f32 = 0.0;
    var side: f32 = 0.0;
    for (0..n) |j| {
        xp += y[j] * x[j];
        side += y[j] * y[j];
    }
    xp = mid * xp;
    const el = mid * mid + side - 2.0 * xp;
    const er = mid * mid + side + 2.0 * xp;
    if (er < 6e-4 or el < 6e-4) {
        @memcpy(y[0..n], x[0..n]);
        return;
    }
    const lgain: f32 = 1.0 / @sqrt(el);
    const rgain: f32 = 1.0 / @sqrt(er);
    for (0..n) |j| {
        const l = mid * x[j];
        const r = y[j];
        x[j] = lgain * (l - r);
        y[j] = rgain * (l + r);
    }
}

fn quantBandStereo(
    ctx: *BandContext,
    x: []f32,
    y: []f32,
    n: usize,
    b_in: i32,
    b_blocks: usize,
    lowband: ?[]f32,
    lm: i32,
    lowband_out: ?[]f32,
    lowband_scratch: ?[]f32,
    fill_in: u32,
) u32 {
    if (n == 1) return quantBandN1(ctx, x, y, lowband_out);
    const orig_fill = fill_in;
    var b = b_in;
    var fill = fill_in;
    const split = computeTheta(ctx, n, &b, b_blocks, b_blocks, lm, true, &fill);
    const mid: f32 = (1.0 / 32768.0) * @as(f32, @floatFromInt(split.imid));
    const side: f32 = (1.0 / 32768.0) * @as(f32, @floatFromInt(split.iside));
    var cm: u32 = 0;

    if (n == 2) {
        var mbits = b;
        var sbits: i32 = 0;
        if (split.itheta != 0 and split.itheta != 16384) sbits = @as(i32, 1) << BITRES;
        mbits -= sbits;
        const c = split.itheta > 8192;
        ctx.remaining_bits -= split.qalloc + sbits;
        const x2 = if (c) y else x;
        const y2 = if (c) x else y;
        const sign_bit: i32 = if (sbits != 0) @intCast(ctx.dec.bits(1)) else 0;
        const sign: f32 = @floatFromInt(1 - 2 * sign_bit);
        cm = quantBand(ctx, x2, n, mbits, b_blocks, lowband, lm, lowband_out, 1.0, lowband_scratch, orig_fill);
        y2[0] = -sign * x2[1];
        y2[1] = sign * x2[0];
        x[0] *= mid;
        x[1] *= mid;
        y[0] *= side;
        y[1] *= side;
        var tmp = x[0];
        x[0] = tmp - y[0];
        y[0] = tmp + y[0];
        tmp = x[1];
        x[1] = tmp - y[1];
        y[1] = tmp + y[1];
    } else {
        var mbits: i32 = @max(0, @min(b, @divTrunc(b - split.delta, 2)));
        var sbits = b - mbits;
        ctx.remaining_bits -= split.qalloc;
        var rebalance = ctx.remaining_bits;
        if (mbits >= sbits) {
            cm = quantBand(ctx, x, n, mbits, b_blocks, lowband, lm, lowband_out, 1.0, lowband_scratch, fill);
            rebalance = mbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (@as(i32, 3) << BITRES) and split.itheta != 0) {
                sbits += rebalance - (@as(i32, 3) << BITRES);
            }
            cm |= quantBand(ctx, y, n, sbits, b_blocks, null, lm, null, side, null, fill >> @intCast(b_blocks));
        } else {
            cm = quantBand(ctx, y, n, sbits, b_blocks, null, lm, null, side, null, fill >> @intCast(b_blocks));
            rebalance = sbits - (rebalance - ctx.remaining_bits);
            if (rebalance > (@as(i32, 3) << BITRES) and split.itheta != 16384) {
                mbits += rebalance - (@as(i32, 3) << BITRES);
            }
            cm |= quantBand(ctx, x, n, mbits, b_blocks, lowband, lm, lowband_out, 1.0, lowband_scratch, fill);
        }
    }

    if (n != 2) stereoMerge(x, y, mid, n);
    if (split.inv != 0) {
        for (0..n) |j| y[j] = -y[j];
    }
    return cm;
}

fn specialHybridFolding(norm: []f32, norm_length: usize, start: usize, m: usize, dual_stereo: u32) void {
    const n1 = m * @as(usize, @intCast(tables.EBANDS[start + 1] - tables.EBANDS[start]));
    const n2 = m * @as(usize, @intCast(tables.EBANDS[start + 2] - tables.EBANDS[start + 1]));
    if (n2 > n1 and 2 * n1 >= n2) {
        const src_start = 2 * n1 - n2;
        const copy_len = n2 - n1;
        copyForwards(f32, norm[n1 .. n1 + copy_len], norm[src_start .. src_start + copy_len]);
        if (dual_stereo != 0) {
            copyForwards(f32, norm[norm_length + n1 .. norm_length + n1 + copy_len], norm[norm_length + src_start .. norm_length + src_start + copy_len]);
        }
    }
}

fn quantAllBands(
    start: usize,
    end: usize,
    x_buf: []f32,
    y_buf: ?[]f32,
    collapse_masks: *[2 * NB_EBANDS]u8,
    pulses: *const [NB_EBANDS]i32,
    short_blocks: usize,
    spread: usize,
    dual_stereo_in: u32,
    intensity: usize,
    tf_res: *const [NB_EBANDS]i32,
    total_bits: i32,
    balance_in: i32,
    dec: *RangeDecoder,
    lm: usize,
    coded_bands: usize,
    seed: u32,
    disable_inv: bool,
) u32 {
    const m: usize = @as(usize, 1) << @intCast(lm);
    const b_blocks: usize = if (short_blocks != 0) m else 1;
    const norm_offset = m * @as(usize, @intCast(tables.EBANDS[start]));
    const channels: usize = if (y_buf != null) 2 else 1;
    const norm_length = m * @as(usize, @intCast(tables.EBANDS[NB_EBANDS - 1])) - norm_offset;

    var norm_storage: [2 * CELT_FRAME_SIZE]f32 = @splat(0);
    const norm = norm_storage[0..norm_length];
    const norm2 = norm_storage[norm_length .. 2 * norm_length];

    var lowband_scratch: ?[]f32 = x_buf[m * @as(usize, @intCast(tables.EBANDS[NB_EBANDS - 1])) ..];
    var lowband_offset: usize = 0;
    var update_lowband = true;
    var dual_stereo = dual_stereo_in;
    var balance = balance_in;

    var ctx = BandContext{
        .i = 0,
        .intensity = intensity,
        .spread = spread,
        .tf_change = 0,
        .dec = dec,
        .remaining_bits = 0,
        .seed = seed,
        .disable_inv = disable_inv,
        .avoid_split_noise = b_blocks > 1,
    };

    for (start..end) |i| {
        ctx.i = i;
        const is_last = i == end - 1;
        const band_start = m * @as(usize, @intCast(tables.EBANDS[i]));
        const band_end = m * @as(usize, @intCast(tables.EBANDS[i + 1]));
        const n = band_end - band_start;
        var x = x_buf[band_start..];
        var y: ?[]f32 = if (y_buf) |yb| yb[band_start..] else null;

        const tell = dec.tellFrac();
        if (i != start) balance -= tell;
        const remaining_bits = total_bits - tell - 1;
        ctx.remaining_bits = remaining_bits;

        var b: i32 = 0;
        if (i < coded_bands) {
            const curr_balance = @divTrunc(balance, @as(i32, @intCast(@min(3, coded_bands - i))));
            b = @max(0, @min(16383, @min(remaining_bits + 1, pulses[i] + curr_balance)));
        }

        if ((band_start >= norm_offset + n or i == start + 1) and (update_lowband or lowband_offset == 0)) {
            lowband_offset = i;
        }
        if (i == start + 1) {
            specialHybridFolding(&norm_storage, norm_length, start, m, dual_stereo);
        }

        const tf_change = tf_res[i];
        ctx.tf_change = tf_change;
        if (i >= NB_EBANDS) {
            x = norm;
            if (y_buf != null) y = norm;
            lowband_scratch = null;
        }
        if (is_last) lowband_scratch = null;

        var effective_lowband: ?usize = null;
        var x_cm: u32 = 0;
        var y_cm: u32 = 0;
        if (lowband_offset != 0 and (spread != SPREAD_AGGRESSIVE or b_blocks > 1 or tf_change < 0)) {
            const lb_band_start = m * @as(usize, @intCast(tables.EBANDS[lowband_offset]));
            const eff_lb: usize = lb_band_start -| (norm_offset + n);
            effective_lowband = eff_lb;
            var fold_start = lowband_offset;
            while (fold_start > 0) {
                fold_start -= 1;
                if (m * @as(usize, @intCast(tables.EBANDS[fold_start])) <= eff_lb + norm_offset) break;
            }
            var fold_end = lowband_offset - 1;
            while (true) {
                fold_end += 1;
                if (!(fold_end < i and m * @as(usize, @intCast(tables.EBANDS[fold_end])) < eff_lb + norm_offset + n)) break;
            }
            var fold_i = fold_start;
            while (true) {
                x_cm |= collapse_masks[fold_i * channels];
                y_cm |= collapse_masks[fold_i * channels + channels - 1];
                fold_i += 1;
                if (fold_i >= fold_end) break;
            }
        } else {
            x_cm = (@as(u32, 1) << @intCast(b_blocks)) - 1;
            y_cm = x_cm;
        }

        if (dual_stereo != 0 and i == intensity) {
            dual_stereo = 0;
            for (0..band_start - norm_offset) |j| {
                norm[j] = 0.5 * (norm[j] + norm2[j]);
            }
        }

        const lb_out_1: ?[]f32 = if (is_last) null else norm[band_start - norm_offset ..];
        const lb_out_2: ?[]f32 = if (is_last) null else norm2[band_start - norm_offset ..];
        const lb_in_1: ?[]f32 = if (effective_lowband) |el| norm[el..] else null;
        const lb_in_2: ?[]f32 = if (effective_lowband) |el| norm2[el..] else null;
        const lm_i: i32 = @intCast(lm);

        if (dual_stereo != 0) {
            x_cm = quantBand(&ctx, x, n, b >> 1, b_blocks, lb_in_1, lm_i, lb_out_1, 1.0, lowband_scratch, x_cm);
            y_cm = quantBand(&ctx, y.?, n, b >> 1, b_blocks, lb_in_2, lm_i, lb_out_2, 1.0, lowband_scratch, y_cm);
        } else {
            if (y) |ys| {
                x_cm = quantBandStereo(&ctx, x, ys, n, b, b_blocks, lb_in_1, lm_i, lb_out_1, lowband_scratch, x_cm | y_cm);
            } else {
                x_cm = quantBand(&ctx, x, n, b, b_blocks, lb_in_1, lm_i, lb_out_1, 1.0, lowband_scratch, x_cm | y_cm);
            }
            y_cm = x_cm;
        }

        collapse_masks[i * channels] = @truncate(x_cm);
        collapse_masks[i * channels + channels - 1] = @truncate(y_cm);
        balance += pulses[i] + tell;
        update_lowband = b > (@as(i32, @intCast(n)) << BITRES);
        ctx.avoid_split_noise = false;
    }

    return ctx.seed;
}

fn antiCollapse(
    x: []f32,
    collapse_masks: *const [2 * NB_EBANDS]u8,
    lm: usize,
    channels: usize,
    size: usize,
    start: usize,
    end: usize,
    log_e: *const [2 * NB_EBANDS]f32,
    prev1_log_e: *const [2 * NB_EBANDS]f32,
    prev2_log_e: *const [2 * NB_EBANDS]f32,
    pulses: *const [NB_EBANDS]i32,
    seed_in: u32,
) void {
    var seed = seed_in;
    const m: usize = @as(usize, 1) << @intCast(lm);
    for (start..end) |i| {
        const n0: usize = @intCast(tables.EBANDS[i + 1] - tables.EBANDS[i]);
        const depth: i32 = @divFloor(1 + pulses[i], @as(i32, @intCast(n0))) >> @intCast(lm);
        const thresh: f32 = 0.5 * @exp2(-0.125 * @as(f32, @floatFromInt(depth)));
        const sqrt1: f32 = 1.0 / @sqrt(@as(f32, @floatFromInt(n0 << @intCast(lm))));
        for (0..channels) |c| {
            var prev1 = prev1_log_e[c * NB_EBANDS + i];
            var prev2 = prev2_log_e[c * NB_EBANDS + i];
            if (channels == 1) {
                prev1 = @max(prev1, prev1_log_e[NB_EBANDS + i]);
                prev2 = @max(prev2, prev2_log_e[NB_EBANDS + i]);
            }
            const ediff = @max(@as(f32, 0.0), log_e[c * NB_EBANDS + i] - @min(prev1, prev2));
            var r: f32 = 2.0 * @exp2(-ediff);
            if (lm == 3) r *= 1.41421356;
            r = @min(thresh, r) * sqrt1;

            const base = c * size + (@as(usize, @intCast(tables.EBANDS[i])) << @intCast(lm));
            var renormalize = false;
            for (0..m) |k| {
                if ((collapse_masks[i * channels + c] & (@as(u8, 1) << @intCast(k))) == 0) {
                    for (0..n0) |j| {
                        seed = lcgRand(seed);
                        x[base + (j << @intCast(lm)) + k] = if ((seed & 0x8000) != 0) r else -r;
                    }
                    renormalize = true;
                }
            }
            if (renormalize) {
                renormaliseVector(x[base..], n0 << @intCast(lm), 1.0);
            }
        }
    }
}

fn denormaliseBands(
    x: []const f32,
    x_offset: usize,
    freq: []f32,
    band_log_e: *const [2 * NB_EBANDS]f32,
    log_offset: usize,
    start_in: usize,
    end_in: usize,
    m: usize,
    silence: bool,
) void {
    const n = m * SHORT_MDCT_SIZE;
    var start = start_in;
    var end = end_in;
    var bound = m * @as(usize, @intCast(tables.EBANDS[end]));
    if (silence) {
        bound = 0;
        start = 0;
        end = 0;
    }
    const start_bin = m * @as(usize, @intCast(tables.EBANDS[start]));
    @memset(freq[0..start_bin], 0.0);
    var f = start_bin;
    var xi = x_offset + start_bin;
    for (start..end) |i| {
        const band_start = m * @as(usize, @intCast(tables.EBANDS[i]));
        const band_end = m * @as(usize, @intCast(tables.EBANDS[i + 1]));
        const lg = band_log_e[log_offset + i] + tables.E_MEANS[i];
        const g: f32 = @exp2(@min(@as(f32, 32.0), lg));
        for (band_start..band_end) |_| {
            freq[f] = x[xi] * g;
            f += 1;
            xi += 1;
        }
    }
    @memset(freq[bound..n], 0.0);
}

fn combFilter(
    y: []f32,
    y_offset: usize,
    x: []const f32,
    x_offset: usize,
    t0_in: usize,
    t1_in: usize,
    n: usize,
    g0: f32,
    g1: f32,
    tapset0: usize,
    tapset1: usize,
    overlap_in: usize,
) void {
    if (g0 == 0.0 and g1 == 0.0) {
        if (y.ptr != x.ptr or y_offset != x_offset) {
            @memcpy(y[y_offset .. y_offset + n], x[x_offset .. x_offset + n]);
        }
        return;
    }
    const t0 = @max(t0_in, COMBFILTER_MINPERIOD);
    const t1 = @max(t1_in, COMBFILTER_MINPERIOD);
    const g00 = g0 * tables.COMB_GAINS[tapset0][0];
    const g01 = g0 * tables.COMB_GAINS[tapset0][1];
    const g02 = g0 * tables.COMB_GAINS[tapset0][2];
    const g10 = g1 * tables.COMB_GAINS[tapset1][0];
    const g11 = g1 * tables.COMB_GAINS[tapset1][1];
    const g12 = g1 * tables.COMB_GAINS[tapset1][2];

    var x1 = x[x_offset - t1 + 1];
    var x2 = x[x_offset - t1];
    var x3 = x[x_offset - t1 - 1];
    var x4 = x[x_offset - t1 - 2];

    var overlap = overlap_in;
    if (g0 == g1 and t0 == t1 and tapset0 == tapset1) overlap = 0;

    var i: usize = 0;
    while (i < overlap) : (i += 1) {
        const x0 = x[x_offset + i - t1 + 2];
        const f = tables.WINDOW[i] * tables.WINDOW[i];
        const xi = x_offset + i;
        y[y_offset + i] = x[xi] +
            ((1.0 - f) * g00) * x[xi - t0] +
            ((1.0 - f) * g01) * (x[xi - t0 + 1] + x[xi - t0 - 1]) +
            ((1.0 - f) * g02) * (x[xi - t0 + 2] + x[xi - t0 - 2]) +
            (f * g10) * x2 +
            (f * g11) * (x1 + x3) +
            (f * g12) * (x0 + x4);
        x4 = x3;
        x3 = x2;
        x2 = x1;
        x1 = x0;
    }

    if (g1 == 0.0) {
        if (y.ptr != x.ptr or y_offset != x_offset) {
            @memcpy(y[y_offset + overlap .. y_offset + n], x[x_offset + overlap .. x_offset + n]);
        }
        return;
    }

    var c4 = x[x_offset + i - t1 - 2];
    var c3 = x[x_offset + i - t1 - 1];
    var c2 = x[x_offset + i - t1];
    var c1 = x[x_offset + i - t1 + 1];
    for (i..n) |j| {
        const c0 = x[x_offset + j - t1 + 2];
        y[y_offset + j] = x[x_offset + j] + g10 * c2 + g11 * (c1 + c3) + g12 * (c0 + c4);
        c4 = c3;
        c3 = c2;
        c2 = c1;
        c1 = c0;
    }
}

// ============================================================================
// CELT Decoder
// ============================================================================

const CeltDecoder = struct {
    channels: usize,
    stream_channels: usize,
    start: usize,
    end: usize,
    rng: u32,
    disable_inv: bool,
    postfilter_period: usize,
    postfilter_period_old: usize,
    postfilter_gain: f32,
    postfilter_gain_old: f32,
    postfilter_tapset: usize,
    postfilter_tapset_old: usize,
    preemph_mem: [2]f64,
    decode_mem: [2][DECODE_BUFFER_SIZE + OVERLAP]f32,
    old_band_e: [2 * NB_EBANDS]f32,
    old_log_e: [2 * NB_EBANDS]f32,
    old_log_e2: [2 * NB_EBANDS]f32,
    background_log_e: [2 * NB_EBANDS]f32,
    loss_duration: usize,
    fft_tables: CeltFftTables,

    pub fn init() CeltDecoder {
        return initChannels(1);
    }

    pub fn initChannels(channels: usize) CeltDecoder {
        var celt = CeltDecoder{
            .channels = channels,
            .stream_channels = channels,
            .start = 0,
            .end = NB_EBANDS,
            .rng = 0,
            .disable_inv = channels == 1,
            .postfilter_period = 0,
            .postfilter_period_old = 0,
            .postfilter_gain = 0.0,
            .postfilter_gain_old = 0.0,
            .postfilter_tapset = 0,
            .postfilter_tapset_old = 0,
            .preemph_mem = .{ 0.0, 0.0 },
            .decode_mem = .{ @splat(0), @splat(0) },
            .old_band_e = @splat(0),
            .old_log_e = @splat(-28.0),
            .old_log_e2 = @splat(-28.0),
            .background_log_e = @splat(0),
            .loss_duration = 0,
            .fft_tables = CeltFftTables.init(),
        };
        celt.reset();
        return celt;
    }

    pub fn reset(self: *CeltDecoder) void {
        self.rng = 0;
        self.postfilter_period = 0;
        self.postfilter_period_old = 0;
        self.postfilter_gain = 0.0;
        self.postfilter_gain_old = 0.0;
        self.postfilter_tapset = 0;
        self.postfilter_tapset_old = 0;
        self.preemph_mem = .{ 0.0, 0.0 };
        self.decode_mem = .{ @splat(0), @splat(0) };
        self.old_band_e = @splat(0);
        self.background_log_e = @splat(0);
        self.old_log_e = @splat(-28.0);
        self.old_log_e2 = @splat(-28.0);
        self.loss_duration = 0;
    }

    /// Standalone CELT 960-sample IMDCT helper (retained for unit test compatibility).
    fn imdct(self: *const CeltDecoder, spectrum: *const [CELT_FRAME_SIZE]f32, time_data: *[CELT_FRAME_SIZE]f32) void {
        var tmp: [CELT_FRAME_SIZE + OVERLAP]f32 = @splat(0);
        mdctBackward(&self.fft_tables, spectrum, 0, &tmp, 0, 0, 1);
        @memcpy(time_data, tmp[0..CELT_FRAME_SIZE]);
    }

    fn decode(
        self: *CeltDecoder,
        data: ?[]const u8,
        length: usize,
        pcm: []f32,
        pcm_offset: usize,
        frame_size: usize,
        range_decoder: ?*RangeDecoder,
        accumulate: bool,
    ) !usize {
        const cc = self.channels;
        const c = self.stream_channels;
        const start = self.start;
        const end = self.end;

        var lm: usize = 0;
        while (lm <= MAX_LM and (SHORT_MDCT_SIZE << @intCast(lm)) != frame_size) lm += 1;
        if (lm > MAX_LM) return AudioError.InvalidFrameData;

        const m: usize = @as(usize, 1) << @intCast(lm);
        const n = m * SHORT_MDCT_SIZE;
        const out_syn = DECODE_BUFFER_SIZE - n;

        if (data == null or length <= 1) {
            for (0..cc) |ch| {
                copyForwards(f32, self.decode_mem[ch][0 .. DECODE_BUFFER_SIZE + OVERLAP - n], self.decode_mem[ch][n .. DECODE_BUFFER_SIZE + OVERLAP]);
                @memset(self.decode_mem[ch][DECODE_BUFFER_SIZE - n .. DECODE_BUFFER_SIZE + OVERLAP], 0.0);
            }
            self.deemphasis(out_syn, pcm, pcm_offset, n, accumulate);
            self.loss_duration = @min(10000, self.loss_duration + m);
            return frame_size;
        }

        var local_dec: RangeDecoder = undefined;
        const dec: *RangeDecoder = if (range_decoder) |rd| rd else blk: {
            local_dec = RangeDecoder.init(data.?, length);
            break :blk &local_dec;
        };

        if (c == 1) {
            for (0..NB_EBANDS) |i| {
                self.old_band_e[i] = @max(self.old_band_e[i], self.old_band_e[NB_EBANDS + i]);
            }
        }

        var total_bits: i32 = @intCast(length * 8);
        var tell = dec.tell();
        var silence: u32 = 0;
        if (tell >= total_bits) {
            silence = 1;
        } else if (tell == 1) {
            silence = dec.bitLogp(15);
        }
        if (silence != 0) {
            tell = @intCast(length * 8);
            dec.nbits_total += tell - dec.tell();
        }

        var postfilter_gain: f32 = 0.0;
        var postfilter_pitch: usize = 0;
        var postfilter_tapset: usize = 0;
        if (start == 0 and tell + 16 <= total_bits) {
            if (dec.bitLogp(1) != 0) {
                const octave = dec.uint(6);
                postfilter_pitch = (@as(usize, 16) << @intCast(octave)) + @as(usize, dec.bits(@intCast(4 + octave))) - 1;
                const qg = dec.bits(3);
                if (dec.tell() + 2 <= total_bits) {
                    postfilter_tapset = @intCast(dec.icdf(&tables.TAPSET_ICDF, 2));
                }
                postfilter_gain = 0.09375 * @as(f32, @floatFromInt(qg + 1));
            }
            tell = dec.tell();
        }

        var is_transient: u32 = 0;
        if (lm > 0 and tell + 3 <= total_bits) {
            is_transient = dec.bitLogp(3);
            tell = dec.tell();
        }
        const short_blocks: usize = if (is_transient != 0) m else 0;
        const intra_ener: u32 = if (tell + 3 <= total_bits) dec.bitLogp(3) else 0;

        if (intra_ener == 0 and self.loss_duration != 0) {
            const missing: f32 = @floatFromInt(@min(@as(usize, 10), self.loss_duration >> @intCast(lm)));
            const safety: f32 = if (lm == 0) 1.5 else if (lm == 1) 0.5 else 0.0;
            for (0..2) |ch| {
                for (start..end) |i| {
                    const idx = ch * NB_EBANDS + i;
                    if (self.old_band_e[idx] < @max(self.old_log_e[idx], self.old_log_e2[idx])) {
                        var e0 = self.old_band_e[idx];
                        const slope = @max(self.old_log_e[idx] - e0, 0.5 * (self.old_log_e2[idx] - e0));
                        e0 -= @max(@as(f32, 0.0), (1.0 + missing) * slope);
                        self.old_band_e[idx] = @max(-20.0, e0);
                    } else {
                        self.old_band_e[idx] = @min(self.old_band_e[idx], @min(self.old_log_e[idx], self.old_log_e2[idx]));
                    }
                    self.old_band_e[idx] -= safety;
                }
            }
        }

        unquantCoarseEnergy(start, end, &self.old_band_e, intra_ener, dec, c, lm);

        var tf_res: [NB_EBANDS]i32 = @splat(0);
        self.tfDecode(start, end, is_transient, &tf_res, lm, dec);

        tell = dec.tell();
        var spread_decision: usize = SPREAD_NORMAL;
        if (tell + 4 <= total_bits) {
            spread_decision = @intCast(dec.icdf(&tables.SPREAD_ICDF, 5));
        }

        var cap: [NB_EBANDS]i32 = @splat(0);
        initCaps(&cap, lm, c);
        var offsets: [NB_EBANDS]i32 = @splat(0);
        var dynalloc_logp: u5 = 6;
        total_bits <<= BITRES;
        tell = dec.tellFrac();
        for (start..end) |i| {
            const width: i32 = (@as(i32, @intCast(c)) * (@as(i32, tables.EBANDS[i + 1]) - @as(i32, tables.EBANDS[i]))) << @intCast(lm);
            const quanta: i32 = @min(width << BITRES, @max(@as(i32, 6) << BITRES, width));
            var loop_logp = dynalloc_logp;
            var boost: i32 = 0;
            while (tell + (@as(i32, loop_logp) << BITRES) < total_bits and boost < cap[i]) {
                const flag = dec.bitLogp(loop_logp);
                tell = dec.tellFrac();
                if (flag == 0) break;
                boost += quanta;
                total_bits -= quanta;
                loop_logp = 1;
            }
            offsets[i] = boost;
            if (boost > 0) dynalloc_logp = @max(@as(u5, 2), dynalloc_logp - 1);
        }

        var fine_quant: [NB_EBANDS]i32 = @splat(0);
        const alloc_trim: i32 = if (tell + (@as(i32, 6) << BITRES) <= total_bits)
            @intCast(dec.icdf(&tables.TRIM_ICDF, 7))
        else
            5;
        var avail_bits: i32 = (@as(i32, @intCast(length * 8)) << BITRES) - dec.tellFrac() - 1;
        const anti_collapse_rsv: i32 = if (is_transient != 0 and lm >= 2 and avail_bits >= (@as(i32, @intCast(lm + 2)) << BITRES))
            @as(i32, 1) << BITRES
        else
            0;
        avail_bits -= anti_collapse_rsv;

        var pulses: [NB_EBANDS]i32 = @splat(0);
        var fine_priority: [NB_EBANDS]i32 = @splat(0);
        const allocation = computeAllocation(start, end, &offsets, &cap, alloc_trim, avail_bits, &pulses, &fine_quant, &fine_priority, c, lm, dec);

        unquantFineEnergy(start, end, &self.old_band_e, &fine_quant, dec, c);

        for (0..cc) |ch| {
            copyForwards(f32, self.decode_mem[ch][0 .. DECODE_BUFFER_SIZE + OVERLAP - n], self.decode_mem[ch][n .. DECODE_BUFFER_SIZE + OVERLAP]);
        }

        var collapse_masks: [2 * NB_EBANDS]u8 = @splat(0);
        var x_buf: [2 * CELT_FRAME_SIZE]f32 = @splat(0);
        self.rng = quantAllBands(
            start,
            end,
            x_buf[0..n],
            if (c == 2) x_buf[n .. 2 * n] else null,
            &collapse_masks,
            &pulses,
            short_blocks,
            spread_decision,
            allocation.dual_stereo,
            allocation.intensity,
            &tf_res,
            @as(i32, @intCast(length)) * (@as(i32, 8) << BITRES) - anti_collapse_rsv,
            allocation.balance,
            dec,
            lm,
            allocation.coded_bands,
            self.rng,
            self.disable_inv,
        );

        var anti_collapse_on: u32 = 0;
        if (anti_collapse_rsv > 0) anti_collapse_on = dec.bits(1);
        unquantEnergyFinalise(start, end, &self.old_band_e, &fine_quant, &fine_priority, @as(i32, @intCast(length * 8)) - dec.tell(), dec, c);
        if (anti_collapse_on != 0) {
            antiCollapse(&x_buf, &collapse_masks, lm, c, n, start, end, &self.old_band_e, &self.old_log_e, &self.old_log_e2, &pulses, self.rng);
        }
        if (silence != 0) {
            @memset(self.old_band_e[0 .. c * NB_EBANDS], -28.0);
        }

        self.synthesis(&x_buf, out_syn, start, @min(end, NB_EBANDS), c, cc, is_transient, lm, silence == 1);

        for (0..cc) |ch| {
            self.postfilter_period = @max(self.postfilter_period, COMBFILTER_MINPERIOD);
            self.postfilter_period_old = @max(self.postfilter_period_old, COMBFILTER_MINPERIOD);
            const mem = &self.decode_mem[ch];
            combFilter(mem, out_syn, mem, out_syn, self.postfilter_period_old, self.postfilter_period, SHORT_MDCT_SIZE, self.postfilter_gain_old, self.postfilter_gain, self.postfilter_tapset_old, self.postfilter_tapset, OVERLAP);
            if (lm != 0) {
                combFilter(mem, out_syn + SHORT_MDCT_SIZE, mem, out_syn + SHORT_MDCT_SIZE, self.postfilter_period, postfilter_pitch, n - SHORT_MDCT_SIZE, self.postfilter_gain, postfilter_gain, self.postfilter_tapset, postfilter_tapset, OVERLAP);
            }
        }
        self.postfilter_period_old = self.postfilter_period;
        self.postfilter_gain_old = self.postfilter_gain;
        self.postfilter_tapset_old = self.postfilter_tapset;
        self.postfilter_period = postfilter_pitch;
        self.postfilter_gain = postfilter_gain;
        self.postfilter_tapset = postfilter_tapset;
        if (lm != 0) {
            self.postfilter_period_old = self.postfilter_period;
            self.postfilter_gain_old = self.postfilter_gain;
            self.postfilter_tapset_old = self.postfilter_tapset;
        }

        if (c == 1) {
            @memcpy(self.old_band_e[NB_EBANDS .. 2 * NB_EBANDS], self.old_band_e[0..NB_EBANDS]);
        }
        if (is_transient == 0) {
            self.old_log_e2 = self.old_log_e;
            self.old_log_e = self.old_band_e;
        } else {
            for (0..2 * NB_EBANDS) |i| {
                self.old_log_e[i] = @min(self.old_log_e[i], self.old_band_e[i]);
            }
        }
        const max_bg_inc: f32 = @as(f32, @floatFromInt(@min(@as(usize, 160), self.loss_duration + m))) * 0.001;
        for (0..2 * NB_EBANDS) |i| {
            self.background_log_e[i] = @min(self.background_log_e[i] + max_bg_inc, self.old_band_e[i]);
        }
        for (0..2) |ch| {
            for (0..start) |i| {
                self.old_band_e[ch * NB_EBANDS + i] = 0.0;
                self.old_log_e[ch * NB_EBANDS + i] = -28.0;
                self.old_log_e2[ch * NB_EBANDS + i] = -28.0;
            }
            for (end..NB_EBANDS) |i| {
                self.old_band_e[ch * NB_EBANDS + i] = 0.0;
                self.old_log_e[ch * NB_EBANDS + i] = -28.0;
                self.old_log_e2[ch * NB_EBANDS + i] = -28.0;
            }
        }

        self.rng = dec.rng;
        self.deemphasis(out_syn, pcm, pcm_offset, n, accumulate);
        self.loss_duration = 0;
        return frame_size;
    }

    fn tfDecode(self: *const CeltDecoder, start: usize, end: usize, is_transient: u32, tf_res: *[NB_EBANDS]i32, lm: usize, dec: *RangeDecoder) void {
        _ = self;
        var budget: i32 = @intCast(dec.storage * 8);
        var tell = dec.tell();
        var logp: u5 = if (is_transient != 0) 2 else 4;
        const tf_select_rsv: i32 = if (lm > 0 and tell + @as(i32, logp) + 1 <= budget) 1 else 0;
        budget -= tf_select_rsv;
        var tf_changed: u32 = 0;
        var curr: u32 = 0;
        for (start..end) |i| {
            if (tell + @as(i32, logp) <= budget) {
                curr ^= dec.bitLogp(logp);
                tell = dec.tell();
                tf_changed |= curr;
            }
            tf_res[i] = @intCast(curr);
            logp = if (is_transient != 0) 4 else 5;
        }
        const is_tr: usize = @intCast(is_transient);
        const tf_ch: usize = @intCast(tf_changed);
        var tf_select: usize = 0;
        if (tf_select_rsv != 0 and
            tables.TF_SELECT_TABLE[lm][4 * is_tr + tf_ch] !=
                tables.TF_SELECT_TABLE[lm][4 * is_tr + 2 + tf_ch])
        {
            tf_select = @intCast(dec.bitLogp(1));
        }
        for (start..end) |i| {
            tf_res[i] = tables.TF_SELECT_TABLE[lm][4 * is_tr + 2 * tf_select + @as(usize, @intCast(tf_res[i]))];
        }
    }

    fn synthesis(
        self: *CeltDecoder,
        x: []const f32,
        out_syn: usize,
        start: usize,
        eff_end: usize,
        c: usize,
        cc: usize,
        is_transient: u32,
        lm: usize,
        silence: bool,
    ) void {
        const m: usize = @as(usize, 1) << @intCast(lm);
        const n = m * SHORT_MDCT_SIZE;
        var freq: [CELT_FRAME_SIZE]f32 = @splat(0);
        const blocks: usize = if (is_transient != 0) m else 1;
        const nb: usize = if (is_transient != 0) SHORT_MDCT_SIZE else SHORT_MDCT_SIZE << @intCast(lm);
        const shift: usize = if (is_transient != 0) MAX_LM else MAX_LM - lm;

        if (cc == 2 and c == 1) {
            denormaliseBands(x, 0, freq[0..n], &self.old_band_e, 0, start, eff_end, m, silence);
            const freq2_offset = out_syn + OVERLAP / 2;
            @memcpy(self.decode_mem[1][freq2_offset .. freq2_offset + n], freq[0..n]);
            for (0..blocks) |b| {
                mdctBackward(&self.fft_tables, &self.decode_mem[1], freq2_offset + b, &self.decode_mem[0], out_syn + nb * b, shift, blocks);
            }
            for (0..blocks) |b| {
                mdctBackward(&self.fft_tables, &freq, b, &self.decode_mem[1], out_syn + nb * b, shift, blocks);
            }
        } else if (cc == 1 and c == 2) {
            var freq2: [CELT_FRAME_SIZE]f32 = @splat(0);
            denormaliseBands(x, 0, freq[0..n], &self.old_band_e, 0, start, eff_end, m, silence);
            denormaliseBands(x, n, freq2[0..n], &self.old_band_e, NB_EBANDS, start, eff_end, m, silence);
            for (0..n) |i| freq[i] = 0.5 * freq[i] + 0.5 * freq2[i];
            for (0..blocks) |b| {
                mdctBackward(&self.fft_tables, &freq, b, &self.decode_mem[0], out_syn + nb * b, shift, blocks);
            }
        } else {
            for (0..cc) |ch| {
                denormaliseBands(x, ch * n, freq[0..n], &self.old_band_e, ch * NB_EBANDS, start, eff_end, m, silence);
                for (0..blocks) |b| {
                    mdctBackward(&self.fft_tables, &freq, b, &self.decode_mem[ch], out_syn + nb * b, shift, blocks);
                }
            }
        }
    }

    fn deemphasis(self: *CeltDecoder, out_syn: usize, pcm: []f32, pcm_offset: usize, n: usize, accumulate: bool) void {
        const cc = self.channels;
        for (0..cc) |ch| {
            const x = &self.decode_mem[ch];
            var m = self.preemph_mem[ch];
            for (0..n) |j| {
                const tmp: f32 = @floatCast(@as(f64, x[out_syn + j]) + @as(f64, VERY_SMALL) + m);
                m = @as(f64, PREEMPH) * @as(f64, tmp);
                const out = tmp * (1.0 / 32768.0);
                const idx = pcm_offset + j * cc + ch;
                if (idx < pcm.len) {
                    pcm[idx] = if (accumulate) pcm[idx] + out else out;
                }
            }
            self.preemph_mem[ch] = m;
        }
    }
};

// ============================================================================
// Opus Packet Framing (RFC 6716 section 3.2)
// ============================================================================

fn packetMode(toc: u8) u16 {
    if ((toc & 0x80) != 0) return MODE_CELT_ONLY;
    if ((toc & 0x60) == 0x60) return MODE_HYBRID;
    return MODE_SILK_ONLY;
}

fn packetBandwidth(toc: u8) u8 {
    if ((toc & 0x80) != 0) {
        const bw = BANDWIDTH_MEDIUMBAND + ((toc >> 5) & 0x03);
        return if (bw == BANDWIDTH_MEDIUMBAND) BANDWIDTH_NARROWBAND else bw;
    }
    if ((toc & 0x60) == 0x60) {
        return if ((toc & 0x10) != 0) BANDWIDTH_FULLBAND else BANDWIDTH_SUPERWIDEBAND;
    }
    return BANDWIDTH_NARROWBAND + ((toc >> 5) & 0x03);
}

pub fn opusFrameSamples(toc: u8) usize {
    if ((toc & 0x80) != 0) return (FS << @intCast((toc >> 3) & 0x03)) / 400;
    if ((toc & 0x60) == 0x60) return if ((toc & 0x08) != 0) FS / 50 else FS / 100;
    const size: u5 = @intCast((toc >> 3) & 0x03);
    return if (size == 3) FS * 60 / 1000 else (FS << size) / 100;
}

const FrameSpan = struct {
    offset: usize,
    length: usize,
};

const ParsedPacket = struct {
    toc: u8,
    frame_count: usize,
    frames: [48]FrameSpan,
};

fn parseOpusPacket(data: []const u8) !ParsedPacket {
    if (data.len == 0) return AudioError.TruncatedData;
    const toc = data[0];
    const frame_size = opusFrameSamples(toc);
    var pos: usize = 1;
    var rem: isize = @intCast(data.len - 1);
    var sizes: [48]usize = @splat(0);
    var last_size: isize = rem;
    var count: usize = 0;

    switch (toc & 0x03) {
        0 => {
            count = 1;
        },
        1 => {
            count = 2;
            if ((rem & 1) != 0) return AudioError.InvalidFrameData;
            last_size = @divExact(rem, 2);
            sizes[0] = @intCast(last_size);
        },
        2 => {
            count = 2;
            const sz = try parseFrameLength(data, &pos, &rem);
            if (@as(isize, @intCast(sz)) > rem) return AudioError.InvalidFrameData;
            sizes[0] = sz;
            last_size = rem - @as(isize, @intCast(sz));
        },
        3 => {
            if (rem < 1) return AudioError.InvalidFrameData;
            const ch = data[pos];
            pos += 1;
            rem -= 1;
            count = ch & 0x3F;
            if (count == 0 or count > 48 or frame_size * count > MAX_FRAME_SIZE) return AudioError.InvalidFrameData;

            if ((ch & 0x40) != 0) {
                while (true) {
                    if (rem <= 0) return AudioError.InvalidFrameData;
                    const p = data[pos];
                    pos += 1;
                    rem -= 1;
                    const pad: isize = if (p == 255) 254 else p;
                    rem -= pad;
                    if (p != 255) break;
                }
            }
            if (rem < 0) return AudioError.InvalidFrameData;

            const cbr = (ch & 0x80) == 0;
            if (!cbr) {
                last_size = rem;
                for (0..count - 1) |i| {
                    const before = rem;
                    const sz = try parseFrameLength(data, &pos, &rem);
                    if (@as(isize, @intCast(sz)) > rem) return AudioError.InvalidFrameData;
                    sizes[i] = sz;
                    last_size -= (before - rem) + @as(isize, @intCast(sz));
                }
                if (last_size < 0) return AudioError.InvalidFrameData;
            } else {
                const count_i: isize = @intCast(count);
                last_size = @divTrunc(rem, count_i);
                if (last_size * count_i != rem) return AudioError.InvalidFrameData;
                for (0..count - 1) |i| sizes[i] = @intCast(last_size);
            }
        },
        else => unreachable,
    }

    if (last_size < 0 or last_size > 1275) return AudioError.InvalidFrameData;
    sizes[count - 1] = @intCast(last_size);

    var parsed = ParsedPacket{
        .toc = toc,
        .frame_count = count,
        .frames = undefined,
    };
    for (0..count) |i| {
        if (pos + sizes[i] > data.len) return AudioError.TruncatedData;
        parsed.frames[i] = .{ .offset = pos, .length = sizes[i] };
        pos += sizes[i];
    }
    return parsed;
}

fn parseFrameLength(data: []const u8, pos: *usize, rem: *isize) !usize {
    if (rem.* < 1) return AudioError.InvalidFrameData;
    const b0 = data[pos.*];
    if (b0 < 252) {
        pos.* += 1;
        rem.* -= 1;
        return b0;
    }
    if (rem.* < 2) return AudioError.InvalidFrameData;
    const sz: usize = @as(usize, 4) * data[pos.* + 1] + b0;
    pos.* += 2;
    rem.* -= 2;
    return sz;
}

fn smoothFade(
    in1: []const f32,
    in1_offset: usize,
    in2: []const f32,
    in2_offset: usize,
    out: []f32,
    out_offset: usize,
    overlap: usize,
    channels: usize,
) void {
    for (0..channels) |c| {
        for (0..overlap) |i| {
            const w = tables.WINDOW[i] * tables.WINDOW[i];
            out[out_offset + i * channels + c] = w * in2[in2_offset + i * channels + c] + (1.0 - w) * in1[in1_offset + i * channels + c];
        }
    }
}

// ============================================================================
// Core Opus State (SILK + CELT + Hybrid + Redundancy + Mode Transitions)
// ============================================================================

const OpusCore = struct {
    channels: usize,
    celt: CeltDecoder,
    silk: SilkDecoder,
    mode: u16 = MODE_NONE,
    prev_mode: u16 = MODE_NONE,
    prev_redundancy: bool = false,
    bandwidth: u8 = 0,
    frame_size: usize = F20,
    stream_channels: usize,

    fn initInto(self: *OpusCore, channels: usize) void {
        self.* = .{
            .channels = channels,
            .celt = CeltDecoder.initChannels(channels),
            .silk = SilkDecoder.init(channels),
            .stream_channels = channels,
        };
    }

    /// Decode a full Opus packet into `out_pcm` (interleaved f32). Returns samples per channel decoded.
    fn decodePacket(self: *OpusCore, packet: []const u8, out_pcm: []f32) !usize {
        const parsed = try parseOpusPacket(packet);
        const frame_samples = opusFrameSamples(parsed.toc);
        self.mode = packetMode(parsed.toc);
        self.bandwidth = packetBandwidth(parsed.toc);
        self.frame_size = frame_samples;
        self.stream_channels = if ((parsed.toc & 0x04) != 0) 2 else 1;

        var total_samples: usize = 0;
        for (0..parsed.frame_count) |i| {
            const span = parsed.frames[i];
            const decoded = try self.decodeFrame(
                packet[span.offset .. span.offset + span.length],
                out_pcm,
                total_samples * self.channels,
                frame_samples,
            );
            total_samples += decoded;
        }
        return total_samples;
    }

    fn decodeFrame(self: *OpusCore, frame_in: ?[]const u8, pcm: []f32, pcm_offset: usize, frame_size_in: usize) !usize {
        var len: usize = if (frame_in) |f| f.len else 0;
        var data: ?[]const u8 = frame_in;
        var frame_size = @min(frame_size_in, FS / 25 * 3);
        if (len <= 1) {
            data = null;
            frame_size = @min(frame_size, self.frame_size);
        }

        var audiosize: usize = 0;
        var mode: u16 = MODE_NONE;
        var bandwidth: u8 = 0;
        var local_dec: RangeDecoder = undefined;
        var dec: ?*RangeDecoder = null;

        if (data) |d| {
            audiosize = self.frame_size;
            mode = self.mode;
            bandwidth = self.bandwidth;
            local_dec = RangeDecoder.init(d, len);
            dec = &local_dec;
        } else {
            audiosize = frame_size;
            mode = if (self.prev_redundancy) MODE_CELT_ONLY else self.prev_mode;
            bandwidth = 0;
            if (mode == MODE_NONE) {
                const end_idx = @min(pcm.len, pcm_offset + audiosize * self.channels);
                if (pcm_offset < end_idx) @memset(pcm[pcm_offset..end_idx], 0.0);
                return audiosize;
            }
            if (audiosize > F20) {
                var done: usize = 0;
                while (done < audiosize) {
                    done += try self.decodeFrame(null, pcm, pcm_offset + done * self.channels, @min(audiosize - done, F20));
                }
                return frame_size;
            }
            if (audiosize < F20) {
                if (audiosize > F10) {
                    audiosize = F10;
                } else if (mode != MODE_SILK_ONLY and audiosize > F5 and audiosize < F10) {
                    audiosize = F5;
                }
            }
        }

        var transition = false;
        var pcm_transition: [F5 * MAX_CHANNELS]f32 = @splat(0);
        var has_transition = false;
        if (data != null and self.prev_mode > 0 and
            ((mode == MODE_CELT_ONLY and self.prev_mode != MODE_CELT_ONLY and !self.prev_redundancy) or
                (mode != MODE_CELT_ONLY and self.prev_mode == MODE_CELT_ONLY)))
        {
            transition = true;
        }
        if (transition and mode == MODE_CELT_ONLY) {
            _ = try self.decodeFrame(null, &pcm_transition, 0, @min(F5, audiosize));
            has_transition = true;
        }
        if (audiosize > frame_size) return AudioError.FrameSizeMismatch;
        frame_size = @intCast(audiosize);

        var pcm_silk: [MAX_FRAME_SIZE * MAX_CHANNELS]i16 = undefined;
        var has_silk = false;
        if (mode != MODE_CELT_ONLY) {
            if (self.prev_mode == MODE_CELT_ONLY) self.silk.reset();
            const payload_ms = @max(@as(usize, 10), 1000 * audiosize / FS);
            var internal_rate: usize = 16000;
            if (data != null and mode == MODE_SILK_ONLY) {
                if (bandwidth == BANDWIDTH_NARROWBAND) {
                    internal_rate = 8000;
                } else if (bandwidth == BANDWIDTH_MEDIUMBAND) {
                    internal_rate = 12000;
                }
            }
            const lost: i32 = if (data != null) FLAG_DECODE_NORMAL else FLAG_PACKET_LOST;
            var decoded: usize = 0;
            while (decoded < frame_size) {
                const first_frame = decoded == 0;
                const count = try self.silk.decode(dec, lost, first_frame, .{
                    .channels_internal = self.stream_channels,
                    .internal_sample_rate = internal_rate,
                    .payload_ms = payload_ms,
                }, &pcm_silk, decoded * self.channels);
                decoded += count;
            }
            has_silk = true;
        }

        var start_band: usize = 0;
        var redundancy = false;
        var redundancy_bytes: usize = 0;
        var celt_to_silk = false;
        if (dec != null and mode != MODE_CELT_ONLY and dec.?.tell() + 17 + @as(i32, if (mode == MODE_HYBRID) 20 else 0) <= @as(i32, @intCast(8 * len))) {
            redundancy = if (mode == MODE_HYBRID) dec.?.bitLogp(12) == 1 else true;
            if (redundancy) {
                celt_to_silk = dec.?.bitLogp(1) == 1;
                redundancy_bytes = if (mode == MODE_HYBRID)
                    @as(usize, dec.?.uint(256)) + 2
                else
                    len -| @as(usize, @intCast((dec.?.tell() + 7) >> 3));
                if (redundancy_bytes <= len) {
                    len -= redundancy_bytes;
                } else {
                    len = 0;
                }
                if (@as(i32, @intCast(len * 8)) < dec.?.tell()) {
                    len = 0;
                    redundancy_bytes = 0;
                    redundancy = false;
                }
                dec.?.storage -|= redundancy_bytes;
            }
        }

        if (mode != MODE_CELT_ONLY) start_band = 17;
        if (redundancy) transition = false;
        if (transition and mode != MODE_CELT_ONLY) {
            _ = try self.decodeFrame(null, &pcm_transition, 0, @min(F5, audiosize));
            has_transition = true;
        }

        if (data != null) {
            self.celt.end = if (bandwidth == BANDWIDTH_NARROWBAND)
                13
            else if (bandwidth <= BANDWIDTH_WIDEBAND)
                17
            else if (bandwidth == BANDWIDTH_SUPERWIDEBAND)
                19
            else
                21;
        }
        self.celt.stream_channels = self.stream_channels;

        var redundant_audio: [F5 * MAX_CHANNELS]f32 = @splat(0);
        if (redundancy and celt_to_silk and data != null and len + redundancy_bytes <= data.?.len) {
            self.celt.start = 0;
            _ = try self.celt.decode(data.?[len .. len + redundancy_bytes], redundancy_bytes, &redundant_audio, 0, F5, null, false);
        }

        self.celt.start = start_band;
        if (mode != MODE_SILK_ONLY) {
            const celt_frame_size = @min(F20, frame_size);
            if (mode != self.prev_mode and self.prev_mode > 0 and !self.prev_redundancy) {
                self.celt.reset();
            }
            const celt_slice: ?[]const u8 = if (data) |d| d[0..@min(len, d.len)] else null;
            _ = try self.celt.decode(celt_slice, len, pcm, pcm_offset, celt_frame_size, dec, false);
        } else {
            const end_idx = @min(pcm.len, pcm_offset + frame_size * self.channels);
            if (pcm_offset < end_idx) @memset(pcm[pcm_offset..end_idx], 0.0);
            if (self.prev_mode == MODE_HYBRID and !(redundancy and celt_to_silk and self.prev_redundancy)) {
                const silence_pkt = [_]u8{ 0xFF, 0xFF };
                self.celt.start = 0;
                _ = try self.celt.decode(&silence_pkt, 2, pcm, pcm_offset, F2_5, null, false);
            }
        }

        if (mode != MODE_CELT_ONLY and has_silk) {
            const total = frame_size * self.channels;
            for (0..total) |i| {
                if (pcm_offset + i < pcm.len) {
                    pcm[pcm_offset + i] += @as(f32, @floatFromInt(pcm_silk[i])) / 32768.0;
                }
            }
        }

        if (redundancy and !celt_to_silk and data != null and len + redundancy_bytes <= data.?.len) {
            self.celt.reset();
            self.celt.start = 0;
            _ = try self.celt.decode(data.?[len .. len + redundancy_bytes], redundancy_bytes, &redundant_audio, 0, F5, null, false);
            if (pcm_offset + self.channels * frame_size <= pcm.len) {
                smoothFade(pcm, pcm_offset + self.channels * (frame_size - F2_5), &redundant_audio, self.channels * F2_5, pcm, pcm_offset + self.channels * (frame_size - F2_5), F2_5, self.channels);
            }
        }
        if (redundancy and celt_to_silk and (self.prev_mode != MODE_SILK_ONLY or self.prev_redundancy)) {
            const count_25 = F2_5 * self.channels;
            if (pcm_offset + count_25 * 2 <= pcm.len) {
                @memcpy(pcm[pcm_offset .. pcm_offset + count_25], redundant_audio[0..count_25]);
                smoothFade(&redundant_audio, count_25, pcm, pcm_offset + count_25, pcm, pcm_offset + count_25, F2_5, self.channels);
            }
        }
        if (has_transition) {
            const count_25 = F2_5 * self.channels;
            if (audiosize >= F5 and pcm_offset + count_25 * 2 <= pcm.len) {
                @memcpy(pcm[pcm_offset .. pcm_offset + count_25], pcm_transition[0..count_25]);
                smoothFade(&pcm_transition, count_25, pcm, pcm_offset + count_25, pcm, pcm_offset + count_25, F2_5, self.channels);
            } else if (pcm_offset + count_25 <= pcm.len) {
                smoothFade(&pcm_transition, 0, pcm, pcm_offset, pcm, pcm_offset, F2_5, self.channels);
            }
        }

        self.prev_mode = mode;
        self.prev_redundancy = redundancy and !celt_to_silk;
        return audiosize;
    }
};

// ============================================================================
// Public OpusDecoder
// ============================================================================

pub const OpusDecoder = struct {
    allocator: Allocator,

    // Configuration
    sample_rate: u32,
    channels: u8,

    // Full RFC 6716 decoder state (heap-allocated to keep stack footprint small)
    core: *OpusCore,

    // Packet loss concealment state (kept for API & unit test compatibility)
    plc_state: [MAX_FRAME_SIZE]f32,
    last_packet_valid: bool,

    const Self = @This();

    pub fn init(allocator: Allocator, sample_rate: u32, channels: u8) !Self {
        if (channels < 1 or channels > MAX_CHANNELS) return AudioError.UnsupportedChannelCount;
        const core = try allocator.create(OpusCore);
        core.initInto(channels);

        return Self{
            .allocator = allocator,
            .sample_rate = sample_rate,
            .channels = channels,
            .core = core,
            .plc_state = @splat(0),
            .last_packet_valid = false,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.destroy(self.core);
    }

    /// Decode one Opus packet into interleaved f32 samples in `output`.
    /// Returns the number of samples per channel decoded.
    pub fn decode(self: *Self, packet: []const u8, output: []f32, frame_size: usize) !usize {
        if (packet.len == 0) {
            return self.concealLoss(output, frame_size);
        }

        const samples_per_ch = try self.core.decodePacket(packet, output);

        // Save state for PLC
        const total_written = @min(samples_per_ch * @as(usize, self.channels), output.len);
        const plc_size = @min(total_written, self.plc_state.len);
        @memcpy(self.plc_state[0..plc_size], output[0..plc_size]);
        self.last_packet_valid = true;

        return samples_per_ch;
    }

    fn concealLoss(self: *Self, output: []f32, frame_size: usize) !usize {
        if (self.last_packet_valid) {
            const copy_size = @min(frame_size, @min(self.plc_state.len, output.len));
            for (0..copy_size) |i| {
                const fade = 1.0 - @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(copy_size));
                output[i] = self.plc_state[i] * fade;
            }
            if (copy_size < frame_size and copy_size < output.len) {
                @memset(output[copy_size..@min(frame_size, output.len)], 0);
            }
        } else {
            @memset(output[0..@min(frame_size, output.len)], 0);
        }

        self.last_packet_valid = false;
        return frame_size;
    }
};

// ============================================================================
// High-Level Decoders: Raw Packets & Ogg Opus
// ============================================================================

fn buildOpusAudioFrame(
    allocator: Allocator,
    interleaved: []const f32,
    channels: u8,
    pre_skip: usize,
    max_output_frames: ?usize,
    gain: f32,
) !AudioFrame {
    const ch: usize = channels;
    const total_frames = if (ch > 0) interleaved.len / ch else 0;
    const start_frame = @min(pre_skip, total_frames);
    var avail_frames = total_frames - start_frame;
    if (max_output_frames) |limit| {
        avail_frames = @min(avail_frames, limit);
    }

    var af = try AudioFrame.init(allocator, @intCast(avail_frames), .f32le, channels, FS);
    errdefer af.deinit();

    const start_sample = start_frame * ch;
    const sample_count = avail_frames * ch;
    for (0..sample_count) |i| {
        const v = math.clamp(interleaved[start_sample + i] * gain, -1.0, 1.0);
        const bits: u32 = @bitCast(v);
        std.mem.writeInt(u32, af.data[i * 4 ..][0..4], bits, .little);
    }
    return af;
}

/// Decode a sequence of raw Opus packets (e.g. from WebM/Matroska or RTP)
/// at 48 kHz, trimming `pre_skip` samples from the start.
pub fn decodePackets(
    allocator: Allocator,
    channels: u8,
    pre_skip: u16,
    packets: []const []const u8,
) !AudioFrame {
    if (channels < 1 or channels > MAX_CHANNELS) return AudioError.UnsupportedChannelCount;

    var decoder = try OpusDecoder.init(allocator, FS, channels);
    defer decoder.deinit();

    var all_pcm: std.ArrayList(f32) = .empty;
    defer all_pcm.deinit(allocator);

    const ch_usize: usize = channels;
    const pkt_buf = try allocator.alloc(f32, MAX_FRAME_SIZE * ch_usize);
    defer allocator.free(pkt_buf);

    for (packets) |pkt| {
        if (pkt.len == 0) continue;
        const samples_per_ch = try decoder.core.decodePacket(pkt, pkt_buf);
        try all_pcm.appendSlice(allocator, pkt_buf[0 .. samples_per_ch * ch_usize]);
    }

    return buildOpusAudioFrame(allocator, all_pcm.items, channels, pre_skip, null, 1.0);
}

/// Decode an Ogg Opus file into an interleaved 48 kHz f32le AudioFrame,
/// applying OpusHead pre-skip, output gain, and last granule end-padding trim.
pub fn decodeOggOpus(allocator: Allocator, data: []const u8) !AudioFrame {
    if (!ogg.isOgg(data)) return AudioError.InvalidFormat;

    // Extract packets from the first logical Ogg bitstream (handling multi-page packets).
    var packets: std.ArrayList([]u8) = .empty;
    defer {
        for (packets.items) |p| allocator.free(p);
        packets.deinit(allocator);
    }

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(allocator);

    var serial: ?u32 = null;
    var last_granule: i64 = -1;
    var offset: usize = 0;

    while (offset + 27 <= data.len) {
        const page = ogg.OggPage.parse(data[offset..]) catch break;
        if (serial == null) serial = page.serial_number;
        const ours = page.serial_number == serial.?;

        var body_pos: usize = 0;
        for (page.segment_table) |seg_len| {
            if (body_pos + seg_len > page.data.len) break;
            if (ours) {
                try pending.appendSlice(allocator, page.data[body_pos .. body_pos + seg_len]);
            }
            body_pos += seg_len;
            if (ours and seg_len < 255) {
                const pkt = try pending.toOwnedSlice(allocator);
                try packets.append(allocator, pkt);
            }
        }

        if (ours and page.granule_position >= 0) {
            last_granule = page.granule_position;
        }
        offset += page.total_size;
    }

    if (packets.items.len == 0) return AudioError.InvalidFormat;

    const head = try opus_fmt.OpusHead.parse(packets.items[0]);
    if (head.channels < 1 or head.channels > MAX_CHANNELS) return AudioError.UnsupportedChannelCount;
    if (@backingInt(head.mapping_family) > 1) return AudioError.UnsupportedFormat;

    var decoder = try OpusDecoder.init(allocator, FS, head.channels);
    defer decoder.deinit();

    var all_pcm: std.ArrayList(f32) = .empty;
    defer all_pcm.deinit(allocator);

    const ch_usize: usize = head.channels;
    const pkt_buf = try allocator.alloc(f32, MAX_FRAME_SIZE * ch_usize);
    defer allocator.free(pkt_buf);

    // Packet 0 is OpusHead, Packet 1 is OpusTags, audio packets start at index 2.
    if (packets.items.len > 2) {
        for (packets.items[2..]) |pkt| {
            if (pkt.len == 0) continue;
            const samples_per_ch = try decoder.core.decodePacket(pkt, pkt_buf);
            try all_pcm.appendSlice(allocator, pkt_buf[0 .. samples_per_ch * ch_usize]);
        }
    }

    const gain_db = head.getOutputGainDb();
    const gain: f32 = @floatCast(math.pow(f64, 10.0, @as(f64, gain_db) / 20.0));
    const max_frames: ?usize = if (last_granule >= @as(i64, head.pre_skip))
        @intCast(@as(u64, @intCast(last_granule)) - head.pre_skip)
    else
        null;

    return buildOpusAudioFrame(allocator, all_pcm.items, head.channels, head.pre_skip, max_frames, gain);
}

// ============================================================================
// Tests
// ============================================================================

test "OpusDecoder init" {
    const allocator = std.testing.allocator;

    var decoder = try OpusDecoder.init(allocator, 48000, 2);
    defer decoder.deinit();

    try std.testing.expectEqual(@as(u32, 48000), decoder.sample_rate);
    try std.testing.expectEqual(@as(u8, 2), decoder.channels);
}

test "OpusDecoder packet loss concealment" {
    const allocator = std.testing.allocator;

    var decoder = try OpusDecoder.init(allocator, 48000, 1);
    defer decoder.deinit();

    // Set up PLC state
    for (0..960) |i| {
        decoder.plc_state[i] = 0.5;
    }
    decoder.last_packet_valid = true;

    var output: [960]f32 = undefined;
    const samples = try decoder.concealLoss(&output, 960);

    try std.testing.expectEqual(@as(usize, 960), samples);

    // Check that output is faded
    try std.testing.expect(output[0] > output[959]);
}

test "CELT IMDCT" {
    var celt = CeltDecoder.init();

    var spectrum: [CELT_FRAME_SIZE]f32 = @splat(0);
    var time_data: [CELT_FRAME_SIZE]f32 = undefined;

    spectrum[0] = 1.0;

    celt.imdct(&spectrum, &time_data);

    // Check output is non-zero
    var non_zero = false;
    for (time_data) |sample| {
        if (sample != 0) {
            non_zero = true;
            break;
        }
    }
    try std.testing.expect(non_zero);
}

test "Opus CELT silent packet decode" {
    const allocator = std.testing.allocator;
    // Config 31 (CELT FB 20ms), mono, 1 frame: TOC = 0xF8; 2-byte silent frame
    const pkt = [_]u8{ 0xF8, 0xFF, 0xFE };
    const packets = [_][]const u8{&pkt};
    var frame = try decodePackets(allocator, 1, 0, &packets);
    defer frame.deinit();

    try std.testing.expectEqual(@as(u64, 960), frame.num_samples);
    try std.testing.expectEqual(@as(u8, 1), frame.channels);
    try std.testing.expectEqual(@as(u32, 48000), frame.sample_rate);
}
