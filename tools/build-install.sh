#!/bin/sh
# Build + install zpi to ~/.local/bin.
#
# The rm-before-cp and re-sign are NOT optional: overwriting an existing
# file keeps its inode, and macOS taskgated caches the code signature per
# inode — a content change under the same inode makes the kernel kill the
# process with SIGKILL ("Code Signature Invalid") on exec, intermittently.
set -e
# Run from the repo root (the script lives in tools/). The old `cd
# "$(dirname "$0")"` landed IN tools/, where `zig build` finds no build.zig
# and the git/sed probes below read the wrong tree.
cd "$(dirname "$0")/.."
# Pass the git stamp explicitly. build.zig derives it when omitted, but Zig
# caches the build script's run on declared inputs, so right after a bare
# `git commit` a cached zig-out would still say "<old sha>-dirty". An explicit
# -Dversion is an input and always lands in the binary (same route
# release.sh takes). Tagged + clean → the tag itself; else "<next>-dev.<n>+<sha>".
git_stamp() {
  tag=$(git describe --tags --abbrev=0 2>/dev/null)
  next=$(sed -n 's/.*zpi  v\([0-9][0-9.]*\).*/\1/p' site/index.html | head -1)
  sha=$(git rev-parse --short=7 HEAD)
  # `grep -q` exits 1 on a clean tree; under `set -e` that would abort the
  # function right here and `$(git_stamp)` would expand to "".
  dirty=$(git status --porcelain | grep -q . && echo -dirty || true)
  n=$(git describe --tags --long 2>/dev/null | cut -d- -f2 || true)
  if [ -z "$tag" ]; then echo "${next:-0.0.0}-dev.0+$sha$dirty";
  elif [ "$n" = "0" ] && [ -z "$dirty" ] && [ "$tag" = "v$next" ]; then echo "$next";
  else echo "${next:-${tag#v}}-dev.${n:-0}+$sha$dirty"; fi
}
zig build -Dversion="$(git_stamp)" -Dcommit="$(git rev-parse --short=7 HEAD)" -Dbuild-date="$(date +%Y-%m-%d)"
rm -f "$HOME/.local/bin/zpi"
cp zig-out/bin/zpi "$HOME/.local/bin/zpi"
codesign -f -s - "$HOME/.local/bin/zpi"
echo "installed: $HOME/.local/bin/zpi"
