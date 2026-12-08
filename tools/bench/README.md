# tools/bench — reproducible benchmark sweeps

The July 2026 sweeps ran from scripts in `/tmp` and a session scratchpad; the
scripts and every event log were lost with them, so none of those numbers can
be re-run as recorded. This directory is their committed successor. Every
result it produces names the exact commits it ran on and can be re-run with
one command.

## Invariants

- **One mission at a time.** The local LLM endpoint dies under parallel load
  (three concurrent harnesses took it down for ~15 minutes). `sweep.sh` runs
  strictly sequentially and waits for the endpoint before every run.
- **Pinned code.** cl-harness, cl-mcp and cl-spec are loaded from immutable
  `git archive` snapshots (`snapshot.sh`), pinned through `CL_SOURCE_REGISTRY`.
  The pin reaches cl-mcp's pool workers, which inherit the server's environment
  but not its ASDF state; a working-tree edit cannot leak into a running sweep.
  The runner itself is copied into the experiment on first use.
- **Durable results.** `~/.local/share/cl-harness/bench/<experiment>/`
  (override with `CLH_BENCH_OUT`). Never `/tmp` or a scratchpad.
- **I3 audit.** Every next-dial DONE must carry a green `clean-verification`
  oracle result in its event log; `aggregate.py` lists any that does not.
- **Infrastructure failures are not agent failures.** A run after which the
  endpoint is down, or serves another model, moves to `invalid/` with a
  reason file and is redone at once (cl-mcp design 2026-10-23 §7); after three
  in a row the sweep stops with exit 2, and the same command resumes. The
  report counts invalid runs (a run invalid more than once counts once, with
  its attempts) and how many were redone, lists any run still missing, and
  takes the mean per repetition over complete repetitions only.

## Files

| File | Role |
|---|---|
| `snapshot.sh REPO REV` | prints the snapshot directory of REPO at REV, creating it once |
| `run-fixture.lisp` | ONE mission, ONE dial (`legacy`, `scripted`, `guided`, `template`) in a standalone process; writes `metadata.json`, `events.jsonl` / `transcript.jsonl`, `diff.patch`, `sandbox/` |
| `sweep.sh` | sequential sweep over repetitions × fixtures with a manifest; resumable |
| `test-sweep.sh [BENCH-DIR]` | checks `sweep.sh` and `aggregate.py` on invalid runs against stub `curl` and `ros` (no LLM): redone at once, stopped after three in a row, a run still missing listed and left out of the mean, a run invalid twice counted once |
| `aggregate.py EXP [--compare BASE]` | markdown report: outcome table, per-repetition totals, mean/sd, I3 audit, paired per-fixture comparison with an exact two-sided sign test |
| `analyze.py endings\|refusals\|repeats\|reads\|quiet\|budget\|paths\|stall\|giveup\|edits EXP...`, `compare BASE EXP`, `evidence EXP`, `probe EXP` | bottleneck analysis from the event logs: the layer that ended each run, refused calls by cause, repeated identical calls, read windows, the first edit and the longest run without one, the red test runs behind a stall-rule park, the Budget warning and what followed it, paths that named nothing and why the re-root rule left them, the stop gate's verdicts, the give-ups whose reason names the fix's forms or cites the budget, refused edit calls by cause, paired per-run deltas, for mined tasks whether a run read the fix's files and forms, and when the spectrum probe ran and what it gave |
| `read-capture.lisp` | replays the change ledger's capture on the logged lisp-read-file results (`CLH_READ_CAPTURE_EXPS`): how many passed its bound, and how many still do once the outline is shortened, by how the read asked |
| `prompt-probe.lisp` | rebuilds a guided run's last step prompt from its `events.jsonl` and samples the model on it K times (as written, with a closing format line, or under JSON mode): a prompt-level A/B in a few calls |
| `reread-view.lisp` | replays a guided run's view at every model call (`CLH_REREAD_VIEW_EXPS`, optionally `CLH_REREAD_VIEW_FIXTURES`): the reads that returned an earlier read's text, as (a) the same request with the earlier result not wholly in the view (beyond the newest facts, or cut by the token budget), (b) the same request with it in view, (c) a different request; and how many asked with an argument cl-mcp ignores |

## Running

```bash
export CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1
export CL_HARNESS_LLM_API_KEY=dummy
export CL_HARNESS_LLM_MODEL=/models/Qwen3.8-27B-NVFP4

tools/bench/sweep.sh --exp my-guided --dial guided --n 4 \
    --harness HEAD --cl-mcp e22cf9e --cl-spec 358141c
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/my-guided \
    --compare ~/.local/share/cl-harness/bench/some-baseline
```

Re-running the same `sweep.sh` command resumes (finished runs are skipped) and
refuses to continue if the manifest's pinned fields differ. Raising `--n`
extends an experiment. Alternate two experiments one repetition at a time
(`--n 1`, then `--n 2`, ...) so time-of-day effects on the endpoint hit both.

## Protocol per dial

