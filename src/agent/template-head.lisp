;;;; src/agent/template-head.lisp
;;;;
;;;; The head template: fix a definition's NAME / lambda-list /
;;;; specializers while the harness preserves the body VERBATIM
;;;; (comments included) via reader-positioned text surgery. Covers the
;;;; rename (002-shape) and wrong-specializer (004-shape) failures that
;;;; are out of the body template's model.

(defpackage #:cl-harness/src/agent/template-head
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel #:make-decision)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:template-system-prompt #:template-prompt
                #:template-extract #:template-edit-decision
                #:template-resolved-p #:register-template
                #:default-symbol-resolved-p
                #:target-symbol #:target-file #:target-form-type
                #:target-form-name #:target-contract #:target-payload
                #:read-body-forms #:strip-reply
                #:definition-form-p #:bare-form-name #:find-named-span)
  (:export #:head-template
           #:head-end-position
           #:recompose-definition
           #:+head-system-prompt+))

(in-package #:cl-harness/src/agent/template-head)

(defparameter +head-system-prompt+
  "You are a Common Lisp definition-header oracle. You are given one
definition whose header (name and lambda list / specializers) is wrong,
plus the failing tests. Reply with ONLY the corrected header: the
definition name followed by the lambda list, e.g.
  greet (name)
or for a method
  speak ((animal dog))
No defun/defmethod keyword, no body, no markdown, no prose."
  "System prompt for the header oracle; pair with a 2-arg snippet-fn.")

(defun head-end-position (text package)
  "Character position in TEXT (one whole definition form) right after
the lambda-list, plus the operator name (downcased string) as a second
value: reads operator, name, any qualifier atoms, then the lambda-list,
using the real reader (*read-eval* nil)."
  (let ((*package* package) (*read-eval* nil))
    (with-input-from-string (stream text)
      (loop for ch = (read-char stream)
            until (char= ch #\())
      (let ((operator (read stream)))
        (read stream)                   ; name
        ;; READ-PRESERVING-WHITESPACE: plain READ discards one trailing
        ;; whitespace char, which would shift the position past the
        ;; lambda-list and eat the body's first newline.
        (loop for form = (read-preserving-whitespace stream)
              until (listp form)
              finally (return (values (file-position stream)
                                      (string-downcase
                                       (princ-to-string operator)))))))))

(defun recompose-definition (original-text new-head package)
  "ORIGINAL-TEXT with its header replaced by NEW-HEAD; the body text
after the lambda-list is preserved verbatim."
  (multiple-value-bind (end operator)
      (head-end-position original-text package)
    (format nil "(~A ~A~A" operator new-head (subseq original-text end))))

(defun %unwrap-header (form package)
  "The header text `name [qualifiers...] lambda-list` of a whole
definition FORM, downcased; NIL when FORM has no lambda-list."
  (let ((name (second form))
        (rest (cddr form))
        (quals '()))
    (loop while (and rest (not (listp (first rest))))
          do (push (pop rest) quals))
    (when (and rest (listp (first rest)))
      (let ((*print-case* :downcase) (*package* package) (*print-pretty* nil))
        ;; ~S keeps escapes on names like |weird name|; *print-case*
        ;; :downcase already governs the ordinary case.
        (format nil "~S~{ ~S~} ~S" name (nreverse quals) (first rest))))))

(defun %headerp (form)
  "True when FORM (the reply wrapped in one pair of parens) reads as a
header and NOTHING more: a non-keyword symbol name, zero or more atom
qualifiers, then exactly one trailing list — the lambda-list. Any list
before the last element is smuggled body (e.g. `name (args) (do-it)`)
and is rejected: recompose would silently land a form that differs
from the advertised header-only surgery. A dotted reply (`name . 5`)
is rejected up front — LAST/BUTLAST need a proper list."
  (and (consp form)
       (alexandria:proper-list-p form)
       (symbolp (first form))
       (not (keywordp (first form)))
       (let ((rest (rest form)))
         (and rest
              (listp (car (last rest)))
              (every #'atom (butlast rest))))
       (not (definition-form-p form))
       (notany #'definition-form-p (rest form))))

(defclass head-template () ()
  (:documentation "Header surgery: the LLM emits only the corrected
`name (lambda-list)`; the harness re-slices the on-disk definition and
preserves its body text verbatim (comments included). Applies to
defun/defmethod-shaped definitions only — a defclass superclass list
is not a lambda-list and is out of scope."))

(defmethod template-system-prompt ((template head-template))
  +head-system-prompt+)

(defmethod template-prompt ((template head-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore class-text))
  (format nil
          "DEFINITION WITH A WRONG HEADER (~A in ~A):~%~A~2%~
FAILING TESTS:~%~A~2%~
GOAL: ~A~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the corrected header (name and lambda list)."
          (target-form-type target)
          (target-file target)
          (or (getf (target-payload target) :original-form-text)
              "(unavailable — infer from the failing tests)")
          (or failed-tests "(none captured)")
          (or goal (target-contract target)
              "correct the header so the failing tests pass")
          feedback))

(defmethod template-extract ((template head-template) raw target
                             &key (package (find-package :cl-user)))
  (declare (ignore target))
  (let ((text (strip-reply raw)))
    (when (zerop (length text))
      (return-from template-extract
        (values nil :empty "reply was empty; emit `name (lambda-list)`")))
    ;; A whole-definition reply reads cleanly on its own: unwrap its
    ;; header and discard the rest.
    (multiple-value-bind (forms end err) (read-body-forms text package)
      (declare (ignore end))
      (when (and (not err)
                 (= 1 (length forms))
                 (definition-form-p (first forms))
                 (symbolp (second (first forms))))
        (let ((header (%unwrap-header (first forms) package)))
          (return-from template-extract
            (if header
                (values header nil nil)
                (values nil :malformed
                        "the definition reply has no lambda list"))))))
    ;; Bare-header reply: wrap in one pair of parens and demand exactly
    ;; `name [qualifiers...] (lambda-list)`.
    (multiple-value-bind (forms end err)
        (read-body-forms (concatenate 'string "(" text ")") package)
      (declare (ignore end))
      (if (and (not err) (= 1 (length forms)) (%headerp (first forms)))
          (values text nil nil)
          (values nil :malformed
                  "emit ONLY `name (lambda-list)` — a symbol then a list")))))

(defmethod template-edit-decision ((template head-template) target candidate
                                   &key file-text)
  (unless (stringp file-text)
    (return-from template-edit-decision
      (values nil "no file snapshot available to locate the definition")))
  ;; Overloads sharing the bare name are not told apart — the first
  ;; span wins (v1 limitation, same as FIND-NAMED-SPAN documents).
  (let* ((package (find-package :cl-user))
         (span (find-named-span file-text
                                (bare-form-name (target-form-name target))
                                package
                                (target-form-type target))))
    (if (null span)
        (values nil (format nil "form ~A not found in ~A"
                            (target-form-name target) (target-file target)))
        (destructuring-bind (form start end) span
          (declare (ignore form))
          (let ((content (handler-case
                             (recompose-definition (subseq file-text start end)
                                                   candidate package)
                           (error () nil))))
            (if content
                (values
                 (make-decision
                  :kind :act :tool "lisp-edit-form"
                  :arguments (alexandria:plist-hash-table
                              (list "file_path" (target-file target)
                                    "form_type" (target-form-type target)
                                    "form_name" (target-form-name target)
                                    "operation" "replace"
                                    "content" content)
                              :test #'equal)
                  :reason (format nil "template-fix(head): ~A"
                                  (target-symbol target)))
                 nil)
                (values nil "could not slice the definition's header")))))))

(defmethod template-resolved-p ((template head-template) target result)
  (default-symbol-resolved-p target result))

(register-template :head (make-instance 'head-template))
