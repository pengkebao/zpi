const std = @import("std");
const trust = @import("trust.zig");
const config = @import("config.zig");
pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{}){};
    const alloc = gpa.allocator();
    const io = std.Io.Threaded.global_single_threaded.io();
    var env = try std.process.getEnvMap(alloc);
    defer env.deinit();
    const base = try config.baseDir(alloc, &env);
    var st = trust.Store.init(alloc, io, base) catch return;
    defer st.deinit();
    try st.set("/private/tmp/zpi-mcp-test", true);
    try st.set("/tmp/zpi-mcp-test", true);
    std.debug.print("trusted set ok\n", .{});
}
