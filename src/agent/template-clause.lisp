;;;; src/agent/template-clause.lisp
;;;;
;;;; The defpackage-clause template: fix ONE clause of a defpackage
;;;; form — a misspelled :import-from symbol (014-shape) or a missing
;;;; :export (015-shape) — while the harness locates the exact clause
;;;; slice and patches it via lisp-patch-form, leaving the rest of the
;;;; defpackage (comments included) untouched.

(defpackage #:cl-harness/src/agent/template-clause
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel #:make-decision)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:template-system-prompt #:template-prompt
                #:template-extract #:template-edit-decision
                #:template-resolved-p #:register-template
                #:default-symbol-resolved-p
                #:target-symbol #:target-file #:target-form-name
                #:target-contract #:target-payload
                #:read-body-forms #:strip-reply #:read-spans)
  (:export #:clause-template
           #:locate-clause
           #:+clause-system-prompt+
           #:+clause-keywords+))

(in-package #:cl-harness/src/agent/template-clause)

(defparameter +clause-keywords+
  '(:import-from :export :use :shadow :shadowing-import-from :nicknames)
  "The defpackage clause kinds the template accepts. Payload
clause-keys are normalized by LOOKUP against this list (string or
keyword designators) — never by interning.")

(defparameter +clause-system-prompt+
  "You are a Common Lisp defpackage-clause oracle. You are given a
defpackage form with one wrong clause, plus the failing evidence.
Reply with ONLY the corrected clause s-expression, e.g.
  (:import-from #:my-pkg #:the-symbol)
or
  (:export #:a #:b)
No defpackage wrapper, no markdown, no prose."
  "System prompt for the clause oracle; pair with a 2-arg snippet-fn.")

(defun locate-clause (defpackage-text clause-key package)
  "Find the (:CLAUSE-KEY ...) subform inside DEFPACKAGE-TEXT.
Returns (values clause-text start end) or NIL when absent. Scans
open-paren positions and reads at each with the real reader
\(*read-eval* nil, PRESERVE-WHITESPACE for exact end positions). After
reading a NON-matching clause the scan resumes after that whole clause,
so clause-shaped text inside another clause's strings (e.g. a
:documentation string) is never matched. Clause-shaped text inside
COMMENTS can still false-match — the full fix is a sequential clause
read from the defpackage head (see docs/improvement-backlog.md)."
  (let ((*package* package)
        (*read-eval* nil)
        (key-name (symbol-name clause-key)))
    (loop with pos = 0
          for open = (position #\( defpackage-text :start pos)
          while open
          do (handler-case
                 (multiple-value-bind (form next)
                     (read-from-string defpackage-text nil nil
                                       :start open :preserve-whitespace t)
                   (cond
                     ((not (and (consp form) (keywordp (first form))))
                      ;; not clause-shaped (e.g. the outer defpackage) —
                      ;; step inside it
                      (setf pos (1+ open)))
                     ((string-equal (symbol-name (first form)) key-name)
                      (return (values (subseq defpackage-text open next)
                                      open next)))
                     ;; a different clause — skip it whole, strings included
                     (t (setf pos next))))
               (error () (setf pos (1+ open)))))))

(defun %clause-key (target)
  "TARGET's payload :clause-key normalized to a member of
+CLAUSE-KEYWORDS+ by name — the payload value may be a keyword
\(:import-from) or a string (\"import-from\" / \":import-from\", the
run-template-bench JSON path). NIL when absent or unknown; never
interns."
  (let ((raw (getf (target-payload target) :clause-key)))
    (when (or (stringp raw) (symbolp raw))
      (find (string-left-trim ":" (string raw)) +clause-keywords+
            :test #'string-equal))))

(defun %find-defpackage-span (file-text name package)
  "The first (form start end) span in FILE-TEXT that is a (defpackage
NAME ...), with NAME matched by STRING-EQUAL against symbol OR string
package names — defpackage takes string designators too, e.g.
\(defpackage \"MY-PKG\" ...), which FIND-NAMED-SPAN (symbol names
only) would miss. NIL when absent."
  (multiple-value-bind (spans err msg) (read-spans file-text package)
    (declare (ignore err msg))
    (find-if (lambda (span)
               (let ((form (first span)))
                 (and (consp form)
                      (symbolp (first form))
                      (string-equal "DEFPACKAGE" (symbol-name (first form)))
                      (consp (cdr form))
                      (let ((pkg-name (second form)))
                        (and (or (and (symbolp pkg-name) pkg-name)
                                 (stringp pkg-name))
                             (string-equal name (string pkg-name)))))))
             spans)))

(defclass clause-template () ()
  (:documentation "Clause surgery: the LLM emits only the corrected
clause s-expression; the harness locates the existing clause's exact
text slice inside the target defpackage and emits a lisp-patch-form
old_text/new_text replacement — the rest of the defpackage is never
touched."))

(defmethod template-system-prompt ((template clause-template))
  +clause-system-prompt+)

(defmethod template-prompt ((template clause-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore class-text))
  (format nil
          "DEFPACKAGE WITH A WRONG CLAUSE (in ~A):~%~A~2%~
FAILING EVIDENCE:~%~A~2%~
GOAL: ~A~@[~2%Fix the ~S clause.~]~
~@[~2%PREVIOUS ATTEMPT FAILED: ~A~]~2%~
Reply with ONLY the corrected clause s-expression."
          (target-file target)
          (or (getf (target-payload target) :original-form-text)
              "(unavailable — infer from the failing evidence)")
          (or failed-tests "(none captured — the system may fail to load)")
          (or goal (target-contract target)
              "correct the defpackage clause so the system loads and its tests pass")
          (%clause-key target)
          feedback))

(defmethod template-extract ((template clause-template) raw target
                             &key (package (find-package :cl-user)))
  (let ((expected (%clause-key target)))
    (unless (getf (target-payload target) :clause-key)
      (return-from template-extract
        (values nil :no-clause-key "target payload has no :clause-key")))
    ;; a clause-key that is present but unknown can never produce an
    ;; edit — reject here instead of burning the K locate budget
    (unless expected
      (return-from template-extract
        (values nil :unknown-clause-key
                (format nil "unknown clause key ~S (known: ~{~S~^ ~})"
                        (getf (target-payload target) :clause-key)
                        +clause-keywords+))))
    (let ((text (strip-reply raw)))
      (when (zerop (length text))
        (return-from template-extract
          (values nil :empty
                  "reply was empty; emit one clause like (:import-from #:pkg #:sym)")))
      (multiple-value-bind (forms end err) (read-body-forms text package)
        (declare (ignore end))
        (let ((form (first forms)))
          (cond
            ((not (and (not err)
                       (= 1 (length forms))
                       (consp form)
                       (alexandria:proper-list-p form)
                       (keywordp (first form))
                       (find (first form) +clause-keywords+
                             :test #'string-equal)))
             (values nil :malformed
                     (format nil "emit ONLY one defpackage clause ~
s-expression whose head is one of ~{~S~^ ~}" +clause-keywords+)))
            ;; empty clause — (:export) / (:import-from) — can only
            ;; delete names
            ((null (rest form))
             (values nil :malformed
                     (format nil "the ~S clause is empty; emit the ~
corrected clause WITH its names" (first form))))
            ;; a valid clause of the WRONG kind must not land on the
            ;; target's clause
            ((and expected (not (string-equal expected (first form))))
             (values nil :wrong-kind
                     (format nil "the target's clause kind is ~S — ~
emit a ~S clause, not ~S" expected expected (first form))))
            ;; The candidate is the STRIPPED RAW TEXT — reprinting
            ;; would lose the #: notation and the reply's line breaks.
            (t (values text nil nil))))))))

(defmethod template-edit-decision ((template clause-template) target candidate
                                   &key file-text)
  (unless (stringp file-text)
    (return-from template-edit-decision
      (values nil "no file snapshot available to locate the defpackage")))
  (let* ((package (find-package :cl-user))
         (raw-key (getf (target-payload target) :clause-key))
         (clause-key (%clause-key target))
         (span (%find-defpackage-span file-text (target-form-name target)
                                      package)))
    (cond
      ((null raw-key)
       (values nil "target payload has no :clause-key"))
      ((null clause-key)
       (values nil (format nil "unknown clause key ~S (known: ~{~S~^ ~})"
                           raw-key +clause-keywords+)))
      ((null span)
       (values nil (format nil "defpackage ~A not found in ~A"
                           (target-form-name target) (target-file target))))
      (t
       (destructuring-bind (form start end) span
         (declare (ignore form))
         (let ((clause-text
                (locate-clause (subseq file-text start end) clause-key
                               package)))
           (if (null clause-text)
               (values nil (format nil "no ~S clause found in defpackage ~A"
                                   clause-key (target-form-name target)))
               (values
                (make-decision
                 :kind :act :tool "lisp-patch-form"
                 :arguments (alexandria:plist-hash-table
                             (list "file_path" (target-file target)
                                   "form_type" "defpackage"
                                   "form_name" (target-form-name target)
                                   "old_text" clause-text
                                   "new_text" candidate)
                             :test #'equal)
                 :reason (format nil "template-fix(clause): ~A"
                                 (target-symbol target)))
                nil))))))))

(defmethod template-resolved-p ((template clause-template) target result)
  (default-symbol-resolved-p target result))

(let ((instance (make-instance 'clause-template)))
  (register-template :defpackage-clause instance)
  ;; Alias: dispatch specs may say just "clause".
  (register-template :clause instance))
