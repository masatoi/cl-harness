#!/usr/bin/env bash
# tools/bench/sweep.sh — sequential benchmark sweep with a manifest.
#
# Runs every (repetition x fixture) mission ONE AT A TIME (the local LLM
# endpoint dies under parallel load), repetition-major like the July protocol.
# cl-harness, cl-mcp and cl-spec are loaded from immutable snapshots
# (tools/bench/snapshot.sh), so a sweep is pinned to three commits and a
# working-tree edit cannot leak into it. Re-running the same command resumes:
# finished runs (runs/<fixture>-r<k>/metadata.json) are skipped, and the
# manifest must match or the sweep refuses to continue. A run after which the
# endpoint is down, or serves another model, is kept under invalid/ and redone
# at once; after three such runs in a row the sweep stops (exit 2).
#
# Usage:
#   tools/bench/sweep.sh --exp ID --dial legacy|scripted|guided|template \
#       --harness REV --cl-mcp REV --cl-spec REV [--n N] [--hint] \
#       [--fixtures "000 001 ..."] [--timeout SECS] [--acceptance tests|contracts] \
#       [--task-root DIR] [--legacy-budget july|matched] [--json-mode on|off]
# A fixture id names DIR/<id> or DIR/<id>-*; DIR defaults to the repository's
# benchmarks/ (mined PR tasks: --task-root ~/.local/share/cl-harness/tasks
# --fixtures "cl-spec-pr214 ..."). --legacy-budget matched gives the legacy dial
# as many tool calls as the next governor's 80 actions (july: its 20 turns).
# --json-mode on asks the endpoint for one JSON object per reply (response_format
# json_object), for the guided and scripted dials only (default off).
# Env: CL_HARNESS_LLM_BASE_URL / _API_KEY / _MODEL (required),
#      CLH_BENCH_OUT (default ~/.local/share/cl-harness/bench),
#      CLH_CL_MCP_REPO, CLH_CL_SPEC_REPO (default the local-projects checkouts).
set -uo pipefail

# The whole driver lives in a function that is called on the last line, so
# bash has parsed all of it before running any: editing this file while a
# sweep runs cannot make the running sweep read shifted text.
sweep_main() {

die() { echo "sweep.sh: $*" >&2; exit 2; }

exp="" dial="" n=1 hint=0 harness="" clmcp="" clspec="" timeout_s=1800 acceptance=tests
fixtures="000 001 002 003 004 005 006 007 008 009 010 011" task_root="" legacy_budget=july
json_mode=off
while [ $# -gt 0 ]; do
  case "$1" in
    --exp) exp=$2; shift 2 ;;
    --dial) dial=$2; shift 2 ;;
    --n) n=$2; shift 2 ;;
    --hint) hint=1; shift ;;
    --fixtures) fixtures=$2; shift 2 ;;
    --harness) harness=$2; shift 2 ;;
    --cl-mcp) clmcp=$2; shift 2 ;;
    --cl-spec) clspec=$2; shift 2 ;;
    --timeout) timeout_s=$2; shift 2 ;;
    --acceptance) acceptance=$2; shift 2 ;;
    --task-root) task_root=$2; shift 2 ;;
    --legacy-budget) legacy_budget=$2; shift 2 ;;
    --json-mode) json_mode=$2; shift 2 ;;
    *) die "unknown argument $1" ;;
  esac
done
[ -n "$exp" ] && [ -n "$dial" ] && [ -n "$harness" ] && [ -n "$clmcp" ] && [ -n "$clspec" ] \
  || die "--exp, --dial, --harness, --cl-mcp and --cl-spec are required"
case "$legacy_budget" in july|matched) ;; *) die "--legacy-budget must be july or matched" ;; esac
case "$json_mode" in on|off) ;; *) die "--json-mode must be on or off" ;; esac
case "$json_mode:$dial" in on:guided|on:scripted|off:*) ;; *) die "--json-mode on is for the guided and scripted dials" ;; esac
: "${CL_HARNESS_LLM_BASE_URL:?}" "${CL_HARNESS_LLM_API_KEY:?}" "${CL_HARNESS_LLM_MODEL:?}"

