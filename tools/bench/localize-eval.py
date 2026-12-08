#!/usr/bin/env python3
"""Offline evaluation of the spectrum probe on mined PR tasks (no LLM).

usage: localize-eval.py [--baseline EXP] [--harness DIR] [--out DIR] TASK...

For each task: the failing tests and their reasons come from the first red
run-tests in EXP's run of the task (default p2b-guided), as a mission's
baseline would report them. A copy of the task's starting state is loaded in
a fresh process (tools/bench/localize-task.lisp, the task copy first in
CL_SOURCE_REGISTRY), the probe runs there, and its report is scored against
the forms the PR changed (the reference fix): the rank of the first fix form
among the suspects, and whether a mention points at one. Sequential.

--harness DIR loads cl-harness (and the probe it sends) from DIR, a snapshot
from tools/bench/snapshot.sh, so editing the working tree cannot change a run
in progress. The default is this checkout.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import analyze  # noqa: E402

REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
TASKS = os.path.expanduser("~/.local/share/cl-harness/tasks")


def baseline(exp, task):
    """(failing test names, reasons) from the first red run-tests of EXP's run."""
    run = os.path.join(analyze.exp_dir(exp), "runs", f"{task}-r1")
    for line in open(os.path.join(run, "events.jsonl")):
        event = json.loads(line)
        payload = event["payload"]
        if event["type"] == "observation" and payload.get("tool") == "run-tests":
            result = payload.get("result") or {}
            entries = result.get("failed_tests") or []
            if result.get("verdict") == "fail" and entries:
                names, reasons = [], []
                for entry in entries:
                    if entry.get("test_name") and entry["test_name"] not in names:
                        names.append(entry["test_name"])
                    reason = entry.get("reason")
                    if not reason and entry.get("description"):
                        values = entry.get("values") or []
                        reason = entry["description"] + (
                            " [values: " + " ".join(values) + "]" if values else "")
                    if reason:
                        reasons.append(reason)
                return names, reasons
    return [], []


def bare(name):
    name = name.strip().lower()
    return "setf" if name.startswith("(setf ") else name.split(":")[-1]


def head_name(head):
    """The defined name in a form's first line: "(defclass foo ()" -> "foo"."""
    parts = head.lower().split()
    return parts[1].strip("()") if len(parts) > 1 else ""


def score(task_dir, report):
    """(rank of the first fix form among the suspects or None, whether a mention
    points at a fix form, number of fix forms)."""
    _, forms, _, _ = analyze.fix_forms(task_dir)
    fix = {header.split(" ", 1)[1].lower() for _, header in forms if " " in header}
    suspects = report.get("suspects") or []
    ranks = [i + 1 for i, s in enumerate(suspects) if bare(s["name"]) in fix]
    mention_hit = any(head_name(form["head"]) in fix
                      for mention in report.get("mentions") or []
                      for form in mention.get("forms") or [])
    return (min(ranks) if ranks else None), mention_hit, len(fix)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--baseline", default="p2b-guided")
    parser.add_argument("--out", default=None)
    parser.add_argument("--harness", default=REPO)
    parser.add_argument("tasks", nargs="+")
    args = parser.parse_args()
    out_dir = args.out or tempfile.mkdtemp(prefix="clh-localize-")
    os.makedirs(out_dir, exist_ok=True)
    top5 = top10 = missing = 0
    for task in args.tasks:
        task_dir = os.path.join(TASKS, task)
        meta = json.load(open(os.path.join(task_dir, "task.json")))
        names, reasons = baseline(args.baseline, task)
        work = tempfile.mkdtemp(prefix=f"clh-localize-{task}-")
        copy = os.path.join(work, "project") + "/"
        shutil.copytree(os.path.join(task_dir, meta.get("fixture-dir", "fixture")), copy)
        input_path = os.path.join(work, "input.json")
        report_path = os.path.join(out_dir, f"{task}.report.txt")
        # a report an earlier run left in OUT_DIR is not this probe's: were
        # the probe to fail, it would be scored in its place (PR #14 review,
        # finding 15)
        if os.path.exists(report_path):
            os.remove(report_path)
        json.dump({"root": copy, "test_system": meta["test-system"],
                   "failing": names, "reasons": reasons}, open(input_path, "w"))
        harness = os.path.join(os.path.abspath(args.harness), "")
        env = dict(os.environ,
                   CL_SOURCE_REGISTRY=(f'(:source-registry (:directory "{copy}") '
                                       f'(:directory "{harness}") :inherit-configuration)'),
                   CLH_LOCALIZE_INPUT=input_path, CLH_LOCALIZE_OUT=report_path)
        started = time.time()
        proc = subprocess.run(["ros", "run", "--load",
                               os.path.join(harness, "tools/bench/localize-task.lisp")],
                              env=env, capture_output=True, text=True, timeout=1200)
        seconds = round(time.time() - started)
        shutil.rmtree(work, ignore_errors=True)
        text = open(report_path).read() if os.path.exists(report_path) else ""
        report = None
        for line in reversed(text.splitlines()):
            if line.startswith('{"spectrum":'):
                report = json.loads(line)
                break
        if report is None:
            missing += 1
            print(f"{task:16s} no report (exit {proc.returncode}): {proc.stderr[-300:]}")
            continue
        first, mention_hit, fix_count = score(task_dir, report)
        top5 += bool((first and first <= 5) or mention_hit)
        top10 += bool((first and first <= 10) or mention_hit)
        print(f"{task:16s} fix forms {fix_count:2d} | failing {report.get('failing')} passing "
              f"{report.get('passing')} functions {report.get('functions')} ran {report.get('ran')} | "
              f"first fix rank {first} | mention names a fix form: {mention_hit} | "
              f"probe {report.get('seconds')} s, process {seconds} s"
              + (f" | error: {report['error']}" if report.get("error") else ""))
    print(f"\nfix form in the top 5 (or a mention): {top5}/{len(args.tasks)}; "
          f"top 10: {top10}/{len(args.tasks)}; no report: {missing}; "
          f"reports in {out_dir}")


if __name__ == "__main__":
    main()
