#!/usr/bin/env bash
# Wait until the Workers Build for one git commit finishes, then exit 0
# on build_outcome=success and 1 otherwise. Exit 2 on timeout.
#
# Requires cf 1.0.x (https://developers.cloudflare.com/cf/) and jq.
# cf builds list has no commit or branch filter; this script reads
# build_trigger_metadata from the JSON result.

set -euo pipefail
# Command substitutions do not inherit errexit unless this is on. Without it,
# a failed `cf` inside $(...) is ignored and the poll continues.
shopt -s inherit_errexit

usage() {
  cat <<'EOF'
Usage: wait-for-build.sh [options]

Wait for the Workers Build of one commit and print one result line.

Options:
  --commit SHA         Commit to match (default: $COMMIT_SHA, else git HEAD)
  --branch NAME        build_trigger_metadata.branch (default: $BRANCH or main)
  --any-branch         Do not filter on branch
  --script-tag TAG     Worker script tag for `cf builds list --worker`
                       (default: $WORKER_SCRIPT_TAG)
  --worker-name NAME   Resolve the script tag with `cf workers scripts search`
                       (default: $WORKER_NAME). Ignored when a script tag is set.
  --timeout SECONDS    Give up after this many seconds (default: $TIMEOUT_SECONDS or 900)
  --interval SECONDS   Pause between polls (default: $INTERVAL_SECONDS or 15)
  --per-page N         Page size for `cf builds list` (default: $PER_PAGE or 100, max 100)
  --max-pages N        Pages to scan while looking for the commit (default: $MAX_PAGES or 20)
  --cf PATH            cf executable (default: $CF or cf)
  -h, --help           Show this help

Exit codes:
  0  build_outcome is success
  1  the build finished with another outcome, or the arguments / cf call failed
  2  no finished build for this commit before the timeout

The list API returns status queued, initializing, running, or stopped.
build_outcome is success, fail, skipped, cancelled, or terminated once the
build has stopped. A stopped build counts as finished.

Authentication is whatever `cf` already uses. In CI set CLOUDFLARE_API_TOKEN
and CLOUDFLARE_ACCOUNT_ID. Do not pass --quiet: in cf 1.0.0 that flag hides
the JSON result.
EOF
}

die() {
  echo "wait-for-build: $*" >&2
  exit 1
}

commit=${COMMIT_SHA:-}
branch=${BRANCH:-main}
script_tag=${WORKER_SCRIPT_TAG:-}
worker_name=${WORKER_NAME:-}
timeout=${TIMEOUT_SECONDS:-900}
interval=${INTERVAL_SECONDS:-15}
per_page=${PER_PAGE:-100}
max_pages=${MAX_PAGES:-20}
CF_BIN=${CF:-cf}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --commit)
      commit=${2:?--commit needs a value}
      shift 2
      ;;
    --branch)
      branch=${2:?--branch needs a value}
      shift 2
      ;;
    --any-branch)
      branch=""
      shift
      ;;
    --script-tag)
      script_tag=${2:?--script-tag needs a value}
      shift 2
      ;;
    --worker-name)
      worker_name=${2:?--worker-name needs a value}
      shift 2
      ;;
    --timeout)
      timeout=${2:?--timeout needs a value}
      shift 2
      ;;
    --interval)
      interval=${2:?--interval needs a value}
      shift 2
      ;;
    --per-page)
      per_page=${2:?--per-page needs a value}
      shift 2
      ;;
    --max-pages)
      max_pages=${2:?--max-pages needs a value}
      shift 2
      ;;
    --cf)
      CF_BIN=${2:?--cf needs a value}
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    *)
      die "unknown argument: $1 (see --help)"
      ;;
  esac
done

command -v jq >/dev/null 2>&1 || die "jq is required"

if [[ -z "$commit" ]]; then
  commit=$(git rev-parse HEAD 2>/dev/null || true)
fi
[[ -n "$commit" ]] || die "pass --commit or set COMMIT_SHA"
[[ "$commit" =~ ^[0-9a-fA-F]{7,64}$ ]] || die "commit must be 7 to 64 hex characters (SHA-1 or SHA-256)"

