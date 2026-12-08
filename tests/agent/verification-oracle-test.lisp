;;;; tests/agent/verification-oracle-test.lisp
;;;;
;;;; Tests for src/agent/verification-oracle.lisp: kill→load→test driven
;;;; THROUGH the L1 environment with a tool-aware scripted transport,
;;;; including the cross-layer coherence check (the produced event
;;;; trail is what SP3 derives clean-verify from).

(defpackage #:cl-harness/tests/agent/verification-oracle-test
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
                #:build-world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:clean-verified-p)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:consult
                #:verdict-pass-p
                #:verdict-reason
                #:verdict-oracle)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:verification-oracle
                #:acceptance-tests-oracle))

(in-package #:cl-harness/tests/agent/verification-oracle-test)

(defmacro with-log-path ((path) &body body)
  `(uiop:with-temporary-file (:pathname ,path :type "jsonl")
     (uiop:delete-file-if-exists ,path)
     ,@body))

(defclass tool-scripted-transport (mcp-transport)
  ((responses :initarg :responses :reader tool-responses
              :documentation "Alist tool-name → result JSON object text.")
   (calls :initform nil :accessor tool-calls)
   (call-arguments :initform nil :accessor tool-call-arguments
                   :documentation "Alist tool-name → arguments hash,
push-down order (most recent first).")))

(defmethod transport-send-request ((transport tool-scripted-transport)
                                   body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (cond
      ((null id) "")
      ((equal method "initialize")
       (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{}}" id))
      ((equal method "tools/list")
       (format nil
               "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{\"tools\":~
[~{{\"name\":\"~A\"}~^,~}]}}"
               id (mapcar #'car (tool-responses transport))))
      ((equal method "tools/call")
       (let* ((tool (gethash "name" (gethash "params" parsed)))
              (entry (assoc tool (tool-responses transport)
                            :test #'string=)))
         (push tool (tool-calls transport))
         (push (cons tool (gethash "arguments" (gethash "params" parsed)))
               (tool-call-arguments transport))
         (unless entry (error "no canned response for tool ~S" tool))
         (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":~A}"
                 id (cdr entry))))
      (t (error "unexpected method ~S" method)))))

(defparameter *green-responses*
  (list (cons "pool-kill-worker" "{\"content\":[]}")
        (cons "load-system" "{\"content\":[]}")
        (cons "run-tests" "{\"passed\":5,\"failed\":0}")))

(defun %env (responses &key (condition :runtime-native) event-log)
  (make-cl-mcp-environment
   :client (make-mcp-client (make-instance 'tool-scripted-transport
                                           :responses responses))
   :condition condition
   :event-log event-log))

(defun %oracle (&key (mode :clean))
  (make-instance 'verification-oracle
                 :system "s" :test-system "s/tests" :mode mode))

(deftest clean-mode-green-passes
  (let ((verdict (evaluate (%oracle) (%env *green-responses*))))
    (ok (verdict-pass-p verdict))
    (ok (eq :clean-verification (verdict-oracle verdict)))))

(deftest clean-consultation-makes-world-model-clean
  ;; The oracle drives the env, the env records events, SP3 derives
  ;; clean-verify from exactly that sequence — cross-layer coherence.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (environment (%env *green-responses* :event-log log)))
      (ok (verdict-pass-p (consult (%oracle) environment :event-log log)))
      (let ((world-model (build-world-model path)))
        (ok (clean-verified-p
             (world-model-projection world-model :verification)))))))

(deftest failing-tests-fail-the-verdict
  (let* ((responses (list* (cons "run-tests" "{\"passed\":4,\"failed\":1}")
                           (remove "run-tests" *green-responses*
                                   :key #'car :test #'string=)))
         (verdict (evaluate (%oracle) (%env responses))))
    (ok (not (verdict-pass-p verdict)))
    (ok (search "1/5" (verdict-reason verdict)))))

(deftest iserror-load-fails-the-verdict
  (let* ((responses
           (list* (cons "load-system"
                        (concatenate 'string
                                     "{\"isError\":true,\"content\":"
                                     "[{\"type\":\"text\",\"text\":\"compile error\"}]}"))
                  (remove "load-system" *green-responses*
                          :key #'car :test #'string=)))
         (verdict (evaluate (%oracle) (%env responses))))
    (ok (not (verdict-pass-p verdict)))
    (ok (search "load-system failed" (verdict-reason verdict)))))

(deftest incremental-mode-does-not-kill
  (let* ((transport (make-instance 'tool-scripted-transport
                                   :responses *green-responses*))
         (environment (make-cl-mcp-environment
                       :client (make-mcp-client transport)
                       :condition :runtime-native)))
    (ok (verdict-pass-p (evaluate (%oracle :mode :incremental)
                                  environment)))
    (ok (not (member "pool-kill-worker" (tool-calls transport)
                     :test #'string=)))))

(deftest acceptance-tests-pass-only-when-each-ran-by-name
  ;; A mission's acceptance.tests are checked by name on top of the whole
  ;; suite (2026-11-30-mission-spec-and-report-design.md §1): a test no file
  ;; defines must not pass with it (PR #14 review, finding 11).
  (flet ((verdict (run-tests)
           (let* ((transport (make-instance 'tool-scripted-transport
                                            :responses (list (cons "run-tests" run-tests))))
                  (environment (make-cl-mcp-environment :client (make-mcp-client transport)
                                                        :condition :runtime-native)))
             (values (evaluate (make-instance 'acceptance-tests-oracle
                                              :test-system "s/tests"
                                              :tests '("s/tests::a-is-two"
                                                       "s/tests::b-is-three"))
                               environment)
                     (cdr (assoc "run-tests" (tool-call-arguments transport)
                                 :test #'string=))))))
    (multiple-value-bind (green arguments)
        (verdict "{\"verdict\":\"pass\",\"passed\":2,\"failed\":0}")
      (ok (verdict-pass-p green))
      (ok (eq :acceptance-tests (verdict-oracle green)))
      (ok (equal "s/tests" (gethash "system" arguments)))
      (ok (equal '("s/tests::a-is-two" "s/tests::b-is-three") (gethash "tests" arguments))))
    (let ((unresolved (verdict "{\"verdict\":\"unresolved\",\"passed\":0,\"failed\":1}")))
      (ng (verdict-pass-p unresolved))
      (ok (search "unresolved" (verdict-reason unresolved))))
    (let ((red (verdict (concatenate 'string "{\"verdict\":\"fail\",\"passed\":1,\"failed\":1,"
                                     "\"failed_tests\":[{\"test_name\":\"B-IS-THREE\"}]}"))))
      (ng (verdict-pass-p red))
      (ok (search "B-IS-THREE" (verdict-reason red))))
    (ng (verdict-pass-p (verdict "{\"verdict\":\"pass\",\"passed\":1,\"failed\":0}"))
        "one of the two names did not run")))

(deftest denied-action-yields-failed-verdict
  (let ((verdict (evaluate (%oracle)
                           (%env *green-responses*
                                 :condition :file-only))))
    (ok (not (verdict-pass-p verdict)))
    (ok (search "verification error" (verdict-reason verdict)))))

(deftest iserror-kill-fails-the-clean-verdict
  ;; Final-review fix: a failed worker reset must never yield a
  ;; "(clean image)" PASS — the one case where the oracle and the SP3
  ;; ledger would otherwise disagree in the unsafe direction.
  (with-log-path (path)
    (let* ((responses
             (list* (cons "pool-kill-worker"
                          (concatenate 'string
                                       "{\"isError\":true,\"content\":"
                                       "[{\"type\":\"text\",\"text\":\"pool disabled\"}]}"))
                    (remove "pool-kill-worker" *green-responses*
                            :key #'car :test #'string=)))
           (log (open-event-log path))
           (environment (%env responses :event-log log))
           (verdict (consult (%oracle) environment :event-log log)))
      (ok (not (verdict-pass-p verdict)))
      (ok (search "pool-kill-worker failed" (verdict-reason verdict)))
      ;; And the ledger agrees over the same trail.
      (ok (not (clean-verified-p
                (world-model-projection (build-world-model path)
                                        :verification)))))))

(deftest clear-fasls-flag-reaches-load-system
  ;; The permanent fix for the second-granularity stale-fasl artifacts
  ;; seen in the live bench (forever-red / free-green): :clear-fasls
  ;; forces full recompilation on every oracle load.
  (let* ((transport (make-instance 'tool-scripted-transport
                                   :responses *green-responses*))
         (environment (make-cl-mcp-environment
                       :client (make-mcp-client transport)
                       :condition :runtime-native))
         (verdict (evaluate (make-instance 'verification-oracle
                                           :system "s"
                                           :test-system "s/tests"
                                           :mode :clean
                                           :clear-fasls t)
                            environment)))
    (ok (verdict-pass-p verdict))
    (let ((load-arguments (cdr (assoc "load-system"
                                      (tool-call-arguments transport)
                                      :test #'string=))))
      (ok (gethash "clear_fasls" load-arguments)))))

(deftest clear-fasls-defaults-off
  (let* ((transport (make-instance 'tool-scripted-transport
                                   :responses *green-responses*))
         (environment (make-cl-mcp-environment
                       :client (make-mcp-client transport)
                       :condition :runtime-native)))
    (evaluate (%oracle) environment)
    (let ((load-arguments (cdr (assoc "load-system"
                                      (tool-call-arguments transport)
                                      :test #'string=))))
      ;; The key must be absent, not false — wire compatibility.
      (ok (null (nth-value 1 (gethash "clear_fasls" load-arguments)))))))
