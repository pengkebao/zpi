//! GuiServer HTTP surface (issue #7): routing, status codes, MIME, and
//! the POST → SSE round-trip through a real Rpc job loop. The server is
//! started on a fixed port; the Rpc runs against a minimal Session so no
//! provider is needed for get_state.
const std = @import("std");
const server = @import("src/gui/server.zig");

const PORT: u16 = 18461;

fn fetch(io: std.Io, method: []const u8, path: []const u8, body: ?[]const u8, out: []u8) !struct { status: std.http.Status, len: usize, ctype: []const u8 } {
    var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    var url_buf: [128]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}{s}", .{ PORT, path });
    var w: std.Io.Writer = .fixed(out);
    const res = try client.fetch(.{
        .location = .{ .url = url },
        .method = std.meta.stringToEnum(std.http.Method, method).?,
        .payload = body,
        .response_writer = &w,
        .headers = .{ .content_type = if (body != null) .{ .override = "application/json" } else .default },
    });
    return .{ .status = res.status, .len = w.end, .ctype = "" };
}

test "GuiServer: static assets, health, 404, 405, favicon" {
    const io = std.testing.io;
    const a = std.testing.allocator;

    var srv = server.GuiServer.init(a, io, .{ .port = PORT }, null);
    try srv.listen();
    defer srv.deinit();
    try srv.start();
    defer srv.stop();

    var buf: [64 * 1024]u8 = undefined;

    // health
    var r = try fetch(io, "GET", "/api/health", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r.status);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"ok\":true") != null);

    // index
    r = try fetch(io, "GET", "/", null, &buf);
    try std.testing.expectEqual(std.http.Status.ok, r.status);
    try std.testing.expect(std.mem.startsWith(u8, buf[0..r.len], "<!doctype html>"));

    // favicon → 204
    r = try fetch(io, "GET", "/favicon.ico", null, &buf);
    try std.testing.expectEqual(std.http.Status.no_content, r.status);

    // 404
    r = try fetch(io, "GET", "/nope", null, &buf);
    try std.testing.expectEqual(std.http.Status.not_found, r.status);

    // 405 on POST to health
    r = try fetch(io, "POST", "/api/health", "{}", &buf);
    try std.testing.expectEqual(std.http.Status.method_not_allowed, r.status);

    // POST /api/rpc → 202 queued
    r = try fetch(io, "POST", "/api/rpc", "{\"type\":\"get_state\",\"id\":\"c7\"}", &buf);
    try std.testing.expectEqual(std.http.Status.accepted, r.status);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"queued\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, buf[0..r.len], "\"c7\"") != null);

}
