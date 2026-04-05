#!/usr/bin/env bash
set -euo pipefail

# Nightly autonomous code review.
# Reviews commits from the last N hours, finds real bugs, opens a fix PR.
# Designed for Claude Code Max plan (OAuth). No API key needed.
#
# Usage: nightly-review.sh /path/to/repo [hours-back] [--dry-run]
# Env:   NIGHTLY_REVIEW_MODEL=sonnet  (default: opus; sonnet to conserve Max quota)
#
# Dependencies: git, claude, jq, gh (optional, for PR creation)

REPO_DIR="${1:?Usage: nightly-review.sh /path/to/repo [hours-back] [--dry-run]}"
HOURS_BACK="${2:-12}"
DRY_RUN=false
for arg in "$@"; do [ "$arg" = "--dry-run" ] && DRY_RUN=true; done

MODEL="${NIGHTLY_REVIEW_MODEL:-opus}"
MAX_BUDGET=5                              # safety valve, not a billing concern on Max plan
MAX_FILES_PER_UNIT=15
SESSION_TIMEOUT=300
DELAY_BETWEEN_SESSIONS=10                 # seconds; avoids rate-limiting on Max plan
DATE_STAMP=$(date +%Y-%m-%d)
RUN_ID="${DATE_STAMP}-$(date +%H%M%S)"
LOG_DIR="$HOME/.nightly-review/logs"
CHECKLIST_DIR="$HOME/.nightly-review/checklists"
WORKTREE_DIR="/tmp/nightly-review/$DATE_STAMP"
FIX_SHAS_FILE="/tmp/nightly-review/${DATE_STAMP}.fixes"
JSONL_LOG="$LOG_DIR/$DATE_STAMP.jsonl"
CHECKLIST="$CHECKLIST_DIR/$RUN_ID.md"
BRANCH_NAME="nightly-review/$DATE_STAMP"

# --- Helpers ---

log() { echo "[$(date +%H:%M:%S)] $*"; }

# macOS-compatible timeout (no GNU coreutils required)
run_with_timeout() {
    local secs=$1; shift
    ( "$@" ) &
    local pid=$!
    ( sleep "$secs" && kill -TERM "$pid" 2>/dev/null ) &
    local watcher=$!
    wait "$pid" 2>/dev/null
    local rc=$?
    kill "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null 2>&1 || true
    return $rc
}

# macOS/Linux date compatibility
since_date() {
    date -v-${HOURS_BACK}H +%Y-%m-%dT%H:%M:%S 2>/dev/null || \
    date -d "${HOURS_BACK} hours ago" --iso-8601=seconds 2>/dev/null
}

# Extract JSON from Claude's response (handles plain JSON, markdown blocks, etc.)
extract_json() {
    local input="$1"
    # Try direct parse
    echo "$input" | jq -c '.' 2>/dev/null && return 0
    # Try extracting from ```json ... ``` block
    echo "$input" | sed -n '/```json/,/```/{/```/d;p;}' | jq -c '.' 2>/dev/null && return 0
    # Try first { ... } block
    echo "$input" | perl -0777 -ne 'print $1 if /(\{.*\})/s' | jq -c '.' 2>/dev/null && return 0
    return 1
}

# --- Preflight ---

command -v claude >/dev/null || { log "ERROR: claude not in PATH"; exit 1; }
command -v jq >/dev/null    || { log "ERROR: jq not in PATH"; exit 1; }

cd "$REPO_DIR"
git rev-parse --git-dir >/dev/null 2>&1 || { log "ERROR: not a git repo: $REPO_DIR"; exit 1; }

mkdir -p "$LOG_DIR" "$CHECKLIST_DIR" "$(dirname "$WORKTREE_DIR")"

# Clean stale worktree from previous failed run
if [ -d "$WORKTREE_DIR" ]; then
    log "WARN: removing stale worktree"
    git worktree remove --force "$WORKTREE_DIR" 2>/dev/null || rm -rf "$WORKTREE_DIR"
fi

# --- Discover commits ---

SINCE=$(since_date)
log "Scanning commits since $SINCE"

COMMITS=()
while IFS= read -r sha; do
    [ -n "$sha" ] && COMMITS+=("$sha")
done <<< "$(git log --since="$SINCE" --first-parent --reverse --format='%H' 2>/dev/null)"

