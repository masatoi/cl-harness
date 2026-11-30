# cl-harness

A runtime-native coding agent harness for Common Lisp. Pairs an LLM
(any OpenAI-compatible Chat Completions endpoint) with
[cl-mcp](https://github.com/g000001/cl-mcp) so the agent can treat the
live SBCL image — REPL, ASDF, packages, CLOS, conditions/restarts — as
a first-class observation surface, not just a file-and-log surface.

`cl-harness` is the upper layer (agent loop, tool policy, workflow,
verification, benchmark runner, transcript logging). `cl-mcp` is the
lower layer that exposes the Lisp runtime as MCP tools.

## Status

Public CLI surface (`fix` / `bench` / `develop` / `scaffold`) is
stable. Versioned changes live in `docs/release-notes/`; per-run
benchmark effect measurements live in `docs/benchmarks/`.

### src/agent/ + next/ — autonomous-harness redesign

For a zero-to-running, end-to-end walkthrough of driving an autonomous
fix mission against your own project, see
[`next/README.md`](next/README.md).

The redesign's **adopted agent core graduated to the mainline system**
(2026-07-17): sources under `src/agent/`, packages
`cl-harness/src/agent/<name>`, facade `cl-harness/src/agent/main`
(nickname `cl-harness-agent`) — kernel, world model, ledgers, oracles,
governor, model/MCP glue, and the scripted / template / authoring
policies. `cl-harness-next` (sources under `next/`) now holds only the
not-yet-adopted remainder — the guided/adaptive dials, policy packs,
bench, and the L5 miner/variant/improver loop — and re-exports the
core facade, so existing `cl-harness-next` callers work unchanged.

The redesign follows
`docs/superpowers/specs/2026-06-11-autonomous-harness-redesign-design.md`.
SP1 ships the L0 event log (JSONL event sourcing) and policy pack
(versioned, fingerprinted prompt/config bundles); SP2 adds the L1
environment — cl-mcp wrapped as a policy-restricted observation/action
space (stdio subprocess per run) whose actions and observations are
recorded into the event log; SP3 adds the L2 world model (projections
with staleness and derived clean-verify state) and the token-budgeted
context compiler; SP4 adds the L2 oracles
(verification through the environment, AST invariants, pack-profiled
LLM review with injected judge) and the governor with
condition/restart interventions; SP5a adds LLM connectivity
(OpenAI-compatible provider, action parser, judge bridge); SP5b adds
the L3 kernel (observe→decide→act→record with swappable control
policies) and the scripted fix policy — the first dial level; SP6
completes the dial (guided agenda + self-directed + adaptive demotion
on stalls); SP7 adds the L4 mission layer (queue, suspend/resume from
the log, async human escalation); SP8 closes the loop with L5
self-improvement (transcript mining, one-mutation pack variants,
paired sign-test promotion with an audit trail, human dossiers for
code changes). It does not affect the `cl-harness` CLI.

Post-SP8, the stack was hardened by a day of live-fire runs against a
real cl-mcp subprocess and a real LLM (see
`docs/notes/2026-06-13-live-fire-experiments.md`): the L5 loop
promoted one pack and rejected a plausible-but-regressive one on
real trials; miner v2 grew the diagnose-layer failure vocabulary
(error samples, give-up/park reasons) that improve-once now feeds the
proposer automatically; the verification oracle gained `:clear-fasls`
(with a companion cl-mcp fix — ASDF `:force t` never rebuilt
package-inferred dependency subsystems); parked/aborted runs now log
terminal events; the context view learned to carry observation
content (read excerpts, failure values, tool errors) with staleness
supersession; and the governor detects identical-action repetition —
which the adaptive dial converts into a demotion, turning a guided
agent that can fix but never declares completion into a finished,
clean-verified mission (the first live data point for the
capability-adaptive dial hypothesis).

A follow-on benchmark campaign (see
`docs/notes/2026-06-16-dial-ladder-bottlenecks.md`) measured the dial
ladder against a weak model (Qwen3.6) on a 12-fixture fix suite and
found that success rate *inverts* with agency —
`template-fix` 9/9 (body bugs) > `scripted` 8/12 > `guided` 1/12 —
because the limit is the harness's two layers, not the model's
reasoning: constructing valid tool calls, then recognising completion.
The model emitted correct fixes at every dial; a higher dial just hands
it more tool calls to get wrong, and more chances to overshoot a green
it can't declare done. Repairing both (argument coercion for the first;
a harness "green-stop" for the second) brings `guided` to 8/12 —
parity with `scripted`. The green-stop half shipped: the guided dial
now finishes at the first green via the mandatory clean gate by default
(`:green-stop`, opt-out via `CLH_GREEN_STOP=0`). Two false-failure
harness bugs had to be removed first — schema noise feeding optional-arg
hallucination, and benchmark sandboxes shadowed on ASDF's registry (the
latter fixed in cl-mcp).

