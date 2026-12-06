# P3e on Qwen4-35B-A3B — 2026-12-06

The bench endpoint now serves `Qwen4-35B-A3B` in place of
`ornith-ai/Ornith-1.5-35B-A3B-NVFP4`. This run repeats P3e
(`results-2026-11-30-phase3-ornith.md` § P3e) with only the model changed:
same harness (81bb517), cl-mcp (e22cf9e), cl-spec (358141c), runner blob
(e6b6dc5), tasks, dial and JSON mode. Between 81bb517 and this document's
commit only `tools/bench/` analysis scripts and docs changed; nothing on the
bench's path.

The endpoint was reached through an SSH tunnel (`http://localhost:8000/v1`).
The server reports `owned_by: basalt` and `n_ctx` 1048576. It accepts
`chat_template_kwargs.enable_thinking: false` and `response_format:
{"type": "json_object"}` (probed before the sweep), so the runner's request is
the one Ornith got. Generation ran at about 98 tokens/s.

**Status:** complete, 40 runs, none invalid. The sweep ran 09:51–13:36.

**Verdict.**
- **Completion moved:** 12 of 40 runs done, against Ornith's 0 of 40.
  - Per fixture: 4 better, none worse, 6 level. The two-sided sign test gives
    p = 0.125: every change points one way, but only 4 fixtures moved.
  - The independent grade agrees: acceptance tests and the whole suite green in
    exactly the 12 done runs.
- **Ornith's layer is gone.** The model never gave up (Ornith: 15) and edited
  in 38 of 40 runs (Ornith: 20).
- **The next layer is the 80-action budget.** It ended 22 of the 28 parked runs.
  In the 6 fixtures still at zero, the model reads the PR's files and names the
  PR's forms, but its first edit comes late (action 58–80 in most runs), and
  the fixes there are large.
- **Integrity held:** no silent wrong completion, and no DONE without a green
  clean gate.

## Outcomes

| PR | fix size | r1 | r2 | r3 | r4 | done/n | Ornith P3e |
|---|---|---|---|---|---|---|---|
| #25 | +5/−1, 1 form | D | D | D | D | 4/4 | 0/4 |
| #110 | +1/−1, 1 form | D | D | D | D | 4/4 | 0/4 |
| #164 | +2/−2, 1 form | D | P | D | D | 3/4 | 0/4 |
| #212 | +6/−3, 2 forms | D | P | P | P | 1/4 | 0/4 |
| #54 | +67/−21, 7 forms, 3 files | P | P | P | P | 0/4 | 0/4 |
| #153 | +453/−64, 53 forms, 2 files | P | P | P | P | 0/4 | 0/4 |
| #179 | +26/−7, 7 forms, 3 files | P | P | P | P | 0/4 | 0/4 |
| #182 | +27/−11, 9 forms, 2 files | P | P | P | P | 0/4 | 0/4 |
| #201 | +42/−21, 1 form | P | P | P | P | 0/4 | 0/4 |
| #215 | +47/−17, 4 forms, 2 files | P | P | P | P | 0/4 | 0/4 |

