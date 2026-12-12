//! Test root for the codemode tool (tools/codemode.zig). Lives at the src/
//! level so it can import both tools/ and js/ (a module rooted at src/tools
//! cannot import ../js).
const std = @import("std");
const codemode_tool = @import("tools/codemode.zig");
const tools = @import("tools/registry.zig");

test {
    std.testing.refAllDecls(codemode_tool);
}

test "codemode e2e: script calls the real bash tool" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    const cm = reg.find("codemode") orelse return error.CodemodeMissing;
    try std.testing.expect(cm.active);

    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg };
    const res = cm.execute(cm, "{\"code\":\"const v = await tools.bash({ command: 'echo from-bash' }); return v.trim();\",\"timeout\":10000}", &ctx);
    defer alloc.free(@constCast(res.content));
    try std.testing.expect(!res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "from-bash") != null);
}

test "codemode e2e: timeout is reported" {
    const alloc = std.testing.allocator;
    var reg = tools.Registry.init(alloc);
    defer reg.deinit();
    try tools.registerAll(&reg);

    const cm = reg.find("codemode").?;
    var ctx = tools.ExecutionContext{ .alloc = alloc, .io = std.testing.io, .cwd = ".", .registry = &reg };
    const res = cm.execute(cm, "{\"code\":\"while(true){}\",\"timeout\":150}", &ctx);
    defer alloc.free(@constCast(res.content));
    try std.testing.expect(res.is_error);
    try std.testing.expect(std.mem.indexOf(u8, res.content, "timed out") != null);
}
