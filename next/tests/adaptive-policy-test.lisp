;;;; next/tests/adaptive-policy-test.lisp
;;;;
;;;; Tests for next/src/adaptive-policy.lisp (spec §6.1): demote one
;;;; dial level on progress stalls — same kernel, same world model —
;;;; with the governor's stall counters reset; budgets stay spent.

(defpackage #:cl-harness-next/tests/adaptive-policy-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:make-mcp-client)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log
                #:emit-event
                #:read-events)
  (:import-from #:cl-harness/src/agent/event
                #:event-type
                #:event-payload
                #:make-harness-event)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-event)
  (:import-from #:cl-harness/src/agent/world-model
                #:world-model-projection
                #:make-world-model
                #:build-world-model)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:clean-verified-p)
  (:import-from #:cl-harness/src/agent/governor
                #:governor
                #:governor-consecutive-failed-patches
                #:progress-stalled
                #:budget-exhausted)
  (:import-from #:cl-harness/src/agent/kernel
                #:control-policy
                #:decide
                #:make-decision
                #:decision-kind
                #:handle-intervention
                #:policy-stop-gate
                #:make-kernel
                #:kernel-world-model
                #:run-kernel)
  (:import-from #:cl-harness-next/src/llm-policies
                #:self-directed-policy)
  (:import-from #:cl-harness/src/agent/scripted-policy
                #:scripted-fix-policy)
  (:import-from #:cl-harness-next/src/adaptive-policy
                #:adaptive-policy
                #:policy-level-index))

(in-package #:cl-harness-next/tests/adaptive-policy-test)

;; The dial-transport and canned JSON live in llm-policies-test;
;; tests here import that package's package-qualified symbols would
;; couple test files, so the transport is duplicated minimally.
(defclass stall-transport (cl-harness/src/agent/mcp-client:mcp-transport)
  ((fixed-p :initform nil :accessor stall-fixed-p)))

(defmethod cl-harness/src/agent/mcp-client:transport-send-request
    ((transport stall-transport) body)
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
                            "{\"name\":\"lisp-patch-form\"}]}")))
      ((equal method "tools/call")
       (let ((tool (gethash "name" (gethash "params" parsed))))
         (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":~A}" id
                 (cond
                   ;; lisp-edit-form is broken in this world; only
                   ;; lisp-patch-form fixes.
                   ((equal tool "lisp-edit-form")
                    (concatenate 'string
                                 "{\"isError\":true,\"content\":"
                                 "[{\"type\":\"text\","
                                 "\"text\":\"form not found\"}]}"))
                   ((equal tool "lisp-patch-form")
                    (setf (stall-fixed-p transport) t)
                    "{\"content\":[]}")
                   ((equal tool "run-tests")
                    (if (stall-fixed-p transport)
                        "{\"passed\":3,\"failed\":0}"
                        "{\"passed\":2,\"failed\":1}"))
                   (t "{\"content\":[]}")))))
      (t (error "unexpected method ~S" method)))))

(defparameter *edit-json*
  (concatenate 'string
               "{\"type\":\"tool_call\",\"tool\":\"lisp-edit-form\","
               "\"arguments\":{\"file_path\":\"a.lisp\","
               "\"form_type\":\"defun\",\"form_name\":\"f\","
               "\"operation\":\"replace\",\"content\":\"x\"}}"))

(defparameter *patch-form-json*
  (concatenate 'string
               "{\"type\":\"tool_call\",\"tool\":\"lisp-patch-form\","
               "\"arguments\":{\"file_path\":\"a.lisp\","
               "\"form_name\":\"f\",\"old_text\":\"a\","
               "\"new_text\":\"b\"}}"))

(defun %levels (&rest policies) policies)

(deftest stall-demotes-and-resets-the-governor
  (let ((governor (make-instance 'governor))
        (adaptive (make-instance
                   'adaptive-policy
                   :levels (%levels :level-a :level-b))))
    (setf (governor-consecutive-failed-patches governor) 3)
    (ok (eq :demote-dial
            (handle-intervention adaptive
                                 (make-condition 'progress-stalled
                                                 :governor governor))))
    (ok (= 1 (policy-level-index adaptive)))
    (ok (zerop (governor-consecutive-failed-patches governor)))))

(deftest stall-at-the-last-level-aborts
  (let ((adaptive (make-instance 'adaptive-policy
                                 :levels (%levels :only))))
    (ok (eq :abort-run
            (handle-intervention adaptive
                                 (make-condition 'progress-stalled))))
    (ok (zerop (policy-level-index adaptive)))))

(deftest budget-exhaustion-always-aborts
  (let ((adaptive (make-instance 'adaptive-policy
                                 :levels (%levels :level-a :level-b))))
    (ok (eq :abort-run
            (handle-intervention adaptive
                                 (make-condition 'budget-exhausted))))
    (ok (zerop (policy-level-index adaptive)))))

(defclass gated-level (control-policy)
  ((gate :initarg :gate :reader level-gate)))

(defmethod policy-stop-gate ((policy gated-level) kernel)
  (declare (ignore kernel))
  (level-gate policy))

(deftest the-stop-gate-is-the-current-levels
  ;; The adaptive dial decides through its current level, so the gate the kernel
  ;; consults before a halt is that level's too.
  (let ((adaptive (make-instance 'adaptive-policy
                                 :levels (%levels (make-instance 'gated-level :gate :upper)
                                                  (make-instance 'gated-level :gate :lower)))))
    (ok (eq :upper (policy-stop-gate adaptive nil)))
    (setf (policy-level-index adaptive) 1)
    (ok (eq :lower (policy-stop-gate adaptive nil)))))

(deftest stalled-self-directed-demotes-to-scripted-and-finishes
  (uiop:with-temporary-file (:pathname log-path :type "jsonl")
    (uiop:delete-file-if-exists log-path)
    (let* ((log (open-event-log log-path))
           (environment (make-cl-mcp-environment
                         :client (make-mcp-client
                                  (make-instance 'stall-transport))
                         :condition :runtime-native
                         :event-log log))
           (self-directed (make-instance
                           'self-directed-policy
                           :system "s" :test-system "s/tests"
                           :step-fn (lambda (prompt)
                                      (declare (ignore prompt))
                                      *edit-json*)))
           (scripted (make-instance
                      'scripted-fix-policy
                      :system "s" :test-system "s/tests"
                      :diagnose-fn (lambda (view)
                                     (declare (ignore view))
                                     *patch-form-json*)))
           (kernel (make-kernel
                    :environment environment
                    :event-log log
                    :governor (make-instance
                               'governor
                               :max-consecutive-failed-patches 2)
                    :policy (make-instance
                             'adaptive-policy
                             :levels (list self-directed scripted)))))
      (multiple-value-bind (status reason) (run-kernel kernel)
        (ok (eq :done status))
        (ok (search "clean" reason)))
      (ok (clean-verified-p
           (world-model-projection (kernel-world-model kernel)
                                   :verification)))
      (ok (find-if (lambda (event)
                     (and (eq :decision (event-type event))
                          (equal "dial" (gethash "kind"
                                                 (event-payload event)))))
                   (read-events log-path))))))

(defun %dial-event (seq)
  (make-harness-event :decision
                      (alexandria:plist-hash-table
                       (list "kind" "dial" "text" "demoted")
                       :test #'equal)
                      :seq seq))

(deftest replay-restores-the-dial-level
  ;; SP7 resume coherence: a cold rebuild over a log with two dial
  ;; demotions puts a fresh adaptive policy at level 2.
  (uiop:with-temporary-file (:pathname path :type "jsonl")
    (uiop:delete-file-if-exists path)
    (let ((log (open-event-log path)))
      (emit-event log :decision
                  (alexandria:plist-hash-table
                   (list "kind" "dial" "text" "demoted") :test #'equal))
      (emit-event log :decision
                  (alexandria:plist-hash-table
                   (list "kind" "dial" "text" "demoted") :test #'equal)))
    (let ((adaptive (make-instance 'adaptive-policy
                                   :levels (%levels :a :b :c))))
      (build-world-model path
                         :world-model (make-world-model
                                       :projections (list :policy adaptive)))
      (ok (= 2 (policy-level-index adaptive))))))

(deftest live-demotion-does-not-double-count
  ;; The imperative demote-time update and the later event fold must
  ;; agree (absolute derivation, not double increment).
  (let ((adaptive (make-instance 'adaptive-policy
                                 :levels (%levels :a :b :c))))
    (ok (eq :demote-dial
            (handle-intervention adaptive
                                 (make-condition 'progress-stalled))))
    (ok (= 1 (policy-level-index adaptive)))
    (apply-event adaptive (%dial-event 5))
    (ok (= 1 (policy-level-index adaptive)))))

(defclass give-up-policy (control-policy) ())

(defmethod decide ((policy give-up-policy) kernel)
  (declare (ignore kernel))
  (make-decision :kind :give-up :reason "I quit"))

(defclass finish-policy (control-policy) ())

(defmethod decide ((policy finish-policy) kernel)
  (declare (ignore kernel))
  (make-decision :kind :finish :reason "done by the lower rung"))

(deftest give-up-demotes-to-the-next-rung-this-step
  ;; A sub-level :give-up demotes to the lower rung and re-decides THIS
  ;; step (a give-up never reaches the governor) — the bottom rung's
  ;; decision is returned and a dial event is logged.
  (uiop:with-temporary-file (:pathname log-path :type "jsonl")
    (uiop:delete-file-if-exists log-path)
    (let* ((log (open-event-log log-path))
           (adaptive (make-instance 'adaptive-policy
                                    :levels (list (make-instance 'give-up-policy)
                                                  (make-instance 'finish-policy))))
           (kernel (make-kernel :environment nil :event-log log
                                :governor (make-instance 'governor)
                                :policy adaptive)))
      (let ((decision (decide adaptive kernel)))
        (ok (eq :finish (decision-kind decision)))
        (ok (= 1 (policy-level-index adaptive))))
      (ok (find-if (lambda (e)
                     (and (eq :decision (event-type e))
                          (equal "dial" (gethash "kind" (event-payload e)))))
                   (read-events log-path))))))

(deftest give-up-at-the-bottom-rung-escapes
  ;; When the lowest rung itself gives up, :give-up is returned (no
  ;; infinite demotion).
  (uiop:with-temporary-file (:pathname log-path :type "jsonl")
    (uiop:delete-file-if-exists log-path)
    (let* ((log (open-event-log log-path))
           (adaptive (make-instance 'adaptive-policy
                                    :levels (list (make-instance 'give-up-policy)
                                                  (make-instance 'give-up-policy))))
           (kernel (make-kernel :environment nil :event-log log
                                :governor (make-instance 'governor)
                                :policy adaptive)))
      (let ((decision (decide adaptive kernel)))
        (ok (eq :give-up (decision-kind decision))))
      (ok (= 1 (policy-level-index adaptive))))))

(deftest chained-give-ups-demote-through-to-a-finishing-rung
  ;; guided -> scripted -> template-fix shape: two successive give-ups must
  ;; demote twice in one step and reach the bottom rung, not terminate at the
  ;; middle.
  (uiop:with-temporary-file (:pathname log-path :type "jsonl")
    (uiop:delete-file-if-exists log-path)
    (let* ((log (open-event-log log-path))
           (adaptive (make-instance 'adaptive-policy
                                    :levels (list (make-instance 'give-up-policy)
                                                  (make-instance 'give-up-policy)
                                                  (make-instance 'finish-policy))))
           (kernel (make-kernel :environment nil :event-log log
                                :governor (make-instance 'governor)
                                :policy adaptive)))
      (let ((decision (decide adaptive kernel)))
        (ok (eq :finish (decision-kind decision)))
        (ok (= 2 (policy-level-index adaptive)))))))