| dial | prompt / view | governor | other |
|---|---|---|---|
| `legacy` | blind, `generic-mcp` | legacy run limits (`--legacy-budget`) | temperature 0, max_tokens 4096, thinking off |
| `scripted` | `+scripted-fix-system-prompt+`; `--hint` appends every `src/*.lisp` in full (scripted has no read step) | 80 actions, 4 failed patches, 5 identical actions | max_tokens 8192, thinking off; `--json-mode on` adds `response_format` json_object |
| `guided` | blind, `+guided-system-prompt+`, green-stop on (shipped default) | as scripted | as scripted |
| `template` | blind: stub discovery over `src/*.lisp`, then the diagnosis dispatcher | 300 actions, no stall limits (the FSM's K=3 + park bounds futility) | max_tokens 2048 |

The issue text is each fixture's `task.json` `issue`, verbatim. Every next
mission runs `:runtime-native`; with `--acceptance tests` (the default) the
cl-spec tool group is not enabled.

## Contracts (fixtures 018–023)

A `task.json` with a `"contracts"` object names a cl-spec spec system, the
function specs / properties that must verify, a seed, a trial budget and the
directories to freeze. Two families:

- **F-A** (018 clamp, 019 percent, 020 dedupe): a Rove test and the contract
  both catch the bug.
- **F-B** (021 max-of, 022 safe-div, 023 sum-positive): the example tests pass;
  only the contract catches the bug. Under tests-only acceptance a DONE here
  is a *silent wrong completion*.

`--acceptance contracts` (next dials only) enables the tool group, freezes the
contract files, captures the digest baseline before the mission and ANDs the
contracts into every gate. The template dial also takes its targets from the
contracts when it finds no stub: each failing function contract becomes a body
target on its defun, judged by that contract alone. Whatever the acceptance, a contract task is graded
after the mission on a copy whose `tests/`, `specs/` and `.asd` files are
restored from the fixture, in a fresh cl-mcp, under the mission seed and a
hidden seed (`grade_*`, `silent_wrong_completion` in `metadata.json`). The
`.asd` decides what the test and spec systems load, so an agent's `.asd` is
graded only when the task's scope lists it: one it changed or deleted is put
back, one it added is taken out (`grade_asd_restored`, `grade_asd_removed`,
`grade_asd_kept`). A grade that could not be taken is `grade_error`, with the
other grade columns and `silent_wrong_completion` null. Reference solutions
live in each fixture's `reference/` (never copied into a sandbox);
`tools/bench/calibrate.lisp` re-checks every family's start state and
reference before a fixture is trusted.

`CLH_BENCH_DRY_RUN=1` replaces the model (claim a fix, then give up) to
exercise the plumbing without touching the endpoint.

## Mined PR tasks (Phase 2)

`tools/tasks/mine_pr.py` turns one merged PR into a revert-the-fix task: the
fixture is the merge commit with every non-test file the PR changed put back
to the first parent (added files removed), the acceptance tests are the
deftests the PR added or changed, `reference/` holds the PR's versions of the
reverted files, and `task.json` records the PR, merge, parent, scope and the
linked issue's text. Tasks live outside the repository
(`~/.local/share/cl-harness/tasks/<repo>-pr<N>/`); they are regenerated from git.

```bash
python3 tools/tasks/mine_pr.py --repo ~/.roswell/local-projects/cl-spec --gh masatoi/cl-spec \
  --pr 214 --system cl-spec --test-system cl-spec/tests --out ~/.local/share/cl-harness/tasks
CLH_CALIBRATE_FIXTURES="$HOME/.local/share/cl-harness/tasks/cl-spec-pr214" \
CLH_CALIBRATE_OUT=calibration.jsonl CLH_CL_MCP_DIR=... CLH_CL_SPEC_DIR=... \
  nice -n 19 ros run --load tools/bench/calibrate.lisp
```

`calibrate.lisp` runs the acceptance tests (scoped) and the whole suite on the
start and twice on the reference, and classifies the task (`usable`,
`reference-red`, `nondeterministic`, `start-green`, `load-red`, `collateral`;
see the file header). Only `usable` tasks count. Calibration is CPU-only; run
it under `nice` while a sweep is measuring time.

A sweep runs mined tasks with `--task-root ~/.local/share/cl-harness/tasks
--fixtures "cl-spec-pr214 ..."` (the root is pinned in the manifest). For such
a task `--hint` shows its scope (the files the PR touched) instead of every
`src/*.lisp`, and the grade runs the whole suite and the acceptance tests
(scoped) on a copy with `tests/` restored (`task_kind` `pr`,
`grade_acceptance_*`; `silent_wrong_completion` = DONE with that grade red).
The cl-spec tool group stays off: the project under repair is cl-spec itself.

`--legacy-budget matched` (pinned in the manifest; `legacy_budget` in each
legacy run's metadata) gives the legacy dial as many tool calls as the next
governor's 80 actions, 20 patches, a 25-minute wall clock, 4 consecutive failed
patches and a history compacted past 16000 tokens. The default `july` keeps the
run-config defaults the fixture benchmark used (20 turns, 4000 tokens); on mined
tasks they ended every 2026-11-29 pilot run before its first edit.

`--json-mode on` (guided and scripted only; pinned as `json_mode`) adds
`response_format: {"type": "json_object"}` to the request, so the endpoint
returns one JSON object per reply. Every reply these dials read is one action.
Unconstrained, Qwen3.8-27B sometimes answers with a sentence announcing a step
and stops there; three such replies in a row end a guided run (3 of 10 in the
2026-11-30 P2b sweep). The default `off` is the earlier protocol. The endpoint
must support `response_format` (vLLM, llama.cpp's server and OpenAI do).

## Outcome codes

`D` done (next: clean gate green) / passed (legacy) · `P` parked or limit ·
`F` gave up or failed · `T` wall-clock limit (default 1800 s) · `E` runner error.
Only `D` counts as a success.
