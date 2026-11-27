//! Loading spinner component.

const std = @import("std");
const builtin = @import("builtin");

// Frame sets per platform. Windows conhost's default console font is a CJK
// face (SimSun/NSimSun on zh-CN) that has NO braille glyphs: every braille
// frame renders as the same .notdef box, so the spinner looks frozen (and
// wrong). The 1/8-block fill (U+258F..U+2588) IS in the font (verified
// against the installed font's cmap table) and reads as a loading bar.
// POSIX terminal fonts have braille.
pub const SPINNER_FRAMES: []const []const u8 = if (builtin.os.tag == .windows)
    &.{ "\u{258F}", "\u{258E}", "\u{258D}", "\u{258C}", "\u{258B}", "\u{258A}", "\u{2589}", "\u{2588}", "\u{2589}", "\u{258A}", "\u{258B}", "\u{258C}", "\u{258D}", "\u{258E}" }
else
    &.{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

pub const Loader = struct {
    frame: usize = 0,
    running: bool = true,
    text: ?[]const u8 = null,

    pub fn init() Loader {
        return .{};
    }

    pub fn start(self: *Loader) void {
        self.running = true;
        self.frame = 0;
    }

    pub fn stop(self: *Loader) void {
        self.running = false;
    }

    /// Advance the spinner frame (call periodically)
    pub fn tick(self: *Loader) void {
        if (self.running) {
            self.frame = (self.frame + 1) % SPINNER_FRAMES.len;
        }
    }

    /// Render the spinner to a buffer. Returns the rendered length.
    pub fn render(self: *const Loader, buf: []u8) usize {
        if (!self.running) return 0;
        const ch = SPINNER_FRAMES[self.frame];
        if (self.text) |t| {
            const out = std.fmt.bufPrint(buf, "\x1b[96m{s}\x1b[0m {s}", .{ ch, t }) catch return 0;
            return out.len;
        }
        const out = std.fmt.bufPrint(buf, "\x1b[96m{s}\x1b[0m", .{ch}) catch return 0;
        return out.len;
    }
};
