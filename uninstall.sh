#!/usr/bin/env bash
set -euo pipefail

rm -f ~/.local/bin/nightly-review.sh
rm -f ~/.claude/commands/review-today.md

echo "Uninstalled. Logs and checklists preserved at ~/.nightly-review/"