[[ "$timeout" =~ ^[0-9]+$ && "$timeout" -ge 1 ]] || die "--timeout must be a positive integer"
[[ "$interval" =~ ^[0-9]+$ && "$interval" -ge 1 ]] || die "--interval must be a positive integer"
[[ "$per_page" =~ ^[0-9]+$ && "$per_page" -ge 1 && "$per_page" -le 100 ]] || die "--per-page must be 1 to 100"
[[ "$max_pages" =~ ^[0-9]+$ && "$max_pages" -ge 1 && "$max_pages" -le 50 ]] || die "--max-pages must be 1 to 50"

if [[ -z "$script_tag" && -z "$worker_name" ]]; then
  die "pass --script-tag or --worker-name (or set WORKER_SCRIPT_TAG / WORKER_NAME)"
fi

command -v "$CF_BIN" >/dev/null 2>&1 || die "cf executable not found: $CF_BIN"

# List responses are a JSON array (cf unwraps result). Also accept the raw
# API envelope { "result": [ ... ] } so a recorded response can be replayed.
# shellcheck disable=SC2016 # jq uses $commit and $branch; the shell must not expand them.
BUILDS_FILTER='
def items:
  if type == "array" then .
  elif (type == "object" and ((.result | type) == "array")) then .result
  else error("expected a JSON array of builds")
  end;
