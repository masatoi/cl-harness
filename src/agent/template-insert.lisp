;;;; src/agent/template-insert.lisp
;;;;
;;;; The insert-definition template: the failing tests need a
;;;; definition that does not exist anywhere in source yet. The LLM
;;;; emits the complete new definition as one s-expression; the harness
;;;; anchors it after the last existing top-level definition in the
;;;; target file and inserts it verbatim via lisp-edit-form's
;;;; insert_after — the model never sees or names an anchor.

(defpackage #:cl-harness/src/agent/template-insert
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel #:make-decision)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:template-system-prompt #:template-prompt
                #:template-extract #:template-edit-decision
                #:template-resolved-p #:register-template
                #:default-symbol-resolved-p
                #:target-symbol #:target-file #:target-form-type
                #:target-contract #:target-payload
                #:read-body-forms #:strip-reply
                #:definition-form-p #:extract-definition-body
                #:degenerate-body-p #:read-spans #:definition-head-text)
  (:export #:insert-template
           #:+insert-system-prompt+))

(in-package #:cl-harness/src/agent/template-insert)

(defparameter +insert-system-prompt+
  "You are a Common Lisp definition oracle. The failing tests need a
definition that does not exist yet. Reply with ONLY the complete new
definition as one s-expression — (defun ...) / (defmethod ...) /
(defclass ...) — no markdown, no prose. Use only the package's
existing functions, classes and accessors shown in the source."
  "System prompt for the insert-definition oracle; pair with a 2-arg
snippet-fn.")

(defclass insert-template ()
  ()
  (:documentation "The tests need a definition that does not exist at
all: the LLM emits one complete new top-level definition named the
target's symbol; the harness anchors it after the last existing
definition in the target file (lisp-edit-form insert_after) rather
than locating any existing span — there is none to locate."))

(defmethod template-system-prompt ((template insert-template))
  +insert-system-prompt+)

(defmethod template-prompt ((template insert-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore class-text))
  (format nil
          "SOURCE FILE (~A) — the definition does not exist yet:~%~A~2%~
FAILING TESTS:~%~A~2%~
GOAL: ~A~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the complete new definition for ~A."
          (target-file target)
          (or (getf (target-payload target) :original-form-text)
              "(unavailable)")
          (or failed-tests "(none captured)")
          (or goal (target-contract target)
              (format nil "define ~A so the failing tests pass"
                      (target-symbol target)))
          feedback
          (string-downcase (target-symbol target))))

(defun %insert-candidate-p (form target-symbol target-form-type)
  "True when FORM (one read reply form) is a complete, non-degenerate
definition named TARGET-SYMBOL: a proper list (a dotted reply like
`(defun average . 5)` is rejected up front, same guard as the head
template's %HEADERP), a true definition form, its operator name
STRING-EQUAL to TARGET-SYMBOL, its operator STRING-EQUAL to
TARGET-FORM-TYPE when one was declared (a (defun area ...) reply for a
target declared \"defmethod\" would silently shadow — not extend — an
EXISTING generic function and any sibling methods on it), and — for
defun/defmethod, the only kinds with a body worth checking — a
non-degenerate body."
  (and (consp form)
       (alexandria:proper-list-p form)
       (definition-form-p form)
       (symbolp (second form))
       (string-equal (symbol-name (second form)) target-symbol)
       (or (not (stringp target-form-type))
           (string-equal target-form-type (symbol-name (first form))))
       (or (not (member (symbol-name (first form)) '("DEFUN" "DEFMETHOD")
                        :test #'string=))
           (not (degenerate-body-p (extract-definition-body form))))))

(defmethod template-extract ((template insert-template) raw target
                             &key (package (find-package :cl-user)))
  (let ((text (strip-reply raw)))
    (when (zerop (length text))
      (return-from template-extract
        (values nil :empty
                "reply was empty; emit the complete new definition")))
    (multiple-value-bind (forms end err) (read-body-forms text package)
      (declare (ignore end))
      (cond
        (err (values nil :malformed
                     (format nil "reply did not read as Lisp: ~A" err)))
        ((/= 1 (length forms))
         (values nil :malformed
                 "reply must be exactly ONE complete definition"))
        ((not (%insert-candidate-p (first forms) (target-symbol target)
                                   (target-form-type target)))
         (values nil :rejected
                 (format nil "reply must be a complete, non-empty ~A ~
named ~A"
                         (if (stringp (target-form-type target))
                             (string-downcase (target-form-type target))
                             "definition (defun/defmethod/defclass/defgeneric/defmacro)")
                         (string-downcase (target-symbol target)))))
        (t (values text nil nil))))))

(defun %last-definition-span (file-text package)
  "The (form start end) span of the LAST top-level definition-form-p
form in FILE-TEXT, or NIL when there are none — in-package/defparameter
forms do not count; insertion needs a real definition to anchor after."
  (let ((spans (read-spans file-text package)))
    (first (last (remove-if-not (lambda (span) (definition-form-p (first span)))
                                spans)))))

(defmethod template-edit-decision ((template insert-template) target candidate
                                   &key file-text)
  (unless (and (stringp file-text) (plusp (length file-text)))
    (return-from template-edit-decision
      (values nil "no file snapshot available to anchor the insertion")))
  (let* ((package (find-package :cl-user))
         (span (%last-definition-span file-text package)))
    (if (null span)
        (values nil (format nil "no existing definition in ~A to anchor ~
the insertion after" (target-file target)))
        (destructuring-bind (form start end) span
          (declare (ignore start end))
          (let* ((operator (string-downcase (symbol-name (first form))))
                 (anchor-name (if (string-equal operator "defmethod")
                                  (definition-head-text form package)
                                  (string-downcase
                                   (symbol-name (second form))))))
            (values
             (make-decision
              :kind :act :tool "lisp-edit-form"
              :arguments (alexandria:plist-hash-table
                          (list "file_path" (target-file target)
                                "form_type" operator
                                "form_name" anchor-name
                                "operation" "insert_after"
                                "content" candidate)
                          :test #'equal)
              :reason (format nil "template-fix(insert): ~A"
                              (target-symbol target)))
             nil))))))

(defmethod template-resolved-p ((template insert-template) target result)
  (default-symbol-resolved-p target result))

(register-template :insert-definition (make-instance 'insert-template))
