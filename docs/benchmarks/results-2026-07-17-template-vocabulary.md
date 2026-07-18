# Template vocabulary (P1-P5) — validation log

Live-LLM validation runs for the template-fix vocabulary expansion
(plan: `docs/superpowers/plans/2026-07-17-template-fix-vocabulary.md`,
spec: `docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md`).
This log accumulates per-phase results as each template kind lands.

## Setup

- **Model / endpoint**: `nvidia/Qwen3.6-35B-A3B-NVFP4` on vLLM at
  `http://192.168.0.17:8000/v1` (thinking disabled via `chat_template_kwargs`,
  `max-tokens` 2048).
- **Runner**: `tools/run-template-bench.lisp` — one mission per invocation.
  Fixture copied to a scratch sandbox; `MCP_PROJECT_ROOT` points at the
  sandbox; targets **injected** via `CLH_TARGETS_JSON` (discovery skipped,
  baseline cross-check filter skipped for explicit targets).
- **Protocol**: strictly sequential runs (one harness process at a time);
  attempt cap `k = 3` per target; governor `max-actions` 300 (patch/verify
  stall limits disabled); done-detection is positive evidence only, followed
  by the clean-image gate (`pool-kill-worker` → fresh `load-system` →
  `run-tests`).
- **LLM call counting**: the event log has no explicit LLM-call event; calls
  are counted from generation windows — the gap between the pre-generation
  observation and the emitted edit decision. One window ≈ 350-380 ms on this
  endpoint; a retry would open a second window and carry feedback text.

## Results

| Phase | Fixture | Kind | Status | Reason | Elapsed (event span) | LLM calls | Event log |
|-------|---------|------|--------|--------|----------------------|-----------|-----------|
| P1 | 000-smoke | body | DONE | clean verification green | 4.8 s | 1 | `/tmp/tmplbench-3993280998.jsonl` (run of commit fdb62a6) |
| P2 | 012-rename-function | head | DONE | clean verification green | 4.6 s | 1 | `/tmp/tmplbench-3993284472.jsonl` |
| P2 | 013-method-specializer | head | DONE | clean verification green | 4.6 s | 1 | `/tmp/tmplbench-3993284586.jsonl` |
| P3 | 014-missing-import-src | defpackage-clause | DONE | clean verification green | 4.8 s | 1 | `/tmp/tmplbench-3993285897.jsonl` |
| P3 | 015-missing-export | defpackage-clause | DONE | clean verification green | 4.8 s | 1 | `/tmp/tmplbench-3993285962.jsonl` |

The three P1/P2 runs: first-sample accept (single generation window:
342 ms for 000, 365 ms for 012, 376 ms for 013), exit 0, clean-image
oracle `"1 tests passed (clean image)"`.

### P2 012 — verbatim-body-preservation proof

Sandbox diff against the pristine fixture (`diff -u fixture/src/main.lisp
sandbox/src/main.lisp`):

```diff
-(defun farewel (name)
+
+(defun farewell (name)
   "Return a farewell message for NAME."
   (format nil "Bye ~A" name))
```

Only the header line changed (`farewel` → `farewell`); the docstring and
body are byte-identical. This is the head template's contract: the LLM
emits only a corrected header, and the harness re-slices the original
definition and re-attaches the stored body verbatim. (The extra blank
line before the form is inserted by `lisp-edit-form`'s `replace`
operation, not by the template.)

### P2 013 — defgeneric-untouched proof

```diff
-(defmethod speak ((animal cat))
+
+(defmethod speak ((animal dog))
   "Woof")
```

Only the `defmethod` specializer changed (`cat` → `dog`). The
`defgeneric speak` (with its `:documentation` option), both `defclass`
forms, and the method body `"Woof"` are untouched — this exact
defgeneric-plus-defmethod layout was previously a fixed corruption path,
so the final file was scrutinized in full. The recomposed edit the
harness emitted was
`(defmethod speak ((animal dog))\n  "Woof")` against
`form_name "speak ((animal cat))"` — the harness, not the LLM, built the
whole `lisp-edit-form` call.

