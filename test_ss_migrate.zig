//! encodeCwd losslessness + legacy dir migration (issue #18).
const std = @import("std");
const ss = @import("src/core/session_store.zig");
const Store = ss.Store;
const msg = @import("src/core/message.zig");

fn headerFile(cwd: []const u8) []u8 {
    return std.fmt.allocPrint(std.testing.allocator,
        "{{\"type\":\"session\",\"version\":3,\"id\":\"t1\",\"timestamp\":\"2026-01-01T00:00:00Z\",\"cwd\":\"{s}\"}}\n",
        .{cwd}) catch unreachable;
}

test "encodeCwd: injective for tricky paths" {
    const alloc = std.testing.allocator;
    // The classic collision under the legacy scheme.
    const e1 = try Store.encodeCwd(alloc, "/a/b");
    defer alloc.free(e1);
    const e2 = try Store.encodeCwd(alloc, "/a-b");
    defer alloc.free(e2);
    try std.testing.expect(!std.mem.eql(u8, e1, e2));
    try std.testing.expectEqualStrings("a%2Fb", e1);
    try std.testing.expectEqualStrings("a-b", e2);

    // ':' and '\' are escaped too.
    const e3 = try Store.encodeCwd(alloc, "C:\\Users\\p");
    defer alloc.free(e3);
    try std.testing.expectEqualStrings("C%3A%5CUsers%5Cp", e3);
    const e4 = try Store.encodeCwd(alloc, "/a:b");
    defer alloc.free(e4);
    try std.testing.expectEqualStrings("a%3Ab", e4);

    // '%' itself is escaped FIRST, so "a%2Fb" (literal) never collides
    // with "/a/b".
    const e5 = try Store.encodeCwd(alloc, "/a%2Fb");
    defer alloc.free(e5);
    try std.testing.expectEqualStrings("a%252Fb", e5);
    try std.testing.expect(!std.mem.eql(u8, e1, e5));

    // Segments with '/' are percent-encoded (the whole point: lossless).
    const e6 = try Store.encodeCwd(alloc, "/Users/p/zpi");
    defer alloc.free(e6);
    try std.testing.expectEqualStrings("Users%2Fp%2Fzpi", e6);

    // A cwd with no separators at all: identical under both schemes.
    const e6b = try Store.encodeCwd(alloc, "/flat");
    defer alloc.free(e6b);
    try std.testing.expectEqualStrings("flat", e6b);

    // Leading separators are stripped (all of them).
    const e7 = try Store.encodeCwd(alloc, "//a//b");
    defer alloc.free(e7);
    try std.testing.expectEqualStrings("a%2F%2Fb", e7);
}


fn dirExists(io: std.Io, p: []const u8) bool {
    return if (std.Io.Dir.accessAbsolute(io, p, .{})) |_| true else |_| false;
}
fn fileExists(io: std.Io, p: []const u8) bool {
    return dirExists(io, p);
}

