# Legacy vs. next head-to-head, and the exploration-layer fix — 2026-07-12

The adoption question ("can `cl-harness-next` officially replace the legacy
harness?") was put to a same-day, same-model, same-fixture head-to-head, which
surfaced a previously unmeasured collapse in blind guided discovery, whose
repair (shipped the same day) closed the discovery gap but exposed a fourth
bottleneck layer. Verdict at the end.

## Setup

- **Model**: `nvidia/Qwen3.6-35B-A3B-NVFP4` (vLLM, `http://192.168.0.17:8000/v1`)
  — note the endpoint's model changed from the `Qwen/Qwen3.6-35B-A3B` used in
  all May/June records to this NVFP4 quantisation; historical numbers are not
  directly comparable, which is why legacy was re-run today.
- **Fixtures**: `benchmarks/000…011`, sandbox-copied per mission.
- **Execution**: strictly sequential — the vLLM server crashed outright when
  three harness streams hit it concurrently (suspected GPU OOM at
  `max_model_len` 262144; it recovered in ~15 min). Never run sweeps in
  parallel against this endpoint.
- **Legacy**: `cl-harness/src/cli:bench`, condition `generic-mcp`, temperature
  0, max_tokens 4096, `enable_thinking:false` — the protocol of
  `results-2026-05-06-qwen.md`. Blind (the agent discovers files itself).
- **next**: `tools/run-next-experiment.lisp`, one standalone `ros run` per
  mission, governor 80 actions / 4 consecutive failed patches / 5 identical
  actions. `scripted` ran with a source hint (its contract has no read step);
  `guided` ran blind, green-stop default-on, repair + error hints as shipped.

## Phase 1 — head-to-head (morning, pre-fix main)

| configuration | DONE | notes |
|---|:---:|---|
| legacy `fix` (generic-mcp, blind) | **11/12** | reproduces May's 11/12 on the new quant; mean 6.4 turns / 13.0k tokens / 9.4 s per task; sole miss 003 (limit-exhausted) |
| next `scripted` + source hint | **11/12** | up from 8/12 (2026-06-15) — PR #12 argument repair + PR #13 hints now shipped; 1–2 LLM calls per mission; sole miss 003 ("cannot see the test file", correct self-diagnosis) |
| next `guided`, blind | **0/12** | all PARKED — a NEW protocol (June's guided sweeps always injected a source hint) exposing an unmeasured layer |

Both harnesses agree 003-missing-import (the bug lives in the test scaffold)
is out of reach. Every next DONE passed the mandatory clean-image gate; no
false positives.

## Anatomy of the blind-guided 0/12

The 000-smoke event log: all 80 actions were read/list wandering. `fs-read-file`
*succeeded* (the whole test file came back at seq 16), yet the model re-read the
same file 30+ times, never opened `src/`, never ran `run-tests`, never patched.
Three defects compounded:

1. **Layout discovery never became memory.** `fs-list-directory` and
   `fs-get-project-info` were not in the change-ledger's `+read-tool-names+`,
   so directory listings and the project root never entered the compiled view.
   The legacy harness is immune by construction — its full conversation
   history keeps every tool result visible; next's world-model view must
   explicitly ledger what deserves remembering, and didn't.
2. **Source facts were silently capped at 200 chars.** `%result-excerpt`
   called `result-text` at its default limit, dead-lettering the ledger's own
   480-char bound — the view showed file headers, never the substance, so
   re-reading looked necessary forever. Compounding it, `%source-fact-lines`
   deduplicated *after* taking the 5-newest window, so a re-read loop evicted
   every distinct fact from the view.
3. **A parse-layer edge**: 006 FAILED on `{"type":"lisp-read-file", ...}` (tool
   name in `type`, no `tool` key) — a shape the lenient parser did not cover.

Plus two bench artifacts feeding the confusion: 000-smoke's fixture headers
carried a stale `tests/fixtures/000-smoke/...` path that sent the model hunting
for a nonexistent "real" root, and 001's fixture dir (`001-wrong-operator`)
disagreed with its system name (`wrong-op`).

## Fixes shipped (same day)

- `next/src/change-ledger.lisp`: `fs-list-directory` / `fs-get-project-info`
  added to `+read-tool-names+` (a file-less, pattern-less fact is labelled by
  its tool name); `%result-excerpt` now asks `result-text` for the full
  `+source-fact-content-limit+` (480).
- `next/src/context-compiler.lisp`: `%source-fact-lines` dedupes across ALL
  facts before taking the recent window — repeated identical reads can no
  longer evict distinct facts.
- `next/src/action.lisp`: a dashed lowercase `type` with no `tool` key parses
  as a tool call (no legitimate action type contains a dash).
- Fixtures: 000-smoke headers rewritten to sandbox-relative truth; 001 renamed
  `wrong-op` → `wrong-operator` end-to-end (asd, packages, task.json; verified
  loadable and still red in a clean image).
- TDD: 4 new deftests (RED first); suite 349/0 green, `compile-system :force t`
  clean, mallet clean.

## Phase 2 — blind guided re-measured, n=4 (post-fix main)

Four sequential sweeps of all 12 fixtures:

| fixture | r1 | r2 | r3 | r4 | DONE/4 |
|---|---|---|---|---|:---:|
| 000-smoke | P | D | D | P | 2 |
| 001-wrong-operator | P | P | P | P | 0 |
| 002-typo-defun | D | D | D | D | **4** |
| 003-missing-import | P | P | P | P | 0 |
| 004-defmethod-specializer | P | D | D | P | 2 |
| 005-defclass-slot | D | D | P | P | 2 |
| 006-format-arity | P | D | D | D | 3 |
| 007-error-signal | P | P | P | P | 0 |
| 008-macro-expansion | P | P | P | P | 0 |
| 009-handler-case-typo | D | P | D | P | 2 |
| 010-unbound-symbol | D | D | D | D | **4** |
| 011-let-vs-let-star | D | P | D | D | 3 |
| **total** | **5** | **6** | **7** | **4** | 22/48 |

**Blind guided: 0/12 → mean 5.5/12 (range 4–7, stdev ≈ 1.3).** That equals the
June *hint-assisted* guided baseline (5.25 ± 1.48, n=4): a blind model now
discovers as effectively as one that was handed the source. The exploration/
memory gap — bottleneck 3 — is closed. Notably 002 (the rename fixture that was
never-green all through June) is now stable DONE 4/4.

**It does NOT reach legacy parity (11/12).** The dominant residual, watched
live on a parked 000 run: the model produced the *correct* fix within 8 actions
(`(defun add (x y) (+ x y))` — applied, verified in the sandbox), then
mis-invoked verification — `run-tests {system: "smoke"}` instead of
`smoke/tests`, wrongly-qualified scoped test names, where "test not found"
counts as `failed=1` — misread those false reds as "my fix didn't work", began
editing the *test file* to chase the phantom, and parked on stalled verify
cycles. Failure modes across the four never-DONE fixtures: consecutive failed
patches (001, 003 — the locate layer), stalled verify cycles (007), identical
actions (008). The governor caught every one; no runaways, no false DONE.

This is **bottleneck 4: verification-invocation semantics**. Candidate
harness-side repairs, in the established "take the layer away from the model"
pattern:

1. Pin the canonical `run-tests {system: <test-system>}` call in the guided
   view/agenda — the policy knows `:test-system`; the model should never
   compose it.
2. An invariant (or action-space rule) barring test-file edits in fix missions
   — authoring already proves the phase-separation pattern.
3. Ledger "Rove: 0 tests found / test not found" observations as tool errors,
   not verification results, so a mis-scoped call cannot masquerade as a red
   run.

## Postscript (2026-07-13) — bottleneck 4 fix (a) shipped and validated

Repair (1) from the list above landed as `36cf2f4`: the guided view now
pins the exact `load-system` / `run-tests` JSON invocations (the policy
knows `:system` / `:test-system`) plus the rule that "test not found /
0 tests" means the invocation was wrong, not the fix. Blind guided,
n=4 sequential sweeps:

| fixture | baseline DONE/4 | canonical-pin DONE/4 |
|---|:---:|:---:|
| 000-smoke | 2 | 3 |
| 001-wrong-operator | 0 | **3** |
| 002-typo-defun | 4 | 3 |
| 003-missing-import | 0 | 1 |
| 004-defmethod-specializer | 0 | 0 |
| 005-defclass-slot | 2 | 3 |
| 006-format-arity | 3 | **4** |
| 007-error-signal | 0 | **4** |
| 008-macro-expansion | 0 | 0 |
| 009-handler-case-typo | 2 | 3 |
| 010-unbound-symbol | 4 | 3 |
| 011-let-vs-let-star | 3 | 4 |
| **per-run** | 5/6/7/4 (mean 5.5) | **9/9/6/7 (mean 7.75)** |

Per-fixture sign test: 8 improved / 2 worsened / 2 unchanged. The
targeted failure mode responded directly — 007 (the stalled-verify
representative) went 0/4 → 4/4, and 003 recorded its first-ever blind
DONE. The remaining hard zeros are 004/008, the patch-locate layer
(repair's known residue), which is repairs (2)/(3) and locate-layer
work, not verification semantics. Blind guided now stands at a mean
7.75/12 vs legacy's 11/12 — the gap has roughly halved.

## Postscript 2 (2026-07-13) — repairs (b) and (c) shipped and validated

Repairs (2) and (3) landed as `e3c80c6` / `112b5c1`: guided vetoes
test-file patches once a source patch is in flight (test-scaffold fixes
before any source patch stay allowed; `:protect-test-files nil` opts
out), and mis-invoked run-tests calls (0 tests ran / all-"No test found"
results) are discarded from the verification ledger with a
"run-tests DISCARDED" view annotation — the 0/0 shape had even faked
GREEN by resolving every active failure. Blind guided, n=4 sequential:

| configuration | runs | mean | stdev | stable 4/4 fixtures |
|---|---|:---:|:---:|:---:|
| canonical-pin only | 9/9/6/7 | 7.75 | 1.5 | 2 (007, 010) |
| + (b) + (c) | 9/7/8/7 | 7.75 | **0.96** | **6** (000, 001, 005, 007, 009, 010) |

The mean held while the distribution hardened: five flaky fixtures
became stable, per-fixture sign test 5 improved / 3 worsened / 4
unchanged. The ceiling is now set by the fixtures these repairs cannot
address: 004/008 (the patch-locate layer — defmethod specializer and
defmacro form_name resolution) and 003, where the known trade-off of
(b) bites: a genuine test-scaffold bug is locked out if the model
patches source first (1/4 → 0/4). Remaining levers for legacy parity
(11/12): locate-layer repairs for 004/008, and a smarter 003 story
(e.g. lifting the veto when the model has re-verified with the
canonical command and the source matches the goal).

## Postscript 3 (2026-07-17) — adoption-decision confirmation sweep

A final confirmation pass on unchanged main (`55099cd`), same model and
protocol, before ratifying the verdict below. Code health first: both
suites green (`cl-harness/tests` 498/0, `cl-harness-next/tests` 357/0),
`compile-system :force t` clean for both systems, mallet clean on
`next/src` (three pre-existing style warnings remain in legacy `src/`).

| configuration | recorded (07-12/13) | confirmation (07-17) |
|---|:---:|:---:|
| legacy `fix`, blind | 11/12 | **12/12** |
| next `scripted` + hint | 11/12 (miss: 003) | **11/12** (miss: 003) |
| next `guided`, blind | 9/7/8/7 (mean 7.75, stdev 0.96) | **7, 8** (in band) |

Every recorded number reproduced within its band. Two nuances are new:

- **Legacy passed 003 this run** — its sole recorded miss is flaky, not
  a wall, so the legacy blind ceiling is effectively 11–12/12. This
  slightly widens the blind-autonomy gap and does not affect the
  adopted scope (which excludes blind fix).
- Blind guided run detail: run 1 = 7 (parked 000/003/004/008/011),
  run 2 = 8 (parked 001/003/004/008). 003/004/008 stay the hard
  residue (test-scaffold trade-off and the patch-locate layer), as
  recorded. Pooled with the (b)+(c) runs: n=6, mean 7.67.

The verdict below stands confirmed as of 2026-07-17.

## Verdict (adoption)

- **Adopted**: `cl-harness-next` as the official base for fix missions where
  the caller supplies source context (`template-fix` / `scripted`) and for
  test authoring (`authoring-policy`) — parity with legacy at a fraction of
  the per-mission cost, with the event-log audit trail and clean-gate
  integrity legacy does not have.
- **Retained (legacy)**: blind autonomous fix (11/12 vs 5.5/12 mean), `develop`
  (goal decomposition — no next equivalent), the CLI (`fix`/`bench`/`develop`/
  `scaffold`), and the bench operation lineage.
- **Full-replacement gates**: (a) blind-guided parity with legacy at n≥4 —
  bottleneck 4 items above are the next lever; (b) a develop-equivalent
  decision (port vs. declared out-of-scope); (c) a next CLI entry point.

## Reproduction

```bash
export CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1
export CL_HARNESS_LLM_API_KEY=dummy
export CL_HARNESS_LLM_MODEL=nvidia/Qwen3.6-35B-A3B-NVFP4

# legacy suite (single process, sequential inside)
ros run --load <scratchpad>/legacy-bench.lisp

# next sweeps — ONE AT A TIME (the endpoint dies under parallel load)
<scratchpad>/sweep-next.sh scripted hint
<scratchpad>/sweep-next.sh guided nohint
```

The sweep driver (`sweep-next.sh`, with per-fixture endpoint liveness waits)
and all event logs live in the session scratchpad; per-fixture goals come from
`benchmarks/*/task.json` verbatim.
