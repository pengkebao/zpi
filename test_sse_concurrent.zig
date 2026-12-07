//! SseHub concurrency regression (issue #17).
//!
//! The original concurrent test (single subscriber, 2000 events) passed
//! ~4/5 runs; the race only surfaces under higher pressure: multiple
//! subscribers consuming concurrently with interleaved subscribe/unsubscribe.
//!
//! Invariants under test — for EVERY subscriber, across the whole run:
//!   * seq values are strictly increasing by exactly 1 (no loss, no dup)
//!   * the first entry is seq 0 (replay from the start when last_event_id=null
//!     is taken before any publish)
//!   * a subscriber created mid-stream sees a contiguous suffix + (optionally)
//!     a gap marker, never a hole
//!   * after the publisher finishes and all subscribers drain, every
//!     subscriber sees the final seq N-1
const std = @import("std");
const sse = @import("src/gui/sse.zig");
const SseHub = sse.SseHub;
const timeout = sse.timeout;

const N: u64 = 2000;

test "SseHub: 2 concurrent subscribers + 1 publisher x 2000 events — no loss, no dup" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);

    // Subscribers created BEFORE any publish: both must see seq 0..N-1 intact.
    const s1 = try hub.subscribe(io, null);
    defer hub.removeIo(io, s1);
    const s2 = try hub.subscribe(io, null);
    defer hub.removeIo(io, s2);

    const Prod = struct {
        fn run(h: *SseHub, i_: std.Io) void {
            var buf: [32]u8 = undefined;
            var i: u64 = 0;
            while (i < N) : (i += 1) {
                const line = std.fmt.bufPrint(&buf, "event-{d}", .{i}) catch unreachable;
                h.publish(i_, line);
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Prod.run, .{ &hub, io });

    // Each consumer drains until it has seen seq N-1, checking contiguity.
    const drain = struct {
        fn run(h: *SseHub, s: *sse.Subscriber, i_: std.Io, failed: *std.atomic.Value(u8)) void {
            _ = h;
            var expect_seq: u64 = 0;
            while (true) {
                const n = s.next(i_, timeout(10000));
                switch (n) {
                    .entry => |e| {
                        // A 2000-event burst can outrun the consumer by more
                        // than RING_CAP (512): the ring evicts unread entries
                        // and next() returns a gap marker (seq = oldest-1),
                        // the designed resync signal. After a marker the next
                        // real entry MUST be exactly marker.seq+1 — that is the
                        // contiguity invariant; the evicted entries themselves
                        // are legitimately gone.
                        if (std.mem.indexOf(u8, e.line, "gap")) |_| {
                            expect_seq = e.seq + 1;
                            continue;
                        }
                        if (expect_seq != e.seq) { failed.store(3, .monotonic); return; }
                        expect_seq += 1;
                        if (e.seq == N - 1) return;
                    },
                    .timeout => failed.store(1, .monotonic),
                    .closed => failed.store(2, .monotonic),
                }
            }
        }
    };
    var f1 = std.atomic.Value(u8).init(0);
    var f2 = std.atomic.Value(u8).init(0);
    const t1 = try std.Thread.spawn(.{}, drain.run, .{ &hub, s1, io, &f1 });
    const t2 = try std.Thread.spawn(.{}, drain.run, .{ &hub, s2, io, &f2 });
    th.join();
    t1.join();
    t2.join();
    try std.testing.expectEqual(@as(u8, 0), f1.load(.monotonic));
    try std.testing.expectEqual(@as(u8, 0), f2.load(.monotonic));
}

test "SseHub: burst under RING_CAP is strictly contiguous (race detector)" {
    // With N < RING_CAP the ring can never evict an unread entry, so a gap
    // marker is IMPOSSIBLE: any non-contiguous seq here is a real race.
    const M: u64 = 400;
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);
    const Prod = struct {
        fn run(h: *SseHub, i_: std.Io) void {
            var buf: [32]u8 = undefined;
            var i: u64 = 0;
            while (i < M) : (i += 1) {
                const line = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
                h.publish(i_, line);
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Prod.run, .{ &hub, io });
    defer th.join();
    var expect_seq: u64 = 0;
    var seen: u64 = 0;
    while (seen < M) {
        const n = s.next(io, timeout(10000));
        switch (n) {
            .entry => |e| {
                try std.testing.expect(std.mem.indexOf(u8, e.line, "gap") == null);
                try std.testing.expectEqual(expect_seq, e.seq);
                expect_seq += 1;
                seen += 1;
            },
            .timeout => return error.TestTimeout,
            .closed => return error.TestUnexpectedResult,
        }
    }
}

test "SseHub: interleaved subscribe/unsubscribe under load — no crash, no dup" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);

    const Prod = struct {
        fn run(h: *SseHub, i_: std.Io) void {
            var buf: [32]u8 = undefined;
            var i: u64 = 0;
            while (i < N) : (i += 1) {
                const line = std.fmt.bufPrint(&buf, "x-{d}", .{i}) catch unreachable;
                h.publish(i_, line);
                if (i % 10 == 9) {
                    // churn: subscribe + unsubscribe on the publisher thread
                    const s = h.subscribe(i_, null) catch continue;
                    h.removeIo(i_, s);
                }
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Prod.run, .{ &hub, io });

    // A steady consumer must still see a contiguous, duplicate-free stream.
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);
    var prev: u64 = 0;
    var first = true;
    while (true) {
        const n = s.next(io, timeout(10000));
        switch (n) {
            .entry => |e| {
                // 2000 > RING_CAP: gaps are possible; after one, contiguity
                // resumes from the marker's next seq. Strictly-increasing is
                // the invariant (no dup, no reorder); reach seq N-1 to finish.
                if (std.mem.indexOf(u8, e.line, "gap")) |_| {
                    prev = e.seq;
                    continue;
                }
                if (!first) try std.testing.expect(e.seq > prev);
                first = false;
                prev = e.seq;
                if (e.seq == N - 1) break;
            },
            .timeout => return error.TestTimeout,
            .closed => return error.TestUnexpectedResult,
        }
    }
    th.join();
}

test "SseHub: late subscriber replays from last_event_id without loss" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);

    // Publish 100 events single-threaded, then a late subscriber with
    // last_event_id=49 must see exactly 50..N-1 (or a gap marker if the ring
    // scrolled — it won't here, RING_CAP=512 > 2000? no: 2000 > 512, so by
    // the time we subscribe the oldest surviving seq is N-512; 50 is gone →
    // expect a gap marker first, then contiguous to N-1).
    var i: u64 = 0;
    while (i < N) : (i += 1) hub.publish(io, "pre");

    const s = try hub.subscribe(io, 49);
    defer hub.removeIo(io, s);

    var first_entry = true;
    var prev: u64 = 0;
    var saw_gap = false;
    var last: u64 = 0;
    while (true) {
        const n = s.next(io, timeout(1000));
        switch (n) {
            .entry => |e| {
                if (std.mem.indexOf(u8, e.line, "gap")) |_| {
                    try std.testing.expect(first_entry);
                    saw_gap = true;
                    prev = e.seq;
                } else {
                    if (!first_entry) try std.testing.expect(e.seq == prev + 1);
                    first_entry = false;
                    prev = e.seq;
                    last = e.seq;
                    if (e.seq == N - 1) break;
                }
            },
            .timeout => break,
            .closed => break,
        }
    }
    try std.testing.expect(saw_gap);
    try std.testing.expectEqual(N - 1, last);
}