## Notes

- **012/013 are in-model mirrors of 002/004.** Fixtures
  `benchmarks/012-rename-function` and `benchmarks/013-method-specializer`
  were written deliberately as minimal in-model reproductions of the
  out-of-model failure cases 002 (rename) and 004 (specializer) that
  motivated the head template. Bench aggregates should count them as
  **category completion** for those existing categories, not as new
  categories.
- The head template's whole-file risk profile is the interesting part of
  P2: both runs prove the surgery touches exactly one header while the
  body survives verbatim, which is what the out-of-model 002/004 failures
  kept corrupting.

## P3 — defpackage-clause (2026-07-17)

Runs of commit `4e9c22a` (`feat(agent): defpackage-clause template`).
Both fixtures DONE on the first sample: one generation window each
(014: 378 ms, seq 10 → 11; 015: 388 ms, seq 10 → 11), so 1 LLM call
per run; elapsed 4.79 s each (event-log span, seq 1 → 28; both logs
have the identical 28-event shape: baseline load → baseline tests →
snapshot → patch → reload → verify → clean gate).

### P3 014 — load-error-baseline path, end-to-end

014 is the first fixture whose BASELINE IS A LOAD ERROR, and this run
exercised that FSM property end-to-end: the baseline `load-system`
errored (`no symbol named "ADD-1" in "MISSING-IMPORT-SRC/SRC/UTIL"`,
seq 4) and the baseline `run-tests` reported `LOAD FAILED` (seq 7) —
the FSM recorded both and proceeded to the snapshot/generation states
instead of stopping, exactly as the plan requires. Done-evidence after
the clause fix is suite green (`Passed: 1, Failed: 0`) plus the
clean-image oracle `"1 tests passed (clean image)"`.

Sandbox diff against the pristine fixture:

```diff
-  (:import-from #:missing-import-src/src/util
-                #:add-1)
+  (:import-from #:missing-import-src/src/util #:add-one)
```

Only the `:import-from` clause changed — the misspelled two-line
clause slice was the `lisp-patch-form` `old_text` (located by
`locate-clause` inside the defpackage span) and the LLM's corrected
clause (reflowed to one line by the model, which is fine — the patch
is clause-scoped) the `new_text`. The `;; BUG:` comment above the
clause, the `(:nicknames ...)`/`(:use ...)`/`(:export ...)` clauses,
and everything below the defpackage are byte-identical.

### P3 015 — missing :export proof

015 loads clean at baseline; the baseline suite is red because the
test asserts `SCALE`'s visibility is `:external` (got `:INTERNAL`).

```diff
-  (:export #:main-entry))
+  (:export #:main-entry #:scale))
```

Only the `:export` clause changed: `old_text` `(:export #:main-entry)`
→ `new_text` `(:export #:main-entry #:scale)`. Comments and all other
clauses untouched; verify green and the clean-image oracle passed.

### P3 notes

- The harness, not the LLM, builds the whole `lisp-patch-form` call
  (`file_path` / `form_type "defpackage"` / `form_name` = package name /
  `old_text` = located clause slice / `new_text` = validated candidate);
  the LLM's entire output surface is one clause s-expression.
- `find-named-span` now matches a `defpackage` span when the target's
  form-type names it explicitly (the form-type is the safety filter),
  which is what feeds the defpackage text into the clause prompt via
  the kind-agnostic pre-generation snapshot (`%fill-original-form-text`).
- Clause keys arrive from `CLH_TARGETS_JSON` as strings
  (`"import-from"` / `"export"`); the template normalizes them by
  lookup against `+clause-keywords+` — no runtime interning.

## P4 — blind template dial, first integrated measurement (n=4)

First blind (no injected targets) run of the full template dial:
`CLH_DISPATCH=1`, source discovery only, the diagnosis dispatcher
picking kind + target from the goal, failing-test evidence, and quoted
source. All 16 fixtures (000-015), 4 sequential runs (`run1`..`run4`),
sweep script and per-run TSVs archived under the session scratchpad
(`sweep-template.sh`, `results-template-run{1..4}.tsv`,
`template-run{1..4}-logs/`).

