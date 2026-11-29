# tools/bench — reproducible benchmark sweeps

The July 2026 sweeps ran from scripts in `/tmp` and a session scratchpad; the
scripts and every event log were lost with them, so none of those numbers can
be re-run as recorded. This directory is their committed successor. Every
result it produces names the exact commits it ran on and can be re-run with
one command.

## Invariants

- **One mission at a time.** The local LLM endpoint dies under parallel load
  (three concurrent harnesses took it down for ~15 minutes). `sweep.sh` runs
  strictly sequentially and waits for the endpoint before every run.
- **Pinned code.** cl-harness, cl-mcp and cl-spec are loaded from immutable
  `git archive` snapshots (`snapshot.sh`), pinned through `CL_SOURCE_REGISTRY`.
  The pin reaches cl-mcp's pool workers, which inherit the server's environment
  but not its ASDF state; a working-tree edit cannot leak into a running sweep.
  The runner itself is copied into the experiment on first use.
- **Durable results.** `~/.local/share/cl-harness/bench/<experiment>/`
  (override with `CLH_BENCH_OUT`). Never `/tmp` or a scratchpad.
- **I3 audit.** Every next-dial DONE must carry a green `clean-verification`
  oracle result in its event log; `aggregate.py` lists any that does not.
- **Infrastructure failures are not agent failures.** A run after which the
  endpoint is down moves to `invalid/` with a reason file and is redone
  (cl-mcp design 2026-10-23 §7); the report counts invalid runs.

## Files

| File | Role |
|---|---|
| `snapshot.sh REPO REV` | prints the snapshot directory of REPO at REV, creating it once |
| `run-fixture.lisp` | ONE mission, ONE dial (`legacy`, `scripted`, `guided`, `template`) in a standalone process; writes `metadata.json`, `events.jsonl` / `transcript.jsonl`, `diff.patch`, `sandbox/` |
| `sweep.sh` | sequential sweep over repetitions × fixtures with a manifest; resumable |
| `aggregate.py EXP [--compare BASE]` | markdown report: outcome table, per-repetition totals, mean/sd, I3 audit, paired per-fixture comparison with an exact two-sided sign test |

## Running

```bash
export CL_HARNESS_LLM_BASE_URL=http://192.168.0.17:8000/v1
export CL_HARNESS_LLM_API_KEY=dummy
export CL_HARNESS_LLM_MODEL=/models/Qwen3.8-27B-NVFP4

tools/bench/sweep.sh --exp my-guided --dial guided --n 4 \
    --harness HEAD --cl-mcp e22cf9e --cl-spec 358141c
python3 tools/bench/aggregate.py ~/.local/share/cl-harness/bench/my-guided \
    --compare ~/.local/share/cl-harness/bench/some-baseline
```

Re-running the same `sweep.sh` command resumes (finished runs are skipped) and
refuses to continue if the manifest's pinned fields differ. Raising `--n`
extends an experiment. Alternate two experiments one repetition at a time
(`--n 1`, then `--n 2`, ...) so time-of-day effects on the endpoint hit both.

## Protocol per dial

| dial | prompt / view | governor | other |
|---|---|---|---|
| `legacy` | blind, `generic-mcp` | legacy run limits | temperature 0, max_tokens 4096, thinking off |
| `scripted` | `+scripted-fix-system-prompt+`; `--hint` appends every `src/*.lisp` in full (scripted has no read step) | 80 actions, 4 failed patches, 5 identical actions | max_tokens 8192, thinking off |
| `guided` | blind, `+guided-system-prompt+`, green-stop on (shipped default) | as scripted | as scripted |
| `template` | blind: stub discovery over `src/*.lisp`, then the diagnosis dispatcher | 300 actions, no stall limits (the FSM's K=3 + park bounds futility) | max_tokens 2048 |

The issue text is each fixture's `task.json` `issue`, verbatim. Every next
mission runs `:runtime-native`; the cl-spec tool group is not enabled.

## Outcome codes

`D` done (next: clean gate green) / passed (legacy) · `P` parked or limit ·
`F` gave up or failed · `T` wall-clock limit (default 1800 s) · `E` runner error.
Only `D` counts as a success.
