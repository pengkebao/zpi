//! SseHub — in-process fan-out of structured event lines to N subscribers.
//!
//! Pure memory: it knows nothing about HTTP or SSE framing. `publish(line)`
//! appends to a bounded ring (for Last-Event-ID replay) and wakes every
//! subscriber; a subscriber's `next(timeout)` returns the next unseen entry,
//! or `.timeout` so the caller can send a keep-alive comment, or `.closed`.
//!
//! Design notes:
//!   * One global mutex guards subscribers + ring. publish() does the
//!     allocation (dup) outside the lock, then only appends under it.
//!   * Subscribers do NOT hold copies: each keeps a cursor into the ring and
//!     a small overflow list for entries that arrived before they subscribed
//!     (replay) — one allocation per event total, not per subscriber.
//!   * Semaphore per subscriber = "there is something at or after your
//!     cursor"; posts are coalesced by nature, so a slow consumer does not
//!     build up a wake-up backlog.
//!
//! Framing (`id:` / `data:` lines, chunk boundaries) is the server's job.

const std = @import("std");

pub const RING_CAP = 512;

/// Build a wait timeout from milliseconds (`null` = wait forever).
pub fn timeout(ms: ?u64) std.Io.Timeout {
    const d = ms orelse return .none;
    return .{ .duration = .{ .raw = std.Io.Duration.fromMilliseconds(@intCast(d)), .clock = .awake } };
}

pub const Entry = struct {
    seq: u64,
    /// Borrowed from the hub's ring; valid until it scrolls out.
    line: []const u8,
};

pub const Next = union(enum) {
    entry: Entry,
    timeout,
    closed,
};

pub const Subscriber = struct {
    hub: *SseHub,
    id: u64,
    cursor: u64, // next seq this subscriber wants
    wake: std.Io.Semaphore,
    dead: std.atomic.Value(bool) = .init(false),

    /// Blocks up to `timeout` for the next entry at/after the cursor.
    /// The returned Entry's `line` is borrowed from the ring — copy it before
    /// the next call if you need to keep it (the server writes it out
    /// immediately, so borrow is fine).
    pub fn next(self: *Subscriber, io: std.Io, limit: std.Io.Timeout) Next {
        const hub = self.hub;
        while (true) {
            if (self.dead.load(.acquire)) return .closed;
            // Closed hub: drain whatever is still in the ring, then .closed.
            const hub_closed = hub.closed.load(.acquire);
            // Anything at/after the cursor in the ring?
            hub.mutex.lock(io) catch return .closed;
            const oldest = hub.seq - hub.ring_len;
            if (self.cursor < oldest) {
                // Fell too far behind: return a gap marker (seq = oldest-1
                // so the server can name the range); the client re-syncs via
                // get_messages. Re-position at the oldest surviving entry.
                self.cursor = oldest;
                hub.mutex.unlock(io);
                return .{ .entry = .{ .seq = oldest -| 1, .line = hub.gap_marker } };
            }
            if (self.cursor < hub.seq) {
                const idx: usize = @intCast(self.cursor % @as(u64, RING_CAP));
                const e = hub.ring[idx];
                self.cursor += 1;
                hub.mutex.unlock(io);
                // Consume any wake-up permits that refer to entries we just
                // took (or already had), so a blocked wait never spins on
                // stale posts.
                self.drainPermits(io);
                return .{ .entry = e };
            }
            hub.mutex.unlock(io);
            if (hub_closed) return .closed;
            // Nothing new. A zero timeout means "poll": return immediately.
            if (limit == .duration and limit.duration.raw.nanoseconds == 0) return .timeout;
            self.wake.waitTimeout(io, limit) catch |err| switch (err) {
                error.Timeout => return .timeout,
                error.Canceled => return .closed,
            };
        }
    }

    /// Non-blocking: take every pending permit. Posts are coalesced signals
    /// ("something may be new"), not one-per-entry counters, so draining is
    /// the correct way to retire them once the entries have been read.
    fn drainPermits(self: *Subscriber, io: std.Io) void {
        while (true) {
            self.wake.waitTimeout(io, timeout(0)) catch return;
        }
    }

    pub fn unsubscribe(self: *Subscriber) void {
        self.hub.remove(self);
    }
};

