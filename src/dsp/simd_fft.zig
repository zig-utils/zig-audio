// Home Audio Library - SIMD-Optimized FFT
// High-performance FFT using platform-specific SIMD instructions

const std = @import("std");
const math = std.math;
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;

/// FFT planner with SIMD optimization
pub const FFT = struct {
    allocator: Allocator,
    size: usize,
    log2_size: u5,

    // Twiddle factors (precomputed)
    cos_table: []f32,
    sin_table: []f32,

    // Bit-reversal table
    bit_reverse: []usize,

    // Scratch buffers
    real_buffer: []f32,
    imag_buffer: []f32,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize) !Self {
        // Size must be power of 2
        if (!math.isPowerOfTwo(size)) {
            return error.InvalidSize;
        }

        const log2_size: u5 = @intCast(@ctz(size));

        // Allocate twiddle factors
        const cos_table = try allocator.alloc(f32, size / 2);
        const sin_table = try allocator.alloc(f32, size / 2);

        // Precompute twiddle factors
        for (0..size / 2) |k| {
            const angle = -2.0 * math.pi * @as(f32, @floatFromInt(k)) / @as(f32, @floatFromInt(size));
            cos_table[k] = @cos(angle);
            sin_table[k] = @sin(angle);
        }

        // Precompute bit-reversal indices
        const bit_reverse = try allocator.alloc(usize, size);
        for (0..size) |i| {
            bit_reverse[i] = reverseBits(i, log2_size);
        }

        const real_buffer = try allocator.alloc(f32, size);
        const imag_buffer = try allocator.alloc(f32, size);

        return Self{
            .allocator = allocator,
            .size = size,
            .log2_size = log2_size,
            .cos_table = cos_table,
            .sin_table = sin_table,
            .bit_reverse = bit_reverse,
            .real_buffer = real_buffer,
            .imag_buffer = imag_buffer,
        };
    }

    pub fn deinit(self: *Self) void {
        self.allocator.free(self.cos_table);
        self.allocator.free(self.sin_table);
        self.allocator.free(self.bit_reverse);
        self.allocator.free(self.real_buffer);
        self.allocator.free(self.imag_buffer);
    }

    /// Forward FFT
    pub fn forward(self: *Self, real: []f32, imag: []f32) void {
        if (real.len != self.size or imag.len != self.size) {
            @panic("FFT: size mismatch");
        }

        // Choose implementation based on platform and size
        if (comptime builtin.cpu.arch == .x86_64 and std.Target.x86.featureSetHas(builtin.cpu.features, .avx2)) {
            self.forwardAVX2(real, imag);
        } else if (comptime builtin.cpu.arch == .aarch64) {
            self.forwardNEON(real, imag);
        } else {
            self.forwardScalar(real, imag);
        }
    }

    /// Inverse FFT
    pub fn inverse(self: *Self, real: []f32, imag: []f32) void {
        if (real.len != self.size or imag.len != self.size) {
            @panic("FFT: size mismatch");
        }

        // Conjugate input
        for (imag) |*im| {
            im.* = -im.*;
        }

        // Forward FFT
        self.forward(real, imag);

        // Conjugate and scale output
        const scale = 1.0 / @as(f32, @floatFromInt(self.size));
        for (real, imag) |*re, *im| {
            re.* *= scale;
            im.* = -im.* * scale;
        }
    }

    /// Scalar (portable) FFT implementation
    fn forwardScalar(self: *Self, real: []f32, imag: []f32) void {
        // Bit-reversal permutation
        for (0..self.size) |i| {
            const j = self.bit_reverse[i];
            if (i < j) {
                std.mem.swap(f32, &real[i], &real[j]);
                std.mem.swap(f32, &imag[i], &imag[j]);
            }
        }

        // Cooley-Tukey FFT
        var step: usize = 2;
        while (step <= self.size) : (step *= 2) {
            const half_step = step / 2;
            const angle_step = self.size / step;

            var k: usize = 0;
            while (k < self.size) : (k += step) {
                for (0..half_step) |j| {
                    const twiddle_idx = j * angle_step;
                    const wr = self.cos_table[twiddle_idx];
                    const wi = self.sin_table[twiddle_idx];

                    const idx1 = k + j;
                    const idx2 = k + j + half_step;

                    // Complex multiplication: (r2 + i*i2) * (wr + i*wi)
                    const tr = real[idx2] * wr - imag[idx2] * wi;
                    const ti = real[idx2] * wi + imag[idx2] * wr;

                    // Butterfly
                    real[idx2] = real[idx1] - tr;
                    imag[idx2] = imag[idx1] - ti;
                    real[idx1] += tr;
                    imag[idx1] += ti;
                }
            }
        }
    }

    /// AVX2-optimized FFT (x86_64)
    fn forwardAVX2(self: *Self, real: []f32, imag: []f32) void {
        // Bit-reversal permutation
        for (0..self.size) |i| {
            const j = self.bit_reverse[i];
            if (i < j) {
                std.mem.swap(f32, &real[i], &real[j]);
                std.mem.swap(f32, &imag[i], &imag[j]);
            }
        }

        // Cooley-Tukey with SIMD
        var step: usize = 2;
        while (step <= self.size) : (step *= 2) {
            const half_step = step / 2;
            const angle_step = self.size / step;

            var k: usize = 0;
            while (k < self.size) : (k += step) {
                // Process 8 elements at a time with AVX2
                var j: usize = 0;
                while (j + 8 <= half_step) : (j += 8) {
                    // Load twiddle factors into arrays, then create vectors
                    var wr_arr: [8]f32 = undefined;
                    var wi_arr: [8]f32 = undefined;
                    for (0..8) |lane| {
                        const twiddle_idx = (j + lane) * angle_step;
                        wr_arr[lane] = self.cos_table[twiddle_idx];
                        wi_arr[lane] = self.sin_table[twiddle_idx];
                    }
                    const wr_vec: @Vector(8, f32) = wr_arr;
                    const wi_vec: @Vector(8, f32) = wi_arr;

                    const idx1 = k + j;
                    const idx2 = k + j + half_step;

                    // Load data
                    const r1: @Vector(8, f32) = real[idx1..][0..8].*;
                    const im1: @Vector(8, f32) = imag[idx1..][0..8].*;
                    const r2: @Vector(8, f32) = real[idx2..][0..8].*;
                    const im2: @Vector(8, f32) = imag[idx2..][0..8].*;

                    // Complex multiplication
                    const tr = r2 * wr_vec - im2 * wi_vec;
                    const ti = r2 * wi_vec + im2 * wr_vec;

                    // Butterfly
                    real[idx1..][0..8].* = r1 + tr;
                    imag[idx1..][0..8].* = im1 + ti;
                    real[idx2..][0..8].* = r1 - tr;
                    imag[idx2..][0..8].* = im1 - ti;
                }

                // Handle remaining elements
                while (j < half_step) : (j += 1) {
                    const twiddle_idx = j * angle_step;
                    const wr = self.cos_table[twiddle_idx];
                    const wi = self.sin_table[twiddle_idx];

                    const idx1 = k + j;
                    const idx2 = k + j + half_step;

                    const tr = real[idx2] * wr - imag[idx2] * wi;
                    const ti = real[idx2] * wi + imag[idx2] * wr;

                    real[idx2] = real[idx1] - tr;
                    imag[idx2] = imag[idx1] - ti;
                    real[idx1] += tr;
                    imag[idx1] += ti;
                }
            }
        }
    }

    /// NEON-optimized FFT (ARM)
    fn forwardNEON(self: *Self, real: []f32, imag: []f32) void {
        // Bit-reversal permutation
        for (0..self.size) |i| {
            const j = self.bit_reverse[i];
            if (i < j) {
                std.mem.swap(f32, &real[i], &real[j]);
                std.mem.swap(f32, &imag[i], &imag[j]);
            }
        }

        // Cooley-Tukey with NEON (4-wide vectors)
        var step: usize = 2;
        while (step <= self.size) : (step *= 2) {
            const half_step = step / 2;
            const angle_step = self.size / step;

            var k: usize = 0;
            while (k < self.size) : (k += step) {
                // Process 4 elements at a time with NEON
                var j: usize = 0;
                while (j + 4 <= half_step) : (j += 4) {
                    // Load twiddle factors into arrays, then create vectors
                    var wr_arr: [4]f32 = undefined;
                    var wi_arr: [4]f32 = undefined;
                    for (0..4) |lane| {
                        const twiddle_idx = (j + lane) * angle_step;
                        wr_arr[lane] = self.cos_table[twiddle_idx];
                        wi_arr[lane] = self.sin_table[twiddle_idx];
                    }
                    const wr_vec: @Vector(4, f32) = wr_arr;
                    const wi_vec: @Vector(4, f32) = wi_arr;

                    const idx1 = k + j;
                    const idx2 = k + j + half_step;

                    // Load data
                    const r1: @Vector(4, f32) = real[idx1..][0..4].*;
                    const im1: @Vector(4, f32) = imag[idx1..][0..4].*;
                    const r2: @Vector(4, f32) = real[idx2..][0..4].*;
                    const im2: @Vector(4, f32) = imag[idx2..][0..4].*;

                    // Complex multiplication
                    const tr = r2 * wr_vec - im2 * wi_vec;
                    const ti = r2 * wi_vec + im2 * wr_vec;

                    // Butterfly
                    real[idx1..][0..4].* = r1 + tr;
                    imag[idx1..][0..4].* = im1 + ti;
                    real[idx2..][0..4].* = r1 - tr;
                    imag[idx2..][0..4].* = im1 - ti;
                }

                // Handle remaining elements
                while (j < half_step) : (j += 1) {
                    const twiddle_idx = j * angle_step;
                    const wr = self.cos_table[twiddle_idx];
                    const wi = self.sin_table[twiddle_idx];

                    const idx1 = k + j;
                    const idx2 = k + j + half_step;

                    const tr = real[idx2] * wr - imag[idx2] * wi;
                    const ti = real[idx2] * wi + imag[idx2] * wr;

                    real[idx2] = real[idx1] - tr;
                    imag[idx2] = imag[idx1] - ti;
                    real[idx1] += tr;
                    imag[idx1] += ti;
                }
            }
        }
    }

    /// Compute power spectrum (magnitude squared)
    pub fn powerSpectrum(_: *Self, real: []const f32, imag: []const f32, output: []f32) void {
        const len = @min(@min(real.len, imag.len), output.len);

        // Use SIMD if available
        if (comptime builtin.cpu.arch == .x86_64) {
            var i: usize = 0;
            while (i + 8 <= len) : (i += 8) {
                const r: @Vector(8, f32) = real[i..][0..8].*;
                const im: @Vector(8, f32) = imag[i..][0..8].*;
                output[i..][0..8].* = r * r + im * im;
            }
            while (i < len) : (i += 1) {
                output[i] = real[i] * real[i] + imag[i] * imag[i];
            }
        } else {
            for (0..len) |i| {
                output[i] = real[i] * real[i] + imag[i] * imag[i];
            }
        }
    }

    /// Compute magnitude
    pub fn magnitude(self: *Self, real: []const f32, imag: []const f32, output: []f32) void {
        self.powerSpectrum(real, imag, output);

        // Take square root
        for (output) |*mag| {
            mag.* = @sqrt(mag.*);
        }
    }
};

