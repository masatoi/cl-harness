# Phase 3 on Ornith-1.5: P2c, P3a, P3c, P3d and P3e — 2026-11-30

At 12:37 the bench endpoint came back serving another model,
`ornith-ai/Ornith-1.5-35B-A3B-NVFP4`, in place of `/models/Qwen3.8-27B-NVFP4`.
The maintainer chose to measure P2c, P3a and P3c afresh on it. P3d and P3e
measure the fixes those runs led to.

The Qwen3.8 runs stay as their own record: P2c stopped at 33 of 40 runs
(`results-2026-11-30-phase2-pilot.md` § P2c). Only the model differs between
the two series. A Qwen3.8 run and an Ornith run do not form a pair.

**Status:** P2c, P3a, P3c, P3d and P3e are complete (40 runs each). P3e ended
at 01:02 on 2026-12-01.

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

**Verdict on P3a** (the spectrum probe, paired with P2c).
- **Completion did not move:** 1 of 40 runs, against P2c's 2. The one done
  run never ran a failing test, so the probe never ran in it.
- **The suspects were right:** in 20 of the 24 runs that got them, a form the
  PR changed was among the top 5, or a missing name pointed at it.
- **But they came late or not at all.** The design sends the probe before the
  agent's first step, after a red baseline. Nothing on the bench's path runs
  that baseline, so the probe waited for the model's own first red run:
  - it ran at action 19 (median);
  - it never ran in 13 runs;
  - in 3 runs, a load failure used up its one run.
- **Paths that name nothing fell** from 24% to 7% of the calls, but the probe
  did not cause it. The rate fell before the probe ran and in runs without
  one. It also fell during P2c itself.

**Verdict on P3c** (the Budget section and named reads, paired with P3a).
- **Completion did not move:** 1 of 40 runs, as in P3a.
- **Fewer runs never edited,** 17 against 21, but 12 runs still ended at the
  budget, 8 of them without an edit.
- **The Budget warning did not redirect the model.** It came in 19 runs, and
  1 edited within 5 actions. Ornith named the budget only in its last
  actions, and then mostly read again.
- **The read fix is narrow on this model:** it fits 17 of the 80 oversized
  named reads. Ornith's come from content patterns and whole files, and it
  reads Lisp mostly with fs-read-file, which the fix does not touch.

**Verdict on P3d** (re-rooted reads and the stop gate, paired with P3c).
- **Completion did not move:** none of the 40 runs, against P3c's 1. The run
  that lost its done found the cause, but its three edits were refused on
  their own arguments.
- **The re-root works as designed.** It took 92 of the 168 paths that named
  nothing (55%); its replay on P2c's log took 51%. Most of what it leaves
  names a file that exists nowhere under the root.
- **The stop gate had nothing to catch.** It checked the 9 runs that had a
  source patch when the governor halted them, and all 9 were red. No P3d run
  had a fix that passed.
- **Neither fix reaches the layer that ends Ornith's runs:** 19 runs never
  edited, and no edit turned an acceptance test green.

**Verdict on P3e** (the baseline and the probe before the first step, paired
with P3d).
- **Completion did not move:** none of the 40 runs, as in P3d.
- **The probe is where the design puts it:** at action 2 in every run, after
  the harness's red baseline. A form the PR changed was among its suspects in
  36 of 40.
- **The right suspect did not lead to an edit.** 20 runs never edited (P3d:
  19), and 16 of them had the right suspect in their first view.
- **Runs ended sooner instead:**
  - the model gave up in 15 runs (P3d: 9);
  - 11 of those reasons name a form the PR changed, and 8 of those runs never
    sent an edit.
- **What is left on Ornith is the edit itself:** choosing to make it, and
  making the call right. 62 of P3e's 81 edit calls were refused. A third of
  them sent part of a definition as the whole of it.
- **A side effect to test:** since the Budget section came in P3c, the model
  cites the action budget when it gives up, and 13 of those 15 runs had 20 or
  more actions left. No give-up cited it before.

## Setup

- **Model:** `ornith-ai/Ornith-1.5-35B-A3B-NVFP4`, on the same endpoint and
  runner as Qwen3.8. The runner turns thinking off
  (`chat_template_kwargs.enable_thinking=false`) and sends
  `response_format: json_object`. Ornith honours both: no run ended on its
  reply format.
- **Pins:** the same as the Qwen3.8 series.
  - harness: P2c d241cfd, P3a 531b07b, P3c d963572, P3d e7551a6, P3e 81bb517;
  - cl-mcp e22cf9e, cl-spec 358141c;
  - guided, `--json-mode on`, n=4, one run at a time, timeout 1800 s;
  - the runner is frozen in each experiment's directory.
- **Tasks:** the same 10 mined cl-spec PR tasks (pr25 … pr215).
- **Experiments:** `p2c-ornith-json`, `p3a-ornith-json`,
  `p3c-ornith-json-readloop`, `p3d-ornith-json-paths`, `p3e-ornith-json-baseline`.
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

