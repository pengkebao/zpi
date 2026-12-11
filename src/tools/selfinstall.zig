//! `zpi --install` — self-install / self-update.
//!
//! The official installers (`install.sh` / `install.ps1`) drive curl from the
//! outside; this path lets someone who downloaded the binary by hand
//! (browser, scp, AirDrop…) finish the install without touching a script:
//!
//!   zpi --install          download the latest release, verify, install
//!   zpi --install 0.2.0    pin an exact version
//!
//! Behavior mirrors install.sh:
//!   * destination `~/.local/bin/zpi` (POSIX) / `%LOCALAPPDATA%\zpi\zpi.exe`
//!     (Windows), overridable with `ZPI_INSTALL_DIR`;
//!   * SHA256 checked against the SHA256SUMS of the SAME source, so a stale
//!     mirror can never pair a checksum with someone else's binary;
//!   * atomic replace (write sibling, rename over);
//!   * macOS: quarantine dropped + ad-hoc re-sign (arm64 Gatekeeper refuses
//!     unsigned executables);
//!   * idempotent: same version already installed → say so, exit 0; other
//!     version → update in place.
//!
//! Sources, in order: https://zpi.yumakeji.cn/dl/<version>/ (fast in CN),
//! then GitHub Releases (global fallback).
//!
//! Runs before any config load; needs no config, model, or session.

const std = @import("std");
const builtin = @import("builtin");
const platform = @import("../platform.zig");

const primary_base = "https://zpi.yumakeji.cn/dl/";
const github_base = "https://github.com/pengkebao/zpi/releases/download/v";

const sha_hex_len = 64;
/// Release binaries are ~4 MB; the cap only bounds a hostile response.
const max_binary_bytes: usize = 64 << 20;
const max_sums_bytes: usize = 4 << 10;

/// 0.17.1's std.http.Client has no timeout support (ConnectTcpOptions.timeout
/// is a TODO in std — never wired to the socket), so a hung/unreachable
/// GitHub would stall `--install` forever. This watchdog mirrors install.sh's
/// `curl --connect-timeout 10 --retry 2` roughly: a whole-run budget, then
/// die loudly. 90s is generous for the primary site and enough for one slow
/// GitHub attempt.
const install_deadline_ns: u64 = 90 * std.time.ns_per_s;

fn startWatchdog(io: std.Io) void {
    const t = std.Thread.spawn(.{}, watchdog, .{io}) catch return; // best effort
    t.detach();
}

fn watchdog(io: std.Io) void {
    io.sleep(.fromNanoseconds(install_deadline_ns), .awake) catch {};
    std.debug.print(
        "zpi install: timed out after {d}s — aborting (network too slow or unreachable)\n",
        .{install_deadline_ns / std.time.ns_per_s},
    );
    std.process.exit(1);
}


/// Entry point for `zpi --install [version]`. Returns the process exit code.
pub fn run(alloc: std.mem.Allocator, io: std.Io, environ: std.process.Environ, version_arg: ?[]const u8) u8 {
    startWatchdog(io);
    say("resolving version…");
    var version_buf: [64]u8 = undefined;
    const version = resolveVersion(io, version_arg, &version_buf) catch |e| switch (e) {
        error.NoNetwork => {
            say("cannot reach zpi.yumakeji.cn or GitHub — check your network");
            return 1;
        },
        error.BadVersion => {
            say("version must look like 0.2.0 (digits, dots, dashes)");
            return 1;
        },
    };
    sayf("version {s}", .{version});

    var target = InstallTarget.detect(alloc, environ) orelse {
        say("cannot determine the install location (set HOME / LOCALAPPDATA, or ZPI_INSTALL_DIR)");
        return 1;
    };
    defer target.deinit(alloc);
    sayf("destination {s}", .{target.dest_path});

    // Already installed?
    if (installedVersionAt(io, alloc, target.dest_path)) |existing| {
        defer alloc.free(existing);
        if (std.mem.eql(u8, existing, version)) {
            sayf("{s} is already installed at {s} — nothing to do", .{ version, target.dest_path });
            say("run 'zpi' to start");
            return 0;
        }
        sayf("updating {s} → {s}", .{ existing, version });
    }

    var client = std.http.Client{ .allocator = alloc, .io = io };
    defer std.http.Client.deinit(&client);

    const asset_name = assetName(alloc) catch return 1;
    defer alloc.free(asset_name);

    const sources = [_]struct { label: []const u8, base: []const u8 }{
        .{ .label = "zpi.yumakeji.cn", .base = primary_base },
        .{ .label = "github.com", .base = github_base },
    };

    var downloaded: ?[]u8 = null;
    for (sources) |src| {
        sayf("downloading from {s}…", .{src.label});
        downloaded = trySource(alloc, &client, src.base, version, asset_name) catch |e| switch (e) {
            error.NotFound => {
                say("   not on this source, trying the next…");
                continue;
            },
            error.ChecksumMismatch => {
                say("   checksum mismatch — trying the next source…");
                continue;
            },
            error.BadChecksums => {
                say("   malformed SHA256SUMS — trying the next source…");
                continue;
            },
            else => {
                say("   download failed — trying the next source…");
                continue;
            },
        };
        if (downloaded != null) break;
    }
    const binary = downloaded orelse {
        say("download failed from zpi.yumakeji.cn and GitHub — nothing was installed");
        return 1;
    };
    defer alloc.free(binary);

    installBinary(io, alloc, binary, target.dest_path) catch |e| {
        switch (e) {
            error.DestBusy => sayf(
                "cannot replace {s} — close running zpi sessions and retry",
                .{target.dest_path},
            ),
            error.DestPermission => sayf(
                "cannot create {s} — check permissions",
                .{dirName(target.dest_path)},
            ),
            else => sayf("cannot write {s} — check permissions", .{target.dest_path}),
        }
        return 1;
    };

    sayf("{s} installed → {s}", .{ version, target.dest_path });
    printPathHint(alloc, environ, target.install_dir);
    say("run 'zpi' to start. First time: /login to add a provider (API key), then just talk.");
    return 0;
}

