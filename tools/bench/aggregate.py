#!/usr/bin/env python3
"""Aggregate one benchmark experiment (tools/bench/sweep.sh output) into markdown.

usage: aggregate.py EXP_DIR [--compare BASE_EXP_DIR] [--out FILE]

Outcome codes (metadata.json "outcome"): D done/passed, P parked/limit,
F gave up/failed, T wall-clock timeout, E runner error. Only D counts as a
success. A next-dial D without a green clean-verification oracle result is
an integrity violation (invariant I3) and is listed separately.

The runs the experiment set out to make are its manifest's fixtures times its
repetitions. A run sweep.sh judged invalid (the endpoint down, or serving
another model, after it) counts once however many of its attempts were, with
those attempts named when they outnumber such runs, and as redone only when a
valid run of the same fixture and repetition is there; any run still missing
is listed, and the mean per repetition is taken over complete repetitions only.

--compare pairs fixtures between BASE and EXP by DONE rate (D count over the
repetitions present in both) and reports improved / worsened / unchanged with
a two-sided exact sign test over the non-tied fixtures.
"""
import argparse
import glob
import json
import math
import os
import re
import statistics
import sys


# sweep.sh's invalid/<fixture>-r<rep>-<epoch seconds>[-<attempt>]
INVALID_NAME = re.compile(r"^(?P<fixture>.+)-r(?P<rep>\d+)-\d+(?:-\d+)?$")


def load(exp_dir):
    manifest_path = os.path.join(exp_dir, "manifest.json")
    manifest = json.load(open(manifest_path)) if os.path.exists(manifest_path) else {}
    runs = {}
    runs_dir = os.path.join(exp_dir, "runs")
    for name in sorted(os.listdir(runs_dir)) if os.path.isdir(runs_dir) else []:
        meta = os.path.join(runs_dir, name, "metadata.json")
        if not os.path.exists(meta):
            continue
        m = json.load(open(meta))
        runs[(m["fixture"], int(m["repetition"]))] = m
    invalid = []  # (fixture, repetition) of each invalid run, as sweep.sh names it
    invalid_dir = os.path.join(exp_dir, "invalid")
    for name in sorted(os.listdir(invalid_dir)) if os.path.isdir(invalid_dir) else []:
        match = INVALID_NAME.match(name)
        invalid.append((match["fixture"], int(match["rep"])) if match else (name, None))
    return manifest, runs, invalid


def resolve_fixture(manifest, fixture, seen):
    """The run id of the manifest's FIXTURE, as sweep.sh resolves it: the task
    root's directory FIXTURE, else the first FIXTURE-*; without the task root,
    the first id in SEEN that is FIXTURE or starts with FIXTURE-."""
    root = manifest.get("task_root")
    if root and os.path.isdir(os.path.join(root, fixture)):
        return fixture
    found = sorted(glob.glob(os.path.join(glob.escape(root), fixture + "-*"))) if root else []
    if found:
        return os.path.basename(found[0])
    named = sorted(s for s in seen if s == fixture or s.startswith(fixture + "-"))
    return named[0] if named else fixture


def expected_grid(manifest, runs, invalid):
    """(fixtures, repetitions) the experiment set out to run: the manifest's
    fixtures and repetitions, with any other one a run or an invalid run names."""
    seen = {f for f, _ in runs} | {f for f, r in invalid if r is not None}
    fixtures = {resolve_fixture(manifest, f, seen) for f in manifest.get("fixtures", [])} | seen
    reps = set(range(1, int(manifest.get("repetitions") or 0) + 1)) | {r for _, r in runs}
    return sorted(fixtures), sorted(reps)


def sign_test_p(improved, worsened):
    """Two-sided exact binomial sign test p-value for k successes in n trials."""
    n = improved + worsened
    if n == 0:
        return 1.0
    k = min(improved, worsened)
    tail = sum(math.comb(n, i) for i in range(0, k + 1)) / 2 ** n
    return min(1.0, 2 * tail)


