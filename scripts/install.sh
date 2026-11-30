#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_DIR="${PLEROMA_INSTALL_DIR:-$HOME/.local/bin}"
CORE_ONLY=0

for arg in "$@"; do
  case "$arg" in
    --core-only) CORE_ONLY=1 ;;
    -h|--help)
      echo "usage: ./scripts/install.sh [--core-only]"
      echo "  --core-only  Build and install only the Zig pleroma core (no Bun or OpenTUI required)."
      exit 0
      ;;
    *)
      echo "unknown option: $arg (use --core-only or --help)" >&2
      exit 2
      ;;
  esac
done

need() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "error: '$1' is not on PATH. $2" >&2
    exit 1
  fi
}

need zig "Install Zig 0.17.1 from https://ziglang.org/download/"

if [ "$CORE_ONLY" -eq 0 ]; then
  if command -v bun >/dev/null 2>&1; then
    echo "==> Toolchains: zig $(zig version), bun $(bun --version)"
    echo "==> Building optional reference UI (pleroma-ui)..."
    (
      cd "$ROOT/ui"
      bun install --frozen-lockfile
      bun run build
    )
  else
    echo "==> Bun not found — building Pleroma core only (zig $(zig version))."
    echo "    Install Bun 1.4+ for the bundled OpenTUI, or plug in any UI with: pleroma ui set <cmd>"
    CORE_ONLY=1
  fi
else
  echo "==> Core-only install: zig $(zig version) (skipping optional OpenTUI)"
fi

echo "==> Building pleroma core (ReleaseSafe)..."
(
  cd "$ROOT/pleroma"
  zig build -Doptimize=ReleaseSafe
)

echo "==> Installing to $INSTALL_DIR..."
"$ROOT/pleroma/zig-out/bin/pleroma" install --to "$INSTALL_DIR"

PLEROMA_BIN="$INSTALL_DIR/pleroma"

if command -v agy >/dev/null 2>&1; then
  echo "==> Detected agy — installing Pleroma agy plugin..."
  "$PLEROMA_BIN" agy-plugin --install || echo "warn: agy-plugin install failed; retry with: $PLEROMA_BIN agy-plugin --install"
fi

echo "==> Running pleroma doctor..."
"$PLEROMA_BIN" doctor || true

case ":$PATH:" in
  *":$INSTALL_DIR:"*) ;;
  *)
    echo ""
    echo "Add $INSTALL_DIR to your PATH (e.g. in ~/.zshrc):"
    echo "  export PATH=\"$INSTALL_DIR:\$PATH\""
    ;;
esac

echo ""
echo "Done! Start Pleroma with: pleroma up"
echo "Add harnesses in one line:  pleroma harness add copilot"
echo "Plug in a custom UI:        pleroma ui set \"<cmd> {ui_url}\" --web-dir <dir>"
