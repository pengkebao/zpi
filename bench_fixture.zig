//! Shared fixture for the render benchmarks (bench_scroll / bench_stream).
//!
//! Builds the smallest live TUI: a heap model + OpenAI provider + tool
//! registry + session + TUI, with stdout silenced so redrawLocked can run
//! without a terminal. Kept in one place so a new `Config.Model` field or a
//! changed `TUI.init` signature breaks the benchmarks in exactly one spot.
const std = @import("std");
const tui = @import("src/ui/tui.zig");
const config = @import("src/core/config.zig");
const agent = @import("src/core/agent.zig");
const ai = @import("src/ai/openai.zig");
const aiprovider = @import("src/ai/provider.zig");
const tools = @import("src/tools/registry.zig");

/// Redirect fd 1 to /dev/null: redrawLocked writes frames to stdout.
pub fn silenceStdout() void {
    const fd = std.Io.Dir.openFileAbsolute(std.Io.Threaded.global_single_threaded.io(), "/dev/null", .{ .mode = .write_only }) catch return;
    _ = std.c.dup2(fd.handle, 1);
}

/// Everything a benchmark needs, owning the model strings it allocated.
pub const Fixture = struct {
    model: config.Config.Model,
    provider: ai.OpenAiProvider,
    registry: tools.Registry,
    session: agent.Session,
    t: tui.TUI,

    pub fn deinit(self: *Fixture, alloc: std.mem.Allocator) void {
        self.t.deinit();
        self.session.deinit();
        self.registry.deinit();
        self.provider.deinit();
        freeModel(alloc, &self.model);
        alloc.destroy(self);
    }
};

/// Free the strings `testModel` allocated (mirrors `Config.deinit`'s
/// per-model loop for the fields the fixture sets).
pub fn freeModel(alloc: std.mem.Allocator, m: *config.Config.Model) void {
    alloc.free(m.provider);
    alloc.free(m.id);
    alloc.free(m.name);
    alloc.free(m.base_url);
    alloc.free(m.api_key);
    alloc.free(m.api);
}

/// A minimal `Config.Model` with every string owned by `alloc`. Only the
/// fields without defaults are listed; the rest take the struct defaults,
/// so adding an optional field to Model does not break the benchmarks.
pub fn testModel(alloc: std.mem.Allocator) !config.Config.Model {
    return .{
        .provider = try alloc.dupe(u8, "test"),
        .id = try alloc.dupe(u8, "test-id"),
        .name = try alloc.dupe(u8, "test-model"),
        .base_url = try alloc.dupe(u8, "http://localhost:8080/v1"),
        .api_key = try alloc.dupe(u8, ""),
        .api = try alloc.dupe(u8, "openai-completions"),
    };
}

/// Build the TUI at 110×30 (the size the benchmarks assume). Caller owns
/// the result and must `deinit` it.
pub fn buildTui(alloc: std.mem.Allocator, io: std.Io) !*Fixture {
    const f = try alloc.create(Fixture);
    errdefer alloc.destroy(f);
    f.model = try testModel(alloc);
    errdefer freeModel(alloc, &f.model);
    f.provider = try ai.OpenAiProvider.init(alloc, io, f.model.base_url, f.model.api_key);
    errdefer f.provider.deinit();
    f.registry = tools.Registry.init(alloc);
    errdefer f.registry.deinit();
    try tools.registerAll(&f.registry);
    f.session = try agent.Session.init(alloc, io, &f.model, &f.registry, .{ .openai_completions = &f.provider }, "test");
    f.t = tui.TUI.init(io, alloc, &f.session, "test-model", "/tmp/sessions", "/tmp", null, null, .empty, null, null);
    f.t.width = 110;
    f.t.height = 30;
    return f;
}
