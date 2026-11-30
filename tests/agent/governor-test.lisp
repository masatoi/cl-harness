;;;; tests/agent/governor-test.lisp
;;;;
;;;; Tests for src/agent/governor.lisp: progress counters folded from
;;;; interactions (legacy budgets generalized, spec §7 progress
;;;; oracle), threshold breaches, and (Task 7) condition/restart
;;;; interventions (spec §11).

(defpackage #:cl-harness/tests/agent/governor-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-event
                #:apply-interaction
                #:interaction)
  (:import-from #:cl-harness/src/agent/event
                #:make-harness-event)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/governor
                #:governor
                #:governor-action-count
                #:governor-patch-count
                #:governor-consecutive-failed-patches
                #:governor-stalled-verify-cycles
                #:governor-identical-action-run
                #:governor-breaches
                #:governor-started
                #:governor-spent-usd
                #:governor-quiet-run
                #:check-governor
                #:reset-governor-progress
                #:progress-stalled
                #:budget-exhausted
                #:oracle-conflict
                #:governor-intervention
                #:intervention-reason))

(in-package #:cl-harness/tests/agent/governor-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %interaction (tool &key result error arguments (seq 2))
  (make-instance 'interaction
                 :tool tool
                 :arguments arguments
                 :result result
                 :error-message error
                 :action-seq (1- seq)
                 :observation-seq seq))

(deftest counters-accumulate
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "lisp-read-file" :seq 1))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 2))
    (ok (= 2 (governor-action-count governor)))
    (ok (= 1 (governor-patch-count governor)))))

(deftest consecutive-failed-patches-track-and-reset
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 1
                                              :result (%hash "isError" t)))
    (apply-interaction governor (%interaction "lisp-patch-form" :seq 2
                                              :error "transport"))
    (ok (= 2 (governor-consecutive-failed-patches governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 3))
    (ok (zerop (governor-consecutive-failed-patches governor)))))

(deftest identical-action-repetition-breaches-progress
  ;; The two live blind spots — read-loop paralysis and the green
  ;; run-tests ping-pong — are both literally the SAME (tool,
  ;; arguments) action repeated. Neither failed patches nor stalled
  ;; verifies see them; this counter does.
  (let ((governor (make-instance 'governor)))
    (dotimes (i 4)
      (apply-interaction governor
                         (%interaction "lisp-read-file"
                                       :arguments (%hash "path" "src/main.lisp"
                                                         "collapsed" t)
                                       :seq (+ 2 i))))
    (ok (= 4 (governor-identical-action-run governor)))
    (let ((breach (assoc :progress (governor-breaches governor))))
      (ok breach)
      (ok (search "identical consecutive actions" (cdr breach))))))

(deftest different-action-resets-the-identical-run
  (let ((governor (make-instance 'governor)))
    (dotimes (i 3)
      (apply-interaction governor
                         (%interaction "lisp-read-file"
                                       :arguments (%hash "path" "a")
                                       :seq (+ 2 i))))
    (apply-interaction governor (%interaction "run-tests"
                                              :arguments (%hash "system" "s")
                                              :seq 6))
    (dotimes (i 3)
      (apply-interaction governor
                         (%interaction "lisp-read-file"
                                       :arguments (%hash "path" "a")
                                       :seq (+ 7 i))))
    ;; Two separate streaks of 3 — never 4 in a row.
    (ok (= 3 (governor-identical-action-run governor)))
    (ok (null (governor-breaches governor))))
  ;; Same tool with DIFFERENT arguments is not a repetition.
  (let ((governor (make-instance 'governor)))
    (dotimes (i 5)
      (apply-interaction governor
                         (%interaction "lisp-read-file"
                                       :arguments (%hash "path"
                                                         (format nil "f~A" i))
                                       :seq (+ 2 i))))
    (ok (= 1 (governor-identical-action-run governor)))
    (ok (null (governor-breaches governor)))))

(deftest stalled-verify-counts-only-without-patch
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "run-tests" :seq 1
                                              :result (%hash "failed" 1)))
    (apply-interaction governor (%interaction "run-tests" :seq 2
                                              :result (%hash "failed" 1)))
    (ok (= 2 (governor-stalled-verify-cycles governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 3))
    (apply-interaction governor (%interaction "run-tests" :seq 4
                                              :result (%hash "failed" 1)))
    (ok (zerop (governor-stalled-verify-cycles governor)))))

(deftest green-run-resets-stall
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "run-tests" :seq 1
                                              :result (%hash "failed" 1)))
    (apply-interaction governor (%interaction "run-tests" :seq 2
                                              :result (%hash "failed" 0)))
    (ok (zerop (governor-stalled-verify-cycles governor)))))

(deftest a-run-tests-call-that-verified-nothing-is-not-a-verify-cycle
  ;; Phase 2 P2b, pr25: the baseline (red), a test name that did not resolve,
  ;; the baseline again: parked at 3 stalled cycles after three actions. The
  ;; unresolved call ran no test, so it is not a cycle.
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 1
                                     :result (%hash "verdict" "fail" "passed" 576 "failed" 1)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 2
                                     :result (%hash "verdict" "unresolved"
                                                    "passed" 0 "failed" 1)))
    (ok (= 1 (governor-stalled-verify-cycles governor)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 3
                                     :result (%hash "verdict" "fail" "passed" 576 "failed" 1)))
    (ok (= 2 (governor-stalled-verify-cycles governor)))
    (ok (null (governor-breaches governor)))))

(deftest a-patch-stays-unverified-through-a-call-that-verified-nothing
  ;; A 0/0 run on the wrong system neither resets the stall like a green run
  ;; nor uses up the patch: the next real run is the patch's verification.
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 1
                                     :result (%hash "verdict" "fail" "passed" 5 "failed" 1)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 2
                                     :result (%hash "verdict" "fail" "passed" 5 "failed" 1)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 3
                                     :result (%hash "verdict" "result-unknown"
                                                    "passed" 0 "failed" 0)))
    (ok (= 2 (governor-stalled-verify-cycles governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 4))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 5
                                     :result (%hash "passed" 0 "failed" 0)))
    (apply-interaction governor
                       (%interaction "run-tests" :seq 6
                                     :result (%hash "verdict" "fail" "passed" 5 "failed" 1)))
    (ok (zerop (governor-stalled-verify-cycles governor)))))

