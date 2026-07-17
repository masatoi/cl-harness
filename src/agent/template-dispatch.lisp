;;;; src/agent/template-dispatch.lisp
;;;;
;;;; The diagnosis dispatcher: when stub discovery finds no targets,
;;;; the LLM picks a template kind + target as structured JSON and the
;;;; harness validates fail-closed — every accepted target names a form
;;;; that verifiably exists in the mission's source files. A reply that
;;;; does not parse or validate is retried with corrective feedback
;;;; (<= K attempts); after that the round fails closed with a reason
;;;; and NO guessed targets. Plan:
;;;; docs/superpowers/plans/2026-07-17-template-fix-vocabulary.md (Task 11).

(defpackage #:cl-harness/src/agent/template-dispatch
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:strip-reply
                #:bare-form-name
                #:find-named-span
                #:definition-head-text)
  (:import-from #:cl-harness/src/agent/template-clause
                #:+clause-keywords+)
  (:export #:dispatch-targets
           #:parse-dispatch-reply
           #:validate-dispatch-targets
           #:build-edit-target
           #:+dispatch-system-prompt+))

(in-package #:cl-harness/src/agent/template-dispatch)

;; TODO(Task 14): once the :insert-definition template registers, add
;; insert-definition back to the kind list and its rule ("the tests
;; need a definition that does not exist at all").
(defparameter +dispatch-system-prompt+
  "You are a Common Lisp fix planner. You are given a goal, failing
test evidence, and source files. Decide the SMALLEST edit that fixes
the failure and reply with ONLY a JSON array of edit targets:
[{\"template\": one of \"body\" | \"head\" | \"defpackage-clause\",
  \"file\": source file path,
  \"form_type\": \"defun\"|\"defmethod\"|\"defclass\"|\"defmacro\"|\"defpackage\",
  \"form_name\": name of the EXISTING form to edit (for defmethod include
                 specializers, e.g. \"speak ((animal cat))\"),
  \"symbol\": the operator name the failing tests reference,
  \"clause_key\": for defpackage-clause only — \"import-from\"|\"export\"|...,
  \"contract\": one sentence: what the edit must achieve}]
Rules: body = the definition exists and its body is wrong. head = the
definition's NAME or lambda-list/specializers are wrong — form_name is
the EXISTING (possibly misspelled) definition name and symbol is the
test-visible operator name the failing tests call. defpackage-clause =
an :import-from/:export clause is wrong or incomplete — form_name is
the package name and clause_key the clause kind. No markdown, no prose."
  "System prompt for the dispatch judge; pair with a 1-arg judge-fn.")

(defparameter +kind-aliases+
  '(("body" . :body)
    ("head" . :head)
    ("defpackage-clause" . :defpackage-clause)
    ("clause" . :defpackage-clause)
    ("insert-definition" . :insert-definition)
    ("insert" . :insert-definition))
  "Reply \"template\" string → template kind keyword. A fixed table —
model output is never interned.")

(defun %spec-kind (spec)
  "The template kind keyword for SPEC's \"template\" string, or NIL."
  (cdr (assoc (gethash "template" spec) +kind-aliases+ :test #'equal)))

(defun parse-dispatch-reply (raw)
  "Parse RAW into a list of spec hash-tables. Returns (values specs NIL)
or (values NIL feedback). Accepts a JSON array or a single object."
  (handler-case
      (let* ((parsed (parse-json (strip-reply raw)))
             (specs (cond ((hash-table-p parsed) (list parsed))
                          ((and (not (stringp parsed))
                                (or (listp parsed) (vectorp parsed)))
                           (coerce parsed 'list))
                          (t nil))))
        (cond
          ((null specs)
           (values nil "reply was not a JSON array of edit targets"))
          ((notevery #'hash-table-p specs)
           (values nil "every array element must be a JSON object"))
          ((notevery #'%spec-kind specs)
           ;; TODO(Task 14): mention insert-definition here once available.
           (values nil (format nil "unknown template kind; use one of ~
body, head, defpackage-clause")))
          ((notevery (lambda (s) (stringp (gethash "file" s))) specs)
           (values nil "every target needs a \"file\""))
          ((notevery (lambda (s) (stringp (gethash "symbol" s))) specs)
           (values nil "every target needs a \"symbol\""))
          (t (values specs nil))))
    (error (condition)
      (values nil (format nil "reply was not valid JSON: ~A" condition)))))

(defun %test-file-p (path)
  "True when PATH looks like a test file (tests/ directory or -test name)."
  (and (or (search "tests/" path) (search "-test" path)) t))

(defun %spec-span (spec sources package &optional form-type)
  "The (form start end) span SPEC's form_name matches in SPEC's file
text (an entry of the SOURCES alist), or NIL. FORM-TYPE (or the spec's
form_type) is FIND-NAMED-SPAN's operator filter — \"defpackage\" lets
clause targets validate; NIL restricts to definition forms."
  (let* ((file (gethash "file" spec))
         (text (cdr (assoc file sources :test #'equal)))
         (name (gethash "form_name" spec)))
    (when (and (stringp text) (stringp name))
      (find-named-span text (bare-form-name name) package
                       (or form-type (gethash "form_type" spec))))))

(defun %form-exists-p (spec sources package &optional form-type)
  "True when SPEC's form_name names a matching top-level form in SPEC's
file text (see %SPEC-SPAN)."
  (and (%spec-span spec sources package form-type) t))

(defun %known-clause-key-p (raw)
  "True when RAW (a string like \"export\" / \":export\") names a member
of +CLAUSE-KEYWORDS+. String comparison only — never interns."
  (and (stringp raw)
       (find (string-left-trim ":" raw) +clause-keywords+
             :test #'string-equal)
       t))

(defun build-edit-target (spec &optional head)
  "An edit-target from a validated dispatch SPEC hash-table. HEAD, when
supplied, is the span-derived `name [qualifiers] (lambda-list)` header
\(see %DERIVED-HEAD); without it the spec's form_name stands in. The
clause_key rides along as a RAW STRING payload — the clause template's
own lookup normalizes it against +CLAUSE-KEYWORDS+, so nothing from
the model is ever interned."
  (let ((kind (%spec-kind spec)))
    (make-edit-target
     :kind kind
     :symbol (string-upcase (gethash "symbol" spec))
     :file (gethash "file" spec)
     :form-type (or (gethash "form_type" spec)
                    (if (eq kind :defpackage-clause) "defpackage" "defun"))
     :form-name (gethash "form_name" spec)
     :head (or head (gethash "form_name" spec))
     :contract (gethash "contract" spec)
     :payload (let ((clause (gethash "clause_key" spec)))
                (when clause (list :clause-key clause))))))

(defun %derived-head (spec sources package)
  "The `name [qualifiers] (lambda-list)` header derived from the span
SPEC validated against, or NIL (defpackage-clause specs and headless
forms). The body template re-wraps the model's reply under target-head,
so a defun spec's bare form_name would land a headless — unloadable —
definition; the located span carries the real lambda-list."
  (unless (eq (%spec-kind spec) :defpackage-clause)
    (let ((span (%spec-span spec sources package)))
      (when span
        (definition-head-text (first span) package)))))

(defun validate-dispatch-targets (specs sources
                                  &key allow-test-targets
                                       (package (find-package :cl-user)))
  "Split SPECS into harness-verified targets. Returns (values targets
feedback): FEEDBACK is NIL when every spec validated, else a corrective
message and TARGETS is NIL (all-or-nothing keeps the retry loop simple).
SOURCES is an alist of (path . text)."
  (let ((problems '()))
    (flet ((problem (fmt &rest args)
             (push (apply #'format nil fmt args) problems)))
      (dolist (spec specs)
        (let ((kind (%spec-kind spec))
              (file (gethash "file" spec)))
          (cond
            ((not (assoc file sources :test #'equal))
             (problem "~A is not among the mission's source files" file))
            ((and (%test-file-p file) (not allow-test-targets))
             (problem "~A is a test file; fix the source instead" file))
            ;; TODO(Task 14): lift this once the :insert-definition
            ;; template registers (and re-add the already-defined check).
            ((eq kind :insert-definition)
             (problem "insert-definition is not available yet; choose ~
body, head, or defpackage-clause"))
            ((eq kind :defpackage-clause)
             (cond
               ((not (stringp (gethash "form_name" spec)))
                (problem "defpackage-clause targets need a \"form_name\" ~
naming the package"))
               ((not (%known-clause-key-p (gethash "clause_key" spec)))
                (problem "defpackage-clause targets need a \"clause_key\" ~
naming one of ~{~(~S~)~^, ~}" +clause-keywords+))
               ((not (%form-exists-p spec sources package "defpackage"))
                (problem "defpackage ~A not found in ~A"
                         (gethash "form_name" spec) file))))
            (t                          ; :body / :head
             (cond
               ((not (stringp (gethash "form_name" spec)))
                (problem "~(~A~) targets need a \"form_name\" naming the ~
existing definition" kind))
               ((not (%form-exists-p spec sources package))
                (problem "form ~A not found in ~A"
                         (gethash "form_name" spec) file))))))))
    (if problems
        (values nil (format nil "~{- ~A~^~%~}" (nreverse problems)))
        (values (mapcar (lambda (spec)
                          (build-edit-target
                           spec (%derived-head spec sources package)))
                        specs)
                nil))))

(defun %dispatch-prompt (goal failed-summary sources feedback)
  "The dispatch user prompt: goal, failing evidence, quoted sources,
and the previous attempt's rejection FEEDBACK (when any)."
  (format nil "GOAL: ~A~2%FAILING TESTS:~%~A~2%SOURCE FILES:~%~
~:{FILE ~A:~%```~%~A~%```~%~}~
~@[~%YOUR PREVIOUS REPLY WAS REJECTED:~%~A~2%~]~
Reply with ONLY the JSON array."
          (or goal "make the failing tests pass")
          (or failed-summary "(no per-test detail; the system may fail to load)")
          (mapcar (lambda (entry) (list (car entry) (cdr entry))) sources)
          feedback))

(defun dispatch-targets (judge-fn goal failed-summary sources
                         &key (k 3) allow-test-targets
                              (package (find-package :cl-user)))
  "One diagnosis round (<= K attempts, corrective feedback fed back).
JUDGE-FN is a 1-arg function (user-prompt → raw reply); SOURCES an
alist of (path . text). Returns (values targets NIL) or (values NIL
reason). Fail-closed: no guessed targets, ever."
  (let ((feedback nil))
    (dotimes (attempt k)
      (declare (ignorable attempt))
      (let ((raw (handler-case
                     (funcall judge-fn (%dispatch-prompt goal failed-summary
                                                         sources feedback))
                   (error (condition)
                     (setf feedback (format nil "model call error: ~A" condition))
                     nil))))
        (when raw
          (multiple-value-bind (specs parse-feedback) (parse-dispatch-reply raw)
            (if (null specs)
                (setf feedback parse-feedback)
                (multiple-value-bind (targets validate-feedback)
                    (validate-dispatch-targets
                     specs sources :allow-test-targets allow-test-targets
                                   :package package)
                  (if targets
                      (return-from dispatch-targets (values targets nil))
                      (setf feedback validate-feedback))))))))
    (values nil (or feedback "dispatch exhausted"))))
