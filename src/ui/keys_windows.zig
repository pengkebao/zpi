//! Windows console input → terminal byte stream.
//!
//! The POSIX path reads raw tty bytes (termios raw mode) and `parseKey`
//! decodes them. On Windows there is no tty byte stream: the console input
//! queue holds structured `INPUT_RECORD`s, read with `ReadConsoleInputW`
//! (NOT `ReadConsoleA` — that function takes a character buffer, not an
//! INPUT_RECORD array). This bridge converts each record into the SAME byte
//! encodings a terminal would have produced (CSI arrows, SGR mouse, \r for
//! Enter, ESC for Alt, raw UTF-8 for text), so `parseKey` is unchanged.
//!
//! Characters are taken from `KeyEvent.uChar.UnicodeChar` (UTF-16) and
//! encoded to UTF-8 here, which makes the input path independent of the
//! console code page (IME input for CJK/emoji works without CP tricks;
//! terminal.zig still forces CP 65001 for the output side and consistency).
//!
//! Input modes: raw console mode (no line buffering/echo) is set by
//! terminal.zig before reads; `ENABLE_VIRTUAL_TERMINAL_INPUT` is NOT set,
//! so we get classic KEY/MOUSE/WINDOW_BUFFER_SIZE events.

const std = @import("std");
const windows = std.os.windows;
const keys = @import("keys.zig");

// 0.17's std.os.windows has no INPUT_RECORD; define the minimum (wincon.h
// layout, Unicode variant for ReadConsoleInputW).
const COORD = extern struct {
    X: i16,
    Y: i16,
};
const CHAR_INFO = extern struct {
    UnicodeChar: u16,
    Attributes: u16,
};
const KEY_EVENT = extern struct {
    bKeyDown: c_int,
    wRepeatCount: u16,
    wVirtualKeyCode: u16,
    wVirtualScanCode: u16,
    uChar: extern union {
        AsciiChar: u8,
        UnicodeChar: u16,
    },
    dwControlKeyState: u32,
};
const MOUSE_EVENT = extern struct {
    dwMousePosition: COORD,
    dwButtonState: u32,
    dwControlKeyState: u32,
    dwEventFlags: u32,
};
const WINDOW_BUFFER_SIZE_EVENT = extern struct {
    dwSizeX: u16,
    dwSizeY: u16,
};
const INPUT_RECORD = extern struct {
    EventType: u16,
    Event: extern union {
        KeyEvent: KEY_EVENT,
        MouseEvent: MOUSE_EVENT,
        WindowBufferSizeEvent: WINDOW_BUFFER_SIZE_EVENT,
        MenuEvent: extern struct {
            dwCommandId: u32,
        },
        FocusEvent: extern struct {
            bSetFocus: c_int,
        },
    },
};

extern "kernel32" fn GetStdHandle(nStdHandle: u32) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn GetNumberOfConsoleInputEvents(hInputHandle: windows.HANDLE, lpNumberOfEvents: *u32) callconv(.winapi) c_int;
extern "kernel32" fn ReadConsoleInputW(hConsoleInput: windows.HANDLE, lpBuffer: ?*INPUT_RECORD, nNumberOfElementsToRead: u32, lpNumberOfElementsRead: *u32) callconv(.winapi) c_int;
extern "kernel32" fn Sleep(dwMilliseconds: u32) callconv(.winapi) void;
extern "kernel32" fn CreateFileW(lpFileName: [*]const u16, dwDesiredAccess: u32, dwShareMode: u32, lpSecurityAttributes: ?*const anyopaque, dwCreationDisposition: u32, dwFlagsAndAttributes: u32, hTemplateFile: ?*anyopaque) callconv(.winapi) windows.HANDLE;
extern "kernel32" fn WriteFile(hFile: windows.HANDLE, lpBuffer: *const anyopaque, nNumberOfBytesToWrite: u32, lpNumberOfBytesWritten: *u32, lpOverlapped: ?*const anyopaque) callconv(.winapi) c_int;
extern "kernel32" fn CloseHandle(hObject: windows.HANDLE) callconv(.winapi) c_int;
extern "kernel32" fn GetEnvironmentVariableA(lpEnvName: [*:0]const u8, lpEnvBuffer: ?*u8, nSize: u32) callconv(.winapi) u32;
extern "kernel32" fn GetTempPathA(nBufferLength: u32, lpBuffer: [*]u8) callconv(.winapi) u32;

