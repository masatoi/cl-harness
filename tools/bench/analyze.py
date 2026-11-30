#!/usr/bin/env python3
"""Bottleneck analysis of benchmark runs (tools/bench/sweep.sh output).

usage: analyze.py endings  EXP...      the layer that ended each run, and counts
       analyze.py refusals EXP...      tool calls cl-mcp refused, by cause
       analyze.py repeats  EXP...      calls repeating an earlier identical call
       analyze.py reads    EXP...      fs-read-file windows (count, small, median)
       analyze.py compare  BASE EXP    paired per run: outcome, grade, calls, refusals
       analyze.py evidence EXP         per run: scope files read, fix forms named,
                                       edits, run-tests scoping (mined PR tasks)
       analyze.py quiet    EXP...      per run: actions, the first edit, the longest
                                       run with no edit or test run; runs never edited,
                                       and where the first edits came
       analyze.py stall    EXP...      runs the stall rule ended: the red test runs of
                                       the streak, the harness's baseline among them;
                                       the test runs the model chose
       analyze.py budget   EXP...      per run: where 30 quiet actions brought the
                                       Budget warning, the actions to the next edit,
                                       where the model first named the action budget
       analyze.py paths    EXP...      paths that named nothing (refused) and why the
                                       re-root rule left them, reads the environment
                                       re-rooted, the stop gate's verdicts, runs done at it
       analyze.py giveup   EXP...      runs the model gave up: actions, edits, the forms
                                       the PR changed that its reason names, whether it
                                       cites the action budget
       analyze.py edits    EXP...      edit calls sent and applied; the refused ones by
                                       cause (a short form_type, a path outside the root)
       analyze.py probe    EXP        per run: when the spectrum probe ran, what it
                                       gave, the rank of the PR's first fix form among
                                       its suspects; whether the model then named one

EXP is an experiment id under CLH_BENCH_OUT (default ~/.local/share/cl-harness/bench)
or a path. Reads next dials' events.jsonl and legacy's transcript.jsonl. Used for
docs/benchmarks/results-2026-11-30-phase2-pilot.md (pilot, P2b, checkpoint).
"""
import collections
import difflib
import glob
import json
import os
import re
import statistics
import sys

BENCH = os.environ.get("CLH_BENCH_OUT") or os.path.expanduser("~/.local/share/cl-harness/bench")
EDIT_TOOLS = ("lisp-edit-form", "lisp-patch-form", "fs-write-file")
READ_TOOLS = ("fs-read-file", "lisp-read-file", "clgrep-search", "code-find", "code-describe",
              "code-find-references", "fs-list-directory", "clhs-lookup")


def exp_dir(exp):
    return exp if os.path.isdir(os.path.join(exp, "runs")) else os.path.join(BENCH, exp)


def run_dirs(exp):
    return sorted(d for d in glob.glob(os.path.join(exp_dir(exp), "runs", "*"))
                  if os.path.exists(os.path.join(d, "metadata.json")))


def metadata(run_dir):
    return json.load(open(os.path.join(run_dir, "metadata.json")))


def next_actions(run_dir):
    """Each action of a next run with its arguments, error and result text."""
    acts, pending = [], None
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        kind, payload = event["type"], event["payload"]
        if kind == "action":
            pending = {"tool": payload.get("tool"), "args": payload.get("arguments") or {},
                       "rewrites": payload.get("normalized_arguments") or {},
                       "error": None, "text": ""}
            acts.append(pending)
        elif kind == "observation" and pending is not None:
            if payload.get("error"):
                pending["error"] = str(payload["error"])
            result = payload.get("result") or {}
            if isinstance(result, dict):
                if result.get("isError"):
                    pending["error"] = pending["error"] or json.dumps(result)[:300]
                pending["text"] = "".join(c.get("text", "") for c in result.get("content", [])
                                          if isinstance(c, dict))
                structured = result.get("structuredContent") or {}
                if isinstance(structured, dict) and structured.get("status") == "error":
                    pending["error"] = pending["error"] or (
                        "status error: " + str(structured.get("message") or "")[:200])
            pending = None
    return acts


def legacy_actions(run_dir):
    """Each model reply of a legacy run: a tool call, or <unparsed> for prose."""
    acts = []
    for line in open(os.path.join(run_dir, "transcript.jsonl")):
        row = json.loads(line)
        if row["type"] == "llm-response":
            try:
                reply = json.loads(row.get("content") or "{}")
            except ValueError:
                acts.append({"tool": "<unparsed>", "args": {}, "rewrites": {},
                             "error": "unparsed reply", "text": ""})
                continue
            if isinstance(reply, dict) and reply.get("type") == "tool_call":
                acts.append({"tool": reply.get("tool"), "args": reply.get("arguments") or {},
                             "rewrites": {}, "error": None, "text": ""})
        elif row["type"] == "tool-result" and acts:
            if row.get("is_error"):
                acts[-1]["error"] = row.get("error_text") or "error"
            acts[-1]["text"] = row.get("content_summary") or ""
    return acts


