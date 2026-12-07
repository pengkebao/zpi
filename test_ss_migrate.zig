//! encodeCwd losslessness + legacy dir migration (issue #18).
const std = @import("std");
const ss = @import("src/core/session_store.zig");
const Store = ss.Store;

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

test "migrateLegacyDirs: missing sessions dir is a no-op, not an error" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    const m = ss.migrateLegacyDirs(alloc, io, "/tmp/definitely-not-here-xyz/sessions") catch
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 0), m.migrated);
    try std.testing.expectEqual(@as(u32, 0), m.skipped);
}
