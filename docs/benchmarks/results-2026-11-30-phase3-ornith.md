# Phase 3 on Ornith-1.5: P2c, P3a and P3c — 2026-11-30

At 12:37 the bench endpoint came back serving another model,
`ornith-ai/Ornith-1.5-35B-A3B-NVFP4`, in place of `/models/Qwen3.8-27B-NVFP4`.
The maintainer chose to measure P2c, P3a and P3c afresh on it.

The Qwen3.8 runs stay as their own record: P2c stopped at 33 of 40 runs
(`results-2026-11-30-phase2-pilot.md` § P2c). Only the model differs between
the two series. A Qwen3.8 run and an Ornith run do not form a pair.

**Status:** P2c is complete (40 runs). P3a and P3c are running, in that order.

**Verdict on P2c.**
- **Completion:** Ornith completed 2 of 40 runs. Qwen3.8 completed 8 of 33 on
  the same harness and tasks.
- **The largest layer is paths.** cl-mcp refused 31% of Ornith's tool calls.
  Most of those were paths that name nothing, 24% of all its actions.
- **The second layer:**
  - the model gave up in 6 runs, half of them citing harness failures that did
    not happen;
  - one run had a correct fix but parked before any test ran on it.
- **Integrity held:**
  - no silent wrong completion;
  - no DONE without a green clean gate.

## Setup

- **Model:** `ornith-ai/Ornith-1.5-35B-A3B-NVFP4`, on the same endpoint and
  runner as Qwen3.8. The runner turns thinking off
  (`chat_template_kwargs.enable_thinking=false`) and sends
  `response_format: json_object`. Ornith honours both: no run ended on its
  reply format.
- **Pins:** the same as the Qwen3.8 series.
  - harness: P2c d241cfd, P3a 531b07b, P3c d963572;
  - cl-mcp e22cf9e, cl-spec 358141c;
  - guided, `--json-mode on`, n=4, one run at a time, timeout 1800 s;
  - the runner is frozen in each experiment's directory.
- **Tasks:** the same 10 mined cl-spec PR tasks (pr25 … pr215).
- **Experiments:** `p2c-ornith-json`, `p3a-ornith-json`,
  `p3c-ornith-json-readloop`.
- **ASDF:** every Ornith run loads ASDF 3.3.7.4. It has been roswell's default
  since 10:42 today, a change made outside this project, and the maintainer
  chose to keep it. The 33 Qwen3.8 runs used SBCL's bundled 3.3.1.
  - The test runner works under 3.3.7.4. cl-mcp's `run-tests` reports real
    counts (for example "Passed: 1149, Failed: 1"), and the two done runs
    passed their clean gate.
  - The `rove` script's zero-test exit does not reach the bench, because the
    bench runs tests through cl-mcp.
- **Sweep safety:** `sweep.sh` now treats an endpoint without the
  experiment's model as down (4e6a704). No Ornith run was invalid.

## P2c on Ornith: the baseline

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | P | F | **D** | P | 1/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | P | **D** | P | P | 1/4 |
| #153 | P | P | F | F | 0/4 |
| #164 | P | P | P✓ | P | 0/4 |
| #179 | P | P | F | P | 0/4 |
| #182 | P | F | P | P | 0/4 |
| #201 | P | P | P | F | 0/4 |
| #212 | P | P | P | P | 0/4 |
| #215 | P | P | P | P | 0/4 |

D done, P parked, F the model gave up. ✓ marks an independent grade that is
green without a done.

- **Done:** 2 of 40 runs. Per repetition: 0, 1, 1 and 0 of 10.
- **What ended the runs** (`analyze.py endings`):

  | ending | runs |
  |---|---|
  | 80-action budget | 14 |
  | stall rule | 7 |
  | the model gave up | 6 |
  | failed patches | 6 |
  | repetition | 5 |
  | done | 2 |

- **Never edited:** 23 of the 40 runs (`analyze.py quiet`).
  - pr54, pr153 and pr215 never edited in any repetition.
  - Every other fixture has at least one never-edited run.
