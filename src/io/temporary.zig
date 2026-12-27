//! Private read/write scratch files. Establish delete-on-close semantics
//! before accepting any media bytes, including when a process is interrupted.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Io = std.Io;

pub fn create(io: Io, path: []const u8) !Io.File {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    if (@import("builtin").os.tag == .linux and @hasField(std.os.linux.O, "TMPFILE")) {
        const linux = std.os.linux;
        const fd = linux.openat(dir.handle, ".", .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .CLOEXEC = true, .EXCL = true }, 0o600);
        if (linux.errno(fd) == .SUCCESS) return .{ .handle = @intCast(fd), .flags = .{ .nonblocking = false } };
        // Filesystems without anonymous files use the protected unlink path.
    }
    var nonce: u128 = undefined;
    try io.randomSecure(std.mem.asBytes(&nonce));
    const name = "zig-audio-".* ++ std.fmt.hex(nonce);
    if (windows) return createWindows(dir, name);

    // Cancellation cannot split creation and unlink. From then on the
    // descriptor is the only reference and close needs no filesystem lookup.
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    const file = try dir.createFile(io, &name, .{
        .read = true,
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    errdefer file.close(io);
    errdefer dir.deleteFile(io, &name) catch {};
    try dir.deleteFile(io, &name);
    return file;
}

fn createWindows(dir: Io.Dir, name: anytype) !Io.File {
    const w = std.os.windows;
    var wide: [name.len]u16 = undefined;
    for (name, &wide) |byte, *unit| unit.* = byte;
    var object_name = w.UNICODE_STRING.init(&wide);
    var handle: w.HANDLE = undefined;
    var status: w.IO_STATUS_BLOCK = undefined;
    switch (w.ntdll.NtCreateFile(
        &handle,
        .{ .STANDARD = .{ .RIGHTS = .{ .DELETE = true }, .SYNCHRONIZE = true }, .GENERIC = .{ .READ = true, .WRITE = true } },
        &.{ .RootDirectory = dir.handle, .ObjectName = &object_name },
        &status,
        null,
        .{ .NORMAL = true },
        .{},
        .CREATE,
        .{ .NON_DIRECTORY_FILE = true, .IO = .SYNCHRONOUS_NONALERT, .DELETE_ON_CLOSE = true },
        null,
        0,
    )) {
        .SUCCESS => return .{ .handle = handle, .flags = .{ .nonblocking = false } },
        .ACCESS_DENIED => return error.AccessDenied,
        .DISK_FULL => return error.NoSpaceLeft,
        .OBJECT_NAME_COLLISION => return error.PathAlreadyExists,
        else => return error.TemporaryFileUnavailable,
    }
}

test "private temporary handles are independent and disappear on close" {
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const io = std.testing.io;
    const path = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(path);
    {
        const one = try create(io, path);
        defer one.close(io);
        const two = try create(io, path);
        defer two.close(io);
        try one.writePositionalAll(io, "one", 0);
        try two.writePositionalAll(io, "two", 0);
        var bytes: [3]u8 = undefined;
        try std.testing.expectEqual(3, try one.readPositionalAll(io, &bytes, 0));
        try std.testing.expectEqualStrings("one", &bytes);
        if (!windows) {
            var iter = tmp.dir.iterate();
            try std.testing.expect(try iter.next(io) == null);
        }
    }
    var iter = tmp.dir.iterate();
    try std.testing.expect(try iter.next(io) == null);
}