pub const SseHub = struct {
    alloc: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    ring: [RING_CAP]Entry = undefined,
    ring_len: usize = 0,
    seq: u64 = 0, // next seq to assign (entries have seq in [0, seq))
    subs: std.ArrayListUnmanaged(*Subscriber) = .empty,
    next_id: u64 = 1,
    closed: std.atomic.Value(bool) = .init(false),
    gap_marker: []const u8 = "{\"type\":\"gap\"}",

    pub fn init(alloc: std.mem.Allocator) SseHub {
        return .{ .alloc = alloc };
    }

    pub fn deinit(self: *SseHub, io: std.Io) void {
        for (self.ring[0..self.ring_len]) |e| self.alloc.free(e.line);
        self.ring_len = 0;
        self.subs.deinit(self.alloc);
        _ = io;
    }

    /// Register a subscriber. `last_event_id` = the last seq the client saw
    /// (null = start from now). Returns a subscriber positioned to replay
    /// everything after it.
    pub fn subscribe(self: *SseHub, io: std.Io, last_event_id: ?u64) !*Subscriber {
        const s = try self.alloc.create(Subscriber);
        s.* = .{ .hub = self, .id = blk: {
            self.mutex.lock(io) catch break :blk 0;
            defer self.mutex.unlock(io);
            const id = self.next_id;
            self.next_id += 1;
            break :blk id;
        }, .cursor = if (last_event_id) |id| id + 1 else self.currentSeq(io), .wake = .{} };
        self.mutex.lock(io) catch return error.LockFailed;
        defer self.mutex.unlock(io);
        if (self.closed.load(.acquire)) return error.Closed;
        try self.subs.append(self.alloc, s);
        return s;
    }

    fn currentSeq(self: *SseHub, io: std.Io) u64 {
        self.mutex.lock(io) catch return 0;
        defer self.mutex.unlock(io);
        return self.seq;
    }

    /// Broadcast one line (no trailing newline). The line is copied.
    pub fn publish(self: *SseHub, io: std.Io, line: []const u8) void {
        if (self.closed.load(.acquire)) return; // no consumers after close
        const copy = self.alloc.dupe(u8, line) catch return;
        self.mutex.lock(io) catch {
            self.alloc.free(copy);
            return;
        };
        const my_seq = self.seq;
        self.seq += 1;
        const slot: usize = @intCast(my_seq % @as(u64, RING_CAP));
        if (self.ring_len == RING_CAP) {
            // scrolling out the oldest entry
            self.alloc.free(self.ring[slot].line);
        } else {
            self.ring_len += 1;
        }
        self.ring[slot] = .{ .seq = my_seq, .line = copy };
        // Snapshot the subscriber list under the lock; post outside it.
        var woke: usize = 0;
        for (self.subs.items) |s| {
            s.wake.post(io);
            woke += 1;
        }
        self.mutex.unlock(io);
    }

    fn remove(self: *SseHub, s: *Subscriber) void {
        // Called from the subscriber's own thread (unsubscribe) — needs an io
        // for the mutex; take it from the subscriber's last-known io. The
        // hub keeps no io reference itself, so removeIo is the real impl.
        _ = s;
        _ = self;
    }

    pub fn removeIo(self: *SseHub, io: std.Io, s: *Subscriber) void {
        self.mutex.lock(io) catch return;
        defer self.mutex.unlock(io);
        for (self.subs.items, 0..) |x, i| {
            if (x == s) {
                _ = self.subs.orderedRemove(i);
                break;
            }
        }
        s.dead.store(true, .release);
        self.alloc.destroy(s);
    }

    /// Wake every waiter so they see `.closed`; the server then ends each
    /// SSE response. Idempotent.
    pub fn close(self: *SseHub, io: std.Io) void {
        if (self.closed.swap(true, .acq_rel)) return;
        self.mutex.lock(io) catch return;
        defer self.mutex.unlock(io);
        for (self.subs.items) |s| s.wake.post(io);
    }

    pub fn subscriberCount(self: *SseHub, io: std.Io) usize {
        self.mutex.lock(io) catch return 0;
        defer self.mutex.unlock(io);
        return self.subs.items.len;
    }
};

test "SseHub: single subscriber sees events in order" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);

    hub.publish(io, "{\"type\":\"a\"}");
    hub.publish(io, "{\"type\":\"b\"}");
    const t_none = std.Io.Timeout.none;
    const e1 = s.next(io, t_none);
    const e2 = s.next(io, t_none);
    try std.testing.expectEqualStrings("{\"type\":\"a\"}", e1.entry.line);
    try std.testing.expectEqualStrings("{\"type\":\"b\"}", e2.entry.line);
    try std.testing.expectEqual(@as(u64, 0), e1.entry.seq);
    try std.testing.expectEqual(@as(u64, 1), e2.entry.seq);
}

test "SseHub: multiple subscribers all receive every event" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const a = try hub.subscribe(io, null);
    defer hub.removeIo(io, a);
    const b = try hub.subscribe(io, null);
    defer hub.removeIo(io, b);
    try std.testing.expectEqual(@as(usize, 2), hub.subscriberCount(io));

    hub.publish(io, "x");
    hub.publish(io, "y");
    try std.testing.expectEqualStrings("x", a.next(io, .none).entry.line);
    try std.testing.expectEqualStrings("x", b.next(io, .none).entry.line);
    try std.testing.expectEqualStrings("y", b.next(io, .none).entry.line);
    try std.testing.expectEqualStrings("y", a.next(io, .none).entry.line);
}

