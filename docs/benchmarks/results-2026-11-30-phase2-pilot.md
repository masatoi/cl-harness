# Phase 2 pilot: mined cl-spec PR tasks — 2026-11-30

Plan: `docs/superpowers/plans/2026-11-29-phase2-real-task-bench.md`. The
question: on real multi-file tasks rather than one-bug fixtures, what limits
each dial, and in which layer (localization, tool-call construction,
verification calls, stop judgment, budget, environment)?

**Verdict.**
- **Completion:** guided completed 2 of 10 tasks, and both were graded
  correct. legacy and scripted + hint completed none.
  - No run completed silently wrong.
  - No next DONE lacked a green clean gate.
- **Localization was not what stopped the runs.** Every legacy and guided run
  read a file the fix touches. Most also read a form the fix changes, by name.
- **Environment: a harness bug (F7).** The harness sent the model's `false` as
  `null`, which cl-mcp has refused for a boolean since af1e611 (2026-11).
  - It wasted 51 of legacy's 200 calls (26%) and 26 of guided's 635.
  - The fixture sweeps had it too: 20 of 92 legacy calls in S2, 16 of 89 in S3.
    On one-file fixtures legacy still solved 12/12.
- **Budget ended 15 of the 28 failed runs:**
  - legacy's July limits (20 turns) ran out before its first edit in all 10
    runs;
  - guided used all 80 of its actions in 5 runs, almost all of them reading.
- **Tool-call construction is the second layer, and it feeds the first:**
  - **wrong unit:** the view listed `fs-read-file` (characters) and
    `lisp-read-file` (lines) with the same `offset`/`limit` keys. Guided read
    `.lisp` files 60–200 characters at a time: 233 of its 342 `fs-read-file`
    calls asked for under 2000 characters, and the median read showed 300;
  - **wrong JSON type:** guided wrote integers and arrays as strings 25 times;
  - **patch text:** a patch's `old_text` was off by whitespace 13 times. That
    parked guided on pr212, a 3-line fix on a form it had found.
- **Two other layers:**
  - **stop judgment:** scripted + hint stopped on its first call, without a
    patch, in 6 of 10 runs;
  - **CL knowledge:** in one run the model used `array-adjustable-p` and
    `vector-fill-pointer`, which do not exist, then wrote `length` of a 2-D array.
- **Fixed here:**
  - F7;
  - each argument's type, choices and unit in the tool list (M1);
  - a legacy budget matched to the next governor, for real tasks (bench
    option).

  P2b re-measures guided and legacy on the same tasks; its section is added
  when it finishes.

## Setup

- **Tasks:** 10 of the 30 calibrated-usable cl-spec PR tasks (plan §0.1),
  evenly spaced by PR number. Each task is a merged PR with its fix reverted.
  - The PR's tests are the acceptance tests.
  - The linked issue is the task text.
- **Dials:**
  - legacy: blind, with the run-config defaults (20 turns, history compacted
    past 4000 tokens);
  - guided: blind, governor at 80 actions;
  - scripted + hint: the hint is the PR's changed files in full; scripted has
    no read step.
- **Acceptance:** the tests. The cl-spec tool group stays off, because the
  project under repair is cl-spec itself.
- **Independent grade:** on a copy with the judge files restored from the task
  (`tests/`, `specs.lisp`, `tests.lisp`, the fixture files), in a fresh
  cl-mcp. The grade runs the whole suite (577–1368 tests) and the acceptance
  tests, scoped.
- **Pins:** harness bca43bc, cl-mcp e22cf9e, cl-spec 358141c,
  `/models/Qwen3.8-27B-NVFP4`, n=1, sequential. Experiments are `p2-pilot-*`
  under `~/.local/share/cl-harness/bench/`.

Outcome per task (D done, P parked or limit, F failed), with wall-clock time.
The fix sizes are taken from the PRs:

| PR | fix (lines) | forms | files | scope size | acceptance tests | legacy | guided | scripted + hint |
|---|---|---|---|---|---|---|---|---|
| #25 | +5/−1 | 1 | 1 | 15 KB | 4 | P 80s | **D 288s** | F 22s |
| #54 | +67/−21 | 7 | 3 | 95 KB | 5 | P 89s | P 632s | F 260s |
| #110 | +1/−1 | 1 | 1 | 15 KB | 1 | P 94s | **D 240s** | F 465s |
| #153 | +453/−64 | 53 | 2 (+1 new) | 93 KB | 11 | P 115s | P 711s | F 542s |
| #164 | +2/−2 | 1 | 1 | 1 KB | 2 | P 107s | F 315s | F 36s |
| #179 | +26/−7 | 7 | 3 | 209 KB | 1 | P 107s | P 558s | F 88s |
| #182 | +27/−11 | 9 | 2 (+1 new) | 100 KB | 3 | P 112s | P 560s | F 76s |
| #201 | +42/−21 | 1 | 1 | 53 KB | 2 | P 116s | P 663s | F 65s |
| #212 | +6/−3 | 2 | 1 | 7 KB | 1 | P 115s | P 559s | F 61s |
| #215 | +47/−17 | 4 | 2 | 94 KB | 6 | P 118s | P 636s | P 1514s |

| dial | correct | silent wrong | s/run | LLM calls/run | calls refused by cl-mcp |
|---|---|---|---|---|---|
| legacy | 0/10 | 0 | 105 | 20.0 | 51 of 200 (26%) |
| guided | 2/10 | 0 | 516 | 87.7 | 76 of 635 (12%) |
| scripted + hint | 0/10 | 0 | 313 | 5.2 | 10 of 74 (14%) |

## What ended each failed run

**The layer that ended each of the 28 failed runs:**

| layer | legacy | guided | scripted + hint | total |
|---|---|---|---|---|
| budget | 10 (20 turns, no edit yet) | 5 (80 actions, 37–55 `fs-read-file` calls each) | — | **15** |
| stop judgment | — | — | 6 (gave up with no patch on the first call) | 6 |
| tool-call construction | — | 1 (pr212: 4 patch misses in a row) | 1 (pr215: 4 failed patches) | 2 |
| reply format | — | 1 (pr164: 3 prose replies in a row) | 1 (pr153: unparseable diagnosis) | 2 |
| multi-site fix left half done | — | 1 (pr179: 2 of 7 forms; 3 stalled verify cycles) | — | 1 |
| CL knowledge | — | — | 1 (pr110) | 1 |
| dial restriction | — | — | 1 (pr164: asked to read; scripted takes only patch tools) | 1 |
| localization / verification calls | 0 | 0 | 0 | 0 |

**Localization:** every legacy and guided run read a file in the fix's scope
(20/20). 13 of the 20 also read a fix form by name with `lisp-read-file`
`name_pattern`. Not one run used `run-tests` on the wrong system or scope.

**Budget is mostly reading:**
- In the 5 guided runs that used their 80 actions, 37–55 actions were
  `fs-read-file`. 233 of guided's 342 `fs-read-file` calls asked for under
  2000 characters (`limit` 200, 120, 80, 60 and 100 were the most common).
  - They covered 300 characters each (median).
  - The keys it wrote are line counts: one read asked for `offset` 440 and
    `limit` 800.
- The cause is the view's tool list. It rendered
  `fs-read-file(limit, offset, path*)` and
  `lisp-read-file(collapsed, content_pattern, limit, name_pattern, offset, path*)`:
  - the same keys with no type and no unit;
  - cl-mcp's schema says `0-based character offset` for one and
    `0-based line offset` for the other.
- legacy's 20 turns ended every run first. Each legacy run read the scope file
  (10/10), and 6 read a fix form by name, but none reached an edit.
  - 2–8 calls per run were refused by F7.
  - The 4000-token history compaction dropped what it had read, so it re-read.

**Calls refused (all dials), by cause:**

| cause | legacy | guided | scripted + hint |
|---|---|---|---|
| `false` sent as `null` (F7, harness) | 51 | 26 | 0 |
| integer or array written as a string (model) | 0 | 25 | 0 |
| invalid regex in `name_pattern` (`*`, `+` first) | 0 | 7 | 0 |
| patch `old_text` not found (whitespace) | 0 | 7 | 6 |
| path outside the root or missing | 0 | 6 | 0 |
| other edit errors (missing keys, unbalanced content) | 0 | 4 | 4 |

**F7 in detail:**
- **Both decoders turn `false` into NIL.** The agent core's `parse-json` is
  pinned to t/nil booleans, and the legacy `parse-action` uses yason's
  default. Both read JSON `false`, `null` and `[]` alike as NIL.
- **yason then writes NIL as `null`.** That is how `collapsed: false` reached
  cl-mcp as `collapsed: null`.
- **July's cl-mcp read the null as absent.** For `collapsed` the default made
  that a full read, so the bug went unseen. cl-mcp af1e611 (2026-11-29, part
  of e22cf9e) reads the wire literal and refuses a null for a boolean.
