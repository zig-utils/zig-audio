// Home Audio Library - Full Vorbis I Decoder
// Complete Ogg/Vorbis I audio decoder implementation
// Based on Xiph.Org Vorbis I specification

const std = @import("std");
const math = std.math;
const Allocator = std.mem.Allocator;

const frame_mod = @import("../core/frame.zig");
const err_mod = @import("../core/error.zig");
const tables = @import("vorbis_tables.zig");

pub const AudioFrame = frame_mod.AudioFrame;
pub const AudioError = err_mod.AudioError;

// ============================================================================
// Constants
// ============================================================================

const MAX_CHANNELS = 255;
const MAX_CODEBOOKS = 256;
const MAX_FLOORS = 64;
const MAX_RESIDUES = 64;
const MAX_MAPPINGS = 64;
const MAX_MODES = 64;
const MAX_VQ_VALUES: usize = 4_000_000;
const VORBIS_SIGNATURE = "vorbis";
const OGG_MAGIC = "OggS";

// ============================================================================
// LSB-First Vorbis Bitstream Reader
// ============================================================================

pub const VorbisBitReader = struct {
    data: []const u8,
    byte_at: usize = 0,
    bit_at: u3 = 0,
    end_of_packet: bool = false,

    pub fn init(data: []const u8) VorbisBitReader {
        return .{ .data = data };
    }

    pub fn read(self: *VorbisBitReader, count: u6) u32 {
        var value: u32 = 0;
        var got: u6 = 0;
        while (got < count) {
            if (self.byte_at >= self.data.len) {
                self.end_of_packet = true;
                return value;
            }
            const available: u6 = 8 - @as(u6, self.bit_at);
            const take: u6 = @min(count - got, available);
            const mask: u8 = if (take == 8) 0xFF else (@as(u8, 1) << @as(u3, @intCast(take))) - 1;
            const bits: u32 = (self.data[self.byte_at] >> self.bit_at) & mask;
            value |= bits << @as(u5, @intCast(got));
            got += take;
            const next_bit: u6 = @as(u6, self.bit_at) + take;
            if (next_bit == 8) {
                self.bit_at = 0;
                self.byte_at += 1;
            } else {
                self.bit_at = @intCast(next_bit);
            }
        }
        return value;
    }

    pub inline fn readBit(self: *VorbisBitReader) u1 {
        if (self.byte_at >= self.data.len) {
            self.end_of_packet = true;
            return 0;
        }
        const b: u1 = @truncate(self.data[self.byte_at] >> self.bit_at);
        if (self.bit_at == 7) {
            self.bit_at = 0;
            self.byte_at += 1;
        } else {
            self.bit_at += 1;
        }
        return b;
    }

    pub fn readSigned32(self: *VorbisBitReader) i32 {
        return @bitCast(self.read(32));
    }

    pub fn requireWithin(self: *const VorbisBitReader) !void {
        if (self.end_of_packet) return AudioError.TruncatedData;
    }
};

fn unpackFloat32(bits: u32) f64 {
    const mantissa: f64 = @floatFromInt(bits & 0x1FFFFF);
    const sign = (bits & 0x80000000) != 0;
    const exponent: i32 = @as(i32, @intCast((bits & 0x7FE00000) >> 21)) - 788;
    const signed_m = if (sign) -mantissa else mantissa;
    return signed_m * math.pow(f64, 2.0, @as(f64, @floatFromInt(exponent)));
}

fn ilog(value: i64) u6 {
    if (value <= 0) return 0;
    var v: u64 = @intCast(value);
    var bits: u6 = 0;
    while (v > 0) {
        bits += 1;
        v >>= 1;
    }
    return bits;
}

fn powU64Le(base: u64, exp: u16, limit: u32) bool {
    var acc: u64 = 1;
    for (0..exp) |_| {
        const res = @mulWithOverflow(acc, base);
        if (res[1] != 0 or res[0] > limit) return false;
        acc = res[0];
    }
    return true;
}

fn lookup1Values(entries: u32, dimensions: u16) u32 {
    if (entries == 0 or dimensions == 0) return 0;
    const f_entries: f64 = @floatFromInt(entries);
    const f_dim: f64 = @floatFromInt(dimensions);
    var r: u64 = @intFromFloat(@floor(math.pow(f64, f_entries, 1.0 / f_dim)));
    while (powU64Le(r + 1, dimensions, entries)) {
        r += 1;
    }
    while (r > 0 and !powU64Le(r, dimensions, entries)) {
        r -= 1;
    }
    return @intCast(r);
}

// ============================================================================
// Identification & Comment Headers
// ============================================================================

pub const VorbisIdentification = struct {
    channels: u8,
    sample_rate: u32,
    bitrate_max: i32,
    bitrate_nominal: i32,
    bitrate_min: i32,
    blocksize_0: u16,
    blocksize_1: u16,
};

pub fn isVorbisIdentification(packet: []const u8) bool {
    return packet.len >= 7 and packet[0] == 1 and std.mem.eql(u8, packet[1..7], VORBIS_SIGNATURE);
}

fn headerReader(packet: []const u8, packet_type: u8) !VorbisBitReader {
    if (packet.len < 7 or packet[0] != packet_type or !std.mem.eql(u8, packet[1..7], VORBIS_SIGNATURE)) {
        return AudioError.InvalidHeader;
    }
    return VorbisBitReader.init(packet[7..]);
}

pub fn parseIdentification(packet: []const u8) !VorbisIdentification {
    var reader = try headerReader(packet, 1);
    const version = reader.read(32);
    if (version != 0) return AudioError.UnsupportedFormat;

    const channels: u8 = @intCast(reader.read(8));
    const sample_rate = reader.read(32);
    const bitrate_max = reader.readSigned32();
    const bitrate_nominal = reader.readSigned32();
    const bitrate_min = reader.readSigned32();
    const bs0_exp = reader.read(4);
    const bs1_exp = reader.read(4);
    const framing = reader.readBit();
    try reader.requireWithin();

    if (channels == 0 or sample_rate == 0) return AudioError.InvalidHeader;
    if (bs0_exp < 6 or bs0_exp > 13 or bs1_exp < 6 or bs1_exp > 13 or bs0_exp > bs1_exp) {
        return AudioError.InvalidHeader;
    }
    if (framing != 1) return AudioError.InvalidHeader;

    return VorbisIdentification{
        .channels = channels,
        .sample_rate = sample_rate,
        .bitrate_max = bitrate_max,
        .bitrate_nominal = bitrate_nominal,
        .bitrate_min = bitrate_min,
        .blocksize_0 = @as(u16, 1) << @as(u4, @intCast(bs0_exp)),
        .blocksize_1 = @as(u16, 1) << @as(u4, @intCast(bs1_exp)),
    };
}

fn validateCommentHeader(packet: []const u8) !void {
    if (packet.len < 7 or packet[0] != 3 or !std.mem.eql(u8, packet[1..7], VORBIS_SIGNATURE)) {
        return AudioError.InvalidHeader;
    }
}

// ============================================================================
// Codebook
// ============================================================================

const Codebook = struct {
    allocator: Allocator,
    dimensions: u16,
    entries: u32,
    lookup_type: u8,
    tree: []i32,
    vectors: ?[]f32,

    pub fn deinit(self: *Codebook) void {
        if (self.tree.len > 0) self.allocator.free(self.tree);
        if (self.vectors) |v| {
            if (v.len > 0) self.allocator.free(v);
        }
    }
};

fn assignCodeword(
    nodes: *std.ArrayList(i32),
    allocator: Allocator,
    entry: usize,
    codeword: u32,
    length: u8,
) !void {
    var node: usize = 0;
    var bit_idx: usize = length;
    while (bit_idx > 0) {
        bit_idx -= 1;
        const bit: usize = @intCast((codeword >> @as(u5, @intCast(bit_idx))) & 1);
        const slot = 2 * node + bit;
        if (bit_idx == 0) {
            if (nodes.items[slot] != 0) return AudioError.InvalidBitstream;
            nodes.items[slot] = -(@as(i32, @intCast(entry)) + 1);
            return;
        }
        var child = nodes.items[slot];
        if (child == 0) {
            child = @intCast(nodes.items.len / 2);
            try nodes.append(allocator, 0);
            try nodes.append(allocator, 0);
            nodes.items[slot] = child;
        } else if (child < 0) {
            return AudioError.InvalidBitstream;
        }
        node = @intCast(child);
    }
}