def actions(run_dir):
    legacy = metadata(run_dir)["dial"] == "legacy"
    return legacy_actions(run_dir) if legacy else next_actions(run_dir)


def correct(m):
    return bool(m.get("grade_tests_green") and m.get("grade_acceptance_green")) \
        if m.get("task_kind") == "pr" else m.get("outcome") == "D"


ENDINGS = [
    (r"clean verification green|^passed|^done", "done"),
    # before the budget: "identical consecutive actions: 5 >= 5" holds "actions:
    # 5 >= 5" too (P2c's pr25-r3 read as budget)
    (r"identical consecutive actions", "repetition"),
    # seconds / usd: the governor's wall-clock and cost breaches; "budget: " a
    # model call refused for the cost budget (mission-report's +stop-categories+)
    (r"actions: \d+ >= \d+|seconds: \d+ >= \d+|usd: \$|^budget: |max-turns|max-tool-calls"
     r"|wall-clock", "budget"),
    (r"unparseable action|max-action-parse-errors", "reply format"),
    (r"consecutive failed patches|max-consecutive-failed-patches|max-patches", "failed patches"),
    (r"stalled verify cycles", "stall rule"),
    (r"model gave up", "model gave up"),
]


def ending(m):
    reason = (m.get("reason") or "").replace("\n", " ")
    if m.get("outcome") == "D":
        # the governor stopped it, and its clean gate was green (kernel's stop gate)
        return "done at the stop gate" if "at the stop gate" in reason else "done"
    if m.get("outcome") == "T":
        return "budget"
    for pattern, layer in ENDINGS:
        if re.search(pattern, reason):
            return layer
    return "other: " + reason[:60]


def cmd_endings(exps):
    for exp in exps:
        counts = collections.Counter()
        print(f"== {exp}")
        for d in run_dirs(exp):
            m = metadata(d)
            layer = ending(m)
            counts[layer] += 1
            mark = "✓" if correct(m) else " "
            print(f"  {os.path.basename(d):20s} {m['outcome']}{mark} {layer:15s} "
                  f"{(m.get('reason') or '')[:70]}")
        print("  " + ", ".join(f"{k} {n}" for k, n in counts.most_common()))


def refusal_cause(act):
    error = act["error"]
    if not error:
        return None
    if re.search(r"must be (a )?boolean", error):
        return "boolean sent as null (harness, F7)"
    if re.search(r"must be (an? )?(positive )?integer|must be a string|must be an array", error):
        return "argument JSON type (model)"
    if "unparsed reply" in error:
        return "prose reply (legacy)"
    if "nvalid regex" in error:
        return "invalid regex (model)"
    if "old_text not found" in error:
        return "patch old_text not found"
    if "required" in error and act["tool"] == "lisp-patch-form":
        return "patch keys missing"
    if "not found in" in error and act["tool"] == "lisp-edit-form":
        return "edit form not found"
    if "Unbalanced" in error or "malformed" in error or "parse error" in error:
        return "edit content malformed"
    if "does not exist" in error or "Directory" in error or "not permitted" in error \
            or "The file" in error:
        return "bad path"
    return "other"


def cmd_refusals(exps):
    for exp in exps:
        total, causes = 0, collections.Counter()
        for d in run_dirs(exp):
            acts = actions(d)
            total += len(acts)
            causes.update(c for c in map(refusal_cause, acts) if c)
        refused = sum(causes.values())
        print(f"== {exp}: {total} calls, {refused} refused ({100 * refused / max(total, 1):.0f}%)")
        for cause, n in causes.most_common():
            print(f"   {n:4d}  {cause}")


def signature(act):
    return act["tool"], json.dumps(act["args"], sort_keys=True)


def cmd_repeats(exps):
    for exp in exps:
        total = repeated = 0
        print(f"== {exp}")
        for d in run_dirs(exp):
            seen = collections.Counter()
            acts = actions(d)
            again = 0
            for act in acts:
                key = signature(act)
                again += 1 if seen[key] else 0
                seen[key] += 1
            total += len(acts)
            repeated += again
            top = seen.most_common(1)[0] if seen else (("-", ""), 0)
            print(f"  {os.path.basename(d):20s} {metadata(d)['outcome']} calls {len(acts):3d} "
                  f"repeats {again:3d} most {top[1]:2d}x {top[0][0]}")
        print(f"  total {total} calls, {repeated} repeats ({100 * repeated / max(total, 1):.0f}%)")