### Two harness bugs found and fixed mid-campaign

The first sweep attempt (run1, before either fix) surfaced a
correctness bug in the FSM's positive-evidence check, not a dispatcher
accuracy problem: `default-symbol-resolved-p` (the shared "target's
symbol absent from `failed_tests` ⇒ resolved" heuristic) can misread a
**whole-system compile failure** as resolved, because a `SYSTEM-LOAD`
sentinel failure never happens to mention any particular target's
symbol. Two distinct code paths hit this:

1. `%verify`'s own `load-system` reload of the just-edited **source**
   system reported the failure via a normal (non-`isError`) response
   with its own `"status":"error"` field — a shape `%verify` never
   checked (it only inspected `kernel-last-action-error`). Fixed in
   `6fceaf8` (`%load-status-error-message`); reproduced on
   005-defclass-slot / 006-format-arity.
2. Even with (1) fixed, `%check`'s own `run-tests` call can independently
   report a `SYSTEM-LOAD` sentinel when the **test** system (not the
   just-edited source system) fails to compile — a path `%verify`'s
   load-system-scoped check cannot see. Fixed in `e2c8949`
   (`default-symbol-resolved-p` now treats any `SYSTEM-LOAD` entry as
   never-resolved regardless of symbol match); reproduced on
   008-macro-expansion.

Both fixes are covered by new Rove regression tests
(`template-status-error-load-not-treated-as-resolved`,
`resolved-p-treats-system-load-sentinel-as-never-resolved`) and the
sweep was re-run from scratch after each fix landed — the numbers
below are from the run under both fixes.

### Results (DONE / 4)

| Fixture | run1 | run2 | run3 | run4 | DONE/4 | Note |
|---|---|---|---|---|---|---|
| 000-smoke | DONE | DONE | DONE | DONE | 4/4 | stable |
| 001-wrong-operator | DONE | DONE | DONE | FAILED | 3/4 | one model miss (MAX-OF) |
| 002-typo-defun | FAILED | DONE | FAILED | DONE | 2/4 | dispatcher sometimes calls this :body (K exhausted, zero tool calls) instead of :head |
| 003-missing-import | FAILED | FAILED | FAILED | FAILED | 0/4 | **expected** — test-scaffold fixture; `:allow-test-targets` plumbing not implemented (spec §7.3) |
| 004-defmethod-specializer | FAILED | FAILED | FAILED | FAILED | 0/4 | dispatcher consistently diagnoses :body for a wrong-specializer bug; excluded from body-zero-regression criterion by design |
| 005-defclass-slot | DONE | DONE | FAILED | DONE | 3/4 | recovered by bugfix (1); one genuine retry-exhaustion miss remains |
| 006-format-arity | FAILED | FAILED | DONE | FAILED | 1/4 | heuristic fragility (B2 below): `format t`-vs-`format nil` edit is wrong, but the failure text (`(SEARCH "Bob" S)`) never says DESCRIBE-PAIR |
| 007-error-signal | DONE | DONE | DONE | DONE | 4/4 | stable |
| 008-macro-expansion | FAILED | DONE | DONE | DONE | 3/4 | recovered by bugfix (2); one genuine retry-exhaustion miss remains |
| 009-handler-case-typo | FAILED | FAILED | FAILED | FAILED | 0/4 | genuine model-capability miss — consistently parks a named target (SAFE-OP) after K=3 real retries |
| 010-unbound-symbol | DONE | FAILED | FAILED | DONE | 2/4 | heuristic fragility (B3 below): dispatcher's `symbol` is the unbound variable (SIZE) instead of the operator (SUM-COUNTS) |
| 011-let-vs-let-star | FAILED | FAILED | FAILED | FAILED | 0/4 | heuristic fragility (B3): dispatcher's `symbol` is "LET" (from the issue prose) instead of the operator (COMPUTE-RESULT) |
| 012-rename-function | FAILED | FAILED | FAILED | DONE | 1/4 | genuine retry-exhaustion miss (FAREWELL); contrast with the 4/4 injected-target smoke run in P2 — blind dispatch adds diagnosis-accuracy variance on top |
| 013-method-specializer | FAILED | FAILED | FAILED | FAILED | 0/4 | **expected** — dial-order: the degenerate `cat` method body is claimed by stub discovery as a :body target before the dispatcher ever runs (spec §7.3) |
| 014-missing-import-src | DONE | DONE | DONE | FAILED | 3/4 | one genuine retry-exhaustion miss (ADD-ONE) |
| 015-missing-export | DONE | DONE | DONE | DONE | 4/4 | stable |

Per-run totals: run1 7/16, run2 8/16, run3 7/16, run4 8/16.

Aggregates against spec §7.3's judgment axes:

- **old12 (000-011), 003 included in the denominator**: 22/48 → **5.50/12** average.
- **body domain (000/001/002/005-011), the zero-regression axis**: 22/40 → **5.50/10** average.
- **new fixtures (012-015)**: 8/16 → **2.00/4** average.

Comparison against prior dials (all n=4 except legacy/scripted+hint,
which are single 12-fixture passes; see
`next-fix-bench-scripted-qwen-baseline` memory):

| Dial | old12 score |
|---|---|
| legacy | 11-12/12 |
| scripted + hint | 11/12 |
| guided (blind, post exploration-layer fix) | 7.75/12 (n=4, stdev 0.96) |
| **template, blind dispatch (this run)** | **5.50/12 (n=4)** |

The blind template dial does **not** meet spec §7.3's threshold
(old12 avg ≥10/12, zero body-domain regression) and currently scores
below the guided dial's blind baseline. Both harness bugs found this
session are fixed and covered by regression tests, but the residual
gap is dominated by a third, **unfixed** issue below.

### B — unfixed structural limitation: symbol-substring resolved-p is fragile

`default-symbol-resolved-p`'s design (`template-protocol.lisp`) treats
"the target's symbol string is absent from `failed_tests` text" as
positive evidence. Two distinct ways this reads a genuinely-still-wrong
edit as resolved were confirmed by event-log inspection this session:

- **B2 — the failure message just doesn't repeat the operator name.**
  Rove failure text quotes the *assertion form*, not the original call
  site, so a wrapped/aliased call (`(search "Bob" s)` where `s` came
  from `(describe-pair ...)`) never contains "DESCRIBE-PAIR" even
  though the edit is definitely still wrong (006).
- **B3 — the dispatcher's own `symbol` field names the wrong thing.**
  The dispatcher prompt asks for "the operator name the failing tests
  reference," but for bugs described in terms of a CL keyword or an
  unbound variable, the model sometimes names *that* instead of the
  actual test-visible function (011: "LET" instead of
  "COMPUTE-RESULT"; 010: "SIZE" instead of "SUM-COUNTS"). Once the
  `symbol` is wrong, no failure text — right or wrong edit — will ever
  contain it, so resolved-p can never fire correctly for that target.

Both surface identically: the FSM advances past a target that never
actually got fixed, the parked list stays empty, and the run gives up
at the final clean gate with the uninformative "unresolved: suite
still red." This is **not** fixed in this session — it needs a
design decision (e.g. requiring the dispatcher's `symbol` to appear in
the baseline failure text as a validation gate, or replacing the
symbol-substring heuristic with per-target failing-*test-name*
tracking from the baseline snapshot) rather than a narrow patch, and is
left for Task 15 or a dedicated follow-up to scope.

### 003 / 013 — expected non-DONE (design, not regression)

Both fixtures fail 4/4 by design, as anticipated before this sweep ran
(see the resume handoff): 003's fix requires editing a test file, which
dispatch validation rejects by default (`:allow-test-targets` is
unwired); 013's degenerate `cat`-method body is always claimed by stub
discovery as a :body target ahead of the dispatcher, so the dispatcher
is never consulted for it. Neither is attributable to the two bugs
fixed this session or to B2/B3.
