#!/usr/bin/env bash
#
# Build the M119 window-control fixture
# (benchmark/fixtures/window_control/WindowControlFixture.swift).
#
# Plain `swiftc`, no Xcode project and no .app bundle: it is a target for the
# window-control live check and its evals, NEVER part of a release. Nothing
# links it and no release workflow builds it.
#
# Usage: build_window_control_fixture.sh [out-dir]      (default: /tmp)
#
# The binary is always called WindowControlFixture: that is the application
# name the helper reports for its window, which the engine's surface policy
# (dev and test builds only) matches exactly. Then:
#   <out-dir>/WindowControlFixture --self-test --state-file <out-dir>/wcf.json
#   <out-dir>/WindowControlFixture --state-file <out-dir>/wcf.json
#
# The self-test drives the handlers in process: it shows no window and posts
# no input, so it needs neither a window server nor an Accessibility grant.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SOURCE="$REPO_ROOT/benchmark/fixtures/window_control/WindowControlFixture.swift"
OUT_DIR="${1:-/tmp}"
OUT="$OUT_DIR/WindowControlFixture"

[ "$(uname -s)" = "Darwin" ] || { echo "build_window_control_fixture.sh: macOS only" >&2; exit 1; }
[ -f "$SOURCE" ] || { echo "build_window_control_fixture.sh: missing $SOURCE" >&2; exit 1; }
[ -d "$OUT_DIR" ] || { echo "build_window_control_fixture.sh: no such directory $OUT_DIR" >&2; exit 1; }
command -v swiftc >/dev/null || {
  echo "build_window_control_fixture.sh: swiftc not found (install the Command Line Tools)" >&2
  exit 1
}

# macOS 12 as the floor, `-warnings-as-errors` because a fixture that compiles
# with warnings is a fixture nobody reads, and `-parse-as-library` because the
# entry point is `@main` in a file not called main.swift.
swiftc \
  -target "$(uname -m)-apple-macos12.0" \
  -parse-as-library \
  -warnings-as-errors \
  -O \
  -o "$OUT" \
  "$SOURCE"

echo "built: $OUT"