def limit_of(act):
    try:
        return int(act["args"].get("limit"))
    except (TypeError, ValueError):
        return None


def cmd_reads(exps):
    for exp in exps:
        reads = [a for d in run_dirs(exp) for a in actions(d) if a["tool"] == "fs-read-file"]
        sizes = sorted(len(a["text"]) for a in reads)
        small = sum(1 for a in reads if limit_of(a) is not None and limit_of(a) < 2000)
        whole = sum(1 for a in reads if a["args"].get("limit") is None)
        median = statistics.median(sizes) if sizes else 0
        print(f"== {exp}: fs-read-file {len(reads)}, limit under 2000 chars {small}, "
              f"no limit {whole}, median shown {median:.0f} chars")


def run_stats(run_dir):
    m = metadata(run_dir)
    acts = actions(run_dir)
    edits = [a for a in acts if a["tool"] in EDIT_TOOLS]
    reads = [a for a in acts if a["tool"] == "fs-read-file"]
    return dict(outcome=m["outcome"], correct=correct(m), ending=ending(m),
                secs=round(m.get("elapsed_s") or 0), calls=len(acts),
                refused=sum(1 for a in acts if refusal_cause(a)), reads=len(reads),
                small=sum(1 for a in reads if limit_of(a) is not None and limit_of(a) < 2000),
                edits=len(edits), edits_ok=sum(1 for a in edits if not a["error"]))


def cmd_compare(base, exp):
    base_runs = {os.path.basename(d): d for d in run_dirs(base)}
    better = worse = same = 0
    for name, d in ((os.path.basename(d), d) for d in run_dirs(exp)):
        if name not in base_runs:
            continue
        a, b = run_stats(base_runs[name]), run_stats(d)
        if b["correct"] and not a["correct"]:
            better += 1
        elif a["correct"] and not b["correct"]:
            worse += 1
        else:
            same += 1
        print(f"{name:20s} {a['outcome']}{'✓' if a['correct'] else ' '} -> "
              f"{b['outcome']}{'✓' if b['correct'] else ' '} {b['ending']:15s}"
              f"| calls {a['calls']:3d}->{b['calls']:3d} refused {a['refused']:2d}->{b['refused']:2d}"
              f" | fs-read {a['reads']:2d}->{b['reads']:2d} (<2000: {a['small']:2d}->{b['small']:2d})"
              f" | edits ok {a['edits_ok']}/{a['edits']}->{b['edits_ok']}/{b['edits']}"
              f" | {a['secs']}s->{b['secs']}s")
    print(f"\ncorrect better/worse/same: {better}/{worse}/{same}")


HEAD = re.compile(r"^\((def\S*)\s+(\(?[^\s()]+)")


def _enclosing(lines, index):
    for j in range(min(index, len(lines) - 1), -1, -1):
        match = HEAD.match(lines[j])
        if match:
            return f"{match.group(1)} {match.group(2).lstrip('(')}"
        if lines[j].startswith("("):
            return lines[j][:40].strip()
    return "<top>"


def fix_forms(task_dir):
    """The task, the top-level forms its fix changes (approximate: the enclosing
    column-0 form of each changed line), and the lines added and removed."""
    task = json.load(open(os.path.join(task_dir, "task.json")))
    forms, added, removed = set(), 0, 0
    for rel in task.get("scope") or []:
        before_path = os.path.join(task_dir, "fixture", rel)
        after_path = os.path.join(task_dir, "reference", rel)
        before = open(before_path).read().splitlines() if os.path.exists(before_path) else []
        after = open(after_path).read().splitlines() if os.path.exists(after_path) else []
        matcher = difflib.SequenceMatcher(None, before, after, autojunk=False)
        for tag, i1, i2, j1, j2 in matcher.get_opcodes():
            if tag == "equal":
                continue
            removed += i2 - i1
            added += j2 - j1
            forms.update((rel, _enclosing(before, i)) for i in range(i1, i2))
            forms.update((rel, _enclosing(after, j)) for j in range(j1, j2))
    return task, sorted(forms), added, removed


