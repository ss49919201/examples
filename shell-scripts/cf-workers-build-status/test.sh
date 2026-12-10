#!/usr/bin/env bash
# Exercise wait-for-build.sh without a Cloudflare token. A fake cf prints the
# JSON shapes documented for `cf builds list` and `cf builds get`.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")" && pwd)
WAIT="$ROOT/wait-for-build.sh"
FAKE="$ROOT/test/fake-cf"
COMMIT="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
TAG="0123456789abcdef0123456789abcdef"
failures=0
LAST_STDOUT=""
LAST_STDERR=""
LAST_LOG=""

command -v jq >/dev/null 2>&1 || {
  echo "jq is required" >&2
  exit 1
}

bash -n "$WAIT"
bash -n "$FAKE"

if [[ ! -x "$WAIT" || ! -x "$FAKE" ]]; then
  echo "wait-for-build.sh and test/fake-cf must be executable" >&2
  exit 1
fi

workflow_a="$ROOT/workflow.yml"
workflow_b="$ROOT/../../.github/workflows/cf-workers-build-status.yml"
if ! cmp -s "$workflow_a" "$workflow_b"; then
  echo "FAIL workflow.yml and .github/workflows/cf-workers-build-status.yml differ" >&2
  failures=$((failures + 1))
else
  echo "ok workflow copies match"
fi

"$WAIT" --help >/dev/null
echo "ok help"

expect_fail() {
  local title=$1
  shift
  local errfile status
  errfile=$(mktemp)
  set +e
  "$WAIT" "$@" >"$errfile" 2>&1
  status=$?
  set -e
  if [[ "$status" -eq 0 ]]; then
    echo "FAIL ${title}: expected non-zero" >&2
    cat "$errfile" >&2
    failures=$((failures + 1))
  else
    echo "ok ${title}"
  fi
  rm -f "$errfile"
}

expect_fail "missing worker" --commit "$COMMIT" --timeout 5
expect_fail "bad commit" --commit not-a-sha --script-tag "$TAG"
expect_fail "unknown flag" --not-a-flag
expect_fail "per-page zero" --commit "$COMMIT" --script-tag "$TAG" --per-page 0

run_case() {
  local title=$1 scenario=$2 expect=$3
  shift 3
  local state log errfile stdout status
  state=$(mktemp -d)
  log=$(mktemp)
  errfile=$(mktemp)
  export CF_FAKE_SCENARIO=$scenario CF_FAKE_STATE=$state CF_FAKE_LOG=$log
  set +e
  stdout=$("$WAIT" --cf "$FAKE" "$@" 2>"$errfile")
  status=$?
  set -e
  LAST_STDOUT=$stdout
  LAST_STDERR=$(cat "$errfile")
  LAST_LOG=$(cat "$log")
  rm -rf "$state"
  rm -f "$log" "$errfile"
  if [[ "$status" -ne "$expect" ]]; then
    echo "FAIL ${title}: exit ${status}, want ${expect}" >&2
    printf 'stdout: %s\n' "$LAST_STDOUT" >&2
    printf 'stderr:\n%s\n' "$LAST_STDERR" >&2
    printf 'log:\n%s\n' "$LAST_LOG" >&2
    failures=$((failures + 1))
    return
  fi
  echo "ok ${title}"
}

assert_stdout() {
  local title=$1 needle=$2
  if [[ "$LAST_STDOUT" != *"$needle"* ]]; then
    echo "FAIL ${title}: stdout missing [${needle}]" >&2
    printf '%s\n' "$LAST_STDOUT" >&2
    failures=$((failures + 1))
  fi
}

assert_stderr() {
  local title=$1 needle=$2
  if [[ "$LAST_STDERR" != *"$needle"* ]]; then
    echo "FAIL ${title}: stderr missing [${needle}]" >&2
    printf '%s\n' "$LAST_STDERR" >&2
    failures=$((failures + 1))
  fi
}

assert_log() {
  local title=$1 needle=$2
  if [[ "$LAST_LOG" != *"$needle"* ]]; then
    echo "FAIL ${title}: cf log missing [${needle}]" >&2
    printf '%s\n' "$LAST_LOG" >&2
    failures=$((failures + 1))
  fi
}

refuse_log() {
  local title=$1 needle=$2
  if [[ "$LAST_LOG" == *"$needle"* ]]; then
    echo "FAIL ${title}: cf log unexpectedly contains [${needle}]" >&2
    printf '%s\n' "$LAST_LOG" >&2
    failures=$((failures + 1))
  fi
}

base=(--commit "$COMMIT" --script-tag "$TAG" --timeout 4 --interval 1 --per-page 50 --max-pages 5)

