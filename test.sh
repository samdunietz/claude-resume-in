#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
# shellcheck disable=SC1091
source ./schedule-network-task

verbose=0
case "${1:-}" in
  -v|--verbose) verbose=1; shift ;;
esac

say() { (( verbose )) && printf '%s\n' "$*"; return 0; }

fail=0
assert_eq() {
  local expected=$1 actual=$2 desc=$3
  if [[ $expected == "$actual" ]]; then
    say "  ok: $desc"
  else
    printf "  FAIL: %s — expected %q, got %q\n" "$desc" "$expected" "$actual"
    fail=1
  fi
}

# Run a command expected to fail with non-zero exit, optionally checking that
# stderr contains a substring. Used for input-validation tests.
assert_rejects() {
  local desc=$1 needle=$2; shift 2
  local err
  if err=$("$@" 2>&1 >/dev/null); then
    printf "  FAIL: %s — expected non-zero exit, got success\n" "$desc"
    fail=1
    return
  fi
  if [[ -n $needle && $err != *"$needle"* ]]; then
    printf "  FAIL: %s — stderr missing %q; got %q\n" "$desc" "$needle" "$err"
    fail=1
    return
  fi
  say "  ok: $desc"
}

assert_contains() {
  local needle=$1 haystack=$2 desc=$3
  if [[ $haystack == *"$needle"* ]]; then
    say "  ok: $desc"
  else
    printf "  FAIL: %s — output missing %q\n" "$desc" "$needle"
    fail=1
  fi
}

# Argv joined one-per-line; compare via $(…) on both sides so command
# substitution strips the trailing newline consistently.
argv() { printf '%s\n' "$@"; }

say "parse_duration:"
assert_eq 60      "$(parse_duration 60)"          "plain seconds: 60 → 60"
assert_eq 0       "$(parse_duration 0)"           "plain zero → 0 (caller rejects)"
assert_eq 45      "$(parse_duration 45s)"         "45s"
assert_eq 60      "$(parse_duration 1m)"          "1m"
assert_eq 3600    "$(parse_duration 1h)"          "1h"
assert_eq 86400   "$(parse_duration 1d)"          "1d"
assert_eq 5400    "$(parse_duration 90m)"         "90m (single unit > 60)"
assert_eq 93784   "$(parse_duration 1d2h3m4s)"    "compound 1d2h3m4s"
assert_eq 16200   "$(parse_duration 4h30m)"       "4h30m"
assert_eq 469830  "$(parse_duration 5d10h30m30s)" "5d10h30m30s"
assert_eq 93784   "$(parse_duration 1D2H3M4S)"    "uppercase units"
assert_eq 0       "$(parse_duration "")"          "empty → 0"
assert_eq 0       "$(parse_duration 0s)"          "all-zero pieces → 0 (caller rejects)"
assert_eq 0       "$(parse_duration xyz)"         "garbage → 0"
assert_eq 0       "$(parse_duration 1xyz)"        "trailing garbage → 0"
assert_eq 0       "$(parse_duration 30m1h)"       "out of order → 0"
assert_eq 8       "$(parse_duration 08s)"         "08s → 8 (leading zero, not octal)"
assert_eq 540     "$(parse_duration 09m)"         "09m → 540"
assert_eq 10      "$(parse_duration 010)"         "plain 010 → 10 (not octal)"
assert_eq 115200  "$(parse_duration 1d08h)"       "compound 1d08h → 115200"

say
say "human_duration:"
assert_eq ""         "$(human_duration 0)"     "0 → empty"
assert_eq "1s"       "$(human_duration 1)"     "1 → 1s"
assert_eq "1m"       "$(human_duration 60)"    "60 → 1m"
assert_eq "1h"       "$(human_duration 3600)"  "3600 → 1h"
assert_eq "1d"       "$(human_duration 86400)" "86400 → 1d"
assert_eq "1d2h3m4s" "$(human_duration 93784)" "93784 → 1d2h3m4s"
assert_eq "4h30m"    "$(human_duration 16200)" "16200 → 4h30m"
assert_eq "1m30s"    "$(human_duration 90)"    "90 → 1m30s (skip h, d)"
assert_eq "1h1m1s"   "$(human_duration 3661)"  "3661 → 1h1m1s (skip d)"

say
say "duration_or_die:"
assert_eq 16200 "$(duration_or_die t 4h30m)" "valid input echoes seconds"
assert_rejects "garbage input" "t: invalid duration: xyz" duration_or_die t xyz
assert_rejects "zero duration" "invalid duration"         duration_or_die t 0

