#!/bin/bash
# Remove the hooks (restoring your original status line) and the app. Leaves ~/.claude/touchbar data.
set -euo pipefail

pkill -x ClaudeTouchBar 2>/dev/null || true
if [ -x "$HOME/.claude/touchbar/bin/ctb-hook" ]; then
  "$HOME/.claude/touchbar/bin/ctb-hook" uninstall
fi
rm -rf "${DEST:-$HOME/Applications}/ClaudeTouchBar.app"
echo "Removed. Delete ~/.claude/touchbar too if you want the data gone."