## P3a on Ornith: the spectrum probe

P3a adds the spectrum probe (6e3b078, 531b07b;
`docs/superpowers/specs/2026-11-30-spectrum-localization-design.md`). Once the
tests have failed, the harness asks the live image which functions the
failing tests ran and the passing tests rarely did. The view lists them as
Suspects. Nothing else on the bench's path changes from P2c.

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | F | F | P | P | 0/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | P | P | P | P | 0/4 |
| #153 | P | F | P | P | 0/4 |
| #164 | **D** | P | P | P | 1/4 |
| #179 | F | P | P | P | 0/4 |
| #182 | P | P | F | F | 0/4 |
| #201 | P | F | P | P | 0/4 |
| #212 | F | P | P | P | 0/4 |
| #215 | P | F | P | P | 0/4 |

- **Done:** 1 of 40 runs, against P2c's 2.
  - Per fixture: better on 1 (pr164), worse on 2 (pr25, pr110), level on 7.
    The two-sided sign test gives p = 1.0.
  - The independent grade is green only in the done run.
- **What ended the runs:**

  | ending | P2c | P3a |
  |---|---|---|
  | 80-action budget | 14 | 12 |
  | stall rule | 7 | 9 |
  | the model gave up | 6 | 8 |
  | failed patches | 6 | 5 |
  | repetition | 5 | 4 |
  | the kernel's 150-step cap | — | 1 |
  | done | 2 | 1 |

- **Edits:**
  - never edited: 23 runs in P2c, 21 in P3a;
  - edited a form the PR changed: 12 runs in each (applied: 9 and 11).
- **Speed:** 172 s and 62 model calls per run (P2c: 163 s, 64).
- **Integrity:** no silent wrong completion, and no DONE without a green clean
  gate.

### When the probe ran

`analyze.py probe` gives the figures below.

| the probe | runs |
|---|---|
| put suspects in the view | 24 |
| failed: the test system had not loaded | 3 |
| never ran | 13 |

- **Why it never ran:**
  - 10 runs never saw a red run-tests: pr153 r1, r2 and r4, pr164-r1,
    pr182-r2, pr201-r3, pr212 r1 and r4, pr215-r4 and pr54-r4.
  - 3 runs saw only test names that did not resolve (pr179-r4, pr212-r2,
    pr54-r3). cl-mcp answers those with an `unresolved` verdict, which carries
    no signal, so they are not failures.
- **Why it failed** (pr110-r1, pr164-r2, pr212-r3):
  - the first failure the harness saw was the `SYSTEM-LOAD` sentinel: an edit
    of the model's had broken the load;
  - the probe took it for a failing test and found no rove test loaded
    ("no rove test of the project is loaded");
  - it runs once per mission, so that was its only run.
- **When it ran:** at action 2 to 59, median 19.
  - The design sends it after the red baseline, before the agent's first step.
  - On the bench's path, nothing runs a baseline. Guided waits for the first
    red run-tests, which is the model's own.

### Whether the suspects were right

- **Right in 20 of 24 runs:** a form the PR changed is among the top 5
  suspects, or a missing name's mention points at it. The offline evaluation
  had 9 of 10 tasks.
- **The misses:**
  - pr182, 3 runs: the fix form is not among the 10 suspects the probe
    reports, of which the view lists 8 (11th offline);
  - pr164-r3: 6th.
- **Time:** the probe took 1 to 19 s, as it did offline.

### Whether the model used them

- **Reading them:** in 10 of the 24 runs, the model later read or edited a
  suspect by name.
- **Editing after them:** in the 8 runs whose first edit came after the
  probe, it came 1 to 13 actions later.
- **Right suspects that did not lead to a done:**
  - **pr110 r2–r4:** the fix form ranked 1st. The model edited it 3 to 17
    times, and the test stayed red. Here the bottleneck is writing the fix.
  - **pr54 r1–r2 (1st) and pr215 r1–r3 (4th):** never edited. Three of these
    runs ended at the budget, one at the stall rule, and one gave up.
  - **pr201:** r1 and r2 (4th) never edited, and r4's one edit (1st) failed.

### Paths that name nothing fell, but not from the probe

- **The fall:** from 480 refusals (23.8% of calls) to 139 (7.4%).
- **The harness cannot explain it:**
  - until the probe runs, the view is the same as P2c's, because an empty
    Suspects section is not rendered;
  - yet the rate was already low before the probe, in runs that had one
    (9.1%);
  - in runs without one, it was 10.1%;
  - in each run's first 10 actions, it was 14.1%, against P2c's 27.5%.
- **The rate moved within P2c too:**

  | repetition | r1 | r2 | r3 | r4 |
  |---|---|---|---|---|
  | P2c (12:52–15:04) | 36% | 20% | 18% | 16% |
  | P3a (15:08–17:27) | 4% | 9% | 11% | 5% |

- **What did not change:** the runner, the pins and the model name. The median
  time per model call stayed at 1.8 to 2.4 s.
