;;;; next/tests/llm-policies-test.lisp
;;;;
;;;; Tests for next/src/llm-policies.lisp: the guided and (Task 3)
;;;; self-directed dials over a real environment with a configurable
;;;; canned transport. The agenda is rendered from world-model
;;;; predicates ([DONE]/[OPEN]) — progress from structured state.

(defpackage #:cl-harness-next/tests/llm-policies-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-transport
                #:transport-send-request
                #:make-mcp-client)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log)
  (:import-from #:cl-harness/src/agent/world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:clean-verified-p)
  (:import-from #:cl-harness/src/agent/exploration-ledger
                #:findings
                #:finding-hypothesis)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:patches
                #:patch-entry-file)
  (:import-from #:cl-harness/src/agent/governor
                #:governor)
  (:import-from #:cl-harness/src/agent/kernel
                #:make-kernel
                #:kernel-world-model
                #:run-kernel)
  (:import-from #:cl-harness-next/src/llm-policies
                #:guided-policy
                #:self-directed-policy
                #:policy-green-stop-p
                #:%clean-oracle
                #:+reply-format-line+)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:oracle-clear-fasls-p)
  ;; load dependencies of the acceptance-gate test
  (:import-from #:cl-harness/src/agent/oracle)
  (:import-from #:cl-harness/src/agent/all-of-oracle))

(in-package #:cl-harness-next/tests/llm-policies-test)

(defclass dial-transport (mcp-transport)
  ((fixable-p :initarg :fixable-p :initform t :reader dial-fixable-p)
   (kill-resets-p :initarg :kill-resets-p :initform nil
                  :reader dial-kill-resets-p)
   (edit-fails-p :initarg :edit-fails-p :initform nil
                 :reader dial-edit-fails-p)
   (fixed-p :initarg :fixed-p :initform nil :accessor dial-fixed-p)
   (no-counts-p :initarg :no-counts-p :initform nil :reader dial-no-counts-p)
   (probe-report :initarg :probe-report :initform nil :reader dial-probe-report
                 :documentation "When set, tools/list offers repl-eval and a
repl-eval answers this text on stdout (the spectrum probe's report).")
   (probe-codes :initform nil :accessor dial-probe-codes
                :documentation "The code of every repl-eval, newest first.")
   (load-failures :initarg :load-failures :initform 0 :accessor dial-load-failures
                  :documentation "How many run-tests calls, the first ones, answer
cl-mcp's SYSTEM-LOAD sentinel: the test system failed to load.")
   (test-runs :initform 0 :accessor dial-test-runs
              :documentation "The run-tests calls received.")
   (kill-count :initform 0 :accessor dial-kill-count)))

(defmethod transport-send-request ((transport dial-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (cond
      ((null id) "")
      ((equal method "initialize")
       (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{}}" id))
      ((equal method "tools/list")
       (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,~A}" id
               (concatenate 'string
                            "\"result\":{\"tools\":["
                            "{\"name\":\"pool-kill-worker\"},"
                            "{\"name\":\"load-system\"},"
                            "{\"name\":\"run-tests\"},"
                            "{\"name\":\"lisp-edit-form\"},"
                            (if (dial-probe-report transport) "{\"name\":\"repl-eval\"}," "")
                            "{\"name\":\"lisp-patch-form\"}]}")))
      ((equal method "tools/call")
       (let ((tool (gethash "name" (gethash "params" parsed))))
         (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":~A}" id
                 (cond
                   ((equal tool "lisp-edit-form")
                    (if (dial-edit-fails-p transport)
                        (concatenate 'string
                                     "{\"isError\":true,\"content\":"
                                     "[{\"type\":\"text\","
                                     "\"text\":\"Form F not found in a.lisp\"}]}")
                        (progn
                          (when (dial-fixable-p transport)
                            (setf (dial-fixed-p transport) t))
                          "{\"content\":[]}")))
                   ((equal tool "lisp-patch-form")
                    (when (dial-fixable-p transport)
                      (setf (dial-fixed-p transport) t))
                    "{\"content\":[]}")
                   ((equal tool "run-tests")
                    (incf (dial-test-runs transport))
                    (cond
                      ((plusp (dial-load-failures transport))
                       (decf (dial-load-failures transport))
                       (concatenate 'string
                                    "{\"verdict\":\"load-failed\",\"passed\":0,\"failed\":1,"
                                    "\"failed_tests\":[{\"test_name\":\"SYSTEM-LOAD\","
                                    "\"reason\":\"Failed to load test system s/tests\"}]}"))
                      ((dial-no-counts-p transport)
                       "{\"content\":[{\"type\":\"text\",\"text\":\"ran\"}]}")
                      ((dial-fixed-p transport) "{\"passed\":3,\"failed\":0}")
                      (t (concatenate 'string
                                      "{\"passed\":2,\"failed\":1,"
                                      "\"failed_tests\":[{\"test_name\":"
                                      "\"t-x\",\"reason\":\"boom\"}]}"))))
                   ((equal tool "repl-eval")
                    (push (gethash "code" (gethash "arguments" (gethash "params" parsed)))
                          (dial-probe-codes transport))
                    (with-output-to-string (out)
                      (yason:encode (alexandria:plist-hash-table
                                     (list "stdout" (or (dial-probe-report transport) ""))
                                     :test #'equal)
                                    out)))
                   ((equal tool "pool-kill-worker")
                    (incf (dial-kill-count transport))
                    (when (dial-kill-resets-p transport)
                      (setf (dial-fixed-p transport) nil))
                    "{\"content\":[]}")
                   (t "{\"content\":[]}")))))
      (t (error "unexpected method ~S" method)))))

(defun %canned-step-fn (responses &optional prompts-box)
  "Pop RESPONSES per call (last repeats); capture prompts when a box
(a one-cell list) is supplied."
  (lambda (prompt)
    (when prompts-box (push prompt (car prompts-box)))
    (if (rest responses)
        (pop responses)
        (first responses))))

(defparameter *run-tests-json*
  "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}")

(defparameter *edit-json*
  (concatenate 'string
               "{\"type\":\"tool_call\",\"tool\":\"lisp-edit-form\","
               "\"arguments\":{\"file_path\":\"a.lisp\","
               "\"content\":\"fix\"}}"))

(defparameter *test-edit-json*
  (concatenate 'string
               "{\"type\":\"tool_call\",\"tool\":\"lisp-edit-form\","
               "\"arguments\":{\"file_path\":\"tests/main-test.lisp\","
               "\"content\":\"weakened\"}}"))

(defparameter *finish-json*
  "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"done\"}")

(defparameter *give-up-json*
  "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}")

(defparameter *finding-json*
  (concatenate 'string
               "{\"type\":\"finding\",\"hypothesis\":\"h\","
               "\"probe\":\"p\",\"finding\":\"f\",\"decision\":\"d\"}"))

(defmacro with-dial-kernel ((kernel &key (policy-class ''guided-policy)
                                         responses prompts-box
                                         transport-var
                                         (transport-args 'nil)
                                         (environment-args 'nil)
                                         policy-extra-args
                                         governor)
                            &body body)
  (let ((transport (or transport-var (gensym "TRANSPORT"))))
    `(uiop:with-temporary-file (:pathname log-path :type "jsonl")
       (uiop:delete-file-if-exists log-path)
       (let* ((,transport (apply #'make-instance 'dial-transport
                                 ,transport-args))
              (log (open-event-log log-path))
              ;; ENVIRONMENT-ARGS first: the leftmost of a repeated keyword wins,
              ;; so they can override the :condition
              (environment (apply #'make-cl-mcp-environment
                                  (append ,environment-args
                                          (list :client (make-mcp-client ,transport)
                                                :condition :runtime-native
                                                :event-log log))))
              (,kernel (make-kernel
                        :environment environment
                        :event-log log
                        :governor ,governor
                        :policy (apply #'make-instance ,policy-class
                                       :system "s" :test-system "s/tests"
                                       :step-fn (%canned-step-fn
                                                 ,responses ,prompts-box)
                                       ,policy-extra-args))))
         (declare (ignorable ,transport))
         ,@body))))

(deftest guided-happy-path-passes-the-clean-gate
  (with-dial-kernel (kernel :responses (list *run-tests-json* *edit-json*
                                             *run-tests-json* *finish-json*)
                            :policy-extra-args (list :green-stop nil)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "clean" reason)))
    (ok (clean-verified-p
         (world-model-projection (kernel-world-model kernel)
                                 :verification)))
    (ok (= 1 (dial-kill-count transport)))))

(deftest guided-agenda-renders-progress-and-invariants
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *run-tests-json* *edit-json*
                                               *run-tests-json*
                                               *finish-json*)
                              :prompts-box prompts
                              :policy-extra-args
                              (list :invariants
                                    (list "never edit test files")
                                    :green-stop nil))
      (ok (eq :done (run-kernel kernel)))
      (let* ((chronological (reverse (car prompts)))
             (first-prompt (first chronological))
             (last-prompt (first (last chronological))))
        (ok (search "[OPEN] apply a source patch" first-prompt))
        (ok (search "- never edit test files" first-prompt))
        (ok (search "[DONE] apply a source patch" last-prompt))
        (ok (search "[DONE] make the tests green" last-prompt))))))

(deftest guided-failed-clean-gate-resumes-stepping
  (with-dial-kernel (kernel :responses (list *edit-json* *run-tests-json*
                                             *finish-json* *give-up-json*)
                            :policy-extra-args (list :green-stop nil)
                            :transport-args (list :kill-resets-p t)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :given-up status))
      (ok (search "stuck" reason)))
    (ok (= 1 (dial-kill-count transport)))))

(deftest guided-green-stop-finishes-at-green-without-model-finish
  ;; green-stop is ON BY DEFAULT: once the world model shows the tests green the
  ;; harness drives straight to the mandatory clean gate and finishes — it does
  ;; NOT wait for the agent's :finish.  Here the agent reaches green (edit ->
  ;; run-tests) and would then GIVE UP; green-stop must finish first.  No
  ;; :green-stop arg is passed, so this also pins the default-on behaviour.
  (with-dial-kernel (kernel :responses (list *edit-json* *run-tests-json*
                                             *give-up-json*)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "clean" reason)))
    (ok (clean-verified-p
         (world-model-projection (kernel-world-model kernel) :verification)))
    (ok (= 1 (dial-kill-count transport)))))

(deftest guided-green-stop-opt-out-needs-model-finish
  ;; Opt out with :green-stop nil: the same green-then-give-up script does NOT
  ;; finish — the harness waits for the agent, which gives up.  green-stop is
  ;; default-on, so opting out must restore the pure agent-driven dial.
  (with-dial-kernel (kernel :responses (list *edit-json* *run-tests-json*
                                             *give-up-json*)
                            :policy-extra-args (list :green-stop nil))
    (ok (eq :given-up (run-kernel kernel)))))

(deftest guided-green-stop-failed-clean-gate-resumes-and-stays-fire-once
  ;; green-stop fires at green, but the clean gate FAILS (kill-resets-p t resets
  ;; the fix when the worker is killed).  The policy must resume stepping, must
  ;; NOT loop, and must NOT report a false done: the fire-once guard keeps
  ;; green-stop from re-firing on the still-green incremental projection, so the
  ;; agent's give-up is reached.  Exactly one clean gate ran (one worker kill).
  (with-dial-kernel (kernel :responses (list *edit-json* *run-tests-json*
                                             *give-up-json*)
                            :policy-extra-args (list :green-stop t)
                            :transport-args (list :kill-resets-p t)
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 1 (dial-kill-count transport)))))

(deftest guided-green-stop-fires-on-a-green-baseline
  ;; If the tests are already green at baseline (nothing to fix), green-stop
  ;; fires on the first run-tests and finishes via the clean gate — the mission
  ;; is trivially satisfied, so this is correct.  Documents that green-stop is
  ;; gated on the tests being green, NOT on whether a patch was applied.
  (with-dial-kernel (kernel :responses (list *run-tests-json* *give-up-json*)
                            :policy-extra-args (list :green-stop t)
                            :transport-args (list :fixed-p t)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "clean" reason)))
    (ok (= 1 (dial-kill-count transport)))))

(deftest guided-green-stop-ignores-a-run-with-no-counts
  ;; A run-tests result carrying no structured pass/fail counts (failed=NIL) must
  ;; NOT be read as green: %preempt-finish-p requires (eql 0 failed) AND a
  ;; positive passed count.  green-stop stays silent, no clean gate runs, and the
  ;; agent's give-up is reached (no false done on a count-less run).
  (with-dial-kernel (kernel :responses (list *edit-json* *run-tests-json*
                                             *give-up-json*)
                            :policy-extra-args (list :green-stop t)
                            :transport-args (list :no-counts-p t)
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 0 (dial-kill-count transport)))))

(deftest guided-stopped-by-the-governor-after-a-fix-checks-the-clean-gate
  ;; 2026-11-30 P2c on Ornith-1.5, pr164-r3: the fix was complete, then four
  ;; refused writes parked the run before any test ran on it. The governor's stop
  ;; first runs the mandatory clean gate, and a green one is a finish.
  (with-dial-kernel (kernel :responses (list *edit-json* *edit-json*)
                            :governor (make-instance 'governor :max-actions 2)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "stop gate" reason)))
    (ok (clean-verified-p
         (world-model-projection (kernel-world-model kernel) :verification)))
    (ok (= 1 (dial-kill-count transport)) "one clean gate ran")))

(deftest guided-stopped-by-the-governor-before-any-fix-skips-the-gate
  ;; With no source patch since the red baseline, the gate could only repeat it.
  (with-dial-kernel (kernel :responses (list *run-tests-json*)
                            :governor (make-instance 'governor :max-actions 2)
                            :transport-var transport)
    (ng (eq :done (run-kernel kernel)))
    (ok (zerop (dial-kill-count transport)) "no clean gate ran")))

(deftest guided-findings-fold-into-the-ledger
  (with-dial-kernel (kernel :responses (list *finding-json* *give-up-json*))
    (ok (eq :given-up (run-kernel kernel)))
    (let ((ledger (world-model-projection (kernel-world-model kernel)
                                          :exploration)))
      (ok (= 1 (length (findings ledger))))
      (ok (equal "h" (finding-hypothesis (first (findings ledger))))))))

(deftest guided-unparseable-action-gives-up
  (with-dial-kernel (kernel :responses (list "certainly! here is my plan"))
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :given-up status))
      (ok (search "unparseable" reason)))))

(deftest guided-transient-unparseable-action-recovers
  ;; A leading malformed reply must be re-sampled (obtain-action), not fatal:
  ;; the mission still reaches :done via the agent's explicit :finish once a
  ;; valid action follows.  :green-stop nil so green-stop does not preempt the
  ;; finish — this test is about transient-reply recovery, not green-stop.
  (with-dial-kernel (kernel :responses (list "garbage not json"
                                             *run-tests-json* *edit-json*
                                             *run-tests-json* *finish-json*)
                            :policy-extra-args (list :green-stop nil)
                            :transport-var transport)
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "clean" reason)))))

(deftest guided-prompt-includes-tool-schemas
  ;; The allowed tools' schemas are injected into the step prompt so the
  ;; model uses the right argument keys instead of guessing.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *give-up-json*)
                              :prompts-box prompts)
      (run-kernel kernel)
      (let ((prompt (first (car prompts))))
        (ok (search "lisp-edit-form" prompt))
        (ok (search "TOOLS" prompt))))))

(deftest guided-step-prompt-appends-error-hint
  ;; A failed edit (form not found) surfaces BOTH the raw error and an
  ;; actionable hint on the next step's prompt, steering the model out of the
  ;; dead-end instead of leaving it to re-guess the same call.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *edit-json* *give-up-json*)
                              :transport-args (list :edit-fails-p t)
                              :prompts-box prompts)
      (ok (eq :given-up (run-kernel kernel)))
      (let ((last-prompt (first (car prompts))))
        (ok (search "Last action error" last-prompt))
        (ok (search "form_name" last-prompt))))))

(deftest every-step-prompt-ends-with-the-reply-format
  ;; The format rule also sits in the system prompt, above a view that can end
  ;; in thousands of characters of source. Phase 2 P2b: on pr54's last prompt
  ;; the model answered in prose 4 times in 4 without a closing line, 0 with
  ;; it. The line comes last, after the action error and its hint.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *edit-json* *give-up-json*)
                              :transport-args (list :edit-fails-p t)
                              :prompts-box prompts)
      (ok (eq :given-up (run-kernel kernel)))
      (ok (= 2 (length (car prompts))))
      (dolist (prompt (car prompts))
        (let ((end (- (length prompt) (length +reply-format-line+))))
          (ok (and (plusp end) (string= +reply-format-line+ prompt :start2 end)))))
      (ok (search "Last action error" (first (car prompts)))))))

(defparameter *spectrum-report*
  (concatenate
   'string
   "{\"spectrum\":1,\"failing\":1,\"passing\":2,\"functions\":3,\"ran\":1,"
   "\"suspects\":[{\"name\":\"S::F\",\"file\":\"src/a.lisp\",\"line\":4,"
   "\"head\":\"(defun f (x)\",\"ef\":1,\"ep\":0,\"score\":1.0}],\"mentions\":[]}"))

(deftest guided-runs-a-red-baseline-and-the-probe-before-the-agents-first-step
  ;; Phase 3a's P3a on Ornith: waiting for the agent's own red run, the probe
  ;; came at its 19th action (median), and never in 13 of 40 runs. The harness
  ;; runs the canonical verify itself, then the probe, so the agent's first view
  ;; holds the failures and the suspects.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *finding-json* *give-up-json*)
                              :transport-args (list :probe-report *spectrum-report*)
                              :environment-args (list :project-root "/tmp/project")
                              :prompts-box prompts
                              :transport-var transport)
      (ok (eq :given-up (run-kernel kernel)))
      ;; one run-tests (the harness's) and one probe, with the failing test's
      ;; name and the root
      (ok (= 1 (dial-test-runs transport)))
      (ok (= 1 (length (dial-probe-codes transport))))
      (ok (search "(\"t-x\")" (first (dial-probe-codes transport))))
      (ok (search "\"/tmp/project/\"" (first (dial-probe-codes transport))))
      ;; the agent's first prompt already lists the failure and the suspects
      (let ((first-prompt (first (last (car prompts)))))
        (ok (search "t-x" first-prompt))
        (ok (search "- src/a.lisp:4 (defun f (x) — run by 1/1 failing, 0/2 passing"
                    first-prompt))))))

(deftest guided-probe-waits-past-a-load-failure
  ;; P3a: in three runs the probe took cl-mcp's SYSTEM-LOAD sentinel (an edit
  ;; had broken the load) for a failing test, found no rove test loaded, and
  ;; was spent. It waits for a failing test instead.
  (with-dial-kernel (kernel :responses (list *run-tests-json* *finding-json* *give-up-json*)
                            :transport-args (list :probe-report *spectrum-report*
                                                  :load-failures 1)
                            :environment-args (list :project-root "/tmp/project")
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 1 (length (dial-probe-codes transport))))
    (ok (search "(\"t-x\")" (first (dial-probe-codes transport))))
    (ok (not (search "SYSTEM-LOAD" (first (dial-probe-codes transport)))))))

(deftest guided-green-stop-ignores-the-harness-baseline
  ;; Tests green before any step are the starting state, not a stop the agent
  ;; reached: green-stop waits for a run of the agent's, as it did before the
  ;; harness ran a baseline (a mission whose acceptance is already met at the
  ;; start would otherwise end at its first step).
  (with-dial-kernel (kernel :responses (list *give-up-json*)
                            :transport-args (list :fixed-p t
                                                  :probe-report *spectrum-report*)
                            :environment-args (list :project-root "/tmp/project")
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 1 (dial-test-runs transport)))
    (ok (null (dial-probe-codes transport)))
    (ok (zerop (dial-kill-count transport)))))

(deftest guided-harness-steps-stay-inside-the-action-space
  ;; A call outside the action space is refused before it is an action, so it
  ;; leaves nothing in the log to say it was tried: a probe sent where repl-eval
  ;; is not allowed (the generic-mcp condition) would be sent again at every
  ;; step, and the agent would never get one. The baseline's run-tests is
  ;; allowed there and still runs.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *finding-json* *give-up-json*)
                              :transport-args (list :probe-report *spectrum-report*)
                              :environment-args (list :project-root "/tmp/project"
                                                      :condition :generic-mcp)
                              :prompts-box prompts
                              :transport-var transport)
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :given-up status))
        (ok (not (search "maximum steps" reason))))
      ;; the agent was asked twice: its finding, then its give-up
      (ok (= 2 (length (car prompts))))
      (ok (= 1 (dial-test-runs transport)))
      (ok (null (dial-probe-codes transport))))))

(deftest guided-localization-can-be-opted-out
  (with-dial-kernel (kernel :responses (list *run-tests-json* *give-up-json*)
                            :transport-args (list :probe-report *spectrum-report*)
                            :environment-args (list :project-root "/tmp/project")
                            :policy-extra-args (list :localize nil)
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    ;; nor a baseline: the one run-tests is the agent's
    (ok (= 1 (dial-test-runs transport)))
    (ok (null (dial-probe-codes transport)))))

(deftest guided-localization-needs-a-project-root
  (with-dial-kernel (kernel :responses (list *run-tests-json* *give-up-json*)
                            :transport-args (list :probe-report *spectrum-report*)
                            :transport-var transport)
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 1 (dial-test-runs transport)))
    (ok (null (dial-probe-codes transport)))))

(deftest self-directed-happy-path
  (with-dial-kernel (kernel :policy-class 'self-directed-policy
                            :responses (list *edit-json* *run-tests-json*
                                             *finish-json*))
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :done status))
      (ok (search "clean" reason)))
    (ok (clean-verified-p
         (world-model-projection (kernel-world-model kernel)
                                 :verification)))))

(deftest self-directed-prompt-has-no-scaffolding
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :policy-class 'self-directed-policy
                              :responses (list *give-up-json*)
                              :prompts-box prompts)
      (ok (eq :given-up (run-kernel kernel)))
      (let ((prompt (first (car prompts))))
        (ok (not (search "## Agenda" prompt)))
        (ok (not (search "## Invariants" prompt)))))))

(deftest self-directed-give-up-passthrough
  (with-dial-kernel (kernel :policy-class 'self-directed-policy
                            :responses (list *give-up-json*))
    (multiple-value-bind (status reason) (run-kernel kernel)
      (ok (eq :given-up status))
      (ok (search "stuck" reason)))))

(deftest shared-policy-readers-dispatch-across-dials
  ;; Final-review fix: policy-system/policy-test-system are ONE
  ;; generic shared with scripted-policy (facade symbol identity),
  ;; so the facade reader works on every dial level.
  (let ((policy (make-instance 'guided-policy
                               :system "s" :test-system "s/tests"
                               :step-fn (constantly ""))))
    (ok (equal "s" (cl-harness/src/agent/scripted-policy:policy-system
                    policy)))
    (ok (equal "s/tests"
               (cl-harness/src/agent/scripted-policy:policy-test-system
                policy)))))

(deftest clear-fasls-threads-to-the-clean-oracle
  (let ((policy (make-instance 'guided-policy
                               :system "s" :test-system "s/tests"
                               :step-fn (constantly "")
                               :clear-fasls t)))
    (ok (oracle-clear-fasls-p (%clean-oracle policy))))
  ;; Default stays off.
  (let ((policy (make-instance 'self-directed-policy
                               :system "s" :test-system "s/tests"
                               :step-fn (constantly ""))))
    (ok (not (oracle-clear-fasls-p (%clean-oracle policy))))))

(defclass marker-oracle (cl-harness/src/agent/oracle:oracle) ())

(deftest acceptance-oracles-join-the-clean-gate
  ;; cl-spec oracle design §2.4: the mandatory clean gate becomes tests AND
  ;; the mission's acceptance contracts; nothing changes without them.
  (let ((policy (make-instance 'guided-policy
                               :system "s" :test-system "s/tests"
                               :step-fn (constantly "")
                               :acceptance-oracles-fn
                               (lambda (mode)
                                 (and (eq mode :clean)
                                      (list (make-instance 'marker-oracle)))))))
    (ok (typep (%clean-oracle policy) 'cl-harness/src/agent/all-of-oracle:all-of-oracle))
    (ok (typep (second (cl-harness/src/agent/all-of-oracle:oracle-children
                        (%clean-oracle policy)))
               'marker-oracle)))
  (ok (typep (%clean-oracle (make-instance 'guided-policy :system "s" :test-system "s/tests"
                                                          :step-fn (constantly "")))
             'cl-harness/src/agent/verification-oracle:verification-oracle)))

(deftest guided-green-stop-default-is-on
  ;; The slot initform is t: a guided-policy built with no :green-stop arg has
  ;; green-stop enabled.  Pins the default at the SLOT level — a unit complement
  ;; to guided-green-stop-finishes-at-green-without-model-finish, which only
  ;; observes the effect.  Opting out (:green-stop nil) flips it off.
  (let ((on (make-instance 'guided-policy
                           :system "s" :test-system "s/tests"
                           :step-fn (constantly "")))
        (off (make-instance 'guided-policy
                            :system "s" :test-system "s/tests"
                            :step-fn (constantly "") :green-stop nil)))
    (ok (policy-green-stop-p on))
    (ok (not (policy-green-stop-p off)))))

(deftest guided-view-pins-canonical-verification-commands
  ;; Bottleneck 4 (2026-07-12): a weak model landed the correct patch,
  ;; then mis-composed verification — run-tests {system:"smoke"} instead
  ;; of smoke/tests, wrongly-qualified scoped test names — read the
  ;; resulting "test not found" failed=1 as a red verification and began
  ;; editing the test file to chase the phantom. The policy KNOWS
  ;; :system and :test-system; the view pins the exact calls so the
  ;; model never composes them.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *give-up-json*)
                              :prompts-box prompts)
      (ok (eq :given-up (run-kernel kernel)))
      (let ((prompt (first (car prompts))))
        (ok (search "## Canonical commands" prompt))
        (ok (search "{\"type\":\"tool_call\",\"tool\":\"load-system\",\"arguments\":{\"system\":\"s\"}}"
                    prompt))
        (ok (search "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                    prompt))
        (ok (search "test not found" prompt))))))

(deftest guided-blocks-test-file-patches-after-a-source-patch
  ;; Bottleneck 4 (b): the observed vandalism pattern — a model that has
  ;; already landed a source patch starts editing the TEST file while
  ;; chasing a phantom red. Once a source patch is applied, test files
  ;; are read-only: the edit is vetoed BEFORE dispatch (no patch entry)
  ;; and the reason reaches the model as the next prompt's action error.
  (let ((prompts (list nil)))
    (with-dial-kernel (kernel :responses (list *edit-json* *test-edit-json*
                                               *give-up-json*)
                              :prompts-box prompts
                              :policy-extra-args (list :green-stop nil))
      (ok (eq :given-up (run-kernel kernel)))
      (let ((changes (world-model-projection (kernel-world-model kernel)
                                             :changes)))
        (ok (= 1 (length (patches changes))))
        (ok (equal "a.lisp" (patch-entry-file (first (patches changes))))))
      (ok (search "read-only" (first (car prompts)))))))

(deftest guided-allows-test-scaffold-fixes-before-any-source-patch
  ;; 003-missing-import: the bug IS in the test scaffold. Before any
  ;; source patch exists there is no in-flight fix to fake green for —
  ;; the edit dispatches normally.
  (with-dial-kernel (kernel :responses (list *test-edit-json* *give-up-json*)
                            :policy-extra-args (list :green-stop nil))
    (ok (eq :given-up (run-kernel kernel)))
    (let ((changes (world-model-projection (kernel-world-model kernel)
                                           :changes)))
      (ok (= 1 (length (patches changes))))
      (ok (equal "tests/main-test.lisp"
                 (patch-entry-file (first (patches changes))))))))

(deftest guided-test-protection-can-be-opted-out
  (with-dial-kernel (kernel :responses (list *edit-json* *test-edit-json*
                                             *give-up-json*)
                            :policy-extra-args (list :protect-test-files nil
                                                     :green-stop nil))
    (ok (eq :given-up (run-kernel kernel)))
    (ok (= 2 (length (patches (world-model-projection
                               (kernel-world-model kernel) :changes)))))))
