//! Streaming-frame benchmark: liveBlockLocked (full markdown re-render) cost
//! vs stream length, plus the full spinner-frame cost while working.
const std = @import("std");
const bench = @import("bench_fixture.zig");

fn nowNs(io: std.Io) i128 {
    return std.Io.Timestamp.now(io, .real).nanoseconds;
}

fn benchStream(alloc: std.mem.Allocator, io: std.Io, target_kb: usize) !void {
    const fixture = try bench.buildTui(alloc, io);
    defer fixture.deinit(alloc);
    const t = &fixture.t;

    // 12 finished markdown turns in the scrollback (the "rendered markdown"
    // transcript), then simulate an in-flight markdown stream of target size.
    var md_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer md_buf.deinit(alloc);
    var aw: std.Io.Writer.Allocating = .fromArrayList(alloc, &md_buf);
    defer aw.deinit();
    const w = &aw.writer;
    for (0..12) |i| {
        w.print("## 标题 {d}\n\n这是**第 {d}** 段中文内容，包含 `inline code` 和 emoji ✅。\n\n| 列一 | 列二 |\n|---|---|\n| 数据 {d} | ✅ |\n\n```zig\nconst x = {d};\n```\n\n", .{ i, i, i, i }) catch {};
    }
    const msg = try aw.toOwnedSlice();
    t.addAssistantMessage(msg);

    // streaming state: working + a markdown stream of ~target_kb bytes
    t.render_mutex.lock(io) catch return;
    t.working = true;
    const chunk = "这是**流式**第 x 段中文内容，带 `code` 与表格：\n\n| a | b |\n|---|---|\n| 1 | ✅ |\n\n";
    var fed: usize = 0;
    while (fed < target_kb * 1024) : (fed += chunk.len) {
        try t.stream_text.appendSlice(chunk);
    }
    t.render_mutex.unlock(io);

    // Cold live render (cache miss), then 10 spinner-style frames each with a
    // small append (cache invalidated every chunk like real streaming).
    var worst_live: f64 = 0;
    var sum_live: f64 = 0;
    const reps = 10;
    for (0..reps) |i| {
        t.render_mutex.lock(io) catch return;
        try t.stream_text.appendSlice(chunk);
        const t0 = nowNs(io);
        const live = t.liveBlockLocked() catch unreachable;
        _ = live;
        const ns: f64 = @floatFromInt(nowNs(io) - t0);
        sum_live += ns;
        if (ns > worst_live) worst_live = ns;
        t.render_mutex.unlock(io);
        std.debug.print("  rep {d}: {d:.2} ms\n", .{ i, ns / std.time.ns_per_ms });
    }
    const stream_kb = fed / 1024;
    std.debug.print("stream≈{d}KB: liveBlockLocked avg {d:.2} ms, worst {d:.2} ms (re-render every chunk)\n", .{
        stream_kb, sum_live / reps / std.time.ns_per_ms, worst_live / std.time.ns_per_ms,
    });

    // full spinner frame (redrawLocked with working=true, live tail in doc)
    t.render_mutex.lock(io) catch return;
    var worst_frame: f64 = 0;
    var sum_frame: f64 = 0;
    for (0..reps) |_| {
        try t.stream_text.appendSlice(chunk); // invalidate live cache per frame
        const t0 = nowNs(io);
        t.redrawLocked();
        const ns: f64 = @floatFromInt(nowNs(io) - t0);
        sum_frame += ns;
        if (ns > worst_frame) worst_frame = ns;
    }
    t.render_mutex.unlock(io);
    std.debug.print("stream≈{d}KB: spinner frame avg {d:.2} ms, worst {d:.2} ms\n\n", .{
        stream_kb, sum_frame / reps / std.time.ns_per_ms, worst_frame / std.time.ns_per_ms,
    });
}

pub fn main() !void {
    const alloc = std.heap.page_allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    bench.silenceStdout();
    try benchStream(alloc, io, 4);
    try benchStream(alloc, io, 16);
    try benchStream(alloc, io, 48);
}