// ---- debug input log (ZPI_INPUT_LOG=<path>) ----
// Appends every console INPUT_RECORD (plus the bytes it produced) so a
// doubling/dropping terminal or IME can be diagnosed from the log. Opened
// once, truncated per run; raw Win32 so no Io handle is needed.
const GENERIC_WRITE: u32 = 0x40000000; // NOTE: 0x80000000 is GENERIC_READ!
const FILE_SHARE_RW: u32 = 0x00000003;
const CREATE_ALWAYS: u32 = 2;
const FILE_ATTRIBUTE_NORMAL: u32 = 0x80;
const INVALID_HANDLE: windows.HANDLE = @ptrFromInt(@as(usize, 0xFFFFFFFFFFFFFFFF));

var dbg_handle: windows.HANDLE = INVALID_HANDLE;
var dbg_opened: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

/// Open the log at an explicit path (CREATE_ALWAYS truncates per run).
/// Split out so tests can exercise the Win32 write path without setting an
/// environment variable.
fn dbgOpenPath(path: []const u8) void {
    var w: [520]u16 = undefined;
    const used = std.unicode.utf8ToUtf16Le(w[0..], path) catch return;
    if (used + 1 > w.len) return;
    w[used] = 0;
    const h = CreateFileW(@ptrCast(@constCast(&w[0])), GENERIC_WRITE, FILE_SHARE_RW, null, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, null);
    if (h != INVALID_HANDLE) dbg_handle = h;
}

fn dbgOpen() void {
    // Off unless ZPI_INPUT_LOG=<path> is set (diagnosing console/IME input
    // quirks); the per-keystroke WriteFile is not something to pay in normal
    // use.
    var pbuf: [512]u8 = undefined;
    const size = GetEnvironmentVariableA("ZPI_INPUT_LOG", &pbuf[0], pbuf.len);
    if (size == 0 or size >= pbuf.len) return;
    dbgOpenPath(pbuf[0..size]);
}

fn appendBytes(dst: []u8, start: usize, s: []const u8) usize {
    if (start + s.len > dst.len) return start;
    @memcpy(dst[start..][0..s.len], s);
    return start + s.len;
}

fn dbgWrite(rec: *const INPUT_RECORD, tag: u8, bytes: []const u8) void {
    if (!dbg_opened.swap(true, .acq_rel)) dbgOpen();
    const h = dbg_handle;
    if (h == INVALID_HANDLE) return;
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    // Note: bufPrint writes directly at buf[n..]; just advance n by the
    // returned length (a follow-up appendBytes onto the same region would be
    // an aliasing memcpy — UB, panics in debug).
    const tagged: [4]u8 = .{ '[', tag, ']', ' ' };
    n = appendBytes(&buf, n, tagged[0..]);
    if (rec.EventType == KEY_EVENT_TYPE) {
        const ke = rec.Event.KeyEvent;
        const s = std.fmt.bufPrint(buf[n..], "key vk={X:0>4} uc={X:0>4} down={} state={X:0>8}", .{ ke.wVirtualKeyCode, ke.uChar.UnicodeChar, ke.bKeyDown, ke.dwControlKeyState }) catch return;
        n += s.len;
    } else if (rec.EventType == MOUSE_EVENT_TYPE) {
        const me = rec.Event.MouseEvent;
        const s = std.fmt.bufPrint(buf[n..], "mouse x={} y={} btn={X:0>4} flags={X:0>8}", .{ me.dwMousePosition.X, me.dwMousePosition.Y, me.dwButtonState, me.dwEventFlags }) catch return;
        n += s.len;
    } else {
        const s = std.fmt.bufPrint(buf[n..], "type={d}", .{rec.EventType}) catch return;
        n += s.len;
    }
    n = appendBytes(&buf, n, " -> ");
    for (bytes) |b| {
        const s = std.fmt.bufPrint(buf[n..], "{X:0>2}", .{b}) catch break;
        n += s.len;
    }
    n = appendBytes(&buf, n, "\n");
    var written: u32 = 0;
    _ = WriteFile(h, buf[0..n].ptr, @intCast(n), &written, null);
}

