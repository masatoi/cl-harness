;;;; src/agent/template-protocol.lisp
;;;;
;;;; The edit-template protocol: each template kind (body / head /
;;;; defpackage-clause / insert-definition) implements four generics —
;;;; prompt construction, reply extraction/validation, tool-call
;;;; construction, and the positive done-evidence predicate. The
;;;; template-fix FSM (template-policy.lisp) drives kinds only through
;;;; this protocol. Spec:
;;;; docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md

(defpackage #:cl-harness/src/agent/template-protocol
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/action
                #:strip-code-fence)
  (:export ;; target
           #:edit-target
           #:make-edit-target
           #:target-kind
           #:target-symbol
           #:target-file
           #:target-form-type
           #:target-form-name
           #:target-head
           #:target-contract
           #:target-original-body
           #:target-payload
           #:target-edited-p
           ;; protocol
           #:template-system-prompt
           #:template-prompt
           #:template-extract
           #:template-edit-decision
           #:template-resolved-p
           #:find-template
           #:register-template
           ;; shared reader helpers
           #:+whitespace+
           #:strip-reply
           #:read-body-forms
           #:read-spans
           #:bare-form-name
           #:find-named-span
           #:find-named-spans
           #:definition-head-text
           #:definition-form-p
           #:method-form-p
           #:extract-definition-body
           #:degenerate-body-p
           #:entry-mentions-p
           #:default-symbol-resolved-p
           ;; restore
           #:undo-edit-arguments))

(in-package #:cl-harness/src/agent/template-protocol)

(defstruct (edit-target (:conc-name target-))
  "One hole to fill. KIND is the template keyword (:body / :head /
:defpackage-clause / :insert-definition). SYMBOL is the test-visible
operator name (upcased string) used for done evidence; FILE the source
path; FORM-TYPE / FORM-NAME the lisp-edit-form matcher of the EXISTING
form (for :insert-definition the anchor is chosen by the harness);
HEAD / CONTRACT as in the body template; ORIGINAL-BODY, when set, the
text of the existing definition the body template quotes (a contract
target fixes a wrong body instead of filling a stub); PAYLOAD a
kind-specific plist (a contract target carries :contract, the failing
spec's qualified name); EDITED-P is set once an edit landed (drives
park-time snapshot restore)."
  (kind :body) symbol file (form-type "defmethod") form-name head
  contract original-body payload (edited-p nil))

;;; --- Shared reader helpers -------------------------------------------------
;;; Copied from template-policy.lisp (Task 3 deletes the originals).
;;; LLM replies are parsed with the real Lisp reader (*read-eval* nil):
;;; it handles strings, comments, char literals, and nesting that a
;;; hand-written char scanner would botch.

(defparameter +whitespace+ '(#\Space #\Tab #\Newline #\Return #\Page))

(defun strip-reply (raw)
  "Trim whitespace and one markdown fence off RAW."
  (string-trim +whitespace+ (strip-code-fence raw)))

(defun definition-form-p (form)
  "True when FORM is a top-level definition (defmethod/defun/...)."
  (and (consp form)
       (symbolp (first form))
       (member (symbol-name (first form))
               '("DEFMETHOD" "DEFUN" "DEFGENERIC" "DEFCLASS" "DEFMACRO")
               :test #'string=)))

(defun method-form-p (form)
  "True when FORM is a defmethod/defun — a method/function definition
whose body can be meaningfully unwrapped. Other definition forms
(defgeneric/defclass/defmacro) are NOT unwrappable into a method body."
  (and (consp form)
       (symbolp (first form))
       (member (symbol-name (first form)) '("DEFMETHOD" "DEFUN")
               :test #'string=)))

(defun read-body-forms (text package)
  "Read every top-level form from TEXT under *read-eval* nil in PACKAGE.
Returns (values forms end-position error-string); ERROR-STRING non-NIL
means TEXT was unbalanced/unreadable."
  (let ((*package* package)
        (*read-eval* nil)
        (forms '())
        (end 0))
    (handler-case
        (with-input-from-string (stream text)
          (loop
            (let ((form (read stream nil stream)))
              (when (eq form stream) (return))
              (push form forms)
              (setf end (file-position stream)))))
      (error (condition)
        (return-from read-body-forms
          (values (nreverse forms) end (princ-to-string condition)))))
    (values (nreverse forms) end nil)))

(defun read-spans (text package)
  "Read top-level forms from TEXT in PACKAGE (*read-eval* nil), returning
a list of (form start end) character spans. (values spans error-p msg)."
  (let ((*package* package) (*read-eval* nil) (spans '()))
    (handler-case
        (with-input-from-string (stream text)
          (loop
            (let ((start (file-position stream))
                  (form (read stream nil stream)))
              (when (eq form stream) (return))
              (push (list form start (file-position stream)) spans))))
      (error (condition)
        (return-from read-spans
          (values (nreverse spans) t (princ-to-string condition)))))
    (values (nreverse spans) nil nil)))

(defun bare-form-name (form-name)
  "FORM-NAME's definition name up to the first space — a defmethod
matcher like \"speak ((animal cat))\" yields \"speak\"."
  (let ((space (position #\Space form-name)))
    (if space (subseq form-name 0 space) form-name)))

(defun find-named-spans (text name package &optional form-type)
  "All (form start end) spans in TEXT whose name (SECOND of the form)
is string-equal to NAME, in source order. Without FORM-TYPE only true
definition forms (DEFINITION-FORM-P) match — (defvar name ...),
\(in-package :name) — never do. FORM-TYPE (a string designator, e.g.
\"defmethod\" or \"defpackage\") restricts matches to that operator AND
is itself the safety filter: any operator that string-equals it
matches, including non-definition forms such as defpackage — that is
what lets the clause template quote and patch a defpackage. The plural
variant exists so callers can disambiguate same-named overloads (the
dispatcher checks specializer-carrying form_names against each
candidate's DEFINITION-HEAD-TEXT). Partial spans from an unreadable
tail are still searched."
  (multiple-value-bind (spans err msg)
      (read-spans text package)
    (declare (ignore err msg))
    (remove-if-not
     (lambda (span)
       (let ((form (first span)))
         (and (consp form) (symbolp (first form))
              (if form-type
                  (string-equal (string form-type) (symbol-name (first form)))
                  (definition-form-p form))
              (consp (cdr form)) (symbolp (second form))
              (string-equal name (symbol-name (second form))))))
     spans)))

(defun find-named-span (text name package &optional form-type)
  "The first span FIND-NAMED-SPANS returns for these arguments, or NIL.
Overloads sharing NAME and operator are not told apart — the first
match wins (v1 limitation), which without FORM-TYPE picks the
defgeneric when it precedes its methods."
  (first (find-named-spans text name package form-type)))

(defun definition-head-text (form package)
  "The header text `name [qualifiers...] (lambda-list)` of a whole
defun/defmethod-shaped definition FORM, printed downcase in PACKAGE
with *PRINT-PRETTY* off — the exact shape lisp-edit-form form_name
matchers use for defmethods and the body template re-wraps candidates
under (so it must carry the REAL lambda-list, which a bare definition
name does not). Method qualifiers ride along. NIL when FORM has no
lambda-list (e.g. defvar, defpackage)."
  (let ((rest (cddr form))
        (quals '()))
    (loop while (and rest (not (listp (first rest))))
          do (push (pop rest) quals))
    (when (and rest (listp (first rest)))
      (let ((*print-case* :downcase)
            (*print-pretty* nil)
            (*package* package))
        (format nil "~A~{ ~S~} ~S"
                (princ-to-string (second form))
                (nreverse quals)
                (first rest))))))

(defun %form-identity (text package)
  "(values FORM-TYPE FORM-NAME) of the first form in TEXT as lisp-edit-form
matches it — a defmethod by its head (specializers included), anything else
by its name — or NIL when TEXT holds no named form."
  (let ((form (first (first (read-spans text package)))))
    (when (and (consp form) (symbolp (first form)) (consp (cdr form)))
      (let ((operator (string-downcase (symbol-name (first form))))
            (name (second form)))
        (values operator
                (if (string= operator "defmethod")
                    (definition-head-text form package)
                    (string-downcase (if (symbolp name)
                                         (symbol-name name)
                                         (princ-to-string name)))))))))

(defun %original-form-text (snapshot form-type form-name package)
  "Text of the FORM-TYPE form named FORM-NAME in SNAPSHOT, or NIL. Overloaded
defmethods are told apart by their head."
  (let* ((spans (find-named-spans snapshot (bare-form-name form-name) package form-type))
         (span (or (and (cdr spans)
                        (find-if (lambda (span)
                                   (string-equal form-name
                                                 (or (definition-head-text (first span) package)
                                                     "")))
                                 spans))
                   (first spans))))
    (when span
      (string-trim +whitespace+ (subseq snapshot (second span) (third span))))))

(defun undo-edit-arguments (tool arguments snapshot)
  "lisp-edit-form arguments that undo the template edit TOOL/ARGUMENTS on a
file whose text before the edit was SNAPSHOT, or NIL when the edited form
cannot be located there. cl-mcp refuses fs-write-file over an existing .lisp
file, so a restore is the structural inverse of the edit: an inserted form is
deleted, a replaced or patched form gets its SNAPSHOT text back (found by its
identity after the edit)."
  (let ((package (find-package :cl-user))
        (file (gethash "file_path" arguments))
        (operation (gethash "operation" arguments)))
    (flet ((edit (&rest plist)
             (alexandria:plist-hash-table (list* "file_path" file plist) :test #'equal))
           (original ()
             (%original-form-text snapshot (gethash "form_type" arguments)
                                  (gethash "form_name" arguments) package)))
      (cond
        ((not (and (stringp snapshot) (stringp file)))
         nil)
        ((and (equal tool "lisp-edit-form")
              (member operation '("insert_after" "insert_before") :test #'equal))
         (multiple-value-bind (form-type form-name)
             (%form-identity (gethash "content" arguments) package)
           (and form-type (edit "form_type" form-type "form_name" form-name
                                "operation" "delete"))))
        ((and (equal tool "lisp-edit-form") (equal operation "replace"))
         (let ((text (original)))
           (multiple-value-bind (form-type form-name)
               (%form-identity (gethash "content" arguments) package)
             (and text form-type (edit "form_type" form-type "form_name" form-name
                                       "operation" "replace" "content" text)))))
        ((equal tool "lisp-patch-form")
         (let ((text (original)))
           (and text (edit "form_type" (gethash "form_type" arguments)
                           "form_name" (gethash "form_name" arguments)
                           "operation" "replace" "content" text))))))))

(defun extract-definition-body (form)
  "Body forms of a whole (defmethod ...)/(defun ...) FORM; header discarded."
  (let ((rest (cddr form)))
    ;; skip method qualifiers (non-list atoms) before the lambda-list
    (loop while (and rest (not (listp (first rest)))) do (pop rest))
    ;; drop the lambda-list; the rest is the body
    (rest rest)))

(defun degenerate-body-p (forms)
  "True when FORMS is a stub-equivalent body: after dropping leading
declarations and a leading docstring, nothing or a single literal
constant remains."
  (let ((rest (remove-if (lambda (f)
                           (and (consp f) (symbolp (first f))
                                (string= (symbol-name (first f)) "DECLARE")))
                         forms)))
    (when (and (cdr rest) (stringp (first rest)))
      (setf rest (cdr rest)))
    (or (null rest)
        (and (= 1 (length rest))
             (let ((f (first rest)))
               (or (null f) (eq f t) (keywordp f) (numberp f) (stringp f)))))))

(defun %token-break-p (char)
  "True for the characters that end a printed symbol token."
  (member char '(#\Space #\Tab #\Newline #\Return #\Page
                 #\( #\) #\' #\" #\` #\, #\;)))

(defun %strip-package-prefixes (text)
  "TEXT with every PACKAGE: / PACKAGE:: qualifier removed from each token, so
a symbol name is matched only where it names a symbol. A leading colon (a
keyword) is kept."
  (with-output-to-string (out)
    (let ((start 0)
          (n (length text)))
      (loop while (< start n)
            do (let* ((end (or (position-if #'%token-break-p text :start start) n))
                      (colon (position #\: text :start start :end end :from-end t)))
                 (write-string text out
                               :start (if (and colon (> colon start)) (1+ colon) start)
                               :end end)
                 (when (< end n)
                   (write-char (char text end) out))
                 (setf start (1+ end)))))))

(defun %mentions (sym-name text)
  "True when TEXT mentions SYM-NAME (case-insensitive substring) outside
any package qualifier. The substring rule is the July behaviour; stripping
qualifiers first keeps it under cl-mcp >= 3.3, which prints failure
descriptions package-qualified (SMOKE/SRC/ADD:SUB) — the package part is
often named after the very operator being matched, so another test's
failure read as this target's (2026-11-29 compat golden E8)."
  (and (stringp text)
       (search sym-name (%strip-package-prefixes text) :test #'char-equal)
       t))

(defun entry-mentions-p (entry sym-name)
  "True when a failed_tests ENTRY names SYM-NAME in its form/description/name."
  (and (hash-table-p entry)
       (or (%mentions sym-name (gethash "form" entry))
           (%mentions sym-name (gethash "description" entry))
           (%mentions sym-name (gethash "test_name" entry)))))

;;; --- Protocol generics and registry ----------------------------------------

(defgeneric template-system-prompt (template)
  (:documentation "The oracle system prompt for this template kind."))

(defgeneric template-prompt (template target &key class-text feedback
                                                  failed-tests goal)
  (:documentation "The per-target user prompt. CLASS-TEXT / FEEDBACK /
FAILED-TESTS / GOAL are optional context strings supplied by the FSM."))

(defgeneric template-extract (template raw target &key package)
  (:documentation "Validate RAW (the LLM reply) into edit content.
Returns (values candidate NIL NIL) or (values NIL reason feedback)."))

(defgeneric template-edit-decision (template target candidate &key file-text)
  (:documentation "Build the fully harness-owned edit decision (a
kernel decision object) for CANDIDATE. FILE-TEXT is the pre-edit file
snapshot when the kind needs to locate/slice existing source. Returns
\(values decision NIL) or (values NIL feedback) when the target cannot
be located."))

(defgeneric template-resolved-p (template target result)
  (:documentation "Positive done evidence for TARGET given a run-tests
RESULT hash. Never true on tool errors or detail-less data."))

(defvar *templates* (make-hash-table :test 'eq)
  "Registry: template kind keyword -> singleton template instance.")

(defun register-template (kind instance)
  "Register INSTANCE as the implementation of KIND."
  (setf (gethash kind *templates*) instance))

(defun find-template (kind)
  "The template instance for KIND, or an error listing known kinds."
  (or (gethash kind *templates*)
      (error "unknown template kind ~S (known: ~{~S~^ ~})"
             kind (loop for k being the hash-keys of *templates* collect k))))

(defun %system-load-failure-p (entry)
  "True when a failed_tests ENTRY is the SYSTEM-LOAD sentinel — the whole
test system failed to load, so no entry carries real per-symbol evidence
for or against any target (a SYSTEM-LOAD failure text has no reason to
mention any particular symbol, resolved or not)."
  (and (hash-table-p entry) (equal (gethash "test_name" entry) "SYSTEM-LOAD")))

(defun default-symbol-resolved-p (target result)
  "The shared positive-evidence predicate: suite green, or failed_tests
present and TARGET's symbol absent from them. Tool errors, detail-less
failures, and a SYSTEM-LOAD sentinel (the whole test system failed to
load) are NOT resolved."
  (when (hash-table-p result)
    (let* ((failed (gethash "failed_tests" result))
           (failures (coerce (or failed #()) 'list))
           (sym (target-symbol target)))
      (cond
        ((some #'%system-load-failure-p failures) nil)
        (failures
         (notany (lambda (entry) (entry-mentions-p entry sym)) failures))
        ((eql (gethash "failed" result) 0) t)
        (t nil)))))