test "migrateLegacyDirs: renames unambiguous legacy dirs, idempotent" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const cwd = std.Io.Dir.cwd();
    const sdir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sdir);

    // 1. Movable: legacy name for cwd "<root>/x/y" is "x-y" (legacy collapsed
    //    '/' to '-'); header says the real cwd → new name "x%2Fy".
    const cwd1 = try std.fmt.allocPrint(alloc, "{s}/x/y", .{root});
    defer alloc.free(cwd1);
    const legacy1 = try std.fmt.allocPrint(alloc, "{s}/--x-y--", .{sdir});
    defer alloc.free(legacy1);
    try cwd.createDirPath(io, legacy1);
    const f1 = headerFile(cwd1);
    defer alloc.free(f1);
    const f1p = try std.fmt.allocPrint(alloc, "{s}/s1.jsonl", .{legacy1});
    defer alloc.free(f1p);
    try cwd.writeFile(io, .{ .sub_path = f1p, .data = f1 });

    // 2. Ambiguous: two sessions with DIFFERENT cwds → must be skipped.
    const cwd2a = try std.fmt.allocPrint(alloc, "{s}/p1", .{root});
    const cwd2b = try std.fmt.allocPrint(alloc, "{s}/p2", .{root});
    defer alloc.free(cwd2a);
    defer alloc.free(cwd2b);
    const legacy2 = try std.fmt.allocPrint(alloc, "{s}/--a-b--", .{sdir});
    defer alloc.free(legacy2);
    try cwd.createDirPath(io, legacy2);
    const f2a = headerFile(cwd2a);
    const f2b = headerFile(cwd2b);
    defer alloc.free(f2a);
    defer alloc.free(f2b);
    const f2ap = try std.fmt.allocPrint(alloc, "{s}/a.jsonl", .{legacy2});
    const f2bp = try std.fmt.allocPrint(alloc, "{s}/b.jsonl", .{legacy2});
    defer alloc.free(f2ap);
    defer alloc.free(f2bp);
    try cwd.writeFile(io, .{ .sub_path = f2ap, .data = f2a });
    try cwd.writeFile(io, .{ .sub_path = f2bp, .data = f2b });

    // 3. No header cwd (message-only file) → skipped.
    const legacy3 = try std.fmt.allocPrint(alloc, "{s}/--c-d--", .{sdir});
    defer alloc.free(legacy3);
    try cwd.createDirPath(io, legacy3);
    const f3p = try std.fmt.allocPrint(alloc, "{s}/n.jsonl", .{legacy3});
    defer alloc.free(f3p);
    try cwd.writeFile(io, .{ .sub_path = f3p, .data =
        "{\"type\":\"message\",\"message\":{\"role\":\"user\",\"content\":\"x\"}}\n" });

    // 4. Already-new encoding (contains '%') → untouched.
    const new4 = try std.fmt.allocPrint(alloc, "{s}/--a%2Fb--", .{sdir});
    defer alloc.free(new4);
    try cwd.createDirPath(io, new4);

    const m1 = try ss.migrateLegacyDirs(alloc, io, sdir);
    try std.testing.expectEqual(@as(u32, 1), m1.migrated);
    try std.testing.expectEqual(@as(u32, 2), m1.skipped);

    // The movable dir was renamed to its lossless encoding.
    const cwd1enc = try Store.encodeCwd(alloc, cwd1);
    defer alloc.free(cwd1enc);
    const dest1 = try std.fmt.allocPrint(alloc, "{s}/--{s}--", .{ sdir, cwd1enc });
    defer alloc.free(dest1);
    try std.testing.expect(dirExists(io, dest1));
    // Ambiguous + no-header keep their old names.
    try std.testing.expect(dirExists(io, legacy2));
    try std.testing.expect(dirExists(io, legacy3));
    // Old movable name is gone.
    try std.testing.expect(!dirExists(io, legacy1));

    // Idempotency: second pass migrates nothing. The two ambiguous/no-
    // header dirs are permanent states, so they are re-reported as skipped
    // (a standing warning) but never renamed again.
    const m2 = try ss.migrateLegacyDirs(alloc, io, sdir);
    try std.testing.expectEqual(@as(u32, 0), m2.migrated);
    try std.testing.expectEqual(@as(u32, 2), m2.skipped);
}