if [ ${#COMMITS[@]} -eq 0 ]; then
    log "No commits in the last $HOURS_BACK hours."
    exit 0
fi

log "Found ${#COMMITS[@]} commit(s)."

# --- Group into review units ---
# Each unit is "FROM_SHA:TO_SHA" where the diff is FROM..TO.
# Merge commits = 1 unit. Contiguous non-merges batched, split at MAX_FILES_PER_UNIT.

UNITS=()
cur_start="" cur_end="" cur_files=0

for sha in "${COMMITS[@]}"; do
    parent_count=$(git rev-list --parents -n1 "$sha" | wc -w | tr -d ' ')
    parent_count=$((parent_count - 1))

    if [ "$parent_count" -ge 2 ]; then
        # Merge commit: flush batch, add merge as its own unit
        if [ -n "$cur_start" ]; then
            base=$(git rev-parse "${cur_start}^" 2>/dev/null || echo "$cur_start")
            UNITS+=("$base:$cur_end")
            cur_start="" cur_end="" cur_files=0
        fi
        UNITS+=("$(git rev-parse "${sha}^1"):$sha")
    else
        nfiles=$(git diff-tree --no-commit-id --name-only -r "$sha" 2>/dev/null | wc -l | tr -d ' ')
        if [ -z "$cur_start" ]; then
            cur_start="$sha" cur_end="$sha" cur_files=$nfiles
        elif [ $((cur_files + nfiles)) -gt $MAX_FILES_PER_UNIT ]; then
            base=$(git rev-parse "${cur_start}^" 2>/dev/null || echo "$cur_start")
            UNITS+=("$base:$cur_end")
            cur_start="$sha" cur_end="$sha" cur_files=$nfiles
        else
            cur_end="$sha"
            cur_files=$((cur_files + nfiles))
        fi
    fi
done

if [ -n "$cur_start" ]; then
    base=$(git rev-parse "${cur_start}^" 2>/dev/null || echo "$cur_start")
    UNITS+=("$base:$cur_end")
fi

log "Grouped into ${#UNITS[@]} review unit(s)."

if $DRY_RUN; then
    log "DRY RUN -- units:"
    for i in "${!UNITS[@]}"; do
        unit="${UNITS[$i]}"
        from="${unit%%:*}" to="${unit##*:}"
        stat=$(git diff --stat "$from" "$to" 2>/dev/null | tail -1)
        log "  $((i+1)): ${from:0:8}..${to:0:8}  $stat"
    done
    exit 0
fi

# --- Create worktree ---

git worktree add --detach "$WORKTREE_DIR" HEAD --quiet 2>/dev/null
trap 'git worktree remove --force "$WORKTREE_DIR" 2>/dev/null || true; rm -f "$FIX_SHAS_FILE"' EXIT

> "$FIX_SHAS_FILE"
total_issues=0

# --- Initialize checklist ---

REPO_NAME=$(basename "$REPO_DIR")
cat > "$CHECKLIST" <<HEADER
# Nightly Review: $DATE_STAMP
- **Repo**: $REPO_NAME ($REPO_DIR)
- **Commits**: ${#COMMITS[@]} commit(s) in ${#UNITS[@]} review unit(s)
- **Window**: last $HOURS_BACK hours (since $SINCE)
- **Model**: $MODEL
- **Log**: $JSONL_LOG

---

HEADER

# --- Review loop ---

for i in "${!UNITS[@]}"; do
    unit="${UNITS[$i]}"
    from_sha="${unit%%:*}"
    to_sha="${unit##*:}"
    unit_num=$((i + 1))

    log "--- Unit $unit_num/${#UNITS[@]}: ${from_sha:0:8}..${to_sha:0:8} ---"

    diff_stat=$(git diff --stat "$from_sha" "$to_sha" 2>/dev/null | tail -1)
    if [ -z "$diff_stat" ]; then
        log "  Empty diff, skipping."
        continue
    fi
    log "  $diff_stat"

    # Position worktree at the review target
    (cd "$WORKTREE_DIR" && git checkout "$to_sha" --detach --quiet 2>/dev/null) || true
    before_head=$(cd "$WORKTREE_DIR" && git rev-parse HEAD)

    # Review prompt -- self-contained, no plugin dependencies
    read -r -d '' PROMPT <<PROMPT_EOF || true
You are reviewing code commits pushed in the last ${HOURS_BACK} hours.

COMMIT RANGE: ${from_sha}..${to_sha}

Run \`git diff ${from_sha} ${to_sha}\` to see the changes.
Read any files you need for surrounding context.

Find ONLY real bugs:
- Logic errors, off-by-one, null/undefined mishandling
- Race conditions, resource leaks, data corruption
- Security issues, incorrect API usage
- Broken error handling, silent failures

Do NOT flag:
- Style, naming, formatting
- Missing tests or documentation
- Pre-existing issues outside the diff
- Anything a linter would catch
- Subjective improvements

For each potential bug, confidence-score it 0-100. Only report bugs >= 85.

For bugs >= 85 with small safe fixes (< 10 lines changed), apply the fix and commit:
  git add <files> && git commit -m 'nightly-fix: <description>'

For larger issues, describe the problem but do NOT apply a fix.

After your analysis, output ONLY a JSON object (no markdown fences, no extra text) with this exact structure:
{"issues": [{"file": "path/to/file.ext", "line": 42, "confidence": 92, "description": "what is wrong", "fix_applied": true, "fix_description": "what was fixed"}], "summary": "brief overall summary", "commits_reviewed": 3, "files_reviewed": 7}

If no issues found, return: {"issues": [], "summary": "No issues found.", "commits_reviewed": N, "files_reviewed": N}
PROMPT_EOF

    # Run isolated review session
    stderr_log="$LOG_DIR/stderr-unit-${unit_num}.log"
    result="" rc=0 parsed="" unit_error=""

    result=$(cd "$WORKTREE_DIR" && run_with_timeout "$SESSION_TIMEOUT" \
        claude -p "$PROMPT" \
            --output-format json \
            --max-budget-usd "$MAX_BUDGET" \
            --permission-mode bypassPermissions \
            --model "$MODEL" \
        2>"$stderr_log") || rc=$?

    if [ $rc -ne 0 ]; then
        log "  ERROR: claude exited $rc"
        unit_error="exit_$rc"
        printf '{"unit":%d,"from":"%s","to":"%s","error":"exit_%d"}\n' \
            "$unit_num" "$from_sha" "$to_sha" "$rc" >> "$JSONL_LOG"
    else
        response=$(echo "$result" | jq -r '.result // empty' 2>/dev/null)

        if [ -z "$response" ]; then
            log "  WARN: empty response"
            unit_error="empty_response"
            printf '{"unit":%d,"from":"%s","to":"%s","error":"empty"}\n' \
                "$unit_num" "$from_sha" "$to_sha" >> "$JSONL_LOG"
        else
            parsed=$(extract_json "$response") || parsed=""

            if [ -n "$parsed" ]; then
                issue_count=$(echo "$parsed" | jq '.issues | length' 2>/dev/null || echo 0)
                total_issues=$((total_issues + issue_count))
                log "  $issue_count issue(s) found."
                echo "$parsed" | jq -c \
                    --arg u "$unit_num" --arg f "$from_sha" --arg t "$to_sha" \
                    '. + {unit:($u|tonumber), from_sha:$f, to_sha:$t}' \
                    >> "$JSONL_LOG"
            else
                log "  WARN: unparseable response"
                unit_error="parse_fail"
                printf '{"unit":%d,"from":"%s","to":"%s","error":"parse_fail","raw_head":"%s"}\n' \
                    "$unit_num" "$from_sha" "$to_sha" "$(echo "$response" | head -c 200 | tr '"' "'")" >> "$JSONL_LOG"
            fi
        fi
    fi

    # Write checklist entries for this unit
    {
        echo "## Unit $unit_num: ${from_sha:0:8}..${to_sha:0:8}"
        echo "\`$diff_stat\`"
        echo ""

        if [ -n "$unit_error" ]; then
            echo "- [ ] **Review failed**: $unit_error (re-run needed)"
        elif [ -n "$parsed" ] && [ "$(echo "$parsed" | jq '.issues | length' 2>/dev/null)" -gt 0 ]; then
            echo "$parsed" | jq -r '.issues[] |
                if .fix_applied then
                    "- [x] **\(.file):\(.line)** (confidence: \(.confidence)) — \(.description)\n  - Auto-fixed: \(.fix_description // "see commit")"
                else
                    "- [ ] **\(.file):\(.line)** (confidence: \(.confidence)) — \(.description)\n  - Fix needed: \(.fix_description // "manual review required")"
                end' 2>/dev/null
        else
            echo "- [x] No issues found."
        fi
        echo ""
    } >> "$CHECKLIST"

    # Collect any fix commits Claude made
    after_head=$(cd "$WORKTREE_DIR" && git rev-parse HEAD)
    if [ "$before_head" != "$after_head" ]; then
        nfixes=$(cd "$WORKTREE_DIR" && git rev-list "$before_head".."$after_head" --count)
        log "  $nfixes fix commit(s) applied."
        (cd "$WORKTREE_DIR" && git rev-list --reverse "$before_head".."$after_head") >> "$FIX_SHAS_FILE"
    fi

    # Reset worktree for next unit
    (cd "$WORKTREE_DIR" && git checkout -- . 2>/dev/null; git clean -fd --quiet 2>/dev/null) || true

    # Rate-limit delay between sessions (Max plan)
    if [ "$unit_num" -lt "${#UNITS[@]}" ] && [ "$DELAY_BETWEEN_SESSIONS" -gt 0 ]; then
        sleep "$DELAY_BETWEEN_SESSIONS"
    fi
done

log ""
log "=== Review complete: $total_issues issue(s) across ${#UNITS[@]} unit(s) ==="

# --- Collect fixes into branch + PR ---

fix_count=0
[ -f "$FIX_SHAS_FILE" ] && fix_count=$(wc -l < "$FIX_SHAS_FILE" | tr -d ' ')

if [ "$fix_count" -gt 0 ]; then
    log "Collecting $fix_count fix commit(s) into $BRANCH_NAME..."

    # Determine default branch
    default_branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@')
    [ -z "$default_branch" ] && default_branch=$(git branch -r 2>/dev/null | grep -oE 'origin/(main|master)' | head -1 | sed 's@origin/@@')

    if [ -z "$default_branch" ]; then
        log "WARN: cannot determine default branch. Fix commits saved in $FIX_SHAS_FILE."
    else
        original_branch=$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse HEAD)
        git branch -D "$BRANCH_NAME" 2>/dev/null || true
        git checkout -b "$BRANCH_NAME" "origin/$default_branch" --quiet

        cherry_ok=0 cherry_fail=0
        while IFS= read -r fix_sha; do
            [ -z "$fix_sha" ] && continue
            if git cherry-pick "$fix_sha" --no-edit 2>/dev/null; then
                cherry_ok=$((cherry_ok + 1))
            else
                git cherry-pick --abort 2>/dev/null || true
                cherry_fail=$((cherry_fail + 1))
            fi
        done < "$FIX_SHAS_FILE"

        log "Cherry-picked: $cherry_ok ok, $cherry_fail conflict(s) skipped."

        if [ "$cherry_ok" -gt 0 ] && command -v gh >/dev/null 2>&1; then
            git push -u origin "$BRANCH_NAME" --quiet 2>/dev/null

            # Build PR body from review log
            pr_body="## Nightly Review: $DATE_STAMP

**$total_issues issue(s)** found across ${#UNITS[@]} review unit(s). **$cherry_ok fix(es)** applied.

### Issues
"
            if [ -f "$JSONL_LOG" ]; then
                while IFS= read -r entry; do
                    issues=$(echo "$entry" | jq -c '.issues[]?' 2>/dev/null)
                    [ -z "$issues" ] && continue
                    while IFS= read -r issue; do
                        file=$(echo "$issue" | jq -r '.file')
                        line=$(echo "$issue" | jq -r '.line')
                        desc=$(echo "$issue" | jq -r '.description')
                        conf=$(echo "$issue" | jq -r '.confidence')
                        fixed=$(echo "$issue" | jq -r '.fix_applied')
                        status="reported"
                        [ "$fixed" = "true" ] && status="fixed"
                        pr_body="${pr_body}
- **${file}:${line}** (confidence: ${conf}, ${status}): ${desc}"
                    done <<< "$issues"
                done < "$JSONL_LOG"
            fi

            gh pr create \
                --title "nightly-review: $DATE_STAMP" \
                --body "$pr_body" \
                --base "$default_branch" \
                --head "$BRANCH_NAME" 2>/dev/null \
                && log "PR created." \
                || log "WARN: PR creation failed."
        elif [ "$cherry_ok" -gt 0 ]; then
            log "gh not available. Branch $BRANCH_NAME has fixes but no PR created."
        fi

        git checkout "$original_branch" --quiet 2>/dev/null || true
    fi
else
    log "No fixes to apply."
fi

log "Log: $JSONL_LOG"
log "Checklist: $CHECKLIST"
echo ""
echo "To fix remaining items, open a new session and run:"
echo "  claude \"Read $CHECKLIST and fix all unchecked items. Mark each item as [x] when done.\""