repo=$(cd "$(dirname "$0")/../.." && pwd)
task_root=$(cd "${task_root:-$repo/benchmarks}" && pwd) || die "no task root ${task_root}"
mcp_repo=${CLH_CL_MCP_REPO:-$HOME/.roswell/local-projects/cl-ai-project/cl-mcp}
spec_repo=${CLH_CL_SPEC_REPO:-$HOME/.roswell/local-projects/cl-spec}
out_root=${CLH_BENCH_OUT:-$HOME/.local/share/cl-harness/bench}
exp_dir=$out_root/$exp

clh_dir=$("$repo/tools/bench/snapshot.sh" "$repo" "$harness") || exit 2
mcp_dir=$("$repo/tools/bench/snapshot.sh" "$mcp_repo" "$clmcp") || exit 2
spec_dir=$("$repo/tools/bench/snapshot.sh" "$spec_repo" "$clspec") || exit 2
clh_sha=$(cat "$clh_dir/.snapshot-commit")
mcp_sha=$(cat "$mcp_dir/.snapshot-commit")
spec_sha=$(cat "$spec_dir/.snapshot-commit")

# Up means serving the experiment's model, not just answering /models: on
# 2026-11-30 the server came back with another model, every call got 404, and
# 14 runs "failed" in 3 s before anyone noticed. A wrong model is an outage.
endpoint_up() {
  curl -s -m 10 "$CL_HARNESS_LLM_BASE_URL/models" 2>/dev/null \
    | python3 -c 'import json, sys
try:
    ids = [m["id"] for m in json.load(sys.stdin)["data"]]
except Exception:
    sys.exit(1)
sys.exit(0 if sys.argv[1] in ids else 1)' "$CL_HARNESS_LLM_MODEL"
}
wait_endpoint() {
  local waited=0
  until endpoint_up; do
    [ $waited -ge 1800 ] && return 1
    echo "[$(date +%T)] endpoint down, or not serving $CL_HARNESS_LLM_MODEL; waiting ($waited s)" >&2
    sleep 30; waited=$((waited + 30))
  done
}

mkdir -p "$exp_dir/runs" "$exp_dir/invalid"
wait_endpoint || die "LLM endpoint unreachable"
served=$(curl -s -m 10 "$CL_HARNESS_LLM_BASE_URL/models" \
  | python3 -c 'import json,sys; print(",".join(m["id"] for m in json.load(sys.stdin)["data"]))')

# The runner is copied into the experiment so editing it mid-sweep is harmless.
[ -f "$exp_dir/run-fixture.lisp" ] || cp "$repo/tools/bench/run-fixture.lisp" "$exp_dir/"
runner_sha=$(git hash-object "$exp_dir/run-fixture.lisp")

python3 - "$exp_dir/manifest.json" <<PY || exit 2
import json, os, socket, sys, datetime
path = sys.argv[1]
want = {
  "experiment": "$exp", "dial": "$dial", "hint": bool($hint), "acceptance": "$acceptance",
  "repetitions": int("$n"),
  "fixtures": "$fixtures".split(), "task_root": "$task_root", "timeout_s": int("$timeout_s"),
  "legacy_budget": "$legacy_budget", "json_mode": "$json_mode",
  "harness": {"rev": "$harness", "sha": "$clh_sha", "dir": "$clh_dir"},
  "cl_mcp": {"rev": "$clmcp", "sha": "$mcp_sha", "dir": "$mcp_dir"},
  "cl_spec": {"rev": "$clspec", "sha": "$spec_sha", "dir": "$spec_dir"},
  "model": "$CL_HARNESS_LLM_MODEL", "endpoint": "$CL_HARNESS_LLM_BASE_URL",
  "runner_blob": "$runner_sha",
}
pinned = ["dial", "hint", "acceptance", "fixtures", "task_root", "legacy_budget", "json_mode",
          "harness",
          "cl_mcp", "cl_spec", "model", "runner_blob"]
if os.path.exists(path):
    have = json.load(open(path))
    # manifests written before the field existed
    defaults = {"acceptance": "tests", "task_root": "$repo/benchmarks", "legacy_budget": "july",
                "json_mode": "off"}
    bad = [k for k in pinned if have.get(k, defaults.get(k)) != want[k]]
    if bad:
        sys.exit("manifest mismatch on %s: refusing to resume a different experiment" % bad)
    have["repetitions"] = max(have.get("repetitions", 0), want["repetitions"])
    json.dump(have, open(path, "w"), indent=2)