def cmd_evidence(exp):
    manifest = json.load(open(os.path.join(exp_dir(exp), "manifest.json")))
    for d in run_dirs(exp):
        m = metadata(d)
        task_dir = os.path.join(manifest["task_root"], m["fixture"])
        task, forms, added, removed = fix_forms(task_dir)
        scope = task.get("scope") or []
        fix_names = {f.split(" ", 1)[1].lower() for _, f in forms if " " in f}
        sandbox = os.path.join(d, "sandbox") + "/"
        acts = actions(d)
        read_scope, named = set(), set()
        edits_on_fix = 0
        for act in acts:
            args = act["args"]
            path = (args.get("path") or args.get("file_path") or "").replace(sandbox, "").lstrip("/")
            if act["tool"] in ("lisp-read-file", "fs-read-file") and path in scope:
                read_scope.add(path)
                pattern = (args.get("name_pattern") or "").lower().strip("^$")
                if pattern and any(pattern in n or n in pattern for n in fix_names):
                    named.add(pattern)
            if act["tool"] in EDIT_TOOLS and (args.get("form_name") or "").lower() in fix_names:
                edits_on_fix += 1
        edits = [a for a in acts if a["tool"] in EDIT_TOOLS]
        runs = [a for a in acts if a["tool"] == "run-tests"]
        print(f"--- {os.path.basename(d)} [+{added}/-{removed}, {len(forms)} forms, "
              f"{len(scope)} files] {m['outcome']} {ending(m)}")
        print(f"  read scope {sorted(read_scope)}; fix forms named {sorted(named)}")
        print(f"  edits {len(edits)} (ok {sum(1 for a in edits if not a['error'])}, on fix forms "
              f"{edits_on_fix}); run-tests {len(runs)} (scoped "
              f"{sum(1 for a in runs if a['args'].get('test') or a['args'].get('tests'))})")


def quiet_stats(run_dir):
    """(actions, the 1-based index of the first edit or None, the longest run of
    actions with neither an edit nor a test run): the governor's quiet run, which
    the view's Budget section warns about (2026-11-30-budget-view-design.md)."""
    acts = actions(run_dir)
    quiet = longest = 0
    first_edit = None
    for index, act in enumerate(acts, 1):
        if act["tool"] in EDIT_TOOLS or act["tool"] == "run-tests":
            if act["tool"] in EDIT_TOOLS and first_edit is None:
                first_edit = index
            quiet = 0
        else:
            quiet += 1
            longest = max(longest, quiet)
    return len(acts), first_edit, longest


def cmd_quiet(exps):
    for exp in exps:
        print(f"== {exp}")
        never = total = 0
        firsts = []
        for d in run_dirs(exp):
            m = metadata(d)
            calls, first, longest = quiet_stats(d)
            total += 1
            never += first is None
            if first is not None:
                firsts.append(first)
            print(f"  {os.path.basename(d):20s} {m['outcome']}{'✓' if correct(m) else ' '} "
                  f"{ending(m):15s} actions {calls:3d}  first edit {first or '-':>3}  "
                  f"longest quiet {longest:3d}")
        print(f"  never edited: {never} of {total}")
        if firsts:
            print(f"  first edit at action {min(firsts)}-{max(firsts)}, "
                  f"median {statistics.median(firsts):g}")


# +no-signal-verdicts+ in src/agent/verification-ledger.lisp
NO_SIGNAL_VERDICTS = ("unresolved", "result-unknown", "no-tests-ran", "all-skipped",
                      "pass-incomplete")


def run_tests_signal(result):
    """How the governor reads a run-tests RESULT: "red", "green", or None when it
    verified nothing (run-tests-no-signal-reason, approximately: an error, a no-signal
    verdict, or no counts)."""
    if not isinstance(result, dict) or result.get("isError"):
        return None
    if result.get("verdict") in NO_SIGNAL_VERDICTS:
        return None
    failed, passed = result.get("failed"), result.get("passed")
    if not isinstance(failed, int) or not isinstance(passed, int) or failed + passed == 0:
        return None
    return "red" if failed else "green"


def stall_streak(run_dir):
    """Replays the governor's stalled-verify counter (apply-interaction in
    src/agent/governor.lisp) over a run: the red test runs since the last one that
    followed a patch, each named by who sent it: the harness's "baseline" (81bb517),
    the "model", or a "gate". An act decision sends one action; the actions no act
    decision announced are a clean gate's own (on finish, or the stop gate)."""
    streak, patched, reason, announced, pending = [], False, "", False, None
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        kind, payload = event["type"], event["payload"]
        if kind == "decision":
            reason = payload.get("text", "")
            announced = reason.startswith("act ")
        elif kind == "action":
            sender = "gate"
            if announced:
                sender = "baseline" if "baseline:" in reason else "model"
                announced = False
            pending = (payload.get("tool"), sender)
        elif kind == "observation" and pending is not None:
            tool, sender = pending
            pending = None
            if tool in EDIT_TOOLS:
                patched = True
            elif tool == "run-tests":
                signal = run_tests_signal(payload.get("result"))
                if signal is None:
                    continue
                if signal == "red" and not patched:
                    streak.append(sender)
                else:
                    streak = []
                patched = False
    return streak