- **Cause:** outside the harness, and not visible from here. The endpoint is
  shared, and we cannot inspect it.
- **Consequence for P3d:** compare paths within its own runs (reads
  re-rooted against reads still refused), not refusal rates across sweeps.

### Other observations

- **The kernel's step cap** (pr212-r1): the run made 73 actions and 77
  findings.
  - Findings are model calls, but the action budget does not count them, so
    the kernel's 150-step cap stopped the run before the 80-action budget did.
  - The findings were spread through the run rather than in one long loop.
- **Giving up:** 8 runs gave up, against P2c's 6. pr25-r1 gave up after 4
  actions, and pr182-r4 after 3.

### Verdict on Phase 3a

- **The probe is accurate on live runs:** 20 of the 24 runs got right
  suspects.
- **Completion did not move,** and the never-edited runs barely moved.
- **The design's premise did not hold:** on the bench's path, the probe did
  not run before the agent's first step. In half of the runs, it came after
  the model had spent about 20 actions, or it never came.
- **What P3a measured,** then, is a late probe, not the one the design
  describes. The fixes below make it the designed one, and P3e measures that.

## P3c on Ornith: the Budget section and named reads

P3c adds two changes aimed at the runs that never edit
(`docs/superpowers/specs/2026-11-30-budget-view-design.md`):
- **The Budget section** (317cba7): the view shows the actions used and
  left. After 30 actions with neither an edit nor a test run, it adds a
  warning that more reading will not fix the failure.
- **A named read keeps its form** (d963572): a lisp-read-file result over the
  capture's 8,000 characters first has its outline cut to one short line per
  form.

Between 531b07b and d963572, nothing else changes on the bench's path.
- The frozen runner is the same file.
- The other commits add entry points the runner does not call (mission specs
  and plans, escalation, the Anthropic provider) and budgets it does not set
  (wall clock, USD).
- Each model call now also logs a `model_usage` metric event.

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | **D** | F | P | F | 1/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | P | P | P | P | 0/4 |
| #153 | P | P | P | F | 0/4 |
| #164 | P | F | F | P | 0/4 |
| #179 | F | P | F | P | 0/4 |
| #182 | P | P | P | P | 0/4 |
| #201 | P | P | F | P | 0/4 |
| #212 | F | F | P | P | 0/4 |
| #215 | P | F | P | F | 0/4 |

- **Done:** 1 of 40 runs, as in P3a.
  - Per fixture: better on 1 (pr25), worse on 1 (pr164), level on 8. The
    two-sided sign test gives p = 1.0.
  - The independent grade is green only in the done run.
- **What ended the runs:**

  | ending | P3a | P3c |
  |---|---|---|
  | 80-action budget | 12 | 12 |
  | stall rule | 9 | 12 |
  | the model gave up | 8 | 12 |
  | failed patches | 5 | 3 |
  | repetition | 4 | 0 |
  | the kernel's 150-step cap | 1 | — |
  | done | 1 | 1 |

- **Edits:**
  - never edited: 21 runs in P3a, 17 in P3c. Per fixture, fewer on 3 (pr25,
    pr153, pr215) and more on none (p = 0.25);
  - edited a form the PR changed: 12 and 16 runs (applied: 11 and 13);
  - of the 12 runs that ended at the budget, 8 never edited (P3a: 7).
- **Speed:** 201 s and 66 model calls per run (P3a: 172 s, 62).
- **Integrity:** no silent wrong completion, and no DONE without a green clean
  gate.

### The Budget section

`analyze.py budget` gives the figures below. P3a had no Budget section, so its
row counts where the warning would have come.

| | P3a | P3c |
|---|---|---|
| runs that reached 30 quiet actions | 16 | 19 |
| of them, edited within 5 actions | 0 | 1 |
| runs whose reasons named the action budget | 0 | 9 |

- **The warning did not turn reading into an edit.** One run (pr110-r3) made
  its first edit 3 actions after it. No reason quoted the warning.