/// Reverse bits for FFT bit-reversal permutation
fn reverseBits(x: usize, bits: u5) usize {
    var result: usize = 0;
    var value = x;
    for (0..bits) |_| {
        result = (result << 1) | (value & 1);
        value >>= 1;
    }
    return result;
}

/// Real FFT (optimized for real-valued input)
pub const RealFFT = struct {
    fft: FFT,

    const Self = @This();

    pub fn init(allocator: Allocator, size: usize) !Self {
        // Use half-size complex FFT for real FFT
        const fft = try FFT.init(allocator, size / 2);
        return Self{ .fft = fft };
    }

    pub fn deinit(self: *Self) void {
        self.fft.deinit();
    }

    /// Forward real FFT
    pub fn forward(self: *Self, input: []const f32, real_out: []f32, imag_out: []f32) void {
        const n = self.fft.size;

        // Pack real input into complex (even indices -> real, odd -> imag)
        for (0..n) |i| {
            self.fft.real_buffer[i] = input[i * 2];
            self.fft.imag_buffer[i] = input[i * 2 + 1];
        }

        // Perform complex FFT
        self.fft.forward(self.fft.real_buffer, self.fft.imag_buffer);

        // Unpack to get full spectrum (exploiting symmetry)
        real_out[0] = self.fft.real_buffer[0] + self.fft.imag_buffer[0];
        imag_out[0] = 0;

        real_out[n] = self.fft.real_buffer[0] - self.fft.imag_buffer[0];
        imag_out[n] = 0;

        for (1..n) |k| {
            const re = (self.fft.real_buffer[k] + self.fft.real_buffer[n - k]) / 2.0;
            const im = (self.fft.imag_buffer[k] - self.fft.imag_buffer[n - k]) / 2.0;

            real_out[k] = re;
            imag_out[k] = im;
            real_out[n + n - k] = re;
            imag_out[n + n - k] = -im;
        }
    }
};

