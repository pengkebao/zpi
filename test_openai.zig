const std = @import("std");
const openaimod = @import("src/ai/openai.zig");
const msg = @import("src/core/message.zig");
test {
    _ = @import("src/ai/openai.zig");
}

test "buildBody user image rides as multimodal content array" {
    const alloc = std.testing.allocator;
    const io = std.Io.Threaded.global_single_threaded.io();
    var p = try openaimod.OpenAiProvider.init(alloc, io, "http://localhost", "k");
    defer p.deinit();
    const img_block = msg.ContentBlock{ .image = .{ .data = @constCast("aGk="), .mime = @constCast("image/png") } };
    const txt_block = msg.ContentBlock{ .text = "看这张图" };
    var blocks = [_]msg.ContentBlock{ txt_block, img_block };
    const msgs = [_]openaimod.OpenAiProvider.ChatMessage{.{ .role = .user, .blocks = &blocks }};
    var body = std.array_list.Managed(u8).init(alloc);
    defer body.deinit();
    try p.buildBody(&body, "m", &msgs, "", true, .off, .{}, 1024);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "\"type\":\"image_url\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "data:image/png;base64,aGk=") != null);
    try std.testing.expect(std.mem.indexOf(u8, body.items, "看这张图") != null);
    // non-vision: images dropped, text kept
    var body2 = std.array_list.Managed(u8).init(alloc);
    defer body2.deinit();
    try p.buildBody(&body2, "m", &msgs, "", false, .off, .{}, 1024);
    try std.testing.expect(std.mem.indexOf(u8, body2.items, "image_url") == null);
    try std.testing.expect(std.mem.indexOf(u8, body2.items, "看这张图") != null);
}
