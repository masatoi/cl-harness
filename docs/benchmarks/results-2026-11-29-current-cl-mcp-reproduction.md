# Current cl-mcp reproduction (Phase 1) — 2026-11-29

Roadmap item 1 (`docs/superpowers/specs/2026-11-29-practical-readiness-roadmap-design.md`):
re-run the July fixtures on the current cl-mcp, find what the four months of
cl-mcp drift broke, and fix it under measurement. Plan:
`docs/superpowers/plans/2026-11-29-phase1-repro-compat-ci.md` (Task 10).

**Verdict.** On the current cl-mcp (3.3, e22cf9e) and the current endpoint model, every dial
is at or above its July level: legacy 12/12, scripted+hint 10.5/12 (July 11),
blind guided 7.75/12 (n=4, sd 0.96, the same as July's final number), and
template 7.5/12 on the July 12 (July 5.0). The response-format drift (D1–D3) never showed up in a run. The
schema drift did show up: in 39% of its calls, guided filled in the `agent_id`
argument that cl-mcp 3.3 added to every tool. That was fixed (F6), and now 0
calls fill it in. No DONE was ever reached without a green clean-image gate (I3: 0 violations in 156
next runs). Blind guided stopped mainly when it repeated the same action. Two causes were
found and fixed:

- **Reloading after a patch.** Fixing it raised blind guided from 7.75 to
  **11.00/12** (S4, n=4, paired sign test p = 0.016).
- **Re-reading a file whose view excerpt stopped at 480 chars.** With that
  fixed (S5, 10.75/12), no run loops on re-reads any more.

What stops guided now is the next layer: tool-call construction, and fixing
only some of several sites.

## Setup

- **Model**: `/models/Qwen3.8-27B-NVFP4` (vLLM, `http://192.168.0.17:8000/v1`, dense,
  ≈2.5 s per generation). July used `nvidia/Qwen3.6-35B-A3B-NVFP4`, so the
  July numbers are a reference, not a paired baseline.
- **Fixtures**: `benchmarks/000…011` (template: `000…017`), sandbox-copied per mission.
- **Protocol**: `tools/bench/` (README). Strictly sequential, one standalone `ros run`
  per mission. cl-harness, cl-mcp and cl-spec are loaded from `git archive` snapshots,
  pinned for the server *and* its pool workers through `CL_SOURCE_REGISTRY`. Every
  experiment has a manifest, and infrastructure failures are moved out of the
  denominator and redone. All runs used the same runner (blob `b775e6fc01`). The
  governor is 80 actions / 4 failed patches / 5 identical actions (template: 300
  actions, its own K=3 and park). Thinking is off.
- **Results**: `~/.local/share/cl-harness/bench/p1-s{1,2,3}-*` (event logs, diffs,
  sandboxes, `metadata.json`), reported with `tools/bench/aggregate.py`.

| set | harness | cl-mcp | cl-spec | what changed |
|---|---|---|---|---|
| S1 | e4ab6ff | db9f5fa (cl-mcp at the July runs) | 358141c | baseline on the old server |
| S2 | e4ab6ff | e22cf9e (3.3) | 358141c | the server only |
| S3 | d17967b | e22cf9e | 358141c | the compat fixes F1–F6 |
| S4 | d17697c | e22cf9e | 358141c | S3 + N-1, refusals counted, H-load |
| S5 | a49dd79 | e22cf9e | 358141c | S4 + whole-file source facts |

## Results

DONE per repetition, out of 12 fixtures.

| dial | S1 | S2 | S3 | July reference |
|---|---|---|---|---|
| legacy (generic-mcp, blind) | 11, 11 | 11, 12 | 12, 12 | 12/12 |
| scripted + source hint | — | — | 10, 11 | 11/12 |
| guided, blind | 9, 6 | 8, 9 | 7, 9, 8, 7 (mean 7.75, sd 0.96) | 7.75 (n=4, sd 0.96) |
| template, blind (July 12 of the 18) | — | — | 7, 8 | 5.00 |
| template, blind (18 fixtures) | — | — | 12, 10 | — |

Cost per run (S3): legacy 19 s / 3.7 LLM calls; scripted+hint 18 s / 1.3; guided
35 s / 11.4; template 12 s / 3.2.

Paired per-fixture comparisons (`aggregate.py --compare`, two-sided sign test on
the fixtures that moved):

| comparison | improved / worsened / same | p |
|---|---|---|
| S2 vs S1, guided (the server) | 5 / 4 / 3 | 1.000 |
| S2 vs S1, legacy (the server) | 2 / 1 / 9 | 1.000 |
| S3 vs S2, guided (F1–F6) | 4 / 4 / 4 | 1.000 |
| S3 vs S2, legacy | 1 / 0 / 11 | 1.000 |

The server upgrade changed nothing measurable, and neither did the compat fixes
for completion. Their effect is on correctness: no `unresolved` verdict counted as
green, no status-error load counted as loaded, and no `agent_id` filled in.

S3 guided per fixture (r1–r4): 000 4/4, 001 4/4, 002 2/4, 003 2/4, 004 3/4, 005 3/4,
006 4/4, 007 2/4, 008 1/4, 009 1/4, 010 4/4, 011 1/4.

## Integrity (I3)

No next DONE without a green `clean-verification` oracle result, in any set
(S1–S3: 156 next runs: guided 24 + 24 + 48, scripted 24, template 36). Legacy
runs its own clean verify.

## Drift seen in the runs

- **D1–D3** (the `unresolved` verdict, `status:"error"` loads, qualified test
  descriptions): the shapes exist in cl-mcp 3.3 and the golden compat suite
  (`tests/compat/`) checks them. But no S2 run produced a state where they
  decided the outcome, which is why S2 matched S1. They were fixed anyway (F1–F5),
  because each turns a failure into a false green.
- **agent_id (F6)**: cl-mcp 3.3 added `agent_id` to every tool schema. In S2,
  guided filled it in on 150 of 385 actions (39%), with values it made up. The view now hides the
  parameter, and the environment strips it and records what it stripped. S3: 0 of 596
  actions carried it, so the strip never had to act.
- **N-1**: in S2 006 a `lisp-edit-form` replace whose content was only a body
  destroyed the defun. Both cl-mcp versions accept such a replace, so this is not
  drift. The environment now refuses it and records the refusal as a failed patch
  (in S4).
- **false sent as null (F7, found 2026-11-30 in the Phase 2 pilot):**
  - **The bug:** both of the harness's JSON decoders read a model's `false` as
    NIL, and yason writes NIL back as `null`.
  - **The drift:** cl-mcp af1e611 (in e22cf9e) refuses a `null` for a boolean,
    where July's cl-mcp read it as absent.
  - **Effect here:**
    - legacy: 0 calls were refused this way in S1, but 20 of 92 in S2 and 16
      of 89 in S3. legacy still solved 12/12; the fixtures are small;
    - guided: 5 of 596 calls in S3, 15 of 632 in S4.
  - **Fix:** 40b0bc0, `docs/benchmarks/results-2026-11-30-phase2-pilot.md`.

## Why blind guided stops

S3 guided: 17 of 48 runs did not finish. 14 were parked by the governor for
identical consecutive actions, 2 for consecutive failed patches, and 1 for
stalled verify cycles. In the identical-action parks, the repeated tool was:

| repeated action | parks | cause | fix | measured in |
|---|---|---|---|---|
| `fs-read-file` of the same file | 7 | the view's source fact keeps 480 chars; in 008 that cut the 1.2 KB file just before the buggy expansion, so every re-read showed the same excerpt | a49dd79: keep 8000 chars (a fixture file whole), say how to read the rest | S5 |
| `load-system` after a patch | 6 | the view did not say that the patched code is already loaded and what comes next | d17697c: the load line names its seq, "after the latest patch", and the next step (run-tests) | S4 |
| `lisp-read-file` | 1 | — | — | — |

Rebuilding the S3 008-r1 view from its event log at the start of the loop
(`compile-context` over the replayed world model) shows the cut excerpt; the same
replay with a49dd79 shows the whole macro. The view was 390 tokens of an
8000-token budget, so the budget was never the constraint.

## S6: template with working restores

The template restored a wrong edit by writing the file's pre-edit snapshot back
with `fs-write-file`. cl-mcp refuses that for an existing `.lisp` file, so all
28 restores in S3 failed silently. 2231a36 undoes an edit with its structural
inverse instead. S6 = 2231a36, template, blind, fixtures 000–017, with the same
runner as S3:

| | r1 | r2 | mean, 18 fixtures | July 12 |
|---|---|---|---|---|
| S3 | 12 | 10 | 11.0 | 7.5 |
| **S6** | 12 | 13 | **12.5** | 7.5 |

Per fixture: 4 improved, 1 worsened, 13 unchanged (p = 0.375). The gains are on
014–017 (missing import/export in src, new function, new method), where a
retry has to start again from the original text. Every one of the 27 restores
in S6 succeeded, against 0 of 28 in S3. On the July 12 the template stays at
7.5. It misses 004, 008, 009 and 011 in both repetitions, and of the newer
fixtures it misses 013. That is the template vocabulary's locate layer, not the
restore.

## Reproduce

```bash
export CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1 CL_HARNESS_LLM_API_KEY=dummy \
       CL_HARNESS_LLM_MODEL=/models/Qwen3.8-27B-NVFP4
tools/bench/sweep.sh --exp p1-s3-guided --dial guided --n 4 \
  --harness d17967b --cl-mcp e22cf9e --cl-spec 358141c
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/p1-s3-guided \
  --compare ~/.local/share/cl-harness/bench/p1-s2-guided
```

## S4: the reload loop and the body-only replace

S4 = d17697c = S3 + N-1 + H-load:

- **N-1** (eba5eb1, a8aaf43): a body-only `lisp-edit-form` replace is refused and
  recorded as a failed patch.
- **H-load** (d17697c): the load line names its seq, says "after the latest
  patch", and gives the next step (run-tests).

Guided, blind, n=4, with the same runner (`b775e6fc01`) and pins as S3:

| | r1 | r2 | r3 | r4 | mean (sd) |
|---|---|---|---|---|---|
| S3 | 7 | 9 | 8 | 7 | 7.75 (0.96) |
| **S4** | 11 | 12 | 11 | 10 | **11.00 (0.82)** |

Per fixture, S4 vs S3: 7 improved, 0 worsened, 5 unchanged (sign test p = 0.016).
The improved fixtures were 002, 003, 004, 005, 007, 008 and 011 (for example, 011
went from 1/4 to 4/4). Cost was the same: 35 s and 11.1 LLM calls per run. I3
had 0 violations in 48 runs. N-1 refused one write.

Blind guided is now at the level of the dials that are told where the bug is
(scripted+hint 10.5) and of legacy (12).

| non-DONE reason | S3 | S4 |
|---|---|---|
| identical actions: `load-system` | 6 | 0 |
| identical actions: `fs-read-file` | 7 | 4 |
| identical actions: `lisp-read-file` | 1 | 0 |
| consecutive failed patches | 2 | 0 |
| stalled verify cycles | 1 | 0 |

The four parks left are all re-read loops on 008 (r4) and 009 (r1, r3, r4). In
both fixtures the file is about 550 bytes and the buggy form starts after char
480. In 009 the agent wrote that "the truncated view showed the bug" but it
needed the exact text for `old_text`. This is the excerpt bound that S5 removes.

## S5: whole-file source facts

S5 = a49dd79 = S4 plus a source fact that keeps up to 8000 chars of a read. Of the
commits in between, this is the only one that affects guided on these
fixtures. Same runner, n=4:

| | r1 | r2 | r3 | r4 | mean (sd) |
|---|---|---|---|---|---|
| S4 | 11 | 12 | 11 | 10 | 11.00 (0.82) |
| S5 | 11 | 10 | 11 | 11 | 10.75 (0.50) |

Per fixture, S5 vs S4: 2 improved, 2 worsened, 8 unchanged (p = 1.000). The
target failure is gone: no run was parked on a re-read loop (S4 had 4), and
008 and 009 went to 4/4. The two that worsened moved by layer, not by this
change:

- **003-missing-import (4/4 → 0/4).** The test file (365 bytes) fits the old
  480-char excerpt, so its view did not change. The fixture needs three edits:
  the `:import-from` typo and both call sites in the deftest body
  (`(add-tow 5)`, `(add-tow 0)`). The S5 runs ended as follows:
  - r1: fixed only the import;
  - r3: fixed the import and one call;
  - r2, r4: never built valid `lisp-patch-form` arguments (form_type and
    form_name missing; `patches` passed together with the other fields).

  All four parked with the suite still red. S4 r1 fixed all three. This fixture
  moves a lot from set to set (2/4, 4/4, 0/4 in S3, S4, S5). Its misses are
  tool-call construction and fixing only some of the sites, which is the next
  layer.
- 001-wrong-operator went from 4/4 to 3/4; one run hit stalled verify cycles.

Across the two sets with the reload fix (S4 + S5, n=8), blind guided averages
**10.9/12**, against 7.75 before it. The non-DONE runs left are spread over
tool-call construction (patch arguments), multi-site fixes, and verify loops.
None of the three loop types found in S3 recurs.
