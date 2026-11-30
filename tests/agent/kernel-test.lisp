;;;; tests/agent/kernel-test.lisp
;;;;
;;;; Tests for src/agent/kernel.lisp: the L3 loop (spec §6) with a fake
;;;; environment that honors the real contract (records its
;;;; interactions into the event log) and local test policies.

(defpackage #:cl-harness/tests/agent/kernel-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/event
                #:event-type
                #:event-payload)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log
                #:emit-event
                #:read-events)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-interaction
                #:interaction)
  (:import-from #:cl-harness/src/agent/environment
                #:environment
                #:perform-action
                #:environment-close)
  (:import-from #:cl-harness/src/agent/world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/exploration-ledger
                #:findings
                #:finding-hypothesis)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict
                #:verdict-pass-p)
  (:import-from #:cl-harness/src/agent/governor
                #:governor
                #:governor-spent-usd)
  (:import-from #:cl-harness/src/agent/model
                #:make-chat-message)
  (:import-from #:cl-harness/src/agent/anthropic
                #:make-anthropic-provider)
  (:import-from #:cl-harness/src/agent/usage
                #:call-model)
  (:import-from #:cl-harness/src/agent/kernel
                #:control-policy
                #:decide
                #:handle-intervention
                #:policy-stop-gate
                #:make-decision
                #:make-kernel
                #:kernel-world-model
                #:kernel-step-count
                #:kernel-last-verdict
                #:kernel-last-result
                #:kernel-last-action-error
                #:run-kernel))

(in-package #:cl-harness/tests/agent/kernel-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defmacro with-log ((log path) &body body)
  `(uiop:with-temporary-file (:pathname ,path :type "jsonl")
     (uiop:delete-file-if-exists ,path)
     (let ((,log (open-event-log ,path)))
       ,@body)))

(defclass fake-environment (environment)
  ((log :initarg :log :reader fake-log)
   (handlers :initarg :handlers :initform nil :accessor fake-handlers
             :documentation "List of (tool args → result hash) fns,
consumed one per action; default returns {\"ok\":true}.")
   (closed-p :initform nil :accessor fake-closed-p))
  (:documentation "Honors the real environment contract: every action
and its observation are recorded into the event log."))

(defmethod perform-action ((env fake-environment) tool arguments)
  (emit-event (fake-log env) :action
              (%hash "tool" tool "arguments" (or arguments (%hash))))
  (let ((handler (or (pop (fake-handlers env))
                     (lambda (tool arguments)
                       (declare (ignore tool arguments))
                       (%hash "ok" t)))))
    (handler-case
        (let ((result (funcall handler tool arguments)))
          (emit-event (fake-log env) :observation
                      (%hash "tool" tool "result" result))
          result)
      (error (condition)
        (emit-event (fake-log env) :observation
                    (%hash "tool" tool
                           "error" (format nil "~A" condition)))
        (error condition)))))

(defmethod environment-close ((env fake-environment))
  (setf (fake-closed-p env) t))

(defclass script-policy (control-policy)
  ((decisions :initarg :decisions :accessor script-decisions)))

(defmethod decide ((policy script-policy) kernel)
  (declare (ignore kernel))
  (pop (script-decisions policy)))

(defclass yes-oracle (oracle) ())
(defmethod oracle-name ((oracle yes-oracle)) :yes)
(defmethod evaluate ((oracle yes-oracle) subject)
  (declare (ignore subject))
  (make-verdict :oracle :yes :pass-p t :reason nil))

(deftest finish-decision-completes-the-run
  (with-log (log path)
    (let ((kernel (make-kernel
                   :environment (make-instance 'fake-environment :log log)
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions (list (make-decision
                                              :kind :finish
                                              :reason "done"))))))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :done status))
        (ok (equal "done" reason)))
      (ok (= 1 (kernel-step-count kernel)))
      (ok (find :decision (read-events path) :key #'event-type)))))

(deftest act-performs-and-stores-result
  (with-log (log path)
    (let ((kernel (make-kernel
                   :environment (make-instance 'fake-environment :log log)
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions
                            (list (make-decision :kind :act :tool "x"
                                                 :arguments (%hash "a" 1)
                                                 :reason "poke")
                                  (make-decision :kind :finish
                                                 :reason "ok"))))))
      (ok (eq :done (run-kernel kernel)))
      (ok (hash-table-p (kernel-last-result kernel)))
      (ok (= 2 (kernel-step-count kernel)))
      (let ((types (mapcar #'event-type (read-events path))))
        (ok (= 2 (count :decision types)))
        (ok (= 1 (count :action types)))
        (ok (= 1 (count :observation types)))))))

(deftest act-errors-are-captured-not-fatal
  (with-log (log path)
    (let ((kernel (make-kernel
                   :environment (make-instance
                                 'fake-environment :log log
                                 :handlers (list (lambda (tool arguments)
                                                   (declare (ignore tool
                                                                    arguments))
                                                   (error "denied"))))
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions
                            (list (make-decision :kind :act :tool "x"
                                                 :reason "try")
                                  (make-decision :kind :finish
                                                 :reason "saw error"))))))
      (ok (eq :done (run-kernel kernel)))
      (ok (search "denied" (kernel-last-action-error kernel)))
      (ok (null (kernel-last-result kernel))))))

(deftest consult-stores-verdict-and-records-event
  (with-log (log path)
    (let ((kernel (make-kernel
                   :environment (make-instance 'fake-environment :log log)
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions
                            (list (make-decision :kind :consult
                                                 :oracle (make-instance
                                                          'yes-oracle)
                                                 :reason "ask")
                                  (make-decision :kind :finish
                                                 :reason "ok"))))))
      (ok (eq :done (run-kernel kernel)))
      (ok (verdict-pass-p (kernel-last-verdict kernel)))
      (ok (find :oracle-result (read-events path) :key #'event-type)))))

(deftest governor-intervention-halts-the-run
  (with-log (log path)
    (let* ((governor (make-instance 'governor :max-actions 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance
                             'script-policy
                             :decisions
                             (list (make-decision :kind :act :tool "x"
                                                  :reason "1")
                                   (make-decision :kind :act :tool "x"
                                                  :reason "2"))))))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :given-up status))
        (ok (search "governor" reason)))
      (ok (= 1 (kernel-step-count kernel))))))

(deftest max-steps-exhaustion-gives-up
  (with-log (log path)
    (let ((kernel (make-kernel
                   :environment (make-instance 'fake-environment :log log)
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions
                            (loop repeat 10
                                  collect (make-decision :kind :act
                                                         :tool "x"
                                                         :reason "spin"))))))
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 3)
        (ok (eq :given-up status))
        (ok (search "maximum steps" reason)))
      (ok (= 3 (kernel-step-count kernel)))
      ;; Every step's decision is on the record.
      (ok (= 3 (count :decision (mapcar #'event-type
                                        (read-events path))))))))

(defun %stall-interaction ()
  (make-instance 'interaction
                 :tool "run-tests"
                 :result (%hash "failed" 1)
                 :action-seq 1 :observation-seq 2))

(deftest record-decision-feeds-the-ledger
  (with-log (log path)
    (declare (ignorable path))
    (let ((kernel (make-kernel
                   :environment (make-instance 'fake-environment :log log)
                   :event-log log
                   :policy (make-instance
                            'script-policy
                            :decisions
                            (list (make-decision
                                   :kind :record
                                   :payload (%hash "kind" "finding"
                                                   "hypothesis" "h"
                                                   "probe" "p"
                                                   "finding" "f"
                                                   "decision" "d")
                                   :reason "note insight")
                                  (make-decision :kind :finish
                                                 :reason "ok"))))))
      (ok (eq :done (run-kernel kernel)))
      (let ((ledger (world-model-projection (kernel-world-model kernel)
                                            :exploration)))
        (ok (= 1 (length (findings ledger))))
        (ok (equal "h" (finding-hypothesis (first (findings ledger)))))))))

(defclass demoting-policy (script-policy) ())

(defmethod cl-harness/src/agent/kernel:handle-intervention
    ((policy demoting-policy) condition)
  (declare (ignore condition))
  :demote-dial)

(deftest demote-intervention-continues-and-is-recorded
  (with-log (log path)
    (let* ((governor (make-instance 'governor
                                    :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance
                             'demoting-policy
                             :decisions
                             (list (make-decision :kind :finish
                                                  :reason "after demote"))))))
      (apply-interaction governor (%stall-interaction))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :done status))
        (ok (equal "after demote" reason)))
      (ok (find-if (lambda (event)
                     (and (eq :decision (event-type event))
                          (equal "dial" (gethash "kind"
                                                 (event-payload event)))))
                   (read-events path))))))

(defclass parking-policy (script-policy) ())

(defmethod cl-harness/src/agent/kernel:handle-intervention
    ((policy parking-policy) condition)
  (declare (ignore condition))
  :park-mission)

(deftest park-restart-parks-the-kernel
  (with-log (log path)
    (declare (ignorable path))
    (let* ((governor (make-instance 'governor
                                    :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance
                             'parking-policy
                             :decisions
                             (list (make-decision :kind :finish
                                                  :reason "never"))))))
      (apply-interaction governor (%stall-interaction))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :parked status))
        (ok (search "PARK-MISSION" reason))))))

(defclass calling-policy (control-policy)
  ((provider :initarg :provider :reader calling-provider))
  (:documentation "Calls the model once a step, then finishes."))

(defmethod decide ((policy calling-policy) kernel)
  (declare (ignore kernel))
  (call-model (calling-provider policy) (list (make-chat-message "user" "go")))
  (make-decision :kind :finish :reason "called the model"))

(defun %claude ()
  "Claude Opus 5.5 on a fake transport: each reply used 100 tokens in, 10 out."
  (make-anthropic-provider
   :api-key "sk-ant-test"
   :transport (lambda (url headers body)
                (declare (ignore url headers body))
                (values "{\"type\":\"message\",\"role\":\"assistant\",\"model\":\"claude-opus-5-5\",
                          \"content\":[{\"type\":\"text\",\"text\":\"ok\"}],
                          \"stop_reason\":\"end_turn\",
                          \"usage\":{\"input_tokens\":100,\"output_tokens\":10}}"
                        200 (make-hash-table :test #'equal)))))

(deftest a-step-logs-its-model-calls
  (with-log (log path)
    (let* ((governor (make-instance 'governor))
           (kernel (make-kernel :environment (make-instance 'fake-environment :log log)
                                :event-log log
                                :governor governor
                                :policy (make-instance 'calling-policy :provider (%claude)))))
      (ok (eq :done (run-kernel kernel)))
      (let ((usage (find :metric (read-events path) :key #'event-type)))
        (ok usage)
        (ok (equal "model_usage" (gethash "kind" (event-payload usage))))
        (ok (= 100 (gethash "input_tokens" (event-payload usage)))))
      (ok (plusp (governor-spent-usd governor)) "the governor folded what it cost"))))

(deftest a-call-past-the-budget-parks-the-mission
  ;; Phase 6: the reservation of one call (16000 output tokens at $20 per
  ;; million) is more than the whole budget, so nothing is sent.
  (with-log (log path)
    (let ((kernel (make-kernel :environment (make-instance 'fake-environment :log log)
                               :event-log log
                               :governor (make-instance 'governor :max-usd 1/10)
                               :policy (make-instance 'calling-policy :provider (%claude)))))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :parked status))
        (ok (eql 0 (search "budget: " reason))))
      (let ((events (read-events path)))
        (ok (null (find :metric events :key #'event-type)) "no call was made")
        (ok (find-if (lambda (event)
                       (let ((text (gethash "text" (event-payload event))))
                         (and (stringp text) (eql 0 (search "park — budget: " text)))))
                     events)
            "the park is recorded")))))

(deftest park-intervention-is-recorded-with-breach-detail
  ;; Parked missions previously left no terminal event — the log just
  ;; stopped, and the miner could not tell a park from a truncated
  ;; run. The gate must record WHY (the governor breach) before
  ;; halting.
  (with-log (log path)
    (let* ((governor (make-instance 'governor
                                    :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance
                             'parking-policy
                             :decisions
                             (list (make-decision :kind :finish
                                                  :reason "never"))))))
      (apply-interaction governor (%stall-interaction))
      (ok (eq :parked (run-kernel kernel)))
      (let ((park-event
              (find-if (lambda (event)
                         (and (eq :decision (event-type event))
                              (let ((text (gethash "text"
                                                   (event-payload event))))
                                (and (stringp text)
                                     (<= 4 (length text))
                                     (string= "park" text :end2 4)))))
                       (read-events path))))
        (ok park-event)
        (let ((text (gethash "text" (event-payload park-event))))
          (ok (search "PARK-MISSION" text))
          ;; The governor's breach description survives into the log.
          (ok (search "stalled verify cycles" text)))))))

(defclass no-oracle (oracle) ())
(defmethod oracle-name ((oracle no-oracle)) :no)
(defmethod evaluate ((oracle no-oracle) subject)
  (declare (ignore subject))
  (make-verdict :oracle :no :pass-p nil :reason "still red"))

(defclass gated-parking-policy (parking-policy)
  ((gate :initarg :gate :reader policy-gate)))

(defmethod policy-stop-gate ((policy gated-parking-policy) kernel)
  (declare (ignore kernel))
  (policy-gate policy))

(defun %run-into-a-park (log gate)
  "Run a kernel whose governor parks it on its first step, under a policy whose
stop gate is GATE; (values status reason)."
  (let* ((governor (make-instance 'governor :max-stalled-verify-cycles 1))
         (kernel (make-kernel
                  :environment (make-instance 'fake-environment :log log)
                  :event-log log
                  :governor governor
                  :policy (make-instance 'gated-parking-policy
                                         :gate gate
                                         :decisions (list (make-decision :kind :finish
                                                                         :reason "never"))))))
    (apply-interaction governor (%stall-interaction))
    (run-kernel kernel)))

(deftest a-park-with-a-green-stop-gate-is-done
  ;; A run can stop with the task's tests green while the harness does not look:
  ;; a mission parked on its action budget the step before its finish (Phase 5
  ;; smoke), and a correct fix parked on four refused writes before any test ran
  ;; on it (2026-11-30 P2c on Ornith-1.5, pr164-r3).
  (with-log (log path)
    (multiple-value-bind (status reason) (%run-into-a-park log (make-instance 'yes-oracle))
      (ok (eq :done status))
      (ok (search "clean verification green" reason))
      (ok (search "stalled verify cycles" reason) "the breach it would have parked on stays"))
    (ok (find :oracle-result (read-events path) :key #'event-type)
        "the gate's verdict is in the log, as I3 needs")))

(deftest a-park-with-a-red-stop-gate-stays-parked
  (with-log (log path)
    (multiple-value-bind (status reason) (%run-into-a-park log (make-instance 'no-oracle))
      (ok (eq :parked status))
      (ok (search "PARK-MISSION" reason)))
    (ok (find :oracle-result (read-events path) :key #'event-type) "the gate was consulted")))

(defclass gated-aborting-policy (script-policy)
  ((gate :initarg :gate :reader policy-gate)))

(defmethod policy-stop-gate ((policy gated-aborting-policy) kernel)
  (declare (ignore kernel))
  (policy-gate policy))

(deftest an-abort-with-a-green-stop-gate-is-done-too
  ;; Outside a mission the governor's breach aborts the run (the CONTROL-POLICY
  ;; default): a green gate is the same evidence there.
  (with-log (log path)
    (let* ((governor (make-instance 'governor :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance 'gated-aborting-policy
                                           :gate (make-instance 'yes-oracle)
                                           :decisions (list (make-decision :kind :finish
                                                                           :reason "never"))))))
      (apply-interaction governor (%stall-interaction))
      (ok (eq :done (run-kernel kernel)))
      (ok (find :oracle-result (read-events path) :key #'event-type)))))

(deftest governor-abort-is-recorded-as-give-up
  ;; Policy give-ups were already logged via the decision path, but a
  ;; governor-initiated abort bypassed it — same observability hole as
  ;; the park case. The give-up prefix keeps the miner's existing
  ;; extractor working.
  (with-log (log path)
    (let* ((governor (make-instance 'governor
                                    :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    ;; script-policy inherits the strict default
                    ;; HANDLE-INTERVENTION → :abort-run.
                    :policy (make-instance
                             'script-policy
                             :decisions
                             (list (make-decision :kind :finish
                                                  :reason "never"))))))
      (apply-interaction governor (%stall-interaction))
      (ok (eq :given-up (run-kernel kernel)))
      (let ((give-up-event
              (find-if (lambda (event)
                         (and (eq :decision (event-type event))
                              (let ((text (gethash "text"
                                                   (event-payload event))))
                                (and (stringp text)
                                     (<= 7 (length text))
                                     (string= "give-up" text :end2 7)))))
                       (read-events path))))
        (ok give-up-event)
        (let ((text (gethash "text" (event-payload give-up-event))))
          (ok (search "ABORT-RUN" text))
          (ok (search "stalled verify cycles" text)))))))

(deftest tool-error-results-set-last-action-error
  ;; A tool-level failure (isError result) must reach the policy's
  ;; next prompt like a transport error does — guided live run 6: the
  ;; agent read a wrong path, saw NOTHING about the failure, and spun
  ;; into a thinking runaway.
  (with-log (log path)
    (declare (ignorable path))
    (let* ((env (make-instance
                 'fake-environment :log log
                 :handlers
                 (list (lambda (tool arguments)
                         (declare (ignore tool arguments))
                         (%hash "isError" t
                                "content"
                                (list (%hash "type" "text"
                                             "text" "File not found: tests/test.lisp")))))))
           (kernel (make-kernel
                    :environment env
                    :event-log log
                    :policy (make-instance
                             'script-policy
                             :decisions
                             (list (make-decision
                                    :kind :act :tool "lisp-read-file"
                                    :arguments (%hash "path" "tests/test.lisp")
                                    :reason "read")
                                   (make-decision :kind :finish
                                                  :reason "ok"))))))
      (run-kernel kernel)
      (ok (search "File not found"
                  (kernel-last-action-error kernel))))))

(defclass replanning-policy (script-policy) ())

(defmethod cl-harness/src/agent/kernel:handle-intervention
    ((policy replanning-policy) condition)
  (declare (ignore condition))
  :replan)

(deftest kernel-unhandled-restart-halts
  (with-log (log path)
    (declare (ignorable path))
    (let* ((governor (make-instance 'governor
                                    :max-stalled-verify-cycles 1))
           (kernel (make-kernel
                    :environment (make-instance 'fake-environment :log log)
                    :event-log log
                    :governor governor
                    :policy (make-instance
                             'replanning-policy
                             :decisions
                             (list (make-decision :kind :finish
                                                  :reason "never"))))))
      (apply-interaction governor (%stall-interaction))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :given-up status))
        (ok (search "REPLAN" reason))))))
