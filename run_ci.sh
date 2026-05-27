#!/usr/bin/env bash
#
# run_ci.sh — keep re-running failed CI on a given PR URL
#             until all checks pass or the PR is merged/closed.
#
# Requirements: gh (authenticated), python3, bash.
# Usage:
#   ./run_ci.sh <PR_URL>              # watch Nvidia CI (workflowName == "PR Test") only
#   ./run_ci.sh <PR_URL> -a           # watch all workflows
#   ./run_ci.sh <PR_URL> -F           # on retry, rerun the full workflow (not only failed jobs)
#
# Examples:
#   ./run_ci.sh https://github.com/sgl-project/sglang/pull/22809
#   ./run_ci.sh https://github.com/sgl-project/sglang/pull/22809 -a
#
set -euo pipefail

# ── Config ───────────────────────────────────────────────────────────────────
INTERVAL=120        # seconds between polls
MAX_RETRIES=10      # max retries per run; resets on new push
ALL_WORKFLOWS=false
FULL_RERUN=false
PR_URL=""

# Optional proxy (uncomment if you use a local SOCKS/HTTP proxy on 7890)
# export https_proxy=http://127.0.0.1:7890
# export http_proxy=http://127.0.0.1:7890
# export all_proxy=socks5://127.0.0.1:7890

# ── Arg parsing ──────────────────────────────────────────────────────────────
while [[ $# -gt 0 ]]; do
    case "$1" in
        -a|--all)        ALL_WORKFLOWS=true; shift ;;
        -F|--full-rerun) FULL_RERUN=true;    shift ;;
        -h|--help)
            sed -n '2,15p' "$0"; exit 0 ;;
        https://github.com/*/pull/*) PR_URL="$1"; shift ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
done

# ── Parse PR URL → REPO + PR ────────────────────────────────────────────────
if [[ -z "$PR_URL" ]]; then
    if [[ -t 0 ]]; then
        printf "Enter PR URL (e.g. https://github.com/sgl-project/sglang/pull/22809): "
        read -r PR_URL
    fi
fi

if [[ -z "$PR_URL" ]]; then
    echo "Error: missing PR URL." >&2
    echo "Usage: $0 <PR_URL> [-a] [-F]" >&2
    echo "Example: $0 https://github.com/sgl-project/sglang/pull/22809" >&2
    exit 2
fi

REPO=$(echo "$PR_URL" | sed -nE 's|^https://github\.com/([^/]+/[^/]+)/pull/[0-9]+.*$|\1|p')
PR=$(  echo "$PR_URL" | sed -nE 's|^https://github\.com/[^/]+/[^/]+/pull/([0-9]+).*$|\1|p')

if [[ -z "$REPO" || -z "$PR" ]]; then
    echo "Error: could not parse PR URL: $PR_URL" >&2
    echo "Expected format: https://github.com/OWNER/REPO/pull/NUMBER" >&2
    exit 2
fi

# ── Preflight ────────────────────────────────────────────────────────────────
command -v gh >/dev/null       || { echo "gh not found. brew install gh"      >&2; exit 1; }
command -v python3 >/dev/null  || { echo "python3 not found."                  >&2; exit 1; }
gh auth status >/dev/null 2>&1 || { echo "gh not authenticated. gh auth login" >&2; exit 1; }

# ── Tee all output to run_ci.log (next to this script) ──────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LOG_FILE="${SCRIPT_DIR}/run_ci.log"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "────────────────────────────────────────────────────────────────────"
echo "run_ci.sh started $(date '+%Y-%m-%d %H:%M:%S')  log=${LOG_FILE}"
echo "────────────────────────────────────────────────────────────────────"