/// Vorbis I codeword assignment: entries take the lowest free node at their depth in entry order.
fn buildCodebookTree(allocator: Allocator, lengths: []const u8) ![]i32 {
    var nodes: std.ArrayList(i32) = .empty;
    errdefer nodes.deinit(allocator);
    try nodes.append(allocator, 0);
    try nodes.append(allocator, 0);

    var first_opt: ?usize = null;
    for (lengths, 0..) |len, entry| {
        if (len > 0) {
            first_opt = entry;
            break;
        }
    }
    const first = first_opt orelse return try nodes.toOwnedSlice(allocator);
    const first_len = lengths[first];
    if (first_len > 32) return AudioError.InvalidBitstream;

    try assignCodeword(&nodes, allocator, first, 0, first_len);

    var available: [33]u32 = @splat(0);
    for (1..@as(usize, first_len) + 1) |depth| {
        available[depth] = @as(u32, 1) << @as(u5, @intCast(32 - depth));
    }

    for (first + 1..lengths.len) |entry| {
        const length = lengths[entry];
        if (length == 0) continue;
        if (length > 32) return AudioError.InvalidBitstream;

        var depth: usize = length;
        while (depth > 0 and available[depth] == 0) {
            depth -= 1;
        }
        if (depth == 0) return AudioError.InvalidBitstream;

        const free = available[depth];
        available[depth] = 0;

        const codeword: u32 = free >> @as(u5, @intCast(32 - @as(usize, length)));
        try assignCodeword(&nodes, allocator, entry, codeword, length);

        var y: usize = length;
        while (y > depth) : (y -= 1) {
            available[y] = free + (@as(u32, 1) << @as(u5, @intCast(32 - y)));
        }
    }

    return try nodes.toOwnedSlice(allocator);
}

fn readEntry(reader: *VorbisBitReader, tree: []const i32) i32 {
    if (tree.len < 2) return -1;
    var node: usize = 0;
    while (true) {
        const bit: usize = reader.readBit();
        const slot = 2 * node + bit;
        if (slot >= tree.len) return -1;
        const val = tree[slot];
        if (val < 0) return -val - 1;
        if (val == 0 or reader.end_of_packet) return -1;
        node = @intCast(val);
    }
}

fn readCodebook(allocator: Allocator, reader: *VorbisBitReader) !Codebook {
    if (reader.read(24) != 0x564342) return AudioError.InvalidHeader;

    const dimensions: u16 = @intCast(reader.read(16));
    const entries: u32 = reader.read(24);
    if (dimensions == 0 or entries == 0) return AudioError.InvalidHeader;
    if (entries > MAX_VQ_VALUES) return AudioError.InvalidHeader;

    const lengths = try allocator.alloc(u8, entries);
    defer allocator.free(lengths);
    @memset(lengths, 0);

    if (reader.readBit() == 1) {
        // Ordered lengths
        var current: u32 = reader.read(5) + 1;
        var entry: usize = 0;
        while (entry < entries) {
            if (current > 32) return AudioError.InvalidHeader;
            const bits = ilog(@as(i64, entries) - @as(i64, @intCast(entry)));
            const number: usize = @intCast(reader.read(bits));
            if (entry + number > entries) return AudioError.InvalidHeader;
            if (number > 0) {
                @memset(lengths[entry .. entry + number], @intCast(current));
            }
            entry += number;
            current += 1;
            if (reader.end_of_packet) break;
        }
    } else {
        const sparse = reader.readBit() == 1;
        for (0..entries) |entry| {
            if (sparse and reader.readBit() == 0) {
                lengths[entry] = 0;
            } else {
                lengths[entry] = @intCast(reader.read(5) + 1);
            }
        }
    }
    try reader.requireWithin();

    const lookup_type: u8 = @intCast(reader.read(4));
    if (lookup_type > 2) return AudioError.InvalidHeader;

    var vectors: ?[]f32 = null;
    errdefer if (vectors) |v| allocator.free(v);

    if (lookup_type != 0) {
        const minimum = unpackFloat32(reader.read(32));
        const delta = unpackFloat32(reader.read(32));
        const value_bits: u6 = @intCast(reader.read(4) + 1);
        const sequence_p = reader.readBit() == 1;

        const total_vec_mul = @mulWithOverflow(@as(usize, entries), @as(usize, dimensions));
        if (total_vec_mul[1] != 0 or total_vec_mul[0] > MAX_VQ_VALUES) {
            return AudioError.InvalidHeader;
        }
        const total_vec = total_vec_mul[0];

        const count: usize = if (lookup_type == 1)
            @intCast(lookup1Values(entries, dimensions))
        else
            total_vec;
        if (count > MAX_VQ_VALUES) return AudioError.InvalidHeader;

        const multiplicands = try allocator.alloc(f64, count);
        defer allocator.free(multiplicands);
        for (0..count) |i| {
            multiplicands[i] = @floatFromInt(reader.read(value_bits));
        }
        try reader.requireWithin();

        const vec_buf = try allocator.alloc(f32, total_vec);
        vectors = vec_buf;

        if (lookup_type == 1) {
            if (count == 0) {
                @memset(vec_buf, 0.0);
            } else {
                for (0..entries) |entry| {
                    var last: f64 = 0.0;
                    var divisor: usize = 1;
                    for (0..dimensions) |j| {
                        const offset = (entry / divisor) % count;
                        const val = multiplicands[offset] * delta + minimum + last;
                        vec_buf[entry * dimensions + j] = @floatCast(val);
                        if (sequence_p) last = val;
                        const mul_res = @mulWithOverflow(divisor, count);
                        divisor = if (mul_res[1] != 0) entries + 1 else mul_res[0];
                    }
                }
            }
        } else {
            for (0..entries) |entry| {
                var last: f64 = 0.0;
                for (0..dimensions) |j| {
                    const idx = entry * dimensions + j;
                    const val = multiplicands[idx] * delta + minimum + last;
                    vec_buf[idx] = @floatCast(val);
                    if (sequence_p) last = val;
                }
            }
        }
    }

    const tree = try buildCodebookTree(allocator, lengths);

    return Codebook{
        .allocator = allocator,
        .dimensions = dimensions,
        .entries = entries,
        .lookup_type = lookup_type,
        .tree = tree,
        .vectors = vectors,
    };
}

// ============================================================================
// Floor (Type 0 & Type 1)
// ============================================================================

const FloorType = enum(u8) {
    floor0 = 0,
    floor1 = 1,
};

const Floor0 = struct {
    order: u8,
    rate: u16,
    bark_map_size: u16,
    amplitude_bits: u6,
    amplitude_offset: u8,
    number_of_books: u8,
    book_list: []u8,

    pub fn deinit(self: *Floor0, allocator: Allocator) void {
        if (self.book_list.len > 0) allocator.free(self.book_list);
    }
};

const Floor1 = struct {
    partition_classes: []u8,
    class_dimensions: []u8,
    class_subclasses: []u8,
    class_masterbooks: []i32,
    subclass_books: [][]i32,
    multiplier: u8,
    rangebits: u4,
    x_list: []i32,
    sorted_order: []usize,
    low_neighbour: []usize,
    high_neighbour: []usize,

    pub fn deinit(self: *Floor1, allocator: Allocator) void {
        if (self.partition_classes.len > 0) allocator.free(self.partition_classes);
        if (self.class_dimensions.len > 0) allocator.free(self.class_dimensions);
        if (self.class_subclasses.len > 0) allocator.free(self.class_subclasses);
        if (self.class_masterbooks.len > 0) allocator.free(self.class_masterbooks);
        for (self.subclass_books) |book| {
            if (book.len > 0) allocator.free(book);
        }
        if (self.subclass_books.len > 0) allocator.free(self.subclass_books);
        if (self.x_list.len > 0) allocator.free(self.x_list);
        if (self.sorted_order.len > 0) allocator.free(self.sorted_order);
        if (self.low_neighbour.len > 0) allocator.free(self.low_neighbour);
        if (self.high_neighbour.len > 0) allocator.free(self.high_neighbour);
    }
};

const Floor = union(FloorType) {
    floor0: Floor0,
    floor1: Floor1,

    pub fn deinit(self: *Floor, allocator: Allocator) void {
        switch (self.*) {
            .floor0 => |*f| f.deinit(allocator),
            .floor1 => |*f| f.deinit(allocator),
        }
    }
};

fn readFloor(allocator: Allocator, reader: *VorbisBitReader, codebook_count: usize) !Floor {
    const floor_type = reader.read(16);
    if (floor_type == 0) {
        return .{ .floor0 = try readFloor0(allocator, reader, codebook_count) };
    } else if (floor_type == 1) {
        return .{ .floor1 = try readFloor1(allocator, reader, codebook_count) };
    }
    return AudioError.InvalidHeader;
}

fn readFloor0(allocator: Allocator, reader: *VorbisBitReader, codebook_count: usize) !Floor0 {
    const order: u8 = @intCast(reader.read(8));
    const rate: u16 = @intCast(reader.read(16));
    const bark_map_size: u16 = @intCast(reader.read(16));
    const amplitude_bits: u6 = @intCast(reader.read(6));
    const amplitude_offset: u8 = @intCast(reader.read(8));
    const number_of_books: u8 = @intCast(reader.read(4) + 1);

    const book_list = try allocator.alloc(u8, number_of_books);
    errdefer allocator.free(book_list);

    for (0..number_of_books) |i| {
        const b = reader.read(8);
        if (b >= codebook_count) return AudioError.InvalidHeader;
        book_list[i] = @intCast(b);
    }
    try reader.requireWithin();

    if (order == 0 or rate == 0 or bark_map_size == 0 or amplitude_bits > 32) return AudioError.InvalidHeader;

    return Floor0{
        .order = order,
        .rate = rate,
        .bark_map_size = bark_map_size,
        .amplitude_bits = amplitude_bits,
        .amplitude_offset = amplitude_offset,
        .number_of_books = number_of_books,
        .book_list = book_list,
    };
}