#### Adoption status (2026-07-12)

`cl-harness-next` is the **officially adopted base for fix missions
where the caller supplies source context, and for test authoring**
(`template-fix` / `scripted` / `authoring-policy`). A same-day
head-to-head on the 12-fixture suite (nvidia/Qwen3.6-35B-A3B-NVFP4,
sequential) measured legacy `fix` **11/12** (blind) vs next
`scripted`+source-hint **11/12** — parity at 1–2 LLM calls per mission
instead of a mean 6.4 turns, with the event-log audit trail and the
mandatory clean-image gate. Blind autonomous discovery is not yet
parity: `guided` without a hint went 0/12, an exploration/memory-layer
collapse fixed the same day (layout facts + excerpt bounds in the
change ledger, dedupe-before-window in the view, one parser leniency),
lifting it to a mean 5.5/12 over n=4 — equal to the June hint-assisted
baseline — and pinning the canonical load/verify invocations in the
guided view (the verification-invocation residual) lifted it further
to a mean 7.75/12 (n=4); the follow-up test-file invariant and
run-tests invocation-discard hardening held that mean while cutting
run variance (stdev 1.5 → 0.96) and tripling the stable-4/4 fixtures.
Full detail and the remaining full-replacement gates:
`docs/benchmarks/results-2026-07-12-legacy-vs-next-head-to-head.md`
(verdict re-confirmed 2026-07-17 by a reproduction sweep, Postscript 3).
The legacy CLI (`fix`/`bench`/`develop`/`scaffold`) remains the
production entry point for blind fixes, goal-decomposition development
(`develop` has no next equivalent), and shell workflows.

Following the confirmation, the adopted core was moved into the
mainline system (see `src/agent/` above): load `cl-harness` and use
the `cl-harness-agent` facade for the adopted API; loading
`cl-harness-next` is only needed for the experimental dials and the
L5 loop.

#### template-fix vocabulary + diagnosis dispatch (2026-07-18)

`template-fix` was originally body-only (fill one stub method). It now
has four edit-template kinds behind a shared protocol
(`src/agent/template-protocol.lisp`): **body** (replace a definition's
body), **head** (fix a name/lambda-list/specializer while the body is
preserved verbatim), **defpackage-clause** (fix an `:import-from` /
`:export` clause), and **insert-definition** (write a brand-new
definition for a symbol that exists nowhere in source yet, anchored by
the harness after the last existing definition). When stub discovery
finds nothing to fix, an optional **diagnosis dispatcher** (one
structured-JSON LLM round, fail-closed validation, no guessed targets)
picks the template kind + target instead of falling straight to the
final clean gate — wired into `template-fix-policy` via `:dispatch-fn`,
and into the authoring dial's inner fix policy the same way
(`tools/run-tdd-template.lisp`).