pub fn dbgClose() void {
    if (dbg_handle != INVALID_HANDLE) {
        _ = CloseHandle(dbg_handle);
        dbg_handle = INVALID_HANDLE;
        dbg_opened.store(false, .release); // re-open on TUI re-entry
    }
}

const STD_INPUT_HANDLE: u32 = 0xFFFFFFF6;

// Virtual key codes (winuser.h).
const VK_BACK: u16 = 0x08;
const VK_TAB: u16 = 0x09;
const VK_RETURN: u16 = 0x0D;
const VK_ESCAPE: u16 = 0x1B;
const VK_SPACE: u16 = 0x20;
const VK_PRIOR: u16 = 0x21; // PgUp
const VK_NEXT: u16 = 0x22; // PgDn
const VK_END: u16 = 0x23;
const VK_HOME: u16 = 0x24;
const VK_LEFT: u16 = 0x25;
const VK_UP: u16 = 0x26;
const VK_RIGHT: u16 = 0x27;
const VK_DOWN: u16 = 0x28;
const VK_INSERT: u16 = 0x2D;
const VK_DELETE: u16 = 0x2E;

const KEY_EVENT_TYPE: u16 = 1;
const MOUSE_EVENT_TYPE: u16 = 2;
const WINDOW_BUFFER_SIZE_EVENT_TYPE: u16 = 4;

const LEFT_ALT_PRESSED: u32 = 0x0001;
const RIGHT_ALT_PRESSED: u32 = 0x0002;
const LEFT_CTRL_PRESSED: u32 = 0x0008;
const RIGHT_CTRL_PRESSED: u32 = 0x0010;

// Mouse event flags (winuser.h). NOTE: MOUSE_MOVED and MOUSE_WHEELED share
// the value 0x0008 — the WHEEL/HWHEEL bits disambiguate wheel events.
const MOUSE_DOWN: u32 = 0x0001;
const MOUSE_UP: u32 = 0x0002;
const MOUSE_WHEEL: u32 = 0x0004;
const MOUSE_MOVED_OR_WHEELED: u32 = 0x0008;
const MOUSE_HWHEEL: u32 = 0x0100;
const MOUSE_HWHEELED: u32 = 0x0010;

/// A supplementary character (U+10000 and above) arrives in the input queue
/// as TWO records: a high surrogate, then a low surrogate. The high half is
/// parked here until its partner arrives (normally in the same batch).
var pending_high: u16 = 0;

/// Convert one INPUT_RECORD into terminal-style bytes. Returns the number of
/// bytes written (0 = event ignored, e.g. focus/menu, key-up, bare modifier).
fn eventToBytes(rec: *const INPUT_RECORD, out: []u8) usize {
    return switch (rec.EventType) {
        KEY_EVENT_TYPE => keyEventToBytes(rec.Event.KeyEvent, out),
        MOUSE_EVENT_TYPE => mouseEventToBytes(rec.Event.MouseEvent, out),
        WINDOW_BUFFER_SIZE_EVENT_TYPE => {
            // The run loop polls the flag; set it via the shared atomic.
            keys.winchFlag().store(true, .release);
            return 0;
        },
        else => 0,
    };
}

