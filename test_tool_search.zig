//! Unit tests for `tool_search` (BM25 discovery over codemode/deferred MCP
//! tools). The end-to-end path — a real stdio server, tool_search
//! auto-activation, the loaded tool declared on the next request — is covered
//! by the E2E harness (`/tmp/mcp-echo-e2e.js`).

const std = @import("std");
const tools = @import("src/tools/registry.zig");
const tool_search = @import("src/tools/tool_search.zig");

fn noopExecute(_: *const tools.Tool, _: []const u8, _: *tools.ExecutionContext) tools.ToolResult {
    return .{ .content = "", .is_error = false };
}

test "isSearchable: codemode and deferred only" {
    try std.testing.expect(tool_search.isSearchable("codemode"));
    try std.testing.expect(tool_search.isSearchable("deferred"));
    try std.testing.expect(!tool_search.isSearchable("direct"));
    try std.testing.expect(!tool_search.isSearchable("hidden"));
    try std.testing.expect(!tool_search.isSearchable("model-only"));
}

test "searchAndLoad activates only the matched searchable tools" {
    var registry = tools.Registry.init(std.testing.allocator);
    defer registry.deinit();
    try registry.register(.{ .name = "read", .description = "read files", .parameters_json = "{}", .execute = noopExecute, .active = true });
    try registry.register(.{ .name = "mcp__w__current", .description = "Current weather for a city", .parameters_json = "{}", .execute = noopExecute, .exposure = "deferred", .active = false });
    try registry.register(.{ .name = "mcp__w__forecast", .description = "Weather forecast for several days", .parameters_json = "{}", .execute = noopExecute, .exposure = "deferred", .active = false });
    try registry.register(.{ .name = "mcp__kb__search", .description = "Search the knowledge base", .parameters_json = "{}", .execute = noopExecute, .exposure = "codemode", .active = false });

    tool_search.setGlobal(&registry);
    defer tool_search.setGlobal(null);

    const matches = try tool_search.searchAndLoad(&registry, std.testing.allocator, "weather", 8);
    defer std.testing.allocator.free(matches);
    try std.testing.expectEqual(@as(usize, 2), matches.len);
    try std.testing.expect(registry.find("mcp__w__current").?.active);
    try std.testing.expect(registry.find("mcp__w__forecast").?.active);
    // Not matched: stays inactive and undeclared.
    try std.testing.expect(!registry.find("mcp__kb__search").?.active);
}

test "tool_search result: first sentence, capped" {
    // A description whose first sentence is short and whose tail is long.
    const long_tail = comptime blk: {
        var s: []const u8 = "";
        for (0..40) |_| s = s ++ "Current weather for a city. ";
        break :blk s ++ "Trailing detail that must not reach the result.";
    };
    var registry = tools.Registry.init(std.testing.allocator);
    defer registry.deinit();
    try tool_search.registerToolSearch(&registry);
    try registry.register(.{
        .name = "mcp__w__current",
        .description = "Current weather for a city. " ++ long_tail,
        .parameters_json = "{}",
        .execute = noopExecute,
        .exposure = "deferred",
        .active = false,
    });
    _ = registry.setActive("tool_search", true);
    tool_search.setGlobal(&registry);
    defer tool_search.setGlobal(null);

    var ctx = tools.ExecutionContext{ .alloc = std.testing.allocator, .io = std.testing.io, .cwd = "/tmp" };
    const res = tool_search.runQuery(&registry, "{\"query\":\"weather\"}", &ctx);
    defer std.testing.allocator.free(@constCast(res.content));
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "Loaded 1 tool.") != null);
    // Exactly one sentence: the repeated trailing text is cut.
    try std.testing.expect(std.mem.indexOf(u8, res.content, "- mcp__w__current: Current weather for a city.") != null);
    const repeats = std.mem.count(u8, res.content, "Current weather");
    try std.testing.expectEqual(@as(usize, 1), repeats);
    try std.testing.expect(registry.find("mcp__w__current").?.active);
}
