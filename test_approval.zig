//! Approval gate (issue #9): blocking pre_tool_call listener.
const std = @import("std");
const approval = @import("src/gui/approval.zig");
const events = @import("src/core/events.zig");

test "needsApproval: read-only tools never pause" {
    try std.testing.expect(!approval.needsApproval("read"));
    try std.testing.expect(!approval.needsApproval("grep"));
    try std.testing.expect(!approval.needsApproval("ls"));
    try std.testing.expect(!approval.needsApproval("find"));
    try std.testing.expect(approval.needsApproval("bash"));
    try std.testing.expect(approval.needsApproval("write"));
    try std.testing.expect(approval.needsApproval("edit"));
    try std.testing.expect(approval.needsApproval("some_mcp_tool"));
}

test "gate disabled → pre_tool_call passes straight through" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    var bus = events.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(gate.listener());
    const r = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "bash", .args_json = "{\"command\":\"rm -rf /\"}" } });
    try std.testing.expect(r == null);
}

const Decider = struct {
    gate: *approval.Gate,
    call_id: []const u8,
    allow: bool,
    done: bool = false,
    fn run(self: *Decider) void {
        // Wait until the gate has a pending item, then decide.
        var spins: usize = 0;
        while (spins < 200) : (spins += 1) {
            self.gate.mutex.lock(std.testing.io) catch return;
            const n = self.gate.pending.items.len;
            self.gate.mutex.unlock(std.testing.io);
            if (n > 0) break;
            std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
        }
        _ = self.gate.decide(self.call_id, self.allow);
        self.done = true;
    }
};

test "gate enabled: bash pauses until allowed, then passes" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    gate.setEnabled(true);
    var bus = events.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(gate.listener());

    var decider = Decider{ .gate = &gate, .call_id = "tc1", .allow = true };
    const th = try std.Thread.spawn(.{}, Decider.run, .{&decider});
    const r = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "bash", .call_id = "tc1", .args_json = "{}" } });
    th.join();
    try std.testing.expect(r == null);
    try std.testing.expect(decider.done);
    // nothing left pending
    try std.testing.expectEqual(@as(usize, 0), gate.pending.items.len);
}

test "gate enabled: deny returns a reason the model sees" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    gate.setEnabled(true);
    var bus = events.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(gate.listener());

    var decider = Decider{ .gate = &gate, .call_id = "tc2", .allow = false };
    const th = try std.Thread.spawn(.{}, Decider.run, .{&decider});
    const r = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "edit", .call_id = "tc2", .args_json = "{}" } });
    th.join();
    try std.testing.expect(r != null);
    try std.testing.expect(std.mem.indexOf(u8, r.?, "denied") != null);
    // the reason is allocated with bus_alloc (the testing allocator here)
    std.testing.allocator.free(r.?);
}

test "gate enabled: read-only tools do not pause" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    gate.setEnabled(true);
    var bus = events.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(gate.listener());
    const r = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "read", .args_json = "{}" } });
    try std.testing.expect(r == null);
    try std.testing.expectEqual(@as(usize, 0), gate.pending.items.len);
}

test "turning the switch off releases pending calls (allow)" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    gate.setEnabled(true);
    var bus = events.Bus.init(std.testing.allocator);
    defer bus.deinit();
    try bus.add(gate.listener());

    const Off = struct {
        fn run(g: *approval.Gate) void {
            var spins: usize = 0;
            while (spins < 200) : (spins += 1) {
                g.mutex.lock(std.testing.io) catch return;
                const n = g.pending.items.len;
                g.mutex.unlock(std.testing.io);
                if (n > 0) break;
                std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(5), .awake) catch {};
            }
            g.setEnabled(false);
        }
    };
    const th = try std.Thread.spawn(.{}, Off.run, .{&gate});
    const r = bus.emitBlocking(.{ .pre_tool_call = .{ .name = "write", .call_id = "tc3", .args_json = "{}" } });
    th.join();
    try std.testing.expect(r == null);
    try std.testing.expect(!gate.isEnabled());
}

test "decide() with an unknown callId returns false" {
    const io = std.testing.io;
    var gate = approval.Gate.init(std.testing.allocator, io);
    defer gate.deinit();
    try std.testing.expect(!gate.decide("nope", true));
}
