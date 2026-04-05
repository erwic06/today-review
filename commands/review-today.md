---
description: "Review today's commits for bugs"
argument-hint: "[hours-back] [--dry-run]"
allowed-tools: Bash
---

Run the nightly review script on the current repository.

Arguments: $ARGUMENTS (defaults: 12 hours, no dry-run)

Parse the arguments to extract hours-back (a number) and --dry-run flag. Default hours-back to 12 if not provided.

Run this command:

```bash
~/.local/bin/nightly-review.sh "$(git rev-parse --show-toplevel)" ${HOURS_BACK:-12} ${DRY_RUN_FLAG:-}
```

Where HOURS_BACK and DRY_RUN_FLAG are extracted from $ARGUMENTS.

After the script completes:

1. Find the most recent checklist file: `ls -t ~/.nightly-review/checklists/*.md | head -1`
2. Read the checklist and display its contents to the user
3. Print the exact checklist path prominently so the user can reference it in follow-up sessions
4. Tell the user they can fix remaining items by running:
   `claude "Read <checklist-path> and fix all unchecked items. Mark each item as [x] when done."`
