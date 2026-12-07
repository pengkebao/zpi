const std = @import("std");

/// `git describe --tags --dirty` → "v0.1.1-42-gabc1234-dirty"; no tags →
/// "0.2.0-dev-gabc1234" (the version the tree is heading to, read from
/// the site banner); not a git checkout → "dev".
fn gitDescribe(b: *std.Build) []const u8 {
    const sha = gitShortSha(b);
    const dirty = gitOutput(b, &.{ "git", "status", "--porcelain" }) catch "";
    const tag = gitOutput(b, &.{ "git", "describe", "--tags", "--abbrev=0" }) catch "";
    const suffix = if (dirty.len > 0) "-dirty" else "";
    // The version this tree is heading to (site banner), e.g. "0.2.0".
    const next = nextVersion(b);
    const bare = if (tag.len > 0 and tag[0] == 'v') tag[1..] else tag;
    // Exactly on a release tag with a clean tree → the release itself
    // ("0.1.1"); anything else is a dev build of the NEXT version, so the
    // number only ever goes up: "0.2.0-dev.15+0ec3973" (15 commits since
    // the last tag), "+dirty" when there are uncommitted changes.
    const ahead = gitOutput(b, &.{ "git", "describe", "--tags", "--long" }) catch "";
    var it = std.mem.splitScalar(u8, ahead, '-');
    _ = it.next(); // tag
    const n = it.next() orelse "0";
    if (tag.len > 0 and std.mem.eql(u8, n, "0") and suffix.len == 0 and std.mem.eql(u8, bare, next)) {
        return next;
    }
    if (tag.len > 0 and std.mem.eql(u8, n, "0")) {
        // Tagged, but the tree is dirty: still a dev build of that version.
        return std.fmt.allocPrint(b.allocator, "{s}-dev.0+{s}{s}", .{ next, sha, suffix }) catch "dev";
    }
    return std.fmt.allocPrint(b.allocator, "{s}-dev.{s}+{s}{s}", .{ next, n, sha, suffix }) catch "dev";
}

/// The version under development: the first "<major>.<minor>.<patch>" in
/// site/index.html's <noscript> banner ("zpi  v0.2.0"), else "0.0.0".
fn nextVersion(b: *std.Build) []const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    const src = std.Io.Dir.cwd().readFileAlloc(io, "site/index.html", b.allocator, .limited(1 << 20)) catch return "0.0.0";
    const marker = "zpi  v";
    const i = std.mem.indexOf(u8, src, marker) orelse return "0.0.0";
    const rest = src[i + marker.len ..];
    var end: usize = 0;
    while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
    if (end == 0) return "0.0.0";
    return src[i + marker.len .. i + marker.len + end];
}

fn gitShortSha(b: *std.Build) []const u8 {
    return gitOutput(b, &.{ "git", "rev-parse", "--short=7", "HEAD" }) catch "dev";
}

fn today(b: *std.Build) []const u8 {
    return gitOutput(b, &.{ "date", "+%Y-%m-%d" }) catch "";
}

fn gitOutput(b: *std.Build, argv: []const []const u8) ![]const u8 {
    var code: u8 = 0;
    const out = b.runAllowFail(argv, &code, .ignore) catch return error.GitFailed;
    return std.mem.trim(u8, out, " \t\r\n");
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // Ship builds stay ReleaseFast regardless of the standard option dance
    // (0.17's configurer rejects -Doptimize here); dev builds override via
    // -Doptimize=true semantics below.
    _ = optimize;
    // std.c (ioctl/poll/termios) needs libc on POSIX; the Windows console
    // API is linked automatically (kernel32) and has no libc.
    const is_windows = target.result.os.tag == .windows;
    // Version identity baked into the binary: `--version` prints it and the
    // TUI header / GUI footer show it. release.sh passes -Dversion=<tag>
    // and the commit/date explicitly. A plain `zig build` derives them from
    // git so a dev binary never masquerades as an older release again
    // (zig-out said "0.1.0" while it held 0.2.0 work, and the installed
    // 0.1.1 release looked NEWER than it).
    const version = b.option([]const u8, "version", "Release version string") orelse gitDescribe(b);
    const commit = b.option([]const u8, "commit", "Git short sha") orelse gitShortSha(b);
    const build_date = b.option([]const u8, "build-date", "Build date (YYYY-MM-DD)") orelse today(b);
    // -Dstrip=true drops debug info from the binary (Linux builds carry
    // ~20MB of it; release.sh sets this). Default off so dev builds keep
    // symbols for debugging.
    const strip = b.option(bool, "strip", "Strip debug info") orelse false;
    const opts = b.addOptions();
    opts.addOption([]const u8, "version", version);
    opts.addOption([]const u8, "commit", commit);
    opts.addOption([]const u8, "build_date", build_date);
    const root = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        // std.c (ioctl/poll/termios) needs libc on POSIX; the Windows
        // console API has no libc.
        .link_libc = !is_windows,
        .strip = strip,
    });
    root.addOptions("build_info", opts);
    if (is_windows) {
        // Console API import library (kernel32). Zig auto-adds libs for
        // `extern "kernel32"`, but the screen-buffer / VT-processing functions
        // are pulled in late, so link kernel32 explicitly for the cross target.
        root.linkSystemLibrary("kernel32", .{});
        // ShellExecuteW (zpi gui → open the browser).
        root.linkSystemLibrary("shell32", .{});
    }
    const exe = b.addExecutable(.{
        .name = "zpi",
        .root_module = root,
    });

    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);
}
