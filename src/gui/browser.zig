//! Open a URL in the user's default browser. Best-effort: failure is
//! never fatal (the server prints the URL regardless).
//!
//! Windows uses ShellExecuteW rather than `cmd /c start`: `start` splits
//! its argument on `&` and the GUI URL carries `?token=…` — a token that
//! happens to contain one would be truncated. ShellExecuteW takes the
//! whole string.

const std = @import("std");
const builtin = @import("builtin");

/// Returns true if a browser was launched (not that it succeeded in
/// showing the page — we cannot know that).
pub fn open(io: std.Io, url: []const u8) bool {
    if (builtin.os.tag == .windows) return openWindows(url);
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{ "open", url },
        else => &.{ "xdg-open", url },
    };
    const child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return false;
    // Detach: we do not wait on the browser.
    _ = child;
    return true;
}

fn openWindows(url: []const u8) bool {
    const k = struct {
        extern "shell32" fn ShellExecuteW(hwnd: ?*anyopaque, op: [*:0]const u16, file: [*:0]const u16, args: ?[*:0]const u16, cwd: ?[*:0]const u16, show: i32) *anyopaque;
    };
    // WTF-8 → UTF-16 (URLs are ASCII in practice; this covers the rest).
    var buf: [2048]u16 = undefined;
    const n = std.unicode.utf8ToUtf16Le(buf[0 .. buf.len - 1], url) catch return false;
    buf[n] = 0;
    const open_w = std.unicode.utf8ToUtf16LeStringLiteral("open");
    const h = k.ShellExecuteW(null, open_w, buf[0..n :0].ptr, null, null, 1); // SW_SHOWNORMAL
    return @intFromPtr(h) > 32;
}