fn keyEventToBytes(ke: KEY_EVENT, out: []u8) usize {
    // Key-up events carry the SAME vk/uChar as the press but bKeyDown==0.
    // They must be dropped: a tty stream has one event per press, and letting
    // the release through doubles every character and every arrow key.
    // (KEY_EVENTF_KEYUP is NOT a dwControlKeyState bit — that check never
    // fired and was the cause of the doubled input.)
    if (ke.bKeyDown == 0) return 0;
    const vk = ke.wVirtualKeyCode;
    const uc = ke.uChar.UnicodeChar;
    const ctrl = ke.dwControlKeyState & (LEFT_CTRL_PRESSED | RIGHT_CTRL_PRESSED) != 0;
    const alt = ke.dwControlKeyState & (LEFT_ALT_PRESSED | RIGHT_ALT_PRESSED) != 0;

    // No character: a named key (arrows, F-keys, Delete, ...) or a bare
    // modifier press (Alt alone, vk 0x12). Resolved by virtual key code.
    if (uc == 0) {
        const seq = namedKeySeq(vk);
        if (seq.len == 0 or seq.len > out.len) return 0;
        @memcpy(out[0..seq.len], seq);
        return seq.len;
    }

    // Surrogate halves (supplementary characters are two UTF-16 units).
    if (uc >= 0xD800 and uc <= 0xDBFF) {
        pending_high = uc; // wait for the low surrogate in the next record
        return 0;
    }
    var cp: u21 = uc;
    if (uc >= 0xDC00 and uc <= 0xDFFF) {
        const hi = pending_high;
        pending_high = 0;
        if (hi == 0) return 0; // orphan low surrogate: drop
        cp = 0x10000 + ((@as(u21, hi) - 0xD800) << 10) + (@as(u21, uc) - 0xDC00);
    } else {
        pending_high = 0; // a normal char cancels a stalled high surrogate
    }

    // Control codes (Enter, Tab, Esc, Backspace, Ctrl+letter): the console
    // already put the tty control byte in UnicodeChar.
    if (cp < 0x20) {
        if (out.len < 1) return 0;
        out[0] = @intCast(cp & 0x1F);
        return 1;
    }
    if (cp == 0x7F) {
        if (out.len < 1) return 0;
        out[0] = 0x7F;
        return 1;
    }

    // Ctrl+letter that arrived as the letter itself (some layouts/IMEs):
    // the tty byte is (letter - 'a' + 1) & 0x1f.
    if (ctrl) {
        var c = cp;
        if (c >= 'A' and c <= 'Z') c += 32;
        if (c >= 'a' and c <= 'z') {
            if (out.len < 1) return 0;
            out[0] = @intCast((c - 'a' + 1) & 0x1F);
            return 1;
        }
    }

    // Alt+ASCII: ESC prefix (tty alt encoding).
    if (alt and !ctrl and cp < 0x7F) {
        if (out.len < 2) return 0;
        out[0] = 0x1B;
        out[1] = @intCast(cp);
        return 2;
    }

    // Plain text: UTF-8 encode the code point (1..4 bytes). This is the path
    // CJK/emoji input takes — the bytes flow into KeyReader.pending where
    // seqLenAt reassembles the full multi-byte character.
    var encoded: [4]u8 = undefined;
    const n = utf8Encode(cp, &encoded);
    if (n == 0 or n > out.len) return 0;
    @memcpy(out[0..n], encoded[0..n]);
    return n;
}

/// Terminal bytes for a named (non-character) key, or "" when the vk is not
/// a key this app cares about (bare modifiers, menu keys, ...).
fn namedKeySeq(vk: u16) []const u8 {
    return switch (vk) {
        0 => "",
        VK_BACK => "\x7f",
        VK_TAB => "\t",
        VK_RETURN => "\r",
        VK_ESCAPE => "\x1b",
        VK_SPACE => " ",
        VK_UP => "\x1b[A",
        VK_DOWN => "\x1b[B",
        VK_RIGHT => "\x1b[C",
        VK_LEFT => "\x1b[D",
        VK_HOME => "\x1b[H",
        VK_END => "\x1b[F",
        VK_PRIOR => "\x1b[5~",
        VK_NEXT => "\x1b[6~",
        VK_INSERT => "\x1b[2~",
        VK_DELETE => "\x1b[3~",
        0x70...0x7B => seq: {
            // F1..F12: 1~, 2~, 3~, 11~..14~ (xterm numbering).
            const idx: u8 = @intCast(vk - 0x70);
            const num: []const u8 = if (idx < 3) switch (idx) {
                0 => "1",
                1 => "2",
                else => "3",
            } else switch (idx) {
                3 => "11",
                4 => "12",
                5 => "13",
                else => "14",
            };
            var b: [8]u8 = undefined;
            break :seq std.fmt.bufPrint(&b, "\x1b[{s}~", .{num}) catch "";
        },
        else => "",
    };
}