/// Fetch SHA256SUMS, parse it, fetch the binary, verify. Returns the verified
/// binary bytes (caller frees) — nothing is written to disk before the hash
/// matches, so a bad source can never leave a half-installed state.
fn trySource(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    base: []const u8,
    version: []const u8,
    asset_name: []const u8,
) ![]u8 {
    const sums_url = try std.fmt.allocPrint(alloc, "{s}{s}/SHA256SUMS", .{ base, version });
    defer alloc.free(sums_url);
    const sums = try fetchLimited(alloc, client, sums_url, max_sums_bytes, true);
    defer alloc.free(sums);
    const expected_hex = expectedShaFor(sums, asset_name) orelse return error.BadChecksums;

    const bin_url = try std.fmt.allocPrint(alloc, "{s}{s}/{s}", .{ base, version, asset_name });
    defer alloc.free(bin_url);
    const binary = try fetchLimited(alloc, client, bin_url, max_binary_bytes, false);
    errdefer alloc.free(binary);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(binary, &digest, .{});
    var hex_buf: [sha_hex_len]u8 = undefined;
    _ = std.fmt.bufPrint(&hex_buf, "{x}", .{&digest}) catch unreachable;
    if (!std.mem.eql(u8, &hex_buf, expected_hex)) return error.ChecksumMismatch;
    say("   sha256 ok");
    return binary;
}

/// GET with a size cap. 404/410 → error.NotFound; anything else non-200 is an
/// error (a stale mirror returning 200 with junk is caught by the hash).
fn fetchLimited(
    alloc: std.mem.Allocator,
    client: *std.http.Client,
    url: []const u8,
    max_bytes: usize,
    not_found_ok: bool,
) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(alloc);
    errdefer aw.deinit();
    const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = &aw.writer }) catch |e| {
        aw.deinit();
        return e;
    };
    const body = aw.toOwnedSlice() catch {
        aw.deinit();
        return error.OutOfMemory;
    };
    if (body.len > max_bytes) {
        alloc.free(body);
        return error.StreamTooLong;
    }
    if (res.status == .not_found or res.status == .gone) {
        alloc.free(body);
        if (not_found_ok) return error.NotFound;
        return error.NotFound;
    }
    if (res.status != .ok) {
        alloc.free(body);
        return error.UnexpectedStatus;
    }
    return body;
}

/// `<64 hex><spaces><filename>` lines → expected hex for `asset_name`.
/// Skips blank/malformed lines; requires the filename to match exactly
/// (bounded by separator spaces), so "zpi-linux-x64" never matches "…-x64-musl".
fn expectedShaFor(sums: []const u8, asset_name: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeScalar(u8, sums, '\n');
    while (it.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len < sha_hex_len + 2) continue;
        for (line[0..sha_hex_len]) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => continue, // SUMS is published lowercase; A-F is foreign
        };
        if (line[sha_hex_len] != ' ') continue;
        const name = std.mem.trim(u8, line[sha_hex_len..], " \t");
        if (std.mem.eql(u8, name, asset_name)) return line[0..sha_hex_len];
    }
    return null;
}