def model_test_runs(run_dir):
    """The run-tests calls the model chose in a next run: those an act decision
    announced, the harness's baseline excepted (as STALL_STREAK tells them apart)."""
    count, reason, announced = 0, "", False
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        kind, payload = event["type"], event["payload"]
        if kind == "decision":
            reason = payload.get("text", "")
            announced = reason.startswith("act ")
        elif kind == "action":
            count += (announced and payload.get("tool") == "run-tests"
                      and "baseline:" not in reason)
            announced = False
    return count


def cmd_stall(exps):
    """Per experiment: the runs the stall rule ended, with the red test runs that
    made the streak (governor threshold 3). From 81bb517 the harness's red baseline
    is the first of them, so a run parks at the agent's second test run without an
    edit; those are counted apart. Then the test runs the model chose, over all runs."""
    for exp in exps:
        print(f"== {exp}")
        stalls = with_baseline = 0
        own = []
        for d in run_dirs(exp):
            m = metadata(d)
            own.append(model_test_runs(d))
            if ending(m) != "stall rule":
                continue
            streak = stall_streak(d)
            stalls += 1
            with_baseline += "baseline" in streak
            calls = len(next_actions(d))
            print(f"  {os.path.basename(d):20s} actions {calls:3d}  streak {', '.join(streak)}")
        print(f"  stall rule: {stalls} runs; the baseline in the streak: {with_baseline}")
        print(f"  test runs the model chose: {statistics.mean(own or [0]):.1f} per run; "
              f"none in {own.count(0)} of {len(own)} runs")


QUIET_WARNING = 30  # +quiet-warning-threshold+ in src/agent/context-compiler.lisp
NAMES_THE_BUDGET = re.compile(r"\bactions? (?:left|remain)|remaining action|limited (?:budget|actions)"
                              r"|budget (?:is )?nearly|exhausted (?:most |reading )?actions"
                              r"|\b\d+\s*/\s*\d+ actions", re.I)


def budget_stats(run_dir):
    """(the action after which the quiet run first reached QUIET_WARNING, or None;
    the actions from there to the next edit, or None; the actions taken when a
    decision's text first named the action budget, or None). From QUIET_WARNING
    quiet actions on, the view's Budget section warns (317cba7); before that commit
    the view had no Budget section, so the first figure is where it would have."""
    warned = to_edit = named = None
    quiet = index = 0
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        payload = event.get("payload") or {}
        if event.get("type") == "action":
            index += 1
            tool = payload.get("tool")
            if warned is not None and to_edit is None and tool in EDIT_TOOLS:
                to_edit = index - warned
            if tool in EDIT_TOOLS or tool == "run-tests":
                quiet = 0
            else:
                quiet += 1
                if quiet == QUIET_WARNING and warned is None:
                    warned = index
        elif event.get("type") == "decision" and named is None:
            if NAMES_THE_BUDGET.search(payload.get("text") or payload.get("hypothesis") or ""):
                named = index
    return warned, to_edit, named


def cmd_budget(exps):
    """Per run that reached QUIET_WARNING quiet actions or named the action budget:
    where the warning came, the actions to the next edit, and where the model's
    reasons first named the budget (2026-11-30-budget-view-design.md)."""
    for exp in exps:
        print(f"== {exp}")
        warned_runs = prompt = named_runs = 0
        for d in run_dirs(exp):
            if not os.path.exists(os.path.join(d, "events.jsonl")):
                continue
            m = metadata(d)
            warned, to_edit, named = budget_stats(d)
            if warned is None and named is None:
                continue
            warned_runs += warned is not None
            prompt += to_edit is not None and to_edit <= 5
            named_runs += named is not None
            print(f"  {os.path.basename(d):20s} {m['outcome']} {ending(m):15s} "
                  f"quiet {QUIET_WARNING} after {warned or '-':>3}  "
                  f"next edit {'+' + str(to_edit) if to_edit else '-':>4}  "
                  f"named the budget after {named or '-':>3}")
        print(f"  reached {QUIET_WARNING} quiet actions: {warned_runs} runs; edited within 5 actions "
              f"of it: {prompt}; reasons named the action budget: {named_runs}")


# +rerooted-read-tools+ in src/agent/environment.lisp: the tools whose path the
# environment re-roots
REROOTED_READ_TOOLS = ("fs-read-file", "fs-list-directory", "lisp-read-file", "clgrep-search",
                       "lisp-check-parens", "lisp-macroexpand")


def _components(path, root):
    """%path-components: PATH's components below ROOT (a directory ending in /)."""
    below = path[len(root):] if path.startswith(root) else path
    parts = [c for c in below.split("/") if c not in ("", ".")]
    return None if ".." in parts else parts


def _exists(root, parts):
    return bool(parts) and os.path.exists(os.path.join(root, *parts))