def fmt_mean(values):
    if not values:
        return "–"
    if len(values) == 1:
        return f"{values[0]:.2f}"
    return f"{statistics.mean(values):.2f} (sd {statistics.stdev(values):.2f})"


def report(exp_dir, base_dir=None):
    manifest, runs, invalid = load(exp_dir)
    fixtures, reps = expected_grid(manifest, runs, invalid)
    missing = [(f, r) for r in reps for f in fixtures if (f, r) not in runs]
    complete = [r for r in reps if all((f, r) in runs for f in fixtures)]
    invalid_runs = set(invalid)  # one run may have been invalid more than once
    redone = sum(1 for key in invalid_runs if key in runs)
    out = []
    title = manifest.get("experiment", os.path.basename(exp_dir.rstrip("/")))
    out.append(f"## {title}\n")
    if manifest:
        out.append(
            "- dial `{}`{}{}; acceptance `{}`; harness `{}`; cl-mcp `{}`; cl-spec `{}`; model `{}`".format(
                manifest.get("dial"), " + hint" if manifest.get("hint") else "",
                " (budget `{}`)".format(manifest.get("legacy_budget", "july"))
                if manifest.get("dial") == "legacy"
                else " (JSON mode)" if manifest.get("json_mode") == "on" else "",
                manifest.get("acceptance", "tests"),
                manifest.get("harness", {}).get("sha", "?")[:9],
                manifest.get("cl_mcp", {}).get("sha", "?")[:9],
                manifest.get("cl_spec", {}).get("sha", "?")[:9],
                manifest.get("model")))
    attempts = "" if len(invalid) == len(invalid_runs) else f"; {len(invalid)} attempts"
    out.append(f"- runs: {len(runs)} valid of {len(fixtures) * len(reps)}; {len(invalid_runs)} "
               f"invalid (infrastructure; {redone} redone{attempts})")
    if missing:
        out.append("- missing runs (not counted): "
                   + ", ".join(f"{f} r{r}" for f, r in missing))
    out.append("")
    header = "| fixture | " + " | ".join(f"r{r}" for r in reps) + " | DONE/n |"
    out.append(header)
    out.append("|" + "---|" * (len(reps) + 2))
    for f in fixtures:
        cells = [runs[(f, r)]["outcome"] if (f, r) in runs else "·" for r in reps]
        done = sum(1 for c in cells if c == "D")
        present = sum(1 for c in cells if c != "·")
        out.append(f"| {f} | " + " | ".join(cells) + f" | {done}/{present} |")
    totals = {}
    for r in reps:
        rs = [runs[(f, r)] for f in fixtures if (f, r) in runs]
        totals[r] = sum(1 for m in rs if m["outcome"] == "D")
    out.append("| **total** | "
               + " | ".join(f"**{totals[r]}**" if r in complete else f"{totals[r]} (incomplete)"
                            for r in reps)
               + " | |")
    out.append("")
    incomplete = [r for r in reps if r not in complete]
    out.append(f"- DONE per repetition: mean {fmt_mean([totals[r] for r in complete])} over "
               f"{len(complete)} complete repetition(s) of {len(fixtures)} fixtures"
               + ("" if not incomplete else "; not in the mean: " + ", ".join(
                   f"r{r} ({sum(1 for f in fixtures if (f, r) in runs)} of {len(fixtures)} runs)"
                   for r in incomplete)))
    done_runs = [m for m in runs.values() if m["outcome"] == "D"]
    elapsed = [m["elapsed_s"] for m in runs.values() if m.get("elapsed_s")]
    calls = [m["llm_calls"] for m in runs.values() if isinstance(m.get("llm_calls"), int)]
    if elapsed:
        out.append(f"- elapsed per run: mean {statistics.mean(elapsed):.0f} s, "
                   f"max {max(elapsed):.0f} s; LLM calls per run: "
                   f"{statistics.mean(calls):.1f}" if calls else "")
    violations = [m for m in done_runs if m.get("integrity_violation") is True]
    graded = [m for m in runs.values() if m.get("grade_contracts_verified") is not None]
    if graded:
        verified = sum(1 for m in graded if m.get("grade_contracts_verified") is True)
        silent = [m for m in graded if m.get("silent_wrong_completion") is True]
        out.append(f"- independent grade: contracts verified in {verified}/{len(graded)} runs "
                   f"(mission seed and hidden seed); tests green in "
                   f"{sum(1 for m in graded if m.get('grade_tests_green') is True)}/{len(graded)}")
        out.append(f"- silent wrong completions (DONE, contract still failing): {len(silent)}"
                   + ("" if not silent else ": " + ", ".join(
                       f"{m['fixture']} r{m['repetition']}" for m in silent)))
    pr_graded = [m for m in runs.values() if m.get("grade_acceptance_green") is not None]
    if pr_graded:
        solved = [m for m in pr_graded if m.get("grade_acceptance_green") is True
                  and m.get("grade_tests_green") is True]
        silent = [m for m in pr_graded if m.get("silent_wrong_completion") is True]
        out.append(f"- independent grade (PR tasks, tests/ restored): acceptance tests and the "
                   f"whole suite green in {len(solved)}/{len(pr_graded)} runs; acceptance green in "
                   f"{sum(1 for m in pr_graded if m.get('grade_acceptance_green') is True)}"
                   f"/{len(pr_graded)}")
        out.append(f"- silent wrong completions (DONE, grade red): {len(silent)}"
                   + ("" if not silent else ": " + ", ".join(
                       f"{m['fixture']} r{m['repetition']}" for m in silent)))
    asd_columns = (("grade_asd_restored", "graded on the fixture's .asd (the agent changed it)"),
                   ("grade_asd_removed", "graded without the .asd the agent added"),
                   ("grade_asd_kept", "graded on the agent's changed .asd (the task's scope)"))
    for key, label in asd_columns:
        changed = [m for m in runs.values() if m.get(key)]
        if changed:
            out.append(f"- {label}: {len(changed)}: " + ", ".join(
                f"{m['fixture']} r{m['repetition']} ({', '.join(m[key])})" for m in changed))
    grade_errors = [m for m in runs.values() if m.get("grade_error")]
    if grade_errors:
        out.append(f"- grade errors (the grade could not be taken; not graded): "
                   f"{len(grade_errors)}: " + ", ".join(
                       f"{m['fixture']} r{m['repetition']}" for m in grade_errors))
    out.append(f"- integrity (I3): {len(violations)} DONE without a green clean gate"
               + ("" if not violations else ": " + ", ".join(
                   f"{m['fixture']} r{m['repetition']}" for m in violations)))
    out.append("")
    if base_dir:
        bman, bruns, _ = load(base_dir)
        btitle = bman.get("experiment", os.path.basename(base_dir.rstrip("/")))
        out.append(f"### vs {btitle}\n")
        out.append("| fixture | base DONE | this DONE | Δ |")
        out.append("|---|---|---|---|")
        improved = worsened = same = 0
        for f in sorted(set(fixtures) | {f for f, _ in bruns}):
            common = [r for r in reps if (f, r) in runs and (f, r) in bruns]
            if not common:
                continue
            a = sum(1 for r in common if bruns[(f, r)]["outcome"] == "D")
            b = sum(1 for r in common if runs[(f, r)]["outcome"] == "D")
            mark = "=" if a == b else ("+" if b > a else "−")
            improved += b > a
            worsened += b < a
            same += a == b
            out.append(f"| {f} | {a}/{len(common)} | {b}/{len(common)} | {mark} |")
        out.append("")
        out.append(f"- fixtures improved {improved} / worsened {worsened} / unchanged {same}; "
                   f"two-sided sign test p = {sign_test_p(improved, worsened):.3f}")
        out.append("")
    return "\n".join(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("exp_dir")
    parser.add_argument("--compare")
    parser.add_argument("--out")
    args = parser.parse_args()
    text = report(args.exp_dir, args.compare)
    if args.out:
        with open(args.out, "w") as stream:
            stream.write(text + "\n")
    else:
        sys.stdout.write(text + "\n")


if __name__ == "__main__":
    main()
