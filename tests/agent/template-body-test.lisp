;;;; tests/agent/template-body-test.lisp
;;;;
;;;; Tests for src/agent/template-body.lisp: the reader-based body
;;;; extractor (moved from template-policy-test.lisp) and the
;;;; body-template protocol methods.

(defpackage #:cl-harness/tests/agent/template-body-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-body
                #:extract-method-body
                #:+template-snippet-system-prompt+)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:find-template
                #:template-system-prompt
                #:template-edit-decision
                #:template-resolved-p)
  (:import-from #:cl-harness/src/agent/kernel
                #:decision-tool
                #:decision-arguments))

(in-package #:cl-harness/tests/agent/template-body-test)

(deftest body-extraction-bare-body-wraps
  ;; A bare body s-expression is wrapped under the FSM-owned head.
  (multiple-value-bind (form reason)
      (extract-method-body "(incf (gethash key (histogram-table h) 0))"
                           :head "observe ((h histogram) key)"
                           :form-type "defmethod")
    (ok (null reason))
    (ok (stringp form))
    (ok (and form (search "(defmethod observe ((h histogram) key)" form)))
    (ok (and form (search "(incf (gethash key (histogram-table h) 0))" form)))))

(deftest body-extraction-strips-fence-and-prose
  (multiple-value-bind (form reason)
      (extract-method-body (format nil "```lisp~%(gethash key (histogram-table h) 0)~%```")
                           :head "count-of ((h histogram) key)")
    (ok (null reason))
    (ok (and form (search "(gethash key (histogram-table h) 0)" form))))
  (multiple-value-bind (form reason)
      (extract-method-body "The body is: (gethash key (histogram-table h) 0)"
                           :head "count-of ((h histogram) key)")
    (ok (null reason))
    (ok (and form (search "(gethash key (histogram-table h) 0)" form)))))

(deftest body-extraction-rewraps-whole-defmethod
  ;; A whole-defmethod reply has its header discarded and the body re-wrapped
  ;; under the FSM-owned canonical head.
  (multiple-value-bind (form reason)
      (extract-method-body
       "(defmethod observe ((h histogram) key) (incf (gethash key (histogram-table h) 0)))"
       :head "observe ((h histogram) key)")
    (ok (null reason))
    (ok (and form (search "(defmethod observe ((h histogram) key)" form)))
    (ok (and form (search "(incf (gethash key (histogram-table h) 0))" form)))))

(deftest body-extraction-accepts-multiple-body-forms
  ;; A body may legitimately be several forms (reader-based, not a
  ;; reject-multiple-forms char scanner).
  (multiple-value-bind (form reason)
      (extract-method-body
       "(setf (gethash key (histogram-table h)) (1+ (gethash key (histogram-table h) 0))) (gethash key (histogram-table h))"
       :head "observe ((h histogram) key)")
    (ok (null reason))
    (ok (and form (search "(setf (gethash key (histogram-table h))" form)))
    (ok (and form (search "(gethash key (histogram-table h))" form)))))

(deftest body-extraction-rejects-nested-definition
  (multiple-value-bind (form reason)
      (extract-method-body "(defun helper () 1) (helper)"
                           :head "observe ((h histogram) key)")
    (ok (null form))
    (ok (eq :nested-definition reason))))

(deftest body-extraction-rejects-degenerate-and-malformed
  (ok (eq :empty (nth-value 1 (extract-method-body "" :head "observe ((h histogram) key)"))))
  (ok (eq :empty (nth-value 1 (extract-method-body (format nil "```lisp~%```")
                                                   :head "observe ((h histogram) key)"))))
  (ok (eq :degenerate (nth-value 1 (extract-method-body "nil" :head "observe ((h histogram) key)"))))
  (ok (eq :degenerate (nth-value 1 (extract-method-body "0" :head "observe ((h histogram) key)"))))
  (ok (eq :malformed (nth-value 1 (extract-method-body "(incf (gethash key"
                                                       :head "observe ((h histogram) key)")))))

(deftest body-extraction-rejects-non-method-definitions
  ;; A whole defgeneric/defclass/defmacro is NOT a method to unwrap;
  ;; extracting a "body" from it is meaningless — reject as a definition.
  (dolist (def '("(defgeneric foo (x))"
                 "(defclass c () ((s :initarg :s)))"
                 "(defmacro foo (x) (list '1+ x))"))
    (ok (eq :nested-definition
            (nth-value 1 (extract-method-body def :head "foo ((x bar))")))
        (format nil "~S should be rejected as a definition" def))))

(deftest body-extraction-preserves-leading-reader-prefix
  ;; A body that begins with a quote / function reader macro must keep it;
  ;; the prose-skip must not drop the ' / #' .
  (let ((form (extract-method-body "'(:a :b)" :head "tags ((x foo))")))
    (ok (and form (search "'(:a :b)" form))))
  (let ((form (extract-method-body "#'(lambda (e) e)" :head "fn ((x foo))")))
    (ok (and form (search "#'(lambda (e) e)" form)))))

(deftest body-extraction-rejects-declare-docstring-constant
  ;; A stub-equivalent body with a leading docstring + declarations is
  ;; still degenerate after they are stripped.
  (ok (eq :degenerate
          (nth-value 1 (extract-method-body "(declare (ignore x)) \"doc\" 0"
                                            :head "m ((x c))")))))

;;; --- The body-template protocol methods ------------------------------------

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

(deftest body-system-prompt-is-snippet-oracle
  (ok (eq +template-snippet-system-prompt+
          (template-system-prompt (find-template :body)))))

(deftest body-edit-decision-builds-full-replace
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :body)
                              (make-edit-target
                               :symbol "ADD" :file "src/main.lisp"
                               :form-type "defun" :form-name "add"
                               :head "add (x y)")
                              "(defun add (x y)
  (+ x y))")
    (ok (null feedback))
    (let ((args (decision-arguments decision)))
      (ok (equal "lisp-edit-form" (decision-tool decision)))
      (ok (equal "replace" (gethash "operation" args)))
      (ok (equal "add" (gethash "form_name" args))))))

(deftest body-resolved-p-delegates
  (let ((tgt (make-edit-target :symbol "ADD")))
    (ok (template-resolved-p (find-template :body) tgt (%result :failed 0)))
    (ng (template-resolved-p (find-template :body) tgt
                             (%result :failed 1
                                      :failed-tests '("add-returns-sum"))))))
