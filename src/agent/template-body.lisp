;;;; src/agent/template-body.lisp
;;;;
;;;; The :body template — the original template-fix hole: the LLM emits
;;;; only a definition's body, and the harness re-wraps it under the
;;;; FSM-owned head. Implements the edit-template protocol
;;;; (template-protocol.lisp); the reader-based extractor and the
;;;; snippet system prompt moved here from template-policy.lisp.

(defpackage #:cl-harness/src/agent/template-body
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel
                #:make-decision)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:template-system-prompt
                #:template-prompt
                #:template-extract
                #:template-edit-decision
                #:template-resolved-p
                #:register-template
                #:target-symbol
                #:target-file
                #:target-form-type
                #:target-form-name
                #:target-head
                #:target-contract
                #:target-original-body
                #:target-payload
                #:+whitespace+
                #:strip-reply
                #:read-body-forms
                #:definition-form-p
                #:method-form-p
                #:extract-definition-body
                #:degenerate-body-p
                #:default-symbol-resolved-p)
  (:export #:body-template
           #:extract-method-body
           #:+template-snippet-system-prompt+))

(in-package #:cl-harness/src/agent/template-body)

(defparameter +template-snippet-system-prompt+
  "You are a Common Lisp method-body oracle. You are given one method's
signature, its contract, and the class it operates on. Reply with ONLY
the body of the method as Common Lisp s-expressions — no defmethod
wrapper, no markdown, no prose, no explanation. Use ONLY the accessors
and slots shown."
  "System prompt for the snippet oracle; pair with MAKE-JUDGE-FN.")

(defun extract-method-body (raw &key head (form-type "defmethod")
                                     (package (find-package :cl-user))
                                     docstring)
  "Extract a method BODY from RAW (the LLM reply) and re-wrap it under the
FSM-owned HEAD (e.g. \"observe ((h histogram) key)\") and FORM-TYPE,
using the Lisp reader for all lexical parsing. A whole defmethod/defun
reply has its model-supplied header discarded; other definition forms
are rejected. DOCSTRING (the replaced definition's) goes back in front of
a body that brings none of its own, so filling a body never drops the
documentation. Returns the full form string, or (values NIL reason
feedback)."
  (let ((text (strip-reply raw)))
    (when (zerop (length text))
      (return-from extract-method-body
        (values nil :empty "your reply was empty; emit the method body")))
    ;; Read from the start so leading '/#'/` reader prefixes are preserved;
    ;; only on a read error (genuine leading prose) fall back to scanning to
    ;; the first open paren.
    (multiple-value-bind (forms end err) (read-body-forms text package)
      ;; Fall back to scanning to the first paren when the start is genuine
      ;; prose: either it failed to read, or it read as a leading bare atom
      ;; while a parenthesized form waits later (e.g. "the body is: (...)").
      (when (or err
                (and forms (atom (first forms)) (position #\( text)))
        (let ((paren (position #\( text)))
          (when paren
            (setf text (subseq text paren))
            (multiple-value-setq (forms end err)
              (read-body-forms text package)))))
      (when err
        (return-from extract-method-body
          (values nil :malformed (format nil "unbalanced/unreadable reply: ~A" err))))
      (when (null forms)
        (return-from extract-method-body
          (values nil :degenerate "emit a method body")))
      (let (body-forms body-text)
        (cond
          ;; Whole defmethod/defun reply: keep only its body. defgeneric/
          ;; defclass/defmacro are NOT methods — they fall through and the
          ;; nested-definition guard below rejects them.
          ((and (= 1 (length forms)) (method-form-p (first forms)))
           (setf body-forms (extract-definition-body (first forms)))
           (when (null body-forms)
             (return-from extract-method-body
               (values nil :degenerate "the method body is empty")))
           (let ((*package* package)
                 (*print-case* :downcase)
                 (*print-right-margin* nil))
             (setf body-text (format nil "~{~S~^~%  ~}" body-forms))))
          (t
           (setf body-forms forms)
           (setf body-text (string-right-trim +whitespace+
                                              (subseq text 0 end)))))
        ;; Several bare atoms with no parenthesized form is prose, not a body.
        (when (and (cdr body-forms) (notany #'consp body-forms))
          (return-from extract-method-body
            (values nil :malformed "reply is not a method body s-expression")))
        (when (some #'definition-form-p body-forms)
          (return-from extract-method-body
            (values nil :nested-definition
                    "reply must be ONLY the method body, not a definition")))
        (when (degenerate-body-p body-forms)
          (return-from extract-method-body
            (values nil :degenerate
                    "the body must implement the method, not return a constant")))
        (let ((candidate (format nil "(~A ~A~%  ~@[~S~%  ~]~A)" form-type head
                                 (and (stringp docstring) (plusp (length docstring))
                                      (not (and (stringp (first body-forms))
                                                (rest body-forms)))
                                      docstring)
                                 body-text)))
          (multiple-value-bind (forms2 e2 err2) (read-body-forms candidate package)
            (declare (ignore e2))
            (when (or err2
                      (/= 1 (length forms2))
                      (not (definition-form-p (first forms2))))
              (return-from extract-method-body
                (values nil :malformed "assembled form did not re-read cleanly")))
            (values candidate nil nil)))))))

(defclass body-template () ()
  (:documentation "The original template-fix hole: replace one
definition's body; the harness re-wraps under the FSM-owned head."))

(defmethod template-system-prompt ((template body-template))
  +template-snippet-system-prompt+)

(defmethod template-prompt ((template body-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore failed-tests goal))
  (format nil
          "CLASS (use these slots/accessors only):~%~A~2%~
METHOD TO IMPLEMENT:~%(~A ~A <YOUR BODY HERE>)~2%~
CONTRACT: ~A~@[~2%CURRENT DEFINITION (it breaks the contract; fix its body):~%~A~]~
~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the body s-expression(s)."
          (or class-text "")
          (target-form-type target)
          (target-head target)
          (or (target-contract target) "(none)")
          (target-original-body target)
          feedback))

(defmethod template-extract ((template body-template) raw target
                             &key (package (find-package :cl-user)))
  (extract-method-body raw
                       :head (target-head target)
                       :form-type (target-form-type target)
                       :package package
                       :docstring (getf (target-payload target) :docstring)))

(defmethod template-edit-decision ((template body-template) target candidate
                                   &key file-text)
  (declare (ignore file-text))
  (values
   (make-decision
    :kind :act :tool "lisp-edit-form"
    :arguments (alexandria:plist-hash-table
                (list "file_path" (target-file target)
                      "form_type" (target-form-type target)
                      "form_name" (target-form-name target)
                      "operation" "replace"
                      "content" candidate)
                :test #'equal)
    :reason (format nil "template-fix(body): ~A" (target-symbol target)))
   nil))

(defmethod template-resolved-p ((template body-template) target result)
  (default-symbol-resolved-p target result))

(register-template :body (make-instance 'body-template))