fn readFloor1(allocator: Allocator, reader: *VorbisBitReader, codebook_count: usize) !Floor1 {
    const partitions: usize = @intCast(reader.read(5));
    const partition_classes = try allocator.alloc(u8, partitions);
    errdefer allocator.free(partition_classes);

    var max_class: i32 = -1;
    for (0..partitions) |i| {
        const cls: u8 = @intCast(reader.read(4));
        partition_classes[i] = cls;
        if (@as(i32, cls) > max_class) max_class = cls;
    }

    const num_classes: usize = if (max_class >= 0) @intCast(max_class + 1) else 0;
    const class_dimensions = try allocator.alloc(u8, num_classes);
    errdefer allocator.free(class_dimensions);
    const class_subclasses = try allocator.alloc(u8, num_classes);
    errdefer allocator.free(class_subclasses);
    const class_masterbooks = try allocator.alloc(i32, num_classes);
    errdefer allocator.free(class_masterbooks);
    @memset(class_masterbooks, -1);

    const subclass_books = try allocator.alloc([]i32, num_classes);
    var initialized_subclasses: usize = 0;
    errdefer {
        for (0..initialized_subclasses) |k| allocator.free(subclass_books[k]);
        allocator.free(subclass_books);
    }

    for (0..num_classes) |c| {
        class_dimensions[c] = @intCast(reader.read(3) + 1);
        class_subclasses[c] = @intCast(reader.read(2));
        if (class_subclasses[c] > 0) {
            const mb = reader.read(8);
            if (mb >= codebook_count) return AudioError.InvalidHeader;
            class_masterbooks[c] = @intCast(mb);
        }
        const sub_len: usize = @as(usize, 1) << @as(u2, @intCast(class_subclasses[c]));
        const books = try allocator.alloc(i32, sub_len);
        subclass_books[c] = books;
        initialized_subclasses = c + 1;
        for (0..sub_len) |j| {
            const raw: i32 = @as(i32, @intCast(reader.read(8))) - 1;
            if (raw >= 0 and @as(usize, @intCast(raw)) >= codebook_count) {
                return AudioError.InvalidHeader;
            }
            books[j] = raw;
        }
    }

    const multiplier: u8 = @intCast(reader.read(2) + 1);
    const rangebits: u4 = @intCast(reader.read(4));

    var values_count: usize = 2;
    for (0..partitions) |i| {
        values_count += class_dimensions[partition_classes[i]];
    }
    if (values_count > 65) return AudioError.InvalidHeader;

    const x_list = try allocator.alloc(i32, values_count);
    errdefer allocator.free(x_list);
    x_list[0] = 0;
    x_list[1] = @as(i32, 1) << rangebits;

    var x_idx: usize = 2;
    for (0..partitions) |i| {
        for (0..class_dimensions[partition_classes[i]]) |_| {
            x_list[x_idx] = @intCast(reader.read(rangebits));
            x_idx += 1;
        }
    }
    try reader.requireWithin();

    // Sort indices by x_list ascending (insertion sort, <= 65 items).
    const sorted_order = try allocator.alloc(usize, values_count);
    errdefer allocator.free(sorted_order);
    for (0..values_count) |i| sorted_order[i] = i;
    for (1..values_count) |i| {
        const key = sorted_order[i];
        var j = i;
        while (j > 0 and x_list[sorted_order[j - 1]] > x_list[key]) : (j -= 1) {
            sorted_order[j] = sorted_order[j - 1];
        }
        sorted_order[j] = key;
    }
    for (1..values_count) |i| {
        if (x_list[sorted_order[i]] == x_list[sorted_order[i - 1]]) {
            return AudioError.InvalidHeader;
        }
    }

    // Precompute low/high neighbours among earlier points.
    const low_neighbour = try allocator.alloc(usize, values_count);
    errdefer allocator.free(low_neighbour);
    const high_neighbour = try allocator.alloc(usize, values_count);
    errdefer allocator.free(high_neighbour);
    @memset(low_neighbour, 0);
    @memset(high_neighbour, 0);

    for (2..values_count) |i| {
        var low_idx: usize = 0;
        var high_idx: usize = 1;
        for (0..i) |j| {
            if (x_list[j] < x_list[i] and x_list[j] > x_list[low_idx]) low_idx = j;
            if (x_list[j] > x_list[i] and x_list[j] < x_list[high_idx]) high_idx = j;
        }
        low_neighbour[i] = low_idx;
        high_neighbour[i] = high_idx;
    }

    return Floor1{
        .partition_classes = partition_classes,
        .class_dimensions = class_dimensions,
        .class_subclasses = class_subclasses,
        .class_masterbooks = class_masterbooks,
        .subclass_books = subclass_books,
        .multiplier = multiplier,
        .rangebits = rangebits,
        .x_list = x_list,
        .sorted_order = sorted_order,
        .low_neighbour = low_neighbour,
        .high_neighbour = high_neighbour,
    };
}

fn bark(x: f64) f64 {
    return 13.1 * math.atan2(0.00074 * x, @as(f64, 1.0)) +
        2.24 * math.atan2(0.0000000185 * x * x, @as(f64, 1.0)) +
        0.0001 * x;
}

fn decodeFloor0(
    reader: *VorbisBitReader,
    floor: *const Floor0,
    half: usize,
    codebooks: []const Codebook,
    curve: []f32,
) bool {
    const amplitude = reader.read(floor.amplitude_bits);
    if (amplitude == 0 or reader.end_of_packet) return false;

    const booknumber = reader.read(ilog(@as(i64, floor.number_of_books)));
    if (booknumber >= floor.number_of_books or reader.end_of_packet) return false;

    const book = &codebooks[floor.book_list[booknumber]];
    const vq = book.vectors orelse return false;

    var lsp: [256]f64 = undefined;
    const order: usize = floor.order;
    var last: f64 = 0.0;
    var idx: usize = 0;
    while (idx < order) {
        const entry = readEntry(reader, book.tree);
        if (entry < 0) return false;
        const base: usize = @as(usize, @intCast(entry)) * book.dimensions;
        for (0..book.dimensions) |j| {
            if (idx >= order) break;
            lsp[idx] = @as(f64, vq[base + j]) + last;
            idx += 1;
        }
        last = lsp[idx - 1];
    }
    if (reader.end_of_packet) return false;

    const rate_f: f64 = @floatFromInt(floor.rate);
    const map_size_f: f64 = @floatFromInt(floor.bark_map_size);
    const bark_denom = bark(0.5 * rate_f);
    const map_scale = if (bark_denom != 0.0) map_size_f / bark_denom else 0.0;
    const amp_denom: f64 = @floatFromInt((@as(u64, 1) << @as(u6, floor.amplitude_bits)) - 1);
    const amp_f: f64 = @floatFromInt(amplitude);
    const offset_f: f64 = @floatFromInt(floor.amplitude_offset);
    const half_f: f64 = @floatFromInt(half);

    // Precompute cos(lsp[k])
    var cos_lsp: [256]f64 = undefined;
    for (0..order) |k| cos_lsp[k] = @cos(lsp[k]);

    var i: usize = 0;
    while (i < half) {
        const raw_map = @floor(bark(rate_f * @as(f64, @floatFromInt(i)) / (2.0 * half_f)) * map_scale);
        const clamped_map: i32 = @min(@max(@as(i32, @intFromFloat(raw_map)), 0), @as(i32, floor.bark_map_size) - 1);
        const omega = math.pi * @as(f64, @floatFromInt(clamped_map)) / map_size_f;
        const cos_omega = @cos(omega);

        var p: f64 = 0.0;
        var q: f64 = 0.0;
        if ((order & 1) == 1) {
            p = 1.0 - cos_omega * cos_omega;
            q = 0.25;
            var j: usize = 0;
            while (2 * j + 1 < order) : (j += 1) {
                const d = cos_lsp[2 * j + 1] - cos_omega;
                p *= 4.0 * d * d;
            }
            j = 0;
            while (2 * j < order) : (j += 1) {
                const d = cos_lsp[2 * j] - cos_omega;
                q *= 4.0 * d * d;
            }
        } else {
            p = (1.0 - cos_omega) * 0.5;
            q = (1.0 + cos_omega) * 0.5;
            var j: usize = 0;
            while (2 * j + 1 < order) : (j += 1) {
                const dp = cos_lsp[2 * j + 1] - cos_omega;
                const dq = cos_lsp[2 * j] - cos_omega;
                p *= 4.0 * dp * dp;
                q *= 4.0 * dq * dq;
            }
        }

        const denom = amp_denom * @sqrt(p + q);
        const linear_val: f32 = if (denom > 0.0)
            @floatCast(@exp(0.11512925 * (amp_f * offset_f / denom - offset_f)))
        else
            0.0;

        curve[i] = linear_val;
        i += 1;
        while (i < half) {
            const next_raw = @floor(bark(rate_f * @as(f64, @floatFromInt(i)) / (2.0 * half_f)) * map_scale);
            const next_map: i32 = @min(@max(@as(i32, @intFromFloat(next_raw)), 0), @as(i32, floor.bark_map_size) - 1);
            if (next_map != clamped_map) break;
            curve[i] = linear_val;
            i += 1;
        }
    }

    return true;
}