- **The model noticed the budget only near its end.** Of the 9 runs that
  named it, 8 did so after action 69, quoting the used/left line ("I have 7
  actions left", "Budget is nearly exhausted (78/80 actions)").
- **And then it mostly read again:**
  - the next action was a read in 6 of the 9 runs, a test run in 2, and a
    give-up in 1;
  - pr182-r4: "I must make the correct edit on the first attempt. This read
    tells me exactly what the three acceptance tests expect";
  - only pr110-r4 edited afterwards, after 4 more reads.

### Named reads

`tools/bench/read-capture.lisp` replays the capture on the logged
lisp-read-file results.

| | results | over 8,000 chars | still over once the outline is cut |
|---|---|---|---|
| Qwen3.8 P2c (33 runs) | 912 | 463 | 161 |
| Ornith P2c | 164 | 93 | 65 |
| Ornith P3a | 172 | 76 | 62 |
| Ornith P3c | 183 | 80 | 63 |

- **The fix helps Ornith much less than Qwen3.8.** It fits 65% of Qwen3.8's
  oversized named reads, but only 17 of P3c's 80.
- **Why: Ornith asks differently.** Of P3c's 63 reads still over:
  - 42 carried a `content_pattern`, which expands every form whose body
    matches. For `validate-fixture-replay` (pr54), that is the 12-line
    function and its 135-line caller. Other patterns listed operators
    (`defun|defmethod|…`);
  - 19 asked for the whole file (`collapsed: false`);
  - 2 asked by name alone.
- **Ornith reads Lisp mostly with fs-read-file:** 25 calls a run, against 8
  lisp-read-file calls (Qwen3.8: 20 and 29). In P3c, 464 fs-read-file results
  passed 8,000 characters, and the capture kept their head. The fix does not
  touch that path.

### Other observations

- **Repetition parks went from 4 to 0.** P3a's came from fs-read-file and
  fs-list-directory loops, which neither change touches, so this is no credit
  to them.
- **The probe ran in more runs and earlier:** in 34 runs against 24, at
  action 12.5 (median) against 19. Nothing in the probe changed. Its suspects
  were right in 30 of the 34.
- **Paths that name nothing rose** from 7.4% of the calls to 17.1%, with no
  change on that path: the drift seen in P3a, the other way.

### Verdict on Phase 3c

- **Completion did not move:** 1 of 40, as in P3a.
- **The never-edited runs fell a little,** from 21 to 17, but not at the
  budget: 12 runs still ended there, 8 of them without an edit.
- **The Budget warning informs, but does not redirect.** Ornith named the
  budget only in its last actions, and then mostly read once more.
- **The read fix is right but narrow on this model.** Ornith's oversized
  reads come from content patterns, whole files and fs-read-file, which the
  fix does not shorten.
- **What P3c leaves:** a never-edited run needs a step it cannot spend on
  reading, not another line in the view. The candidates below record two ways.

## P3d on Ornith: re-rooted reads and the stop gate

P3d adds the two fixes for P2c's findings (e7551a6; § Candidates):
- **Re-rooted reads:** when a read tool's path names nothing under the root,
  the environment sends the path it was meant to name.
  - It drops a leading component that names a system at the root
    (`cl-spec/tests/x.lisp` becomes `tests/x.lisp`).
  - Else it takes the longest tail of two or more components that exists.
  - Writes keep their path. The action event records the rewrite; the view
    does not show it.
- **The stop gate:** before the governor halts a run, the kernel asks the
  policy for a gate.
  - Once a source patch has applied, guided answers with its clean gate: a
    worker restart, a load with the fasls cleared, and the whole suite.
  - When the gate is green, the run is done "at the stop gate".

Between d963572 and e7551a6, nothing else changes on the bench's path.
- The frozen runner is the same file. It calls `run-mission`, whose only
  change is to pass the stop gate on.
- The other commits add the docker sandbox, the planner, batches, escalation
  and the independent check. The runner uses none of them.
- Each model call now holds a slot of its endpoint. With one mission at a
  time, it never waits.

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | F | F | P | P | 0/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | P | F | P | P | 0/4 |
| #153 | F | P | P | P | 0/4 |
| #164 | P | P | F | F | 0/4 |
| #179 | P | P | P | P | 0/4 |
| #182 | F | F | P | P | 0/4 |
| #201 | P | P | P | P | 0/4 |
| #212 | P | F | P | P | 0/4 |
| #215 | P | P | P | F | 0/4 |

- **Done:** none of the 40 runs, against P3c's 1.
  - Per fixture: worse on 1 (pr25), level on 9. The two-sided sign test
    gives p = 1.0.
  - The independent grade is green in no run.
- **What ended the runs:**

  | ending | P3c | P3d |
  |---|---|---|
  | 80-action budget | 12 | 10 |
  | stall rule | 12 | 12 |
  | the model gave up | 12 | 9 |
  | failed patches | 3 | 5 |
  | repetition | 0 | 3 |
  | reply format | — | 1 |
  | done | 1 | — |

- **Edits:**
  - never edited: 17 runs in P3c, 19 in P3d;
  - edited a form the PR changed: 16 and 15 runs (applied: 13 and 11);
  - of the 10 runs that ended at the budget, 7 never edited (P3c: 8 of 12).
- **Speed:** 188 s and 57 model calls per run (P3c: 201 s, 66).
- **Integrity:** no silent wrong completion, and no DONE without a green clean
  gate.

### Re-rooted reads

`analyze.py paths` gives the figures below. For the runs before the rule, it
replays the rule on each refused path, against the run's sandbox.

| | P2c | P3a | P3c | P3d |
|---|---|---|---|---|
| calls | 2015 | 1869 | 2040 | 1841 |
| paths that named nothing | 480 | 139 | 349 | 168 |
| of them, the rule's (P3d: re-rooted) | 247 (51%) | 81 (58%) | 217 (62%) | 92 (55%) |
| refused | 480 (23.8%) | 139 (7.4%) | 349 (17.1%) | 76 (4.1%) |

- **The rule took its share,** 55% of P3d's paths that named nothing, in
  27 runs. The replays on the earlier logs give 51% to 62%.
- **The fall from 17.1% is not all the rule's.** Without it, 9.1% of P3d's
  calls would have named nothing. The model also sent fewer such paths: the
  drift seen in § P3a.
- **What it re-rooted:** mostly the package written as a path
  (`cl-spec/tests/…` to `tests/…`), and the sandbox's name in front of a real
  path (`sandbox/src/…` to `src/…`).
- **The model kept the wrong path,** as the view does not show the rewrite.
  pr153-r4 sent `sandbox/src/backends/check-it-generators.lisp` 13 times.
  Every one of those reads succeeded, so it cost no action.
- **What the rule leaves** (P3d's 76 refused calls):

  | the path | calls |
  |---|---|
  | nothing like it under the root (`src/field-spec-test.lisp`) | 32 |
  | its name in another directory (`spec/backends/check-it-generators.lisp` for `src/backends/…`) | 17 |
  | a missing or wrong extension (`src/backends/check-it`, `…/type-generator-test.lisper`) | 13 |
  | the system's name inside the path (`projects/common-cl/cl-spec/src`) | 6 |
  | a file given to `fs-list-directory` | 4 |
  | absolute at `/`, naming a real file when read relative (`/src/backends/…`) | 2 |
  | a write, or no path | 2 |

  - A name alone is not enough for the rule, by design: one component can
    match the wrong file.
  - Two rows are gaps in the rule, 8 calls together:
    - it drops a system's name only at the start of the path;
    - it checks an absolute path's components below the root before it looks
      for a tail. `/src/backends/x.lisp` read that way exists, so the rule
      leaves it, and cl-mcp refuses it as outside the root.

### The stop gate

`analyze.py paths` also counts the gate's verdicts.

- **It checked 9 runs, and all 9 were red.** These are the runs that had a
  source patch applied when the governor halted them. Two more patched runs
  ended on a give-up and on their reply format, which the gate does not
  precede.

  | the gate's verdict | runs |
  |---|---|
  | tests red (pr110-r3: 1 of 1150; pr179 r2–r4: 1, 1 and 7 of 1334) | 4 |
  | the load failed (pr110-r4, pr164-r1, pr179-r1; pr153-r3's test system) | 4 |
  | the worker's heap ran out in run-tests (pr110-r1) | 1 |

- **In pr110-r3 and pr179 r2–r3, the red test was the PR's acceptance test,**
  red as it was at the start. Every other test passed.
- **No run had a fix to find:** the independent grade is green in none of the
  40. P3d did not meet the case the gate is for, P2c's pr164-r3.
- **Cost,** once per halted run (a worker restart, a load and the suite):
  0.3 to 4 s when the load failed, 22 to 36 s for the whole suite, and 62 s
  when the heap ran out.

### Other observations

- **The lost done:** in P3c, pr25-r1 finished by changing the class
  `call-arguments-spec`. In P3d it found the same place: the test sets a slot
  that has only a reader. All three of its edits were refused:
  - a `lisp-edit-form` whose content did not balance;
  - a `lisp-edit-form` with `path` in place of `file_path`;
  - an `fs-write-file` over the `.lisp` file.

  It then gave up, calling the task "blocked by a fundamental mismatch".
  Neither change touches this.
- **Repetition parks came back,** from 0 to 3: the same `pool-kill-worker`
  5 times in a row (pr179-r1), and the same `fs-read-file` (pr25-r4,
  pr182-r3). P3a had 4.
- **The probe,** unchanged since P3a, put suspects in 26 runs, at action 2 to
  76 (median 18), and they were right in 23. It never ran in 9 runs, and in 4
  it failed: "no rove test of the project is loaded". P3e pairs with these
  figures.

### Verdict on Phase 3d

- **Completion did not move:** none of 40, against P3c's 1. That run's
  cell lost its done on edits the model got wrong.
- **The re-root does what it was built to do.** It took 55% of the paths that
  named nothing, in line with its replays. What it leaves mostly names files
  that exist nowhere. Two small gaps (8 calls) are recorded below.
- **The stop gate found no fix to finish:** the 9 runs it checked were red,
  and no run's grade was green.
- **Neither reaches the layer that ends Ornith's runs.** 19 runs never edited,
  and the edits made did not turn an acceptance test green. That layer is the
  P3c candidate, a step the model cannot spend on reading, and beyond it the
  model's own fixes.

## P3e on Ornith: the baseline and the probe before the first step

P3e adds the fixes for P3a's findings (81bb517; § Candidates):
- **The baseline:** when nothing has run the tests, guided sends the canonical
  verify as its own first step. When that is red, the probe follows. The
  agent's first view holds the failures and the suspects.
- **The probe waits past `SYSTEM-LOAD`,** and the harness's steps stay in the
  action space.
- **The governor counts the baseline as the first stalled verify cycle.**

Between e7551a6 and 81bb517, only `next/src/llm-policies.lisp` changes on the
bench's path.

| PR | r1 | r2 | r3 | r4 | done/n |
|---|---|---|---|---|---|
| #25 | P | P | P | P | 0/4 |
| #54 | P | P | P | P | 0/4 |
| #110 | P | P | P | P | 0/4 |
| #153 | F | P | P | F | 0/4 |
| #164 | P | P | P | P | 0/4 |
| #179 | P | F | F | F | 0/4 |
| #182 | P | F | F | F | 0/4 |
| #201 | P | P | F | P | 0/4 |
| #212 | F | P | F | F | 0/4 |
| #215 | F | P | F | F | 0/4 |

- **Done:** none of the 40, as in P3d.
  - Per fixture: level on all 10. The two-sided sign test gives p = 1.0.
  - The independent grade is green in no run.
- **What ended the runs:**

  | ending | P3d | P3e |
  |---|---|---|
  | the model gave up | 9 | 15 |
  | failed patches | 5 | 9 |
  | 80-action budget | 10 | 9 |
  | stall rule | 12 | 5 |
  | repetition | 3 | 2 |
  | reply format | 1 | — |

- **Speed:** 173 s and 49 model calls per run (P3d: 188 s, 57).
- **Integrity:** no silent wrong completion, and no DONE without a green clean
  gate.

### The probe before the first step

- **It ran at action 2 in all 40 runs,** after the baseline at action 1. In
  P3d it gave suspects in 26 runs, at action 2 to 76 (median 18), and never
  ran in 9.
- **The suspects were right in 36 of 40.** A form the PR changed was among the
  top 5, or a missing name pointed at one. The other 4 are pr182's: no form
  its PR changed is among the suspects.
- **The model then read or edited a suspect by name in 24 runs** (P3d: 12
  of 26).
- **It did not produce edits:**
  - 20 runs never edited (P3d: 19). In 16 of them, the right suspect was in
    the first view.
  - The first edit came at action 14.5 (median; P3d: 16).
- **The model ran the tests less often.** It ran them itself 1.3 times per run
  (P3d: 2.7), and 21 runs never did (P3d: 9). The baseline had already shown
  the failures.

### How the runs ended instead

- **Runs that never edited gave up sooner,** instead of reading until a limit
  stopped them:

  | how a never-edited run ended | P3d | P3e |
  |---|---|---|
  | the model gave up | 4 | 11 |
  | 80-action budget | 7 | 4 |
  | stall rule | 6 | 3 |
  | repetition | 2 | 2 |

- **The give-ups name the fix site.** `analyze.py giveup` matches each
  give-up's reason against the forms the PR changed. It counts compound names
  only, because a plain word such as `shrink` can be ordinary prose.

  | | P2c | P3a | P3c | P3d | P3e |
  |---|---|---|---|---|---|
  | the model gave up | 6 | 8 | 12 | 9 | 15 |
  | its reason names a form the PR changed | 2 | 4 | 6 | 5 | 11 |
  | of those, never sent an edit | 1 | 3 | 1 | 1 | 8 |

  - Give-ups came at action 18 (median; P3d: 31).
  - The reasons describe the fix and decline to make it:
    - "I cannot safely make the patch" (pr179-r3);
    - "Rather than guess at the exact … internals" (pr215-r3);
    - "Investigation is essentially complete." (pr212-r4).
  - pr179-r4 named the PR's first hunk exactly: derive `case-name` from the
    case alone. Its three edits were refused (§ Edits).
- **The give-ups cite the action budget** since the Budget section came in P3c:

  | | P2c | P3a | P3c | P3d | P3e |
  |---|---|---|---|---|---|
  | give-ups citing the action budget | 0 of 6 | 0 of 8 | 3 of 12 | 4 of 9 | 8 of 15 |
  | of those, with 20 or more actions left | — | — | 2 | 4 | 7 |

  - pr215-r1 gave up at action 10: "I could not complete the two required
    source patches within the available budget". Its Budget section said 70
    of 80 actions were left.
  - This fits the section giving Ornith a reason to stop, but does not prove
    it. No sweep compares the same harness with and without the section.
- **The stall rule ended 5 runs** (P3d: 12).
  - In 3 of them (pr153-r2, pr182-r1, pr25-r2), the baseline was the first
    red run of the streak. The model's second test run without an edit parked
    them.
  - None of the 3 had edited.

### Edits

`analyze.py edits` sorts the refused edit calls by cause.

| | P2c | P3a | P3c | P3d | P3e |
|---|---|---|---|---|---|
| edit calls | 70 | 99 | 96 | 87 | 81 |
| applied | 26 (37%) | 37 (37%) | 44 (46%) | 31 (36%) | 19 (23%) |

P3e's 62 refused calls:

| cause | calls |
|---|---|
| a `lisp-edit-form` replace whose content is part of the definition | 22 |
| `form_type` written short (`class`, `package`, `var`, `method`, `condition`) | 13 |
| a path outside the root, one the read rule re-roots (`/workspace/src/explain.lisp`) | 7 |
| `file_path` missing | 6 |
| content that does not balance | 5 |
| `fs-write-file` with an absolute path, or over a `.lisp` file | 6 |
| other (`old_text` not found, no form of that name, two forms of that name) | 3 |

- **The harness refuses the first kind itself** (`%body-only-replace`). cl-mcp
  would put the part in place of the whole definition.
  - The refusal says what is wrong, but not to use `lisp-patch-form`, and the
    model sent the same shape again.
  - pr179-r4 sent `(case-name (and case (function-case-name case)))`, the PR's
    first hunk, three times this way.
  - Each earlier sweep had 12 to 23 such refusals.
- **The short `form_type`s come from 6 runs,** pr25 and pr164 among them.
  cl-mcp's refusal says the file has no `class` form and lists its top-level
  forms. The model sent the same `form_type` again: 3 times in pr25-r4,
  pr164-r3 and pr164-r4.
- **The 7 outside the root come from 4 runs.** Each wrote a made-up root
  (`/data/`, `/workspace/`, `/home/ubuntu/opencl-mcp-cl-spec/`) in front of a
  real path. All 4 parked on failed patches.
  - The re-root takes reads only, on purpose: a rewritten write target could
    be another file.
  - Earlier sweeps had 0 to 4 such edits.

### Paths and the stop gate

- **Paths that named nothing:** 33 of the 1631 calls (2.0%). The re-root took
  75 reads in 22 runs. The rate moves between sweeps (§ P3a), so this is not a
  P3e signal.
- **The stop gate checked 12 runs** as the governor halted them: 8 were red on
  tests and 4 on the load. None was green.

### Verdict on Phase 3e

- **Completion did not move:** none of 40, as in P3d.
- **The probe works as designed:** at action 2 in every run, right in 36 of
  40, and the model read a suspect by name in 24.
- **Knowing where did not lead to an edit.** The never-edited runs stayed at
  20, and they ended sooner: on a give-up that names the fix site.
- **This changes the P3c candidate.** In P3e the model stopped reading by
  giving up, so a step offering only edits and a give-up would meet the same
  give-up. Two layers are left:
  - the decision to edit;
  - the edit call itself: 62 of 81 refused, 22 of them a part sent as the
    whole.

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
- **Harness:** e7551a6, the commit that adds them. Between d963572 and it,
  nothing else changes on the bench's path. The runner drives `run-mission`
  with a pinned host cl-mcp, so the sandbox is not involved.
- **Signals:**
  - **paths:** compared within P3d's own runs, as reads re-rooted against
    reads still refused. The refusal rate moves between sweeps for reasons
    outside the harness (§ P3a), so a fall against P3c would prove nothing;
  - **the stop gate:** runs that end as "done at the stop gate".

`docs/improvement-backlog.md` § 2026-11-30 P3a on Ornith-1.5:
- **Run the probe before the agent's first step,** as the design says.
  - **Implemented:** when nothing has run the tests, guided runs the canonical
    verify itself; when that is red, the probe follows. The agent's first view
    holds the failures and the suspects.
  - Green-stop skips the harness's own run: tests green before any step are
    the starting state, not a stop the agent reached.
  - The governor counts the red baseline as the first stalled verify cycle,
    as designed: its threshold of 3 allows for one observe-phase run. After the
    baseline, a second run in a row without an edit parks the run. Before, the
    third one did.
- **The probe waits past `SYSTEM-LOAD`:** cl-mcp's sentinel for a test system
  that did not load is no failing test. Implemented.
- **The harness's steps stay in the action space:** the baseline needs
  `run-tests` there, and the probe `repl-eval`. A call outside the space is
  refused before it is an action and leaves no event, so under the
  `generic-mcp` condition the probe was sent again at every step. The bench
  runs `runtime-native`, so no measured run hit this.
- **Right suspects that did not lead to a done, and findings the action budget
  does not count:** recorded only.

**P3e** measures the probe fixes, paired with P3d, after it.
- **Harness:** the commit that adds them. Between e7551a6 and it, the bench's
  path changes only in guided's harness steps and green-stop.
- **Cost:** the baseline and the probe take 2 of the 80 actions in every run.
  In P3a, the probe took 1 in the runs where it ran. A whole-suite run took
  3 s (median) in P3a, and the probe 1 to 19 s.
- **Signals:**
  - the probe runs before the agent's first step in every run;
  - the never-edited runs, and the actions before the first edit;
  - the stall-rule endings, counting apart those that stopped at the second
    run in a row without an edit after the baseline.

`docs/improvement-backlog.md` § 2026-11-30 P3c on Ornith-1.5 (recorded only):
- **A step the model cannot spend on reading.** When the quiet run grows long,
  or few actions are left, guided would offer only the edit tools and a
  give-up for one step, or ask for the edit as a harness step. Which step
  offers which tools is a design question for the policy, so it waits for a
  design.
- **Shape the oversized reads Ornith makes:**
  - an fs-read-file of Lisp source over the bound could keep the file's
    outline instead of its head, so the next read can name a form;
  - a `content_pattern` read could keep first the forms named like the
    pattern, ahead of their callers.

`docs/improvement-backlog.md` § 2026-11-30 P3d on Ornith-1.5 (recorded only):
- **Close the re-root rule's two gaps:** 8 of P3d's calls, and 3 to 6 in each
  earlier sweep by replay.
  - Drop everything up to a component that names a system at the root, not
    only a leading one.
  - Read an absolute path outside the root as relative before looking for a
    tail.
- **Say in the result when a path was re-rooted,** so that the model writes
  the right one next. In P3d, a run sent the same wrong path 13 times. Every
  such read succeeded, so the gain is small.

`docs/improvement-backlog.md` § 2026-12-01 P3e on Ornith-1.5 (recorded only):
- **Point a replace with part of a definition at `lisp-patch-form`.**
  `%body-only-replace` refuses such a call. Its message could name the tool
  that takes a part: `old_text` copied from the form, and `new_text`.
  - 22 of P3e's 62 refused edits, and 12 to 23 in each earlier sweep.
  - pr179-r4 sent the PR's exact fix line three times this way.
- **Read a short `form_type` as its definer:** `class` as `defclass`,
  `package` as `defpackage`, `method` as `defmethod`, `condition` as
  `define-condition`. `var` names several definers, so it stays refused.
  - 13 in P3e, from 6 runs; 1 to 4 in each earlier sweep.
- **Re-root an edit's path the way a read's is,** when the path lies outside
  the root or names nothing, and a tail of it exists.
  - 7 in P3e, from 4 runs; 0 to 4 in each earlier sweep.
  - The rule left writes out on purpose, so this needs a decision.
- **A give-up before the first edit:** refuse it once. Return the suspects and
  the model's own last finding, and ask for the edit it describes.
  - 8 of P3e's 15 give-ups named a form the PR changed and never sent an edit.
  - It takes the place of P3c's "a step the model cannot spend on reading":
    in P3e the model stopped reading by giving up.
- **Test the Budget section's count against its absence:** show the count only
  near the end. Since the section came, 13 give-ups cited the budget with 20
  or more actions left.

**Next:** which of these P3f measures, if any, is the maintainer's decision.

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
# P3a: the same sweep with --exp p3a-ornith-json --harness 531b07b
python3 tools/bench/aggregate.py $B/p3a-ornith-json --compare $B/p2c-ornith-json
python3 tools/bench/analyze.py probe p3a-ornith-json
python3 tools/bench/analyze.py quiet p2c-ornith-json p3a-ornith-json
python3 tools/bench/analyze.py paths p2c-ornith-json p3a-ornith-json
# P3c: the same sweep with --exp p3c-ornith-json-readloop --harness d963572
python3 tools/bench/aggregate.py $B/p3c-ornith-json-readloop --compare $B/p3a-ornith-json
python3 tools/bench/analyze.py quiet p3a-ornith-json p3c-ornith-json-readloop
python3 tools/bench/analyze.py budget p3a-ornith-json p3c-ornith-json-readloop
CLH_READ_CAPTURE_EXPS="p2c-guided-json p2c-ornith-json p3a-ornith-json p3c-ornith-json-readloop" \
  ros run --load tools/bench/read-capture.lisp
# P3d: the same sweep with --exp p3d-ornith-json-paths --harness e7551a6
python3 tools/bench/aggregate.py $B/p3d-ornith-json-paths --compare $B/p3c-ornith-json-readloop
python3 tools/bench/analyze.py endings p3c-ornith-json-readloop p3d-ornith-json-paths
python3 tools/bench/analyze.py quiet p3c-ornith-json-readloop p3d-ornith-json-paths
python3 tools/bench/analyze.py paths p2c-ornith-json p3a-ornith-json p3c-ornith-json-readloop \
  p3d-ornith-json-paths
python3 tools/bench/analyze.py probe p3d-ornith-json-paths
# P3e: the same sweep with --exp p3e-ornith-json-baseline --harness 81bb517
python3 tools/bench/aggregate.py $B/p3e-ornith-json-baseline --compare $B/p3d-ornith-json-paths
python3 tools/bench/analyze.py probe p3e-ornith-json-baseline
python3 tools/bench/analyze.py endings p3d-ornith-json-paths p3e-ornith-json-baseline
python3 tools/bench/analyze.py quiet p3d-ornith-json-paths p3e-ornith-json-baseline
python3 tools/bench/analyze.py stall p3d-ornith-json-paths p3e-ornith-json-baseline
python3 tools/bench/analyze.py paths p3d-ornith-json-paths p3e-ornith-json-baseline
python3 tools/bench/analyze.py giveup p2c-ornith-json p3a-ornith-json p3c-ornith-json-readloop \
  p3d-ornith-json-paths p3e-ornith-json-baseline
python3 tools/bench/analyze.py edits p2c-ornith-json p3a-ornith-json p3c-ornith-json-readloop \
  p3d-ornith-json-paths p3e-ornith-json-baseline
```
