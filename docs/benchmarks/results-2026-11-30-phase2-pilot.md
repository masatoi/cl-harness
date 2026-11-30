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

- **P2b** (the same 10 tasks after those fixes, § P2b):
  - **Completions:** guided completed 0/10 and legacy 0/10. The sign test
    against the pilot gives p = 0.5; at n=1 the sweep cannot separate a change
    from sampling noise.
  - **Mechanisms:** the fixes worked. guided's refused calls fell from 76 to
    31, and its reads under 2000 characters from 233 to 9.
  - **New failure point:** the runs ended earlier, in other layers: prose
    replies (3), the stall rule (2, one of them a harness bug, G1) and
    failed patches (2).
  - **legacy:** with 80 calls it still made no edit. 62% of its calls
    repeated an earlier call.
- **Checkpoint** (§ Checkpoint):
  - **Phase 3a's localization parts first:** in the 8 guided runs that used
    all 80 actions, 71–79 of the actions were reads.
  - **Output constraint, then Phase 4:** for reply format, the bench's JSON
    mode is in now; the model-profile part of Phase 6 follows. Then Phase 4.
  - P2c measures the fixed harness at n=4.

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
- **Prose replies:** 3 in a row end a guided run. Addressed after P2b (§ P2b).
- **CL knowledge:** an `UNDEFINED-FUNCTION` for a symbol interned in the
  project package could come with the CL symbols of a similar name. A stronger
  model would also help (Phase 6 escalation).
- **scripted + hint on real tasks:** with no read step and whole-file hints of
  100–200 KB, the dial cannot work. It stays a fixture dial.

## P2b: the same tasks after F7, M1 and the matched legacy budget

- **Pins:** harness d21baec (F7, M1, `--legacy-budget matched`; not M2 or the
  reply note), cl-mcp e22cf9e, cl-spec 358141c, n=1, sequential.
- **Experiments:** `p2b-guided`, `p2b-legacy-matched`.

| PR | guided, pilot | guided, P2b | ended by (P2b) | legacy, pilot | legacy matched, P2b |
|---|---|---|---|---|---|
| #25 | **D 288s** | P 20s | stall rule after 3 actions (G1, harness) | P 80s | P 358s |
| #54 | P 632s | F 87s | 3 prose replies | P 89s | P 263s |
| #110 | **D 240s** | P 1083s | stall rule (CL knowledge) | P 94s | P 433s |
| #153 | P 711s | F 312s | 3 prose replies | P 115s | P 322s |
| #164 | F 315s | P 302s | 4 failed patches | P 107s | P 294s |
| #179 | P 558s | P 1028s | 80 actions | P 107s | P 320s |
| #182 | P 560s | P 768s | 80 actions | P 112s | P 350s |
| #201 | P 663s | P 767s | 80 actions | P 116s | P 345s |
| #212 | P 559s | P 222s | 4 failed patches | P 115s | P 339s |
| #215 | P 636s | F 184s | 3 prose replies | P 118s | P 345s |

| | guided, pilot | guided, P2b | legacy, pilot | legacy matched, P2b |
|---|---|---|---|---|
| correct | 2/10 | 0/10 | 0/10 | 0/10 |
| calls | 635 | 400 | 200 | 726 |
| refused by cl-mcp | 76 (12%) | 31 (8%) | 51 (26%) | 0 |
| `fs-read-file` calls (under 2000 chars) | 342 (233) | 132 (9) | 47 | 251 |
| median `fs-read-file` shown | 305 chars | 4112 chars | | |
| calls repeating an earlier identical call | 13% | 10% | 48% | 62% |
| edits attempted | 16 | 15 | 0 | 0 |

**guided:**
- **Completions:** 2 → 0. The two tasks the pilot solved ended otherwise, and
  nothing else changed outcome.
  - Sign test: 0 better, 2 worse, p = 0.5.
  - guided sends no temperature, so the server samples. A single run per task
    cannot tell a change from noise.
- **The fixes did what they were for:**
  - no boolean was refused;
  - no argument was refused for its JSON type (25 in the pilot; the
    environment now rewrites the strings);
  - reads are a sensible size;
  - 3 runs used all 80 actions, against 5.

  The 31 remaining refusals are model errors (`analyze.py refusals`):
  - an invalid regex (10);
  - a missing path, or one outside the root (7);
  - patch `old_text` (6);
  - unbalanced edit content (3);
  - a patch with keys missing (2);
  - 3 others.
