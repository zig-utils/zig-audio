//! Helpers for synchronous, forward-only encoded input.
const std = @import("std");

/// Test for EOF only between complete records. Short reads inside records
/// propagate as errors, including partial headers and trailing packet data.
pub fn more(input: *std.Io.Reader) !bool {
    _ = input.peekByte() catch |e| switch (e) {
        error.EndOfStream => return false,
        else => return e,
    };
    return true;
}

pub fn skipTags(input: *std.Io.Reader) !void {
    while (std.mem.eql(u8, try input.peek(3), "ID3")) {
        const header = try input.take(10);
        var size: usize = 0;
        for (header[6..10]) |v| {
            if (v >= 128) return error.InvalidHeader;
            size = size * 128 + v;
        }
        if (header[3] == 4 and header[5] & 0x10 != 0) size += 10;
        try input.discardAll(size);
    }
}
