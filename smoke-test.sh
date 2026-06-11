#!/usr/bin/env bash
set -euo pipefail

# Manual smoke test: verifies the reverse-engineered assumptions about the
# *installed* Claude Code CLI (session storage layout, --resume contract)
# still hold. Costs two haiku API calls; requires network and a logged-in
# `claude`. Never run in CI — test.sh covers the script logic with stubs.

repo_dir=$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")

# npm-style checklist output. Colors and the transient "…" progress line are
# tty-only; piped output stays plain (and still contains PASS / FAIL).
if [[ -t 1 ]]; then
  green=$'\033[32m' red=$'\033[31m' dim=$'\033[2m' bold=$'\033[1m' reset=$'\033[0m'
  badge_pass=$'\033[42;30m' badge_fail=$'\033[41;97m'
else
  green='' red='' dim='' bold='' reset='' badge_pass='' badge_fail=''
fi

# step prints a transient progress line; the next ok/die erases it (\033[2K).
# The `return 0`s keep set -e quiet when stdout isn't a tty.
step()       { [[ -t 1 ]] && printf '  %s… %s%s\r' "$dim" "$*" "$reset"; return 0; }
clear_step() { [[ -t 1 ]] && printf '\r\033[2K'; return 0; }
ok()  { clear_step; printf '  %s✓%s %s\n' "$green" "$reset" "$*"; }
die() {
  clear_step
  printf '  %s✗%s %s\n\n  %s FAIL %s\n\n' "$red" "$reset" "$*" "$badge_fail" "$reset" >&2
  exit 1
}

work_dir="" stub_dir="" project_dir=""
cleanup() {
  rm -rf "$work_dir" "$stub_dir"
  # Guard: only remove a dir we predicted under the projects root.
  if [[ -n $project_dir && $project_dir == "$HOME/.claude/projects/"* ]]; then
    rm -rf "$project_dir"
  fi
}
trap cleanup EXIT

# --- Step 0: preflight ------------------------------------------------------
command -v claude >/dev/null 2>&1 || die "claude not on PATH — install/log in first"
printf '\n  %ssmoke test%s %sclaude %s%s\n\n' "$bold" "$reset" "$dim" "$(claude --version)" "$reset"

step "checking gate host api.anthropic.com:443"
nc -z -G 3 api.anthropic.com 443 2>/dev/null \
  || die "api.anthropic.com:443 unreachable (gate host assumption, claude-in:5)"
ok "gate host api.anthropic.com:443 reachable"

# --- Step 1: workspace ------------------------------------------------------
# Template keeps a `.` in the path so the /. → - encoding is genuinely
# exercised. cd -P: Claude Code records the physical cwd (process.cwd())
# while $TMPDIR is a symlink on macOS — logical $PWD would mispredict.
work_dir=$(mktemp -d "${TMPDIR:-/tmp}/claude-smoke.XXXXXX")
cd -P "$work_dir"
work_dir=$PWD
ok "workspace ${dim}$PWD${reset}"

# --- Step 2: create a session; storage assumptions hold ----------------------
step "creating a session (claude -p, haiku)"
out=$(claude -p --model haiku --output-format json \
  "Remember the codeword PINEAPPLE. Reply with exactly OK.") \
  || die "claude -p exited non-zero"
sid_re='"session_id"[[:space:]]*:[[:space:]]*"([0-9a-fA-F-]{36})"'
[[ $out =~ $sid_re ]] || die "no session_id in claude JSON output: $out"
session_id=${BASH_REMATCH[1]}
uuid_re='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'
[[ $session_id =~ $uuid_re ]] || die "session_id not UUID-shaped: $session_id"
ok "session id is UUID-shaped ${dim}$session_id${reset}"

project_dir="$HOME/.claude/projects/${PWD//[\/.]/-}"
[[ -f "$project_dir/$session_id.jsonl" ]] \
  || die "predicted session file missing: $project_dir/$session_id.jsonl"
ok "project-dir encoding predicts the real session file"

# --- Step 3: auto-resolution against the real storage layout -----------------
# Only claude is stubbed (logging exact argv); real HOME, real nc gate. This
# runs the snapshot loop against whatever artifacts the installed CLI actually
# drops in the project dir — the part test.sh's fabricated layout can't cover.
# Capturing the output hides the scheduler chatter on success; die shows it.
step "auto-resolving the session (claude-resume-in, 1s timer)"
stub_dir=$(mktemp -d)
claude_log="$stub_dir/argv"
cat > "$stub_dir/claude" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$claude_log"
EOF
chmod +x "$stub_dir/claude"

out=$(PATH="$stub_dir:$PATH" "$repo_dir/claude-resume-in" 1s smoke-prompt 2>&1) \
  || die "claude-resume-in failed: $out"
expected=$(printf '%s\n' --resume "$session_id" -- smoke-prompt)
actual=$(cat "$claude_log")
[[ $expected == "$actual" ]] \
  || die "auto-resolution argv mismatch — expected $(printf '%q' "$expected"), got $(printf '%q' "$actual")"
ok "auto-resolution picked the session from the real project dir"

# --- Step 4: real resume carries context -------------------------------------
# Codeword recall (not a bare echo) proves --resume restored *that* session's
# context rather than silently starting fresh; `--` checks end-of-options.
step "resuming the session (claude -p --resume, haiku)"
reply=$(claude -p --model haiku --resume "$session_id" -- \
  "What codeword did I tell you to remember? Reply with exactly that word and nothing else.") \
  || die "claude --resume exited non-zero"
[[ $reply == *PINEAPPLE* ]] || die "resumed session lost context — reply: $reply"
ok "--resume restored the session's context (codeword recalled)"

printf '\n  %s PASS %s %sinstalled Claude Code honors all assumptions%s\n\n' "$badge_pass" "$reset" "$dim" "$reset"
