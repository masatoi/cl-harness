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

## P3 — defpackage-clause (2026-07-18)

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
