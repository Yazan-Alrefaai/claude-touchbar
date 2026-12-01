#!/bin/bash
# Build, copy to ~/Applications, wire the Claude Code hooks + status line tap, and launch.
set -euo pipefail
cd "$(dirname "$0")"

./build.sh

DEST="${DEST:-$HOME/Applications}"
mkdir -p "$DEST"
pkill -x ClaudeTouchBar 2>/dev/null || true
rm -rf "$DEST/ClaudeTouchBar.app"
cp -R build/ClaudeTouchBar.app "$DEST/"

# Copies ctb-hook to ~/.claude/touchbar/bin and adds async hooks to ~/.claude/settings.json (backup saved).
"$DEST/ClaudeTouchBar.app/Contents/MacOS/ctb-hook" install "$@"

open "$DEST/ClaudeTouchBar.app"
cat <<'EOF'

Claude Touch Bar is running (sparkle icon in the menu bar and in the Control Strip).
First tap on a slash command asks for Accessibility permission: that is what lets it type
the command into your terminal. Turn it on in System Settings > Privacy & Security > Accessibility.
EOF
