;;;; next/src/llm-policies.lisp
;;;;
;;;; The LLM-driven dial levels (spec §6). LLM-STEP-POLICY is the
;;;; shared loop: one constrained-JSON LLM call per step; a
;;;; finish-fixed claim ALWAYS passes through the clean-verification
;;;; gate (the universal final truth, spec §7). GUIDED-POLICY adds the
;;;; harness-held agenda — subgoal labels with world-model predicates
;;;; rendered [DONE]/[OPEN] (progress derived from structured state,
;;;; spec §6 guided dial) — plus invariants. SELF-DIRECTED-POLICY
;;;; (Task 3) strips all scaffolding: the agent owns its plan.

(defpackage #:cl-harness-next/src/llm-policies
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel
                #:control-policy
                #:decide
                #:policy-stop-gate
                #:make-decision
                #:kernel-last-verdict
                #:kernel-last-action-error
                #:kernel-world-model
                #:kernel-environment)
  (:import-from #:cl-harness/src/agent/scripted-policy
                #:policy-system
                #:policy-test-system)
  (:import-from #:cl-harness/src/agent/oracle
                #:verdict-pass-p)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:verification-oracle)
  (:import-from #:cl-harness/src/agent/all-of-oracle
                #:with-acceptance)
  (:import-from #:cl-harness/src/agent/context-compiler
                #:compile-context
                #:render-tool-schemas)
  (:import-from #:cl-harness/src/agent/environment
                #:environment-action-space
                #:cl-mcp-environment
                #:environment-project-root)
  (:import-from #:cl-harness/src/agent/localization
                #:spectrum-probe-arguments
                #:failure-mentions
                #:ledger-probe-seq)
  (:import-from #:cl-harness/src/agent/action
                #:obtain-action
                #:action-error-hint
                #:agent-action-type
                #:agent-action-tool
                #:agent-action-arguments
                #:agent-action-thought
                #:agent-action-status
                #:agent-action-summary
                #:agent-action-hypothesis
                #:agent-action-probe
                #:agent-action-finding
                #:agent-action-decision)
  (:import-from #:cl-harness/src/agent/world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:last-test
                #:last-invocation-error
                #:test-run-failed
                #:test-run-passed
                #:test-run-seq
                #:clean-verified-p
                #:active-failures
                #:failure-record-test-name
                #:failure-record-reason)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:patches
                #:patch-entry-ok-p
                #:patch-entry-file)
  (:import-from #:cl-harness/src/agent/projection
                #:+patch-tool-names+)
  (:export #:llm-step-policy
           #:guided-policy
           #:self-directed-policy
           #:policy-system
           #:policy-test-system
           #:policy-agenda
           #:policy-invariants
           #:make-subgoal
           #:subgoal-label
           #:subgoal-predicate
           #:default-fix-agenda
           #:+guided-system-prompt+
           #:+self-directed-system-prompt+
           #:+reply-format-line+))

(in-package #:cl-harness-next/src/llm-policies)

(alexandria:define-constant +action-schema-text+
    (concatenate
     'string
     "Respond with EXACTLY one JSON object and nothing else:"
     (string #\Newline)
     "{\"type\":\"tool_call\",\"tool\":\"...\",\"arguments\":{...},"
     "\"thought\":\"...\"} to act with a tool;"
     (string #\Newline)
     "{\"type\":\"finding\",\"hypothesis\":\"...\",\"probe\":\"...\","
     "\"finding\":\"...\",\"decision\":\"...\"} to record a REPL"
     " insight;"
     (string #\Newline)
     "{\"type\":\"finish\",\"status\":\"fixed\"} when done (the harness"
     " will clean-verify before accepting);"
     (string #\Newline)
     "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"...\"}"
     " when stuck.")
  :test #'equal
  :documentation "Shared action-schema instructions.")

(alexandria:define-constant +reply-format-line+
    "Reply now with EXACTLY ONE JSON action object and nothing else."
  :test #'equal
  :documentation "The last line of every step prompt. The format rule otherwise
sits only in the system prompt, above a view that can end in thousands of
characters of source. Phase 2 P2b (Qwen3.8-27B): 3 of 10 guided runs ended on
three prose replies in a row; on pr54's last prompt, rebuilt from its event
log, 4 samples of 4 were prose (\"I'll examine the test expectations...\"),
and 0 of 4 with this line.")

(alexandria:define-constant +guided-system-prompt+
    (concatenate
     'string
     "You work inside a guided harness on a Common Lisp project. Each"
     " turn you see the harness-maintained agenda ([DONE]/[OPEN]"
     " subgoals), invariants you must never violate, and a compressed"
     " state view. Choose the single best next step yourself."
     (string #\Newline) (string #\Newline)
     +action-schema-text+)
  :test #'equal
  :documentation "System prompt for the guided dial; pair with
MAKE-JUDGE-FN to build a :step-fn from a provider.")

(alexandria:define-constant +self-directed-system-prompt+
    (concatenate
     'string
     "You own this Common Lisp run end to end: form your own plan,"
     " probe the runtime, patch source, and verify — the harness only"
     " provides tools, records everything, and clean-verifies your"
     " finish claim. Record important insights as findings."
     (string #\Newline) (string #\Newline)
     +action-schema-text+)
  :test #'equal
  :documentation "System prompt for the self-directed dial.")

(defclass llm-step-policy (control-policy)
  ((step-fn :initarg :step-fn :reader policy-step-fn
            :documentation "Function (prompt string) → raw LLM
response. Build from a provider with MAKE-JUDGE-FN + the dial's
system prompt; tests inject canned functions.")
   (system :initarg :system :reader policy-system)
   (test-system :initarg :test-system :reader policy-test-system)
   (clear-fasls-p :initarg :clear-fasls :initform nil
                  :reader %clear-fasls-p
                  :documentation "Threaded into the clean oracle — see
ORACLE-CLEAR-FASLS-P.")
   (acceptance-oracles-fn
    :initarg :acceptance-oracles-fn :initform nil
    :reader policy-acceptance-oracles-fn
    :documentation "Optional function MODE → list of oracles ANDed with the
mandatory clean gate (a mission's acceptance contracts).")
   (state :initform :stepping :accessor %policy-state)
   (clean-oracle :accessor %clean-oracle))
  (:documentation "Shared LLM-per-step loop for the guided and
self-directed dials, with the mandatory clean gate on finish."))

(defmethod initialize-instance :after ((policy llm-step-policy) &key)
  (setf (%clean-oracle policy)
        (with-acceptance
         (make-instance 'verification-oracle
                        :system (policy-system policy)
                        :test-system (policy-test-system policy)
                        :mode :clean
                        :clear-fasls (%clear-fasls-p policy))
         (policy-acceptance-oracles-fn policy)
         :clean)))

(defgeneric policy-prompt-sections (policy kernel)
  (:documentation "Dial-specific prompt sections rendered above the
context view, or NIL."))

(defun %step-prompt (policy kernel)
  (let ((last-error (kernel-last-action-error kernel)))
    (concatenate
     'string
     (format nil "~@[~A~%~%~]~@[~A~%~%~]~A~@[~%~%Last action error: ~A~@[~%~A~]~]"
             (render-tool-schemas
              (environment-action-space (kernel-environment kernel)))
             (policy-prompt-sections policy kernel)
             (compile-context (kernel-world-model kernel))
             last-error
             (and last-error (action-error-hint last-error)))
     (format nil "~%~%~A" +reply-format-line+))))

(defun %give-up (control &rest arguments)
  (make-decision :kind :give-up
                 :reason (apply #'format nil control arguments)))

(defun %llm-step (policy kernel)
  (multiple-value-bind (action err)
      (obtain-action (policy-step-fn policy) (%step-prompt policy kernel))
    (when (null action)
      (return-from %llm-step (%give-up "unparseable action: ~A" err)))
    (ecase (agent-action-type action)
      (:tool-call
       (let ((veto (%patch-veto policy action kernel)))
         (if veto
             ;; Refused BEFORE dispatch: no patch entry, no action
             ;; event — the reason reaches the model as the next
             ;; prompt's action error (the :record branch does not
             ;; clear KERNEL-LAST-ACTION-ERROR).
             (progn
               (setf (kernel-last-action-error kernel) veto)
               (make-decision :kind :record
                              :payload (alexandria:plist-hash-table
                                        (list "kind" "invariant"
                                              "text" veto)
                                        :test #'equal)
                              :reason "test files are protected"))
             (make-decision :kind :act
                            :tool (agent-action-tool action)
                            :arguments (agent-action-arguments action)
                            :reason (or (agent-action-thought action)
                                        "agent-chosen step")))))
      (:finding
       (make-decision :kind :record
                      :payload (alexandria:plist-hash-table
                                (list "kind" "finding"
                                      "hypothesis"
                                      (agent-action-hypothesis action)
                                      "probe" (agent-action-probe action)
                                      "finding"
                                      (agent-action-finding action)
                                      "decision"
                                      (agent-action-decision action))
                                :test #'equal)
                      :reason "record a finding"))
      (:finish
       (if (eq :fixed (agent-action-status action))
           (progn
             (setf (%policy-state policy) :clean-gate)
             (make-decision :kind :consult
                            :oracle (%clean-oracle policy)
                            :reason "mandatory clean gate on finish"))
           (%give-up "model gave up: ~A"
                     (or (agent-action-summary action)
                         "(no summary)")))))))

(defgeneric %patch-veto (policy action kernel)
  (:documentation "Reason string when the policy refuses to dispatch
ACTION (a :TOOL-CALL agent-action), or NIL to proceed. The default is
no veto; GUIDED-POLICY vetoes test-file patches once a source patch is
in flight (bottleneck 4 (b), 2026-07-12: a model chasing a phantom red
weakened the acceptance instead of re-checking its verification
call).")
  (:method ((policy llm-step-policy) action kernel)
    (declare (ignore action kernel))
    nil))

(defgeneric %preempt-finish-p (policy kernel)
  (:documentation "True when the harness should drive straight to the
mandatory clean gate itself instead of asking the agent for another
step — i.e. the mission's green acceptance is already met.  Default NIL
(agent-driven finish: the original llm-step behaviour).")
  (:method ((policy llm-step-policy) kernel)
    (declare (ignore kernel))
    nil))

(defgeneric %note-preempt-fired (policy)
  (:documentation "Hook run when the harness preempts the agent's finish
via %PREEMPT-FINISH-P.  Default no-op.")
  (:method ((policy llm-step-policy))
    nil))

(defgeneric %harness-step (policy kernel)
  (:documentation "A step the harness takes itself before the agent's next one
(a decision), or NIL to let the agent choose.")
  (:method ((policy llm-step-policy) kernel)
    (declare (ignore kernel))
    nil))

(defmethod decide ((policy llm-step-policy) kernel)
  (ecase (%policy-state policy)
    (:stepping
     (if (%preempt-finish-p policy kernel)
         (progn
           (%note-preempt-fired policy)
           (setf (%policy-state policy) :clean-gate)
           (make-decision :kind :consult
                          :oracle (%clean-oracle policy)
                          :reason "green-stop: tests green, mandatory clean gate"))
         (or (%harness-step policy kernel)
             (%llm-step policy kernel))))
    (:clean-gate
     (let ((verdict (kernel-last-verdict kernel)))
       (if (and verdict (verdict-pass-p verdict))
           (make-decision :kind :finish
                          :reason "clean verification green")
           (progn
             (setf (%policy-state policy) :stepping)
             (%llm-step policy kernel)))))))

;; --- Guided dial ------------------------------------------------------------

(defstruct (subgoal (:conc-name subgoal-))
  label predicate)

(defun default-fix-agenda ()
  "The fix-mission agenda: each subgoal's completion is DERIVED from
the world model, never asserted by the agent."
  (list
   (make-subgoal
    :label "observe the failing baseline"
    :predicate (lambda (world-model)
                 (and (last-test (world-model-projection world-model
                                                         :verification))
                      t)))
   (make-subgoal
    :label "apply a source patch"
    :predicate (lambda (world-model)
                 (plusp (length (patches (world-model-projection
                                          world-model :changes))))))
   (make-subgoal
    :label "make the tests green"
    :predicate (lambda (world-model)
                 (let ((run (last-test (world-model-projection
                                        world-model :verification))))
                   (and run (eql 0 (test-run-failed run))))))
   (make-subgoal
    :label "pass clean verification"
    :predicate (lambda (world-model)
                 (clean-verified-p (world-model-projection
                                    world-model :verification))))))

(defclass guided-policy (llm-step-policy)
  ((agenda :initarg :agenda :initform nil :reader policy-agenda
           :documentation "List of SUBGOALs; defaults to
DEFAULT-FIX-AGENDA.")
   (invariants :initarg :invariants :initform nil
               :reader policy-invariants
               :documentation "Strings rendered as hard constraints.")
   (green-stop :initarg :green-stop :initform t :reader policy-green-stop-p
               :documentation "When true (the DEFAULT), the harness
finishes at the first green tests (via the mandatory clean gate) instead
of waiting for the agent's :finish — addressing the weak-model
done-recognition bottleneck.  Pass :green-stop nil to opt out and get the
pure agent-driven finish.  See %PREEMPT-FINISH-P.")
   (protect-test-files :initarg :protect-test-files :initform t
                       :reader policy-protect-test-files-p
                       :documentation "When true (the DEFAULT), patch
tools are vetoed on test files ONCE a successful source patch exists —
the observed bottleneck-4 vandalism is a model chasing a phantom red
by weakening the acceptance mid-fix. Test-scaffold fixes BEFORE any
source patch (003-missing-import's legitimate flow) stay allowed.
Pass :protect-test-files nil to opt out.")
   (localize :initarg :localize :initform t :reader policy-localize-p
             :documentation "When true (the DEFAULT), the harness runs the
tests itself when nothing has run them (the red baseline), then the spectrum
probe once, before the agent's first step: the functions the failing tests ran
that the passing tests rarely ran become the view's Suspects (Phase 3a). It
needs the environment's project root and rove tests. Pass :localize nil to opt
out.")
   (baseline :initform nil :accessor %baseline
             :documentation "NIL until the harness sends its baseline run-tests,
then :SENT, then the observation seq of the test run it made (or :NONE when it
made none). Green-stop skips that run: tests green before any step are the
starting state, not a stop the agent reached.")
   (green-stop-spent :initform nil :accessor %green-stop-spent
                     :documentation "Guards green-stop to fire at most
once per mission: set on the first fire and never cleared.  This both
prevents an infinite loop (after a failed clean gate the still-green
incremental projection would otherwise re-fire every step) AND trades
away re-triggering on a later, genuinely-different green — past one
failed clean gate the agent must drive an explicit :finish itself."))
  (:documentation "The guided dial (spec §6): the harness holds the
agenda and invariants; the agent chooses each step."))

(defun %test-file-path-p (path)
  "True when PATH names a test file: a \"tests\" directory component,
or a basename ending in -test.lisp / -tests.lisp."
  (and (stringp path)
       (let ((components (uiop:split-string path :separator '(#\/))))
         (or (and (member "tests" (butlast components) :test #'equal) t)
             (let ((base (first (last components))))
               (and base
                    (or (uiop:string-suffix-p base "-test.lisp")
                        (uiop:string-suffix-p base "-tests.lisp"))
                    t))))))

(defun %source-patch-applied-p (world-model)
  "True when a successful patch on a NON-test file exists — the fix is
in flight and the acceptance (the tests) must not be weakened."
  (some (lambda (patch)
          (and (patch-entry-ok-p patch)
               (not (%test-file-path-p (patch-entry-file patch)))))
        (patches (world-model-projection world-model :changes))))

(defmethod policy-stop-gate ((policy llm-step-policy) kernel)
  "The mandatory clean gate, once a source patch has applied: before one, the
gate could only repeat the red baseline. A run the governor stops with a fix
in place then finishes on the same evidence a :finish needs (2026-11-30 P2c on
Ornith-1.5, pr164-r3: a complete fix, then four refused writes and a park
before any test ran on it)."
  (when (%source-patch-applied-p (kernel-world-model kernel))
    (%clean-oracle policy)))

(defun %canonical-command-lines (policy)
  "Render the exact load/verify invocations for the guided view.
Bottleneck 4 (2026-07-12): a weak model that had already landed the
correct patch mis-composed verification — run-tests with the main
system instead of the test system, wrongly-qualified scoped test names
— then read the resulting \"test not found\" failed=1 as a red
verification and began editing the test file to chase the phantom.
The policy knows :SYSTEM and :TEST-SYSTEM; the model should never
compose these calls itself."
  (format nil "## Canonical commands (copy the arguments EXACTLY)~%~
- reload after an edit: {\"type\":\"tool_call\",\"tool\":\"load-system\",\"arguments\":{\"system\":\"~A\"}}~%~
- verify: {\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"~A\"}}~%~
Do not invent other system or test names. A \"test not found\" or ~
\"0 tests\" result means the INVOCATION was wrong, not that the fix ~
failed."
          (policy-system policy)
          (policy-test-system policy)))

(defmethod initialize-instance :after ((policy guided-policy) &key)
  (unless (policy-agenda policy)
    (setf (slot-value policy 'agenda) (default-fix-agenda))))

(defun %baseline-run-seq (policy verification)
  "The observation seq of the test run the harness's baseline made, or NIL. The
first call after the baseline went out records it: the baseline is sent only
when no test has run, so the latest run is its own."
  (when (eq :sent (%baseline policy))
    (let ((run (last-test verification)))
      (setf (%baseline policy) (if run (test-run-seq run) :none))))
  (let ((baseline (%baseline policy)))
    (and (integerp baseline) baseline)))

(defmethod policy-prompt-sections ((policy guided-policy) kernel)
  (let ((world-model (kernel-world-model kernel)))
    (format nil "## Agenda~%~{~A~%~}~@[## Invariants~%~{- ~A~%~}~]~A"
            (mapcar (lambda (subgoal)
                      (format nil "- [~:[OPEN~;DONE~]] ~A"
                              (funcall (subgoal-predicate subgoal)
                                       world-model)
                              (subgoal-label subgoal)))
                    (policy-agenda policy))
            (policy-invariants policy)
            (%canonical-command-lines policy))))

(defmethod %preempt-finish-p ((policy guided-policy) kernel)
  "Guided green-stop: when enabled and not yet spent, drive to the clean
gate as soon as the world model shows the tests green (failed=0,
passed>0).  A weak model reaches green but then fails to emit :finish and
overshoots — re-breaking the code; green-stop confirms via the mandatory
clean gate (so no false done) and finishes at the right moment.  Fires at
most once per mission, so a spurious green whose clean gate fails falls
back to agent-driven steps.  The harness's own baseline run is skipped: it
is the starting state, and green-stop waits for a run of the agent's, as it
did before the harness ran one."
  (and (policy-green-stop-p policy)
       (not (%green-stop-spent policy))
       (let* ((verification (world-model-projection (kernel-world-model kernel)
                                                    :verification))
              (run (last-test verification))
              (baseline (%baseline-run-seq policy verification)))
         (and run
              (not (and baseline (eql baseline (test-run-seq run))))
              (eql 0 (test-run-failed run))
              (plusp (or (test-run-passed run) 0))))))

(defmethod %note-preempt-fired ((policy guided-policy))
  (setf (%green-stop-spent policy) t))

(defmethod %patch-veto ((policy guided-policy) action kernel)
  (when (policy-protect-test-files-p policy)
    (let ((tool (agent-action-tool action)))
      (when (member tool +patch-tool-names+ :test #'string=)
        (let* ((arguments (agent-action-arguments action))
               (path (and (hash-table-p arguments)
                          (or (gethash "file_path" arguments)
                              (gethash "path" arguments)))))
          (when (and (%test-file-path-p path)
                     (%source-patch-applied-p (kernel-world-model kernel)))
            (format nil "Invariant: test files are read-only in this fix ~
mission once a source patch is applied — the failing test defines the ~
acceptance. Rejected ~A on ~A before dispatch. If the tests look wrong, ~
re-run them with the canonical run-tests command instead of editing them."
                    tool path)))))))

(defun %project-root (kernel)
  "The kernel environment's project root as a directory namestring, or NIL."
  (let ((environment (kernel-environment kernel)))
    (when (typep environment 'cl-mcp-environment)
      (let ((root (environment-project-root environment)))
        (when (and root (plusp (length (namestring root))))
          (uiop:native-namestring (uiop:ensure-directory-pathname root)))))))

(defun %load-sentinel-p (failure)
  "True when FAILURE is cl-mcp's SYSTEM-LOAD sentinel: the test system did not
load, so no test ran."
  (equalp "SYSTEM-LOAD" (failure-record-test-name failure)))

(defun %offers-tool-p (kernel tool)
  "True when KERNEL's environment offers TOOL in its action space. The harness's
own steps use only such tools: a call outside the space is refused before it is
an action, so nothing in the log would say it was tried, and the step would be
sent again at every turn."
  (and (find tool (environment-action-space (kernel-environment kernel))
             :key (lambda (descriptor) (gethash "name" descriptor))
             :test #'equal)
       t))

(defmethod %harness-step ((policy guided-policy) kernel)
  "The harness's own steps before the agent's (Phase 3a), once each: the red
baseline, then the spectrum probe.
- The baseline: when nothing has run the tests yet, the harness runs the
  canonical verify itself, so the agent's first view holds the failures. P3a on
  Ornith waited for the agent's own red run instead: the probe came at its 19th
  action (median), and never in 13 of 40 runs.
- The probe: once the tests have failed, the harness asks the worker which
  functions the failing tests ran and the passing tests rarely did, and the view
  lists them as Suspects. cl-mcp's SYSTEM-LOAD sentinel is no failing test (the
  test system did not load; P3a spent three runs' probe on it), so the probe
  waits for one.
Whether each ran is read from the world model, so a resumed mission does not run
them again; the baseline is also marked on the policy, so a call that left no
test record is not sent again. Each needs its tool in the action space
(%OFFERS-TOOL-P)."
  (let* ((world-model (kernel-world-model kernel))
         (verification (world-model-projection world-model :verification))
         (localization (world-model-projection world-model :localization))
         (failures (and verification
                        (remove-if #'%load-sentinel-p (active-failures verification))))
         (names (remove-duplicates (remove nil (mapcar #'failure-record-test-name failures))
                                   :test #'string-equal))
         (root (and (policy-localize-p policy) (%project-root kernel))))
    (when (and root localization (null (ledger-probe-seq localization)))
      (cond
        ((and names (%offers-tool-p kernel "repl-eval"))
         (make-decision
          :kind :act
          :tool "repl-eval"
          :arguments (spectrum-probe-arguments
                      :root root
                      :failing-tests names
                      :mentions (failure-mentions (mapcar #'failure-record-reason failures)))
          :reason "localize: the functions the failing tests ran (spectrum probe)"))
        ((and verification
              (%offers-tool-p kernel "run-tests")
              (null (%baseline policy))
              (null (last-test verification))
              (null (last-invocation-error verification))
              (null (active-failures verification)))
         (setf (%baseline policy) :sent)
         (make-decision
          :kind :act
          :tool "run-tests"
          :arguments (alexandria:plist-hash-table
                      (list "system" (policy-test-system policy))
                      :test #'equal)
          :reason "baseline: the tests before the agent's first step"))))))

;; --- Self-directed dial -----------------------------------------------------

(defclass self-directed-policy (llm-step-policy)
  ()
  (:documentation "The self-directed dial (spec §6): the agent owns
plan and loop; the harness provides only resources, oracles, and
recording. The clean gate on finish still applies — it is universal."))

(defmethod policy-prompt-sections ((policy self-directed-policy)
                                   kernel)
  (declare (ignore kernel))
  nil)
