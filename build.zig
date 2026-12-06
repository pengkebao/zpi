const std = @import("std");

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
    // TUI header can show it. release.sh passes -Dversion=<tag> and the
    // commit/date so a bug report names a build, not just "0.1.0".
    const version = b.option([]const u8, "version", "Release version string") orelse "0.1.0";
    const commit = b.option([]const u8, "commit", "Git short sha") orelse "dev";
    const build_date = b.option([]const u8, "build-date", "Build date (YYYY-MM-DD)") orelse "";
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
