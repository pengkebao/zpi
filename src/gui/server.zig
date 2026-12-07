//! GuiServer — the `zpi gui` backend: an HTTP server bound to loopback that
//! serves the embedded web UI and bridges browser ↔ Rpc over POST + SSE.
//!
//!   GET  /                      index.html (embedded)
//!   GET  /app.js …              static assets (embedded)
//!   GET  /api/health            {"ok":true,"version":…,"commit":…}   (no auth)
//!   GET  /api/events            SSE: Rpc responses + agent events, one per chunk
//!   POST /api/rpc               body = one JSONL command → 202 {"type":"queued","id":…}
//!
//! Threading: one thread per accepted connection. SSE connections park on
//! the hub (a Semaphore) and wake per event; everything else is served
//! inline and the connection closes. Every request passes auth.zig: Host
//! check, token (cookie or bearer), and in `--host` mode an Origin check.
//!
//! SSE framing is manual (see docs/sse-spike.md): std.http.BodyWriter's
//! chunked mode coalesces the whole body into one chunk, so an event
//! cannot be flushed on its own. We write `<hex>\r\n<data>\r\n` per event
//! on the raw stream writer and flush.

const std = @import("std");
const builtin = @import("builtin");
const sse = @import("sse.zig");
const rpcmod = @import("../core/rpc.zig");
const agent = @import("../core/agent.zig");
const config = @import("../core/config.zig");
const browser = @import("browser.zig");
const auth = @import("auth.zig");
const approval = @import("approval.zig");

/// Build identity for /api/health. main.zig copies these from the
/// build_info options module at startup (tests leave the defaults).
pub var build_version: []const u8 = "dev";
pub var build_commit: []const u8 = "dev";

pub const Options = struct {
    host: []const u8 = "127.0.0.1",
    /// 0 = pick a free port in the ephemeral range.
    port: u16 = 0,
    /// Extra `host:port` values to accept besides the bound address and
    /// its `localhost` alias (remote mode: the public name behind a proxy).
    allow_hosts: []const []const u8 = &.{},
    /// Extra Origins permitted in remote mode (same-origin always allowed).
    allow_origins: []const []const u8 = &.{},
    /// Disable token checks entirely. ONLY for the HTTP-surface tests.
    no_auth: bool = false,
};

const Asset = struct { path: []const u8, mime: []const u8, body: []const u8 };
const JS = "text/javascript; charset=utf-8";
const CSS = "text/css; charset=utf-8";
const PNG = "image/png";
const MANIFEST = "application/manifest+json";
const assets = [_]Asset{
    .{ .path = "/", .mime = "text/html; charset=utf-8", .body = @embedFile("web/index.html") },
    .{ .path = "/app.css", .mime = CSS, .body = @embedFile("web/app.css") },
    .{ .path = "/app.js", .mime = JS, .body = @embedFile("web/app.js") },
    .{ .path = "/state.js", .mime = JS, .body = @embedFile("web/state.js") },
    .{ .path = "/render.js", .mime = JS, .body = @embedFile("web/render.js") },
    .{ .path = "/markdown.js", .mime = JS, .body = @embedFile("web/markdown.js") },
    // PWA (issue #21): manifest + service worker + icons. The SW does ALL
    // caching (the server still sends no-store on these, matching the rest).
    .{ .path = "/manifest.webmanifest", .mime = MANIFEST, .body = @embedFile("web/manifest.webmanifest") },
    .{ .path = "/sw.js", .mime = JS, .body = @embedFile("web/sw.js") },
    .{ .path = "/icons/192.png", .mime = PNG, .body = @embedFile("web/icons/192.png") },
    .{ .path = "/icons/512.png", .mime = PNG, .body = @embedFile("web/icons/512.png") },
};

pub fn assets_count() usize {
    return assets.len;
}
pub fn assets_path(i: usize) []const u8 {
    return assets[i].path;
}
pub fn assets_mime(i: usize) []const u8 {
    return assets[i].mime;
}
pub fn assets_body(i: usize) []const u8 {
    return assets[i].body;
}

/// Gate → hub adapter (matches `Gate.notify`'s signature): `ctx` is the
/// `*GuiServer`; the line is broadcast to every SSE subscriber.
pub fn notifyViaHub(ctx: ?*anyopaque, line: []const u8) void {
    const self: *GuiServer = @alignCast(@ptrCast(ctx.?));
    self.hub.publish(self.io, line);
}

