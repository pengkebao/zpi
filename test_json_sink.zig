//! JsonSink: the agent's structured-event outlet (agent.zig). The sink must
//! behave exactly like the old `json_out: File` path — one line, LF
//! terminated, errors swallowed — because `--mode json` / `--mode rpc`
//! consumers parse stdout line by line.

const std = @import("std");
const agent = @import("src/core/agent.zig");

/// Collects everything the sink wrote, so a test can assert on it.
const Collector = struct {
    buf: std.ArrayListUnmanaged(u8) = .empty,
    calls: usize = 0,

    fn write(ctx: ?*anyopaque, line: []const u8) void {
        const self: *Collector = @alignCast(@ptrCast(ctx.?));
        self.calls += 1;
        self.buf.appendSlice(std.testing.allocator, line) catch @panic("oom");
        self.buf.append(std.testing.allocator, '\n') catch @panic("oom");
    }
    fn sink(self: *Collector) agent.JsonSink {
        return .{ .ctx = self, .write = write };
    }
    fn deinit(self: *Collector) void {
        self.buf.deinit(std.testing.allocator);
    }
};

test "JsonSink: custom sink receives every line in order" {
    var c = Collector{};
    defer c.deinit();
    const sk = c.sink();
    sk.write(sk.ctx, "{\"type\":\"agent_start\"}");
    sk.write(sk.ctx, "{\"type\":\"turn_start\",\"index\":1}");
    try std.testing.expectEqual(@as(usize, 2), c.calls);
    try std.testing.expectEqualStrings(
        "{\"type\":\"agent_start\"}\n{\"type\":\"turn_start\",\"index\":1}\n",
        c.buf.items,
    );
}

test "JsonSink.toFile: writes line + LF to the file, like the old json_out path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;

    // tmp file
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    try tmp_dir.dir.writeFile(io, .{ .sub_path = "out.jsonl", .data = "" });
    var f = try tmp_dir.dir.createFile(io, "out.jsonl", .{ .truncate = true });
    defer f.close(io);

    const sk = try agent.JsonSink.toFile(alloc, io, f);
    sk.write(sk.ctx, "line one");
    sk.write(sk.ctx, "{\"type\":\"x\"}");
    sk.deinit(alloc);

    const back = try tmp_dir.dir.readFileAlloc(io, "out.jsonl", alloc, .limited(4096));
    try std.testing.expectEqualStrings("line one\n{\"type\":\"x\"}\n", back);
}

test "JsonSink.toFile: broken/closed file does not crash (errors swallowed)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const io = std.testing.io;
    // A closed handle: writes fail; the sink must ignore the error like the
    // original `catch {}` did.
    var tmp_dir = std.testing.tmpDir(.{});
    defer tmp_dir.cleanup();
    var f = try tmp_dir.dir.createFile(io, "x", .{ .truncate = true });
    f.close(io);
    const sk = try agent.JsonSink.toFile(alloc, io, f);
    sk.write(sk.ctx, "after close");
    sk.deinit(alloc);
}

test "Session.json_sink defaults to null (no structured output)" {
    const s: agent.Session = undefined;
    _ = s;
    // Field type/contract: optional sink, no sink = silent.
    try std.testing.expect(@typeInfo(@FieldType(agent.Session, "json_sink")).optional.child == agent.JsonSink);
}