fn mouseEventToBytes(me: MOUSE_EVENT, out: []u8) usize {
    const action = me.dwEventFlags;
    var code: u8 = 0;
    var btn: u8 = 3;
    if (action & MOUSE_WHEEL != 0) {
        // Vertical wheel: the delta sign is in the HIGH word of dwEventFlags.
        const delta: i16 = @truncate(@as(i32, @bitCast(action)) >> 16);
        code = if (delta < 0) 65 else 64; // 64 = wheel up, 65 = wheel down
        btn = 0;
    } else if (action & (MOUSE_MOVED_OR_WHEELED | MOUSE_HWHEEL) != 0) {
        if (action & (MOUSE_HWHEEL | MOUSE_HWHEELED) != 0) return 0; // horizontal wheel: the parser has no h-wheel
        code = 32; // motion
        btn = 3;
    } else if (action & MOUSE_UP != 0) {
        code = 1; // release
        btn = buttonFromState(me.dwButtonState);
    } else if (action & MOUSE_DOWN != 0) {
        code = 0; // press
        btn = buttonFromState(me.dwButtonState);
    } else {
        return 0;
    }
    // SGR mouse coordinates are 1-based; the console reports 0-based.
    // 'M' = press/motion, 'm' = release.
    const term: u8 = if (code == 1) 'm' else 'M';
    var b: [32]u8 = undefined;
    const s = std.fmt.bufPrint(&b, "\x1b[<{};{};{}{c}", .{ code | btn, me.dwMousePosition.X + 1, me.dwMousePosition.Y + 1, term }) catch return 0;
    if (s.len > out.len) return 0;
    @memcpy(out[0..s.len], s);
    return s.len;
}

fn buttonFromState(dwButtonState: u32) u8 {
    return switch (dwButtonState & 0x0007) {
        0x0001 => 0, // LEFT
        0x0002 => 1, // MIDDLE
        0x0004 => 2, // RIGHT
        else => 3,
    };
}

/// Encode a code point as UTF-8. Returns the byte count (0 = invalid).
fn utf8Encode(cp: u21, buf: *[4]u8) usize {
    if (cp < 0x80) {
        buf[0] = @intCast(cp);
        return 1;
    } else if (cp < 0x800) {
        buf[0] = @intCast(0xC0 | (cp >> 6));
        buf[1] = @intCast(0x80 | (cp & 0x3F));
        return 2;
    } else if (cp < 0x10000) {
        buf[0] = @intCast(0xE0 | (cp >> 12));
        buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[2] = @intCast(0x80 | (cp & 0x3F));
        return 3;
    } else if (cp < 0x110000) {
        buf[0] = @intCast(0xF0 | (cp >> 18));
        buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3F));
        buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3F));
        buf[3] = @intCast(0x80 | (cp & 0x3F));
        return 4;
    }
    return 0;
}

/// Wait for console input, never blocking longer than `poll_ms`; convert to
/// terminal bytes in `buf`. Returns bytes read (0 = timeout/no data). `tag`
/// labels the reader in the ZPI_INPUT_LOG log ('f' fill/main loop, 'p'
/// pollInput, 'w' watcher, 'd' drain).
pub fn readInputBytes(buf: []u8, poll_ms: u32, tag: u8) usize {
    const h = GetStdHandle(STD_INPUT_HANDLE);
    var count: u32 = 0;
    if (GetNumberOfConsoleInputEvents(h, &count) == 0) return 0;
    if (count == 0) {
        Sleep(poll_ms);
        return 0;
    }
    var records: [64]INPUT_RECORD = undefined;
    const want = @min(count, @as(u32, 64));
    var got: u32 = 0;
    if (ReadConsoleInputW(h, &records[0], want, &got) == 0) return 0;
    var out_len: usize = 0;
    for (records[0..got]) |*rec| {
        const before = out_len;
        if (out_len >= buf.len) break;
        out_len += eventToBytes(rec, buf[out_len..]);
        dbgWrite(rec, tag, buf[before..out_len]);
    }
    return out_len;
}

