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
  (:import-from #:cl-harness-next/src/kernel
                #:control-policy
                #:decide
                #:make-decision
                #:kernel-last-verdict
                #:kernel-last-action-error
                #:kernel-world-model
                #:kernel-environment)
  (:import-from #:cl-harness-next/src/scripted-policy
                #:policy-system
                #:policy-test-system)
  (:import-from #:cl-harness-next/src/oracle
                #:verdict-pass-p)
  (:import-from #:cl-harness-next/src/verification-oracle
                #:verification-oracle)
  (:import-from #:cl-harness-next/src/context-compiler
                #:compile-context
                #:render-tool-schemas)
  (:import-from #:cl-harness-next/src/environment
                #:environment-action-space)
  (:import-from #:cl-harness-next/src/action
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
  (:import-from #:cl-harness-next/src/world-model
                #:world-model-projection)
  (:import-from #:cl-harness-next/src/verification-ledger
                #:last-test
                #:test-run-failed
                #:test-run-passed
                #:clean-verified-p)
  (:import-from #:cl-harness-next/src/change-ledger
                #:patches)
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
           #:+self-directed-system-prompt+))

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
   (state :initform :stepping :accessor %policy-state)
   (clean-oracle :accessor %clean-oracle))
  (:documentation "Shared LLM-per-step loop for the guided and
self-directed dials, with the mandatory clean gate on finish."))

(defmethod initialize-instance :after ((policy llm-step-policy) &key)
  (setf (%clean-oracle policy)
        (make-instance 'verification-oracle
                       :system (policy-system policy)
                       :test-system (policy-test-system policy)
                       :mode :clean
                       :clear-fasls (%clear-fasls-p policy))))

(defgeneric policy-prompt-sections (policy kernel)
  (:documentation "Dial-specific prompt sections rendered above the
context view, or NIL."))

(defun %step-prompt (policy kernel)
  (let ((last-error (kernel-last-action-error kernel)))
    (format nil "~@[~A~%~%~]~@[~A~%~%~]~A~@[~%~%Last action error: ~A~@[~%~A~]~]"
            (render-tool-schemas
             (environment-action-space (kernel-environment kernel)))
            (policy-prompt-sections policy kernel)
            (compile-context (kernel-world-model kernel))
            last-error
            (and last-error (action-error-hint last-error)))))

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
       (make-decision :kind :act
                      :tool (agent-action-tool action)
                      :arguments (agent-action-arguments action)
                      :reason (or (agent-action-thought action)
                                  "agent-chosen step")))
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
         (%llm-step policy kernel)))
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
   (green-stop-spent :initform nil :accessor %green-stop-spent
                     :documentation "Guards green-stop to fire at most
once per mission: set on the first fire and never cleared.  This both
prevents an infinite loop (after a failed clean gate the still-green
incremental projection would otherwise re-fire every step) AND trades
away re-triggering on a later, genuinely-different green — past one
failed clean gate the agent must drive an explicit :finish itself."))
  (:documentation "The guided dial (spec §6): the harness holds the
agenda and invariants; the agent chooses each step."))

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
back to agent-driven steps."
  (and (policy-green-stop-p policy)
       (not (%green-stop-spent policy))
       (let ((run (last-test (world-model-projection
                              (kernel-world-model kernel) :verification))))
         (and run
              (eql 0 (test-run-failed run))
              (plusp (or (test-run-passed run) 0))))))

(defmethod %note-preempt-fired ((policy guided-policy))
  (setf (%green-stop-spent policy) t))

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