/// Write beside the destination, rename over it (atomic; a running zpi keeps
/// its old inode on POSIX). macOS finishing: un-quarantine + ad-hoc sign.
fn installBinary(
    io: std.Io,
    alloc: std.mem.Allocator,
    binary: []const u8,
    dest_path: []const u8,
) !void {
    const dir_path = dirName(dest_path);
    const base_name = dest_path[dir_path.len..];
    const sibling = if (base_name.len > 0) base_name[1..] else "zpi"; // strip separator
    const tmp_name = std.fmt.allocPrint(
        alloc,
        "{s}{s}",
        .{ sibling, if (platform.is_windows) ".new" else ".install.tmp" },
    ) catch return error.InstallFailed;
    defer alloc.free(tmp_name);

    // Open the DESTINATION directory: writeFile/rename sub_paths are relative
    // to a Dir handle, not to the text of dir_path — using .cwd() would drop
    // the sibling next to the current directory instead of beside the target.
    var dest_dir: ?std.Io.Dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch null;
    if (dest_dir == null) {
        // Fresh machine: create the directory chain (e.g. ~/.local/bin), then retry.
        std.Io.Dir.cwd().createDirPath(io, dir_path) catch return error.DestPermission;
        dest_dir = std.Io.Dir.openDirAbsolute(io, dir_path, .{}) catch return error.DestPermission;
    }
    defer if (dest_dir) |*d| d.close(io);

    // Write the sibling inside the destination dir, then flip it into place.
    dest_dir.?.writeFile(io, .{
        .sub_path = tmp_name,
        .data = binary,
        .flags = .{ .permissions = if (platform.is_windows) .default_file else .fromMode(0o755) },
    }) catch |e| return switch (e) {
        error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => error.DestPermission,
        else => error.InstallFailed,
    };
    dest_dir.?.rename(tmp_name, dest_dir.?, sibling, io) catch |e| {
        dest_dir.?.deleteFile(io, tmp_name) catch {};
        return switch (e) {
            error.AccessDenied, error.FileBusy => error.DestBusy,
            else => error.InstallFailed,
        };
    };

    // macOS finishing: drop quarantine (Gatekeeper) and ad-hoc re-sign —
    // arm64 Macs refuse unsigned executables outright. install.sh does the
    // same; both steps are best-effort (a missing xattr must not fail us).
    if (builtin.os.tag == .macos) {
        const xattr_argv = [_][]const u8{ "/usr/bin/xattr", "-d", "com.apple.quarantine", dest_path };
        if (std.process.run(alloc, io, .{ .argv = &xattr_argv })) |res| {
            alloc.free(res.stdout);
            alloc.free(res.stderr);
        } else |_| {}
        const sign_argv = [_][]const u8{ "/usr/bin/codesign", "-f", "-s", "-", dest_path };
        if (std.process.run(alloc, io, .{ .argv = &sign_argv })) |res| {
            alloc.free(res.stdout);
            alloc.free(res.stderr);
        } else |_| {}
    }
}

/// "latest" → GET <primary>latest/version.txt ("0.2.0 1430818 …") and take
/// the first token; an explicit "0.2.0"/"v0.2.0" is validated and used as-is.
fn resolveVersion(io: std.Io, version_arg: ?[]const u8, buf: *[64]u8) ![]const u8 {
    const arg = version_arg orelse {
        const url = primary_base ++ "latest/version.txt";
        var client = std.http.Client{ .allocator = std.heap.page_allocator, .io = io };
        defer std.http.Client.deinit(&client);
        const body = fetchLimited(std.heap.page_allocator, &client, url, 256, true) catch return error.NoNetwork;
        defer std.heap.page_allocator.free(body);
        const line = firstToken(body) orelse return error.BadVersion;
        if (!looksLikeVersion(line)) return error.BadVersion;
        @memcpy(buf[0..line.len], line);
        return buf[0..line.len];
    };
    const v = if (arg.len > 1 and (arg[0] == 'v' or arg[0] == 'V')) arg[1..] else arg;
    if (!looksLikeVersion(v)) return error.BadVersion;
    @memcpy(buf[0..v.len], v);
    return buf[0..v.len];
}

fn looksLikeVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 32) return false;
    if (!std.ascii.isDigit(v[0])) return false; // "v" prefix already stripped
    if (v[v.len - 1] == '.') return false; // "0.2." is a typo, not a release
    var saw_digit = false;
    for (v) |c| switch (c) {
        '0'...'9' => saw_digit = true,
        '.', '-', '+', 'a'...'z', 'A'...'Z' => {},
        else => return false, // no shell metacharacters, spaces, etc.
    };
    return saw_digit;
}