/// Timed read for the input watcher (the POSIX VMIN=0/VTIME=1 equivalent):
/// wait up to `timeout_ms` for input, 0 bytes on timeout.
pub fn timedRead(buf: []u8, timeout_ms: u32) usize {
    var waited: u32 = 0;
    while (waited < timeout_ms) {
        const n = readInputBytes(buf, 10, 'w');
        if (n > 0) return n;
        waited += 10;
    }
    return 0;
}

/// Blocking-ish drain used by teardown: read whatever is pending (no sleep).
pub fn drainInput(buf: []u8) usize {
    const h = GetStdHandle(STD_INPUT_HANDLE);
    var count: u32 = 0;
    if (GetNumberOfConsoleInputEvents(h, &count) == 0) return 0;
    if (count == 0) return 0;
    var records: [64]INPUT_RECORD = undefined;
    var got: u32 = 0;
    if (ReadConsoleInputW(h, &records[0], @min(count, 64), &got) == 0) return 0;
    var out_len: usize = 0;
    for (records[0..got]) |*rec| {
        const before = out_len;
        if (out_len >= buf.len) break;
        out_len += eventToBytes(rec, buf[out_len..]);
        dbgWrite(rec, 'd', buf[before..out_len]);
    }
    return out_len;
}

// ---- tests ----
// eventToBytes is pure (INPUT_RECORD → terminal bytes), so the whole input
// bridge is testable without a console.

const t = std.testing;

fn keyRec(uc: u16, vk: u16, state: u32) INPUT_RECORD {
    return .{
        .EventType = KEY_EVENT_TYPE,
        .Event = .{
            .KeyEvent = .{
                .bKeyDown = 1,
                .wRepeatCount = 1,
                .wVirtualKeyCode = vk,
                .wVirtualScanCode = 0,
                .uChar = .{ .UnicodeChar = uc },
                .dwControlKeyState = state,
            },
        },
    };
}

test "ascii char" {
    var out: [16]u8 = undefined;
    var rec = keyRec('a', 'a', 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqualSlices(u8, &[_]u8{'a'}, out[0..n]);
}

test "cjk char encodes to utf-8" {
    // 中 = U+4E2D → E4 B8 AD
    var out: [16]u8 = undefined;
    var rec = keyRec(0x4E2D, 0, 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 3), n);
    try t.expectEqualSlices(u8, &[_]u8{0xE4, 0xB8, 0xAD}, out[0..n]);
}

test "supplementary char (surrogate pair)" {
    // 😀 = U+1F600 → high D83D + low DE00 → F0 9F 98 80
    var out: [16]u8 = undefined;
    var hi = keyRec(0xD83D, 0, 0);
    try t.expectEqual(@as(usize, 0), eventToBytes(&hi, &out));
    var lo = keyRec(0xDE00, 0, 0);
    const n = eventToBytes(&lo, &out);
    try t.expectEqual(@as(usize, 4), n);
    try t.expectEqualSlices(u8, &[_]u8{0xF0, 0x9F, 0x98, 0x80}, out[0..n]);
}

test "orphan low surrogate is dropped" {
    pending_high = 0;
    var out: [16]u8 = undefined;
    var rec = keyRec(0xDE00, 0, 0);
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
}

test "stalled high surrogate cancelled by normal char" {
    pending_high = 0xD83D;
    var out: [16]u8 = undefined;
    var rec = keyRec('x', 'x', 0);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqual('x', out[0]);
    try t.expectEqual(@as(u16, 0), pending_high);
}

test "ctrl+letter arrives as control code" {
    // Console delivers Ctrl+C as UnicodeChar 3.
    var out: [16]u8 = undefined;
    var rec = keyRec(3, 3, LEFT_CTRL_PRESSED);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqual(@as(u8, 3), out[0]);
}