const common_headers = [_]std.http.Header{
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "x-content-type-options", .value = "nosniff" },
};

pub const GuiServer = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    opts: Options,
    hub: sse.SseHub,
    /// Null in tests of the HTTP surface alone; `zpi gui` always sets it.
    rpc: ?*rpcmod.Rpc = null,
    /// Approval gate; the server routes POST /api/approve to it. Null = no
    /// approval mode (the endpoint answers 404).
    approval: ?*approval.Gate = null,
    listener: std.Io.net.Server = undefined,
    bound_port: u16 = 0,
    token_buf: [32]u8 = undefined,
    token: []const u8 = "",
    /// host:port strings accepted by the Host check, computed at listen().
    hosts_buf: [12][]const u8 = undefined,
    auth_cfg: auth.Config = undefined,
    quitting: std.atomic.Value(bool) = .init(false),
    accept_thread: ?std.Thread = null,
    conns: std.atomic.Value(usize) = .init(0),

    pub fn init(alloc: std.mem.Allocator, io: std.Io, opts: Options, rpc: ?*rpcmod.Rpc) GuiServer {
        var self = GuiServer{ .alloc = alloc, .io = io, .opts = opts, .hub = sse.SseHub.init(alloc), .rpc = rpc };
        self.token = auth.generateToken(io, &self.token_buf);
        return self;
    }

    /// Pin the token (e.g. from `ZPI_GUI_TOKEN` for a long-running service
    /// whose URL must survive restarts). Must be 32 hex chars; anything
    /// else is ignored so a typo cannot weaken the token.
    pub fn setFixedToken(self: *GuiServer, candidate: []const u8) bool {
        if (!auth.isTokenFormat(candidate)) return false;
        @memcpy(&self.token_buf, candidate);
        self.token = self.token_buf[0..32];
        return true;
    }

    /// Fill hosts_buf / auth_cfg once the port is known.
    fn configureAuth(self: *GuiServer, alloc: std.mem.Allocator) void {
        const remote = !std.mem.eql(u8, self.opts.host, "127.0.0.1") and !std.mem.eql(u8, self.opts.host, "::1") and !std.mem.eql(u8, self.opts.host, "localhost");
        var n: usize = 0;
        self.hosts_buf[n] = std.fmt.allocPrint(alloc, "{s}:{d}", .{ self.opts.host, self.bound_port }) catch "";
        n += 1;
        // The loopback alias: 127.0.0.1 ↔ localhost (browsers may use either).
        if (std.mem.eql(u8, self.opts.host, "127.0.0.1")) {
            self.hosts_buf[n] = std.fmt.allocPrint(alloc, "localhost:{d}", .{ self.bound_port }) catch "";
            n += 1;
        }
        // Anything the operator allowed (remote mode: the public name).
        for (self.opts.allow_hosts) |h| {
            if (n >= self.hosts_buf.len) break;
            self.hosts_buf[n] = h;
            n += 1;
        }
        const wildcard = std.mem.eql(u8, self.opts.host, "0.0.0.0") or std.mem.eql(u8, self.opts.host, "::") or std.mem.eql(u8, self.opts.host, "::0");
        self.auth_cfg = .{
            .token = self.token,
            .allowed_hosts = self.hosts_buf[0..n],
            .allowed_origins = self.opts.allow_origins,
            .remote = remote,
            .any_host = wildcard,
        };
    }

    /// Bind. With port 0, tries up to 16 random ports in [20000, 60000).
    pub fn listen(self: *GuiServer) !void {
        if (self.opts.port != 0) {
            self.listener = try self.bind(self.opts.port);
            self.bound_port = self.opts.port;
            self.configureAuth(self.alloc);
            return;
        }
        var attempt: usize = 0;
        var last_err: anyerror = error.AddressInUse;
        while (attempt < 16) : (attempt += 1) {
            var rnd: [2]u8 = undefined;
            self.io.random(&rnd);
            const port: u16 = 20000 + @as(u16, std.mem.readInt(u16, &rnd, .little)) % 40000;
            self.listener = self.bind(port) catch |e| {
                last_err = e;
                continue;
            };
            self.bound_port = port;
            self.configureAuth(self.alloc);
            return;
        }
        return last_err;
    }

    fn bind(self: *GuiServer, port: u16) !std.Io.net.Server {
        var addr = try std.Io.net.IpAddress.parseIp4(self.opts.host, port);
        return addr.listen(self.io, .{ .reuse_address = true });
    }

    /// Spawn the accept loop. Returns immediately.
    pub fn start(self: *GuiServer) !void {
        self.accept_thread = try std.Thread.spawn(.{}, acceptLoop, .{self});
    }

    /// Stop: wake SSE waiters, close the listener, wait for the accept
    /// thread. Connection threads finish their current request and exit.
    pub fn stop(self: *GuiServer) void {
        if (self.quitting.swap(true, .acq_rel)) return;
        self.hub.close(self.io);
        if (self.rpc) |r| r.requestStop();
        self.listener.deinit(self.io); // unblocks accept()
        if (self.accept_thread) |t| t.join();
        self.accept_thread = null;
    }

    pub fn deinit(self: *GuiServer) void {
        self.hub.deinit(self.io);
    }

    fn acceptLoop(self: *GuiServer) void {
        while (!self.quitting.load(.acquire)) {
            const stream = self.accept(self.io) catch |e| switch (e) {
                error.SocketNotListening => return, // stop() closed us
                else => continue,
            };
            _ = self.conns.fetchAdd(1, .monotonic);
            const th = std.Thread.spawn(.{ .stack_size = 256 * 1024 }, handleConn, .{ self, stream }) catch {
                stream.close(self.io);
                _ = self.conns.fetchSub(1, .monotonic);
                continue;
            };
            th.detach();
        }
    }

    fn accept(self: *GuiServer, io: std.Io) !std.Io.net.Stream {
        return self.listener.accept(io);
    }

    /// The URL to open: `http://<host>:<port>/?token=…`. The server answers
    /// with a 303 to the clean path and sets the cookie, so the token lives
    /// in the URL only for this one navigation.
    pub fn url(self: *GuiServer, buf: []u8) []const u8 {
        return self.urlWith(self.opts.host, buf);
    }

    /// Same, without the token (for /api/health probing and the banner).
    pub fn baseUrl(self: *GuiServer, buf: []u8) []const u8 {
        return self.baseUrlWith(self.opts.host, buf);
    }

    /// `host` may differ from the bound address (0.0.0.0 → 127.0.0.1).
    pub fn urlWith(self: *GuiServer, host: []const u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{s}:{d}/?token={s}", .{ host, self.bound_port, self.token }) catch "";
    }

    pub fn baseUrlWith(self: *GuiServer, host: []const u8, buf: []u8) []const u8 {
        return std.fmt.bufPrint(buf, "http://{s}:{d}/", .{ host, self.bound_port }) catch "";
    }

    /// A JsonSink that broadcasts every line to the SSE hub. Plug it into
    /// `Session.json_sink` (agent events) and `Rpc.out_sink` (responses).
    pub fn hubSink(self: *GuiServer) agent.JsonSink {
        return .{ .ctx = self, .write = hubSinkWrite };
    }

    fn hubSinkWrite(ctx: ?*anyopaque, line: []const u8) void {
        const self: *GuiServer = @alignCast(@ptrCast(ctx.?));
        self.hub.publish(self.io, line);
    }

    // ---- per-connection -----------------------------------------------------

    fn handleConn(self: *GuiServer, stream: std.Io.net.Stream) void {
        defer {
            stream.close(self.io);
            _ = self.conns.fetchSub(1, .monotonic);
        }
        var read_buf: [16 * 1024]u8 = undefined;
        var write_buf: [4 * 1024]u8 = undefined;
        var reader = stream.reader(self.io, &read_buf);
        var writer = stream.writer(self.io, &write_buf);
        var http = std.http.Server.init(&reader.interface, &writer.interface);

        // Keep-alive: serve requests until the peer closes or errors.
        while (!self.quitting.load(.acquire)) {
            var req = http.receiveHead() catch return;
            const kept = self.dispatch(&req, stream, &writer.interface) catch return;
            if (!kept) return;
        }
    }

    /// Route one request. Returns false when the connection must close
    /// (SSE took the stream, or the client asked for HTTP/1.0-style close).
    fn dispatch(self: *GuiServer, req: *std.http.Server.Request, stream: std.Io.net.Stream, writer: *std.Io.Writer) !bool {
        const target = req.head.target;
        const method = req.head.method;

        // Auth (spec §7): Host always; Origin in remote mode; token for
        // everything except /api/health and the PWA shell files; `?token=` on
        // a GET trades for a cookie. /sw.js + /manifest.webmanifest are fetched
        // by the browser BEFORE the user has the token cookie (SW registration
        // runs at page load on the unauthenticated redirect), so they must be
        // token-exempt — they contain no secrets (just an icon cache manifest
        // and a cache script), matching /api/health's public treatment.
        if (!self.opts.no_auth) {
            const needs_auth = !std.mem.eql(u8, target, "/api/health") and
                !std.mem.eql(u8, target, "/sw.js") and
                !std.mem.eql(u8, target, "/manifest.webmanifest");
            switch (auth.decide(self.auth_cfg, parseAuthRequest(req), needs_auth)) {
                .allow => {},
                .unauthorized => {
                    try req.respond("{\"error\":\"unauthorized\"}", .{
                        .status = .unauthorized,
                        .extra_headers = &common_headers,
                    });
                    return true;
                },
                .forbidden => |why| {
                    const body = try std.fmt.allocPrint(self.alloc, "{{\"error\":\"forbidden\",\"why\":\"{s}\"}}", .{why});
                    defer self.alloc.free(body);
                    try req.respond(body, .{ .status = .forbidden, .extra_headers = &common_headers });
                    return true;
                },
                .redirect => |location| {
                    var ck: [256]u8 = undefined;
                    const ck_val = auth.cookieHeader(self.auth_cfg, auth.requestIsTls(self.auth_cfg, parseAuthRequest(req)), &ck);
                    try req.respond("", .{
                        .status = .see_other,
                        .extra_headers = &.{
                            .{ .name = "location", .value = location },
                            .{ .name = "set-cookie", .value = ck_val },
                            .{ .name = "cache-control", .value = "no-store" },
                        },
                    });
                    return true;
                },
            }
        }

        if (std.mem.eql(u8, target, "/api/health")) {
            if (method != .GET and method != .HEAD) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            const areq = parseAuthRequest(req);
            const body = try std.fmt.allocPrint(self.alloc, "{{\"ok\":true,\"version\":\"{s}\",\"commit\":\"{s}\",\"remote\":{},\"tls\":{}}}", .{
                build_version, build_commit, self.auth_cfg.remote, auth.requestIsTls(self.auth_cfg, areq),
            });
            defer self.alloc.free(body);
            try req.respond(body, .{ .extra_headers = &common_headers });
            return true;
        }

        if (std.mem.eql(u8, target, "/api/events")) {
            if (method != .GET) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            try self.serveEvents(req, stream, writer);
            return false; // stream consumed
        }

        if (std.mem.eql(u8, target, "/api/approve")) {
            if (method != .POST) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return self.serveApprove(req);
        }

        if (std.mem.eql(u8, target, "/api/rpc")) {
            if (method != .POST) {
                try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                return true;
            }
            return self.serveRpc(req);
        }

        // Browsers request this on every navigation; answer 204 so the
        // console stays clean (no favicon shipped).
        if (std.mem.eql(u8, target, "/favicon.ico")) {
            try req.respond("", .{ .status = .no_content, .extra_headers = &common_headers });
            return true;
        }

        for (assets) |a| {
            if (std.mem.eql(u8, target, a.path)) {
                if (method != .GET and method != .HEAD) {
                    try req.respond("{\"error\":\"method_not_allowed\"}", .{ .status = .method_not_allowed, .extra_headers = &common_headers });
                    return true;
                }
                const hdrs: []const std.http.Header = &.{
                    .{ .name = "content-type", .value = a.mime },
                    .{ .name = "cache-control", .value = "no-store" },
                    .{ .name = "x-content-type-options", .value = "nosniff" },
                };
                try req.respond(a.body, .{ .extra_headers = hdrs });
                return true;
            }
        }

        try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
        return true;
    }

    /// Pull the headers auth looks at off the parsed head.
    fn parseAuthRequest(req: *std.http.Server.Request) auth.Request {
        var r = auth.Request{
            .method = @tagName(req.head.method),
            .path = req.head.target,
            .raw_target = req.head.target,
        };
        if (std.mem.indexOfScalar(u8, r.path, '?')) |q| r.path = r.path[0..q];
        var it = req.iterateHeaders();
        while (it.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "host")) r.host = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "origin")) r.origin = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "cookie")) r.cookie = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "authorization")) r.authorization = h.value;
            if (std.ascii.eqlIgnoreCase(h.name, "x-forwarded-proto")) r.forwarded_proto = h.value;
        }
        return r;
    }

    // ---- POST /api/rpc -----------------------------------------------------

    const MAX_BODY: usize = 1 << 20; // 1 MiB

    /// POST /api/approve {"callId":"…","allow":true|false} → 200, or 404
    /// when no such pending call (already decided / unknown id).
    fn serveApprove(self: *GuiServer, req: *std.http.Server.Request) !bool {
        const gate = self.approval orelse {
            try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
            return true;
        };
        const body_reader = req.readerExpectNone(&.{});
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        body_reader.appendRemaining(self.alloc, &body, .limited(MAX_BODY)) catch |e| switch (e) {
            error.StreamTooLong => {
                try req.respond("{\"error\":\"too_large\"}", .{ .status = .payload_too_large, .extra_headers = &common_headers });
                return true;
            },
            else => return false,
        };
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, body.items, .{}) catch {
            try req.respond("{\"error\":\"bad_json\"}", .{ .status = .bad_request, .extra_headers = &common_headers });
            return true;
        };
        defer parsed.deinit();
        var call_id: []const u8 = "";
        var allow = false;
        if (parsed.value == .object) {
            if (parsed.value.object.get("callId")) |v| {
                if (v == .string) call_id = v.string;
            }
            if (parsed.value.object.get("allow")) |v| {
                if (v == .bool) allow = v.bool;
            }
        }
        if (call_id.len == 0 or !gate.decide(call_id, allow)) {
            try req.respond("{\"error\":\"not_found\"}", .{ .status = .not_found, .extra_headers = &common_headers });
            return true;
        }
        try req.respond("{}", .{ .extra_headers = &common_headers });
        return true;
    }

    fn serveRpc(self: *GuiServer, req: *std.http.Server.Request) !bool {
        // Read the body with a hard cap so a runaway client cannot exhaust
        // memory; over the cap is a 413, not a hang.
        const body_reader = req.readerExpectNone(&.{});
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.alloc);
        body_reader.appendRemaining(self.alloc, &body, .limited(MAX_BODY)) catch |e| switch (e) {
            error.StreamTooLong => {
                try req.respond("{\"error\":\"too_large\"}", .{ .status = .payload_too_large, .extra_headers = &common_headers });
                return true;
            },
            else => return false,
        };
        // `set_approval` is a server-level command (the gate belongs to the
        // GUI, not to Rpc's stdio contract): handle it here and answer on
        // the SSE stream like any other response.
        if (self.handleServerCommand(body.items)) |id_owned| {
            defer self.alloc.free(id_owned);
            const resp = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"queued\",\"id\":\"{s}\"}}", .{id_owned});
            defer self.alloc.free(resp);
            try req.respond(resp, .{ .status = .accepted, .extra_headers = &common_headers });
            return true;
        }
        const id = self.enqueue(body.items);
        defer if (id.len > 0) self.alloc.free(id);
        const esc = jsonEscape(self.alloc, id) catch "";
        defer if (esc.len > 0) self.alloc.free(esc);
        const resp = try std.fmt.allocPrint(self.alloc, "{{\"type\":\"queued\",\"id\":\"{s}\"}}", .{esc});
        defer self.alloc.free(resp);
        try req.respond(resp, .{ .status = .accepted, .extra_headers = &common_headers });
        return true;
    }

    /// Parse just enough of the command to echo its id, then hand the line
    /// to Rpc. The response itself arrives on the SSE stream. Returns an
    /// owned string ("" when the command carries no id).
    fn enqueue(self: *GuiServer, line: []const u8) []const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return "";
        defer parsed.deinit();
        if (parsed.value != .object) return "";
        const id = parsed.value.object.get("id") orelse return "";
        if (id != .string) return "";
        if (self.rpc) |r| r.submit(line);
        return self.alloc.dupe(u8, id.string) catch "";
    }

    /// Server-level RPC commands. Returns the (owned) command id when the
    /// command was handled here, null when it should go to Rpc.
    fn handleServerCommand(self: *GuiServer, line: []const u8) ?[]const u8 {
        const parsed = std.json.parseFromSlice(std.json.Value, self.alloc, line, .{}) catch return null;
        defer parsed.deinit();
        if (parsed.value != .object) return null;
        const obj = parsed.value.object;
        const t = obj.get("type") orelse return null;
        if (t != .string) return null;
        if (!std.mem.eql(u8, t.string, "set_approval")) return null;
        const id_v = obj.get("id") orelse return null;
        if (id_v != .string) return null;
        const id = self.alloc.dupe(u8, id_v.string) catch return null;
        const gate = self.approval orelse {
            const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"set_approval\",\"success\":false,\"error\":\"approval not available\"}}", .{id}) catch return id;
            defer self.alloc.free(out);
            self.hub.publish(self.io, out);
            return id;
        };
        var enabled = false;
        if (obj.get("enabled")) |v| {
            if (v == .bool) enabled = v.bool;
        }
        gate.setEnabled(enabled);
        const out = std.fmt.allocPrint(self.alloc, "{{\"type\":\"response\",\"id\":\"{s}\",\"command\":\"set_approval\",\"success\":true,\"data\":{{\"approvalEnabled\":{}}}}}", .{ id, enabled }) catch return id;
        defer self.alloc.free(out);
        self.hub.publish(self.io, out);
        return id;
    }

    fn jsonEscape(alloc: std.mem.Allocator, s: []const u8) ![]u8 {
        var o: std.ArrayList(u8) = .empty;
        errdefer o.deinit(alloc);
        for (s) |c| switch (c) {
            '"' => try o.appendSlice(alloc, "\\\""),
            '\\' => try o.appendSlice(alloc, "\\\\"),
            '\n' => try o.appendSlice(alloc, "\\n"),
            else => {
                if (c < 0x20) {
                    try o.print(alloc, "\\u{x:0>4}", .{c});
                } else {
                    try o.append(alloc, c);
                }
            },
        };
        return o.toOwnedSlice(alloc);
    }

    // ---- GET /api/events (SSE) ---------------------------------------------

    fn serveEvents(self: *GuiServer, req: *std.http.Server.Request, stream: std.Io.net.Stream, writer: *std.Io.Writer) !void {
        _ = stream;
        _ = req;
        const io = self.io;
        const sub = self.hub.subscribe(io, null) catch return;
        defer self.hub.removeIo(io, sub);

        const out = writer;
        // Response head, written by hand (see module doc).
        out.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ncache-control: no-cache\r\nconnection: close\r\ntransfer-encoding: chunked\r\nx-content-type-options: nosniff\r\n\r\n") catch return;
        out.flush() catch return;
        if (!writeChunk(out, "retry: 1000\n\n")) return;

        const ping = sse.timeout(15_000);
        while (!self.quitting.load(.acquire)) {
            const n = sub.next(io, ping);
            switch (n) {
                .entry => |e| {
                    var hdr: [64]u8 = undefined;
                    const frame = std.fmt.bufPrint(&hdr, "id: {d}\ndata: ", .{e.seq}) catch continue;
                    if (!writeChunkParts(out, &.{ frame, e.line, "\n\n" })) return;
                },
                .timeout => {
                    if (!writeChunk(out, ": ping\n\n")) return;
                },
                .closed => break,
            }
        }
        out.writeAll("0\r\n\r\n") catch {};
        out.flush() catch {};
    }

    fn writeChunk(out: *std.Io.Writer, data: []const u8) bool {
        return writeChunkParts(out, &.{data});
    }

    fn writeChunkParts(out: *std.Io.Writer, parts: []const []const u8) bool {
        var total: usize = 0;
        for (parts) |p| total += p.len;
        var hdr: [16]u8 = undefined;
        const h = std.fmt.bufPrint(&hdr, "{x}\r\n", .{total}) catch return false;
        var vec: [16][]const u8 = undefined;
        var n: usize = 0;
        vec[n] = h;
        n += 1;
        for (parts) |p| {
            vec[n] = p;
            n += 1;
        }
        vec[n] = "\r\n";
        n += 1;
        out.writeVecAll(vec[0..n]) catch return false;
        out.flush() catch return false;
        return true;
    }
};

/// GET /api/health on `url`; true when it answers 200. Used to wait for
/// the accept loop before handing the URL to a browser.
pub fn probeHealth(io: std.Io, base_url: []const u8) bool {
    var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
    defer client.deinit();
    var url_buf: [512]u8 = undefined;
    const health_url = std.fmt.bufPrint(&url_buf, "{s}api/health", .{base_url}) catch return false;
    var body: [256]u8 = undefined;
    var out: std.Io.Writer = .fixed(&body);
    const res = client.fetch(.{
        .location = .{ .url = health_url },
        .response_writer = &out,
    }) catch return false;
    return res.status == .ok;
}