fn clampAmplitude(value: i32) usize {
    if (value < 0) return 0;
    if (value > 255) return 255;
    return @intCast(value);
}

fn renderPoint(x0: i32, y0: i32, x1: i32, y1: i32, x: i32) i32 {
    const dy: i64 = @as(i64, y1) - @as(i64, y0);
    const adx: i64 = @as(i64, x1) - @as(i64, x0);
    const ady: i64 = @intCast(@abs(dy));
    const offset: i32 = @intCast(@divTrunc(ady * (@as(i64, x) - @as(i64, x0)), adx));
    return if (dy < 0) y0 - offset else y0 + offset;
}

fn renderLine(x0: i32, y0: i32, x1: i32, y1: i32, curve: []f32) void {
    const dy = y1 - y0;
    const adx = x1 - x0;
    if (adx <= 0) return;

    const half: i32 = @intCast(curve.len);
    var ady: i32 = @intCast(@abs(dy));
    const base = @divTrunc(dy, adx);
    const sy = if (dy < 0) base - 1 else base + 1;
    const abs_base: i32 = @intCast(@abs(base));
    ady -= abs_base * adx;

    var y = y0;
    var err_acc: i32 = 0;
    if (x0 >= 0 and x0 < half) {
        curve[@intCast(x0)] = tables.FLOOR1_INVERSE_DB[clampAmplitude(y)];
    }

    var x = x0 + 1;
    while (x < x1 and x < half) : (x += 1) {
        err_acc += ady;
        if (err_acc >= adx) {
            err_acc -= adx;
            y += sy;
        } else {
            y += base;
        }
        if (x >= 0) {
            curve[@intCast(x)] = tables.FLOOR1_INVERSE_DB[clampAmplitude(y)];
        }
    }
}

fn decodeFloor1(
    reader: *VorbisBitReader,
    floor: *const Floor1,
    half: usize,
    codebooks: []const Codebook,
    curve: []f32,
) !bool {
    if (reader.readBit() == 0) return false;

    const range = tables.FLOOR1_RANGES[floor.multiplier - 1];
    const values = floor.x_list.len;
    var y: [65]i32 = @splat(0);
    const range_bits = ilog(@as(i64, range) - 1);
    y[0] = @intCast(reader.read(range_bits));
    y[1] = @intCast(reader.read(range_bits));

    var offset: usize = 2;
    for (floor.partition_classes) |cls| {
        const dimensions: usize = floor.class_dimensions[cls];
        const bits: u5 = @intCast(floor.class_subclasses[cls]);
        const mask: u32 = (@as(u32, 1) << bits) - 1;
        var class_val: u32 = 0;
        if (bits > 0) {
            const mb_idx = floor.class_masterbooks[cls];
            if (mb_idx < 0 or @as(usize, @intCast(mb_idx)) >= codebooks.len) {
                return AudioError.InvalidBitstream;
            }
            const entry = readEntry(reader, codebooks[@intCast(mb_idx)].tree);
            if (entry < 0) return false;
            class_val = @intCast(entry);
        }
        for (0..dimensions) |j| {
            const book_idx = floor.subclass_books[cls][@intCast(class_val & mask)];
            class_val >>= bits;
            if (book_idx >= 0) {
                const sub_book = &codebooks[@intCast(book_idx)];
                const entry = readEntry(reader, sub_book.tree);
                y[offset + j] = if (entry < 0) 0 else entry;
            } else {
                y[offset + j] = 0;
            }
        }
        offset += dimensions;
    }
    if (reader.end_of_packet) return false;

    var final_y: [65]i32 = @splat(0);
    var used: [65]bool = @splat(false);
    used[0] = true;
    used[1] = true;
    final_y[0] = y[0];
    final_y[1] = y[1];

    for (2..values) |i| {
        const low = floor.low_neighbour[i];
        const high = floor.high_neighbour[i];
        const predicted = renderPoint(
            floor.x_list[low],
            final_y[low],
            floor.x_list[high],
            final_y[high],
            floor.x_list[i],
        );
        const high_room = range - predicted;
        const low_room = predicted;
        const room = @min(high_room, low_room) * 2;
        const val = y[i];
        if (val != 0) {
            used[low] = true;
            used[high] = true;
            used[i] = true;
            if (val >= room) {
                final_y[i] = if (high_room > low_room)
                    val - low_room + predicted
                else
                    predicted - val + high_room - 1;
            } else {
                final_y[i] = if ((val & 1) != 0)
                    predicted - @divTrunc(val + 1, 2)
                else
                    predicted + @divTrunc(val, 2);
            }
        } else {
            used[i] = false;
            final_y[i] = predicted;
        }
    }

    const mult: i32 = floor.multiplier;
    var last_x: i32 = 0;
    var last_y: i32 = final_y[0] * mult;
    const half_i32: i32 = @intCast(half);

    for (1..values) |i| {
        const point = floor.sorted_order[i];
        if (!used[point]) continue;
        const high_x = floor.x_list[point];
        const high_y = final_y[point] * mult;
        if (last_x < half_i32) {
            renderLine(last_x, last_y, high_x, high_y, curve[0..half]);
        }
        last_x = high_x;
        last_y = high_y;
        if (last_x >= half_i32) break;
    }

    if (last_x < half_i32) {
        const level = tables.FLOOR1_INVERSE_DB[clampAmplitude(last_y)];
        const start_x: usize = if (last_x < 0) 0 else @intCast(last_x);
        @memset(curve[start_x..half], level);
    }

    return true;
}

// ============================================================================
// Residue
// ============================================================================

const ResidueType = enum(u8) {
    residue0 = 0,
    residue1 = 1,
    residue2 = 2,
};

const Residue = struct {
    residue_type: ResidueType,
    begin: u32,
    end: u32,
    partition_size: u32,
    classifications: u8,
    classbook: u8,
    books: [][8]i32,

    pub fn deinit(self: *Residue, allocator: Allocator) void {
        if (self.books.len > 0) allocator.free(self.books);
    }
};

fn readResidue(allocator: Allocator, reader: *VorbisBitReader, codebook_count: usize) !Residue {
    const rtype = reader.read(16);
    if (rtype > 2) return AudioError.InvalidHeader;

    const begin = reader.read(24);
    const end = reader.read(24);
    const partition_size = reader.read(24) + 1;
    const classifications: u8 = @intCast(reader.read(6) + 1);
    const classbook: u8 = @intCast(reader.read(8));

    var cascade: [64]u8 = @splat(0);
    for (0..classifications) |i| {
        const low: u8 = @intCast(reader.read(3));
        const high: u8 = if (reader.readBit() == 1) @intCast(reader.read(5)) else 0;
        cascade[i] = high * 8 + low;
    }

    const books = try allocator.alloc([8]i32, classifications);
    errdefer allocator.free(books);
    for (0..classifications) |i| {
        books[i] = @splat(-1);
        for (0..8) |j| {
            if ((cascade[i] & (@as(u8, 1) << @as(u3, @intCast(j)))) != 0) {
                const b = reader.read(8);
                if (b >= codebook_count) return AudioError.InvalidHeader;
                books[i][j] = @intCast(b);
            }
        }
    }
    try reader.requireWithin();

    if (classbook >= codebook_count) return AudioError.InvalidHeader;
    if (end < begin) return AudioError.InvalidHeader;

    return Residue{
        .residue_type = @fromBackingInt(@as(u8, @intCast(rtype))),
        .begin = begin,
        .end = end,
        .partition_size = partition_size,
        .classifications = classifications,
        .classbook = classbook,
        .books = books,
    };
}

// ============================================================================
// Mapping & Mode
// ============================================================================

const Mapping = struct {
    coupling_steps: u16,
    magnitude: []u8,
    angle: []u8,
    mux: []u8,
    submaps: u8,
    submap_floor: []u8,
    submap_residue: []u8,

    pub fn deinit(self: *Mapping, allocator: Allocator) void {
        if (self.magnitude.len > 0) allocator.free(self.magnitude);
        if (self.angle.len > 0) allocator.free(self.angle);
        if (self.mux.len > 0) allocator.free(self.mux);
        if (self.submap_floor.len > 0) allocator.free(self.submap_floor);
        if (self.submap_residue.len > 0) allocator.free(self.submap_residue);
    }
};