test "ctrl+letter arriving as the letter" {
    // Some layouts/IMEs deliver the letter with the ctrl flag.
    var out: [16]u8 = undefined;
    var rec = keyRec('c', 'c', LEFT_CTRL_PRESSED);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 1), n);
    try t.expectEqual(@as(u8, 3), out[0]); // ctrl+c
}

test "alt+letter is esc-prefixed" {
    var out: [16]u8 = undefined;
    var rec = keyRec('a', 'a', LEFT_ALT_PRESSED);
    const n = eventToBytes(&rec, &out);
    try t.expectEqual(@as(usize, 2), n);
    try t.expectEqualSlices(u8, &[_]u8{0x1B, 'a'}, out[0..n]);
}

test "enter / backspace / tab / escape" {
    var out: [16]u8 = undefined;
    var rec = keyRec(0x0D, 0x0D, 0);
    try t.expectEqualSlices(u8, &[_]u8{0x0D}, out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0x08, 0x08, 0);
    try t.expectEqualSlices(u8, &[_]u8{0x08}, out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0x09, 0x09, 0);
    try t.expectEqualSlices(u8, &[_]u8{0x09}, out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0x1B, 0x1B, 0);
    try t.expectEqualSlices(u8, &[_]u8{0x1B}, out[0..eventToBytes(&rec, &out)]);
}

test "key-up is ignored" {
    // The console reports key-up as bKeyDown==0 with the SAME vk/uChar and
    // state==0 (regression: a dwControlKeyState-based keyup test never fired
    // and every press+release pair doubled the input).
    var out: [16]u8 = undefined;
    var rec = keyRec('a', 'a', 0);
    rec.Event.KeyEvent.bKeyDown = 0;
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
    // Named keys must not double either (this was the menu fast-scroll).
    var up = keyRec(VK_DOWN, 0, 0);
    up.Event.KeyEvent.bKeyDown = 0;
    try t.expectEqual(@as(usize, 0), eventToBytes(&up, &out));
}

test "bare alt modifier press is ignored" {
    var out: [16]u8 = undefined;
    var rec = keyRec(0, 0x12, LEFT_ALT_PRESSED);
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
}

test "arrow / home / end / pgup / pgdn / delete" {
    var out: [16]u8 = undefined;
    var rec = keyRec(0, VK_UP, 0);
    try t.expectEqualSlices(u8, "\x1b[A", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_DOWN, 0);
    try t.expectEqualSlices(u8, "\x1b[B", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_RIGHT, 0);
    try t.expectEqualSlices(u8, "\x1b[C", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_LEFT, 0);
    try t.expectEqualSlices(u8, "\x1b[D", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_HOME, 0);
    try t.expectEqualSlices(u8, "\x1b[H", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_END, 0);
    try t.expectEqualSlices(u8, "\x1b[F", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_PRIOR, 0);
    try t.expectEqualSlices(u8, "\x1b[5~", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_NEXT, 0);
    try t.expectEqualSlices(u8, "\x1b[6~", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, VK_DELETE, 0);
    try t.expectEqualSlices(u8, "\x1b[3~", out[0..eventToBytes(&rec, &out)]);
}

test "f-keys" {
    var out: [16]u8 = undefined;
    var rec = keyRec(0, 0x70, 0); // F1
    try t.expectEqualSlices(u8, "\x1b[1~", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, 0x72, 0); // F3
    try t.expectEqualSlices(u8, "\x1b[3~", out[0..eventToBytes(&rec, &out)]);
    rec = keyRec(0, 0x73, 0); // F4
    try t.expectEqualSlices(u8, "\x1b[11~", out[0..eventToBytes(&rec, &out)]);
}

