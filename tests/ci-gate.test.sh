#!/usr/bin/env bash
# Runs the shell steps of blu-bot-pipeline.yml and ff-merge.yml against a stub `gh`.
# Needs bash, jq, python3 with PyYAML. Usage: bash tests/ci-gate.test.sh
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

extract() { # workflow-file step-name
  python3 -I -c '
import sys, yaml
steps = next(iter(yaml.safe_load(open(sys.argv[1]))["jobs"].values()))["steps"]
print(next(s["run"] for s in steps if s.get("name") == sys.argv[2]))' "$root/.github/workflows/$1" "$2"
}
extract blu-bot-pipeline.yml "Drive the admin promotion end to end" >"$tmp/blu.sh"
extract ff-merge.yml "Verify the promotion" >"$tmp/ff.sh"
# blu-bot promotes in a second step with its own app token.
extract blu-bot-pipeline.yml "Promote to production" >"$tmp/promote.sh" 2>/dev/null || : >"$tmp/promote.sh"

mkdir "$tmp/bin"
cat >"$tmp/bin/gh" <<'STUB'
#!/usr/bin/env bash
args="$*"; q=""; prev=""
for a in "$@"; do { [ "$prev" = --jq ] || [ "$prev" = -q ]; } && q="$a"; prev="$a"; done
out() { if [ -n "$q" ]; then jq -r "$q" <<<"$1"; else printf '%s\n' "$1"; fi; }
denied() { echo '{"message":"Resource not accessible by integration"}'; exit 1; }
case "$args" in
  "api -X POST "*pulls/8/reviews*) echo "$args" >>"$S/writes"
    [ -e "$S/move_after_approve" ] && jq '.head.sha="def"' "$S/pr8" >"$S/pr8.new" && mv "$S/pr8.new" "$S/pr8"; exit 0 ;;
  "api -X POST "*pulls/7/reviews*) echo "$args" >>"$S/writes"
    [ -e "$S/slow" ] && { rm -f "$S/n"; cp "$S/pending_runs" "$S/runs"; }; exit 0 ;;
  "api -X "*|"pr comment"*|"pr edit"*|"pr create"*) echo "$args" >>"$S/writes" ;;
  *collaborators*) out '{"permission":"admin"}' ;;
  *"actions/runs?"*) [ -e "$S/deny" ] && denied
    sha=${args#*head_sha=}; sha=${sha%%&*}; f="$S/runs_$sha"; [ -e "$f" ] || f="$S/runs"; out "$(cat "$f")" ;;
  */check-runs*) [ -e "$S/deny" ] && denied; out "$(cat "$S/checks")" ;;
  */status*) [ -e "$S/deny" ] && denied; out "$(cat "$S/status")" ;;
  */reviews*) if [ -e "$S/slept" ] && [ -e "$S/late_reviews" ]; then cat "$S/late_reviews"; else echo '[]'; fi ;;
  *branches/main*) echo '{}' ;;
  "pr list"*) out "$(cat "$S/promos")" ;;
  *pulls/7*) out "$(cat "$S/pr7")" ;;
  *pulls/8*) out "$(cat "$S/pr8")" ;;
  *) echo "unstubbed: $args" >&2; exit 9 ;;
esac
STUB
chmod +x "$tmp/bin/gh"
# sleep only moves the clock, so the 50 minute cap is testable.
cat >"$tmp/env.sh" <<'ENV'
sleep() {
  SECONDS=$((SECONDS + $1)); : >"$S/slept"
  if [ -e "$S/slow" ]; then
    echo >>"$S/n"
    [ "$(wc -l <"$S/n")" -lt 120 ] || cp "$S/green_runs" "$S/runs" # green after 40 minutes
  fi
}
ENV

pr() { # number base head-ref head-repo
  jq -n --arg b "$2" --arg r "$3" --arg f "$4" \
    '{state:"open", head:{sha:"abc", ref:$r, repo:{full_name:$f}}, base:{ref:$b}}'
}
run_() { # event conclusion [path] [status] [id]
  jq -n --arg e "$1" --arg c "$2" --arg p "${3:-.github/workflows/build.yml}" --arg s "${4:-completed}" --argjson i "${5:-1}" \
    '{id:$i, event:$e, conclusion:$c, path:$p, status:$s, head_branch:"staging"}'
}
runs() { printf '%s\n' "$@" | jq -s '{workflow_runs: map(select(. != null))}'; }

