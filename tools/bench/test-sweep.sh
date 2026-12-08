#!/usr/bin/env bash
# tools/bench/test-sweep.sh [BENCH-DIR] — what sweep.sh and aggregate.py do
# with an invalid run, checked against stub curl and ros (no LLM, no cl-mcp).
#
# 1. The endpoint drops after the first run only: the sweep keeps that run
#    under invalid/, redoes it at once and ends with every run there;
#    aggregate.py counts it as redone and lists nothing missing.
# 2. That run's result is taken away, as an invalid run the sweep never redid
#    (sweep.sh before PR #14's review, finding 15): aggregate.py does not call
#    it redone, lists it as missing, and leaves its repetition out of the mean.
# 3. The endpoint drops after every run: the sweep stops, exit 2, after the
#    same run is invalid three times in a row, and runs nothing after it;
#    aggregate.py counts one invalid run, not three (PR #14 re-review).
# 4. The endpoint drops after the first two runs: the same run is invalid
#    twice, then redone; aggregate.py counts one run redone, with its two
#    attempts, not two runs.
#
# BENCH-DIR (default: this script's directory) is the tools/bench of the
# checkout to test. Snapshots and results go to a temporary directory.
set -uo pipefail

bench=$(cd "${1:-$(dirname "$0")}" && pwd)
repo=$(cd "$bench/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/clh-test-sweep.XXXXXX")
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/tasks/001-a" "$work/tasks/002-b" "$work/state"
echo '{}' > "$work/tasks/001-a/task.json"
echo '{}' > "$work/tasks/002-b/task.json"

# The endpoint answers /models unless a run has just taken it down: then one
# probe fails and the next answers again.
cat > "$work/bin/curl" <<'SH'
#!/usr/bin/env bash
if [ -f "$STUB_STATE/down" ]; then rm -f "$STUB_STATE/down"; exit 7; fi
echo '{"data":[{"id":"stub-model"}]}'
SH
# A run writes a DONE metadata.json; under STUB_DOWN=first the first run takes
# the endpoint down as it ends, under STUB_DOWN=twice the first two do, under
# STUB_DOWN=always every run does.
cat > "$work/bin/ros" <<'SH'
#!/usr/bin/env bash
n=$(cat "$STUB_STATE/calls" 2>/dev/null || echo 0); n=$((n + 1)); echo $n > "$STUB_STATE/calls"
if [ "$STUB_DOWN" = always ] || { [ "$STUB_DOWN" = first ] && [ $n -eq 1 ]; } \
   || { [ "$STUB_DOWN" = twice ] && [ $n -le 2 ]; }; then
  touch "$STUB_STATE/down"
fi
python3 - "$CLH_BENCH_RUN_DIR/metadata.json" "$(basename "$CLH_BENCH_FIXTURE")" \
  "$CLH_BENCH_REPETITION" <<'PY'
import json, sys
path, fixture, rep = sys.argv[1:]
json.dump({"fixture": fixture, "dial": "guided", "repetition": int(rep), "status": "done",
           "outcome": "D", "elapsed_s": 1}, open(path, "w"))
PY
SH
chmod +x "$work/bin/curl" "$work/bin/ros"

export PATH="$work/bin:$PATH" STUB_STATE="$work/state" CLH_BENCH_OUT="$work/out" \
       CLH_SNAPSHOT_ROOT="$work/snapshots" CLH_CL_MCP_REPO="$repo" CLH_CL_SPEC_REPO="$repo" \
       CL_HARNESS_LLM_BASE_URL=http://stub/v1 CL_HARNESS_LLM_API_KEY=k \
       CL_HARNESS_LLM_MODEL=stub-model
failed=0
check() {  # check DESCRIPTION COMMAND...
  local description=$1; shift
  if "$@"; then echo "ok   $description"; else echo "FAIL $description"; failed=1; fi
}
has() { grep -qF -- "$1" <<<"$2"; }
sweep() {  # sweep EXP: sets out and rc
  out=$("$bench/sweep.sh" --exp "$1" --dial guided --n 1 --fixtures "001 002" \
          --task-root "$work/tasks" --harness HEAD --cl-mcp HEAD --cl-spec HEAD 2>&1)
  rc=$?
}

export STUB_DOWN=first
sweep e1
e1=$work/out/e1
report=$(python3 "$bench/aggregate.py" "$e1")
check "1: the sweep ends with exit 0" test "$rc" -eq 0
check "1: the invalid run is kept under invalid/" test "$(ls "$e1/invalid" | wc -l)" -eq 1
check "1: the invalid run is redone" test -f "$e1/runs/001-a-r1/metadata.json"
check "1: the next run ran" test -f "$e1/runs/002-b-r1/metadata.json"
check "1: aggregate counts the run as redone" has "1 invalid (infrastructure; 1 redone)" "$report"
check "1: aggregate lists nothing missing" test -z "$(grep -F missing <<<"$report")"
check "1: the repetition is in the mean" has "over 1 complete repetition(s)" "$report"

rm -rf "$e1/runs/001-a-r1"
report=$(python3 "$bench/aggregate.py" "$e1")
check "2: aggregate does not call a run that is gone redone" \
      has "1 invalid (infrastructure; 0 redone)" "$report"
check "2: aggregate lists the missing run" has "missing runs (not counted): 001-a r1" "$report"
check "2: an incomplete repetition is not in the mean" \
      has "over 0 complete repetition(s) of 2 fixtures; not in the mean: r1 (1 of 2 runs)" "$report"

export STUB_DOWN=always
sweep e2
e2=$work/out/e2
check "3: the sweep stops with exit 2" test "$rc" -eq 2
check "3: it says which run was invalid three times" \
      has "001-a r1 was invalid 3 times in a row" "$out"
check "3: each invalid attempt is kept" test "$(ls "$e2/invalid" | wc -l)" -eq 3
check "3: nothing after it ran" test ! -e "$e2/runs/002-b-r1"
report=$(python3 "$bench/aggregate.py" "$e2")
check "3: aggregate counts one invalid run, with its attempts" \
      has "1 invalid (infrastructure; 0 redone; 3 attempts)" "$report"

rm -f "$STUB_STATE/calls"
export STUB_DOWN=twice
sweep e3
e3=$work/out/e3
report=$(python3 "$bench/aggregate.py" "$e3")
check "4: the sweep ends with exit 0" test "$rc" -eq 0
check "4: both invalid attempts are kept" test "$(ls "$e3/invalid" | wc -l)" -eq 2
check "4: aggregate counts one run redone, with its two attempts" \
      has "1 invalid (infrastructure; 1 redone; 2 attempts)" "$report"
check "4: aggregate lists nothing missing" test -z "$(grep -F missing <<<"$report")"

if [ $failed -ne 0 ]; then
  echo "--- last sweep output"; echo "$out"
  echo "--- last report"; echo "$report"
fi
exit $failed