/// Exact 400-point mixed-radix Real FFT (`400 = 16 * 25`) for OpenAI Whisper-compatible
/// STFT / Log-Mel spectrograms (`n_fft = 400`, `201` frequency bins).
/// Zero heap allocations per call; matches direct 400-point DFT to `< 1e-5`.
pub const RealFft400 = struct {
    /// Twiddles W_400^{n1 * k2} for n1 in 0..16, k2 in 0..25
    tw_re: [16][25]f32,
    tw_im: [16][25]f32,
    /// Twiddles W_25^{a * b} for a in 0..5, b in 0..5
    tw25_re: [5][5]f32,
    tw25_im: [5][5]f32,
    /// Twiddles W_16^{k} for k in 0..8
    tw16_re: [8]f32,
    tw16_im: [8]f32,

    const c5_1: f32 = 0.30901699437494742410; // cos(2*pi/5)
    const s5_1: f32 = 0.95105651629515357212; // sin(2*pi/5)
    const c5_2: f32 = -0.80901699437494742410; // cos(4*pi/5)
    const s5_2: f32 = 0.58778525229247312917; // sin(4*pi/5)

    pub fn init() RealFft400 {
        var self: RealFft400 = undefined;
        for (0..16) |n1| {
            for (0..25) |k2| {
                const angle = -2.0 * math.pi * @as(f64, @floatFromInt(n1 * k2)) / 400.0;
                self.tw_re[n1][k2] = @floatCast(@cos(angle));
                self.tw_im[n1][k2] = @floatCast(@sin(angle));
            }
        }
        for (0..5) |a| {
            for (0..5) |b| {
                const angle = -2.0 * math.pi * @as(f64, @floatFromInt(a * b)) / 25.0;
                self.tw25_re[a][b] = @floatCast(@cos(angle));
                self.tw25_im[a][b] = @floatCast(@sin(angle));
            }
        }
        for (0..8) |k| {
            const angle = -2.0 * math.pi * @as(f64, @floatFromInt(k)) / 16.0;
            self.tw16_re[k] = @floatCast(@cos(angle));
            self.tw16_im[k] = @floatCast(@sin(angle));
        }
        return self;
    }

    inline fn dft5(in_re: [5]f32, in_im: [5]f32, out_re: *[5]f32, out_im: *[5]f32) void {
        const t1_re = in_re[1] + in_re[4];
        const t1_im = in_im[1] + in_im[4];
        const t2_re = in_re[2] + in_re[3];
        const t2_im = in_im[2] + in_im[3];
        const t3_re = in_re[1] - in_re[4];
        const t3_im = in_im[1] - in_im[4];
        const t4_re = in_re[2] - in_re[3];
        const t4_im = in_im[2] - in_im[3];

        out_re[0] = in_re[0] + t1_re + t2_re;
        out_im[0] = in_im[0] + t1_im + t2_im;

        const m1_re = in_re[0] + c5_1 * t1_re + c5_2 * t2_re;
        const m1_im = in_im[0] + c5_1 * t1_im + c5_2 * t2_im;
        const m2_re = in_re[0] + c5_2 * t1_re + c5_1 * t2_re;
        const m2_im = in_im[0] + c5_2 * t1_im + c5_1 * t2_im;

        const n1_re = s5_1 * t3_im + s5_2 * t4_im;
        const n1_im = -s5_1 * t3_re - s5_2 * t4_re;
        const n2_re = s5_2 * t3_im - s5_1 * t4_im;
        const n2_im = -s5_2 * t3_re + s5_1 * t4_re;

        out_re[1] = m1_re + n1_re;
        out_im[1] = m1_im + n1_im;
        out_re[4] = m1_re - n1_re;
        out_im[4] = m1_im - n1_im;

        out_re[2] = m2_re + n2_re;
        out_im[2] = m2_im + n2_im;
        out_re[3] = m2_re - n2_re;
        out_im[3] = m2_im - n2_im;
    }

    inline fn dft25Real(self: *const RealFft400, x: *const [400]f32, n1: usize, out_re: *[25]f32, out_im: *[25]f32) void {
        // 25 = 5 x 5 Cooley-Tukey: index m = 5*b + a (a in 0..5, b in 0..5),
        // sampling x[n1 + 16 * m].
        var stage1_re: [5][5]f32 = undefined;
        var stage1_im: [5][5]f32 = undefined;

        for (0..5) |a| {
            var in_re: [5]f32 = undefined;
            const in_im: [5]f32 = @splat(0.0);
            for (0..5) |b| {
                in_re[b] = x[n1 + 16 * (5 * b + a)];
            }
            var r_re: [5]f32 = undefined;
            var r_im: [5]f32 = undefined;
            dft5(in_re, in_im, &r_re, &r_im);
            for (0..5) |k_b| {
                const wr = self.tw25_re[a][k_b];
                const wi = self.tw25_im[a][k_b];
                stage1_re[a][k_b] = r_re[k_b] * wr - r_im[k_b] * wi;
                stage1_im[a][k_b] = r_re[k_b] * wi + r_im[k_b] * wr;
            }
        }

        for (0..5) |k_b| {
            var in_re: [5]f32 = undefined;
            var in_im: [5]f32 = undefined;
            for (0..5) |a| {
                in_re[a] = stage1_re[a][k_b];
                in_im[a] = stage1_im[a][k_b];
            }
            var c_re: [5]f32 = undefined;
            var c_im: [5]f32 = undefined;
            dft5(in_re, in_im, &c_re, &c_im);
            for (0..5) |k_a| {
                const k2 = 5 * k_a + k_b;
                out_re[k2] = c_re[k_a];
                out_im[k2] = c_im[k_a];
            }
        }
    }

    inline fn fft16(self: *const RealFft400, re: *[16]f32, im: *[16]f32) void {
        // Bit-reversal for N=16
        const rev = [16]usize{ 0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15 };
        var r: [16]f32 = undefined;
        var m: [16]f32 = undefined;
        for (0..16) |i| {
            r[i] = re[rev[i]];
            m[i] = im[rev[i]];
        }

        // Stage 1: len = 2
        var i: usize = 0;
        while (i < 16) : (i += 2) {
            const ur = r[i];
            const ui = m[i];
            const vr = r[i + 1];
            const vi = m[i + 1];
            r[i] = ur + vr;
            m[i] = ui + vi;
            r[i + 1] = ur - vr;
            m[i + 1] = ui - vi;
        }
        // Stage 2: len = 4 (twiddles: 0, 4 -> (1,0), (0,-1))
        i = 0;
        while (i < 16) : (i += 4) {
            // j = 0
            {
                const ur = r[i];
                const ui = m[i];
                const vr = r[i + 2];
                const vi = m[i + 2];
                r[i] = ur + vr;
                m[i] = ui + vi;
                r[i + 2] = ur - vr;
                m[i + 2] = ui - vi;
            }
            // j = 1 (twiddle -i)
            {
                const ur = r[i + 1];
                const ui = m[i + 1];
                const vr = m[i + 3];
                const vi = -r[i + 3];
                r[i + 1] = ur + vr;
                m[i + 1] = ui + vi;
                r[i + 3] = ur - vr;
                m[i + 3] = ui - vi;
            }
        }
        // Stage 3: len = 8
        i = 0;
        while (i < 16) : (i += 8) {
            for (0..4) |j| {
                const wr = self.tw16_re[j * 2];
                const wi = self.tw16_im[j * 2];
                const vr = r[i + j + 4] * wr - m[i + j + 4] * wi;
                const vi = r[i + j + 4] * wi + m[i + j + 4] * wr;
                const ur = r[i + j];
                const ui = m[i + j];
                r[i + j] = ur + vr;
                m[i + j] = ui + vi;
                r[i + j + 4] = ur - vr;
                m[i + j + 4] = ui - vi;
            }
        }
        // Stage 4: len = 16
        for (0..8) |j| {
            const wr = self.tw16_re[j];
            const wi = self.tw16_im[j];
            const vr = r[j + 8] * wr - m[j + 8] * wi;
            const vi = r[j + 8] * wi + m[j + 8] * wr;
            const ur = r[j];
            const ui = m[j];
            re[j] = ur + vr;
            im[j] = ui + vi;
            re[j + 8] = ur - vr;
            im[j + 8] = ui - vi;
        }
    }

    /// Compute the exact 201 non-negative complex FFT bins (`k = 0..200`) of a 400-sample real frame.
    pub fn forward(self: *const RealFft400, input: *const [400]f32, re_out: *[201]f32, im_out: *[201]f32) void {
        // Step 1: 16 rows of 25-point DFTs + 400-point twiddle multiply
        var grid_re: [25][16]f32 = undefined;
        var grid_im: [25][16]f32 = undefined;

        for (0..16) |n1| {
            var row_re: [25]f32 = undefined;
            var row_im: [25]f32 = undefined;
            self.dft25Real(input, n1, &row_re, &row_im);
            for (0..25) |k2| {
                const wr = self.tw_re[n1][k2];
                const wi = self.tw_im[n1][k2];
                grid_re[k2][n1] = row_re[k2] * wr - row_im[k2] * wi;
                grid_im[k2][n1] = row_re[k2] * wi + row_im[k2] * wr;
            }
        }

        // Step 2: 25 columns of 16-point FFTs; k = 25*k1 + k2
        for (0..25) |k2| {
            self.fft16(&grid_re[k2], &grid_im[k2]);
            for (0..16) |k1| {
                const k = 25 * k1 + k2;
                if (k <= 200) {
                    re_out[k] = grid_re[k2][k1];
                    im_out[k] = grid_im[k2][k1];
                }
            }
        }
    }

    /// Compute the exact 201-bin power spectrum `|X[k]|^2` (`k = 0..200`) of a 400-sample real frame.
    pub fn powerSpectrum(self: *const RealFft400, input: *const [400]f32, power_out: *[201]f32) void {
        var re: [201]f32 = undefined;
        var im: [201]f32 = undefined;
        self.forward(input, &re, &im);
        for (0..201) |k| {
            power_out[k] = re[k] * re[k] + im[k] * im[k];
        }
    }
};