- **Speed:** 163 s per run on average, at 64 model calls and a median 1.8 s
  per call. The whole sweep took about 2 h 15 min.

### Paths that name nothing

cl-mcp refused 621 of Ornith's 2015 calls (31%), against 97 of Qwen3.8's 2067
(5%). Of those refusals, 480 were a path that names nothing (Qwen3.8: 33).
They were 24% of all of Ornith's actions. They hit 36 of its 40 runs, at most
76 in one run.

| the path | Ornith | Qwen3.8 |
|---|---|---|
| under the root, with a leading `cl-spec/` (`cl-spec/tests/map-spec-test.lisp`) | 148 | 23 |
| absolute, inside the root, 103 of them with the same `cl-spec/` (`…/sandbox/cl-spec/tests`) | 175 | 1 |
| absolute, outside the root (`/artifact/tests/map-spec-test.lisp`, `/home/ubuntu/opencl-spec/src/…`) | 101 | 1 |
| relative, with a directory or file that does not exist | 53 | 8 |
| other | 3 | — |

- **Where `cl-spec/` comes from:** the task names the acceptance tests by
  package, as in `cl-spec/tests/map-spec-test::equalp-…`. Its criterion names
  the test system, `cl-spec/tests`.
  - In a package-inferred system, the package `cl-spec/tests/map-spec-test`
    lives in `tests/map-spec-test.lisp`: the system name is not a directory.
  - Both models wrote the package name as a path. The error message only says
    that the file does not exist.
- **What a tail would recover:** the path's tail names a file or directory
  under the root in 260 of the 480 cases.
  - In 163 cases, dropping the leading `cl-spec/` is enough.
  - In 71 cases, the tail sits behind an invented absolute root.
  - In 26 cases, it sits behind another invented prefix.
  - Another 17 are the bare `cl-spec`, meant as the root itself.
  - For Qwen3.8, the tail recovers 28 of its 33.
- **The model's own reading of it:** pr25-r2 wrote `cl-spec/src/…` and
  `…/sandbox/cl-spec/…` eight times. Then it gave up, writing that "the
  harness sandbox path for cl-spec/tests has shifted between runs".

### The other refusals

- **Required arguments left out:** 29 calls, such as `fs-read-file` without
  `path` and `lisp-edit-form` without `file_path` or `operation`.
- **A body where the whole form belongs:** 12 `lisp-edit-form` replaces that
  sent only the body of a definition.
- **Whole-file overwrites:** 5 `fs-write-file` calls that tried to overwrite
  a `.lisp` file.
- **Tool arguments that conflict:** `run-tests` with `framework: asdf` and a
  `test` name, once each in 6 runs. cl-mcp runs selected tests only with Rove.

### Giving up

The model gave up in 6 runs. Qwen3.8 did not give up in any of its 33.

- **On harness failures that did not happen** (3 runs):
  - **pr153-r3:** gave up after 3 actions. It wrote that "fs-read-file is
    hard-blocked (400 error) for all paths", but it had not called
    `fs-read-file` at all.
  - **pr25-r2:** blamed the "shifted" sandbox path, which it had written itself
    (above).
  - **pr201-r4:** blamed "environment/registration issues". The errors came
    from its own calls:
    - `(load-system …)` in CL-USER and `cl-spec:load-system`, neither of which
      exists;
    - a contract for a function it had not defined;
    - paths into a `src/backend/` directory that does not exist.
- **On the protocol** (pr153-r4): gave up because it had no "confirmation of
  the correct tool schema usage", after 37 actions.
- **After a real attempt** (pr179-r3, pr182-r2): applied a fix or located the
  code, then could not make the acceptance test pass.

### A correct fix that parked

In pr164-r3, the independent grade is green but the run parked.

- Its insert at action 15 made the fix complete.
- The model then tried to rewrite the whole file: `fs-write-file` three times,
  refused because it overwrites a `.lisp` file, then a `lisp-edit-form` on a
  form that does not exist. Those four failed patches in a row parked the run.