- **The runs ended earlier, in four other ways:**
  - **Reply format (pr54, pr153, pr215):** three prose replies in a row.
    - **The view was at its 8000-token budget:** the prompts were 33–34K
      characters, mostly read excerpts. A read shows at most its first
      8000 characters, and each view held one or two reads cut there (reads
      of 8.6–35 KB).
    - **What a prose reply is:** one or two sentences announcing a step,
      such as "I need to read the test files ... Let me start by examining
      the test helpers", with no JSON after it. A lenient parser has
      nothing to recover.
    - **Resampling:** the failing prompts were rebuilt from the event logs
      and sampled against the same model (`tools/bench/prompt-probe.lisp`).
      - As written, 6 of 16 samples on pr54's and pr215's last prompts
        parsed (pr153's and the pilot's pr164's: 8 of 8).
      - A closing "Reply now with EXACTLY ONE JSON action object" line:
        pr54 4/4, pr215 1/4 (one more timed out).
      - `response_format: json_object`: 12/12 valid actions, 109–1222
        characters each.
  - **Stall rule, a harness bug (pr25, G1):**
    - **The sequence:** the baseline (red), `run-tests` with an unqualified
      test name (verdict `unresolved`), the baseline again. The governor
      parked it after these three actions.
    - **The cause:** the view had called the unresolved run discarded (F1),
      so the model re-ran the baseline. The governor still counted that
      no-signal run as a stalled verify cycle.
  - **Stall rule, CL knowledge (pr110):**
    - **The edit:** the right form and the right idea (iterate to the fill
      pointer, not `array-total-size`), but it used `vector-length`, which
      does not exist (CL's is `length`).
    - **cl-mcp said so twice:** a style warning on load ("undefined function
      VECTOR-LENGTH") and the acceptance test's error.
    - **The model's reading:** a stale image. Its last 40 actions were
      spent reloading (12 `load-system`, 7 `pool-kill-worker`), re-reading
      and re-running. Three red runs with no patch between them parked it.
  - **Failed patches (pr212, pr164):**
    - **pr212:** four `old_text` misses on the right form. M2 (578b3c5)
      re-anchors all four. The patch would then not load: it names
      `cl-spec/src/resolve:unknown-spec`, which that package imports but
      does not export.
    - **pr164:** the model tried to add a new top-level `defvar`:
      - twice as part of a patch's `new_text` (cl-mcp: "trailing content
        after form");
      - once as a `lisp-edit-form` replace whose content had lost the body;
      - twice as a patch without `form_type` and `form_name`.

      The tool for a new form is `lisp-edit-form` `insert_after`; the error
      hint does not say so.
- **Budget (pr179, pr182, pr201):** 80 actions. In the 8 guided runs of
  pilot and P2b that used all 80, 71–79 of the actions were reads and 0–2
  were edits.

**legacy with the matched budget:**
- **No edit in any run:** 80 calls instead of 20 did not change that. The
  pilot had none either, so that is 0 edits in 20 runs.
- **The limit is looping, not the budget:**
  - 62% of the calls repeat an earlier identical call (pilot: 48%);
  - one `clgrep-search` ran 65 times;
  - in pr25 the model regrew a degenerate regex
    (`defclass.*collection-spec.*spec.*\).*\).*\)…`) on every call;
  - in pr201 the history was compacted 45 times, and the same
    `fs-read-file` ran 31 times.
- **No repetition guard:** legacy has none. next's governor stops at 5
  identical consecutive actions, and its view lists a re-read once.
- **Prose replies:** legacy got 37, 32 of them in pr54.

**Fixed after P2b:**
- **G1 (bcd98c4):** a `run-tests` that verified nothing (cl-mcp's no-signal
  verdicts, a 0/0 run, a "No test found" crash) no longer counts as a stalled
  cycle.
  - It no longer resets the count like a green run either: a 0/0 run on the
    main system did.
  - Nor does it use up the last patch's verification.
  - The governor and the verification ledger share one predicate,
    `run-tests-no-signal-reason`.
- **Reply format (b089e85, d241cfd):**
  - every step prompt ends with the reply format;
  - `sweep.sh --json-mode on` sends `response_format: json_object` for the
    guided and scripted dials. It is pinned in the manifest.

## P2c: the baseline at n=4 on Qwen3.8, stopped at 33 of 40 runs

- **Pins:**
  - harness d241cfd: P2b's fixes plus G1, the reply note and the closing format line;
  - cl-mcp e22cf9e, cl-spec 358141c;
  - `--json-mode on`, n=4, run one at a time;
  - model `/models/Qwen3.8-27B-NVFP4`.
  - All 33 valid runs used ASDF 3.3.1, since they finished before 10:42, when roswell's default ASDF changed to 3.3.7.4.
- **Experiment:** `p2c-guided-json`.
- **Why it stopped at 33:**
  - The endpoint went down at 10:17. The sweep marked pr153-r4 invalid.
  - At 12:37 the endpoint came back serving another model, `ornith-ai/Ornith-1.5-35B-A3B-NVFP4`. `/models` answered, so the sweep took the endpoint for up. Every call to Qwen3.8 then got a 404: the seven remaining r4 runs, and the first seven of P3a, "failed" in three seconds each. Those fourteen runs were moved to `invalid/`, each with a note.
  - `sweep.sh` now treats a server without the experiment's model as down (4e6a704).
  - The maintainer chose to measure P2c, P3a and P3c afresh on the new model (`results-2026-11-30-phase3-ornith.md`). This section stays as Qwen3.8's record.

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | **D** | P | P | **D** | 2/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | **D** | **D** | **D** | P | 3/4 |
| #153 | P | P | P | · | 0/3 |
| #164 | P | **D** | P | · | 1/3 |
| #179 | P | P | P | · | 0/3 |
| #182 | P | P | P | · | 0/3 |
| #201 | P | P | P | · | 0/3 |
| #212 | **D** | **D** | P | · | 2/3 |
| #215 | P | P | P | · | 0/3 |

- **Done:** 8 of 33 runs. By repetition: 3, 3 and 1 of 10, then 1 of the 3 runs of r4 that ran. The pilot had 2/10 and P2b 0/10, each at n=1.
- **What ended the runs** (`analyze.py endings`):

  | ending | runs |
  |---|---|
  | 80-action budget | 20 |
  | done | 8 |
  | stall rule | 3 |
  | failed patches | 1 |
  | repetition | 1 |

  - No run ended on its reply format: JSON mode held.
  - pr25-r3 stopped on five identical actions. `analyze.py` had filed it as a budget stop, and so had the report's `stop-category`: the phrase "identical consecutive actions: 5 >= 5" contains "actions: 5 >= 5". Both now try the more specific phrase first.
- **Never edited:** 17 of the 33 runs, with longest quiet runs of 74 to 79 actions (`analyze.py quiet`).
  - pr153, pr182, pr201 and pr215 never edited in any repetition, and pr54 in none of its four.
  - pr164-r1 also never edited.
  - This is the layer that P3c's two fixes, the budget view and the shortened named-read capture, aim at.
- **Integrity:**
  - Every done run has a green clean gate.
  - The independent grade is green in exactly the 8 done runs.
  - No run is a silent wrong completion.

## Checkpoint: the Phase 3–6 order

**The layer that ended each failed guided run (pilot and P2b, 18 runs):**

| layer | pilot | P2b | total | measure |
|---|---|---|---|---|
| budget: 80 actions, 71–79 of them reads | 5 | 3 | **8** | Phase 3a localization parts |
| reply format: 3 prose replies | 1 | 3 | **4** | output constraint (bench JSON mode now; model profile in Phase 6) |
| tool-call construction: 4 failed patches | 1 | 2 | 3 | M2; edit hints; 3a pins the exact form |
| stall rule, harness bug | — | 1 | 1 | G1 (fixed) |
| stall rule, multi-site fix half done | 1 | — | 1 | 3a; Phase 3b decomposition |
| CL knowledge | — | 1 | 1 | Phase 6 escalation; a symbol-suggestion hint |

**Decision:**
1. **Phase 3a: localization parts.** This is the largest layer, and it is
   not finding the file:
   - the runs reach the fix's file (20/20) and often its form (13/20);
   - the read-heavy runs end at 80 actions with no edit.

   The parts follow the roadmap: failing test → the symbols it calls →
   `code-find` → the exact `form_type`/`form_name`, pinned in the view. They
   come with a convergence nudge when a run reads with no edit for many
   actions.
2. **The output constraint:**
   - **Done:** the bench option, at Phase 2's end.
   - **Moved up from Phase 6:** carrying it into a per-model profile, with
     its JSON mode, thinking setting and `max_tokens`. It is small, and it
     decides the second layer.
3. **Phase 4 (mission spec and evidence report), then Phase 3b/3c, as
   planned.** Phase 3's parity gate also needs a new definition:
   - legacy cannot be the reference on real tasks (0 edits in 20 runs);
   - parity on the July fixtures remains the regression bar;
   - real tasks compare next dials with each other.
4. **Phase 5, then the rest of Phase 6,** unchanged.

**P2c** is the baseline that Phase 3a is compared against, paired:
- harness d241cfd, guided, `--json-mode on`;
- the same 10 tasks, n=4.

## Reproduce

```bash
tools/bench/sweep.sh --exp p2-pilot-guided --dial guided --n 1 \
  --harness bca43bc --cl-mcp e22cf9e --cl-spec 358141c \
  --task-root ~/.local/share/cl-harness/tasks \
  --fixtures "cl-spec-pr25 cl-spec-pr54 cl-spec-pr110 cl-spec-pr153 cl-spec-pr164 \
              cl-spec-pr179 cl-spec-pr182 cl-spec-pr201 cl-spec-pr212 cl-spec-pr215"
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/p2-pilot-guided
```