scenario() { # name; resets state to: green CI, same-repo feature PR
  name=$1; export S="$tmp/s"; rm -rf "$S"; mkdir "$S"; : >"$S/writes"
  pr 7 staging feature/x intempt/demo >"$S/pr7"
  pr 8 main staging intempt/demo >"$S/pr8"
  runs "$(run_ push success)" >"$S/runs"
  echo '{"check_runs":[]}' >"$S/checks"; echo '{"statuses":[]}' >"$S/status"
  echo '[{"number":8,"author":{"login":"github-actions"},"isCrossRepository":false}]' >"$S/promos"
  unset CI_GATE ALLOW_NO_CI
}
go() { # blu|ff
  local n=7 base=staging
  [ "$1" = ff ] && n=8 base=main
  : >"$S/out"
  env PATH="$tmp/bin:$PATH" BASH_ENV="$tmp/env.sh" S="$S" REPO=intempt/demo PR=$n BASE=$base ACTOR=admin \
    RUN_ID=999 DEFAULT_TOKEN=x GITHUB_OUTPUT="$S/out" RUNNER_TEMP="$S" CI_GATE="${CI_GATE:-}" ALLOW_NO_CI="${ALLOW_NO_CI:-}" \
    bash "$tmp/$1.sh" >"$S/log" 2>&1
  rc=$?
  local promo
  promo=$(sed -n 's/^promo=//p' "$S/out")
  if [ "$1" = blu ] && [ "$rc" -eq 0 ] && [ -n "$promo" ]; then
    env PATH="$tmp/bin:$PATH" BASH_ENV="$tmp/env.sh" S="$S" RUNNER_TEMP="$S" REPO=intempt/demo PR="$promo" FEATURE_PR=7 \
      ACTOR=admin RUN_ID=999 CI_GATE="${CI_GATE:-}" ALLOW_NO_CI="${ALLOW_NO_CI:-}" \
      bash "$tmp/promote.sh" >>"$S/log" 2>&1
    rc=$?
  fi
}
fails=0
check() { # description, command...
  local d=$1; shift
  if "$@"; then echo "ok   $name: $d"; else echo "FAIL $name: $d"; fails=$((fails + 1)); fi
}
passed() { [ "$rc" -eq 0 ]; }
refused() { [ "$rc" -ne 0 ] && grep -qi -- "$1" "$S/log"; }
merged() { grep -q 'pulls/7/merge' "$S/writes"; }
unmerged() { ! merged; }
warned() { grep -q 'pr comment.*Check results were not confirmed for' "$S/writes"; }
quiet() { ! warned; }
promoted() { grep -q '^sha=abc' "$S/out"; }

for w in blu ff; do
  done_ok() { if [ $w = blu ]; then passed && merged; else passed && promoted; fi; }
  blocked() { if [ $w = blu ]; then refused "$1" && unmerged; else refused "$1" && ! promoted; fi; }

  scenario "$w green"; go $w
  check "goes through without warning" done_ok; check "no warning" quiet

  scenario "$w unreadable, warn"; : >"$S/deny"; go $w
  check "goes through" done_ok; check "warns in the PR" warned

  scenario "$w unreadable, enforce"; : >"$S/deny"; CI_GATE=enforce; go $w
  check "refuses" blocked "cannot be read"

  scenario "$w no CI, warn"; runs >"$S/runs"; go $w
  check "goes through" done_ok; check "warns" warned

  scenario "$w no CI, enforce"; runs >"$S/runs"; CI_GATE=enforce; go $w
  check "refuses" blocked "no CI"

  scenario "$w no CI, allowed"; runs >"$S/runs"; CI_GATE=enforce; ALLOW_NO_CI=true; go $w
  check "goes through" done_ok; check "no warning" quiet

  scenario "$w red, enforce"; runs "$(run_ pull_request failure)" >"$S/runs"; CI_GATE=enforce; go $w
  check "refuses" blocked "not green"

  scenario "$w ignored runs"; CI_GATE=enforce
  runs "$(run_ push success)" "$(run_ schedule failure x.yml completed 2)" "$(run_ dynamic failure dynamic/dependabot completed 3)" \
    "$(run_ pull_request action_required x.yml completed 4)" "$(run_ workflow_dispatch failure x.yml completed 5)" \
    "$(run_ push failure .github/workflows/autopr.yaml completed 6)" >"$S/runs"
  echo '{"check_runs":[{"status":"completed","conclusion":"failure","details_url":"https://github.com/o/r/actions/runs/3/job/1"}]}' >"$S/checks"
  go $w; check "only push and pull_request runs count" done_ok

  scenario "$w outside check red"; CI_GATE=enforce
  echo '{"check_runs":[{"status":"completed","conclusion":"failure","details_url":"https://sonar.example/1"}]}' >"$S/checks"
  go $w; check "refuses" blocked "not green"

  scenario "$w never finishes, enforce"; CI_GATE=enforce; runs "$(run_ push "" x.yml in_progress)" >"$S/runs"; go $w
  check "stops at the cap" blocked "50 minutes"