/// Version at `path`, if any: run `<path> --version`, parse
/// "zpi v0.2.0 (1430818)". printVersion writes to stderr (std.debug.print),
/// so scan stdout first, then stderr. Missing file, non-executable, or
/// unrecognized output → null ("not installed here"; the install proceeds).
fn installedVersionAt(io: std.Io, alloc: std.mem.Allocator, path: []const u8) ?[]u8 {
    const argv = [_][]const u8{ path, "--version" };
    const res = std.process.run(alloc, io, .{ .argv = &argv, .stderr_limit = .limited(256), .stdout_limit = .limited(4 << 10) }) catch return null;
    defer alloc.free(res.stdout);
    defer alloc.free(res.stderr);
    const printed = if (firstTokenLine(res.stdout) != null) res.stdout else res.stderr;
    const line = firstTokenLine(printed) orelse return null;
    var it = std.mem.tokenizeAny(u8, line, " \t");
    _ = it.next() orelse return null; // "zpi"
    const v = it.next() orelse return null; // "v0.2.0"
    if (v.len < 2 or v[0] != 'v') return null;
    for (v[1..]) |c| switch (c) {
        '0'...'9', '.', '-', '+' => {},
        else => return null,
    };
    return alloc.dupe(u8, v[1..]) catch null;
}

fn printPathHint(alloc: std.mem.Allocator, environ: std.process.Environ, install_dir: []const u8) void {
    if (platform.is_windows) return; // install.ps1 / registry manage PATH
    const path_env = platform.envGetAlloc(alloc, environ, "PATH") orelse return;
    defer alloc.free(path_env);
    var it = std.mem.tokenizeScalar(u8, path_env, ':');
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry, install_dir)) return; // already on PATH
    }
    say("");
    say("zpi is not on your PATH. Add this line to ~/.zshrc (or ~/.bashrc):");
    say("");
    sayf("    export PATH=\"$PATH:{s}\"", .{install_dir});
    say("");
}

// ---- helpers ------------------------------------------------------------------

fn say(msg: []const u8) void {
    std.debug.print("zpi install: {s}\n", .{msg});
}

fn sayf(comptime fmt: []const u8, args: anytype) void {
    std.debug.print("zpi install: " ++ fmt ++ "\n", args);
}

fn firstToken(body: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, body, " \t\r\n");
    return it.next();
}

fn firstTokenLine(bytes: []const u8) ?[]const u8 {
    const nl = std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len;
    const line = std.mem.trim(u8, bytes[0..nl], " \t\r");
    return if (line.len == 0) null else line;
}

/// Release asset for the RUNNING binary's platform, e.g. "zpi-macos-arm64",
/// "zpi-linux-x64-musl", "zpi-windows-x64.exe". Compiled in, so `--install`
/// always picks the flavor matching the binary the user is running.
fn assetName(alloc: std.mem.Allocator) ![]u8 {
    const arch: []const u8 = switch (builtin.cpu.arch) {
        .aarch64 => "arm64",
        .x86_64 => "x64",
        else => return error.UnsupportedPlatform,
    };
    const tag: []const u8 = switch (builtin.os.tag) {
        .macos => "macos",
        .linux => "linux",
        .windows => "windows",
        else => return error.UnsupportedPlatform,
    };
    const suffix: []const u8 = switch (builtin.os.tag) {
        .linux => if (builtin.abi == .musl) "-musl" else "",
        .windows => ".exe",
        else => "",
    };
    return std.fmt.allocPrint(alloc, "zpi-{s}-{s}{s}", .{ tag, arch, suffix });
}

fn dirName(path: []const u8) []const u8 {
    const idx = std.mem.lastIndexOfAny(u8, path, if (platform.is_windows) "/\\" else "/") orelse
        return if (platform.is_windows) "C:\\" else "/";
    if (idx == 0) return "/";
    return path[0..idx];
}