def rerooted_path(path, root):
    """A port of %rerooted-path (e7551a6): the path below ROOT that PATH was meant to
    name, or None. For the runs before the rule, and as a check on the runs after it
    (a path the rule left must not have its shape)."""
    parts = _components(path, root)
    if not parts or _exists(root, parts):
        return None
    if _exists(root, [parts[0] + ".asd"]):
        if len(parts) == 1:
            return "."
        if _exists(root, parts[1:]):
            return "/".join(parts[1:])
    for i in range(1, len(parts) - 1):
        if _exists(root, parts[i:]):
            return "/".join(parts[i:])
    return None


def unrooted_shape(act, root, names):
    """Why the re-root rule leaves a refused path as written. NAMES holds the names of
    the files and directories under ROOT, the run's final sandbox."""
    path = act["args"].get("path")
    if act["tool"] not in REROOTED_READ_TOOLS or not isinstance(path, str):
        return "a write, or no path"
    if rerooted_path(path, root):
        return "the rule's shape"
    parts = _components(path, root) or []
    if act["tool"] == "fs-list-directory" and _exists(root, parts):
        return "a file given to fs-list-directory"
    if path.startswith("/") and not path.startswith(root) and _exists(root, parts):
        return "absolute at /, real when read relative"
    for i in range(len(parts) - 1, 0, -1):
        if _exists(root, [parts[i] + ".asd"]) and (i == len(parts) - 1
                                                    or _exists(root, parts[i + 1:])):
            return "the system's name inside the path"
    base = parts[-1] if parts else ""
    lisp_name = (base.rsplit(".", 1)[0] if "." in base else base) + ".lisp"
    if lisp_name != base and lisp_name in names:
        return "a missing or wrong extension"
    if base in names:
        return "its name in another directory"
    return "nothing like it under the root"


def stop_gate_verdicts(run_dir):
    """The stop gate's verdicts in a run (e7551a6): each oracle result right before a
    decision that halts the run (park, give-up) or finishes it at the gate. The kind
    is green, tests, load (load-system, or cl-mcp's SYSTEM-LOAD sentinel) or other."""
    events = [json.loads(line) for line in open(os.path.join(run_dir, "events.jsonl"))]
    events = [e for e in events if e["type"] != "metric"]
    kinds = []
    for i in range(1, len(events)):
        before, event = events[i - 1], events[i]
        text = event["payload"].get("text", "") if event["type"] == "decision" else ""
        if before["type"] != "oracle_result" or not (
                text.startswith(("park", "give-up")) or "at the stop gate" in text):
            continue
        verdict = before["payload"]
        reason = str(verdict.get("reason") or "")
        if verdict.get("pass"):
            kinds.append("green")
        elif reason.startswith("load-system failed") or (
                i >= 2 and "SYSTEM-LOAD" in json.dumps(events[i - 2]["payload"])):
            kinds.append("load")
        elif re.match(r"\d+/\d+ tests failed", reason):
            kinds.append("tests")
        else:
            kinds.append("other")
    return kinds


def cmd_paths(exps):
    """Per experiment: the calls refused for a path that names nothing, the reads the
    environment re-rooted (normalized_arguments.path, e7551a6), why the rule left the
    refused ones, and the stop gate: the runs it checked as the governor halted them,
    by verdict, and the runs done at it."""
    for exp in exps:
        runs = run_dirs(exp_dir(exp))
        calls = refused = rerooted = 0
        runs_rerooted = stop_gate = 0
        shapes, gate = collections.Counter(), collections.Counter()
        for d in runs:
            acts = next_actions(d)
            calls += len(acts)
            bad = [a for a in acts if refusal_cause(a) == "bad path"]
            refused += len(bad)
            moved = sum(1 for a in acts if isinstance(a["rewrites"], dict) and "path" in a["rewrites"])
            rerooted += moved
            runs_rerooted += moved > 0
            stop_gate += ending(metadata(d)) == "done at the stop gate"
            if bad:
                root = os.path.join(d, "sandbox") + "/"
                names = {name for _, dirs, files in os.walk(root) for name in dirs + files}
                shapes.update(unrooted_shape(a, root, names) for a in bad)
            gate.update(stop_gate_verdicts(d))
        print(f"== {exp}: {len(runs)} runs, {calls} calls; paths that named nothing {refused}"
              f" ({100 * refused / max(calls, 1):.1f}%); re-rooted reads {rerooted}"
              f" in {runs_rerooted} runs; done at the stop gate {stop_gate}")
        print("   refused: " + "; ".join(f"{shape} {n}" for shape, n in shapes.most_common()))
        print(f"   stop gate verdicts: {sum(gate.values())}"
              + "".join(f"; {kind} {n}" for kind, n in gate.most_common()))