run_case "success" success 0 "${base[@]}"
assert_stdout "success line" "build_outcome=success"
assert_stdout "success uuid" "build_uuid=22222222-2222-4222-8222-222222222222"
assert_log "success lists" "builds list --worker ${TAG}"
assert_log "success gets" "builds get 22222222-2222-4222-8222-222222222222"
refuse_log "no branch flag" "--branch"
refuse_log "no commit flag" "--commit-hash"

run_case "fail outcome" fail 1 "${base[@]}"
assert_stdout "fail line" "build_outcome=fail"

run_case "skipped outcome" skipped 1 "${base[@]}"
assert_stdout "skipped line" "build_outcome=skipped"

run_case "newest running then success" newest-running 0 \
  --commit "$COMMIT" --script-tag "$TAG" --timeout 8 --interval 1 --per-page 50 --max-pages 5
assert_stdout "follows newer uuid" "build_uuid=22222222-2222-4222-8222-222222222222"
refuse_log "does not get the older success" "builds get 11111111-1111-4111-8111-111111111111"
gets=$(grep -c 'builds get' <<<"$LAST_LOG" || true)
if [[ "$gets" -lt 2 ]]; then
  echo "FAIL newest-running: expected at least 2 gets, got ${gets}" >&2
  failures=$((failures + 1))
fi

run_case "timeout" empty 2 \
  --commit "$COMMIT" --script-tag "$TAG" --timeout 2 --interval 1 --per-page 50 --max-pages 5
lists=$(grep -c 'builds list' <<<"$LAST_LOG" || true)
if [[ "$lists" -lt 2 ]]; then
  echo "FAIL timeout: expected at least 2 lists, got ${lists}" >&2
  failures=$((failures + 1))
fi

run_case "cf error" cf-error 1 "${base[@]}"
assert_stderr "cf error text" "cf builds list"

run_case "other branch ignored" feature-only 2 \
  --commit "$COMMIT" --branch main --script-tag "$TAG" --timeout 2 --interval 1 --per-page 50 --max-pages 5

run_case "any branch" feature-only 0 \
  --commit "$COMMIT" --any-branch --script-tag "$TAG" --timeout 4 --interval 1 --per-page 50 --max-pages 5
assert_stdout "any branch success" "branch=any"

run_case "prefix of at least 12" prefix 0 \
  --commit "aaaaaaaaaaaa" --script-tag "$TAG" --timeout 4 --interval 1 --per-page 50 --max-pages 5
assert_stdout "prefix matched" "build_outcome=success"

run_case "short prefix does not match" short-prefix 2 \
  --commit "aaaaaaa" --script-tag "$TAG" --timeout 2 --interval 1 --per-page 50 --max-pages 5

run_case "second page" page2 0 \
  --commit "$COMMIT" --script-tag "$TAG" --timeout 4 --interval 1 --per-page 2 --max-pages 5
assert_log "scanned page 2" "builds list --worker ${TAG} --page 2"
assert_stdout "page 2 uuid" "build_uuid=44444444-4444-4444-8444-444444444444"

run_case "api envelope" envelope 0 "${base[@]}"
assert_stdout "envelope success" "build_outcome=success"

run_case "worker name" name-lookup 0 \
  --commit "$COMMIT" --worker-name example-worker --timeout 4 --interval 1 --per-page 50 --max-pages 5
assert_log "resolved tag" "builds list --worker ${TAG}"
assert_log "searched by name" "workers scripts search --name example-worker"

run_case "default environment" name-default 0 \
  --commit "$COMMIT" --worker-name example-worker --timeout 4 --interval 1 --per-page 50 --max-pages 5
assert_log "picked default tag" "builds list --worker ${TAG}"

run_case "ambiguous name" name-ambiguous 1 \
  --commit "$COMMIT" --worker-name example-worker --timeout 4 --interval 1
assert_stderr "ambiguous" "more than one script"

run_case "partial name is not exact" name-missing 1 \
  --commit "$COMMIT" --worker-name example-worker --timeout 4 --interval 1
assert_stderr "missing name" "no Worker script named example-worker"

summary=$(mktemp)
export GITHUB_STEP_SUMMARY=$summary
run_case "step summary" success 0 "${base[@]}"
unset GITHUB_STEP_SUMMARY
if ! grep -q 'Workers Build' "$summary"; then
  echo "FAIL step summary was not written" >&2
  failures=$((failures + 1))
else
  echo "ok step summary"
fi
rm -f "$summary"

if [[ "$failures" -ne 0 ]]; then
  echo "${failures} failure(s)" >&2
  exit 1
fi
echo "all checks passed"
