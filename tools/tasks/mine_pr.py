#!/usr/bin/env python3
"""Build a revert-the-fix task from one merged PR (Phase 2 plan §1).

usage: mine_pr.py --repo DIR --gh OWNER/NAME --pr N --system SYS --test-system TSYS --out ROOT

The task directory ROOT/<repo>-pr<N>/ has the layout tools/bench/ reads:

  task.json   id, description (PR title), system, test-system, issue,
              acceptance-tests (fully qualified deftest names the PR added or
              changed), source (repo, pr, merge, parent), scope (the source
              files the PR touched), judge-paths (the fixture's judge files
              and directories, restored before grading)
  fixture/    the merge commit with every non-judge Lisp file the PR changed
              put back to the first parent (files the PR added are removed):
              the PR's tests and contracts are kept, its fix is gone
  reference/  the PR's version of those files (never copied into a sandbox)

Judges are tests, contracts and their fixtures: anything under tests/, test/,
t/ or specs/, and root-level files named tests.lisp, specs.lisp or
*-test(s)/-spec(s)/-fixture(s).lisp (cl-spec registers its test packages in
tests.lisp and its own contracts in specs.lisp).

Nothing here runs Lisp or a model; tools/bench/calibrate.lisp decides
whether the task is usable (start red on the acceptance tests, reference
green on everything).
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile


def git(repo, *args, binary=False):
    out = subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True)
    return out.stdout if binary else out.stdout.decode()


def show(repo, rev, path):
    """File content at REV, or None when it does not exist there."""
    proc = subprocess.run(["git", "-C", repo, "show", f"{rev}:{path}"], capture_output=True)
    return proc.stdout if proc.returncode == 0 else None


JUDGE_DIRS = ("tests/", "test/", "t/", "specs/")
JUDGE_ROOT_FILE = re.compile(r"^(tests?|specs?|.*-(tests?|specs?|fixtures?))\.lisp$")


def is_judge(path):
    """True for tests, contracts and their fixtures (never part of a fix)."""
    return path.startswith(JUDGE_DIRS) or ("/" not in path and bool(JUDGE_ROOT_FILE.match(path)))


def judge_paths(tree):
    """The judge directories (with a trailing slash) and root files present in TREE."""
    dirs = [d for d in JUDGE_DIRS if os.path.isdir(os.path.join(tree, d))]
    files = sorted(f for f in os.listdir(tree)
                   if os.path.isfile(os.path.join(tree, f)) and JUDGE_ROOT_FILE.match(f))
    return dirs + files


DEFTEST = re.compile(r"^\(deftest\s+([^\s()]+)", re.MULTILINE)
IN_PACKAGE = re.compile(r"^\(in-package\s+#?:?([^\s()]+)\)", re.MULTILINE | re.IGNORECASE)


def deftests(text):
    """name -> form text, splitting at top-level '(' lines (a test-file heuristic)."""
    if text is None:
        return {}
    forms = {}
    starts = [m.start() for m in re.finditer(r"^\(", text, re.MULTILINE)] + [len(text)]
    for begin, end in zip(starts, starts[1:]):
        chunk = text[begin:end]
        m = DEFTEST.match(chunk)
        if m:
            forms[m.group(1).lower()] = chunk.strip()
    return forms


def acceptance_tests(repo, parent, merge, test_files):
    names = []
    for path in test_files:
        new = show(repo, merge, path)
        if new is None or not path.endswith(".lisp"):
            continue
        new_text = new.decode()
        old = show(repo, parent, path)
        old_forms = deftests(old.decode() if old else None)
        package = IN_PACKAGE.search(new_text)
        if not package:
            continue
        for name, form in deftests(new_text).items():
            if old_forms.get(name) != form:
                names.append(f"{package.group(1).lower()}::{name}")
    return names


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    for flag in ("--repo", "--gh", "--pr", "--system", "--test-system", "--out"):
        p.add_argument(flag, required=True)
    a = p.parse_args()
    view = json.loads(subprocess.run(
        ["gh", "pr", "view", a.pr, "-R", a.gh, "--json",
         "number,title,body,mergeCommit,closingIssuesReferences"],
        check=True, capture_output=True).stdout)
    merge = view["mergeCommit"]["oid"]
    parent = git(a.repo, "rev-parse", f"{merge}^1").strip()
    files = [f for f in git(a.repo, "diff", "--name-only", parent, merge).split("\n") if f]
    tests = [f for f in files if is_judge(f)]
    sources = [f for f in files if not is_judge(f) and f.endswith((".lisp", ".asd"))]
    if not tests or not sources:
        sys.exit(f"skip #{a.pr}: needs both source and test changes (src={len(sources)}, tests={len(tests)})")
    accept = acceptance_tests(a.repo, parent, merge, tests)
    if not accept:
        sys.exit(f"skip #{a.pr}: no added or changed deftest")
    name = os.path.basename(os.path.abspath(a.repo).rstrip("/"))
    task_dir = os.path.join(a.out, f"{name}-pr{a.pr}")
    shutil.rmtree(task_dir, ignore_errors=True)
    fixture = os.path.join(task_dir, "fixture")
    os.makedirs(fixture)
    with tempfile.TemporaryFile() as tar:
        tar.write(git(a.repo, "archive", merge, binary=True))
        tar.seek(0)
        with tarfile.open(fileobj=tar) as archive:
            archive.extractall(fixture, filter="data")
    for path in sources:
        before = show(a.repo, parent, path)
        after = show(a.repo, merge, path)
        target = os.path.join(fixture, path)
        if before is None:
            if os.path.exists(target):
                os.remove(target)
        else:
            os.makedirs(os.path.dirname(target), exist_ok=True)
            open(target, "wb").write(before)
        if after is not None:
            ref = os.path.join(task_dir, "reference", path)
            os.makedirs(os.path.dirname(ref), exist_ok=True)
            open(ref, "wb").write(after)
    issues = view.get("closingIssuesReferences") or []
    issue_text = view["title"]
    for ref in issues[:1]:
        body = json.loads(subprocess.run(
            ["gh", "issue", "view", str(ref["number"]), "-R", a.gh, "--json", "title,body"],
            check=True, capture_output=True).stdout)
        issue_text = f"{body['title']}\n\n{(body.get('body') or '').strip()[:2000]}"
    task = {
        "id": f"{name}-pr{a.pr}",
        "description": f"PR #{a.pr}: {view['title']}",
        "system": a.system,
        "test-system": a.test_system,
        "issue": issue_text + f"\n\nThe acceptance tests are: {', '.join(accept)}.",
        "fixture-dir": "fixture",
        "acceptance-tests": accept,
        "scope": sources,
        "judge-paths": judge_paths(fixture),
        "source": {"repo": a.gh, "pr": int(a.pr), "merge": merge, "parent": parent},
    }
    json.dump(task, open(os.path.join(task_dir, "task.json"), "w"), indent=2)
    print(f"{task['id']}: {len(sources)} source file(s), acceptance {accept}")


if __name__ == "__main__":
    main()