- **S1 vs S2/S3:** S1, on July's cl-mcp, has no such refusal. S2 and S3 have
  20 and 16.
- **The compat suite missed it:** no scenario sent a boolean false.

**Stop judgment (scripted + hint):**
- **Gave up on the first call, without a patch:** 6 of 10 runs. The hint is
  the scope files in full, 7–209 KB.
- **Correct diagnosis, no patch:** pr25 (`:reader` → `:accessor`) and pr212
  (guard the reference walk). In pr25 the model also invented an earlier
  rejected patch.
- **Asked for what it could not have:**
  - pr182 asked for the test source;
  - pr179 asked to "re-read the current source", which was in the prompt;
  - pr201 said the file "is not present as an editable form".
- Scripted cannot read. With whole-file hints of this size it is not a viable
  dial for real tasks.

**CL knowledge (scripted pr110):**
- The edit was in the right form. It still failed, in three steps:
  - `array-adjustable-p`, an undefined function (CL's is
    `adjustable-array-p`);
  - `vector-fill-pointer`, also undefined;
  - `length` of a 2-D array, a type error.
- The model then called the failure "a runtime state issue, not a code error"
  and stopped.

## Fixes

- **F7 (environment):**
  - **agent core:** `perform-action` rewrites each argument by the JSON type the
    tool's `tools/list` schema declares:
    - a NIL under a boolean goes out as `false`;
    - a NIL under any other type is left out, so cl-mcp's default applies;
    - a string that spells the declared integer, boolean or array
      (`"440"`, `"true"`, `"[\"defun\"]"`) goes out as that value.
  - **legacy:** `parse-action` keeps `false` as `yason:false`; no reader tests
    a boolean argument.
  - **compat:** scenario 35 `read-collapsed-false` sends a `false`, and E16
    derives the rewrite from the live `tools/list`. Goldens for db9f5fa and
    e22cf9e.
  - Every rewrite is recorded in the action event (`normalized_arguments`).
- **M1 (tool-call construction):** the view's tool list gives each key its
  type, its choices and an integer's unit. For example:
  `fs-read-file(limit: int chars, offset: int chars, path*: str)`,
  `lisp-read-file(collapsed: bool, …, limit: int lines, …, offset: int lines, …)`,
  `lisp-edit-form(…, operation*: replace|insert_before|insert_after|delete)`,
  `clgrep-search(…, form_types: [str], …)`.
  - The cost is about 130 tokens per view (the runtime-native list goes from
    about 360 to 489).
- **Legacy budget (bench):** `sweep.sh --legacy-budget matched` gives legacy
  - 80 tool calls (the next governor's 80 actions);
  - 20 patches and 4 consecutive failed patches;
  - 25 minutes of wall clock;
  - history compacted past 16000 tokens (the served model takes 262144).

  The default `july` keeps the fixture protocol.

## Not fixed here (backlog)

- **Patch `old_text` off by whitespace:** 13 refusals, one parked run. Fixed
  after P2b was queued, so P2b does not include it (M2, 578b3c5).
  - **The rule:** when `old_text` does not occur as written but matches
    exactly one span with whitespace runs ignored, the environment sends the
    file's own text.
  - **Replay:** of the pilot's 13 misses, 7 re-anchor on the task files,
    including all four of pr212's. 4 differ in content, and 2 were against a
    file already patched in the run.
- **Reading cost:** after M1, guided still reads whole files to find a form.
  Phase 3's localization parts would send it there directly: failing test →
  the symbols it calls → `code-find` → the exact `form_type`/`form_name`.
- **Prose replies:** 3 in a row end a guided run.
- **CL knowledge:** an `UNDEFINED-FUNCTION` for a symbol interned in the
  project package could come with the CL symbols of a similar name. A stronger
  model would also help (Phase 6 escalation).
- **scripted + hint on real tasks:** with no read step and whole-file hints of
  100–200 KB, the dial cannot work. It stays a fixture dial.

## Reproduce

```bash
tools/bench/sweep.sh --exp p2-pilot-guided --dial guided --n 1 \
  --harness bca43bc --cl-mcp e22cf9e --cl-spec 358141c \
  --task-root ~/.local/share/cl-harness/tasks \
  --fixtures "cl-spec-pr25 cl-spec-pr54 cl-spec-pr110 cl-spec-pr153 cl-spec-pr164 \
              cl-spec-pr179 cl-spec-pr182 cl-spec-pr201 cl-spec-pr212 cl-spec-pr215"
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/p2-pilot-guided
```