def matches_hash:
  (.build_trigger_metadata.commit_hash // "" | ascii_downcase) as $h
  | ($commit | ascii_downcase) as $c
  | $h != "" and (
      $h == $c
      or (
        ($h | length) >= 12 and ($c | length) >= 12
        and (($c | startswith($h)) or ($h | startswith($c)))
      )
    );
[items[]
  | select(matches_hash)
  | select($branch == "" or ((.build_trigger_metadata.branch // "") == $branch))]
'

cf_capture() {
  local err_file out_file status
  err_file=$(mktemp)
  out_file=$(mktemp)
  set +e
  "$CF_BIN" "$@" >"$out_file" 2>"$err_file"
  status=$?
  set -e
  if [[ -s "$err_file" ]]; then
    cat "$err_file" >&2
  fi
  if [[ "$status" -ne 0 ]]; then
    rm -f "$err_file" "$out_file"
    echo "wait-for-build: cf $* failed with exit ${status}" >&2
    exit "$status"
  fi
  cat "$out_file"
  rm -f "$err_file" "$out_file"
}

json_items_length() {
  jq -r '
    if type == "array" then length
    elif (type == "object" and ((.result | type) == "array")) then (.result | length)
    else error("expected a JSON array")
    end
  ' <<<"$1"
}

# Print the newest matching build as one JSON object, or nothing.
scan_builds() {
  local page_limit=$1
  local page=1
  local matches='[]'
  local json page_matches count
  while (( page <= page_limit )); do
    json=$(cf_capture builds list --worker "$script_tag" --page "$page" --per-page "$per_page") || exit $?
    page_matches=$(jq -c --arg commit "$commit" --arg branch "$branch" "$BUILDS_FILTER" <<<"$json") || exit $?
    matches=$(jq -c --argjson extra "$page_matches" '. + $extra' <<<"$matches") || exit $?
    count=$(json_items_length "$json") || exit $?
    echo "wait-for-build: listed page ${page}, ${count} build(s)" >&2
    if (( count < per_page )); then
      break
    fi
    if (( page == page_limit )); then
      echo "wait-for-build: stopped after ${page_limit} page(s); raise --max-pages if this commit is older than that window" >&2
    fi
    page=$((page + 1))
  done
  jq -c 'sort_by(.created_on // "") | if length == 0 then empty else .[-1] end' <<<"$matches"
}

resolve_script_tag() {
  if [[ -n "$script_tag" ]]; then
    printf '%s\n' "$script_tag"
    return
  fi
  local page=1
  local found='[]'
  local json count page_hits
  while (( page <= 5 )); do
    json=$(cf_capture workers scripts search --name "$worker_name" --page "$page" --per-page "$per_page") || exit $?
    page_hits=$(jq -c --arg name "$worker_name" '
      def items:
        if type == "array" then .
        elif (type == "object" and ((.result | type) == "array")) then .result
        else error("expected a JSON array of scripts")
        end;
      [items[] | select(.script_name == $name or .service_name == $name)]
    ' <<<"$json") || exit $?
    found=$(jq -c --argjson extra "$page_hits" '. + $extra' <<<"$found") || exit $?
    count=$(json_items_length "$json") || exit $?
    if (( count < per_page )); then
      break
    fi
    page=$((page + 1))
  done
  local picked
  picked=$(jq -r '
    unique_by(.id)
    | if length == 0 then ""
      elif length == 1 then .[0].id
      else
        (map(select(.environment_is_default == true)) | unique_by(.id)) as $defaults
        | if ($defaults | length) == 1 then $defaults[0].id
          else "ambiguous"
          end
      end
  ' <<<"$found")
  if [[ -z "$picked" ]]; then
    die "no Worker script named ${worker_name}. Pass --script-tag (the id from cf workers scripts search)."
  fi
  if [[ "$picked" == "ambiguous" ]]; then
    jq -c '.[] | {id, script_name, service_name, environment_name, environment_is_default}' <<<"$found" >&2
    die "more than one script matches ${worker_name}. Pass --script-tag."
  fi
  printf '%s\n' "$picked"
}

normalize_build() {
  jq -c '
    if (type == "object" and ((.build_uuid | type) == "string")) then .
    elif (type == "object" and ((.result.build_uuid | type) == "string")) then .result
    else error("expected a build object")
    end
  ' <<<"$1"
}

report() {
  local outcome=$1 uuid=$2 status=$3
  local shown_branch=${branch:-any}
  local line="build_uuid=${uuid} status=${status} build_outcome=${outcome} commit=${commit} branch=${shown_branch} script_tag=${script_tag}"
  printf '%s\n' "$line"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    # shellcheck disable=SC2016 # backticks are Markdown, not command substitution.
    printf -- '- Workers Build `%s` for `%s` on `%s`: **%s** (status `%s`)\n' \
      "$uuid" "$commit" "$shown_branch" "$outcome" "$status" >>"$GITHUB_STEP_SUMMARY"
  fi
}

finish_if_stopped() {
  local build_json=$1
  local status outcome uuid
  status=$(jq -r '.status // ""' <<<"$build_json")
  outcome=$(jq -r '.build_outcome // ""' <<<"$build_json")
  uuid=$(jq -r '.build_uuid // ""' <<<"$build_json")
  [[ "$status" == "stopped" ]] || return 1
  if [[ "$outcome" == "success" ]]; then
    report "$outcome" "$uuid" "$status"
    exit 0
  fi
  report "${outcome:-unknown}" "$uuid" "$status"
  exit 1
}

script_tag=$(resolve_script_tag) || exit $?
echo "wait-for-build: script tag ${script_tag}, commit ${commit}, branch ${branch:-any}" >&2

start=$SECONDS
current_uuid=""
current_created=""

while (( SECONDS - start < timeout )); do
  page_limit=$max_pages
  if [[ -n "$current_uuid" ]]; then
    page_limit=1
  fi
  candidate=$(scan_builds "$page_limit") || exit $?
  if [[ -n "$candidate" ]]; then
    cand_uuid=$(jq -r '.build_uuid // ""' <<<"$candidate") || exit $?
    cand_created=$(jq -r '.created_on // ""' <<<"$candidate") || exit $?
    if [[ -z "$current_uuid" || "$cand_created" > "$current_created" ]]; then
      current_uuid=$cand_uuid
      current_created=$cand_created
    fi
  fi

  if [[ -n "$current_uuid" ]]; then
    raw_build=$(cf_capture builds get "$current_uuid") || exit $?
    detailed=$(normalize_build "$raw_build") || exit $?
    got_created=$(jq -r '.created_on // ""' <<<"$detailed") || exit $?
    if [[ -n "$got_created" ]]; then
      current_created=$got_created
    fi
    if finish_if_stopped "$detailed"; then
      :
    fi
    echo "wait-for-build: build ${current_uuid} status $(jq -r '.status // ""' <<<"$detailed") outcome $(jq -r '.build_outcome // ""' <<<"$detailed")" >&2
  else
    echo "wait-for-build: no build yet for commit ${commit}" >&2
  fi

  remaining=$((timeout - (SECONDS - start)))
  if (( remaining <= 0 )); then
    break
  fi
  if (( interval < remaining )); then
    sleep "$interval"
  else
    sleep "$remaining"
  fi
done

echo "wait-for-build: timed out after ${timeout}s waiting for commit ${commit} (script tag ${script_tag}, branch ${branch:-any})" >&2
if [[ -n "$current_uuid" ]]; then
  echo "wait-for-build: last build seen was ${current_uuid}" >&2
fi
exit 2