say
say "schedule-network-task input validation:"
assert_rejects "no args (Usage)"         "Usage:"             ./schedule-network-task
assert_rejects "duration only"           "missing command"    ./schedule-network-task 1s
assert_rejects "unknown flag"            "unknown flag"       ./schedule-network-task --bogus 1s echo x
assert_rejects "--gate without value"    "requires"           ./schedule-network-task --gate
assert_rejects "--gate followed by flag" "requires"           ./schedule-network-task --gate --bogus 1s echo x
assert_rejects "empty host"              "invalid host:port"  ./schedule-network-task --gate ":443" 1s echo x
assert_rejects "empty port"              "invalid host:port"  ./schedule-network-task --gate "x:"   1s echo x
assert_rejects "non-numeric port"        "invalid host:port"  ./schedule-network-task --gate "x:ab" 1s echo x
assert_rejects "port 0 out of range"     "invalid host:port"  ./schedule-network-task --gate "x:0"  1s echo x
assert_rejects "port too large"          "invalid host:port"  ./schedule-network-task --gate "x:65536" 1s echo x
assert_rejects "no colon in --gate"      "invalid host:port"  ./schedule-network-task --gate "xyz"  1s echo x
assert_rejects "command not found"       "command not found"  ./schedule-network-task 1s nonexistent_cmd_xyz
assert_rejects "invalid duration"        "invalid duration"   ./schedule-network-task --gate x:443 xyz echo x
assert_rejects "claude-in invalid duration" "invalid duration" ./claude-in xyz p

say
say "schedule-network-task default gate (1.1.1.1:443) when host:port omitted:"
stub_dir=$(mktemp -d)
nc_log=$(mktemp)
cat > "$stub_dir/nc" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$NC_LOG"
exit 0
EOF
chmod +x "$stub_dir/nc"

claude_log=$(mktemp)
# Stub claude logs exact argv one-per-line so quoting fidelity (the -- separator,
# spaces in prompts) is provable; it also guards against regression: a bad id
# slipping through runs the stub (assert_rejects flags the success) instead of
# launching real claude.
cat > "$stub_dir/claude" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$CLAUDE_LOG"
EOF
chmod +x "$stub_dir/claude"

# `|| true` so a non-zero exit (or set -e tripping inside) doesn't skip
# cleanup below — the assertions surface any actual failure.
out=$(NC_LOG=$nc_log PATH="$stub_dir:$PATH" ./schedule-network-task 1s echo gated 2>&1) || true

assert_contains "gating on 1.1.1.1:443" "$out"             "default gate appears in diagnostic"
assert_contains "Will run: echo gated at" "$out"            "diagnostic uses single space before 'at'"
assert_contains "gated"                  "$out"             "command exec'd after gate"
assert_contains "1.1.1.1 443"            "$(cat "$nc_log")" "nc called with default target"

# Leading-zero port: 08 is valid port 8. Pre-fix, the range check read it as
# octal — the check was silently skipped with a bash error on stderr, so the
# load-bearing assertion is that no "value too great" error appears.
out=$(NC_LOG=$nc_log PATH="$stub_dir:$PATH" ./schedule-network-task --gate x:08 1s echo gated 2>&1) || true
assert_contains "gated" "$out" "leading-zero port accepted (08 → 8)"
if [[ $out == *"value too great"* ]]; then
  printf '  FAIL: octal crash in port range check\n'; fail=1
else
  say "  ok: no octal crash in port range check"
fi

say
say "claude-in exec-chain argv fidelity (one arg per line via stub):"
NC_LOG=$nc_log CLAUDE_LOG=$claude_log PATH="$stub_dir:$PATH" ./claude-in 1s "two words" >/dev/null 2>&1 || true
assert_eq "$(argv -- "two words")" "$(cat "$claude_log")" "spaced prompt arrives as one arg behind --"

NC_LOG=$nc_log CLAUDE_LOG=$claude_log PATH="$stub_dir:$PATH" ./claude-in 1s "-leading-dash" >/dev/null 2>&1 || true
assert_eq "$(argv -- "-leading-dash")" "$(cat "$claude_log")" "dash-leading prompt survives behind --"

say
say "claude-resume-in session auto-resolution (UUID-named .jsonl only):"
fake_home=$(mktemp -d)
proj_dir="$fake_home/.claude/projects/${PWD//[\/.]/-}"
mkdir -p "$proj_dir"