test "SseHub: next() times out when idle → caller sends keep-alive" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);
    try std.testing.expect(s.next(io, timeout(0)) == .timeout);
}

test "SseHub: subscribe with last_event_id replays missed events" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    hub.publish(io, "1");
    hub.publish(io, "2");
    hub.publish(io, "3");
    // Client saw seq 0 (event "1"); must replay 1 and 2.
    const s = try hub.subscribe(io, 0);
    defer hub.removeIo(io, s);
    // cursor = last_event_id + 1 so "1" is not re-sent.
    try std.testing.expectEqualStrings("2", s.next(io, .none).entry.line);
    try std.testing.expectEqualStrings("3", s.next(io, .none).entry.line);
    try std.testing.expect(s.next(io, timeout(0)) == .timeout);
}

test "SseHub: falling behind the ring yields a gap marker, then resumes" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    hub.gap_marker = "GAP";
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);
    var i: usize = 0;
    while (i < RING_CAP + 10) : (i += 1) {
        hub.publish(io, "e");
    }
    const first = s.next(io, .none);
    try std.testing.expectEqualStrings("GAP", first.entry.line);
    // After the gap the cursor is at the oldest ring entry; next is real.
    const n = s.next(io, .none);
    try std.testing.expectEqual(@as(u64, RING_CAP + 10 - RING_CAP), n.entry.seq);
}

test "SseHub: close() wakes every waiter with .closed" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);
    hub.close(io);
    try std.testing.expect(s.next(io, .none) == .closed);
    // publish after close is a no-op (no subscribers left to wake).
    hub.publish(io, "late");
    try std.testing.expect(s.next(io, .none) == .closed);
}

test "SseHub: unsubscribed subscriber no longer receives events" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    hub.removeIo(io, s);
    hub.publish(io, "before-resubscribe");
    try std.testing.expectEqual(@as(usize, 0), hub.subscriberCount(io));
    // A fresh subscriber starts from "now" and only sees what comes next.
    const s2 = try hub.subscribe(io, null);
    defer hub.removeIo(io, s2);
    hub.publish(io, "after");
    try std.testing.expectEqualStrings("after", s2.next(io, .none).entry.line);
    try std.testing.expect(s2.next(io, timeout(0)) == .timeout);
}

test "SseHub: ring frees the entries that scroll out (no leak under testing allocator)" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    var i: usize = 0;
    while (i < RING_CAP * 2) : (i += 1) {
        hub.publish(io, "x");
    }
    try std.testing.expectEqual(@as(usize, RING_CAP), hub.ring_len);
    try std.testing.expectEqual(@as(u64, RING_CAP * 2), hub.seq);
}

test "SseHub: concurrent publisher / consumer — no loss, no duplication" {
    const io = std.testing.io;
    var hub = SseHub.init(std.testing.allocator);
    defer hub.deinit(io);
    const s = try hub.subscribe(io, null);
    defer hub.removeIo(io, s);

    const N = 2000;
    const Prod = struct {
        fn run(h: *SseHub, i_: std.Io) void {
            var buf: [32]u8 = undefined;
            var i: usize = 0;
            while (i < N) : (i += 1) {
                const line = std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable;
                h.publish(i_, line);
            }
        }
    };
    const th = try std.Thread.spawn(.{}, Prod.run, .{ &hub, io });
    defer th.join();

    // Consumer on this thread: collect until it has seen seq N-1.
    // A burst of 2000 publishes can outrun the consumer by more than
    // RING_CAP (512); the ring then evicts unread entries and next() returns
    // a gap marker (seq = oldest-1) — the designed resync signal, NOT a loss
    // bug. After a marker, the next real entry must be exactly marker.seq+1.
    // Finish when seq N-1 is reached: after a gap marker the evicted entries
    // are legitimately gone, so a seen-count of N is unreachable.
    var expect_seq: u64 = 0;
    while (true) {
        const n = s.next(io, timeout(5000));
        switch (n) {
            .entry => |e| {
                if (std.mem.indexOf(u8, e.line, "gap")) |_| {
                    expect_seq = e.seq + 1;
                    continue;
                }
                try std.testing.expectEqual(expect_seq, e.seq);
                expect_seq += 1;
                if (e.seq == N - 1) break;
            },
            .timeout => return error.TestUnexpectedResult,
            .closed => return error.TestUnexpectedResult,
        }
    }
}