Blind (`CLH_DISPATCH=1`, no injected targets) measurement on the
18-fixture template suite (`benchmarks/000-017`, nvidia/Qwen3.6-35B-A3B-NVFP4,
n=4, sequential): the four **injected** phase runs (P1-P3, one LLM call
each) all landed DONE with byte-verified surgical diffs; the **blind**
integrated measurement came in at **5.00/12** on the original 12-fixture
subset — below the guided dial's blind baseline (7.75/12, above) — with
the gap dominated by two structural, unfixed `resolved-p`/dispatcher
limitations, not the template machinery itself: the new
insert-definition-only fixtures (016/017) are stable at 4/4 each, and an
authoring+dispatch end-to-end run (write a failing test → dispatch picks
insert-definition → clean green) completed successfully. Full detail,
per-fixture tables, and the two real harness bugs found and fixed along
the way: `docs/benchmarks/results-2026-07-17-template-vocabulary.md`.

#### cl-mcp compatibility, CI, and cl-spec contracts (2026-11-29)

- **Compat suite** (`tests/compat/`): golden cl-mcp responses per revision
  (`tests/compat/golden/<sha>/`) run through cl-harness's real ledgers,
  oracles and parsers inside `cl-harness/tests`; the same expectations run
  live against a real cl-mcp (`tools/compat/run-live.lisp`). It found and
  pinned six cl-mcp 3.3 drifts (see
  `docs/superpowers/specs/2026-11-29-practical-readiness-roadmap-design.md`
  §1.1), among them `agent_id` on every tool schema, which a weak model
  invented on 39% of its guided calls.
- **CI** (`.github/workflows/`): unit suites, a compile-warning check
  (`tools/ci/compile-check.lisp`), mallet, and the live compat suite against
  cl-mcp main and v3.3.0.
- **Reproducible benchmarks** (`tools/bench/`): sequential sweeps on pinned
  snapshots of cl-harness, cl-mcp and cl-spec, with manifests, an I3 audit of
  every DONE, and independent grading.
- **cl-spec contracts as acceptance oracles**
  (`docs/superpowers/specs/2026-11-29-cl-spec-oracle-design.md`): every next
  dial's gates can require tests AND verified contracts in the same fresh
  image; failing contracts reach the agent's view with their shrunk
  counterexample and replay call; contract files are frozen and a changed
  definition digest fails the gate. Walkthrough: `next/README.md` §8.5.

## Quick start

### Prerequisites

- SBCL with Quicklisp + Roswell (the project is at
  `~/.roswell/local-projects/cl-harness/`)
- `cl-mcp` installed where Roswell can find it (no separate server
  process required — `cl-harness` spawns its own `cl-mcp` subprocess
  via stdio by default; see "MCP transport selection" below)
- An OpenAI-compatible LLM endpoint (Groq, OpenAI, local llama.cpp,
  Ollama, LM Studio — anything that speaks `/v1/chat/completions`)

### Configure

Three environment variables (override per-call with kwargs):

```bash
export CL_HARNESS_LLM_BASE_URL=https://api.groq.com/openai/v1
export CL_HARNESS_LLM_API_KEY=sk-...
export CL_HARNESS_LLM_MODEL=llama-3.3-70b-versatile
# optional MCP overrides — see "MCP transport selection" below:
# export CL_HARNESS_MCP_URL=http://127.0.0.1:3001/mcp
# export CL_HARNESS_MCP_COMMAND="ros run -s cl-mcp -e (cl-mcp:run :transport :stdio)"
```

### MCP transport selection

By default, every `fix` / `bench` / `develop` invocation spawns its
own `cl-mcp` subprocess and talks to it over stdio
(`ros run -s cl-mcp -e "(cl-mcp:run :transport :stdio)"`). The
subprocess is torn down when the run finishes, isolating the harness
from any other `cl-mcp` instance on the host.

Resolution order, highest priority first:

1. `--mcp-url <url>` — talk to that HTTP endpoint
2. `$CL_HARNESS_MCP_URL` — same, from the environment
3. `--mcp-command "<argv>"` — shell-style launch command for stdio
4. `--mcp-stdio` flag — explicitly use the built-in stdio command
5. `$CL_HARNESS_MCP_COMMAND` — same as `--mcp-command`, from env
6. Built-in stdio default

### Build the shell binary (optional)

```bash
sbcl --non-interactive \
  --eval '(asdf:load-asd "/abs/path/to/cl-harness/cl-harness.asd")' \
  --eval '(ql:quickload :cl-harness)' \
  --eval '(asdf:make :cl-harness/binary)'
# produces ./cl-harness in the system source directory (~57 MB)
```

### Scaffold a new project

```bash
cl-harness scaffold --project-root /tmp/demo --system demo
# → demo.asd, src/main.lisp, tests/main-test.lisp, .gitignore
```

Deterministic 4-file skeleton (package-inferred-system + rove test
discovery) ready for `cl-harness develop`. LLM-free. Refuses to write
if some skeleton files already exist; pass `--force` to overwrite
unconditionally.

### Fix one project

```bash
cl-harness fix \
  --project-root /path/to/your/asdf/project \
  --system your-system \
  --test-system your-system/tests \
  --issue "Brief description of the failing test or symptom." \
  --condition generic-mcp
```

Exit code: 0 on `:passed`, 1 on `:give-up` / `:limit-exhausted` /
`:dirty-only`, 2 on uncaught error. `--dry-run` exercises the LLM
without invoking any MCP tool — useful for prompt iteration.

REPL equivalent:

```lisp
(cl-harness:fix
 :project-root "/path/to/your/asdf/project"
 :system "your-system"
 :test-system "your-system/tests"
 :issue "Brief description of the failing test or symptom."
 :condition :generic-mcp)  ; :file-only / :generic-mcp / :runtime-native
```

The agent reads the test, patches the source via cl-mcp's
structure-aware editing tools, auto-reverifies after every patch, and
on `:finish :fixed` does a clean-image reverify (pool-kill-worker +
fresh load) before declaring success.

### Run the benchmark suite

```lisp
(cl-harness:bench
 :suite "/path/to/cl-harness/benchmarks/"
 :conditions '(:file-only :generic-mcp :runtime-native))
```

Each (task × condition) gets its own sandbox tmpdir copy of the
fixture, its own JSONL transcript, and an entry in the aggregated
markdown report.

### Develop a feature from a goal

`fix` and `bench` need a failing test pointed at them; `develop` goes
one level higher. It takes a free-form goal, asks an LLM (the
*planner*) to decompose it into a sequence of focused sub-goals
(each with its own author-generated rove test), then drives each
sub-goal through the fix loop with a replan-on-failure policy.

```bash
cl-harness develop \
  --goal "Add a greet function under package demo that returns Hello, NAME!" \
  --project-root /path/to/your/asdf/project \
  --system demo \
  --test-system demo/tests \
  --test-file /path/to/your/asdf/project/tests/main-test.lisp \
  --mode mixed \
  --max-replans 3 \
  --max-impl-review-revisions 2
```

`develop` assumes the project skeleton is already in place. If you
are starting from an empty directory, run `cl-harness scaffold` first.
`--test-file` is the rove file the planner-authored deftest forms get
appended to; it must already exist with a defpackage that imports
rove and the project's main package.

`--mode` selects the development style:

- `mixed` (default) — let the planner decide per step.
- `top-down` — implement-first; every step's `needs-exploration` is
  forced to `:none`, no explore sub-agent runs.
- `bottom-up` — explore-first; promotes `:none` / nil to
  `:lightweight` so each step gets a quick read-only REPL look
  before implementing.

Terminal status:

- `:passed` — all sub-goals' tests green
- `:limit-exhausted` (`limit-hit :max-replans`) — replan budget spent
- `:stuck` (`limit-hit :no-progress`) — replanner returned the same
  failing test twice in a row

