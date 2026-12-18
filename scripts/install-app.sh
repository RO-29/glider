#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="dev.rohit.Glider"
SRC_APP=""
INSTALL_DIR="${INSTALL_DIR:-}"
RESET_TCC=0

usage() {
  cat <<'EOF'
Usage: ./scripts/install-app.sh [OPTIONS] [path/to/Glider.app]

Options:
  --user         Install into $HOME/Applications instead of /Applications
  --dir <path>   Install into a custom directory
  --reset-tcc    Reset Accessibility and Screen Recording permissions after install
  -h, --help     Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --user)
      INSTALL_DIR="$HOME/Applications"
      shift
      ;;
    --dir)
      [[ $# -ge 2 ]] || { echo "Missing directory after --dir" >&2; exit 2; }
      INSTALL_DIR="$2"
      shift 2
      ;;
    --reset-tcc)
      RESET_TCC=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      SRC_APP="$1"
      shift
      ;;
  esac
done

SRC_APP="${SRC_APP:-$ROOT/build/Glider.app}"
if [[ -z "$INSTALL_DIR" ]]; then
  if [[ -w "/Applications" ]]; then
    INSTALL_DIR="/Applications"
  else
    INSTALL_DIR="$HOME/Applications"
  fi
fi

mkdir -p "$INSTALL_DIR"
DEST="$INSTALL_DIR/Glider.app"

if [[ -L "$SRC_APP" ]]; then
  echo "Refusing install: source bundle cannot be a symbolic link ($SRC_APP)" >&2
  exit 1
fi
if [[ ! -d "$SRC_APP" ]]; then
  echo "Bundle not found at $SRC_APP. Build first with ./scripts/build-app.sh" >&2
  exit 1
fi
if [[ ! -x "$SRC_APP/Contents/MacOS/Glider" || ! -f "$SRC_APP/Contents/Info.plist" ]]; then
  echo "Invalid bundle layout at $SRC_APP (missing executable or Info.plist)" >&2
  exit 1
fi

SRC_BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$SRC_APP/Contents/Info.plist" 2>/dev/null || true)"
if [[ "$SRC_BUNDLE_ID" != "$BUNDLE_ID" ]]; then
  echo "Refusing install: expected CFBundleIdentifier=$BUNDLE_ID, got '$SRC_BUNDLE_ID'" >&2
  exit 1
fi
/usr/bin/codesign --verify --strict --deep "$SRC_APP"

STAGE_DIR="$(mktemp -d "$INSTALL_DIR/.Glider.staging.XXXXXX")"
BACKUP_DIR="$(mktemp -d "$INSTALL_DIR/.Glider.backup.XXXXXX")"
STAGE_APP="$STAGE_DIR/Glider.app"
BACKUP_APP="$BACKUP_DIR/Glider.app"

cleanup() {
  rm -rf "$STAGE_DIR" 2>/dev/null || true
  if [[ ! -d "$BACKUP_APP" ]]; then
    rm -rf "$BACKUP_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

/usr/bin/ditto "$SRC_APP" "$STAGE_APP"
/usr/bin/codesign --verify --strict --deep "$STAGE_APP"

# Stop only the GUI process for the target bundle path so active --mcp stdio processes stay intact.
TARGET_BIN="$DEST/Contents/MacOS/Glider"
if [[ -x "$TARGET_BIN" ]]; then
  while IFS= read -r pid; do
    [[ -n "$pid" ]] || continue
    cmd="$(/bin/ps -o command= -p "$pid" 2>/dev/null || true)"
    if [[ "$cmd" == "$TARGET_BIN" ]]; then
      kill "$pid" 2>/dev/null || true
    fi
  done < <(/usr/bin/pgrep -x Glider 2>/dev/null || true)

  for _ in 1 2 3 4 5 6 7 8 9 10; do
    still_running=0
    while IFS= read -r pid; do
      [[ -n "$pid" ]] || continue
      cmd="$(/bin/ps -o command= -p "$pid" 2>/dev/null || true)"
      if [[ "$cmd" == "$TARGET_BIN" ]]; then
        still_running=1
        break
      fi
    done < <(/usr/bin/pgrep -x Glider 2>/dev/null || true)
    [[ "$still_running" -eq 0 ]] && break
    sleep 0.2
  done
fi

HAD_EXISTING=0
if [[ -d "$DEST" ]]; then
  HAD_EXISTING=1
  mv "$DEST" "$BACKUP_APP"
fi

if ! mv "$STAGE_APP" "$DEST" || ! /usr/bin/codesign --verify --strict --deep "$DEST"; then
  echo "Installation verification failed; rolling back $DEST." >&2
  rm -rf "$DEST" 2>/dev/null || true
  if [[ "$HAD_EXISTING" -eq 1 ]]; then
    if ! mv "$BACKUP_APP" "$DEST"; then
      echo "Rollback failed: previous app remains at $BACKUP_APP" >&2
      exit 1
    fi
  fi
  exit 1
fi

rm -rf "$BACKUP_DIR" 2>/dev/null || true

if [[ "$RESET_TCC" -eq 1 ]]; then
  echo "Resetting Accessibility and Screen Recording permissions for $BUNDLE_ID..."
  /usr/bin/tccutil reset Accessibility "$BUNDLE_ID" || true
  /usr/bin/tccutil reset ScreenCapture "$BUNDLE_ID" || true
fi

CS_INFO="$(/usr/bin/codesign -dvvv "$DEST" 2>&1)"
NEW_CDHASH="$(printf '%s\n' "$CS_INFO" | /usr/bin/awk -F= '/^CDHash=/{print $2; exit}')"
SIGNATURE_KIND="$(printf '%s\n' "$CS_INFO" | /usr/bin/awk -F= '/^Signature=/{print $2; exit}')"
AUTHORITY_LINE="$(printf '%s\n' "$CS_INFO" | /usr/bin/awk -F= '/^Authority=/{print $2; exit}')"

if [[ -n "$AUTHORITY_LINE" ]]; then
  echo "Installed: $DEST (Authority=$AUTHORITY_LINE, CDHash=$NEW_CDHASH)"
else
  echo "Installed: $DEST (Signature=${SIGNATURE_KIND:-adhoc}, CDHash=$NEW_CDHASH)"
fi