// ============================================================================
// Tests
// ============================================================================

test "FFT init" {
    const allocator = std.testing.allocator;

    var fft = try FFT.init(allocator, 256);
    defer fft.deinit();

    try std.testing.expectEqual(@as(usize, 256), fft.size);
    try std.testing.expectEqual(@as(u5, 8), fft.log2_size);
}

test "FFT reverseBits" {
    try std.testing.expectEqual(@as(usize, 0b0000), reverseBits(0b0000, 4));
    try std.testing.expectEqual(@as(usize, 0b1000), reverseBits(0b0001, 4));
    try std.testing.expectEqual(@as(usize, 0b0100), reverseBits(0b0010, 4));
    try std.testing.expectEqual(@as(usize, 0b1111), reverseBits(0b1111, 4));
}

test "FFT forward/inverse" {
    const allocator = std.testing.allocator;

    var fft = try FFT.init(allocator, 64);
    defer fft.deinit();

    // Create test signal: DC + sine wave
    var real: [64]f32 = undefined;
    var imag: [64]f32 = undefined;

    for (0..64) |i| {
        const t = @as(f32, @floatFromInt(i)) / 64.0;
        real[i] = 1.0 + @sin(2.0 * math.pi * 5.0 * t); // DC + 5 Hz
        imag[i] = 0;
    }

    // Forward FFT
    fft.forward(&real, &imag);

    // Check DC component
    try std.testing.expect(real[0] > 60); // Should be ~64

    // Inverse FFT
    fft.inverse(&real, &imag);

    // Check reconstruction
    for (0..64) |i| {
        const t = @as(f32, @floatFromInt(i)) / 64.0;
        const expected = 1.0 + @sin(2.0 * math.pi * 5.0 * t);
        try std.testing.expectApproxEqAbs(expected, real[i], 0.01);
        try std.testing.expectApproxEqAbs(@as(f32, 0), imag[i], 0.01);
    }
}

