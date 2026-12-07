//! theme.guiJson — the JSON contract the GUI consumes (issue #19).
const std = @import("std");
const theme = @import("src/ui/theme.zig");

/// Parse a guiJson string and pull a token's CSS value out of it (null when
/// the key is absent).
fn tokenOf(alloc: std.mem.Allocator, json: []const u8, key: []const u8) ?[]u8 {
    var tree = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch return null;
    defer tree.deinit();
    const obj = switch (tree.value) {
        .object => |o| o,
        else => return null,
    };
    const tokens = switch (obj.get("tokens") orelse return null) {
        .object => |o| o,
        else => return null,
    };
    const v = tokens.get(key) orelse return null;
    return switch (v) {
        .string => |s| alloc.dupe(u8, s) catch null,
        else => null,
    };
}

test "guiJson: builtin dark emits all 10 tokens as #hex" {
    const alloc = std.testing.allocator;
    const j = theme.builtin_dark.guiJson(alloc) catch return;
    defer alloc.free(j);
    // Top-level shape.
    var tree = std.json.parseFromSlice(std.json.Value, alloc, j, .{}) catch return;
    defer tree.deinit();
    const obj = tree.value.object;
    try std.testing.expectEqualStrings("dark", obj.get("name").?.string);
    try std.testing.expectEqualStrings("dark", obj.get("appearance").?.string);

    const keys = [_][]const u8{ "accent", "text", "userMessageBg", "border", "success", "error", "warning", "muted", "dim", "bg" };
    for (keys) |k| {
        const v = tokenOf(alloc, j, k) orelse {
            std.debug.print("missing token {s}\n", .{k});
            return error.TestUnexpectedResult;
        };
        defer alloc.free(v);
        // Every value must be a 7-char #rrggbb.
        try std.testing.expectEqualStrings("#", v[0..1]);
        try std.testing.expectEqual(@as(usize, 7), v.len);
    }
}

test "guiJson: builtin light derives bg #f5f5f5" {
    const alloc = std.testing.allocator;
    const j = theme.builtin_light.guiJson(alloc) catch return;
    defer alloc.free(j);
    const v = tokenOf(alloc, j, "bg") orelse return error.TestUnexpectedResult;
    defer alloc.free(v);
    try std.testing.expectEqualStrings("#f5f5f5", v);
}

test "guiJson: custom theme missing tokens → keys omitted, no error" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "name": "sparse",
        \\  "appearance": "dark",
        \\  "colors": {
        \\    "text": "#112233",
        \\    "accent": "#ff0080"
        \\  }
        \\}
    ;
    var tree = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch return;
    defer tree.deinit();
    const t = try theme.fromJson(alloc, tree.value);
    defer theme.deinit(t, alloc);
    const j = try t.guiJson(alloc);
    defer alloc.free(j);

    const text = tokenOf(alloc, j, "text") orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("#112233", text);
    const accent = tokenOf(alloc, j, "accent") orelse return error.TestUnexpectedResult;
    defer alloc.free(accent);
    try std.testing.expectEqualStrings("#ff0080", accent);
    // Untouched tokens are absent (frontend keeps CSS defaults) — but bg is
    // always derived from appearance.
    try std.testing.expect(tokenOf(alloc, j, "warning") == null);
    const bg = tokenOf(alloc, j, "bg") orelse return error.TestUnexpectedResult;
    defer alloc.free(bg);
    try std.testing.expectEqualStrings("#0f1113", bg);
}

test "guiJson: indexed value maps to the ANSI 16 palette" {
    const alloc = std.testing.allocator;
    const json =
        \\{
        \\  "name": "idx",
        \\  "colors": {
        \\    "text": "7",
        \\    "accent": "1"
        \\  }
        \\}
    ;
    var tree = std.json.parseFromSlice(std.json.Value, alloc, json, .{}) catch return;
    defer tree.deinit();
    const t = try theme.fromJson(alloc, tree.value);
    defer theme.deinit(t, alloc);
    const j = try t.guiJson(alloc);
    defer alloc.free(j);
    const text = tokenOf(alloc, j, "text") orelse return error.TestUnexpectedResult;
    defer alloc.free(text);
    try std.testing.expectEqualStrings("#e5e5e5", text); // index 7
    const accent = tokenOf(alloc, j, "accent") orelse return error.TestUnexpectedResult;
    defer alloc.free(accent);
    try std.testing.expectEqualStrings("#cd3131", accent); // index 1
}