done

scenario "blu red, warn"; runs "$(run_ push failure)" >"$S/runs"; go blu
check "still refuses readable red CI" refused "not green"

scenario "ff red, warn"; runs "$(run_ push failure)" >"$S/runs"; go ff
check "goes through" promoted; check "warns" warned

scenario "ff late review"; CI_GATE=enforce
runs "$(run_ push "" x.yml in_progress)" >"$S/runs"
echo '[{"state":"CHANGES_REQUESTED","user":{"login":"r"}}]' >"$S/late_reviews"
cat >>"$tmp/env.sh" <<'ENV'
if [ -e "$S/finish_on_sleep" ]; then
  sleep() { SECONDS=$((SECONDS + $1)); : >"$S/slept"; cp "$S/finish_on_sleep" "$S/runs"; }
fi
ENV
runs "$(run_ push success)" >"$S/finish_on_sleep"; go ff
check "review posted during the wait refuses" refused "changes requested"

scenario "blu fork head"; pr 7 staging feature/x someone/demo >"$S/pr7"; go blu
check "refuses" refused "fork"

scenario "blu fork promotion PR"
echo '[{"number":9,"author":{"login":"x"},"isCrossRepository":true},{"number":8,"author":{"login":"github-actions"},"isCrossRepository":false}]' >"$S/promos"
go blu
check "labels the same-repo PR" grep -q 'pr edit 8 ' "$S/writes"

scenario "blu unreadable head"; echo '{"state":"open","head":{"sha":"","ref":"feature/x","repo":{"full_name":"intempt/demo"}}}' >"$S/pr7"; go blu
check "refuses in warn mode" refused "head commit"; check "nothing merged" unmerged

scenario "blu new commit after approval"; : >"$S/move_after_approve"; go blu
check "refuses" refused "new commits"; check "promotion PR not labelled" bash -c '! grep -q "pr edit 8 " "$0"' "$S/writes"

scenario "blu two slow waits"; CI_GATE=enforce; : >"$S/slow"
runs "$(run_ push "" x.yml in_progress)" >"$S/pending_runs"; cp "$S/pending_runs" "$S/runs"
runs "$(run_ push success)" >"$S/green_runs"; go blu
check "each wait has its own 50 minutes" passed; check "promotion labelled" grep -q 'pr edit 8 ' "$S/writes"

scenario "blu red promotion PR"; pr 8 main staging intempt/demo | jq '.head.sha="bbb"' >"$S/pr8"
runs "$(run_ push failure)" >"$S/runs_bbb"; go blu
check "refuses" refused "not green"; check "feature PR was merged" merged
check "comments on the promotion PR" grep -q 'pr comment 8 .*refused.*admin-release' "$S/writes"
check "not on the merged PR" bash -c '! grep -q "pr comment 7 .*refused" "$0"' "$S/writes"
check "removes the label from the merged PR" grep -q 'issues/7/labels/admin-release' "$S/writes"

name="workflow text"
check "posted text is neutral" bash -c '! grep -rqE "continuing anyway|CI was not verified" "$0"' "$root/.github/workflows"
check "second step uses a fresh token" grep -q 'GH_TOKEN: ${{ steps.app2.outputs.token }}' "$root/.github/workflows/blu-bot-pipeline.yml"

echo "$fails failed"
[ "$fails" -eq 0 ]