log() { printf "[%s] %s\n" "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }

# ── State (per-run retry counters — file per run_id, bash 3.2 compatible) ──
RETRY_DIR=$(mktemp -d -t run_ci_retries)
trap 'rm -rf "$RETRY_DIR"' EXIT
last_sha=""

# Select workflow filter
if [[ "$ALL_WORKFLOWS" == true ]]; then
    label="all workflows"
else
    label="Nvidia CI (PR Test)"
fi

log "Watching PR #${PR} on ${REPO} — ${label}"
log "Interval: ${INTERVAL}s  Max retries per run: ${MAX_RETRIES}"

# ── Main loop ────────────────────────────────────────────────────────────────
while true; do
    # 1. Check PR state
    pr_state=$(gh pr view "$PR" --repo "$REPO" --json state --jq '.state' 2>/dev/null || echo "")
    if [[ "$pr_state" == "MERGED" || "$pr_state" == "CLOSED" ]]; then
        log "PR #${PR} is ${pr_state}. Exiting."
        exit 0
    fi

    # 2. Get current HEAD SHA + branch
    head_sha=$(gh pr view "$PR" --repo "$REPO" --json headRefOid   --jq '.headRefOid'   2>/dev/null || echo "")
    branch=$(  gh pr view "$PR" --repo "$REPO" --json headRefName  --jq '.headRefName'  2>/dev/null || echo "")

    if [[ -z "$head_sha" || -z "$branch" ]]; then
        log "Could not fetch PR metadata, retrying in ${INTERVAL}s…"
        sleep "$INTERVAL"
        continue
    fi

    # 3. Reset retry counters if HEAD changed (new push)
    if [[ -n "$last_sha" && "$head_sha" != "$last_sha" ]]; then
        log "New push detected (HEAD ${last_sha:0:7} → ${head_sha:0:7}). Resetting retry counters."
        find "$RETRY_DIR" -mindepth 1 -delete 2>/dev/null || true
    fi
    last_sha="$head_sha"

    # 4. Exit if all checks pass on HEAD
    if gh pr checks "$PR" --repo "$REPO" >/dev/null 2>&1; then
        log "All checks passed on PR #${PR}. Exiting."
        osascript -e "display notification \"PR #${PR} — all checks passed!\" with title \"run_ci.sh\"" 2>/dev/null || true
        exit 0
    fi

    # 5. Find failed runs on HEAD (matching workflow filter)
    failed_ids=$(gh run list --repo "$REPO" --branch "$branch" --status failure \
        --json databaseId,workflowName,headSha --limit 30 2>/dev/null \
        | python3 -c "
import sys, json
runs = json.load(sys.stdin)
head = '${head_sha}'
nvidia_only = '${ALL_WORKFLOWS}' != 'true'
seen = set()
for r in runs:
    if r.get('headSha','') != head: continue
    rid = r['databaseId']
    if rid in seen: continue
    seen.add(rid)
    wf = r.get('workflowName','')
    if nvidia_only and not wf.startswith('PR Test'): continue
    print(f\"{rid}\t{wf}\")
" 2>/dev/null || true)

    if [[ -z "$failed_ids" ]]; then
        log "No failed runs on HEAD (may still be pending). Sleeping ${INTERVAL}s…"
        sleep "$INTERVAL"
        continue
    fi

    # 6. Retry each failed run (respecting MAX_RETRIES and skipping re-running runs)
    while IFS=$'\t' read -r rid wf; do
        [[ -z "$rid" ]] && continue

        count=0
        [[ -f "$RETRY_DIR/$rid" ]] && count=$(cat "$RETRY_DIR/$rid")
        if (( count >= MAX_RETRIES )); then
            log "Run ${rid} (${wf}): reached max retries (${MAX_RETRIES}), skipping."
            continue
        fi

        # Skip if the run is already being re-run
        status_info=$(gh run view "$rid" --repo "$REPO" --json status,conclusion \
            --jq '"\(.status)\t\(.conclusion)"' 2>/dev/null || echo "")
        r_status=$(echo "$status_info" | cut -f1)
        r_conclusion=$(echo "$status_info" | cut -f2)

        if [[ "$r_status" == "in_progress" || "$r_status" == "queued" ]]; then
            log "Run ${rid} (${wf}): ${r_status}, skipping."
            continue
        fi
        if [[ "$r_conclusion" != "failure" ]]; then
            log "Run ${rid} (${wf}): conclusion=${r_conclusion}, skipping."
            continue
        fi

        count=$((count + 1))
        echo "$count" > "$RETRY_DIR/$rid"
        log "Retrying run ${rid} (${wf}) — attempt ${count}/${MAX_RETRIES}"

        rerun_flag="--failed"
        [[ "$FULL_RERUN" == true ]] && rerun_flag=""

        if gh run rerun "$rid" --repo "$REPO" $rerun_flag 2>/dev/null; then
            log "  → triggered (${rerun_flag:-full})"
        elif [[ "$FULL_RERUN" == false ]] && gh run rerun "$rid" --repo "$REPO" 2>/dev/null; then
            log "  → --failed path errored; full rerun triggered instead"
        else
            log "  → FAILED to trigger rerun for ${rid}"
        fi
    done <<< "$failed_ids"

    log "Sleeping ${INTERVAL}s…"
    sleep "$INTERVAL"
done
