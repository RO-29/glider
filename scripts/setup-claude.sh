#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SKILL_SRC="$ROOT/claude-plugin/skills/glider"
SKILL_DST="$HOME/.claude/skills/glider"
APP_BIN=""
FORCE=0

usage() {
  cat <<'EOF'
Usage: ./scripts/setup-claude.sh [--force] [path/to/Glider]

Options:
  --force    Replace an existing differing skill or MCP registration (creates a skill backup)
  -h, --help Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --force)
      FORCE=1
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
      APP_BIN="$1"
      shift
      ;;
  esac
done

if [[ ! -f "$SKILL_SRC/SKILL.md" ]]; then
  echo "Skill source missing at $SKILL_SRC" >&2
  exit 1
fi

if [[ -z "$APP_BIN" ]]; then
  for candidate in \
    "/Applications/Glider.app/Contents/MacOS/Glider" \
    "$HOME/Applications/Glider.app/Contents/MacOS/Glider" \
    "$ROOT/build/Glider.app/Contents/MacOS/Glider"
  do
    if [[ -x "$candidate" ]]; then
      APP_BIN="$candidate"
      break
    fi
  done
fi

if [[ -z "$APP_BIN" || ! -x "$APP_BIN" ]]; then
  echo "Glider binary not found. Build and install first with ./scripts/build-app.sh && ./scripts/install-app.sh" >&2
  exit 1
fi

mkdir -p "$HOME/.claude/skills"
if [[ -e "$SKILL_DST" ]]; then
  if diff -rq "$SKILL_SRC" "$SKILL_DST" >/dev/null 2>&1; then
    echo "Claude Code skill already up to date at $SKILL_DST"
  elif [[ "$FORCE" -eq 1 ]]; then
    BACKUP="${SKILL_DST}.backup.$(date +%Y%m%d%H%M%S)"
    mv "$SKILL_DST" "$BACKUP"
    cp -R "$SKILL_SRC" "$SKILL_DST"
    echo "Updated Claude Code skill at $SKILL_DST (backup saved at $BACKUP)"
  else
    echo "Existing skill at $SKILL_DST differs from this repo. Re-run with --force to replace it." >&2
    exit 1
  fi
else
  cp -R "$SKILL_SRC" "$SKILL_DST"
  echo "Installed Claude Code skill at $SKILL_DST"
fi

if command -v claude >/dev/null 2>&1; then
  existing_mcp="$(command claude mcp get glider 2>/dev/null || true)"
  if [[ -n "$existing_mcp" && "$FORCE" -ne 1 ]]; then
    echo "MCP server 'glider' is already configured in Claude Code. Re-run with --force to replace it."
  else
    if [[ -n "$existing_mcp" ]]; then
      command claude mcp remove --scope user glider >/dev/null 2>&1 || true
    fi
    command claude mcp add --scope user glider -- "$APP_BIN" --mcp
    echo "Registered 'glider' MCP server in Claude Code ($APP_BIN)."
  fi
else
  echo "Claude CLI not in PATH. Add this MCP entry manually:"
  "$APP_BIN" --mcp-config
fi