def _fix_names(exp, m):
    """The bare names of the top-level forms the PR behind run M's task changed."""
    manifest = json.load(open(os.path.join(exp_dir(exp), "manifest.json")))
    _, forms, _, _ = fix_forms(os.path.join(manifest["task_root"], m["fixture"]))
    return {_bare(f.split(" ", 1)[1]) for _, f in forms if " " in f}


def names_in(text, names):
    """The NAMES that TEXT writes as whole words. Compound names only (with -, /, *
    or +): a plain one such as shrink can be a word of the prose."""
    text = text.lower()
    return sorted(n for n in names if re.search(r"[-/*+]", n)
                  and re.search(r"(?<![\w-])" + re.escape(n) + r"(?![\w-])", text))


def give_up_reason(run_dir):
    """The text of a next run's give-up decision (the model's summary), or ""."""
    reason = ""
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        if event["type"] == "decision":
            text = event["payload"].get("text") or ""
            if text.startswith("give-up"):
                reason = text
    return reason


MAX_ACTIONS = 80  # the bench governor's action budget (tools/bench/README.md)
CITES_THE_BUDGET = re.compile(r"\b(?:within|in) (?:the )?(?:remaining |available |action )?budget"
                              r"|ran out of (?:actions|budget)|remaining actions|actions left"
                              r"|exhausted (?:the )?budget|budget (?:was |is )?exhausted"
                              r"|out of budget", re.I)


def cmd_giveup(exps):
    """Per experiment, the runs the model gave up: actions, edit calls (applied), the
    forms the PR changed that the give-up's reason names, whether it cites the action
    budget; then how many reasons name a form, how many of those runs never sent an
    edit, and how many cite the budget with 20 or more actions left."""
    for exp in exps:
        print(f"== {exp}")
        runs = naming = naming_unedited = citing = citing_early = 0
        for d in run_dirs(exp):
            m = metadata(d)
            if ending(m) != "model gave up":
                continue
            runs += 1
            reason = give_up_reason(d)
            named = names_in(reason, _fix_names(exp, m))
            cites = bool(CITES_THE_BUDGET.search(reason))
            acts = next_actions(d)
            edits = [a for a in acts if a["tool"] in EDIT_TOOLS]
            applied = sum(1 for a in edits if not a["error"])
            naming += bool(named)
            naming_unedited += bool(named) and not edits
            citing += cites
            citing_early += cites and MAX_ACTIONS - len(acts) >= 20
            print(f"  {os.path.basename(d):20s} actions {len(acts):3d}  edits {len(edits):2d} "
                  f"(applied {applied:2d})  budget {'yes' if cites else 'no ':3s}  "
                  f"names {', '.join(named[:3]) or '-'}")
        print(f"  the model gave up: {runs} runs; the reason names a form the PR changed: "
              f"{naming}; of those, never sent an edit: {naming_unedited}")
        print(f"  the reason cites the action budget: {citing}; with 20 or more actions left: "
              f"{citing_early}")


FORM_TYPE_SHORT = ("class", "package", "var", "variable", "parameter", "constant", "condition",
                   "function", "method", "generic", "macro", "struct", "structure")


def edit_refusal_cause(act, root):
    """Why cl-mcp refused the edit call ACT. ROOT is the run's sandbox, to tell
    whether the read tools' re-root rule (e7551a6) would take its path."""
    error, args = act["error"], act["args"]
    path = args.get("file_path") or args.get("path") or ""
    if "Read not permitted" in error or "does not exist" in error:
        where = "outside the root" if "Read not permitted" in error else "that names nothing"
        return (f"a path {where}, one the read rule re-roots" if rerooted_path(path, root)
                else f"a path {where}")
    if "must be relative to the project root" in error:
        return "fs-write-file with an absolute path"
    if "Cannot overwrite existing" in error:
        return "fs-write-file over a .lisp file"
    # not a bare "required": a "not found" error lists the file's forms, and a name
    # such as call-layout-required-count would match
    if re.search(r"\b(is|are) required\b", error):
        return "a required argument missing (file_path, old_text ...)"
    if "old_text not found" in error:
        return "old_text not found"
    if "not found in" in error:
        return ("form_type written short (class for defclass ...)"
                if (args.get("form_type") or "").lower() in FORM_TYPE_SHORT
                else "no form of that name")
    if "Multiple matches" in error:
        return "several forms of that name"
    if "must be the complete" in error or "exactly one top-level form" in error:
        return "content not one whole form"
    if re.search(r"Unterminated|Unbalanced|closes \d+ (more|fewer)|malformed|parse error", error):
        return "content that does not balance"
    return "other: " + error[:60]