(fix size: the PR's diff on `src/`, from `analyze.py evidence`.)

- **Done per repetition:** 4, 2, 3, 3 (mean 3.00, sd 0.82).
- **The split follows fix size.** Every fixture with a done run has a fix of 9
  changed lines or fewer. Every fixture at zero has 33 or more.
- **Speed:** 301 s and 63 model calls per run (Ornith P3e: 173 s, 49). The runs
  are longer because they no longer end on an early give-up.

## How the runs ended

| ending | Ornith P3e | Qwen4 P3e |
|---|---|---|
| done | — | 11 |
| done at the stop gate | — | 1 |
| the model gave up | 15 | 0 |
| 80-action budget | 9 | 22 |
| failed patches | 9 | 4 |
| stall rule | 5 | 1 |
| repetition | 2 | 1 |

- **The probe works as on Ornith.** It ran at action 2 in all 40 runs, and the
  suspects were right in 36 (a form the PR changed among the top 5, or a
  mention at one). The model named a suspect afterwards in 34 runs (Ornith: 24).
- **The stop gate made one done** (pr110-r2: the governor would have parked
  at the budget with a green fix in place). Its 22 verdicts: green 1, tests
  red 17, load red 4.
- **The stall rule ended one run** (Ornith: 5), and never with the harness's
  baseline in the streak. The model chose 1.4 test runs per run (Ornith: 1.3);
  12 runs never ran the tests themselves (Ornith: 21).

## The budget

- **Never edited: 2 of 40** (Ornith: 20). Both are short of the fix, not
  stuck: pr153-r1 read for 80 actions; pr201-r2 parked on repetition at 13.
- **The first edit comes late where the fix is large.**
  - Done runs: first edit at action 4–21.
  - Over all runs: action 4–80, median 35.5 (Ornith: 14.5, over its 20 edited
    runs).
  - Late first edits, at action 46–80 after 44–78 actions with no edit or test
    run: pr54 (all 4), pr153 (r2–r4), pr182 (all 4), pr201 (r1, r3), pr212 (r2,
    r4) and pr215 (r2–r4).
- **The model reads the right places.** In all 24 runs of the six zero
  fixtures, it read a file the PR changed and named a form the PR changed.
  pr179 edited early (action 9–38) on
  `classify-frame-failure`, the PR's form, and still ran out: 3 files and 7
  forms change in that PR.
- **The Budget warning did not bring the edit.** 24 runs reached 30 actions
  without an edit or a test run; 2 of them edited within 5 actions. The next
  edit came typically 27–47 actions later (Ornith: 15 runs, 1). In 15 runs a
  later reason named the action budget (Ornith: 5); in the budget-parked runs
  that was at action 66–79, too late to finish a multi-form fix.

## Edits

| | Ornith P3e | Qwen4 P3e |
|---|---|---|
| edit calls | 81 | 118 |
| applied | 19 (23%) | 59 (50%) |

Refused, by cause:

| cause | Ornith P3e | Qwen4 P3e |
|---|---|---|
| `old_text` not found | 1 | 15 |
| content that does not balance | 5 | 12 |
| no form of that name | 1 | 11 |
| `fs-write-file` over a `.lisp` file | 2 | 9 |
| content not one whole form | 22 | 6 |
| a required argument missing | 6 | 3 |
| `form_type` written short | 13 | 2 |
| a path outside the root | 7 | — |
| `fs-write-file` with an absolute path | 4 | — |
| several forms of that name | 1 | 1 |

- **Ornith's shapes nearly vanished:** a part sent as the whole (22 → 6), a
  short `form_type` (13 → 2), invented paths (11 → 0).
- **Qwen4's refusals are about content:** an `old_text` that is not in the form,
  an unbalanced replacement, a form name that does not exist. These cost
  actions in the runs that were already short of them.
- **Tool calls refused overall:** 8% of 2469 (Ornith: 11% of 1631). Paths that
  named nothing: 3 (Ornith: 33); the read rule re-rooted 15 reads.

## What it means for the candidates

The P3f candidates (`docs/improvement-backlog.md` § 2026-12-01) were drawn
from Ornith's runs. Against Qwen4:
- **Refuse a give-up before the first edit:** no give-up happened; no effect
  expected.
- **Point a partial replace at `lisp-patch-form`, read `form_type`
  shorthand, re-root an edit's path:** these target 6 + 2 + 0 refusals here;
  small.
- **The Budget section's action count (A/B):** the one candidate on Qwen4's
  layer. The warning fires at 30 quiet actions but the model does not act on
  it; whether the section shortens or lengthens the read before a large fix
  is now the open question.

Not yet in the backlog, from this run:
- the budget against fix size: 80 actions finish a one-form fix and not a
  multi-file one, so the budget may need to scale with the task, or the view
  should push the first edit earlier once the suspects are read;
- refusals of `old_text` not found and unbalanced content (27 of 59).

## Reproduce

```bash
export CL_HARNESS_LLM_BASE_URL=http://localhost:8000/v1   # SSH tunnel
export CL_HARNESS_LLM_API_KEY=dummy
export CL_HARNESS_LLM_MODEL=Qwen4-35B-A3B
B=~/.local/share/cl-harness/bench
mkdir -p $B/p3e-qwen4-json-baseline
cp $B/p3e-ornith-json-baseline/run-fixture.lisp $B/p3e-qwen4-json-baseline/
tools/bench/sweep.sh --exp p3e-qwen4-json-baseline --dial guided --json-mode on --n 4 \
  --harness 81bb517 --cl-mcp e22cf9e --cl-spec 358141c \
  --task-root ~/.local/share/cl-harness/tasks \
  --fixtures "cl-spec-pr25 cl-spec-pr54 cl-spec-pr110 cl-spec-pr153 cl-spec-pr164 \
              cl-spec-pr179 cl-spec-pr182 cl-spec-pr201 cl-spec-pr212 cl-spec-pr215"
python3 tools/bench/aggregate.py $B/p3e-qwen4-json-baseline --compare $B/p3e-ornith-json-baseline
python3 tools/bench/analyze.py endings p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py quiet p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py budget p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py stall p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py paths p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py giveup p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py edits p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py refusals p3e-ornith-json-baseline p3e-qwen4-json-baseline
python3 tools/bench/analyze.py probe p3e-qwen4-json-baseline
python3 tools/bench/analyze.py evidence p3e-qwen4-json-baseline
```