- No test ran after the fix, so neither the model nor the harness saw it pass.

It is the same gap as the budget-edge item from Phase 5: a run can stop with
the task's tests green, and the harness does not look. Here the tests had not
even run.

### Integrity

- The independent grade (tests restored) is green in 3 runs: the 2 done runs
  and pr164-r3.
- No silent wrong completion.
- I3: no DONE without a green clean gate.

### Against Qwen3.8 (same harness, same tasks)

| | Qwen3.8 (33 runs) | Ornith (40 runs) |
|---|---|---|
| done | 8 | 2 (2 on the 33 cells Qwen3.8 ran) |
| refused calls | 5% | 31% |
| paths that name nothing | 33 | 480 |
| never edited | 17 | 23 |
| gave up | 0 | 6 |
| per run / per call | 484 s / 6.1 s | 163 s / 1.8 s |

Per fixture, Ornith is worse on 4 (pr25, pr110, pr164, pr212) and level on 6.
The two-sided sign test gives p = 0.125.

### What it means for P3a and P3c

- **Pairing:** P3a pairs with this P2c, and P3c with P3a, on the same model.
- **Completion alone is a weak signal.** Eight fixtures are at 0/4. A sign
  test reaches p < 0.05 only when 6 non-tied fixtures all move the same way.
- **The mechanisms are the stronger signal:**
  - never-edited runs;
  - reads per run, and named reads cut by the capture;
  - paths that name nothing.
- **What P3a and P3c do not touch:** none of their fixes concern paths, the
  largest layer here. A fix for paths would be its own experiment, after P3c.

## Candidates (backlog)

`docs/improvement-backlog.md` § 2026-11-30 P2c on Ornith-1.5:
- **Re-root a path that names nothing onto the tail that does.**
  - **Implemented:** `%reroot-path`, for read tools only. A write's target is
    left as written: a rewritten one could be another file.
  - **Rules:**
    - drop a leading component that names a system at the root
      (`NAME.asd`); the bare name means the root;
    - else take the longest tail of two or more components that exists.
  - **Replayed on P2c's log:** it re-roots 247 of Ornith's 473 refused reads
    and 28 of Qwen3.8's 33.
- **Run the clean gate before the governor halts a run** (pr164-r3, and the
  budget-edge item).
  - **Implemented:** the kernel's `policy-stop-gate`. Guided returns its clean
    gate once a source patch has applied, and a green gate is a done "at the
    stop gate".
- **A give-up early in a run, or one citing a failure the log does not
  show:** recorded only.

**P3d** measures the first two together, paired with P3c, after the chain.
- **Harness:** the commit that adds them. Between d963572 and it, nothing
  else changes on the bench's path. The runner drives `run-mission` with a
  pinned host cl-mcp, so the sandbox is not involved.
- **Signals:** paths that name nothing fall, and runs end as "done at the
  stop gate".

## Reproduce

```bash
export CL_HARNESS_LLM_MODEL=ornith-ai/Ornith-1.5-35B-A3B-NVFP4
tools/bench/sweep.sh --exp p2c-ornith-json --dial guided --json-mode on --n 4 \
  --harness d241cfd --cl-mcp e22cf9e --cl-spec 358141c \
  --task-root ~/.local/share/cl-harness/tasks --timeout 1800 \
  --fixtures "cl-spec-pr25 cl-spec-pr54 cl-spec-pr110 cl-spec-pr153 cl-spec-pr164 \
              cl-spec-pr179 cl-spec-pr182 cl-spec-pr201 cl-spec-pr212 cl-spec-pr215"
B=~/.local/share/cl-harness/bench
python3 tools/bench/aggregate.py $B/p2c-ornith-json --compare $B/p2c-guided-json
python3 tools/bench/analyze.py endings p2c-ornith-json
python3 tools/bench/analyze.py refusals p2c-guided-json p2c-ornith-json
```
