;;;; src/agent/governor.lisp
;;;;
;;;; Governor: the progress oracle (spec §7) and its condition/restart
;;;; interventions (spec §11). It is BOTH a projection (counters are
;;;; folded from interactions, so a rebuilt world model restores them)
;;;; AND an oracle (EVALUATE reports threshold breaches). Thresholds
;;;; generalize the legacy budgets (max-patches,
;;;; max-consecutive-failed-patches, max-stalled-verify-cycles —
;;;; spec §12); wire pack budgets in via the initargs
;;;; (e.g. :max-actions (pack-budget pack :max-actions)).

(defpackage #:cl-harness/src/agent/governor
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/projection
                #:projection
                #:apply-event
                #:apply-interaction
                #:interaction-tool
                #:interaction-arguments
                #:interaction-succeeded-p
                #:interaction-result
                #:+patch-tool-names+)
  (:import-from #:cl-harness/src/agent/event
                #:event-type
                #:event-payload)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:run-tests-no-signal-reason)
  (:import-from #:cl-harness/src/agent/usage
                #:model-usage-payload-p)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict)
  (:export #:governor
           #:governor-action-count
           #:governor-patch-count
           #:governor-consecutive-failed-patches
           #:governor-stalled-verify-cycles
           #:governor-identical-action-run
           #:governor-max-consecutive-identical-actions
           #:governor-breaches
           #:governor-max-seconds
           #:governor-started
           #:governor-max-usd
           #:governor-spent-usd
           #:governor-reserve-usd
           #:governor-quiet-run
           #:governor-max-actions
           #:check-governor
           #:reset-governor-progress
           #:governor-intervention
           #:progress-stalled
           #:budget-exhausted
           #:oracle-conflict
           #:intervention-governor
           #:intervention-reason))

(in-package #:cl-harness/src/agent/governor)

(defclass governor (projection oracle)
  ((max-actions :initarg :max-actions :initform nil
                :reader governor-max-actions
                :documentation "Counts ALL environment actions,
including oracle consultations (a clean verify spends 3) — the only
replay-consistent semantic. Calibrate pack budgets accordingly.")
   (max-patches :initarg :max-patches :initform nil
                :reader governor-max-patches)
   (max-seconds :initarg :max-seconds :initform nil
                :reader governor-max-seconds
                :documentation "Wall-clock budget of this run, in seconds (a
mission spec's budget.minutes). Measured from STARTED, the governor's creation,
so a resumed mission gets the allowance afresh. NIL: no limit.")
   (started :initform (get-internal-real-time) :accessor governor-started)
   (max-usd :initarg :max-usd :initform nil
            :reader governor-max-usd
            :documentation "USD budget of the mission (a mission spec's
budget.usd; Phase 6). What was spent is what the logged model_usage metrics
cost, so a resumed mission keeps it, unlike MAX-SECONDS. NIL: no limit.")
   (spent-usd :initform 0 :accessor governor-spent-usd)
   (reserve-usd :initform 0 :accessor governor-reserve-usd
                :documentation "The last model call's reserve_usd: the room the
next call needs (its input as large plus a quarter, the max tokens out).")
   (max-consecutive-failed-patches
    :initarg :max-consecutive-failed-patches :initform 3
    :reader governor-max-consecutive-failed-patches)
   (max-stalled-verify-cycles
    :initarg :max-stalled-verify-cycles :initform 3
    :reader governor-max-stalled-verify-cycles)
   (action-count :initform 0 :accessor governor-action-count)
   (patch-count :initform 0 :accessor governor-patch-count)
   (consecutive-failed-patches
    :initform 0 :accessor governor-consecutive-failed-patches)
   (stalled-verify-cycles
    :initform 0 :accessor governor-stalled-verify-cycles
    :documentation "Failing run-tests with no patch attempt since the
previous run-tests. The initial observe-phase red verify counts as the
first cycle; the default threshold (3) accounts for that. A run-tests that
verified nothing (RUN-TESTS-NO-SIGNAL-REASON: an unresolved test name, a 0/0
run) is skipped.")
   (max-consecutive-identical-actions
    :initarg :max-consecutive-identical-actions :initform 4
    :reader governor-max-consecutive-identical-actions
    :documentation "Live blind-spot fix (2026-06-13): read-loop
paralysis and the green run-tests ping-pong are both the SAME (tool,
arguments) action repeated — invisible to failed-patch and
stalled-verify counters. NIL disables.")
   (identical-action-run
    :initform 0 :accessor governor-identical-action-run
    :documentation "Length of the current streak of identical
consecutive actions (1 = no repetition yet).")
   (last-action-signature
    :initform nil :accessor %last-action-signature)
   (quiet-run
    :initform 0 :accessor governor-quiet-run
    :documentation "Actions since the last edit attempt (a patch tool) or test
run: what the view's Budget section warns about when it grows long
(2026-11-30-budget-view-design.md).")
   (patched-since-last-verify
    :initform nil :accessor %patched-since-last-verify))
  (:documentation "Progress oracle + budget governor (spec §7/§11)."))

(defmethod oracle-name ((governor governor)) :governor)

(defun %result-int (result key)
  (when (hash-table-p result)
    (multiple-value-bind (value present-p) (gethash key result)
      (when (and present-p (integerp value)) value))))

(defun %argument-token (value)
  "Stable rendering of a top-level argument VALUE for the identical-
action signature. Nested structures collapse to constants — their
printed forms carry object addresses, which would defeat repetition
detection; scalar arguments (the loop-prone tools' case) compare
exactly."
  (typecase value
    (hash-table "#object")
    (cons "#list")
    (t (format nil "~S" value))))

(defun %action-signature (interaction)
  "Canonical \"tool|key=value&…\" string (keys sorted) identifying an
action for repetition detection."
  (let ((arguments (interaction-arguments interaction))
        (pairs '()))
    (when (hash-table-p arguments)
      (maphash (lambda (key value)
                 (push (format nil "~A=~A" key (%argument-token value))
                       pairs))
               arguments))
    (format nil "~A|~{~A~^&~}"
            (interaction-tool interaction)
            (sort pairs #'string<))))

(defmethod apply-interaction ((governor governor) interaction)
  (incf (governor-action-count governor))
  (let ((signature (%action-signature interaction)))
    (if (equal signature (%last-action-signature governor))
        (incf (governor-identical-action-run governor))
        (setf (governor-identical-action-run governor) 1
              (%last-action-signature governor) signature)))
  (let ((tool (interaction-tool interaction)))
    (if (or (member tool +patch-tool-names+ :test #'string=)
            (string= tool "run-tests"))
        (setf (governor-quiet-run governor) 0)
        (incf (governor-quiet-run governor)))
    (cond
      ((member tool +patch-tool-names+ :test #'string=)
       (incf (governor-patch-count governor))
       (setf (%patched-since-last-verify governor) t)
       (if (interaction-succeeded-p interaction)
           (setf (governor-consecutive-failed-patches governor) 0)
           (incf (governor-consecutive-failed-patches governor))))
      ((and (string= tool "run-tests")
            ;; A call that verified nothing is neither a stalled cycle nor
            ;; the verification of the last patch (Phase 2 P2b, pr25).
            (not (run-tests-no-signal-reason (interaction-result interaction))))
       (let ((failed (%result-int (interaction-result interaction)
                                  "failed")))
         (cond
           ((and failed (plusp failed))
            (if (%patched-since-last-verify governor)
                (setf (governor-stalled-verify-cycles governor) 0)
                (incf (governor-stalled-verify-cycles governor))))
           ((eql failed 0)
            (setf (governor-stalled-verify-cycles governor) 0))))
       (setf (%patched-since-last-verify governor) nil))))
  governor)

(defun governor-breaches (governor)
  "List of (category . description) threshold breaches, or NIL.
Categories: :budget (resource counts) and :progress (stall signals)."
  (let ((breaches '()))
    (flet ((breach (category limit value label)
             (when (and limit (>= value limit))
               (push (cons category
                           (format nil "~A: ~A >= ~A" label value limit))
                     breaches))))
      (breach :budget (governor-max-actions governor)
              (governor-action-count governor) "actions")
      (breach :budget (governor-max-patches governor)
              (governor-patch-count governor) "patches")
      (breach :budget (governor-max-seconds governor)
              (floor (- (get-internal-real-time) (governor-started governor))
                     internal-time-units-per-second)
              "seconds")
      (let ((max-usd (governor-max-usd governor))
            (spent (governor-spent-usd governor))
            (reserve (governor-reserve-usd governor)))
        (when (and max-usd (> (+ spent reserve) max-usd))
          (push (cons :budget (format nil "usd: $~,2F spent + $~,2F for the next call > $~,2F"
                                      spent reserve max-usd))
                breaches)))
      (breach :progress (governor-max-consecutive-failed-patches governor)
              (governor-consecutive-failed-patches governor)
              "consecutive failed patches")
      (breach :progress (governor-max-stalled-verify-cycles governor)
              (governor-stalled-verify-cycles governor)
              "stalled verify cycles")
      (breach :progress
              (governor-max-consecutive-identical-actions governor)
              (governor-identical-action-run governor)
              "identical consecutive actions"))
    (nreverse breaches)))

(defmethod evaluate ((governor governor) subject)
  (declare (ignore subject))
  (let ((breaches (governor-breaches governor)))
    (if breaches
        (make-verdict :oracle :governor :pass-p nil
                      :reason (format nil "~{~A~^; ~}"
                                      (mapcar #'cdr breaches)))
        (make-verdict :oracle :governor :pass-p t :reason nil))))

(define-condition governor-intervention (condition)
  ((governor :initarg :governor :initform nil
             :reader intervention-governor)
   (reason :initarg :reason :initform "(no reason)"
           :reader intervention-reason))
  (:report (lambda (condition stream)
             (format stream "Governor intervention: ~A"
                     (intervention-reason condition))))
  (:documentation "Base for governor interventions (spec §11). Plain
CONDITION, not ERROR — unhandled signals fall through and the run
continues; handlers choose an intervention by invoking one of the
keyword-named restarts (:demote-dial :replan :park-mission :ask-human
:abort-run)."))

(define-condition progress-stalled (governor-intervention)
  ()
  (:documentation "Stall thresholds breached (oscillating patches or
verify-without-progress)."))

(define-condition budget-exhausted (governor-intervention)
  ()
  (:documentation "Resource budget thresholds breached (actions,
patches)."))

(define-condition oracle-conflict (governor-intervention)
  ()
  (:documentation "Consulted oracles disagree. Defined as part of the
spec §11 intervention vocabulary; detection wiring arrives with the
kernel (SP5), which is the first place multiple verdicts meet."))

(defun check-governor (governor)
  "Check thresholds and signal interventions (spec §11). Restart names
are KEYWORDS so cross-package handlers can simply
(invoke-restart :replan) — the project's documented restart-name
lesson. Returns the chosen intervention keyword, or :continue when
nothing breached or no handler chose a restart."
  (dolist (breach (governor-breaches governor) :continue)
    (destructuring-bind (category . reason) breach
      (let ((outcome
              (restart-case
                  (progn (signal (ecase category
                                   (:budget 'budget-exhausted)
                                   (:progress 'progress-stalled))
                                 :governor governor :reason reason)
                         :continue)
                (:demote-dial () :demote-dial)
                (:replan () :replan)
                (:park-mission () :park-mission)
                (:ask-human () :ask-human)
                (:abort-run () :abort-run))))
        (unless (eq :continue outcome)
          (return-from check-governor outcome))))))

(defun reset-governor-progress (governor)
  "Zero the stall counters — NOT the spent budgets. A dial demotion
grants the new policy a fresh stall allowance; actions and patches
already spent stay spent (spec §6.1)."
  (setf (governor-consecutive-failed-patches governor) 0
        (governor-stalled-verify-cycles governor) 0
        (governor-identical-action-run governor) 0
        (%last-action-signature governor) nil
        (%patched-since-last-verify governor) nil)
  governor)

(defmethod apply-event ((governor governor) event)
  "A logged dial demotion grants the next level a fresh stall
allowance on replay too (SP7 resume coherence). Live runs reset twice
— imperatively at demote time and again when the dial event folds —
which is idempotent. A model_usage metric adds its cost (none when the
model's price is unknown) to what was spent, and its reservation becomes
the room the next call needs."
  (let ((payload (event-payload event)))
    (cond
      ((and (eq :decision (event-type event))
            (hash-table-p payload)
            (equal "dial" (gethash "kind" payload)))
       (reset-governor-progress governor))
      ((and (eq :metric (event-type event))
            (model-usage-payload-p payload))
       (let ((usd (gethash "usd" payload))
             (reserve (gethash "reserve_usd" payload)))
         (when (realp usd)
           (incf (governor-spent-usd governor) usd))
         (when (realp reserve)
           (setf (governor-reserve-usd governor) reserve))))))
  governor)