test "migrateLegacyDirs: target dir already exists → merge instead of skip" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const cwd = std.Io.Dir.cwd();
    const sdir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sdir);

    // The observed failure: a pre-migration binary kept writing to the
    // legacy dir while a post-migration binary had already created the
    // lossless one. The legacy dir holds the NEWEST session (+ its lock
    // files), the lossless dir the OLDER ones.
    const cwd_abs = try std.fmt.allocPrint(alloc, "{s}/x/y", .{root});
    defer alloc.free(cwd_abs);
    const enc = try Store.encodeCwd(alloc, cwd_abs);
    defer alloc.free(enc);
    const legacy = try std.fmt.allocPrint(alloc, "{s}/--x-y--", .{sdir});
    defer alloc.free(legacy);
    const target = try std.fmt.allocPrint(alloc, "{s}/--{s}--", .{ sdir, enc });
    defer alloc.free(target);
    try cwd.createDirPath(io, legacy);
    try cwd.createDirPath(io, target);

    const hdr = headerFile(cwd_abs);
    defer alloc.free(hdr);
    const old_sess = try std.fmt.allocPrint(alloc, "{s}/2026-01-01T00-00-00-000Z_old.jsonl", .{target});
    defer alloc.free(old_sess);
    const new_sess = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.jsonl", .{legacy});
    defer alloc.free(new_sess);
    const lock = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.lock", .{legacy});
    defer alloc.free(lock);
    // Same-named file on BOTH sides: must never be clobbered.
    const twin_target = try std.fmt.allocPrint(alloc, "{s}/2026-01-01T12-00-00-000Z_twin.jsonl", .{target});
    defer alloc.free(twin_target);
    const twin_legacy = try std.fmt.allocPrint(alloc, "{s}/2026-01-01T12-00-00-000Z_twin.jsonl", .{legacy});
    defer alloc.free(twin_legacy);

    try cwd.writeFile(io, .{ .sub_path = old_sess, .data = hdr });
    try cwd.writeFile(io, .{ .sub_path = twin_target, .data = "TARGET\n" });
    try cwd.writeFile(io, .{ .sub_path = new_sess, .data = hdr });
    try cwd.writeFile(io, .{ .sub_path = lock, .data = "{\"pid\":1}\n" });
    try cwd.writeFile(io, .{ .sub_path = twin_legacy, .data = "LEGACY\n" });

    const m = try ss.migrateLegacyDirs(alloc, io, sdir);
    // Partial merge: real progress (moved) AND a standing skip (the twin
    // collision could not move, so the dir survives to be re-reported).
    try std.testing.expectEqual(@as(u32, 1), m.migrated);
    try std.testing.expectEqual(@as(u32, 1), m.skipped);

    // The newest session and its lock file moved into the target dir.
    const moved_sess = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.jsonl", .{target});
    defer alloc.free(moved_sess);
    const moved_lock = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.lock", .{target});
    defer alloc.free(moved_lock);
    try std.testing.expect(fileExists(io, moved_sess));
    try std.testing.expect(fileExists(io, moved_lock));
    try std.testing.expect(!fileExists(io, new_sess));
    // The pre-existing target files are untouched.
    {
        const d = try cwd.readFileAlloc(io, twin_target, alloc, .unlimited);
        defer alloc.free(d);
        try std.testing.expectEqualStrings("TARGET\n", d);
    }
    // The colliding legacy twin stayed in the legacy dir, which survives.
    {
        const d = try cwd.readFileAlloc(io, twin_legacy, alloc, .unlimited);
        defer alloc.free(d);
        try std.testing.expectEqualStrings("LEGACY\n", d);
    }
    try std.testing.expect(dirExists(io, legacy));

    // Idempotency: the remainder is a pure collision (nothing more to move)
    // → no migration progress, reported as skipped on every startup.
    const m2 = try ss.migrateLegacyDirs(alloc, io, sdir);
    try std.testing.expectEqual(@as(u32, 0), m2.migrated);
    try std.testing.expectEqual(@as(u32, 1), m2.skipped);
    {
        const d = try cwd.readFileAlloc(io, twin_legacy, alloc, .unlimited);
        defer alloc.free(d);
        try std.testing.expectEqualStrings("LEGACY\n", d);
    }
    {
        const d = try cwd.readFileAlloc(io, twin_target, alloc, .unlimited);
        defer alloc.free(d);
        try std.testing.expectEqualStrings("TARGET\n", d);
    }
}