def cmd_edits(exps):
    """Per experiment: the edit calls sent and applied, and the refused ones by cause."""
    for exp in exps:
        sent = applied = 0
        causes = collections.Counter()
        for d in run_dirs(exp):
            root = os.path.join(d, "sandbox") + "/"
            for act in next_actions(d):
                if act["tool"] not in EDIT_TOOLS:
                    continue
                sent += 1
                if act["error"]:
                    causes[edit_refusal_cause(act, root)] += 1
                else:
                    applied += 1
        print(f"== {exp}: edit calls {sent}, applied {applied} "
              f"({100 * applied / max(sent, 1):.0f}%)")
        for cause, n in causes.most_common():
            print(f"   {n:4d}  {cause}")


PROBE_MARKER = "cl-harness: spectrum probe"


def probe_report(run_dir):
    """(the probe's 1-based action index, its report or None) in a next run's
    events.jsonl, or (None, None) when the probe never ran (Phase 3a)."""
    index, pending = 0, False
    for line in open(os.path.join(run_dir, "events.jsonl")):
        event = json.loads(line)
        kind, payload = event["type"], event["payload"]
        if kind == "action":
            index += 1
            code = (payload.get("arguments") or {}).get("code") or ""
            pending = payload.get("tool") == "repl-eval" and PROBE_MARKER in code
        elif kind == "observation" and pending:
            result = payload.get("result") or {}
            report = None
            for out in (result.get("stdout") or "").splitlines():
                if out.startswith('{"spectrum":'):
                    report = json.loads(out)
            return index, report
    return None, None


def _head_name(head):
    """The name a form's first line defines: "(defclass foo ()" -> "foo"."""
    parts = head.lower().split()
    return parts[1].strip("()") if len(parts) > 1 else ""


def _bare(name):
    name = name.strip().lower()
    return "setf" if name.startswith("(setf ") else name.split(":")[-1]


def cmd_probe(exp):
    """Per run: the probe's action index; what it gave (suspects, an error, or
    nothing because it never ran); the rank of the PR's first fix form among the
    suspects, or whether a missing name's mention points at one; whether the
    model later read or edited a suspect by name."""
    manifest = json.load(open(os.path.join(exp_dir(exp), "manifest.json")))
    states, positions, right, named = collections.Counter(), [], 0, 0
    for d in run_dirs(exp):
        m = metadata(d)
        _, forms, _, _ = fix_forms(os.path.join(manifest["task_root"], m["fixture"]))
        fix = {f.split(" ", 1)[1].lower() for _, f in forms if " " in f}
        index, report = probe_report(d)
        rank, mention, used = None, False, False
        if index is None:
            state = "never ran"
        elif report is None:
            state = "no report"
        elif report.get("error"):
            state = "error: " + report["error"]
        else:
            suspects = report.get("suspects") or []
            state = "suspects" if suspects or report.get("mentions") else "empty"
            ranks = [i + 1 for i, s in enumerate(suspects) if _bare(s["name"]) in fix]
            rank = min(ranks) if ranks else None
            mention = any(_head_name(form.get("head") or "") in fix
                          for item in report.get("mentions") or []
                          for form in item.get("forms") or [])
            names = {_bare(s["name"]) for s in suspects[:8]}
            for act in actions(d)[index:]:
                pattern = (act["args"].get("name_pattern") or "").lower().strip("^$")
                form = (act["args"].get("form_name") or "").lower()
                if (pattern and any(n and n in pattern for n in names)) or form in names:
                    used = True
                    break
            right += bool((rank and rank <= 5) or mention)
            named += used
        states[state] += 1
        if index is not None:
            positions.append(index)
        print(f"  {os.path.basename(d):20s} {m['outcome']} probe at "
              f"{index if index is not None else '-':>3}  {state:40s} "
              f"fix rank {rank or '-':>2}  mention {'yes' if mention else 'no ':3s}  "
              f"named after {'yes' if used else 'no'}")
    with_suspects = states["suspects"]
    print(f"== {exp}: " + ", ".join(f"{state} {n}" for state, n in states.most_common()))
    if positions:
        print(f"   probe at action {min(positions)}-{max(positions)}, "
              f"median {statistics.median(positions):g}")
    print(f"   suspects right (fix form top 5, or a mention at one): {right} of "
          f"{with_suspects}; the model named a suspect afterwards in {named}")


def main(argv):
    if len(argv) < 2:
        sys.exit(__doc__)
    command, args = argv[1], argv[2:]
    if command == "compare" and len(args) == 2:
        cmd_compare(*args)
    elif command == "evidence" and len(args) == 1:
        cmd_evidence(args[0])
    elif command == "probe" and len(args) == 1:
        cmd_probe(args[0])
    elif command in ("endings", "refusals", "repeats", "reads", "quiet", "budget", "paths",
                     "stall", "giveup", "edits") and args:
        globals()["cmd_" + command](args)
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main(sys.argv)
