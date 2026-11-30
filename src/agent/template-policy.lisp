;;;; src/agent/template-policy.lisp
;;;;
;;;; The lowest dial rung (specs docs/superpowers/specs/2026-06-13-template-fix-policy-design.md
;;;; and docs/superpowers/specs/2026-07-17-template-fix-vocabulary-design.md):
;;;; the harness FSM owns all agency; the LLM is reduced to a stateless
;;;; code-generation oracle that fills fully specified holes. The FSM
;;;; drives edit-template kinds through the edit-template protocol
;;;; (template-protocol.lisp); the :body template lives in
;;;; template-body.lisp.

(defpackage #:cl-harness/src/agent/template-policy
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/kernel
                #:control-policy
                #:decide
                #:make-decision
                #:decision-tool
                #:decision-arguments
                #:kernel-last-result
                #:kernel-last-action-error
                #:kernel-last-verdict)
  (:import-from #:cl-harness/src/agent/oracle
                #:verdict-pass-p
                #:verdict-reason
                #:verdict-evidence)
  (:import-from #:cl-harness/src/agent/spec-oracle
                #:spec-oracle
                #:narrow-spec-oracle)
  (:import-from #:cl-harness/src/agent/projection
                #:result-status-error-message)
  (:import-from #:cl-harness/src/agent/all-of-oracle
                #:with-acceptance)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:verification-oracle)
  (:import-from #:cl-harness/src/agent/template-protocol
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
                #:find-template
                #:template-system-prompt
                #:template-prompt
                #:template-extract
                #:template-edit-decision
                #:template-resolved-p
                #:read-spans
                #:bare-form-name
                #:find-named-span
                #:definition-head-text
                #:extract-definition-body
                #:degenerate-body-p
                #:entry-mentions-p
                #:undo-edit-arguments
                #:+whitespace+)
  (:import-from #:cl-harness/src/agent/template-body
                #:extract-method-body
                #:+template-snippet-system-prompt+)
  (:import-from #:cl-harness/src/agent/template-dispatch
                #:dispatch-targets)
  (:export #:extract-method-body
           #:template-fix-policy
           #:fix-target
           #:make-fix-target
           #:target-symbol
           #:target-file
           #:target-form-type
           #:target-form-name
           #:target-head
           #:target-contract
           #:target-original-body
           #:discover-targets
           #:contract-targets
           #:policy-state
           #:policy-system
           #:policy-test-system
           #:policy-parked
           #:+template-snippet-system-prompt+))

(in-package #:cl-harness/src/agent/template-policy)

;;; --- The template-fix FSM -------------------------------------------------
;;; The harness owns 100% of agency; the LLM only fills the current
;;; template's hole (prompt/extract/edit/resolution are delegated to the
;;; target's edit-template, see template-protocol.lisp). The kernel is
;;; one-decision-per-step (kernel.lisp), so each read/edit/verify is its
;;; own state; the LLM round-trip happens inside DECIDE at :gen (it is NOT a
;;; kernel :consult, which needs an oracle returning a verdict). Targets are
;;; discovered from SOURCE-FILES or injected via the :targets initarg.

(deftype fix-target ()
  "Backward-compatible alias for EDIT-TARGET; MAKE-FIX-TARGET constructs
the :body kind."
  'edit-target)

(defun make-fix-target (&rest args &key &allow-other-keys)
  "Backward-compatible constructor: a :body edit-target. A
caller-supplied :kind is ignored; this constructor always builds the
:body kind."
  (apply #'make-edit-target :kind :body args))

(defun %target-template (tgt)
  "The template instance for TGT's kind."
  (find-template (target-kind tgt)))

(defun %docstring-payload (body)
  "(:docstring DOC) when the definition BODY forms open with a documentation
string (a string with more forms after it), else NIL: the body template puts
DOC back in front of the filled body."
  (when (and (stringp (first body)) (rest body))
    (list :docstring (first body))))

(defun discover-targets (source file &key (package (find-package :cl-user)))
  "Parse SOURCE (text of FILE) and return (values TARGETS CLASS-TEXT
SUT-PACKAGE): the stub defmethod/defun forms as :body EDIT-TARGETs, the
concatenated defclass source, and the (in-package …) name string. Pure;
the FSM feeds it the fs-read-file result. A stub is a form whose body is
a constant / declare-only (reuses DEGENERATE-BODY-P)."
  (labels ((op-name (form) (and (consp form) (symbolp (first form))
                                (symbol-name (first form))))
           (op= (form name) (equal (op-name form) name))
           (gf-doc (form)
             (loop for opt in (cdddr form)
                   when (and (consp opt) (symbolp (first opt))
                             (string= (symbol-name (first opt)) "DOCUMENTATION"))
                     return (second opt))))
    (multiple-value-bind (spans err) (read-spans source package)
      (when err (return-from discover-targets (values nil "" nil)))
      (let ((contracts (make-hash-table :test 'equal))
            (class-parts '()) (sut-package nil) (targets '()))
        (dolist (span spans)
          (destructuring-bind (form start end) span
            (cond
              ((op= form "IN-PACKAGE")
               (when (symbolp (second form))
                 (setf sut-package (symbol-name (second form)))))
              ((op= form "DEFCLASS")
               (push (string-trim +whitespace+ (subseq source start end)) class-parts))
              ((op= form "DEFGENERIC")
               (let ((doc (gf-doc form)))
                 (when (and doc (symbolp (second form)))
                   (setf (gethash (symbol-name (second form)) contracts) doc)))))))
        (dolist (span spans)
          (let ((form (first span)))
            (when (member (op-name form) '("DEFMETHOD" "DEFUN") :test #'equal)
              (let ((body (if (string= (op-name form) "DEFMETHOD")
                              (extract-definition-body form)
                              (cdddr form))))
                (when (and (symbolp (second form)) (degenerate-body-p body))
                  (let ((sym (symbol-name (second form)))
                        (ft (string-downcase (op-name form)))
                        (head (definition-head-text form package)))
                    (push (make-edit-target
                           :kind :body
                           :symbol sym :file file :form-type ft
                           :form-name (if (string= ft "defmethod") head sym)
                           :head head :contract (gethash sym contracts)
                           :payload (%docstring-payload body))
                          targets)))))))
        (values (nreverse targets)
                (format nil "~{~A~^~2%~}" (nreverse class-parts))
                sut-package)))))

(defclass template-fix-policy (control-policy)
  ((snippet-fn :initarg :snippet-fn :reader policy-snippet-fn
               :documentation "Function (system-prompt user-prompt →
raw-LLM-string); the system prompt is the current target template's.")
   (system :initarg :system :reader policy-system)
   (test-system :initarg :test-system :reader policy-test-system)
   (sut-package :initarg :sut-package :initform "CL-USER"
                :accessor policy-sut-package)
   (clear-fasls-p :initarg :clear-fasls :initform t :reader %clear-fasls-p)
   (k :initarg :k :initform 3 :reader policy-k
      :documentation "Per-form attempt cap (malformed re-samples and
clean-but-wrong retries).")
   (targets :initarg :targets :initform nil :accessor policy-targets
            :documentation "When supplied, discovery is skipped (tests /
explicit). When NIL, DISCOVER reads SOURCE-FILES and fills this.")
   (class-text :initarg :class-text :initform "" :accessor policy-class-text)
   (goal :initarg :goal :initform nil :reader policy-goal
         :documentation "Optional mission/goal context string handed to
TEMPLATE-PROMPT.")
   (source-files :initarg :source-files :initform (list "src/main.lisp")
                 :reader policy-source-files)
   (dispatch-fn :initarg :dispatch-fn :initform nil :reader policy-dispatch-fn
                :documentation "Optional 1-arg diagnosis judge
(user-prompt → raw reply). When discovery finds no stub targets and
this is set, the FSM asks the dispatcher (DISPATCH-TARGETS) to pick
template kinds + targets as validated JSON; NIL keeps the previous
behavior (straight to the final clean gate).")
   (source-texts :initform nil :accessor policy-source-texts
                 :documentation "Alist of (path . text) accumulated by
:disc as it reads SOURCE-FILES — the exact texts the dispatcher quotes
and validates against.")
   (disc-files :initform nil :accessor policy-disc-files)
   (pending-file :initform nil :accessor policy-pending-file)
   (state :initform :init :accessor policy-state)
   (queue :initform nil :accessor policy-queue)
   (current :initform nil :accessor policy-current)
   (attempts :initform 0 :accessor policy-attempts)
   (feedback :initform nil :accessor policy-feedback)
   (parked :initform nil :accessor policy-parked)
   (snapshots :initform (make-hash-table :test 'equal) :reader policy-snapshots
              :documentation "File path → pre-edit text, captured by a
:snapshot read before the first edit touches that file; a park-time
restore writes this text back.")
   (edited-files :initform (make-hash-table :test 'equal)
                 :reader policy-edited-files
                 :documentation "File path → T once any edit landed on
that file. Suppresses late :snapshot reads that would capture post-edit
text as pre-edit when the original snapshot read failed.")
   (pending-candidate :initform nil :accessor policy-pending-candidate
                      :documentation "Candidate held while the :snapshot
read is in flight.")
   (pending-restore :initform nil :accessor policy-pending-restore
                    :documentation "The undo decision (a lisp-edit-form)
a park requested before advancing, or NIL.")
   (pending-edit :initform nil :accessor policy-pending-edit
                 :documentation "(tool . arguments) of the edit decision in
flight, until it lands.")
   (last-edit :initform nil :accessor policy-last-edit
              :documentation "(tool . arguments) of the current target's
last landed edit: what a restore undoes (UNDO-EDIT-ARGUMENTS). Cleared by a
restore and when the next target starts.")
   (restore-continuation :initform :advance
                         :accessor policy-restore-continuation
                         :documentation "What the :restore state does
after the snapshot write returns: :advance (park path) or :gen (the
retry path — the pre-edit text is back on disk, so text-anchored
old_text edits match again).")
   (injected-p :initform nil :accessor policy-injected-p
               :documentation "True when targets were injected (not discovered)
— the baseline cross-check filter is skipped for explicit targets.")
   (last-tests-result :initform nil :accessor policy-last-tests-result
                      :documentation "Most recent run-tests result hash
(baseline or per-form), used to snapshot a target's pre-patch failure count.")
   (pre-count :initform nil :accessor policy-pre-count
              :documentation "Count of failed_tests entries mentioning the
current target's symbol at the moment the target began — the baseline a
shared (overloaded) symbol's done-detection compares against.")
   (acceptance-oracles-fn
    :initarg :acceptance-oracles-fn :initform nil
    :reader policy-acceptance-oracles-fn
    :documentation "Optional function MODE → list of oracles ANDed with the
final clean verification (a mission's acceptance contracts).")
   (clean-oracle :accessor %clean-oracle))
  (:documentation "The lowest dial rung: the FSM owns all agency; the
LLM only fills a method body. Targets are discovered from SOURCE-FILES
(or injected via :targets)."))

(defun %snapshot-for (policy tgt)
  "The pre-edit file text captured for TGT's file, or NIL."
  (gethash (target-file tgt) (policy-snapshots policy)))

(defun %ensure-snapshot-then-edit (policy candidate)
  "If the current target's file has no snapshot yet, read it first
\(:snapshot state); otherwise emit the edit decision now. A file that
was already edited without a snapshot (its :snapshot read failed) is
never re-read — that would capture post-edit text as pre-edit — so it
stays snapshot-less and its parks skip the restore."
  (let ((tgt (policy-current policy)))
    (if (or (%snapshot-for policy tgt)
            (gethash (target-file tgt) (policy-edited-files policy)))
        (%make-edit-decision policy candidate)
        (progn
          (setf (policy-pending-candidate policy) candidate
                (policy-state policy) :snapshot)
          (make-decision
           :kind :act :tool "fs-read-file"
           :arguments (alexandria:plist-hash-table
                       (list "path" (target-file tgt)) :test #'equal)
           :reason "snapshot before first edit")))))

(defun %snapshot (policy kernel)
  "Store the snapshot text, then resume. A failed read (action error)
stores nothing — its result text is an ERROR MESSAGE, which must never
be written back as source — so the target proceeds snapshot-less and
its parks skip the restore. With a pending candidate (the pre-edit
snapshot path) the held edit is emitted; without one (a non-:body
target's pre-generation snapshot, see %START-TARGET) the target's
:original-form-text payload is filled from the snapshot and generation
starts."
  (let ((text (%result-text (kernel-last-result kernel)))
        (tgt (policy-current policy))
        (candidate (policy-pending-candidate policy)))
    (when (and (stringp text)
               (not (kernel-last-action-error kernel)))
      (setf (gethash (target-file tgt) (policy-snapshots policy)) text))
    (setf (policy-pending-candidate policy) nil)
    (if candidate
        (%make-edit-decision policy candidate)
        (progn
          (%fill-original-form-text policy tgt)
          (%gen policy)))))

(defun %make-edit-decision (policy candidate)
  "Ask the current target's template for the edit decision. On success,
move to :await-edit; when the template cannot locate its target, feed
the failure back and re-sample (bounded by the attempts cap) or park."
  (let ((tgt (policy-current policy)))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (%target-template tgt) tgt candidate
                                :file-text (%snapshot-for policy tgt))
      (cond (decision
             (setf (policy-state policy) :await-edit
                   (policy-pending-edit policy) (cons (decision-tool decision)
                                                      (decision-arguments decision)))
             decision)
            (t
             (setf (policy-feedback policy) feedback)
             (incf (policy-attempts policy))
             (if (< (policy-attempts policy) (policy-k policy))
                 (%gen policy)
                 (progn (%park-current policy
                                       (or feedback "could not locate target"))
                        (%maybe-restore-then-advance policy))))))))

(defun %clean-consult (policy)
  (setf (policy-state policy) :final)
  (make-decision :kind :consult :oracle (%clean-oracle policy)
                 :reason "final clean verification"))

(defun %undo-decision (policy tgt reason)
  "The lisp-edit-form decision that undoes TGT's last landed edit from its
file's pre-edit snapshot (UNDO-EDIT-ARGUMENTS), or NIL when no edit landed,
no snapshot exists or the edited form cannot be located. A whole-file
fs-write-file restore is refused by cl-mcp for an existing .lisp file, which
silently left every wrong edit on disk (all 28 restores in S3, 2026-11-29)."
  (let ((edit (policy-last-edit policy))
        (snapshot (%snapshot-for policy tgt)))
    (when (and edit snapshot)
      (let ((arguments (undo-edit-arguments (car edit) (cdr edit) snapshot)))
        (when arguments
          (make-decision :kind :act :tool "lisp-edit-form" :arguments arguments
                         :reason reason))))))

(defun %park-current (policy reason)
  "Park the current target under REASON. When an edit already landed on
its file and a pre-edit snapshot exists, request the undo of that edit
\(picked up by %MAYBE-RESTORE-THEN-ADVANCE), so a parked target never
leaves its wrong edit on disk."
  (let ((tgt (policy-current policy)))
    (when tgt
      (push (cons (target-symbol tgt) reason) (policy-parked policy))
      (when (target-edited-p tgt)
        (setf (policy-pending-restore policy)
              (%undo-decision policy tgt "restore parked target's form"))))))

(defun %maybe-restore-then-advance (policy)
  "If a park requested a restore, emit its undo edit first; else advance.
After the restore the in-image code still carries the parked (bad) patch
until the next target's reload or the final clean gate — that is fine,
because the clean oracle re-verifies from source with the policy's
:clear-fasls setting (default T) before judging."
  (let ((undo (policy-pending-restore policy)))
    (if undo
        (progn
         (setf (policy-pending-restore policy) nil
               (policy-last-edit policy) nil
               (policy-restore-continuation policy) :advance
               (policy-state policy) :restore)
         undo)
        (%advance policy))))

(defun %restore-then-gen (policy)
  "Re-sample after a landed-but-wrong edit: first undo that edit from the
current target's pre-edit snapshot, so text-anchored old_text edits (the
clause template's lisp-patch-form) match the on-disk text again — without
the restore every retry after a landed edit fails to patch until K is spent.
Targets without a landed edit, a snapshot or a locatable form generate
directly."
  (let* ((tgt (policy-current policy))
         (undo (and tgt (target-edited-p tgt)
                    (%undo-decision policy tgt "restore pre-edit form before retry"))))
    (if undo
        (progn
         (setf (policy-restore-continuation policy) :gen
               (policy-last-edit policy) nil
               (policy-state policy) :restore)
         undo)
        (%gen policy))))

(defun %refresh-snapshot-then-advance (policy)
  "After a target resolves: when its edit landed, re-read its file so
the stored snapshot becomes the POST-fix text before moving on — a
later same-file target's retry/park restore must never roll back this
target's landed fix with stale pre-fix text. Targets that resolved
without an edit advance directly (no extra read)."
  (let ((tgt (policy-current policy)))
    (if (and tgt (target-edited-p tgt))
        (progn
         (setf (policy-state policy) :snapshot-refresh)
         (make-decision :kind :act :tool "fs-read-file" :arguments
          (alexandria:plist-hash-table
           (list "path" (target-file tgt)) :test #'equal)
          :reason "refresh snapshot after resolve"))
        (%advance policy))))

(defun %snapshot-refresh (policy kernel)
  "Record the refreshed post-fix snapshot, then advance. On a clean
read the file's snapshot is REPLACED and the file leaves EDITED-FILES:
the new text is the pre-edit baseline for later same-file targets
\(their %START-TARGET fill quotes it too). On a failed read the stale
snapshot is DROPPED while EDITED-FILES keeps the file — later parks
and retries then skip the restore write (the established snapshot-less
semantics) instead of rolling back the resolved fix with stale text."
  (let* ((tgt (policy-current policy))
         (file (and tgt (target-file tgt)))
         (text (%result-text (kernel-last-result kernel))))
    (when file
      (if (and (stringp text) (not (kernel-last-action-error kernel)))
          (progn
           (setf (gethash file (policy-snapshots policy)) text)
           (remhash file (policy-edited-files policy)))
          (remhash file (policy-snapshots policy))))
    (%advance policy)))

(defun %advance (policy)
  "Move to the next target and return its first decision."
  (setf (policy-current policy) (pop (policy-queue policy))
        (policy-attempts policy) 0
        (policy-feedback policy) nil
        (policy-last-edit policy) nil
        (policy-pending-edit policy) nil)
  (%snapshot-pre-count policy)
  (%start-target policy))

(defun %policy-failed-summary (policy)
  "One line per entry (up to 5) of the latest run-tests failed_tests —
`- test_name: reason-or-description` — or NIL when no failure detail
has been captured."
  (let* ((result (policy-last-tests-result policy))
         (failed (and (hash-table-p result) (gethash "failed_tests" result)))
         (entries (coerce (or failed #()) 'list))
         (lines (loop for entry in entries
                      for i from 0 below 5
                      when (hash-table-p entry)
                        collect (format nil "- ~A: ~A"
                                        (or (gethash "test_name" entry) "?")
                                        (or (gethash "reason" entry)
                                            (gethash "description" entry)
                                            "failed")))))
    (when lines
      (format nil "~{~A~^~%~}" lines))))

(defun %fill-original-form-text (policy tgt)
  "Fill TGT's :original-form-text payload from its file's snapshot so
TEMPLATE-PROMPT can quote the definition. No-op when the snapshot is
missing, the form cannot be located, or the payload is already filled."
  (let ((text (%snapshot-for policy tgt)))
    (when (and (stringp text)
               (target-form-name tgt)
               (null (getf (target-payload tgt) :original-form-text)))
      (let ((span (find-named-span text
                                   (bare-form-name (target-form-name tgt))
                                   (find-package :cl-user)
                                   (target-form-type tgt))))
        (when span
          (destructuring-bind (form start end) span
            (declare (ignore form))
            (setf (target-payload tgt)
                  (list* :original-form-text
                         (string-trim +whitespace+ (subseq text start end))
                         (target-payload tgt)))))))))

(defun %start-target (policy)
  "Begin the current target (or run the final clean gate when none is
left). Non-:body kinds first capture their file's pre-edit snapshot so
TEMPLATE-PROMPT can quote the original definition; when a fresh
snapshot is already on hand (file untouched), the payload is filled
from it directly. :body targets and files already edited snapshot-less
go straight to generation."
  (let ((tgt (policy-current policy)))
    (cond
      ((null tgt) (%clean-consult policy))
      ((eq (target-kind tgt) :body) (%gen policy))
      ((gethash (target-file tgt) (policy-edited-files policy))
       ;; the snapshot (if any) predates edits — do not quote stale text
       (%gen policy))
      ((%snapshot-for policy tgt)
       (%fill-original-form-text policy tgt)
       (%gen policy))
      (t
       (setf (policy-pending-candidate policy) nil
             (policy-state policy) :snapshot)
       (make-decision
        :kind :act :tool "fs-read-file"
        :arguments (alexandria:plist-hash-table
                    (list "path" (target-file tgt)) :test #'equal)
        :reason "snapshot before generation")))))

(defun %gen (policy)
  "Sample a valid candidate (≤ K in-decide re-samples, feeding errors
back) through the current target's template and emit the edit, or park
the current form and advance. The snippet-fn receives the template's
own system prompt plus the per-target user prompt. Worst case
multiplies with %MAKE-EDIT-DECISION's locate-retries: each of its K
failures re-enters this K-sample loop, so one pathological target can
cost up to K² snippet calls before parking."
  (dotimes (attempt (policy-k policy))
    (declare (ignorable attempt))
    (let* ((tgt (policy-current policy))
           (template (%target-template tgt))
           (prompt (template-prompt template tgt
                                    :class-text (policy-class-text policy)
                                    :feedback (policy-feedback policy)
                                    :failed-tests (%policy-failed-summary policy)
                                    :goal (policy-goal policy)))
           (raw (handler-case (funcall (policy-snippet-fn policy)
                                       (template-system-prompt template)
                                       prompt)
                  (error (condition)
                    (setf (policy-feedback policy)
                          (format nil "snippet call error: ~A" condition))
                    nil))))
      (when raw
        (multiple-value-bind (candidate reason feedback)
            (template-extract template raw tgt
                              :package (or (find-package (policy-sut-package policy))
                                           (find-package :cl-user)))
          (if candidate
              (return-from %gen (%ensure-snapshot-then-edit policy candidate))
              (setf (policy-feedback policy)
                    (or feedback
                        (and reason (princ-to-string reason))
                        "invalid reply")))))))
  (%park-current policy "could not produce a valid candidate")
  (%maybe-restore-then-advance policy))

(defun %await-edit (policy kernel)
  (if (kernel-last-action-error kernel)
      (progn
        (setf (policy-feedback policy)
              (format nil "the edit failed: ~A" (kernel-last-action-error kernel)))
        (incf (policy-attempts policy))
        (if (< (policy-attempts policy) (policy-k policy))
            (%gen policy)
            (progn (%park-current policy "edit kept failing")
                   (%maybe-restore-then-advance policy))))
      (let ((tgt (policy-current policy)))
        (setf (policy-last-edit policy) (policy-pending-edit policy)
              (policy-pending-edit policy) nil
              (target-edited-p tgt) t
              (gethash (target-file tgt) (policy-edited-files policy)) t
              (policy-state policy) :verify)
        (make-decision
         :kind :act :tool "load-system"
         :arguments (alexandria:plist-hash-table
                     (append (list "system" (policy-system policy))
                             (when (%clear-fasls-p policy) (list "clear_fasls" t)))
                     :test #'equal)
         :reason "reload patched source"))))

(defun %load-status-error-message (result)
  "The load-system failure detail from RESULT when its own \"status\" field
says \"error\", or NIL when RESULT looks like a clean load. A load-system
call can fail WITHOUT tripping KERNEL-LAST-ACTION-ERROR: the tool call
succeeds at the MCP layer and reports the compile failure via this
status/message shape instead of a protocol-level isError. Delegates to the
shared RESULT-STATUS-ERROR-MESSAGE (the kernel now also surfaces this shape
as KERNEL-LAST-ACTION-ERROR; the check stays for results a policy reads
directly)."
  (result-status-error-message result))

(defun %verify (policy kernel)
  "After the reload: if load-system errored, the patched body did not build —
feed that back and retry/park. Running tests here would clear the load error
(`kernel-last-action-error`) before `%check` sees it and could mark a form
that never loaded as resolved (run-tests on the stale image). Only a clean
load proceeds to the target's check: its own contract for a contract target
(:check-contract), run-tests otherwise. A load-system call can also fail
without tripping KERNEL-LAST-ACTION-ERROR (see %LOAD-STATUS-ERROR-MESSAGE),
so that shape is checked too."
  (let ((load-error (or (kernel-last-action-error kernel)
                        (%load-status-error-message (kernel-last-result kernel)))))
    (if load-error
        (progn
          (setf (policy-feedback policy)
                (format nil "the patched form did not load: ~A" load-error))
          (incf (policy-attempts policy))
          (if (< (policy-attempts policy) (policy-k policy))
              (%restore-then-gen policy)
              (progn
                (%park-current policy "the patch kept failing to load")
                (%maybe-restore-then-advance policy))))
        (let* ((contract (getf (target-payload (policy-current policy)) :contract))
               (oracle (and contract (%acceptance-spec-oracle policy))))
          (if oracle
              (progn
                (setf (policy-state policy) :check-contract)
                (make-decision
                 :kind :consult
                 :oracle (narrow-spec-oracle oracle :functions (list contract))
                 :reason (format nil "does ~A hold now" contract)))
              (progn
                (setf (policy-state policy) :check)
                (make-decision
                 :kind :act :tool "run-tests"
                 :arguments (alexandria:plist-hash-table
                             (list "system" (policy-test-system policy))
                             :test #'equal)
                 :reason "verify the patched form")))))))

(defun %form-resolved-p (policy result)
  "True only on positive evidence that the current target now passes,
as judged by its template (TEMPLATE-RESOLVED-P). A tool error or a
detail-less failure is never resolved."
  (template-resolved-p (%target-template (policy-current policy))
                       (policy-current policy) result))

(defun %symbol-shared-p (policy)
  "True when another discovered target of the SAME KIND shares the
current target's symbol — an overloaded generic. Per-form run-tests
evidence keys off the operator symbol, which cannot tell overloads
apart, so done-detection must not gate on it for these targets (else an
already-patched overload looks unresolved whenever a sibling overload
still fails). A different-kind target on the same symbol (say a :head
rename next to a :body fill) is NOT an overload and must not slip into
the overload accounting."
  (let ((current (policy-current policy)))
    (and current
         (some (lambda (tgt)
                 (and (not (eq tgt current))
                      (eq (target-kind tgt) (target-kind current))
                      (equal (target-symbol tgt) (target-symbol current))))
               (policy-targets policy)))))

(defun %run-tests-errored-p (result)
  "True when the run-tests RESULT is a tool error or carries no test data —
the patched body did not build cleanly."
  (or (not (hash-table-p result))
      (and (gethash "isError" result) t)))

(defun %has-test-detail-p (result)
  "True when the run-tests RESULT carries a non-empty failed_tests array — the
per-test evidence a count comparison needs."
  (and (hash-table-p result)
       (let ((failed (gethash "failed_tests" result)))
         (and failed (plusp (length failed))))))

(defun %symbol-fail-count (result sym-name)
  "Number of failed_tests entries in the run-tests RESULT mentioning SYM-NAME."
  (if (hash-table-p result)
      (count-if (lambda (entry) (entry-mentions-p entry sym-name))
                (coerce (or (gethash "failed_tests" result) #()) 'list))
      0))

(defun %snapshot-pre-count (policy)
  "Record the current target's symbol failure count from the latest test
result — the baseline an overloaded symbol's done-detection compares against."
  (setf (policy-pre-count policy)
        (when (policy-current policy)
          (%symbol-fail-count (policy-last-tests-result policy)
                              (target-symbol (policy-current policy))))))

(defun %overload-resolved-p (policy result)
  "Done-detection for an overloaded (shared-symbol) target. The shared operator
symbol cannot single out one specializer, so resolution needs POSITIVE
evidence and is judged in two sound ways — never on a detail-less red run:

  1. the symbol is genuinely gone (`%form-resolved-p`: suite green, or
     failed_tests present and the symbol absent), or
  2. run-tests returned per-test detail AND this patch strictly reduced the
     symbol's failure count versus the target's PRE-COUNT.

A tool error, a detail-less red run, or a compiling-but-wrong body (no count
change) is NOT resolved and is retried.

KNOWN LIMITATION (re-review): branch 2 accepts any decrease, so an overload
with several failing assertions that the body only PARTIALLY fixes still
advances; the residual is caught by the final clean oracle (a safe give-up,
never a false :done). A precise per-overload check is impossible from the
shared symbol's aggregate, and retrying re-patches the form — which would risk
overwriting a *correct* sibling's body under a weak model. The overwrite-safe
advance-on-progress is the deliberate trade-off; a group-level retry with body
snapshot/revert is the path to full precision (tracked, docs/improvement-backlog)."
  (and (not (%run-tests-errored-p result))
       (or (%form-resolved-p policy result)
           (and (policy-pre-count policy)
                (%has-test-detail-p result)
                (< (%symbol-fail-count result
                                       (target-symbol (policy-current policy)))
                   (policy-pre-count policy))))))

(defun %retry-or-park (policy feedback park-reason)
  "The current target's edit landed and loaded but is wrong: count the
attempt, feed FEEDBACK back and re-sample from the restored snapshot, or
park under PARK-REASON once the K budget is spent."
  (incf (policy-attempts policy))
  (setf (policy-feedback policy) feedback)
  (if (< (policy-attempts policy) (policy-k policy))
      (%restore-then-gen policy)
      (progn
        (%park-current policy park-reason)
        (%maybe-restore-then-advance policy))))

(defun %check (policy kernel)
  (let ((result (kernel-last-result kernel)))
    (setf (policy-last-tests-result policy) result)
    (if (if (%symbol-shared-p policy)
            ;; Overloaded generic: the shared symbol can't single out this
            ;; specializer, so judge by progress against the pre-count — a
            ;; compiling-but-wrong body makes no progress and is retried.
            (%overload-resolved-p policy result)
            ;; cheap guard: a run-tests tool error is never positive evidence
            (and (not (%run-tests-errored-p result))
                 (%form-resolved-p policy result)))
        (%refresh-snapshot-then-advance policy)
        (%retry-or-park policy "the tests still fail for this target; the edit is wrong"
                        "wrong edit after retries"))))

(defun %check-contract (policy kernel)
  "Judge a contract target by its own contract (cl-spec oracle design §2.4):
resolved only when the narrowed spec check passed and is verified, never by
a symbol-name match against failing tests; otherwise retry with the new
failure as feedback, or park."
  (let ((verdict (kernel-last-verdict kernel)))
    (if (and verdict (verdict-pass-p verdict))
        (%refresh-snapshot-then-advance policy)
        (%retry-or-park policy
                        (format nil "the contract still fails: ~A"
                                (if verdict (verdict-reason verdict) "no verdict"))
                        "the contract still fails after retries"))))

(defun %final (policy kernel)
  (let ((verdict (kernel-last-verdict kernel)))
    (if (and verdict (verdict-pass-p verdict))
        (make-decision :kind :finish :reason "clean verification green")
        (make-decision
         :kind :give-up
         :reason (format nil "template-fix exhausted; unresolved: ~{~A~^, ~}"
                         (or (mapcar #'car (policy-parked policy))
                             (list "suite still red")))))))

(defun %result-text (result)
  "The text payload of an MCP content-style tool RESULT, or NIL."
  (when (hash-table-p result)
    (let ((content (gethash "content" result)))
      (when (and content (plusp (length content)))
        (let ((entry (elt content 0)))
          (when (hash-table-p entry) (gethash "text" entry)))))))

(defun %finish-discovery (policy)
  "After all source files are parsed (or targets injected) and the baseline
test has run, set up the work queue and start."
  (setf (policy-queue policy) (copy-list (policy-targets policy))
        (policy-current policy) (pop (policy-queue policy))
        (policy-attempts policy) 0
        (policy-feedback policy) nil)
  (%snapshot-pre-count policy)
  (%start-target policy))

(defun %disc-read-next (policy)
  "Emit an fs-read-file :act for the next source file, or finish discovery."
  (let ((file (pop (policy-disc-files policy))))
    (if file
        (progn
          (setf (policy-state policy) :disc
                (policy-pending-file policy) file)
          (make-decision
           :kind :act :tool "fs-read-file"
           :arguments (alexandria:plist-hash-table (list "path" file) :test #'equal)
           :reason (format nil "discover stubs in ~A" file)))
        (%finish-discovery policy))))

(defun %disc (policy kernel)
  "Parse the fs-read-file result into targets, accumulate, then read the
next file or finish discovery."
  (let ((source (%result-text (kernel-last-result kernel)))
        (file (policy-pending-file policy)))
    (when (stringp source)
      ;; keep the read text — the dispatcher quotes and validates
      ;; against the same texts discovery saw
      (setf (policy-source-texts policy)
            (append (policy-source-texts policy) (list (cons file source))))
      (multiple-value-bind (targets class-text pkg)
          (discover-targets source file :package (find-package :cl-user))
        (setf (policy-targets policy) (append (policy-targets policy) targets))
        (when (and class-text (plusp (length class-text)))
          (setf (policy-class-text policy)
                (if (plusp (length (policy-class-text policy)))
                    (concatenate 'string (policy-class-text policy)
                                 (string #\Newline) class-text)
                    class-text)))
        (when pkg (setf (policy-sut-package policy) pkg)))))
  (if (policy-disc-files policy)
      (%disc-read-next policy)
      (%baseline-load policy)))

(defun %baseline-load (policy)
  (setf (policy-state policy) :disc-baseline-test)
  (make-decision
   :kind :act :tool "load-system"
   :arguments (alexandria:plist-hash-table
               (append (list "system" (policy-system policy))
                       (when (%clear-fasls-p policy) (list "clear_fasls" t)))
               :test #'equal)
   :reason "baseline load for the failing-test cross-check"))

(defun %baseline-test (policy)
  (setf (policy-state policy) :disc-filter)
  (make-decision
   :kind :act :tool "run-tests"
   :arguments (alexandria:plist-hash-table
               (list "system" (policy-test-system policy)) :test #'equal)
   :reason "baseline tests for the failing-test cross-check"))

(defun %dispatch (policy)
  "Run the diagnosis dispatcher and queue its targets. A synchronous
LLM round inside DECIDE (same flavor as %GEN); on success the validated
targets become the work queue, on exhaustion the round is parked under
\"dispatch\" and the run proceeds honestly to the final clean gate —
fail-closed, never guessed targets."
  (multiple-value-bind (targets reason)
      (dispatch-targets (policy-dispatch-fn policy)
                        (policy-goal policy)
                        (%policy-failed-summary policy)
                        (policy-source-texts policy)
                        :k (policy-k policy))
    (cond (targets
           (setf (policy-targets policy) targets)
           (%finish-discovery policy))
          (t
           (push (cons "dispatch" (or reason "dispatch failed"))
                 (policy-parked policy))
           (%clean-consult policy)))))

(defun %disc-filter (policy kernel)
  "Record the baseline test result (for pre-count snapshots), then — for
discovered targets only — run the conservative failing-test cross-check: keep
only targets whose symbol appears in the baseline failures (untested stubs do
not block green). Injected targets are explicit and never filtered. On
absent/empty failure data, keep all."
  (let* ((result (kernel-last-result kernel))
         (failed (and (hash-table-p result) (gethash "failed_tests" result))))
    (setf (policy-last-tests-result policy) result)
    (when (and (not (policy-injected-p policy)) failed (plusp (length failed)))
      (setf (policy-targets policy)
            (remove-if-not
             (lambda (tgt)
               (some (lambda (entry)
                       (entry-mentions-p entry (target-symbol tgt)))
                     (coerce failed 'list)))
             (policy-targets policy)))))
  ;; Discovery found nothing (or the cross-check emptied it): the mission's
  ;; failing contracts name their functions directly, so ask them first;
  ;; then the dispatcher when one is wired. Injected-targets runs never
  ;; reach this empty (they are never filtered), and stub auto-discovered
  ;; targets take precedence over both.
  (cond ((policy-targets policy) (%finish-discovery policy))
        ((%acceptance-spec-oracle policy) (%contract-discovery policy))
        ((policy-dispatch-fn policy) (%dispatch policy))
        (t (%finish-discovery policy))))

(defun %acceptance-spec-oracle (policy)
  "The incremental spec oracle among the mission's acceptance oracles, or NIL."
  (let ((acceptance (policy-acceptance-oracles-fn policy)))
    (and acceptance
         (find-if (lambda (oracle) (typep oracle 'spec-oracle))
                  (funcall acceptance :incremental)))))

(defun %split-qualified (name)
  "(values PACKAGE-NAME SYMBOL-NAME) of a qualified symbol NAME such as
\"PKG::SYM\"; PACKAGE-NAME is NIL for a bare name."
  (let ((colon (position #\: name :from-end t)))
    (if colon
        (values (string-right-trim ":" (subseq name 0 colon)) (subseq name (1+ colon)))
        (values nil name))))

(defun %file-package (text)
  "The package name TEXT's first (in-package ...) form names, or NIL."
  (loop for (form) in (read-spans text (find-package :cl-user))
        when (and (consp form) (symbolp (first form))
                  (string= (symbol-name (first form)) "IN-PACKAGE")
                  (or (symbolp (second form)) (stringp (second form))))
          return (string (second form))))

(defun %locate-defun (source-texts package-name symbol-name)
  "(values FILE TEXT SPAN) of the defun named SYMBOL-NAME in SOURCE-TEXTS
\((path . text) ...), preferring a file whose in-package is PACKAGE-NAME;
SPAN is (form start end). NIL when no text defines it with a defun."
  (let ((fallback nil))
    (loop for (file . text) in source-texts
          for span = (find-named-span text symbol-name (find-package :cl-user) "defun")
          when span
            do (if (and package-name (string-equal package-name (or (%file-package text) "")))
                   (return-from %locate-defun (values file text span))
                   (unless fallback (setf fallback (list file text span)))))
    (values-list fallback)))

(defun contract-targets (evidence source-texts)
  "Body EDIT-TARGETs for the function contracts that fail in EVIDENCE (a spec
oracle's verdict evidence), each on the defun SOURCE-TEXTS ((path . text) ...)
holds for the contract's function. A target quotes the current definition,
the failure and its shrunk counterexample, and carries the contract's
qualified name as :contract in its payload, so the policy judges it by that
contract alone. Failing properties, and functions no defun in SOURCE-TEXTS
defines, yield no target."
  (let ((package (find-package :cl-user))
        (targets '()))
    (dolist (item (and (hash-table-p evidence) (gethash "items" evidence)))
      (when (and (hash-table-p item)
                 (equal "contract" (gethash "kind" item))
                 (member (gethash "status" item) '("failed" "error") :test #'equal)
                 (stringp (gethash "name" item)))
        (let ((name (gethash "name" item)))
          (multiple-value-bind (package-name symbol-name) (%split-qualified name)
            (multiple-value-bind (file text span)
                (%locate-defun source-texts package-name symbol-name)
              (when span
                (destructuring-bind (form start end) span
                  (let ((symbol (symbol-name (second form)))
                        (counterexample (gethash "counterexample" item)))
                    (push (make-edit-target
                           :kind :body :symbol symbol :file file :form-type "defun"
                           :form-name symbol
                           :head (definition-head-text form package)
                           :contract (format nil "the cl-spec contract ~A fails~@[ (~A)~]~
~@[ on ~A~]~@[ (seed ~A)~]. The contract is fixed; change the body so it holds."
                                             name (gethash "failure_reason" item)
                                             (and (stringp counterexample)
                                                  (plusp (length counterexample))
                                                  counterexample)
                                             (gethash "seed" item))
                           :original-body (subseq text start end)
                           :payload (list* :contract name
                                           (%docstring-payload (cdddr form))))
                          targets)))))))))
    (nreverse targets)))

(defun %contract-discovery (policy)
  "Ask the mission's contracts which functions they fail on: an incremental
consult of the acceptance spec oracle, read back in :disc-contracts."
  (setf (policy-state policy) :disc-contracts)
  (make-decision :kind :consult :oracle (%acceptance-spec-oracle policy)
                 :reason "which acceptance contracts fail"))

(defun %disc-contracts (policy kernel)
  "Queue a body target per failing function contract (CONTRACT-TARGETS); with
none, fall back to the dispatcher when one is wired, else go on to the final
clean gate."
  (let* ((verdict (kernel-last-verdict kernel))
         (targets (and verdict (not (verdict-pass-p verdict))
                       (contract-targets (verdict-evidence verdict)
                                         (policy-source-texts policy)))))
    (cond (targets
           (setf (policy-targets policy) targets)
           (%finish-discovery policy))
          ((policy-dispatch-fn policy) (%dispatch policy))
          (t (%finish-discovery policy)))))

(defun %init (policy)
  "Injected-targets start: mark injected and run a baseline load+test so the
per-form loop has a pre-count for overloaded symbols. The cross-check filter
is skipped for explicit targets (see %disc-filter)."
  (setf (policy-injected-p policy) t)
  (%baseline-load policy))

(defmethod decide ((policy template-fix-policy) kernel)
  (ecase (policy-state policy)
    (:init
     (if (policy-targets policy)
         ;; Injected targets: baseline load+test (no cross-check filter) so the
         ;; per-form loop has a pre-count for overloaded symbols.
         (%init policy)
         (progn
          (setf (policy-disc-files policy)
                  (copy-list (policy-source-files policy)))
          (%disc-read-next policy))))
    (:disc (%disc policy kernel))
    (:disc-baseline-test (%baseline-test policy))
    (:disc-filter (%disc-filter policy kernel))
    (:disc-contracts (%disc-contracts policy kernel))
    (:snapshot (%snapshot policy kernel))
    ;; The restore write's result is deliberately not inspected: even if the
    ;; write fails we continue — a park proceeds to the final clean gate,
    ;; which re-verifies everything; a retry's next patch simply fails and
    ;; feeds back through the K budget.
    (:restore (if (eq :gen (policy-restore-continuation policy))
                  (progn
                   (setf (policy-restore-continuation policy) :advance)
                   (%gen policy))
                  (%advance policy)))
    (:snapshot-refresh (%snapshot-refresh policy kernel))
    (:await-edit (%await-edit policy kernel))
    (:verify (%verify policy kernel))
    (:check (%check policy kernel))
    (:check-contract (%check-contract policy kernel))
    (:final (%final policy kernel))))

(defmethod initialize-instance :after ((policy template-fix-policy) &key)
  (setf (%clean-oracle policy)
        (with-acceptance (make-instance 'verification-oracle
                                        :system (policy-system policy)
                                        :test-system (policy-test-system policy)
                                        :mode :clean
                                        :clear-fasls (%clear-fasls-p policy))
                         (policy-acceptance-oracles-fn policy)
                         :clean)))
