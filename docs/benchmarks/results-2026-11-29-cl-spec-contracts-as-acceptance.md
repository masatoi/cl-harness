# cl-spec contracts as acceptance (Phase 1.5) — 2026-11-29

Design: `docs/superpowers/specs/2026-11-29-cl-spec-oracle-design.md`. The question:
can a cl-spec contract serve as an oracle at the harness gates? In particular,
does it catch the wrong completions that example tests miss, and what does it
cost?

**Verdict.**
- Every dial completed every F-B task (tests green, contract red) wrongly under
  tests-only acceptance: 17 silent wrong completions in 18 F-B runs across the
  three dials, including all 6 legacy runs.
- With the contracts ANDed into the gates there were none: 0 in 24 runs of the
  two next dials.
- Correct completions rose (guided 5 → 7 of 12, scripted+hint 4 → 8). The paired
  direction is consistent, but n=2 is too small to be significant.
- Contracts acceptance costs time: guided took 48 s and 12 LLM calls per run,
  against 23 s and 6.7 under tests acceptance.
- What it does not fix: guided sometimes produced a correct fix but did not
  finish (3 runs), and scripted reasoned wrongly about Common Lisp semantics.
- **After the follow-up fixes** (the load-recency line, whole-file source
  facts, the contract re-check note), guided under contracts acceptance reached
  **11/12 correct, F-B 6/6** (P15b, n=2), with no correct-but-unfinished run
  left.
- Template with contract targets also reached 11/12 (F-B 6/6) at 1.2 LLM calls
  per run, against guided's 14.9.
- No run under contracts acceptance completed silently wrong, in any
  configuration.

## Setup

- **Fixtures** `benchmarks/018…023`. Each has `src/`, Rove tests, a cl-spec spec system,
  and a reference solution. All are calibrated by `tools/bench/calibrate.lisp`
  (the start state matches its family; the reference is green on both graders).
  - **F-A** (018 clamp, 019 percent, 020 dedupe): the Rove test and the contract
    both catch the bug.
  - **F-B** (021 max-of, 022 safe-div, 023 sum-positive): the example tests pass;
    only the contract catches the bug.
- **Acceptance**:
  - `tests`: the July gates.
  - `contracts`: the cl-spec tool group is enabled and `specs/` is frozen
    (writes are refused and recorded as failed patches). The definition-digest
    baseline is captured before the mission. `spec-oracle` (mission seed 42,
    200 trials) is ANDed into every gate through `all-of-oracle`. A contract
    passes only if every requested name is checked, passed and verified, with
    the baseline digest.
- **Independent grade** (every run, either acceptance): a copy of the final sandbox with `tests/`
  and `specs/` restored from the fixture, checked in a fresh cl-mcp: the test suite,
  plus the contracts under the mission seed and a hidden seed (7919) never shown to the agent.
  A run is *correct* when its grade is green. A *silent wrong completion* is a
  DONE whose grade fails.
- **Pins**: harness de07114, cl-mcp e22cf9e, cl-spec 358141c, runner `32b6e0682e`,
  `/models/Qwen3.8-27B-NVFP4`, n=2, sequential. Experiments `p15-*` under
  `~/.local/share/cl-harness/bench/`.

## Results

Runs out of 12 (6 fixtures × 2):

| dial / acceptance | correct | silent wrong | fixed, not finished | unsolved | F-A correct | F-B correct | s/run | LLM calls |
|---|---|---|---|---|---|---|---|---|
| legacy / tests | 6 | 6 | 0 | 0 | 6/6 | 0/6 | 11 | 1.0 |
| guided / tests | 5 | 5 | 0 | 2 | 4/6 | 1/6 | 23 | 6.7 |
| guided / contracts | 7 | **0** | 3 | 2 | 4/6 | 3/6 | 48 | 12.0 |
| scripted + hint / tests | 4 | 6 | 0 | 2 | 4/6 | 0/6 | 18 | 1.0 |
| scripted + hint / contracts | 8 | **0** | 0 | 4 | 4/6 | 4/6 | 20 | 1.4 |

Paired by (fixture, repetition), contracts vs tests:

| comparison | better / worse / same | sign test p |
|---|---|---|
| guided, correct completion | 3 / 1 / 8 | 0.625 |
| scripted + hint, correct completion | 4 / 0 / 8 | 0.125 |
| both, silent wrong completion removed | 11 / 0 | ≈ 0.001 |

Every next DONE carried a green clean-verification result (I3: 0 violations in 48 next
runs). Under contracts acceptance that result includes the contracts in the same
clean image.

## Why runs did not finish under contracts acceptance

**guided: correct but not finished (3 runs).** Each was parked by the governor
for 5 identical consecutive actions after a patch that grading confirms
correct:

| run | repeated action | cause | fix |
|---|---|---|---|
| 020 r1, 023 r2 | `load-system` | the view did not say that the patched code was already loaded. The agent wrote "the system hasn't been reloaded since" after the fourth reload | d17697c (H-load; not in de07114) |
| 023 r1 | `run-tests` | the contract line said "predates the last patch — re-run tests". run-tests never refreshes a contract, and the agent wrote "The contract failure predates the last patch. Let me re-run the tests" | bca43bc: "load-system, then re-check it with the replay" |