When LLM review is enabled (default for the CLI), `develop` runs an
implementation-review gate after each step's verification passes. On
rejection, the same step is rerun with the review feedback prepended
to the issue string, up to `--max-impl-review-revisions` rounds
(default 2).

Greenfield-shaped starter fixtures live under `develop-benchmarks/`.

### Reasoning models

For OpenAI o1-style or `gpt-oss-*`-family models, two extra knobs
are exposed on both `make-openai-provider` and the CLIs:

- `:reasoning-effort` — `"low"` / `"medium"` / `"high"`, passed as
  the `reasoning_effort` request field.
- `:extra-body` — hash-table / alist of extra top-level fields
  merged into every `/v1/chat/completions` body. Useful for
  endpoint-specific quirks (e.g. Groq's `gpt-oss-20b` needing
  explicit `tool_choice: "none"`).

### Transcript logging

Each run writes a JSONL transcript (default under
`(uiop:temporary-directory)`; override with `--log-path`). Events
include `:verify` (per-test failures), `:tool-result` (summarized
~1500 chars), and **opt-in** `:llm-request` (full chat history;
warning emitted on activation because payload may contain source).

`develop` adds a develop-level JSONL with
`develop-start / plan / step-start / step-end / abstraction-decision /
integration-check / develop-end`; per-step `run-agent` JSONLs are
referenced via `transcript_path`.

Markdown report formatters:

- `cl-harness:format-develop-report-markdown` (v0.4) — adopted /
  rejected / deferred abstractions, exploration notes, per-step
  status, integration-check.
- `cl-harness:format-develop-report-structured` (v0.5, opt-in) —
  ledger-aware report from develop-state's full slot set.

Per-ledger introspection via the develop-result's `develop-state`
(v0.5):

```lisp
(let* ((result (cl-harness:develop ...))
       (state  (cl-harness:develop-result-develop-state result)))
  (cl-harness/src/state:develop-state-source-facts state)
  (cl-harness/src/state:develop-state-patch-records state)
  (cl-harness/src/state:develop-state-failure-ledger state)
  (cl-harness/src/state:develop-state-runtime-vocabulary state)
  (cl-harness/src/state:develop-state-repl-findings state)
  (cl-harness/src/state:develop-state-project-summary state))
```

## Conditions

Conditions (PRD §8.5) gate which cl-mcp tools the LLM can invoke:

- `:file-only` — `fs-{read,write,list-directory}` + `load-system` /
  `run-tests`. Baseline: full-file rewrites only.
- `:generic-mcp` — adds `lisp-{read-file,patch-form,edit-form}` and
  `clgrep-search`. Structure-aware patching.
- `:runtime-native` — adds `repl-eval`, `inspect-object`,
  `code-{find,describe,find-references}`, `pool-kill-worker`. REPL
  probing as part of the diagnose-then-patch flow.

## Development

```lisp
;; from this repo
(ql:quickload :cl-harness/tests)
(asdf:test-system :cl-harness/tests)
;; or via the cl-mcp run-tests tool: system="cl-harness/tests"
```

```bash
mallet src/*.lisp tests/*.lisp        # lint, must be clean before commit
```

`prompts/repl-driven-development.md` and
`prompts/common-lisp-expert.md` are the system prompts this project
is itself developed under (REPL-driven, TDD-first).

## Documentation

- `docs/cl-harness-prd.md` — full product requirements (Japanese).
- `docs/context-management.md` — v0.5 requirements doc.
- `docs/release-notes/` — per-version release notes (v0.4 / v0.5.x).
- `docs/notes/` — design notes (planner-orchestrator, v0.4-harness,
  context-management refactor, DR-2026-05-27 test-change architecture).
- `docs/plans/` — per-phase implementation plans.
- `docs/benchmarks/` — per-run results, including Finding 6+7 N=10
  sweeps on 100-greet / 102-counter-class / 104-cache-simple.

## License

MIT. See `LICENSE` if/when added; ASDF system declares `:license "MIT"`.
