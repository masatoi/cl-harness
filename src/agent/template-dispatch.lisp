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
                #:read-spans
                #:find-named-span
                #:find-named-spans
                #:definition-head-text)
  (:import-from #:cl-harness/src/agent/template-clause
                #:+clause-keywords+)
  (:export #:dispatch-targets
           #:parse-dispatch-reply
           #:validate-dispatch-targets
           #:build-edit-target
           #:+dispatch-system-prompt+))

(in-package #:cl-harness/src/agent/template-dispatch)

(defparameter +dispatch-system-prompt+
  "You are a Common Lisp fix planner. You are given a goal, failing
test evidence, and source files. Decide the SMALLEST edit that fixes
the failure and reply with ONLY a JSON array of edit targets:
[{\"template\": one of \"body\" | \"head\" | \"defpackage-clause\" | \"insert-definition\",
  \"file\": source file path,
  \"form_type\": \"defun\"|\"defmethod\"|\"defclass\"|\"defmacro\"|\"defpackage\",
  \"form_name\": name of the EXISTING form to edit (for defmethod include
                 specializers, e.g. \"speak ((animal cat))\"); not used
                 for insert-definition,
  \"symbol\": the operator name the failing tests reference (for
              insert-definition, the name of the new definition),
  \"clause_key\": for defpackage-clause only — \"import-from\"|\"export\"|...,
  \"contract\": one sentence: what the edit must achieve}]
Rules: body = the definition exists and its body is wrong. head = the
definition's NAME or lambda-list/specializers are wrong — form_name is
the EXISTING (possibly misspelled) definition name and symbol is the
test-visible operator name the failing tests call. defpackage-clause =
an :import-from/:export clause is wrong or incomplete — form_name is
the package name and clause_key the clause kind. insert-definition =
the tests need a definition that does not exist ANYWHERE in source
yet — symbol is the new definition's name; form_name is not used, the
harness picks where to insert it. No markdown, no prose."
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
           (values nil (format nil "unknown template kind; use one of ~
body, head, defpackage-clause, insert-definition")))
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

(defun %spec-file-text (spec sources)
  "SPEC's file text from the SOURCES alist, or NIL."
  (cdr (assoc (gethash "file" spec) sources :test #'equal)))

(defun %locate-spec-span (spec sources package)
  "The definition span SPEC's form_name designates in SPEC's file, or
\(values NIL problem). Three fail-closed refinements over bare-name
matching: a form_name carrying specializers/qualifiers must
STRING-EQUAL one candidate span's DEFINITION-HEAD-TEXT — so a
form_name written as the WISHED post-fix header is rejected (with the
existing heads listed) instead of burning lisp-edit-form's budget, and
same-named overloads resolve to the matching span, not the first one.
When nothing matches the spec's form_type, a form-type-less retry
names the operator to use (\"function\" → use form_type \"defun\")."
  (let ((text (%spec-file-text spec sources))
        (name (gethash "form_name" spec))
        (file (gethash "file" spec))
        (form-type (gethash "form_type" spec)))
    (unless (and (stringp text) (stringp name))
      (return-from %locate-spec-span
        (values nil (format nil "form ~A not found in ~A" name file))))
    (let* ((bare (bare-form-name name))
           (spans (find-named-spans text bare package form-type)))
      (cond
        ((null spans)
         (let* ((loose (and form-type
                            (find-named-spans text bare package nil)))
                (operator (and loose
                               (string-downcase
                                (symbol-name (first (first (first loose))))))))
           (values nil
                   (if operator
                       (format nil "~A exists as a ~A — use form_type ~
\"~A\", not \"~A\"" bare operator operator form-type)
                       (format nil "form ~A not found in ~A" name file)))))
        ;; bare form_name: the first span wins (v1, as documented on
        ;; FIND-NAMED-SPAN)
        ((null (position #\Space name))
         (values (first spans) nil))
        ;; specializer/qualifier-carrying form_name: it must name an
        ;; EXISTING head
        (t
         (let ((match (find-if (lambda (span)
                                 (let ((head (definition-head-text
                                              (first span) package)))
                                   (and head (string-equal head name))))
                               spans)))
           (if match
               (values match nil)
               (values nil
                       (format nil "form_name ~S does not match an ~
existing form in ~A; existing: ~{~S~^, ~} — form_name must name the ~
EXISTING form (put the corrected header in the fix, not here)"
                               name file
                               (loop for span in spans
                                     collect (or (definition-head-text
                                                  (first span) package)
                                                 bare)))))))))))

(defun %defpackage-names (form)
  "For a defpackage FORM, its primary name string consed onto its
:nicknames strings; NIL for anything else. Name designators (symbols,
uninterned #:names, strings) are stringified — never interned."
  (when (and (consp form) (symbolp (first form))
             (string-equal "DEFPACKAGE" (symbol-name (first form)))
             (consp (cdr form))
             (let ((name (second form)))
               (or (stringp name) (and name (symbolp name)))))
    (cons (string (second form))
          (loop for clause in (cddr form)
                when (and (consp clause) (symbolp (first clause))
                          (string-equal "NICKNAMES"
                                        (symbol-name (first clause))))
                  append (loop for nick in (rest clause)
                               when (or (stringp nick)
                                        (and nick (symbolp nick)))
                                 collect (string nick))))))

(defun %defpackage-primary-name (spec sources package)
  "The primary package name (downcased) the clause SPEC's form_name
designates in SPEC's file — matched STRING-EQUAL against each
defpackage's own name AND its :nicknames entries, normalized to the
primary so the clause template's defpackage locator (primary names
only) finds it. Second value: the file's defpackage primary names,
for the rejection feedback. (values NIL primaries) when none match."
  (let ((text (%spec-file-text spec sources))
        (name (gethash "form_name" spec)))
    (if (and (stringp text) (stringp name))
        (let* ((spans (read-spans text package))
               (entries (loop for span in spans
                              for names = (%defpackage-names (first span))
                              when names collect names))
               (hit (find-if (lambda (names)
                               (find name names :test #'string-equal))
                             entries)))
          (values (and hit (string-downcase (first hit)))
                  (mapcar (lambda (names) (string-downcase (first names)))
                          entries)))
        (values nil nil))))

(defun %known-clause-key-p (raw)
  "True when RAW (a string like \"export\" / \":export\") names a member
of +CLAUSE-KEYWORDS+. String comparison only — never interns."
  (and (stringp raw)
       (find (string-left-trim ":" raw) +clause-keywords+
             :test #'string-equal)
       t))

(defun build-edit-target (spec &optional head form-name)
  "An edit-target from a validated dispatch SPEC hash-table. HEAD, when
supplied, is the span-derived `name [qualifiers] (lambda-list)` header
\(see %DERIVED-HEAD); FORM-NAME, when supplied, overrides the spec's
form_name as the edit matcher (nickname → primary-name normalization,
canonical defmethod heads). Without them the spec's form_name stands
in. The clause_key rides along as a RAW STRING payload — the clause
template's own lookup normalizes it against +CLAUSE-KEYWORDS+, so
nothing from the model is ever interned."
  (let ((kind (%spec-kind spec)))
    (make-edit-target
     :kind kind
     :symbol (string-upcase (gethash "symbol" spec))
     :file (gethash "file" spec)
     :form-type (or (gethash "form_type" spec)
                    (if (eq kind :defpackage-clause) "defpackage" "defun"))
     :form-name (or form-name (gethash "form_name" spec))
     :head (or head (gethash "form_name" spec))
     :contract (gethash "contract" spec)
     :payload (let ((clause (gethash "clause_key" spec)))
                (when clause (list :clause-key clause))))))

(defun %derived-head (spec sources package)
  "The `name [qualifiers] (lambda-list)` header derived from the span
SPEC validated against, or NIL (defpackage-clause specs and headless
forms). The body template re-wraps the model's reply under target-head,
so a defun spec's bare form_name would land a headless — unloadable —
definition; the located span (specializer-disambiguated for
overloads, see %LOCATE-SPEC-SPAN) carries the real lambda-list."
  (unless (eq (%spec-kind spec) :defpackage-clause)
    (let ((span (%locate-spec-span spec sources package)))
      (when span
        (definition-head-text (first span) package)))))

(defun %matcher-form-name (spec head)
  "The canonical lisp-edit-form form_name matcher for a validated
body/head SPEC: defmethods use the span-derived HEAD (specializers in
canonical downcase print — also repairs a model's bare or oddly-cased
form_name), every other form type the bare definition name."
  (let ((name (gethash "form_name" spec)))
    (if (and head
             (string-equal "defmethod" (or (gethash "form_type" spec) "")))
        head
        (bare-form-name name))))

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
            ((eq kind :insert-definition)
             ;; Methods legitimately share a generic's name (that IS
             ;; the point of adding a new one), so an existing
             ;; DEFGENERIC/sibling DEFMETHOD is not a duplicate. Only
             ;; non-method kinds (defun/defclass/defmacro, or an
             ;; unspecified form_type) are true name collisions.
             (let ((sym (gethash "symbol" spec))
                   (form-type (gethash "form_type" spec)))
               (when (and (not (and form-type
                                   (string-equal form-type "defmethod")))
                         (some (lambda (src) (find-named-span (cdr src) sym package))
                               sources))
                 (problem "~A already has a definition somewhere in the ~
mission's sources; use body or head instead of insert-definition"
                          (string-downcase sym)))))
            ((eq kind :defpackage-clause)
             (cond
               ((not (stringp (gethash "form_name" spec)))
                (problem "defpackage-clause targets need a \"form_name\" ~
naming the package"))
               ((not (%known-clause-key-p (gethash "clause_key" spec)))
                (problem "defpackage-clause targets need a \"clause_key\" ~
naming one of ~{~(~S~)~^, ~}" +clause-keywords+))
               (t
                (multiple-value-bind (primary primaries)
                    (%defpackage-primary-name spec sources package)
                  (unless primary
                    (problem "defpackage ~A not found in ~A~@[; ~
defpackages in this file: ~{~A~^, ~}~]"
                             (gethash "form_name" spec) file primaries))))))
            (t                          ; :body / :head
             (if (not (stringp (gethash "form_name" spec)))
                 (problem "~(~A~) targets need a \"form_name\" naming the ~
existing definition" kind)
                 (multiple-value-bind (span span-problem)
                     (%locate-spec-span spec sources package)
                   (declare (ignore span))
                   (when span-problem (problem "~A" span-problem)))))))))
    (if problems
        (values nil (format nil "~{- ~A~^~%~}" (nreverse problems)))
        (values (mapcar (lambda (spec)
                          (if (eq (%spec-kind spec) :defpackage-clause)
                              (build-edit-target
                               spec nil
                               (%defpackage-primary-name spec sources package))
                              (let ((head (%derived-head spec sources package)))
                                (build-edit-target
                                 spec head (%matcher-form-name spec head)))))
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
