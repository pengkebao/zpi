const std = @import("std");
const ss = @import("src/core/session_store.zig");
test "fixture leaf chain parse" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const st = try ss.Store.open(alloc, io, "/tmp/zpi-sw/agent/sessions/--private%2Ftmp%2Fzpi-sw%2FprojA--/2026-12-09T00-00-00-000Z_cccc3333-0000-0000-0000-000000000000.jsonl");
    defer st.deinit();
    const all = try st.branchAllMessages(alloc);
    defer {
        for (all) |*m| m.deinit();
        alloc.free(all);
    }
    std.debug.print("count={d}\n", .{all.len});
    for (all) |m| {
        std.debug.print("role={s} blocks={d}\n", .{ @tagName(m.role), m.blocks.items.len });
        for (m.blocks.items) |b| switch (b) {
            .tool_result => |tr| std.debug.print("  TR id={s} content={s} err={}\n", .{ tr.tool_call_id, tr.content[0..@min(tr.content.len, 40)], tr.is_error }),
            else => {},
        };
    }
}
