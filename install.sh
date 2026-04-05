#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "Installing today-review from $REPO_DIR"

# Create target directories
mkdir -p ~/.local/bin ~/.claude/commands ~/.nightly-review/{logs,checklists}

# Symlink script and command (updates propagate via git pull)
ln -sf "$REPO_DIR/nightly-review.sh" ~/.local/bin/nightly-review.sh
ln -sf "$REPO_DIR/commands/review-today.md" ~/.claude/commands/review-today.md

# Ensure executable
chmod +x "$REPO_DIR/nightly-review.sh"

echo ""
echo "Installed:"
echo "  ~/.local/bin/nightly-review.sh -> $REPO_DIR/nightly-review.sh"
echo "  ~/.claude/commands/review-today.md -> $REPO_DIR/commands/review-today.md"
echo ""
echo "Usage:"
echo "  /review-today              # in Claude Code"
echo "  /review-today 8            # last 8 hours"
echo "  /review-today --dry-run    # preview units"
echo ""
echo "To uninstall: ./uninstall.sh"
