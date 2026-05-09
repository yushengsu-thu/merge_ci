# run_ci.sh — keep re-running failed CI on a GitHub PR

A single-file bash script that polls a GitHub PR and auto-retries failed GitHub Actions CI runs until everything is green (or the PR is merged/closed).

Output is mirrored to both your terminal and `run_ci.log` (next to the script) automatically — no `tee` needed.

---

## Requirements

| Requirement | Notes |
|-------------|-------|
| `gh` | GitHub CLI — `brew install gh` |
| Auth | `gh auth login` |
| `python3` | Used for JSON parsing |
| OS | macOS (uses `osascript` for the final "all passed" notification; the rest works on Linux) |
| Proxy | Script sets `127.0.0.1:7890` — comment out the three `export *_proxy` lines if you don't use it |

---

## Quick start

```bash
# With a PR URL as argument
bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809

# Without arguments — the script will prompt for the URL
bash run_ci.sh
# → Enter PR URL (e.g. https://github.com/sgl-project/sglang/pull/22809):
```

Output streams to the terminal and is also appended to `run_ci.log` in the same directory as the script. Each run writes a separator + timestamp so runs are easy to tell apart.

---

## Usage

```
bash run_ci.sh <PR_URL> [-a] [-F] [-h]
```

| Flag | Description |
|------|-------------|
| (positional) | PR URL, e.g. `https://github.com/OWNER/REPO/pull/NUMBER`. If omitted and stdin is a TTY, the script prompts for it. |
| `-a`, `--all` | Watch/retry **all** workflows (default: only `"PR Test"`, i.e. Nvidia CI) |
| `-F`, `--full-rerun` | On retry, rerun the entire workflow (default: `--failed`, i.e. only failed jobs) |
| `-h`, `--help` | Show header help |

### Examples

```bash
bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809
bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809 -a
bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809 -F
bash run_ci.sh https://github.com/my-org/my-repo/pull/42 -a
```

The repo and PR number are parsed out of the URL, so this works against any public/private repo `gh` has access to.

---

## What it does (every 120s)

1. Checks PR state — exits if `MERGED` or `CLOSED`.
2. Fetches HEAD SHA and branch. If HEAD changed since last poll (new push), **retry counters reset**.
3. If all PR checks pass → sends a macOS notification and exits.
4. Finds failed runs on HEAD matching the workflow filter.
5. For each failed run:
   - Skips it if it's already `in_progress` / `queued` (already being re-run).
   - Skips it if it hit `MAX_RETRIES` (default 10).
   - Otherwise calls `gh run rerun <id> --failed` (or full rerun with `-F`).
6. Sleeps `INTERVAL` seconds and loops.

### Retry strategy

```
1. gh run rerun <id> --failed        # rerun only failed jobs (default)
2. gh run rerun <id>                 # fallback to full workflow rerun
```

With `-F` it starts at step 2 directly.

---

## Configuration (edit the top of `run_ci.sh`)

```bash
INTERVAL=120        # seconds between polls
MAX_RETRIES=10      # max retries per run; resets on new push
ALL_WORKFLOWS=false # default filter; -a overrides
FULL_RERUN=false    # default rerun mode; -F overrides

# Proxy — delete these three lines if you don't use a local SOCKS/HTTP proxy
export https_proxy=http://127.0.0.1:7890
export http_proxy=http://127.0.0.1:7890
export all_proxy=socks5://127.0.0.1:7890
```

---

## Running in tmux (so it survives closing the terminal)

```bash
# Start in detached tmux session named run_ci
tmux new -d -s run_ci 'cd /Users/yushengsu/Downloads/tools/merge_ci && bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809'

# Attach to watch it live (Ctrl-b d to detach without stopping)
tmux attach -t run_ci

# Peek at output without attaching
tmux capture-pane -pt run_ci | tail -30
tail -f /Users/yushengsu/Downloads/tools/merge_ci/run_ci.log

# Stop it
tmux kill-session -t run_ci
```

Variants:

```bash
# Include all workflows
tmux new -d -s run_ci 'cd /Users/yushengsu/Downloads/tools/merge_ci && bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809 -a'

# Rerun full workflow instead of just failed jobs
tmux new -d -s run_ci 'cd /Users/yushengsu/Downloads/tools/merge_ci && bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809 -F'
```

> Note: when launching via `tmux new -d`, stdin is not a TTY, so the interactive prompt won't fire — always pass the URL explicitly in that case.

---

## Files

| Path | Purpose |
|------|---------|
| `run_ci.sh` | The script |
| `run_ci.log` | All output (appended, created on first run, next to the script) |

---

## Typical scenarios

**Open a PR, set it and forget it**

```bash
bash run_ci.sh https://github.com/sgl-project/sglang/pull/22809
# Terminal shows live updates; run_ci.log keeps the full history.
# When CI is fully green you get a macOS notification and the script exits.
```

**Interactive — don't want to type/paste a long command**

```bash
bash run_ci.sh
# Enter PR URL (e.g. https://github.com/sgl-project/sglang/pull/22809):
```

**Flaky workflow outside Nvidia CI also needs retrying**

```bash
bash run_ci.sh <URL> -a
```

**Some failed jobs can't be retried alone (e.g., env setup mid-run)**

```bash
bash run_ci.sh <URL> -F
```

---

## Notes & caveats

- **Default workflow filter** — only runs whose `workflowName == "PR Test"` are considered (that's the sglang Nvidia CI). Use `-a` for everything else.
- **Retry cap per run** — `MAX_RETRIES=10`; counters reset when a new commit is pushed.
- **Exits cleanly** when PR is merged/closed or all checks pass.
- **macOS notification** — only fires on the "all passed" exit. You can delete the `osascript` line if you don't want it.
- **Proxy is hard-coded** — `127.0.0.1:7890`. Remove the three `export` lines if you don't use it.
- **Non-TTY runs** (e.g. launched with `tmux new -d`) require the URL on the command line; the prompt is skipped for safety.
