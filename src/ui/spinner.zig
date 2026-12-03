//! Loading spinner component.

const std = @import("std");
const builtin = @import("builtin");

/// pi's braille spinner. Needs a font with U+2800..U+28FF (every POSIX
/// terminal font; Windows Terminal's default Cascadia Mono, or its font
/// fallback).
pub const BRAILLE_FRAMES: []const []const u8 = &.{ "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" };

/// 1/8-block "loading bar" (grow, then shrink). Windows conhost's default
/// console font on zh-CN is NSimSun, which has NO braille glyphs: every
/// braille frame renders as the same .notdef box, so the spinner looks frozen
/// (and wrong). The block fill (U+258F..U+2588) IS in that font (verified
/// against the installed font's cmap table) and reads as a loading bar.
pub const BLOCK_FRAMES: []const []const u8 = &.{ "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█", "▉", "▊", "▋", "▌", "▍", "▎" };

/// Frames for this host. POSIX always renders braille. On Windows it depends
/// on the console host, not the OS: Windows Terminal (`WT_SESSION` is set)
/// renders braille; classic conhost gets the block bar. The caller measures
/// the chosen glyph with the width model — conhost's CJK font draws the
/// blocks two cells wide.
pub fn frames(braille_font: bool) []const []const u8 {
    if (builtin.os.tag != .windows) return BRAILLE_FRAMES;
    return if (braille_font) BRAILLE_FRAMES else BLOCK_FRAMES;
}

pub const Loader = struct {
    frame: usize = 0,
    running: bool = true,
    text: ?[]const u8 = null,
    frames: []const []const u8 = BRAILLE_FRAMES,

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
            self.frame = (self.frame + 1) % self.frames.len;
        }
    }

    /// Render the spinner to a buffer. Returns the rendered length.
    pub fn render(self: *const Loader, buf: []u8) usize {
        if (!self.running) return 0;
        const ch = self.frames[self.frame % self.frames.len];
        if (self.text) |t| {
            const out = std.fmt.bufPrint(buf, "\x1b[96m{s}\x1b[0m {s}", .{ ch, t }) catch return 0;
            return out.len;
        }
        const out = std.fmt.bufPrint(buf, "\x1b[96m{s}\x1b[0m", .{ch}) catch return 0;
        return out.len;
    }
};

test "frame sets are non-empty and all frames are non-empty" {
    for ([_][]const []const u8{ BRAILLE_FRAMES, BLOCK_FRAMES }) |set| {
        try std.testing.expect(set.len > 1);
        for (set) |f| try std.testing.expect(f.len > 0);
    }
}