test "migrateLegacyDirs: target dir exists, no collisions → full merge, legacy dir removed" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const cwd = std.Io.Dir.cwd();
    const sdir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sdir);

    const cwd_abs = try std.fmt.allocPrint(alloc, "{s}/x/y", .{root});
    defer alloc.free(cwd_abs);
    const enc = try Store.encodeCwd(alloc, cwd_abs);
    defer alloc.free(enc);
    const legacy = try std.fmt.allocPrint(alloc, "{s}/--x-y--", .{sdir});
    defer alloc.free(legacy);
    const target = try std.fmt.allocPrint(alloc, "{s}/--{s}--", .{ sdir, enc });
    defer alloc.free(target);
    try cwd.createDirPath(io, legacy);
    try cwd.createDirPath(io, target);
    const hdr = headerFile(cwd_abs);
    defer alloc.free(hdr);
    const old_sess = try std.fmt.allocPrint(alloc, "{s}/2026-01-01T00-00-00-000Z_old.jsonl", .{target});
    defer alloc.free(old_sess);
    const new_sess = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.jsonl", .{legacy});
    defer alloc.free(new_sess);
    try cwd.writeFile(io, .{ .sub_path = old_sess, .data = hdr });
    try cwd.writeFile(io, .{ .sub_path = new_sess, .data = hdr });

    const m = try ss.migrateLegacyDirs(alloc, io, sdir);
    try std.testing.expectEqual(@as(u32, 1), m.migrated);
    try std.testing.expectEqual(@as(u32, 0), m.skipped);
    // Legacy dir is gone, its session lives in the target.
    try std.testing.expect(!dirExists(io, legacy));
    const moved = try std.fmt.allocPrint(alloc, "{s}/2026-01-02T00-00-00-000Z_new.jsonl", .{target});
    defer alloc.free(moved);
    try std.testing.expect(fileExists(io, moved));
    try std.testing.expect(fileExists(io, old_sess));

    // Fully idempotent: nothing left to report.
    const m2 = try ss.migrateLegacyDirs(alloc, io, sdir);
    try std.testing.expectEqual(@as(u32, 0), m2.migrated);
    try std.testing.expectEqual(@as(u32, 0), m2.skipped);
}

test "migrateLegacyDirs: missing sessions dir is a no-op, not an error" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const m = ss.migrateLegacyDirs(alloc, io, "/tmp/definitely-not-here-xyz/sessions") catch
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), m.migrated);
    try std.testing.expectEqual(@as(u32, 0), m.skipped);
}

// pi getBranchSelection: a session that never had an explicit model switch
// records no model_change, but every assistant message names the model that
// answered. latestModelChange must fall back to it — otherwise reopening such
// a session keeps whatever model was selected before the switch.
test "latestModelChange falls back to the last assistant message's provider/model" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [1024]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];
    const sess_dir = try std.fmt.allocPrint(alloc, "{s}/sessions", .{root});
    defer alloc.free(sess_dir);
    try std.Io.Dir.cwd().createDirPath(io, sess_dir);
    var st = try ss.Store.create(alloc, io, sess_dir, root, .{});
    defer st.deinit();
    // No model_change anywhere: a user message, then the assistant that
    // answered it on "p/gamma".
    var um = msg.Message.init(alloc);
    defer um.deinit();
    um.role = .user;
    try um.blocks.append(.{ .text = try alloc.dupe(u8, "hi") });
    st.recordMessage(&um);
    var am = msg.Message.init(alloc);
    defer am.deinit();
    am.role = .assistant;
    try am.blocks.append(.{ .text = try alloc.dupe(u8, "yo") });
    am.provider = try alloc.dupe(u8, "p");
    am.model_id = try alloc.dupe(u8, "gamma");
    st.recordMessage(&am);

    const mc = st.latestModelChange(alloc) orelse return error.NoFallback;
    defer {
        alloc.free(mc.provider);
        alloc.free(mc.model_id);
    }
    try std.testing.expectEqualStrings("p", mc.provider);
    try std.testing.expectEqualStrings("gamma", mc.model_id);
}