else:
    want.update({"served_models": "$served", "host": socket.gethostname(),
                 "created_at": datetime.datetime.now().astimezone().isoformat(),
                 "protocol": "sequential; one standalone process per mission; "
                             "see tools/bench/README.md"})
    json.dump(want, open(path, "w"), indent=2)
PY

for r in $(seq 1 "$n"); do
  for f in $fixtures; do
    if [ -d "$task_root/$f" ]; then fixture=$task_root/$f
    else fixture=$(ls -d "$task_root/$f"-* 2>/dev/null | head -1); fi
    [ -n "$fixture" ] || die "no fixture $task_root/$f or $task_root/$f-*"
    id=$(basename "$fixture")
    run_dir=$exp_dir/runs/$id-r$r
    [ -f "$run_dir/metadata.json" ] && continue
    attempt=0
    while :; do
      attempt=$((attempt + 1))
      wait_endpoint || die "LLM endpoint unreachable; resume later with the same command"
      rm -rf "$run_dir"; mkdir -p "$run_dir"
      env CL_SOURCE_REGISTRY="(:source-registry (:directory \"$clh_dir/\") :inherit-configuration)" \
          CLH_BENCH_FIXTURE="$fixture" CLH_BENCH_DIAL="$dial" CLH_BENCH_RUN_DIR="$run_dir/" \
          CLH_BENCH_HINT="$hint" CLH_BENCH_REPETITION="$r" CLH_BENCH_ACCEPTANCE="$acceptance" \
          CLH_BENCH_LEGACY_BUDGET="$legacy_budget" CLH_BENCH_JSON_MODE="$json_mode" \
          CLH_CL_MCP_DIR="$mcp_dir" CLH_CL_SPEC_DIR="$spec_dir" \
          CLH_BENCH_HARNESS_SHA="$clh_sha" CLH_BENCH_CL_MCP_SHA="$mcp_sha" \
          CLH_BENCH_CL_SPEC_SHA="$spec_sha" \
          timeout --kill-after=60 "$timeout_s" ros run --load "$exp_dir/run-fixture.lisp" \
          > "$run_dir/stdout.log" 2>&1
      rc=$?
      endpoint_up && break
      # 10/23 §7: an infrastructure failure is not an agent failure. Keep the
      # record, take the run out of the denominator, and redo it, here and
      # now: a sweep that moved on left the run missing and still said
      # complete (PR #14 review, finding 15). The attempt in the name keeps
      # two failures in one second apart (mv would put the second inside the
      # first).
      inv=$exp_dir/invalid/$id-r$r-$(date +%s)-$attempt
      mv "$run_dir" "$inv"
      echo "endpoint down, or not serving $CL_HARNESS_LLM_MODEL, after the run (exit $rc)" > "$inv/INVALID"
      echo "[$(date +%T)] $exp $id r$r INVALID (endpoint down or another model); redoing it"
      [ $attempt -lt 3 ] \
        || die "$id r$r was invalid $attempt times in a row; resume later with the same command"
    done
    if [ ! -f "$run_dir/metadata.json" ]; then
      python3 - "$run_dir/metadata.json" "$id" "$dial" "$r" "$rc" <<'PY'
import json, sys
path, fid, dial, rep, rc = sys.argv[1:]
rc = int(rc)
json.dump({"fixture": fid, "dial": dial, "repetition": int(rep),
           "status": "timeout" if rc == 124 else "runner-crash",
           "outcome": "T" if rc == 124 else "E", "exit_code": rc,
           "reason": "wall-clock limit" if rc == 124 else "runner exited without metadata"},
          open(path, "w"))
PY
    fi
    echo "[$(date +%T)] $exp $id r$r -> $(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["outcome"], d["status"], round(d.get("elapsed_s") or 0), "s")' "$run_dir/metadata.json")"
  done
done
echo "[$(date +%T)] $exp complete"
}

sweep_main "$@"
exit $?