touch "$proj_dir/stray-tool-output.jsonl"
assert_rejects "non-UUID .jsonl only" "no prior session" \
  env HOME="$fake_home" NC_LOG="$nc_log" CLAUDE_LOG="$claude_log" PATH="$stub_dir:$PATH" ./claude-resume-in 1s go
assert_rejects "bad duration surfaces before session resolution" "invalid duration" \
  env HOME="$fake_home" NC_LOG="$nc_log" CLAUDE_LOG="$claude_log" PATH="$stub_dir:$PATH" ./claude-resume-in xyz go

# Mixed dir: a newer stray file must not shadow the older real session.
uuid=11111111-1111-1111-1111-111111111111
touch -t 202601010000 "$proj_dir/$uuid.jsonl"
touch -t 202601020000 "$proj_dir/stray-tool-output.jsonl"
HOME="$fake_home" NC_LOG="$nc_log" CLAUDE_LOG="$claude_log" PATH="$stub_dir:$PATH" ./claude-resume-in 1s go >/dev/null 2>&1 || true
assert_eq "$(argv --resume "$uuid" -- go)" "$(cat "$claude_log")" "newest UUID resumed, newer stray skipped"

# Explicit UUID must exist at scheduling time — a typo'd id would otherwise
# fail hours later at wake.
assert_rejects "explicit nonexistent UUID" "session not found" \
  env HOME="$fake_home" NC_LOG="$nc_log" CLAUDE_LOG="$claude_log" PATH="$stub_dir:$PATH" \
  ./claude-resume-in 1s 22222222-2222-2222-2222-222222222222 go

HOME="$fake_home" NC_LOG="$nc_log" CLAUDE_LOG="$claude_log" PATH="$stub_dir:$PATH" ./claude-resume-in 1s "$uuid" "Continue this work." >/dev/null 2>&1 || true
assert_eq "$(argv --resume "$uuid" -- "Continue this work.")" "$(cat "$claude_log")" "explicit existing UUID: exact argv incl. spaced prompt"

rm -rf "$fake_home"

rm -rf "$stub_dir" "$nc_log" "$claude_log"

say
say "wait_for_network: survives unreachable target (regression: unbraced var before … tripped set -u):"
out=$(
  ./schedule-network-task --gate 127.0.0.1:1 1s echo x 2>&1 &
  pid=$!
  sleep 2
  kill $pid 2>/dev/null
  wait $pid 2>/dev/null
  true
)
if [[ $out == *"unbound variable"* ]]; then
  printf "  FAIL: crashed with unbound variable\n  output: %s\n" "$out"
  fail=1
elif [[ $out == *"Waiting for network"* ]]; then
  say "  ok: entered retry loop"
else
  printf "  FAIL: never reached retry loop\n  output: %s\n" "$out"
  fail=1
fi

say
say "wait_until: countdown is tty-only (non-tty stdout stays empty):"
out=$(wait_until "$(( $(date +%s) + 1 ))")
assert_eq "" "$out" "no countdown bytes in captured output"

say
say "wait_until: fake clock (date/sleep overridden inside the capture subshell):"
# shellcheck disable=SC2329  # date/sleep invoked indirectly by wait_until
out=$(
  FAKE_NOW=1000
  date()  { echo "$FAKE_NOW"; }
  sleep() { slept+="${slept:+ }$1"; FAKE_NOW=$(( FAKE_NOW + $1 )); }
  slept=""
  wait_until 1150
  echo "slept=[$slept] now=$FAKE_NOW"
)
assert_eq "slept=[60 60 30] now=1150" "$out" "150s chunks to 60 60 30, returns at target"

# Suspend catch-up: first sleep jumps the wall clock far past target — the
# re-anchor against date must exit after that single sleep, no extra chunks.
# shellcheck disable=SC2329  # date/sleep invoked indirectly by wait_until
out=$(
  FAKE_NOW=1000
  date()  { echo "$FAKE_NOW"; }
  sleep() { calls=$(( calls + 1 )); FAKE_NOW=$(( FAKE_NOW + 100000 )); }
  calls=0
  wait_until 1150
  echo "calls=$calls now=$FAKE_NOW"
)
assert_eq "calls=1 now=101000" "$out" "suspend overshoot exits after one sleep"

say
if (( fail )); then
  echo "FAILED"
  exit 1
fi
echo "PASS"
