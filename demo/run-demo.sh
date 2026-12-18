#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="--protocol-check"
APP="${GLIDER_APP:-}"
EXTRA_ARGS=()

usage() {
  cat <<'EOF'
Usage: ./demo/run-demo.sh [--protocol-check | --live] [--save-screenshot] [--app <path/to/Glider.app>]

Modes:
  --protocol-check   Verify MCP 2024-11-05 handshake, tool schemas, and status without desktop actions (default)
  --live             Run the interactive desktop walkthrough on demo/sandbox.html

Options:
  --save-screenshot  Save the redacted observation image under demo/out/ (live mode only)
  --app <path>       Use a specific Glider.app bundle path
  -h, --help         Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --live|--protocol-check)
      MODE="$1"
      shift
      ;;
    --save-screenshot)
      EXTRA_ARGS+=("--save-screenshot")
      shift
      ;;
    --app)
      [[ $# -ge 2 ]] || { echo "Missing path after --app" >&2; exit 2; }
      APP="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

command -v python3 >/dev/null || {
  echo "Python 3 is required to run the demo." >&2
  exit 1
}

if [[ -z "$APP" ]]; then
  for candidate in \
    "/Applications/Glider.app" \
    "$HOME/Applications/Glider.app" \
    "$ROOT/build/Glider.app"
  do
    if [[ -x "$candidate/Contents/MacOS/Glider" ]]; then
      APP="$candidate"
      break
    fi
  done
fi

BIN="${APP:+$APP/Contents/MacOS/Glider}"
if [[ -z "$APP" || ! -x "$BIN" ]]; then
  echo "Glider.app was not found." >&2
  echo "Build and install first: ./scripts/build-app.sh && ./scripts/install-app.sh" >&2
  exit 1
fi

unset GLIDER_ALLOW_HEADLESS

exec python3 "$ROOT/demo/mcp_demo.py" \
  "$MODE" \
  --binary "$BIN" \
  --sandbox "$ROOT/demo/sandbox.html" \
  ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