const InstallTarget = struct {
    install_dir: []u8,
    dest_path: []u8,

    /// `ZPI_INSTALL_DIR` > Windows `%LOCALAPPDATA%\zpi` > POSIX `~/.local/bin`.
    /// Mirrors install.sh / install.ps1 defaults exactly.
    fn detect(alloc: std.mem.Allocator, environ: std.process.Environ) ?InstallTarget {
        if (platform.envGetAlloc(alloc, environ, "ZPI_INSTALL_DIR")) |dir| {
            const trimmed = trimTrailingSlashes(dir);
            const name: []const u8 = if (platform.is_windows) "zpi.exe" else "zpi";
            const sep: []const u8 = if (platform.is_windows) "\\" else "/";
            const joined = std.fmt.allocPrint(alloc, "{s}{s}{s}", .{ trimmed, sep, name }) catch {
                alloc.free(dir);
                return null;
            };
            // install_dir keeps the (possibly untrimmed) caller-provided copy.
            return .{ .install_dir = dir, .dest_path = joined };
        }
        if (platform.is_windows) {
            const local = platform.envGetAlloc(alloc, environ, "LOCALAPPDATA") orelse return null;
            defer alloc.free(local);
            const trimmed = trimTrailingSlashes(local);
            const dir = std.fmt.allocPrint(alloc, "{s}\\zpi", .{trimmed}) catch return null;
            const joined = std.fmt.allocPrint(alloc, "{s}\\zpi\\zpi.exe", .{trimmed}) catch {
                alloc.free(dir);
                return null;
            };
            return .{ .install_dir = dir, .dest_path = joined };
        }
        const home = platform.envGetAlloc(alloc, environ, "HOME") orelse return null;
        defer alloc.free(home);
        const trimmed = trimTrailingSlashes(home);
        const dir = std.fmt.allocPrint(alloc, "{s}/.local/bin", .{trimmed}) catch return null;
        const joined = std.fmt.allocPrint(alloc, "{s}/.local/bin/zpi", .{trimmed}) catch {
            alloc.free(dir);
            return null;
        };
        return .{ .install_dir = dir, .dest_path = joined };
    }

    fn deinit(self: *InstallTarget, alloc: std.mem.Allocator) void {
        alloc.free(self.install_dir);
        alloc.free(self.dest_path);
    }
};

fn trimTrailingSlashes(p: []const u8) []const u8 {
    var end = p.len;
    while (end > 1 and (p[end - 1] == '/' or (platform.is_windows and p[end - 1] == '\\'))) end -= 1;
    return p[0..end];
}

test "expectedShaFor matches the exact asset, ignores foreign lines" {
    const sums =
        "0a3e8c1362101cfb04eb5bb3d66e12804adddd18e9e50eaac4849b1403dca1e9  zpi-linux-arm64\n" ++
        "a52c66b8c666f76a415c01ef98c5de73e2c7b0abc1bc40e0496b9feaad82d499  zpi-macos-arm64\n" ++
        "86f907c6d9491b8252e9e03759744daadee699f4dc305b20d383c0923af4bc89  zpi-windows-x64.exe\n";
    const got = expectedShaFor(sums, "zpi-macos-arm64").?;
    try std.testing.expectEqualStrings("a52c66b8c666f76a415c01ef98c5de73e2c7b0abc1bc40e0496b9feaad82d499", got);
    try std.testing.expectEqualStrings(
        "0a3e8c1362101cfb04eb5bb3d66e12804adddd18e9e50eaac4849b1403dca1e9",
        expectedShaFor(sums, "zpi-linux-arm64").?,
    );
    // Exact-name matching: the musl sibling must not satisfy the plain name.
    try std.testing.expect(expectedShaFor(sums, "zpi-linux-arm64-musl") == null);
    try std.testing.expect(expectedShaFor(sums, "zpi-nonexistent") == null);
    try std.testing.expectEqualStrings(
        "86f907c6d9491b8252e9e03759744daadee699f4dc305b20d383c0923af4bc89",
        expectedShaFor(sums, "zpi-windows-x64.exe").?,
    );
}

test "looksLikeVersion rejects junk" {
    try std.testing.expect(looksLikeVersion("0.2.0"));
    try std.testing.expect(looksLikeVersion("1.0.0-rc.1+meta"));
    try std.testing.expect(looksLikeVersion("0.2.0-dev.15+0ec3973"));
    try std.testing.expect(!looksLikeVersion(""));
    try std.testing.expect(!looksLikeVersion("latest"));
    try std.testing.expect(!looksLikeVersion("0.2.0; rm -rf /"));
    try std.testing.expect(!looksLikeVersion(".2.0"));
    // A trailing dot is not a release; be conservative and reject it.
    try std.testing.expect(!looksLikeVersion("0.2."));
}

test "dirName handles posix paths" {
    try std.testing.expectEqualStrings("/home/u/.local/bin", dirName("/home/u/.local/bin/zpi"));
    try std.testing.expectEqualStrings("/", dirName("/zpi"));
}