fn readMapping(
    allocator: Allocator,
    reader: *VorbisBitReader,
    channels: u8,
    floor_count: usize,
    residue_count: usize,
) !Mapping {
    if (reader.read(16) != 0) return AudioError.InvalidHeader;

    const submaps: u8 = if (reader.readBit() == 1) @intCast(reader.read(4) + 1) else 1;
    const coupling_steps: u16 = if (reader.readBit() == 1) @intCast(reader.read(8) + 1) else 0;

    const magnitude = try allocator.alloc(u8, coupling_steps);
    errdefer allocator.free(magnitude);
    const angle = try allocator.alloc(u8, coupling_steps);
    errdefer allocator.free(angle);

    const ch_bits = ilog(@as(i64, channels) - 1);
    for (0..coupling_steps) |i| {
        const mag = reader.read(ch_bits);
        const ang = reader.read(ch_bits);
        if (mag == ang or mag >= channels or ang >= channels) return AudioError.InvalidHeader;
        magnitude[i] = @intCast(mag);
        angle[i] = @intCast(ang);
    }

    if (reader.read(2) != 0) return AudioError.InvalidHeader;

    const mux = try allocator.alloc(u8, channels);
    errdefer allocator.free(mux);
    @memset(mux, 0);
    if (submaps > 1) {
        for (0..channels) |ch| {
            const m = reader.read(4);
            if (m >= submaps) return AudioError.InvalidHeader;
            mux[ch] = @intCast(m);
        }
    }

    const submap_floor = try allocator.alloc(u8, submaps);
    errdefer allocator.free(submap_floor);
    const submap_residue = try allocator.alloc(u8, submaps);
    errdefer allocator.free(submap_residue);

    for (0..submaps) |s| {
        _ = reader.read(8); // time configuration (unused)
        const fl = reader.read(8);
        const res = reader.read(8);
        if (fl >= floor_count or res >= residue_count) return AudioError.InvalidHeader;
        submap_floor[s] = @intCast(fl);
        submap_residue[s] = @intCast(res);
    }
    try reader.requireWithin();

    return Mapping{
        .coupling_steps = coupling_steps,
        .magnitude = magnitude,
        .angle = angle,
        .mux = mux,
        .submaps = submaps,
        .submap_floor = submap_floor,
        .submap_residue = submap_residue,
    };
}

const Mode = struct {
    blockflag: bool,
    windowtype: u16,
    transformtype: u16,
    mapping: u8,
};

// ============================================================================
// Vorbis Setup
// ============================================================================

const VorbisSetup = struct {
    allocator: Allocator,

    channels: u8,
    sample_rate: u32,
    blocksize: [2]u16,

    codebook_count: u16,
    codebooks: []Codebook,

    floor_count: u8,
    floors: []Floor,

    residue_count: u8,
    residues: []Residue,

    mapping_count: u8,
    mappings: []Mapping,

    mode_count: u8,
    modes: []Mode,

    pub fn deinit(self: *VorbisSetup) void {
        for (self.codebooks) |*cb| cb.deinit();
        if (self.codebooks.len > 0) self.allocator.free(self.codebooks);

        for (self.floors) |*fl| fl.deinit(self.allocator);
        if (self.floors.len > 0) self.allocator.free(self.floors);

        for (self.residues) |*res| res.deinit(self.allocator);
        if (self.residues.len > 0) self.allocator.free(self.residues);

        for (self.mappings) |*m| m.deinit(self.allocator);
        if (self.mappings.len > 0) self.allocator.free(self.mappings);

        if (self.modes.len > 0) self.allocator.free(self.modes);
    }
};

fn parseSetup(allocator: Allocator, packet: []const u8, id: VorbisIdentification) !VorbisSetup {
    var reader = try headerReader(packet, 5);

    const codebook_count: usize = @intCast(reader.read(8) + 1);
    const codebooks = try allocator.alloc(Codebook, codebook_count);
    var cb_init: usize = 0;
    errdefer {
        for (0..cb_init) |i| codebooks[i].deinit();
        allocator.free(codebooks);
    }
    for (0..codebook_count) |i| {
        codebooks[i] = try readCodebook(allocator, &reader);
        cb_init = i + 1;
    }

    // Time domain transforms (placeholder, must be 0)
    const time_count: usize = @intCast(reader.read(6) + 1);
    for (0..time_count) |_| {
        if (reader.read(16) != 0) return AudioError.InvalidHeader;
    }

    const floor_count: usize = @intCast(reader.read(6) + 1);
    const floors = try allocator.alloc(Floor, floor_count);
    var fl_init: usize = 0;
    errdefer {
        for (0..fl_init) |i| floors[i].deinit(allocator);
        allocator.free(floors);
    }
    for (0..floor_count) |i| {
        floors[i] = try readFloor(allocator, &reader, codebook_count);
        fl_init = i + 1;
    }

    const residue_count: usize = @intCast(reader.read(6) + 1);
    const residues = try allocator.alloc(Residue, residue_count);
    var res_init: usize = 0;
    errdefer {
        for (0..res_init) |i| residues[i].deinit(allocator);
        allocator.free(residues);
    }
    for (0..residue_count) |i| {
        residues[i] = try readResidue(allocator, &reader, codebook_count);
        res_init = i + 1;
    }

    const mapping_count: usize = @intCast(reader.read(6) + 1);
    const mappings = try allocator.alloc(Mapping, mapping_count);
    var map_init: usize = 0;
    errdefer {
        for (0..map_init) |i| mappings[i].deinit(allocator);
        allocator.free(mappings);
    }
    for (0..mapping_count) |i| {
        mappings[i] = try readMapping(allocator, &reader, id.channels, floor_count, residue_count);
        map_init = i + 1;
    }

    const mode_count: usize = @intCast(reader.read(6) + 1);
    const modes = try allocator.alloc(Mode, mode_count);
    errdefer allocator.free(modes);
    for (0..mode_count) |i| {
        const blockflag = reader.readBit() == 1;
        const windowtype: u16 = @intCast(reader.read(16));
        const transformtype: u16 = @intCast(reader.read(16));
        const mapping_idx: u8 = @intCast(reader.read(8));
        if (windowtype != 0 or transformtype != 0 or mapping_idx >= mapping_count) {
            return AudioError.InvalidHeader;
        }
        modes[i] = Mode{
            .blockflag = blockflag,
            .windowtype = windowtype,
            .transformtype = transformtype,
            .mapping = mapping_idx,
        };
    }

    if (reader.readBit() != 1) return AudioError.InvalidHeader;
    try reader.requireWithin();

    return VorbisSetup{
        .allocator = allocator,
        .channels = id.channels,
        .sample_rate = id.sample_rate,
        .blocksize = .{ id.blocksize_0, id.blocksize_1 },
        .codebook_count = @intCast(codebook_count),
        .codebooks = codebooks,
        .floor_count = @intCast(floor_count),
        .floors = floors,
        .residue_count = @intCast(residue_count),
        .residues = residues,
        .mapping_count = @intCast(mapping_count),
        .mappings = mappings,
        .mode_count = @intCast(mode_count),
        .modes = modes,
    };
}

// ============================================================================
// Fast FFT-Based Inverse MDCT Plan
// ============================================================================