(deftest the-wall-clock-is-a-budget
  ;; A mission spec's budget.minutes (Phase 4 design §2): the run's own wall
  ;; clock, not the log's, so a resumed mission starts its allowance afresh.
  (let ((governor (make-instance 'governor :max-seconds 600)))
    (ok (null (governor-breaches governor)))
    (setf (governor-started governor)
          (- (get-internal-real-time) (* 601 internal-time-units-per-second)))
    (let ((breach (find :budget (governor-breaches governor) :key #'car)))
      (ok breach)
      (ok (search "seconds: 601 >= 600" (cdr breach))))))

(deftest the-usd-budget-folds-the-model-usage
  ;; Phase 6 cost budget: what was spent is what the logged model_usage
  ;; metrics cost (so a resumed mission keeps it), and a step is not taken
  ;; when the last call's reservation no longer fits.
  (let ((governor (make-instance 'governor :max-usd 1)))
    (flet ((usage (usd reserve seq)
             (apply-event governor
                          (make-harness-event :metric
                                              (%hash "kind" "model_usage"
                                                     "usd" usd "reserve_usd" reserve)
                                              :seq seq))))
      (usage 0.3d0 0.4d0 1)
      (ok (null (governor-breaches governor)))
      (ok (< (abs (- 0.3d0 (governor-spent-usd governor))) 1d-9))
      (testing "a call at no known price adds nothing"
        (usage nil nil 2)
        (ok (< (abs (- 0.3d0 (governor-spent-usd governor))) 1d-9)))
      (usage 0.35d0 0.4d0 3)
      (let ((breach (find :budget (governor-breaches governor) :key #'car)))
        (ok breach)
        (ok (search "usd: $0.65 spent + $0.40 for the next call > $1.00" (cdr breach))))))
  (testing "without a budget, spending breaches nothing"
    (let ((governor (make-instance 'governor)))
      (apply-event governor (make-harness-event :metric
                                                (%hash "kind" "model_usage"
                                                       "usd" 50d0 "reserve_usd" 1d0)
                                                :seq 1))
      (ok (null (governor-breaches governor))))))

(deftest the-quiet-run-counts-actions-since-an-edit-or-a-test-run
  ;; 2026-11-30-budget-view-design.md §2
  (let ((governor (make-instance 'governor)))
    (dotimes (i 3)
      (apply-interaction governor (%interaction "lisp-read-file" :seq (+ 2 i)
                                                :arguments (%hash "name_pattern" (format nil "f~D" i)))))
    (ok (= 3 (governor-quiet-run governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 10))
    (ok (zerop (governor-quiet-run governor)) "an edit ends the run")
    (apply-interaction governor (%interaction "clgrep-search" :seq 11))
    (ok (= 1 (governor-quiet-run governor)))
    (apply-interaction governor (%interaction "run-tests" :seq 12 :result (%hash "failed" 1)))
    (ok (zerop (governor-quiet-run governor)) "so does a test run")))

(deftest evaluate-reports-breaches
  (let ((governor (make-instance 'governor
                                 :max-actions 2
                                 :max-consecutive-failed-patches 2)))
    (ok (verdict-pass-p (evaluate governor nil)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 1
                                              :result (%hash "isError" t)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 2
                                              :result (%hash "isError" t)))
    (let ((verdict (evaluate governor nil)))
      (ok (not (verdict-pass-p verdict)))
      (ok (search "actions" (verdict-reason verdict)))
      (ok (search "consecutive failed patches" (verdict-reason verdict))))))

(deftest no-breach-continues
  (ok (eq :continue (check-governor (make-instance 'governor)))))

(deftest unhandled-signal-continues
  (let ((governor (make-instance 'governor :max-actions 1)))
    (apply-interaction governor (%interaction "lisp-read-file" :seq 1))
    (ok (eq :continue (check-governor governor)))))

(deftest handler-chooses-replan-on-stall
  (let ((governor (make-instance 'governor :max-stalled-verify-cycles 1)))
    (apply-interaction governor (%interaction "run-tests" :seq 1
                                              :result (%hash "failed" 1)))
    (ok (eq :replan
            (handler-bind ((progress-stalled
                             (lambda (condition)
                               (declare (ignore condition))
                               (invoke-restart :replan))))
              (check-governor governor))))))

(deftest budget-breach-signals-budget-exhausted
  (let ((governor (make-instance 'governor :max-actions 1))
        (caught nil))
    (apply-interaction governor (%interaction "repl-eval" :seq 1))
    (ok (eq :abort-run
            (handler-bind ((budget-exhausted
                             (lambda (condition)
                               (setf caught (intervention-reason condition))
                               (invoke-restart :abort-run))))
              (check-governor governor))))
    (ok (search "actions" caught))))

(deftest intervention-conditions-print-bare
  (dolist (type '(governor-intervention progress-stalled
                  budget-exhausted oracle-conflict))
    (ok (stringp (princ-to-string (make-condition type))))))

(deftest reset-clears-stalls-but-not-budgets
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "lisp-edit-form" :seq 1
                                              :result (%hash "isError" t)))
    (apply-interaction governor (%interaction "run-tests" :seq 2
                                              :result (%hash "failed" 1)))
    (reset-governor-progress governor)
    (ok (zerop (governor-consecutive-failed-patches governor)))
    (ok (zerop (governor-stalled-verify-cycles governor)))
    (ok (= 2 (governor-action-count governor)))
    (ok (= 1 (governor-patch-count governor)))))

(deftest dial-events-reset-stalls-on-fold
  ;; SP7 replay coherence (SP6 final-review deferred item): a logged
  ;; dial demotion grants the fresh stall allowance on replay too.
  (let ((governor (make-instance 'governor)))
    (apply-interaction governor (%interaction "run-tests" :seq 1
                                              :result (%hash "failed" 1)))
    (ok (= 1 (governor-stalled-verify-cycles governor)))
    (apply-event governor
                 (make-harness-event :decision
                                     (%hash "kind" "dial"
                                            "text" "demoted")
                                     :seq 2))
    (ok (zerop (governor-stalled-verify-cycles governor)))))
