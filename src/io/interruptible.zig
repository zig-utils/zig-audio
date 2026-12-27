//! Bridge an external atomic cancellation request to the active Zig I/O
//! task. The reader must use cancelable I/O on the supplied Io instance.
const std = @import("std");
const Io = std.Io;

pub fn run(io: Io, flag: *const std.atomic.Value(bool), comptime operation: anytype, args: std.meta.ArgsTuple(@TypeOf(operation))) @typeInfo(@TypeOf(operation)).@"fn".return_type.? {
    const Task = struct {
        fn execute(context: Io, ready: *Io.Event, arguments: @TypeOf(args)) @typeInfo(@TypeOf(operation)).@"fn".return_type.? {
            defer ready.set(context);
            return @call(.auto, operation, arguments);
        }
    };
    if (flag.load(.acquire)) return error.Cancelled;
    var done: Io.Event = .unset;
    var future = try io.concurrent(Task.execute, .{ io, &done, args });
    var interrupted = false;
    while (!done.isSet()) {
        if (flag.load(.acquire)) {
            interrupted = true;
            break;
        }
        done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(20) } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => {
                interrupted = true;
                break;
            },
        };
    }
    // Always join before the caller can release the reader, sink or buffers.
    if (interrupted) return future.cancel(io) catch return error.Cancelled;
    return future.await(io);
}
