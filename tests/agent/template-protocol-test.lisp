;;;; tests/agent/template-protocol-test.lisp
;;;;
;;;; Unit tests for src/agent/template-protocol.lisp: target struct
;;;; defaults, registry, and the shared resolved-p predicate.

(defpackage #:cl-harness/tests/agent/template-protocol-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:target-kind
                #:register-template
                #:find-template
                #:default-symbol-resolved-p
                #:read-spans
                #:degenerate-body-p))

(in-package #:cl-harness/tests/agent/template-protocol-test)

(defun %result (&key failed failed-tests)
  (let ((h (make-hash-table :test 'equal)))
    (when failed (setf (gethash "failed" h) failed))
    (when failed-tests
      (setf (gethash "failed_tests" h)
            (map 'vector
                 (lambda (name)
                   (let ((e (make-hash-table :test 'equal)))
                     (setf (gethash "test_name" e) name)
                     e))
                 failed-tests)))
    h))

(deftest target-defaults-to-body-kind
  (ok (eq :body (target-kind (make-edit-target :symbol "ADD")))))

(deftest registry-round-trips-and-errors-on-unknown
  (register-template :test-dummy :dummy-instance)
  (ok (eq :dummy-instance (find-template :test-dummy)))
  (ok (signals (find-template :no-such-kind))))

(deftest resolved-p-needs-positive-evidence
  (let ((tgt (make-edit-target :symbol "ADD")))
    ;; suite green
    (ok (default-symbol-resolved-p tgt (%result :failed 0)))
    ;; failures present, symbol absent
    (ok (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("other-test"))))
    ;; failures present, symbol mentioned
    (ng (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("add-returns-sum"))))
    ;; detail-less non-green is NOT resolved
    (ng (default-symbol-resolved-p tgt (%result :failed 3)))
    ;; non-hash (tool error) is NOT resolved
    (ng (default-symbol-resolved-p tgt nil))))

(deftest reader-helpers-are-reachable
  (ok (= 2 (length (read-spans "(defun a ()) (defun b ())"
                               (find-package :cl-user)))))
  (ok (degenerate-body-p '(nil))))
