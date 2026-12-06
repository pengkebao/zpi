const std = @import("std");
const rpcmod = @import("src/core/rpc.zig");

test "escape: quotes, backslashes, control chars" {
    var out = std.array_list.Managed(u8).init(std.testing.allocator);
    defer out.deinit();
    try rpcmod.Rpc.escape(&out, "a\"b\\c\nd\te");
    try std.testing.expectEqualStrings("\"a\\\"b\\\\c\\u000Ad\\u0009e\"", out.items);
}

test "escape: unicode passthrough" {
    var out = std.array_list.Managed(u8).init(std.testing.allocator);
    defer out.deinit();
    try rpcmod.Rpc.escape(&out, "中文 ok");
    try std.testing.expectEqualStrings("\"中文 ok\"", out.items);
}

test "cmdEnum: known vs unknown mapping" {
    const E = @TypeOf(rpcmod.Rpc.cmdEnum("x"));
    const unknown: E = rpcmod.Rpc.cmdEnum("nope");
    const bogus: E = rpcmod.Rpc.cmdEnum("totally-bogus");
    try std.testing.expect(unknown == bogus);
    const prompt: E = rpcmod.Rpc.cmdEnum("prompt");
    try std.testing.expect(prompt != unknown);
}

test "cmdEnum: search_files / get_changes / revert_file mapped" {
    const E = @TypeOf(rpcmod.Rpc.cmdEnum("x"));
    const bogus: E = rpcmod.Rpc.cmdEnum("nope");
    const sf: E = rpcmod.Rpc.cmdEnum("search_files");
    const gc: E = rpcmod.Rpc.cmdEnum("get_changes");
    const rf: E = rpcmod.Rpc.cmdEnum("revert_file");
    try std.testing.expect(sf != bogus);
    try std.testing.expect(gc != bogus);
    try std.testing.expect(rf != bogus);
    try std.testing.expect(sf != gc and gc != rf and sf != rf);
}

test "fuzzyScore: subsequence, case-insensitive, no-match, empty" {
    // Empty query matches everything with score 0.
    try std.testing.expectEqual(@as(i32, 0), rpcmod.Rpc.fuzzyScore("", "anything"));
    // Exact prefix match scores low (the -10 prefix bonus) — best of all.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < 0);
    // Subsequence in order matches.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("co", "src/core.zig") >= 0);
    // Case-insensitive (also a prefix match → negative bonus).
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("CORE", "core.zig") < 0);
    // A non-prefix subsequence matches with a non-negative score.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("re", "core.zig") >= 0);
    // Out-of-order subsequence does NOT match (-1_000_000 sentinel).
    try std.testing.expectEqual(-1_000_000, rpcmod.Rpc.fuzzyScore("oc", "core.zig"));
    // Query longer than string never matches.
    try std.testing.expectEqual(-1_000_000, rpcmod.Rpc.fuzzyScore("toolong", "ab"));
    // A prefix match scores NEGATIVE (the -10 bonus) — must NOT collide with
    // the no-match sentinel.
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < 0);
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") > -1_000_000);
    // Exact match beats a longer candidate (lower score).
    try std.testing.expect(rpcmod.Rpc.fuzzyScore("core", "core.zig") < rpcmod.Rpc.fuzzyScore("core", "my/core/thing.zig"));
}
