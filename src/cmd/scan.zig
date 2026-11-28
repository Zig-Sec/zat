const std = @import("std");
const Allocator = std.mem.Allocator;

pub fn cmdScan(
    _: Allocator,
    _: Allocator,
    _: anytype,
    _: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !void {
    try stderr.writeAll("Package scanning is not available in this version of ZAT.\n");
    try stderr.flush();
    return error.ScanUnavailable;
}
