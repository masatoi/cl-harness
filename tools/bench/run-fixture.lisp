;;;; tools/bench/run-fixture.lisp — run ONE benchmark mission under ONE dial.
;;;;
;;;; The committed successor of the July sweep drivers, which lived in /tmp and
;;;; were lost with every event log they wrote. One standalone process per
;;;; mission: never run this under cl-mcp repl-eval, where the worker pool is
;;;; disabled and the clean gate becomes nominal.
;;;;
;;;; Required env:
;;;;   CLH_BENCH_FIXTURE    absolute path of a benchmarks/NNN-* task directory
;;;;   CLH_BENCH_DIAL       legacy | scripted | guided | template
;;;;   CLH_BENCH_RUN_DIR    output directory for this run (created)
;;;;   CL_HARNESS_LLM_BASE_URL / CL_HARNESS_LLM_API_KEY / CL_HARNESS_LLM_MODEL
;;;; Optional env:
;;;;   CLH_CL_MCP_DIR       pin cl-mcp to this source tree, server and workers
;;;;   CLH_CL_SPEC_DIR      pin cl-spec the same way (same CL_SOURCE_REGISTRY)
;;;;   CLH_BENCH_HINT       "1": append every src/*.lisp to the system prompt
;;;;                        (the July scripted protocol: scripted cannot read)
;;;;   CLH_BENCH_ACCEPTANCE "tests" (default) or "contracts": with contracts the
;;;;                        gates judge tests AND the task's cl-spec contracts
;;;;                        (tool group on, contract files frozen, digest
;;;;                        baseline captured before the mission); next dials only
;;;;   CLH_BENCH_REPETITION, CLH_BENCH_HARNESS_SHA, CLH_BENCH_CL_MCP_SHA,
;;;;   CLH_BENCH_CL_SPEC_SHA  recorded in metadata.json only
;;;; A task with "contracts" is also graded after the mission, independently:
;;;; tests/ and specs/ restored from the fixture, a fresh cl-mcp, the contracts
;;;; under the mission seed and a hidden one (grade_* and
;;;; silent_wrong_completion in metadata.json).
;;;;
;;;; Writes into CLH_BENCH_RUN_DIR: metadata.json, events.jsonl (next dials) or
;;;; transcript.jsonl (legacy), diff.patch, and the sandbox/ working copy.
;;;; Exit status: 0 DONE/PASSED, 1 any other outcome, 2 usage/runner error.

;;;; Mined PR tasks (task.json "acceptance-tests", tools/tasks/mine_pr.py):
;;;; CLH_BENCH_FIXTURE may name such a task directory. The hint shows the
;;;; task's scope (the files its fix touched) instead of every src/*.lisp, and
;;;; the grade runs the whole suite and the acceptance tests (scoped) on a
;;;; copy with tests/ restored (grade_acceptance_*, task_kind "pr").

(require :asdf)
(asdf:load-system :cl-harness)
(asdf:load-system :cl-harness-next)

(defpackage #:clh-bench-run
  (:use #:cl))

(in-package #:clh-bench-run)

;; A standalone run must never wait in the debugger: an error outside the
;; mission's own handler would otherwise hang until the sweep's wall-clock
;; limit (sweep.sh then records the run as a runner crash).
(setf sb-ext:*invoke-debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&run-fixture: fatal: ~A~%" condition)
        (uiop:quit 2)))

(defun env (name &optional (default nil default-p))
  "The non-empty value of environment variable NAME, DEFAULT, or a usage exit."
  (or (uiop:getenvp name)
      (if default-p
          default
          (uiop:die 2 "run-fixture: environment variable ~A is required" name))))

(defparameter *dials* '("legacy" "scripted" "guided" "template"))

(defparameter *fixture* (uiop:ensure-directory-pathname (env "CLH_BENCH_FIXTURE")))

(defparameter *dial* (string-downcase (env "CLH_BENCH_DIAL")))

(defparameter *run-dir* (uiop:ensure-directory-pathname (env "CLH_BENCH_RUN_DIR")))

(defparameter *hint-p* (equal (env "CLH_BENCH_HINT" "") "1"))

(defparameter *acceptance* (string-downcase (env "CLH_BENCH_ACCEPTANCE" "tests"))
  "tests: the gates judge the test suite (the July protocol). contracts: the
gates judge tests AND the task's cl-spec contracts (cl-spec oracle design).")

(defparameter *legacy-budget* (string-downcase (env "CLH_BENCH_LEGACY_BUDGET" "july"))
  "july: legacy runs under the run-config defaults of the July fixture benchmark
(20 turns, history compacted past 4000 tokens). matched: legacy's limits sized
to the next dials' governor (80 actions), for multi-file real tasks, where 20
turns ran out before the first edit in every 2026-11-29 pilot run.")

(defparameter *json-mode* (string-downcase (env "CLH_BENCH_JSON_MODE" "off"))
  "on: the guided and scripted dials' provider asks the endpoint for a JSON object
(response_format json_object), since every reply they read is one action.
Phase 2 P2b: 3 of 10 guided runs ended on three prose replies in a row, each a
sentence announcing a step it never emitted; on two of those prompts, rebuilt
from the event log, 12 of 12 samples were valid actions under json_object and 6
of 16 without it. off: the server's unconstrained output (the July protocol).")

(unless (member *legacy-budget* '("july" "matched") :test #'string=)
  (uiop:die 2 "run-fixture: CLH_BENCH_LEGACY_BUDGET must be july or matched, not ~S"
            *legacy-budget*))

(unless (member *json-mode* '("on" "off") :test #'string=)
  (uiop:die 2 "run-fixture: CLH_BENCH_JSON_MODE must be on or off, not ~S" *json-mode*))

(when (and (string= *json-mode* "on") (not (member *dial* '("guided" "scripted") :test #'string=)))
  (uiop:die 2 "run-fixture: CLH_BENCH_JSON_MODE=on is for the guided and scripted dials, not ~S"
            *dial*))

(unless (member *acceptance* '("tests" "contracts") :test #'string=)
  (uiop:die 2 "run-fixture: CLH_BENCH_ACCEPTANCE must be tests or contracts, not ~S"
            *acceptance*))

(defparameter +hidden-grade-seed+ "7919"
  "A second contract seed used only by the post-mission grader, never shown
to the agent: a fix that only defeats the counterexamples it saw fails here.")

(unless (member *dial* *dials* :test #'string=)
  (uiop:die 2 "run-fixture: unknown CLH_BENCH_DIAL ~S (one of ~{~A~^, ~})" *dial* *dials*))

(defun read-task ()
  "The fixture's task.json as a hash-table."
  (let ((path (merge-pathnames "task.json" *fixture*)))
    (unless (probe-file path)
      (uiop:die 2 "run-fixture: no task.json in ~A" *fixture*))
    (cl-harness/src/agent/json:parse-json (uiop:read-file-string path))))

(defparameter *task* (read-task))

(defun task (key)
  "Required string field KEY of the task."
  (or (gethash key *task*)
      (uiop:die 2 "run-fixture: task.json lacks ~S" key)))

(defparameter *sandbox* (merge-pathnames "sandbox/" *run-dir*))

(defparameter *fixture-tree*
  (uiop:ensure-directory-pathname (merge-pathnames (task "fixture-dir") *fixture*)))

(defparameter *contracts* (gethash "contracts" *task*)
  "The task's cl-spec contracts (hash-table), or NIL.")

(defparameter *acceptance-tests* (gethash "acceptance-tests" *task*)
  "A mined PR task's acceptance tests (qualified deftest names, tools/tasks/
mine_pr.py), or NIL. Graded after the mission alongside the whole suite.")

(when (and (string= *acceptance* "contracts") (null *contracts*))
  (uiop:die 2 "run-fixture: CLH_BENCH_ACCEPTANCE=contracts needs a task with \"contracts\""))

(when (and (string= *acceptance* "contracts") (string= *dial* "legacy"))
  (uiop:die 2 "run-fixture: the legacy dial has no oracle layer; contracts acceptance is next-only"))

(defun contract (key &optional default)
  (gethash key *contracts* default))

(defparameter *acceptance-fn*
  (when (string= *acceptance* "contracts")
    (cl-harness-agent:contract-acceptance
     :spec-system (contract "spec-system") :functions (contract "functions")
     :properties (contract "properties") :seed (contract "seed" "42")
     :trials (contract "trials" 100)))
  "The policies' :ACCEPTANCE-ORACLES-FN under contracts acceptance, else NIL.")

(defun prepare-sandbox ()
  "Copy the fixture tree to a fresh RUN-DIR/sandbox/."
  (ensure-directories-exist *run-dir*)
  (uiop:delete-directory-tree *sandbox* :validate t :if-does-not-exist :ignore)
  (uiop:run-program (list "cp" "-a" (uiop:native-namestring *fixture-tree*)
                          (string-right-trim "/" (uiop:native-namestring *sandbox*)))
                    :output t :error-output t))

;;; --- cl-mcp command -----------------------------------------------------------

(defparameter +stdio-base+
  '("ros" "run" "-s" "cl-mcp" "-e" "(cl-mcp:run :transport :stdio)"))

(defun pinned-directories ()
  "Pinned source trees (cl-mcp, cl-spec) given through the environment."
  (remove nil (list (env "CLH_CL_MCP_DIR" nil) (env "CLH_CL_SPEC_DIR" nil))))

(defun mcp-command ()
  "Argv that spawns the stdio cl-mcp server. Pins go through CL_SOURCE_REGISTRY
because the pool's worker processes inherit the server's environment but not its
ASDF state; the source registry is searched before the local-projects searchers."
  (let ((dirs (pinned-directories)))
    (if dirs
        (list* "env"
               (format nil "CL_SOURCE_REGISTRY=(:source-registry~{ (:directory ~S)~} ~
:inherit-configuration)"
                       (mapcar (lambda (d)
                                 (uiop:native-namestring (uiop:ensure-directory-pathname d)))
                               dirs))
               +stdio-base+)
        +stdio-base+)))

;;; --- LLM ------------------------------------------------------------------------

(defun thinking-off ()
  "extra_body that disables Qwen-style thinking (chat_template_kwargs)."
  (let ((ctk (make-hash-table :test 'equal))
        (top (make-hash-table :test 'equal)))
    (setf (gethash "enable_thinking" ctk) 'yason:false
          (gethash "chat_template_kwargs" top) ctk)
    top))

(defvar *llm-calls* 0)

(defvar *llm-seconds* 0)

(defparameter *dry-run-p* (equal (env "CLH_BENCH_DRY_RUN" "") "1")
  "When true, no LLM is called: every model call answers a give-up action, so
the plumbing (environment, tool groups, contract baseline, gates, grading)
can be exercised without the endpoint.")

(defparameter +dry-run-replies+
  '("{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"dry run: claim a fix\"}"
    "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"dry run: no model\"}")
  "A dry run first claims a fix (driving the mandatory gate, contracts
included) and then gives up.")

(defun counted (fn)
  "FN wrapped to count calls and wall-clock seconds spent in it (or, in a dry
run, replaced by a constant give-up reply)."
  (lambda (&rest args)
    (let ((start (get-internal-real-time)))
      (unwind-protect (if *dry-run-p*
                          (if (zerop *llm-calls*)
                              (first +dry-run-replies+)
                              (second +dry-run-replies+))
                          (apply fn args))
        (incf *llm-calls*)
        (incf *llm-seconds* (/ (- (get-internal-real-time) start)
                               internal-time-units-per-second))))))

(defun next-provider (max-tokens)
  "The next dials' provider: thinking off and, under *JSON-MODE* on, a
response_format that asks for one JSON object."
  (let ((extra-body (thinking-off)))
    (when (string= *json-mode* "on")
      (let ((format (make-hash-table :test 'equal)))
        (setf (gethash "type" format) "json_object"
              (gethash "response_format" extra-body) format)))
    (cl-harness-agent:make-openai-provider
     :base-url (env "CL_HARNESS_LLM_BASE_URL")
     :api-key (env "CL_HARNESS_LLM_API_KEY")
     :model (env "CL_HARNESS_LLM_MODEL")
     :max-tokens max-tokens
     :extra-body extra-body)))

;;; --- source hint (scripted protocol) ---------------------------------------------

(defun source-files ()
  "Sandbox-relative names of every src/*.lisp, sorted."
  (let ((root (truename *sandbox*)))
    (sort (mapcar (lambda (p) (uiop:native-namestring (uiop:enough-pathname p root)))
                  (directory (merge-pathnames "src/*.lisp" root)))
          #'string<)))

(defun hint-files ()
  "Sandbox-relative files the hint shows: a mined PR task's scope (the files
its fix touched; a real project's whole src/ does not fit a prompt), else
every src/*.lisp."
  (or (gethash "scope" *task*) (source-files)))

(defun source-hint ()
  "The HINT-FILES in full, under the project root (the July 'src/*.lisp 全文'
hint for scripted, whose loop has no read step)."
  (with-output-to-string (s)
    (format s "~2%Project root: ~A~%Source files (current contents):~%"
            (uiop:native-namestring *sandbox*))
    (dolist (rel (hint-files))
      (let ((path (merge-pathnames rel *sandbox*)))
        (when (probe-file path)
          (format s "~%;;; file: ~A~%~A~%" (uiop:native-namestring path)
                  (uiop:read-file-string path)))))))

;;; --- next dials ------------------------------------------------------------------

(defun prompt-with-hint (base)
  (if *hint-p* (concatenate 'string base (source-hint)) base))

(defun make-policy (provider)
  (let ((system (task "system"))
        (test-system (task "test-system")))
    (cond
      ((string= *dial* "guided")
       (make-instance 'cl-harness-next:guided-policy
                      :system system :test-system test-system
                      :step-fn (counted (cl-harness-next:make-judge-fn
                                         provider
                                         :system-prompt (prompt-with-hint
                                                         cl-harness-next:+guided-system-prompt+)))
                      :acceptance-oracles-fn *acceptance-fn*
                      :clear-fasls t))
      ((string= *dial* "scripted")
       (make-instance 'cl-harness-next:scripted-fix-policy
                      :system system :test-system test-system
                      :diagnose-fn (counted (cl-harness-next:make-judge-fn
                                             provider
                                             :system-prompt
                                             (prompt-with-hint
                                              cl-harness-next:+scripted-fix-system-prompt+)))
                      :acceptance-oracles-fn *acceptance-fn*
                      :clear-fasls t))
      (t
       (make-instance 'cl-harness/src/agent/template-policy:template-fix-policy
                      :system system :test-system test-system :goal (task "issue")
                      :snippet-fn (counted (cl-harness/src/agent/judge:make-snippet-fn provider))
                      :dispatch-fn (counted
                                    (cl-harness/src/agent/judge:make-judge-fn
                                     provider
                                     :system-prompt
                                     cl-harness/src/agent/template-dispatch:+dispatch-system-prompt+))
                      :source-files (source-files)
                      :acceptance-oracles-fn *acceptance-fn*
                      :clear-fasls t :k 3)))))

(defun make-governor ()
  (if (string= *dial* "template")
      ;; the template FSM's own K + park bounds futility (July protocol)
      (make-instance 'cl-harness-next:governor :max-actions 300
                     :max-consecutive-failed-patches nil
                     :max-stalled-verify-cycles nil
                     :max-consecutive-identical-actions nil)
      (make-instance 'cl-harness-next:governor :max-actions 80
                     :max-consecutive-failed-patches 4
                     :max-consecutive-identical-actions 5)))

(defun run-next ()
  "Run the mission under a next dial. Returns (values status reason)."
  (let ((provider (next-provider (if (string= *dial* "template") 2048 8192)))
        (mission (make-instance 'cl-harness-next:mission
                                 :id (format nil "~A-~A-r~A" (task "id") *dial*
                                             (env "CLH_BENCH_REPETITION" "1"))
                                 :goal (task "issue")
                                 :acceptance-criteria
                                 (list (format nil "~A is green" (task "test-system")))
                                 :log-path (merge-pathnames "events.jsonl" *run-dir*)))
        (queue (make-instance 'cl-harness-next:mission-queue)))
    (cl-harness-next:enqueue-mission queue mission)
    (cl-harness-next:run-mission
     mission queue
     :environment-factory (lambda (m log)
                            (declare (ignore m))
                            (let ((environment
                                    (cl-harness-next:make-cl-mcp-environment
                                     :command (mcp-command) :condition :runtime-native
                                     :event-log log :request-timeout 600
                                     :tool-groups (and *acceptance-fn* '("cl-spec"))
                                     :project-root (uiop:native-namestring *sandbox*)
                                     :protected-paths (and *acceptance-fn*
                                                           (contract "protected")))))
                              ;; Digests the final gate compares against, and the
                              ;; starting counterexamples in the agent's first view.
                              (when *acceptance-fn*
                                (cl-harness-agent:capture-contract-baseline
                                 (first (funcall *acceptance-fn* :incremental))
                                 environment))
                              environment))
     :policy-factory (lambda (m) (declare (ignore m)) (make-policy provider))
     :governor-factory (lambda (m) (declare (ignore m)) (make-governor))
     :max-steps (if (string= *dial* "template") 300 150))))

;;; --- legacy ----------------------------------------------------------------------

(defvar *legacy-state* nil)

(defun legacy-limits ()
  "The legacy run's limits under *LEGACY-BUDGET*. matched gives as many tool
calls as the next governor's 80 actions, a patch budget a multi-site fix can
use, 25 minutes of wall clock (it stops itself, graded, before the sweep's
30-minute kill), the next governor's 4 consecutive failed patches, and a
history kept to 16000 tokens before compaction (the served model takes 262144)."
  (if (string= *legacy-budget* "matched")
      (make-instance 'cl-harness/src/config:run-limits
                     :max-turns 80 :max-tool-calls 80 :max-patches 20 :max-read-files 80
                     :max-repl-evals 40 :max-wall-clock-seconds 1500
                     :max-action-parse-errors 3 :max-consecutive-failed-patches 4
                     :max-stalled-verify-cycles 3 :max-context-tokens 16000)
      (cl-harness/src/config:make-default-limits)))

(defun run-legacy ()
  "Run the legacy fix loop (generic-mcp, the May/July protocol). Returns
(values status reason)."
  (let ((provider (cl-harness:make-openai-provider
                    :base-url (env "CL_HARNESS_LLM_BASE_URL")
                    :api-key (env "CL_HARNESS_LLM_API_KEY")
                    :model (env "CL_HARNESS_LLM_MODEL")
                    :temperature 0.0 :max-tokens 4096 :extra-body (thinking-off)))
        (client (cl-harness/src/mcp-resolve:resolve-and-build-mcp-client
                  :mcp-command (mcp-command) :client-name "cl-harness-bench"
                  :client-version "0.4.0"))
        (config (cl-harness:make-run-config
                  :project-root *sandbox* :system (task "system")
                  :test-system (task "test-system") :issue (task "issue")
                  :condition :generic-mcp :limits (legacy-limits)))
        (logger (cl-harness:open-run-logger (merge-pathnames "transcript.jsonl" *run-dir*))))
    (unwind-protect
         (let ((state (cl-harness:run-agent config provider client
                                            (cl-harness:make-tool-policy :generic-mcp)
                                            logger :clean-verify-p t)))
           (setf *legacy-state* state)
           (values (cl-harness:agent-state-status state)
                   (let ((limit (cl-harness:agent-state-limit-hit state)))
                     (if limit (format nil "limit ~(~A~)" limit) ""))))
      (cl-harness:close-run-logger logger)
      (cl-harness:close-mcp-client client))))

;;; --- evidence --------------------------------------------------------------------

(defun scan-events ()
  "(values action-count clean-gate-green-p last-clean-reason) from events.jsonl."
  (let ((path (merge-pathnames "events.jsonl" *run-dir*))
        (actions 0) (clean-green nil) (clean-reason nil))
    (when (probe-file path)
      (with-open-file (in path)
        (loop for line = (read-line in nil nil)
              while line
              do (let* ((event (handler-case (cl-harness/src/agent/json:parse-json line)
                                (error () nil)))
                        (type (and (hash-table-p event) (gethash "type" event)))
                        (payload (and (hash-table-p event) (gethash "payload" event))))
                   (cond
                     ((equal type "action") (incf actions))
                     ((and (equal type "oracle_result") (hash-table-p payload)
                           (equal (gethash "oracle" payload) "clean-verification"))
                      (setf clean-green (and (gethash "pass" payload) t)
                            clean-reason (gethash "reason" payload))))))))
    (values actions clean-green clean-reason)))

(defun run-acceptance-tests (environment)
  "(values PASS-P REASON) of the task's acceptance tests, scoped, through
ENVIRONMENT. A pass needs verdict pass, failed 0 and a test per name."
  (handler-case
      (let* ((result (cl-harness-agent:perform-action
                      environment "run-tests"
                      (alexandria:plist-hash-table
                       (list "system" (task "test-system") "tests" *acceptance-tests*
                             "timeout_seconds" 600)
                       :test #'equal)))
             (verdict (gethash "verdict" result))
             (passed (gethash "passed" result))
             (failed (gethash "failed" result)))
        (values (and (equal verdict "pass") (eql failed 0) (integerp passed)
                     (>= passed (length *acceptance-tests*)))
                (format nil "acceptance: verdict ~A, passed ~A, failed ~A" verdict passed failed)))
    (error (e) (values nil (format nil "acceptance: ~A" e)))))

(defun graded-pass-p (graded)
  "True when the independent GRADE says the task is solved: its contracts
verify (a contract task; the Phase 1.5 definition), or its whole suite and
its acceptance tests pass (a mined PR task)."
  (if *contracts*
      (getf graded :contracts)
      (and (getf graded :tests) (getf graded :acceptance))))

(defun grade-columns (graded done)
  "The metadata.json columns of the independent grade, as a plist. GRADED is
what GRADE returned: its plist, NIL for a task with nothing to grade, or
(:grade-error TEXT) when grading itself failed; DONE is true when the mission
finished. A grade that could not be taken says nothing of the run: it is
recorded as grade_error with every other grade column null, and it is no
silent wrong completion (PR #14 review, finding 15)."
  (let* ((grade-error (getf graded :grade-error))
         (taken (and (null grade-error) graded)))
    (list "grade_error" (or grade-error :null)
          ;; the .asd files the grade copy put back from the fixture, the ones
          ;; the agent added that it took out, and the ones the agent changed
          ;; or added that the task's scope kept
          "grade_asd_restored" (if taken (coerce (getf taken :asd-restored) 'vector) :null)
          "grade_asd_removed" (if taken (coerce (getf taken :asd-removed) 'vector) :null)
          "grade_asd_kept" (if taken (coerce (getf taken :asd-kept) 'vector) :null)
          "grade_tests_green" (if taken (or (getf taken :tests) 'yason:false) :null)
          "grade_tests_reason" (or (getf taken :tests-reason) :null)
          "grade_acceptance_green" (if (and taken *acceptance-tests*)
                                       (or (getf taken :acceptance) 'yason:false)
                                       :null)
          "grade_acceptance_reason" (or (getf taken :acceptance-reason) :null)
          "grade_contracts_verified" (if (and taken *contracts*)
                                         (or (getf taken :contracts) 'yason:false)
                                         :null)
          "grade_contracts_reason" (or (getf taken :contracts-reason) :null)
          "grade_hidden_seed" (if *contracts* +hidden-grade-seed+ :null)
          ;; finished, yet the independent grade says unsolved (a contract
          ;; still fails; a PR task's suite or acceptance tests fail on
          ;; restored tests): the wrong completion the mission's own gate did
          ;; not see. Unknown when the grade could not be taken.
          "silent_wrong_completion" (cond (grade-error :null)
                                          ((and done taken (not (graded-pass-p taken))) t)
                                          (t 'yason:false)))))

(defun prepare-grade-copy (work)
  "Copy the final sandbox to WORK, a directory, and put the task's judges back
from the fixture: tests/, specs/, the task's judge-paths, and every .asd of the
fixture tree, since the .asd decides what <system>/tests and <system>/specs
load: an agent's .asd could point them past the restored judges (PR #14
review). An .asd the agent added is taken out: under another directory it can
shadow the fixture's own, since cl-mcp finds a system's <name>.asd anywhere under
the root (PR #14 re-review). An .asd the task's scope lists is the fix's to
change or add, and is kept. Returns a plist: :asd-restored, the .asd files
(relative to the tree) put back because the agent changed or deleted them,
:asd-removed, those it added, and :asd-kept, those it changed or added that the
scope kept."
  (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)
  (uiop:run-program (list "cp" "-a" (uiop:native-namestring *sandbox*)
                          (string-right-trim "/" (uiop:native-namestring work))))
  ;; a mined task lists its judges (cl-spec keeps tests.lisp and specs.lisp
  ;; at the root); directories end in a slash
  (dolist (judge (remove-duplicates (append '("tests/" "specs/") (gethash "judge-paths" *task*))
                                    :test #'equal))
    (let ((original (merge-pathnames judge *fixture-tree*))
          (copy (merge-pathnames judge work)))
      (cond ((uiop:directory-exists-p original)
             (uiop:delete-directory-tree copy :validate t :if-does-not-exist :ignore)
             (uiop:run-program (list "cp" "-a" (uiop:native-namestring original)
                                     (string-right-trim "/" (uiop:native-namestring copy)))))
            ((probe-file original)
             (uiop:run-program (list "cp" "-a" (uiop:native-namestring original)
                                     (uiop:native-namestring copy)))))))
  (let ((scope (gethash "scope" *task*))
        (restored '())
        (kept '())
        (removed '()))
    (dolist (original (uiop:directory* (merge-pathnames "**/*.asd" *fixture-tree*)))
      (let* ((name (uiop:native-namestring (uiop:enough-pathname original *fixture-tree*)))
             (copy (merge-pathnames name work)))
        (unless (and (probe-file copy)
                     (string= (uiop:read-file-string original) (uiop:read-file-string copy)))
          (cond ((member name scope :test #'string=)
                 (push name kept))
                (t
                 (uiop:copy-file original (ensure-directories-exist copy))
                 (push name restored))))))
    (dolist (copy (uiop:directory* (merge-pathnames "**/*.asd" work)))
      (let ((name (uiop:native-namestring (uiop:enough-pathname copy work))))
        (unless (probe-file (merge-pathnames name *fixture-tree*))
          (cond ((member name scope :test #'string=)
                 (push name kept))
                (t
                 (delete-file copy)
                 (push name removed))))))
    (list :asd-restored (sort restored #'string<) :asd-kept (sort kept #'string<)
          :asd-removed (sort removed #'string<))))

(defun grade ()
  "Grade the final sandbox independently (cl-mcp design 2026-10-23 §6): on a
copy whose tests/, specs/ and .asd files are restored from the fixture
(PREPARE-GRADE-COPY) — the agent's edits to its judges do not count — in a
fresh cl-mcp. Returns a plist of PREPARE-GRADE-COPY's :asd-restored,
:asd-removed and :asd-kept, and :tests / :tests-reason (the whole suite); for a mined PR task
also :acceptance / :acceptance-reason (its acceptance tests, scoped); for a
task with contracts also :contracts / :contracts-reason checked under the
mission seed AND +HIDDEN-GRADE-SEED+."
  (let* ((work (merge-pathnames "grade/" *run-dir*))
         (copied (prepare-grade-copy work)))
    (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring work) 1)
    (let ((environment (cl-harness-agent:make-cl-mcp-environment
                        :command (mcp-command) :request-timeout 600
                        :tool-groups (and *contracts* '("cl-spec")))))
      (unwind-protect
           (let ((tests (cl-harness-agent:evaluate
                         (make-instance 'cl-harness-agent:verification-oracle
                                        :system (task "system") :test-system (task "test-system")
                                        :mode :incremental :clear-fasls t)
                         environment)))
             (append
              copied
              (list :tests (cl-harness-agent:verdict-pass-p tests)
                    :tests-reason (cl-harness-agent:verdict-reason tests))
              (when *acceptance-tests*
                (multiple-value-bind (pass reason) (run-acceptance-tests environment)
                  (list :acceptance pass :acceptance-reason reason)))
              (when *contracts*
                (let ((verdicts
                        (mapcar (lambda (seed)
                                  (cl-harness-agent:evaluate
                                   (make-instance 'cl-harness-agent:spec-oracle
                                                  :spec-system (contract "spec-system")
                                                  :functions (contract "functions")
                                                  :properties (contract "properties")
                                                  :seed seed :trials (contract "trials" 100))
                                   environment))
                                (list (contract "seed" "42") +hidden-grade-seed+))))
                  (list :contracts (every #'cl-harness-agent:verdict-pass-p verdicts)
                        :contracts-reason (format nil "~{~A~^ | ~}"
                                                  (mapcar #'cl-harness-agent:verdict-reason
                                                          verdicts)))))))
        (cl-harness-agent:environment-close environment)
        (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring *sandbox*) 1)))))

(defun write-diff ()
  (let ((text (uiop:run-program (list "diff" "-ruN"
                                      (string-right-trim "/" (uiop:native-namestring
                                                              *fixture-tree*))
                                      (string-right-trim "/" (uiop:native-namestring
                                                              *sandbox*)))
                                :output :string :ignore-error-status t)))
    (with-open-file (out (merge-pathnames "diff.patch" *run-dir*)
                         :direction :output :if-exists :supersede)
      (write-string text out))
    (length text)))

(defun outcome-code (status)
  "D done/passed, P parked/limit, F gave up/failed, E runner error."
  (case status
    ((:done :passed) "D")
    ((:parked :limit-exhausted) "P")
    ((:error) "E")
    (t "F")))

(defun write-metadata (&rest plists)
  "Write PLISTS, appended, as RUN-DIR/metadata.json."
  (with-open-file (out (merge-pathnames "metadata.json" *run-dir*)
                       :direction :output :if-exists :supersede)
    (yason:encode (alexandria:plist-hash-table (apply #'append plists) :test #'equal) out)
    (terpri out)))

(defun iso-now ()
  (local-time:format-timestring nil (local-time:now)
                                :format local-time:+iso-8601-format+))

(defun main ()
  (prepare-sandbox)
  ;; the stdio child resolves relative paths against this
  (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring *sandbox*) 1)
  (let ((started (iso-now))
        (t0 (get-internal-real-time))
        status reason error-text)
    (handler-case
        (multiple-value-setq (status reason)
          (if (string= *dial* "legacy") (run-legacy) (run-next)))
      (error (e)
        (setf status :error error-text (princ-to-string e))))
    (let ((elapsed (float (/ (- (get-internal-real-time) t0)
                             internal-time-units-per-second))))
      (multiple-value-bind (actions clean-green clean-reason) (scan-events)
        (let ((done (member status '(:done :passed)))
              (legacy (string= *dial* "legacy"))
              (graded (when (or *contracts* *acceptance-tests*)
                        (handler-case (grade)
                          (error (e) (list :grade-error (princ-to-string e)))))))
          (write-metadata
           (list "fixture" (task "id") "dial" *dial* "hint" (if *hint-p* t 'yason:false)
                 "repetition" (parse-integer (env "CLH_BENCH_REPETITION" "1"))
                 "status" (string-downcase (princ-to-string status))
                 "outcome" (outcome-code status)
                 "reason" (or error-text (and reason (princ-to-string reason)) "")
                 "started_at" started "finished_at" (iso-now)
                 "elapsed_s" elapsed
                 "actions" (if legacy
                               (and *legacy-state*
                                    (cl-harness:agent-state-tool-call-count *legacy-state*))
                               actions)
                 "llm_calls" (if legacy
                                 (and *legacy-state* (cl-harness:agent-state-turn *legacy-state*))
                                 *llm-calls*)
                 "llm_seconds" (float *llm-seconds*)
                 "tokens" (and legacy *legacy-state*
                               (cl-harness:agent-state-token-total *legacy-state*))
                 "clean_gate_green" (if legacy :null (or clean-green 'yason:false))
                 "clean_gate_reason" (or clean-reason :null)
                 ;; I3 audit: a next DONE must carry a green clean-verification
                 "integrity_violation" (if (and done (not legacy) (not clean-green))
                                           t 'yason:false)
                 "acceptance" *acceptance*
                 "legacy_budget" (if legacy *legacy-budget* :null)
                 "json_mode" (if legacy :null *json-mode*)
                 "task_kind" (cond (*acceptance-tests* "pr") (*contracts* "contracts")
                                   (t "fixture")))
           (grade-columns graded done)
           (list "diff_bytes" (write-diff)
                 "harness_dir" (uiop:native-namestring
                                (asdf:system-source-directory "cl-harness"))
                 "harness_sha" (env "CLH_BENCH_HARNESS_SHA" "")
                 "cl_mcp_sha" (env "CLH_BENCH_CL_MCP_SHA" "")
                 "cl_spec_sha" (env "CLH_BENCH_CL_SPEC_SHA" "")
                 "model" (env "CL_HARNESS_LLM_MODEL"))))
        (format t "~&;;; ~A ~A r~A: ~A (~,1Fs) ~A~%" (task "id") *dial*
                (env "CLH_BENCH_REPETITION" "1") status elapsed (or error-text reason ""))
        (finish-output)
        (uiop:quit (cond ((eq status :error) 2)
                         ((member status '(:done :passed)) 0)
                         (t 1)))))))

(main)