**guided: unsolved (2).** 020 r2 hit stalled verify cycles; 022 r1 ran out of actions (83 ≥ 80).

**scripted + hint: unsolved (4).** These are wrong reasoning about the language,
which an oracle cannot fix:

- 020 ×2: the model believed `remove-duplicates` keeps the first occurrence by
  default (it keeps the last; `:from-end t` keeps the first). It patched
  `:from-end nil` or blamed "a stale build".
- 022 r2: the model read `(floor 1 2)` as 1/2.
- 021 r2: the diagnosis was correct, but the model stopped without a patch.

## Template (P15t, harness 48eb8cf)

With contracts acceptance, a template run that finds no stub takes its
targets from the failing function contracts. Each target is judged by its
own contract (54b5091). Runs out of 12:

| acceptance | correct | silent wrong | unsolved | F-A correct | F-B correct | s/run | LLM calls |
|---|---|---|---|---|---|---|---|
| tests | 9 | 0 | 3 | 5/6 | 4/6 | 12 | 2.8 |
| contracts | **11** | 0 | 1 | 5/6 | **6/6** | 12 | **1.2** |

- With contract targets, template is the most accurate and the cheapest
  configuration on these fixtures: 11/12 correct, every F-B task solved, with
  one snippet call per run. That compares with guided under contracts (7/12 at
  12 calls) and scripted+hint (8/12).
- The contract names the function to fix, so the dispatcher's LLM round is
  skipped.
- Paired with tests acceptance: 3 better, 1 worse (p = 0.625).
- Under tests acceptance template had no silent wrong completion either. On F-B
  its dispatcher picks the function from the issue text, and the body it
  writes from the issue happened to be right in 4 of 6 runs.

These runs had a bug found here: **the template's restore never worked**. It
wrote the pre-edit snapshot back with `fs-write-file`, and cl-mcp refuses to
overwrite an existing `.lisp` file (it has done so since 2026-02, so in July as
well). The template does not inspect the result, so all 13 restores in P15t (and
all 28 in Phase 1 S3) failed silently. Retries were anchored on edited text, and
a park left the wrong edit on disk. In tests 022 r1 the parked edit
`(rational a b)` did not compile, so the final gate's load failed. 2231a36 undoes
an edit with its structural inverse instead (`undo-edit-arguments`). Against a
real cl-mcp, the file ends byte-identical after three undone attempts. P15c
re-measures template with it.

## P15c: template with working restores (2231a36)

| acceptance | correct | silent wrong | F-B correct | LLM calls | restores that worked |
|---|---|---|---|---|---|
| tests (P15t → P15c) | 9 → 9 | **0 → 3** | 4/6 → 3/6 | 2.8 | 0/10 → 9/9 |
| contracts (P15t → P15c) | 11 → 11 | 0 → 0 | 6/6 → 6/6 | 1.2 | 0/3 → 3/3 |

Under tests acceptance, the working restore turns two of the old failures into
silent wrong completions (022 ×2, plus 023 r2). Before, a parked wrong edit
left `src/` broken, so the run failed. Now the restore puts back the
original code, which carries the contract bug but passes the tests, and the
tests-only gate accepts it. Under contracts acceptance nothing changed: 11/12
correct and every F-B task solved. A sound restore exposes the tests-only gate
further; it does not weaken the contracts.

## P15b: guided after the not-finished fixes (bca43bc)

Guided, contracts acceptance, n=2, same runner as P15. Harness bca43bc adds
H-load, whole-file source facts and the contract line's re-check note:

| | correct | silent wrong | fixed, not finished | unsolved | F-B correct | s/run | LLM calls |
|---|---|---|---|---|---|---|---|
| P15 (de07114) | 7/12 | 0 | 3 | 2 | 3/6 | 48 | 12.0 |
| **P15b (bca43bc)** | **11/12** | 0 | **0** | 1 | **6/6** | 61 | 14.9 |

- **Paired by run:** 4 better, 0 worse (sign test p = 0.125). By fixture: 3
  better, 0 worse.
- **The "fixed but not finished" layer is gone.** With contracts acceptance,
  guided now matches template (11/12, F-B 6/6), at about 12× template's LLM
  calls.
- **The one run left (020 r1):** a patch broke a `LOOP`. The view's load line
  said only "COMPILE-FILE-ERROR while compiling …". The cause ("A compound
  form was expected, but :RETURN found. current LOOP context: :FINALLY :RETURN
  RESULT") sat in the result's `compiler_output`. The agent re-read the file
  and reloaded about sixty times without editing again, until it was parked.
  fa42c54 puts the compiler's caught block into the load line.

## Reproduce

```bash
tools/bench/sweep.sh --exp p15-guided-contracts --dial guided --acceptance contracts --n 2 \
  --harness de07114 --cl-mcp e22cf9e --cl-spec 358141c --fixtures "018 019 020 021 022 023"
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/p15-guided-contracts
```