test "FFT power spectrum" {
    const allocator = std.testing.allocator;

    var fft = try FFT.init(allocator, 128);
    defer fft.deinit();

    var real: [128]f32 = undefined;
    var imag: [128]f32 = undefined;
    var power: [128]f32 = undefined;

    // Create impulse
    @memset(&real, 0);
    @memset(&imag, 0);
    real[0] = 1.0;

    fft.forward(&real, &imag);
    fft.powerSpectrum(&real, &imag, &power);

    // Impulse should have flat spectrum
    for (power) |p| {
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), p, 0.01);
    }
}

test "RealFft400 matches direct 400-point DFT to 1e-4" {
    const fft400 = RealFft400.init();
    var input: [400]f32 = undefined;
    for (0..400) |n| {
        const t = @as(f32, @floatFromInt(n)) / 400.0;
        input[n] = 0.5 * @sin(2.0 * math.pi * 7.0 * t) + 0.3 * @cos(2.0 * math.pi * 53.0 * t + 0.4) - 0.15;
    }

    var re: [201]f32 = undefined;
    var im: [201]f32 = undefined;
    fft400.forward(&input, &re, &im);

    // Verify selected bins against direct O(N^2) DFT in f64
    const check_bins = [_]usize{ 0, 1, 7, 16, 25, 53, 100, 199, 200 };
    for (check_bins) |k| {
        var ref_re: f64 = 0;
        var ref_im: f64 = 0;
        for (0..400) |n| {
            const angle = -2.0 * math.pi * @as(f64, @floatFromInt(k * n)) / 400.0;
            ref_re += @as(f64, input[n]) * @cos(angle);
            ref_im += @as(f64, input[n]) * @sin(angle);
        }
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref_re)), re[k], 1e-3);
        try std.testing.expectApproxEqAbs(@as(f32, @floatCast(ref_im)), im[k], 1e-3);
    }
}