const ImdctPlan = struct {
    length: usize,
    cos: []f64,
    sin: []f64,
    fft_cos: []f64,
    fft_sin: []f64,
    reversed: []u16,

    fn init(allocator: Allocator, length: usize) !ImdctPlan {
        if (length < 16 or (length & (length - 1)) != 0) return AudioError.InvalidParameter;
        const quarter = length / 4;
        const half_q = quarter / 2;

        const cos_buf = try allocator.alloc(f64, quarter);
        errdefer allocator.free(cos_buf);
        const sin_buf = try allocator.alloc(f64, quarter);
        errdefer allocator.free(sin_buf);
        const fft_cos = try allocator.alloc(f64, half_q);
        errdefer allocator.free(fft_cos);
        const fft_sin = try allocator.alloc(f64, half_q);
        errdefer allocator.free(fft_sin);
        const reversed = try allocator.alloc(u16, quarter);
        errdefer allocator.free(reversed);

        const len_f: f64 = @floatFromInt(length);
        for (0..quarter) |k| {
            const angle = (2.0 * math.pi * (@as(f64, @floatFromInt(k)) + 0.125)) / len_f;
            cos_buf[k] = @cos(angle);
            sin_buf[k] = @sin(angle);
        }

        const q_f: f64 = @floatFromInt(quarter);
        for (0..half_q) |k| {
            const angle = (2.0 * math.pi * @as(f64, @floatFromInt(k))) / q_f;
            fft_cos[k] = @cos(angle);
            fft_sin[k] = @sin(angle);
        }

        var bits: u5 = 0;
        var tmp = quarter;
        while (tmp > 1) : (tmp >>= 1) bits += 1;

        for (0..quarter) |i| {
            var r: u16 = 0;
            const iu32: u32 = @intCast(i);
            for (0..bits) |b| {
                const shift_r: u5 = @intCast(b);
                const shift_l: u4 = @intCast(bits - 1 - @as(u5, @intCast(b)));
                r |= @as(u16, @intCast((iu32 >> shift_r) & 1)) << shift_l;
            }
            reversed[i] = r;
        }

        return ImdctPlan{
            .length = length,
            .cos = cos_buf,
            .sin = sin_buf,
            .fft_cos = fft_cos,
            .fft_sin = fft_sin,
            .reversed = reversed,
        };
    }

    fn deinit(self: *ImdctPlan, allocator: Allocator) void {
        if (self.cos.len > 0) allocator.free(self.cos);
        if (self.sin.len > 0) allocator.free(self.sin);
        if (self.fft_cos.len > 0) allocator.free(self.fft_cos);
        if (self.fft_sin.len > 0) allocator.free(self.fft_sin);
        if (self.reversed.len > 0) allocator.free(self.reversed);
    }

    /// Vorbis I inverse MDCT: X[0..N/2] -> x[0..N] with unnormalized cosine sum.
    fn transform(self: *const ImdctPlan, input: []const f32, out: []f32, re: []f64, im: []f64) void {
        const length = self.length;
        const half = length / 2;
        const quarter = half / 2;
        const eighth = quarter / 2;

        for (0..quarter) |k| {
            const a: f64 = input[2 * k];
            const b: f64 = input[half - 1 - 2 * k];
            const c = self.cos[k];
            const s = self.sin[k];
            im[k] = a * c + b * s;
            re[k] = b * c - a * s;
        }

        // Bit-reversal permutation
        for (0..quarter) |i| {
            const j: usize = self.reversed[i];
            if (j > i) {
                const tr = re[i];
                re[i] = re[j];
                re[j] = tr;
                const ti = im[i];
                im[i] = im[j];
                im[j] = ti;
            }
        }

        // Radix-2 inverse FFT (positive exponent)
        var span: usize = 2;
        while (span <= quarter) : (span *= 2) {
            const half_span = span / 2;
            const step = quarter / span;
            var start: usize = 0;
            while (start < quarter) : (start += span) {
                for (0..half_span) |k| {
                    const c = self.fft_cos[k * step];
                    const s = self.fft_sin[k * step];
                    const a = start + k;
                    const b = a + half_span;
                    const tr = re[b] * c - im[b] * s;
                    const ti = re[b] * s + im[b] * c;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
        }

        // Post-twiddle (scale = 1.0 matches Vorbis I spec unnormalized IMDCT)
        for (0..quarter) |k| {
            const x = re[k];
            const y = im[k];
            const c = self.cos[k];
            const s = self.sin[k];
            im[k] = y * c + x * s;
            re[k] = x * c - y * s;
        }

        for (0..eighth) |k| {
            out[2 * k] = @floatCast(im[eighth + k]);
            out[2 * k + 1] = @floatCast(-re[eighth - 1 - k]);
            out[quarter + 2 * k] = @floatCast(re[k]);
            out[quarter + 2 * k + 1] = @floatCast(-im[quarter - 1 - k]);
            out[half + 2 * k] = @floatCast(re[eighth + k]);
            out[half + 2 * k + 1] = @floatCast(-im[eighth - 1 - k]);
            out[half + quarter + 2 * k] = @floatCast(-im[k]);
            out[half + quarter + 2 * k + 1] = @floatCast(re[quarter - 1 - k]);
        }
    }
};

fn buildSlope(allocator: Allocator, size: usize) ![]f32 {
    const slope = try allocator.alloc(f32, size);
    const size_f: f64 = @floatFromInt(size);
    for (0..size) |j| {
        const inner = @sin(((@as(f64, @floatFromInt(j)) + 0.5) / size_f) * math.pi);
        slope[j] = @floatCast(@sin(0.5 * math.pi * inner * inner));
    }
    return slope;
}

// ============================================================================
// Vorbis Decoder
// ============================================================================

pub const VorbisDecoder = struct {
    allocator: Allocator,
    setup: VorbisSetup,

    // Overlap-add state (tail[ch * (blocksize_long / 2) + i])
    previous_window: []f32,
    tail_length: usize,
    started: bool,
    previous_blockflag: bool,

    // Vorbis window slopes (preserved public names)
    mdct_window_short: []f32,
    mdct_window_long: []f32,

    // Fast IMDCT plans & reusable scratch
    plan_short: ImdctPlan,
    plan_long: ImdctPlan,
    fft_re: []f64,
    fft_im: []f64,
    time_scratch: []f32,

    const Self = @This();

    pub fn init(allocator: Allocator, channels: u8, sample_rate: u32, blocksize_short: u16, blocksize_long: u16) !Self {
        const setup = VorbisSetup{
            .allocator = allocator,
            .channels = channels,
            .sample_rate = sample_rate,
            .blocksize = .{ blocksize_short, blocksize_long },
            .codebook_count = 0,
            .codebooks = &.{},
            .floor_count = 0,
            .floors = &.{},
            .residue_count = 0,
            .residues = &.{},
            .mapping_count = 0,
            .mappings = &.{},
            .mode_count = 0,
            .modes = &.{},
        };
        return try initWithSetup(allocator, setup);
    }

    pub fn initFromHeaders(
        allocator: Allocator,
        id_packet: []const u8,
        comment_packet: []const u8,
        setup_packet: []const u8,
    ) !Self {
        const id = try parseIdentification(id_packet);
        try validateCommentHeader(comment_packet);
        var setup = try parseSetup(allocator, setup_packet, id);
        errdefer setup.deinit();
        return try initWithSetup(allocator, setup);
    }

    fn initWithSetup(allocator: Allocator, setup: VorbisSetup) !Self {
        const bs_short: usize = setup.blocksize[0];
        const bs_long: usize = setup.blocksize[1];
        const tail_stride = bs_long / 2;

        const previous_window = try allocator.alloc(f32, tail_stride * setup.channels);
        errdefer allocator.free(previous_window);
        @memset(previous_window, 0.0);

        const mdct_window_short = try buildSlope(allocator, bs_short);
        errdefer allocator.free(mdct_window_short);

        const mdct_window_long = try buildSlope(allocator, bs_long);
        errdefer allocator.free(mdct_window_long);

        var plan_short = try ImdctPlan.init(allocator, bs_short);
        errdefer plan_short.deinit(allocator);

        var plan_long = try ImdctPlan.init(allocator, bs_long);
        errdefer plan_long.deinit(allocator);

        const fft_re = try allocator.alloc(f64, bs_long / 4);
        errdefer allocator.free(fft_re);

        const fft_im = try allocator.alloc(f64, bs_long / 4);
        errdefer allocator.free(fft_im);

        const time_scratch = try allocator.alloc(f32, bs_long);
        errdefer allocator.free(time_scratch);

        return Self{
            .allocator = allocator,
            .setup = setup,
            .previous_window = previous_window,
            .tail_length = 0,
            .started = false,
            .previous_blockflag = false,
            .mdct_window_short = mdct_window_short,
            .mdct_window_long = mdct_window_long,
            .plan_short = plan_short,
            .plan_long = plan_long,
            .fft_re = fft_re,
            .fft_im = fft_im,
            .time_scratch = time_scratch,
        };
    }

    pub fn deinit(self: *Self) void {
        self.setup.deinit();
        self.allocator.free(self.previous_window);
        self.allocator.free(self.mdct_window_short);
        self.allocator.free(self.mdct_window_long);
        self.plan_short.deinit(self.allocator);
        self.plan_long.deinit(self.allocator);
        self.allocator.free(self.fft_re);
        self.allocator.free(self.fft_im);
        self.allocator.free(self.time_scratch);
    }

    /// Decode one Vorbis audio packet into interleaved PCM samples.
    /// Returns the number of f32 sample values written (`emitted_frames * channels`).
    /// The first audio packet only primes the overlap-add buffer and returns 0.
    pub fn decodePacket(self: *Self, packet_data: []const u8, output: []f32) !usize {
        if (self.setup.modes.len == 0) return AudioError.NotInitialized;

        var reader = VorbisBitReader.init(packet_data);
        if (reader.readBit() != 0) return AudioError.InvalidFrameData;

        const mode_bits = ilog(@as(i64, @intCast(self.setup.modes.len)) - 1);
        const mode_num = reader.read(mode_bits);
        if (mode_num >= self.setup.modes.len) return AudioError.InvalidFrameData;
        const mode = self.setup.modes[mode_num];

        const channels: usize = self.setup.channels;
        const bs0: usize = self.setup.blocksize[0];
        const bs1: usize = self.setup.blocksize[1];
        const n: usize = if (mode.blockflag) bs1 else bs0;
        var left_size: usize = n;
        var right_size: usize = n;
        if (mode.blockflag) {
            const prev_win = reader.readBit();
            const next_win = reader.readBit();
            if (prev_win == 0) left_size = bs0;
            if (next_win == 0) right_size = bs0;
        }
        const half = n / 2;
        const mapping = &self.setup.mappings[mode.mapping];

        // Allocate per-channel floor & spectrum buffers (contiguous)
        const floor_buf = try self.allocator.alloc(f32, channels * half);
        defer self.allocator.free(floor_buf);
        const floor_active = try self.allocator.alloc(bool, channels);
        defer self.allocator.free(floor_active);
        const no_residue = try self.allocator.alloc(bool, channels);
        defer self.allocator.free(no_residue);

        for (0..channels) |ch| {
            const fl_idx = mapping.submap_floor[mapping.mux[ch]];
            const fl = &self.setup.floors[fl_idx];
            const curve = floor_buf[ch * half ..][0..half];
            const active = switch (fl.*) {
                .floor0 => |*f0| decodeFloor0(&reader, f0, half, self.setup.codebooks, curve),
                .floor1 => |*f1| try decodeFloor1(&reader, f1, half, self.setup.codebooks, curve),
            };
            floor_active[ch] = active;
            no_residue[ch] = !active;
        }

        // Propagate residue activity across coupled channels
        for (0..mapping.coupling_steps) |i| {
            const a = mapping.magnitude[i];
            const b = mapping.angle[i];
            if (!no_residue[a] or !no_residue[b]) {
                no_residue[a] = false;
                no_residue[b] = false;
            }
        }

        // Decode residues per submap
        const spectrum_buf = try self.allocator.alloc(f32, channels * half);
        defer self.allocator.free(spectrum_buf);
        @memset(spectrum_buf, 0.0);

        const submap_vecs = try self.allocator.alloc([]f32, channels);
        defer self.allocator.free(submap_vecs);
        const submap_skip = try self.allocator.alloc(bool, channels);
        defer self.allocator.free(submap_skip);

        for (0..mapping.submaps) |s| {
            var member_count: usize = 0;
            for (0..channels) |ch| {
                if (mapping.mux[ch] == s) {
                    submap_vecs[member_count] = spectrum_buf[ch * half ..][0..half];
                    submap_skip[member_count] = no_residue[ch];
                    member_count += 1;
                }
            }
            if (member_count == 0) continue;
            const res = &self.setup.residues[mapping.submap_residue[s]];
            try self.decodeResidue(&reader, res, submap_vecs[0..member_count], submap_skip[0..member_count], half);
        }

        // Inverse square-polar channel coupling (reverse order)
        var ci: usize = mapping.coupling_steps;
        while (ci > 0) {
            ci -= 1;
            const mag = spectrum_buf[@as(usize, mapping.magnitude[ci]) * half ..][0..half];
            const ang = spectrum_buf[@as(usize, mapping.angle[ci]) * half ..][0..half];
            for (0..half) |j| {
                const m = mag[j];
                const a = ang[j];
                var new_m = m;
                var new_a = m;
                if (m > 0.0) {
                    if (a > 0.0) {
                        new_a = m - a;
                    } else {
                        new_a = m;
                        new_m = m + a;
                    }
                } else {
                    if (a > 0.0) {
                        new_a = m + a;
                    } else {
                        new_a = m;
                        new_m = m - a;
                    }
                }
                mag[j] = new_m;
                ang[j] = new_a;
            }
        }

        // Window geometry & slope selection
        const left_begin = n / 4 - left_size / 4;
        const left_end = n / 4 + left_size / 4;
        const right_begin = (3 * n) / 4 - right_size / 4;
        const emitted = right_begin - left_begin;
        const next_tail_len = right_size / 2;

        const left_slope = if (left_size == bs0) self.mdct_window_short else self.mdct_window_long;
        const right_slope = if (right_size == bs0) self.mdct_window_short else self.mdct_window_long;
        const plan = if (n == bs0) &self.plan_short else &self.plan_long;
        const tail_stride = bs1 / 2;

        const samples = self.time_scratch[0..n];
        const emit_frames = if (self.started) emitted else 0;
        const max_frames = if (channels > 0) @min(emit_frames, output.len / channels) else 0;

        for (0..channels) |ch| {
            const bins = spectrum_buf[ch * half ..][0..half];
            if (floor_active[ch]) {
                const fl = floor_buf[ch * half ..][0..half];
                for (0..half) |i| bins[i] *= fl[i];
            } else {
                @memset(bins, 0.0);
            }

            plan.transform(bins, samples, self.fft_re[0 .. n / 4], self.fft_im[0 .. n / 4]);

            const tail = self.previous_window[ch * tail_stride ..][0..tail_stride];
            if (self.started) {
                for (0..max_frames) |i| {
                    const s_idx = left_begin + i;
                    const w: f32 = if (s_idx < left_end) left_slope[s_idx - left_begin] else 1.0;
                    const windowed = samples[s_idx] * w;
                    const val = if (i < self.tail_length) windowed + tail[i] else windowed;
                    output[i * channels + ch] = val;
                }
            }

            for (0..next_tail_len) |j| {
                const s_idx = right_begin + j;
                const w = right_slope[right_size / 2 + j];
                tail[j] = samples[s_idx] * w;
            }
        }

        self.tail_length = next_tail_len;
        self.started = true;
        self.previous_blockflag = mode.blockflag;
        return max_frames * channels;
    }

    fn decodeResidue(
        self: *Self,
        reader: *VorbisBitReader,
        residue: *const Residue,
        vectors: [][]f32,
        skip: []const bool,
        half: usize,
    ) !void {
        if (residue.residue_type == .residue2) {
            var all_skip = true;
            for (skip) |s| {
                if (!s) {
                    all_skip = false;
                    break;
                }
            }
            if (all_skip) return;

            const ch_count = vectors.len;
            const total_len = ch_count * half;
            const interleaved = try self.allocator.alloc(f32, total_len);
            defer self.allocator.free(interleaved);
            @memset(interleaved, 0.0);

            var single_vec = [1][]f32{interleaved};
            const single_skip = [1]bool{false};
            try self.decodePartitions(reader, residue, &single_vec, &single_skip, total_len);

            for (0..half) |i| {
                for (0..ch_count) |ch| {
                    vectors[ch][i] = interleaved[i * ch_count + ch];
                }
            }
            return;
        }

        try self.decodePartitions(reader, residue, vectors, skip, half);
    }

    fn decodePartitions(
        self: *Self,
        reader: *VorbisBitReader,
        residue: *const Residue,
        vectors: [][]f32,
        skip: []const bool,
        limit: usize,
    ) !void {
        const classbook = &self.setup.codebooks[residue.classbook];
        const end: usize = @min(@as(usize, residue.end), limit);
        const begin: usize = residue.begin;
        if (end <= begin) return;

        const part_size: usize = residue.partition_size;
        const partitions = (end - begin) / part_size;
        if (partitions == 0) return;

        const classwords: usize = classbook.dimensions;
        const stride = partitions + classwords;
        const classifications = try self.allocator.alloc(u8, vectors.len * stride);
        defer self.allocator.free(classifications);
        @memset(classifications, 0);

        const num_classes: u32 = residue.classifications;
        for (0..8) |pass| {
            var partition: usize = 0;
            while (partition < partitions) {
                if (pass == 0) {
                    for (0..vectors.len) |v| {
                        if (skip[v]) continue;
                        const entry = readEntry(reader, classbook.tree);
                        if (entry < 0) return;
                        var temp: u32 = @intCast(entry);
                        var i: usize = classwords;
                        while (i > 0) {
                            i -= 1;
                            classifications[v * stride + partition + i] = @intCast(temp % num_classes);
                            temp /= num_classes;
                        }
                    }
                }
                var word: usize = 0;
                while (word < classwords and partition < partitions) : ({
                    word += 1;
                    partition += 1;
                }) {
                    for (0..vectors.len) |v| {
                        if (skip[v]) continue;
                        const cls = classifications[v * stride + partition];
                        if (cls >= residue.books.len) continue;
                        const book_idx = residue.books[cls][pass];
                        if (book_idx < 0) continue;
                        const offset = begin + partition * part_size;
                        const ok = try readPartition(
                            reader,
                            &self.setup.codebooks[@intCast(book_idx)],
                            residue.residue_type,
                            vectors[v],
                            offset,
                            part_size,
                        );
                        if (!ok) return;
                    }
                }
            }
        }
    }

    /// Inverse MDCT (preserved public/internal helper compatible with existing tests).
    pub fn imdct(self: *Self, spectrum: []const f32, time_data: []f32) void {
        const n = time_data.len;
        if (n == self.plan_short.length and spectrum.len >= n / 2) {
            self.plan_short.transform(spectrum[0 .. n / 2], time_data, self.fft_re[0 .. n / 4], self.fft_im[0 .. n / 4]);
            return;
        }
        if (n == self.plan_long.length and spectrum.len >= n / 2) {
            self.plan_long.transform(spectrum[0 .. n / 2], time_data, self.fft_re[0 .. n / 4], self.fft_im[0 .. n / 4]);
            return;
        }

        // Direct fallback for arbitrary sizes
        const n2 = n / 2;
        const n_f: f64 = @floatFromInt(n);
        const n0: f64 = (@as(f64, @floatFromInt(n2)) + 1.0) * 0.5;
        for (0..n) |i| {
            var sum: f64 = 0.0;
            for (0..n2) |k| {
                const angle = (2.0 * math.pi / n_f) * (@as(f64, @floatFromInt(i)) + n0) * (@as(f64, @floatFromInt(k)) + 0.5);
                sum += @as(f64, spectrum[k]) * @cos(angle);
            }
            time_data[i] = @floatCast(sum);
        }
    }
};

fn readPartition(
    reader: *VorbisBitReader,
    book: *const Codebook,
    rtype: ResidueType,
    into: []f32,
    offset: usize,
    size: usize,
) !bool {
    const vq = book.vectors orelse return AudioError.InvalidBitstream;
    const dims: usize = book.dimensions;

    if (rtype == .residue0) {
        const step = size / dims;
        for (0..step) |i| {
            const entry = readEntry(reader, book.tree);
            if (entry < 0) return false;
            const base: usize = @as(usize, @intCast(entry)) * dims;
            for (0..dims) |j| {
                const idx = offset + i + j * step;
                if (idx < into.len) {
                    into[idx] += vq[base + j];
                }
            }
        }
        return true;
    }

    // Residue types 1 and 2 lay vectors sequentially.
    var i: usize = 0;
    while (i < size) {
        const entry = readEntry(reader, book.tree);
        if (entry < 0) return false;
        const base: usize = @as(usize, @intCast(entry)) * dims;
        var j: usize = 0;
        while (j < dims and i < size) : ({
            j += 1;
            i += 1;
        }) {
            if (offset + i < into.len) {
                into[offset + i] += vq[base + j];
            }
        }
    }
    return true;
}

// ============================================================================
// Ogg Container Extraction & Full Ogg/Vorbis Decoding
// ============================================================================

const OggPackets = struct {
    packets: std.ArrayList([]u8),
    last_granule: i64,
    allocator: Allocator,

    fn deinit(self: *OggPackets) void {
        for (self.packets.items) |pkt| self.allocator.free(pkt);
        self.packets.deinit(self.allocator);
    }
};

fn extractOggVorbisPackets(allocator: Allocator, data: []const u8) !OggPackets {
    var packets: std.ArrayList([]u8) = .empty;
    errdefer {
        for (packets.items) |pkt| allocator.free(pkt);
        packets.deinit(allocator);
    }

    var pending: std.ArrayList(u8) = .empty;
    defer pending.deinit(allocator);

    var target_serial: ?u32 = null;
    var last_granule: i64 = -1;
    var offset: usize = 0;

    while (offset + 27 <= data.len) {
        if (!std.mem.eql(u8, data[offset..][0..4], OGG_MAGIC)) {
            if (packets.items.len == 0) return AudioError.InvalidFormat;
            break;
        }
        const version = data[offset + 4];
        if (version != 0) return AudioError.UnsupportedFormat;

        const flags = data[offset + 5];
        const is_bos = (flags & 0x02) != 0;
        const granule = std.mem.readInt(i64, data[offset + 6 ..][0..8], .little);
        const serial = std.mem.readInt(u32, data[offset + 14 ..][0..4], .little);
        const seg_count: usize = data[offset + 26];

        if (offset + 27 + seg_count > data.len) break;
        const seg_table = data[offset + 27 ..][0..seg_count];

        var body_size: usize = 0;
        for (seg_table) |s| body_size += s;

        const body_start = offset + 27 + seg_count;
        if (body_start + body_size > data.len) break;
        const body = data[body_start .. body_start + body_size];

        // Select the Vorbis logical stream (handling multiplexed Ogg streams cleanly).
        if (target_serial == null) {
            if (is_bos and seg_count > 0 and isVorbisIdentification(body[0..@min(seg_table[0], body.len)])) {
                target_serial = serial;
            } else if (!is_bos) {
                target_serial = serial;
            }
        }

        const ours = if (target_serial) |ts| serial == ts else false;
        if (ours) {
            var pos: usize = 0;
            for (seg_table) |seg_len| {
                const len: usize = seg_len;
                try pending.appendSlice(allocator, body[pos .. pos + len]);
                pos += len;
                if (seg_len < 255) {
                    const pkt = try pending.toOwnedSlice(allocator);
                    errdefer allocator.free(pkt);
                    try packets.append(allocator, pkt);
                    pending = .empty;
                }
            }
            if (granule >= 0) {
                last_granule = granule;
            }
        }

        offset = body_start + body_size;
    }

    return OggPackets{
        .packets = packets,
        .last_granule = last_granule,
        .allocator = allocator,
    };
}

/// Extract Ogg packets from `OggS` pages (including multi-page spanning packets)
/// and decode the complete Vorbis I stream into an interleaved `.f32le` `AudioFrame`.
pub fn decodeOgg(allocator: Allocator, data: []const u8) !AudioFrame {
    if (data.len < 27 or !std.mem.eql(u8, data[0..4], OGG_MAGIC)) {
        return AudioError.InvalidFormat;
    }

    var ogg_pkts = try extractOggVorbisPackets(allocator, data);
    defer ogg_pkts.deinit();

    if (ogg_pkts.packets.items.len < 3) {
        return AudioError.InvalidHeader;
    }

    var decoder = try VorbisDecoder.initFromHeaders(
        allocator,
        ogg_pkts.packets.items[0],
        ogg_pkts.packets.items[1],
        ogg_pkts.packets.items[2],
    );
    defer decoder.deinit();

    const channels: usize = decoder.setup.channels;
    const sample_rate = decoder.setup.sample_rate;
    const max_block_floats: usize = @as(usize, decoder.setup.blocksize[1]) * channels;

    const pkt_scratch = try allocator.alloc(f32, max_block_floats);
    defer allocator.free(pkt_scratch);

    var decoded: std.ArrayList(f32) = .empty;
    defer decoded.deinit(allocator);

    var total_frames: usize = 0;
    for (ogg_pkts.packets.items[3..]) |pkt| {
        if (pkt.len == 0) continue;
        const written = try decoder.decodePacket(pkt, pkt_scratch);
        if (written == 0) continue;
        try decoded.appendSlice(allocator, pkt_scratch[0..written]);
        total_frames += written / channels;
    }

    const keep_frames: usize = if (ogg_pkts.last_granule >= 0)
        @min(total_frames, @as(usize, @intCast(ogg_pkts.last_granule)))
    else
        total_frames;

    const keep_floats = keep_frames * channels;
    const raw_bytes = try allocator.alloc(u8, keep_floats * 4);
    errdefer allocator.free(raw_bytes);

    for (decoded.items[0..keep_floats], 0..) |sample, idx| {
        const bits: u32 = @bitCast(sample);
        std.mem.writeInt(u32, raw_bytes[idx * 4 ..][0..4], bits, .little);
    }

    return AudioFrame.initFromData(
        allocator,
        raw_bytes,
        keep_frames,
        .f32le,
        @intCast(channels),
        sample_rate,
    );
}

// ============================================================================
// Tests
// ============================================================================

test "VorbisDecoder init" {
    const allocator = std.testing.allocator;

    var decoder = try VorbisDecoder.init(allocator, 2, 44100, 256, 2048);
    defer decoder.deinit();

    try std.testing.expectEqual(@as(u8, 2), decoder.setup.channels);
    try std.testing.expectEqual(@as(u32, 44100), decoder.setup.sample_rate);
    try std.testing.expectEqual(@as(u16, 256), decoder.setup.blocksize[0]);
    try std.testing.expectEqual(@as(u16, 2048), decoder.setup.blocksize[1]);
}

test "Vorbis IMDCT" {
    const allocator = std.testing.allocator;

    var decoder = try VorbisDecoder.init(allocator, 2, 44100, 256, 2048);
    defer decoder.deinit();

    var spectrum: [256]f32 = @splat(0);
    var time_data: [256]f32 = undefined;

    spectrum[0] = 1.0;

    decoder.imdct(&spectrum, &time_data);

    // Check output is non-zero
    var has_non_zero = false;
    for (time_data) |sample| {
        if (sample != 0) {
            has_non_zero = true;
            break;
        }
    }
    try std.testing.expect(has_non_zero);
}

test "VorbisBitReader LSB-first reads and unpackFloat32" {
    const data = [_]u8{ 0b10110101, 0b11001100 };
    var br = VorbisBitReader.init(&data);

    try std.testing.expectEqual(@as(u32, 0b101), br.read(3));
    try std.testing.expectEqual(@as(u32, 0b10110), br.read(5));
    try std.testing.expectEqual(@as(u32, 0b1100), br.read(4));
    try std.testing.expect(!br.end_of_packet);

    // Vorbis float32: exponent = 788 -> 2^0, mantissa = 1 -> 1.0
    const one_bits: u32 = (@as(u32, 788) << 21) | 1;
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), unpackFloat32(one_bits), 1e-9);
    try std.testing.expectEqual(@as(u6, 0), ilog(0));
    try std.testing.expectEqual(@as(u6, 4), ilog(8));
    try std.testing.expectEqual(@as(u32, 4), lookup1Values(16, 2));
}

test "Vorbis codebook tree assignment" {
    const allocator = std.testing.allocator;
    // Standard 4-entry complete code with lengths [2, 2, 2, 2]
    const lengths = [_]u8{ 2, 2, 2, 2 };
    const tree = try buildCodebookTree(allocator, &lengths);
    defer allocator.free(tree);

    // Codewords: entry 0 = 00, entry 1 = 01, entry 2 = 10, entry 3 = 11
    // LSB-first bits in byte: 0,0, 0,1, 1,0, 1,1 -> 0b11_01_10_00
    const bits = [_]u8{0b11_01_10_00};
    var br = VorbisBitReader.init(&bits);
    try std.testing.expectEqual(@as(i32, 0), readEntry(&br, tree));
    try std.testing.expectEqual(@as(i32, 1), readEntry(&br, tree));
    try std.testing.expectEqual(@as(i32, 2), readEntry(&br, tree));
    try std.testing.expectEqual(@as(i32, 3), readEntry(&br, tree));
}