test "mouse press is 1-based SGR" {
    var out: [32]u8 = undefined;
    var rec: INPUT_RECORD = .{
        .EventType = MOUSE_EVENT_TYPE,
        .Event = .{
            .MouseEvent = .{
                .dwMousePosition = .{ .X = 9, .Y = 4 }, // 0-based
                .dwButtonState = 0x0001, // LEFT
                .dwControlKeyState = 0,
                .dwEventFlags = MOUSE_DOWN,
            },
        },
    };
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<0;10;5M", out[0..n]);
}

test "mouse release is 1-based SGR m" {
    var out: [32]u8 = undefined;
    var rec: INPUT_RECORD = .{
        .EventType = MOUSE_EVENT_TYPE,
        .Event = .{
            .MouseEvent = .{
                .dwMousePosition = .{ .X = 9, .Y = 4 },
                .dwButtonState = 0x0001,
                .dwControlKeyState = 0,
                .dwEventFlags = MOUSE_UP,
            },
        },
    };
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<1;10;5m", out[0..n]);
}

test "wheel up / down by delta sign" {
    var out: [32]u8 = undefined;
    var rec: INPUT_RECORD = .{
        .EventType = MOUSE_EVENT_TYPE,
        .Event = .{
            .MouseEvent = .{
                .dwMousePosition = .{ .X = 0, .Y = 0 },
                .dwButtonState = 0,
                .dwControlKeyState = 0,
                // MOUSE_WHEELED | MOUSE_WHEEL, delta +120 in the high word.
                .dwEventFlags = (MOUSE_MOVED_OR_WHEELED | MOUSE_WHEEL) | (@as(u32, 120) << 16),
            },
        },
    };
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<64;1;1M", out[0..n]);
    // delta -120 → down.
    rec.Event.MouseEvent.dwEventFlags = (MOUSE_MOVED_OR_WHEELED | MOUSE_WHEEL) | (@as(u32, @as(u16, @bitCast(@as(i16, -120)))) << 16);
    const n2 = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<65;1;1M", out[0..n2]);
}

test "mouse move is motion SGR" {
    var out: [32]u8 = undefined;
    var rec: INPUT_RECORD = .{
        .EventType = MOUSE_EVENT_TYPE,
        .Event = .{
            .MouseEvent = .{
                .dwMousePosition = .{ .X = 3, .Y = 2 },
                .dwButtonState = 0,
                .dwControlKeyState = 0,
                .dwEventFlags = MOUSE_MOVED_OR_WHEELED,
            },
        },
    };
    const n = eventToBytes(&rec, &out);
    try t.expectEqualSlices(u8, "\x1b[<35;4;3M", out[0..n]);
}

test "dbg log opens and writes a line" {
    // Exercises the real Win32 path: open a log file and write one line.
    // Catches access-flag regressions (the 0x80000000-is-READ bug) at test
    // time, not user time.
    var pbuf: [300]u8 = undefined;
    const tlen = GetTempPathA(260, @ptrCast(&pbuf[0]));
    try t.expect(tlen != 0);
    var base = tlen - 1; // exclude the null
    if (base > 0 and pbuf[base - 1] != 0x5C) {
        pbuf[base] = 0x5C;
        base += 1;
    }
    const suffix: []const u8 = "zpi-test-in.log";
    @memcpy(pbuf[base..][0..suffix.len], suffix);
    dbg_opened.store(false, .release);
    dbgOpenPath(pbuf[0..base + suffix.len]);
    try t.expect(dbg_handle != INVALID_HANDLE);
    var rec = keyRec('a', 'a', 0);
    dbgWrite(&rec, 'f', &[_]u8{'a'});
    dbgClose();
    dbg_opened.store(false, .release);
}

test "window buffer size event sets the winch flag" {
    keys.winchFlag().store(false, .release);
    var rec: INPUT_RECORD = .{
        .EventType = WINDOW_BUFFER_SIZE_EVENT_TYPE,
        .Event = .{
            .WindowBufferSizeEvent = .{ .dwSizeX = 120, .dwSizeY = 40 },
        },
    };
    var out: [4]u8 = undefined;
    try t.expectEqual(@as(usize, 0), eventToBytes(&rec, &out));
    try t.expect(keys.winchFlag().load(.acquire));
    keys.winchFlag().store(false, .release);
}
