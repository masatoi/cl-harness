;;;; src/agent/authoring-policy.lisp
;;;;
;;;; The test-authoring dial (spec docs/superpowers/specs/2026-06-14-test-authoring-design.md):
;;;; a goal-driven FSM that writes failing tests, gates them (RED-first +
;;;; LLM review), then delegates to an inner fix dial to implement to green.

(defpackage #:cl-harness/src/agent/authoring-policy
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/action
                #:strip-code-fence)
  (:import-from #:cl-harness/src/agent/projection
                #:result-status-error-message)
  (:import-from #:cl-harness/src/agent/kernel
                #:control-policy
                #:decide
                #:policy-stop-gate
                #:make-decision
                #:kernel-last-result
                #:kernel-last-action-error
                #:kernel-last-verdict)
  (:import-from #:cl-harness/src/agent/oracle
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/template-policy
                #:discover-targets
                #:target-head)
  (:export #:extract-deftest-forms
           #:+test-author-system-prompt+
           #:authoring-policy
           #:policy-state
           #:policy-mode
           #:policy-goal
           #:policy-test-file
           #:policy-authored-names
           #:policy-fix-policy
           #:policy-reviewer))

(in-package #:cl-harness/src/agent/authoring-policy)

(defparameter +ws+ '(#\Space #\Tab #\Newline #\Return #\Page))

(defparameter +authored-test-name+ "cl-harness-authored-tests"
  "The single deftest name the authoring dial manages via lisp-edit-form
replace, so re-authoring overwrites rather than accumulating and
fs-write-file (which cannot overwrite an existing .lisp) is avoided.")

(defun %read-forms (text)
  "Read all top-level forms from TEXT under *read-eval* nil in CL-USER.
Returns (values forms error-string)."
  (let ((*package* (find-package :cl-user))
        (*read-eval* nil)
        (forms '()))
    (handler-case
        (with-input-from-string (s text)
          (loop for form = (read s nil s)
                until (eq form s)
                do (push form forms)))
      (error (c)
        (return-from %read-forms
          (values (nreverse forms) (princ-to-string c)))))
    (values (nreverse forms) nil)))

(defun %deftest-form-p (form)
  "True when FORM is a proper (deftest NAME ...) list with a symbol name."
  (and (alexandria:proper-list-p form)
       (symbolp (first form))
       (string= (symbol-name (first form)) "DEFTEST")
       (symbolp (second form))))

(defun extract-deftest-forms (raw)
  "Validate RAW (an LLM reply) as one-or-more rove DEFTEST forms, parsed
with the Lisp reader (*read-eval* nil). Returns (values TEXT NAMES) on
success — TEXT the verbatim trimmed/de-fenced reply, NAMES the upcased
deftest-name strings — or (values NIL REASON) for the regenerate loop.

Standalone reader-based validator. The authoring FSM's live author path
uses %NORMALIZE-AUTHORED (which validates AND re-wraps the bodies into the
single fixed-name deftest the write mechanism replaces); this function is
retained as a reusable deftest checker."
  (let ((text (string-trim +ws+ (strip-code-fence raw))))
    (when (zerop (length text))
      (return-from extract-deftest-forms
        (values nil "reply was empty; emit rove deftest form(s)")))
    (multiple-value-bind (forms err) (%read-forms text)
      (cond
        (err (values nil (format nil "unbalanced/unreadable reply: ~A" err)))
        ((null forms) (values nil "no forms; emit rove deftest form(s)"))
        ((not (every #'%deftest-form-p forms))
         (values nil "reply must be ONLY rove deftest form(s), nothing else"))
        (t (values text
                   (mapcar (lambda (f) (symbol-name (second f))) forms)))))))

(defun %normalize-authored (raw name)
  "Read RAW (the LLM reply) as one-or-more rove deftest forms, collect
their assertion bodies, and re-emit them as ONE deftest named NAME. Bodies
are printed bare in CL-USER so their symbols re-read in the test package
(which :uses the SUT package). Returns (values TEXT NIL) or (values NIL
REASON) for the regenerate loop."
  (let ((text (string-trim +ws+ (strip-code-fence raw))))
    (when (zerop (length text))
      (return-from %normalize-authored
        (values nil "reply was empty; emit a rove deftest")))
    (multiple-value-bind (forms err) (%read-forms text)
      (cond
        (err (values nil (format nil "unreadable reply (use BARE symbol names, \
no package: prefixes): ~A" err)))
        ((null forms) (values nil "no forms; emit a rove deftest"))
        ((not (every #'%deftest-form-p forms))
         (values nil "reply must be ONLY rove deftest form(s)"))
        (t
         (let ((bodies (loop for f in forms append (cddr f))))
           (if (null bodies)
               (values nil "the deftest has no assertions")
               (let ((*package* (find-package :cl-user))
                     (*print-case* :downcase)
                     (*print-right-margin* nil)
                     (*print-pretty* t))
                 (values (format nil "(deftest ~A~%~{  ~S~^~%~})" name bodies)
                         nil)))))))))

(defparameter +test-author-system-prompt+
  "You are a Common Lisp test author. Given a GOAL and the code under
test, reply with ONLY one or more rove DEFTEST forms exercising the
goal — no defpackage, no in-package, no prose, no markdown, no code
fence. Shape: (deftest NAME (ok EXPR) (ok EXPR) ...). Reference the code
under test by the symbols shown. Whether the tests should fail now
(red-first) or pass against already-correct code is stated in the user
prompt — follow its EXPECTATION line. Use BARE symbol names exactly as
shown (e.g. add) — never package-qualified (no colon prefixes). The
deftest name does not matter."
  "System prompt for the test-author oracle; pair with MAKE-JUDGE-FN.")

(defclass authoring-policy (control-policy)
  ((mode :initarg :mode :initform :tdd :reader policy-mode)
   (supersedes :initarg :supersedes :initform +authored-test-name+
               :reader policy-supersedes)
   (goal :initarg :goal :reader policy-goal)
   (criteria :initarg :criteria :initform nil :reader policy-criteria)
   (system :initarg :system :reader policy-system)
   (test-system :initarg :test-system :reader policy-test-system)
   (source-file :initarg :source-file :initform "src/main.lisp"
                :reader policy-source-file)
   (test-file :initarg :test-file :reader policy-test-file)
   (test-package :initarg :test-package :reader policy-test-package)
   (author-fn :initarg :author-fn :reader policy-author-fn)
   (reviewer :initarg :reviewer :reader policy-reviewer)
   (fix-policy :initarg :fix-policy :initform nil :reader policy-fix-policy)
   (clear-fasls-p :initarg :clear-fasls :initform t :reader %clear-fasls-p)
   (k :initarg :k :initform 3 :reader policy-k)
   (state :initform :init :accessor policy-state)
   (attempts :initform 0 :accessor policy-attempts)
   (feedback :initform nil :accessor policy-feedback)
   (sut-package :initform "CL-USER" :accessor policy-sut-package)
   (sut-surface :initform "" :accessor policy-sut-surface)
   (authored-names :initform nil :accessor policy-authored-names)
   (last-attempt-text :initform "" :accessor %last-attempt-text)
   (authored-written-p :initform nil :accessor policy-authored-written-p))
  (:documentation "Test-authoring dial (spec 2026-06-14). MVP mode :tdd:
author failing tests, gate them (RED-first + review), then delegate the
fix to FIX-POLICY. The fix dial patches src/ only, so it cannot weaken
the gated tests."))

(defmethod initialize-instance :after ((policy authoring-policy) &key)
  "Fail fast on misconfiguration. Every mode except :coverage delegates the
fix to the inner dial, so a missing :fix-policy there is a configuration
error — caught here at construction rather than surfacing later as a
no-applicable-method on (decide nil ...)."
  (when (and (not (eq :coverage (policy-mode policy)))
             (null (policy-fix-policy policy)))
    (error "authoring-policy mode ~S requires a :fix-policy (the inner fix dial)."
           (policy-mode policy))))

(defun %managed-name (policy)
  "The deftest name this policy owns. :spec-change keeps the :supersedes
form's own name (replaced in place, so a second fixed-name deftest is never
created); :tdd uses the fixed name +AUTHORED-TEST-NAME+. SUPERSEDES may be a
symbol or string; coerce to a string."
  (if (eq :spec-change (policy-mode policy))
      (string (policy-supersedes policy))
      +authored-test-name+))

(defun %mode-expectation (policy)
  "The RED/GREEN instruction the author must follow, by mode. :coverage adds
tests for already-correct code (they must pass as-is); every other mode is
red-first (the tests must fail until the goal is implemented)."
  (if (eq :coverage (policy-mode policy))
      "EXPECTATION: these are COVERAGE tests for code that is ALREADY CORRECT — \
every test MUST PASS as-is; assert the behavior the code already has."
      "EXPECTATION: these tests MUST FAIL against the current (unfixed) code and \
pass only once the goal is implemented (red-first)."))

(defun %author-prompt (policy)
  "The per-attempt author prompt: goal + acceptance criteria + the SUT
surface (package, class, stub signatures), the mode's RED/GREEN
expectation, plus feedback from a rejected attempt."
  (format nil "GOAL:~%~A~@[~2%ACCEPTANCE CRITERIA:~%~{- ~A~%~}~]~2%~
CODE UNDER TEST (package ~A):~%~A~@[~2%PREVIOUS ATTEMPT REJECTED:~%~A~]~2%~
~A~2%Reply with ONLY rove deftest form(s)."
          (policy-goal policy) (policy-criteria policy)
          (policy-sut-package policy) (policy-sut-surface policy)
          (policy-feedback policy)
          (%mode-expectation policy)))

(defun %result-text (result)
  "Text payload of an MCP content-style RESULT, or NIL."
  (when (hash-table-p result)
    (let ((content (gethash "content" result)))
      (when (and content (plusp (length content)))
        (let ((entry (elt content 0)))
          (when (hash-table-p entry) (gethash "text" entry)))))))

(defun %skeleton (policy)
  "A fresh test file: defpackage (use cl + rove + the SUT package) + in-package.
Package names are emitted lower-case so the file reads like hand-written source."
  (let ((test-pkg (string-downcase (policy-test-package policy))))
    (format nil "(defpackage #:~A~%  (:use #:cl #:rove #:~A))~%~%(in-package #:~A)~%"
            test-pkg
            (string-downcase (policy-sut-package policy))
            test-pkg)))

(defun %act (tool args reason)
  "Build an :act decision for TOOL with ARGS (a plist) and a human REASON."
  (make-decision :kind :act :tool tool
                 :arguments (alexandria:plist-hash-table args :test #'equal)
                 :reason reason))

(defun %read-source (policy)
  "Emit the read of the SUT source file; next state parses its surface."
  (setf (policy-state policy) :parse-source)
  (%act "fs-read-file" (list "path" (policy-source-file policy))
        "read source for SUT surface"))

(defun %parse-source (policy kernel)
  "Derive the SUT package and surface from the source read, then emit the
read of the test file to decide whether a skeleton is needed."
  (let ((src (%result-text (kernel-last-result kernel))))
    (when (stringp src)
      (multiple-value-bind (targets class-text sut-package)
          (discover-targets src (policy-source-file policy))
        (when sut-package (setf (policy-sut-package policy) sut-package))
        (setf (policy-sut-surface policy)
              (format nil "~@[~A~2%~]~{~A~%~}"
                      (when (plusp (length class-text)) class-text)
                      (mapcar #'target-head targets))))))
  (setf (policy-state policy) :ensure-skeleton)
  (%act "fs-read-file" (list "path" (policy-test-file policy))
        "read test file"))

(defun %ensure-skeleton (policy kernel)
  (let ((existing (or (%result-text (kernel-last-result kernel)) "")))
    (if (search "(in-package" existing :test #'char-equal)
        (progn
          ;; A prior run may have left the fixed-name deftest; replace it on the
          ;; first write rather than inserting a duplicate. Only seed when
          ;; SUPERSEDES targets the fixed name (the default / re-author case);
          ;; an explicit :spec-change :supersedes for a different deftest must
          ;; win over this idempotent seeding. Checks are case-insensitive.
          (when (and (search +authored-test-name+ existing :test #'char-equal)
                     (string-equal (string (policy-supersedes policy))
                                   +authored-test-name+))
            (setf (policy-authored-written-p policy) t))
          (%author policy))
        (progn
          (setf (policy-state policy) :author-skeleton-written)
          (%act "fs-write-file"
                (list "path" (policy-test-file policy)
                      "content" (%skeleton policy))
                "write test-file defpackage skeleton")))))

(defun %skeleton-written (policy kernel)
  "After the skeleton fs-write-file: a tool error means the test file
exists but has no (in-package …) form (cl-mcp refuses to overwrite an
existing .lisp, and there is no anchor to insert after). Give up with a
clear reason rather than looping on failed authored edits."
  (if (kernel-last-action-error kernel)
      (make-decision
       :kind :give-up
       :reason (format nil "could not create the test-file skeleton (~A); the \
test file must be absent or already contain a defpackage + (in-package …)"
                       (kernel-last-action-error kernel)))
      (%author policy)))

(defun %regenerate (policy reason)
  "Record feedback and re-author within K, else give up."
  (incf (policy-attempts policy))
  (setf (policy-feedback policy) reason)
  (if (< (policy-attempts policy) (policy-k policy))
      (%author policy)
      (make-decision :kind :give-up
                     :reason (format nil "could not author acceptable tests: ~A"
                                     reason))))

(defun %author (policy)
  "Sample deftest form(s), normalize to the managed deftest name (the
:supersedes name for :spec-change, else the fixed name), and emit the
test-file edit (insert on the first write, replace thereafter)."
  (let ((raw (handler-case (funcall (policy-author-fn policy)
                                    (%author-prompt policy))
               (error (c) (setf (policy-feedback policy)
                                (format nil "author call error: ~A" c))
                 nil))))
    (if (null raw)
        (%regenerate policy (policy-feedback policy))
        (let ((name (%managed-name policy)))
          (multiple-value-bind (text reason) (%normalize-authored raw name)
            (if (null text)
                (%regenerate policy reason)
                (progn
                  (setf (policy-authored-names policy) (list (string-upcase name))
                        (%last-attempt-text policy) text
                        (policy-state policy) :author-written)
                  (%edit-authored policy text))))))))

(defun %edit-authored (policy text)
  "Emit the lisp-edit-form for the authored deftest. :spec-change replaces the
:supersedes form in place under its own name (so no duplicate fixed-name form
is created). :tdd manages the fixed name: insert after the in-package form on
the first write, replace it thereafter."
  (let ((name (%managed-name policy)))
    (cond
      ((eq :spec-change (policy-mode policy))
       (if (and (string-equal name +authored-test-name+)
                (not (policy-authored-written-p policy)))
           ;; default :supersedes (= the tool's fixed name) but it is absent
           ;; from the file → a replace is a guaranteed edit error; fail fast.
           (make-decision
            :kind :give-up
            :reason ":spec-change needs :supersedes to name an existing deftest in \
the test file (the default names the tool's own fixed deftest, absent here)")
           (%act "lisp-edit-form"
                 (list "file_path" (policy-test-file policy)
                       "form_type" "deftest" "form_name" name
                       "operation" "replace" "content" text)
                 "replace superseded tests")))
      ((policy-authored-written-p policy)
       (%act "lisp-edit-form"
             (list "file_path" (policy-test-file policy)
                   "form_type" "deftest" "form_name" +authored-test-name+
                   "operation" "replace" "content" text)
             "replace authored tests"))
      (t
       (%act "lisp-edit-form"
             (list "file_path" (policy-test-file policy)
                   "form_type" "in-package" "form_name" (policy-test-package policy)
                   "operation" "insert_after" "content" text)
             "insert authored tests")))))

(defun %author-written (policy kernel)
  (if (kernel-last-action-error kernel)
      (%regenerate policy (format nil "writing tests failed: ~A"
                                  (kernel-last-action-error kernel)))
      (progn
        (setf (policy-authored-written-p policy) t
              (policy-state policy) :author-loaded)
        (%act "load-system"
              (append (list "system" (policy-test-system policy))
                      (when (%clear-fasls-p policy) (list "clear_fasls" t)))
              "load the authored test system"))))

(defun %fq-authored-name (policy)
  "The fully-qualified rove test name PACKAGE::NAME of the managed authored
deftest, for run-tests' by-name scoping. run-tests resolves the name
case-insensitively."
  (format nil "~A::~A"
          (policy-test-package policy)
          (or (first (policy-authored-names policy)) (%managed-name policy))))

(defun %verify-run-args (policy)
  "run-tests arguments for the verify step. :coverage scopes the run to the
authored test by name so the pass/fail counts cover EXACTLY the authored
test (genuine authored-scoped positive evidence for green-first); red-first
modes run the whole system, since their gate keys on the authored names
appearing in failed_tests, which is robust to other tests in the suite."
  (if (eq :coverage (policy-mode policy))
      (list "system" (policy-test-system policy)
            "test" (%fq-authored-name policy))
      (list "system" (policy-test-system policy))))

(defun %load-status-error-message (result)
  "The load-system failure detail from RESULT when its own \"status\" field
says \"error,\" or NIL when RESULT looks like a clean load. A load-system
call can fail WITHOUT tripping KERNEL-LAST-ACTION-ERROR: the tool call
succeeds at the MCP layer and reports the compile failure via this
status/message shape instead of a protocol-level isError (same shape as
template-policy's %LOAD-STATUS-ERROR-MESSAGE). Delegates to the shared
RESULT-STATUS-ERROR-MESSAGE."
  (result-status-error-message result))

(defun %author-loaded (policy kernel)
  "After loading the authored tests: on a load error regenerate; else run
them to check their status by mode. :coverage runs the authored test BY
NAME (see %VERIFY-RUN-ARGS) so the counts are authored-scoped; red-first
modes run the whole system and gate on the authored names in failed_tests."
  (let ((load-error (or (kernel-last-action-error kernel)
                        (%load-status-error-message (kernel-last-result kernel)))))
    (if load-error
        (%regenerate policy (format nil "authored tests did not load: ~A" load-error))
        (progn
          (setf (policy-state policy) :author-verify)
          (%act "run-tests" (%verify-run-args policy)
                "verify the authored tests (mode-gated)")))))

(defun %mentions (needle text)
  "True when TEXT is a string containing NEEDLE (case-insensitive)."
  (and (stringp text) (search needle text :test #'char-equal) t))

(defun %name-in-failures-p (name failed)
  "True when an authored test NAME appears in the FAILED entries' test_name."
  (some (lambda (entry)
          (and (hash-table-p entry)
               (%mentions name (gethash "test_name" entry))))
        (coerce (or failed #()) 'list)))

(defun %authored-tests-red-p (policy result)
  "True only on positive evidence the authored tests fail: a clean load
gave a failed_tests array and EVERY authored name appears in it."
  (and (hash-table-p result)
       (not (gethash "isError" result))
       (let ((failed (gethash "failed_tests" result)))
         (and failed (plusp (length failed))
              (every (lambda (n) (%name-in-failures-p n failed))
                     (policy-authored-names policy))))))

(defun %result-count (result key)
  "The numeric count under KEY in RESULT, or NIL when absent or non-numeric."
  (let ((v (and (hash-table-p result) (gethash key result))))
    (and (realp v) v)))

(defun %authored-tests-green-p (policy result)
  "True only on positive evidence the authored coverage tests ran and passed.
The :coverage verify run is scoped to the authored test by name (see
%VERIFY-RUN-ARGS), so RESULT's aggregate counts cover exactly the authored
tests: require a clean load, zero failures, at least as many passes as
authored test names, and no authored name among the failures. A vacuous run
— the authored test absent (run-tests reports it failed/not-found) or empty
(no assertions, passed below the threshold) — therefore cannot read green."
  (and (hash-table-p result)
       (not (gethash "isError" result))
       (let ((failed (gethash "failed_tests" result))
             (failed-count (%result-count result "failed"))
             (passed-count (%result-count result "passed"))
             (names (policy-authored-names policy)))
         (and (eql failed-count 0)
              passed-count
              (>= passed-count (length names))
              (notany (lambda (n) (%name-in-failures-p n failed)) names)))))

(defun %review-subject (policy)
  "The review prompt: the goal, acceptance criteria, and the authored tests,
asking the reviewer to reject tautologies / dodges."
  (format nil "GOAL:~%~A~@[~2%ACCEPTANCE CRITERIA:~%~{- ~A~%~}~]~2%~
Do these rove tests faithfully and non-trivially encode the goal? \
Reject tautologies / empty tests / tests that dodge the goal.~2%~
AUTHORED TESTS:~%~A"
          (policy-goal policy) (policy-criteria policy)
          (%last-attempt-text policy)))

(defun %emit-review (policy)
  "Emit the :consult that asks the reviewer oracle to judge the tests."
  (setf (policy-state policy) :author-reviewed)
  (make-decision :kind :consult :oracle (policy-reviewer policy)
                 :subject (%review-subject policy)
                 :reason "review authored tests against the goal"))

(defun %author-verify (policy kernel)
  "After the authored run-tests: gate the tests by mode. :coverage is
GREEN-first — against correct code the authored tests must pass (clean
build, no authored name in failed_tests); a failing test is wrong and
regenerates. :tdd / :spec-change are RED-first — the authored tests must
fail against the unfixed code, else they are vacuous and regenerate."
  (let ((result (kernel-last-result kernel)))
    (if (eq :coverage (policy-mode policy))
        (if (%authored-tests-green-p policy result)
            (%emit-review policy)
            (%regenerate policy
                         "your test failed against the existing code; a coverage \
test must pass — assert the behavior the code actually has"))
        (if (%authored-tests-red-p policy result)
            (%emit-review policy)
            (%regenerate policy
                         "your tests passed on the unfixed code (vacuous or already \
met); assert the goal so they fail until it is implemented")))))

(defun %author-reviewed (policy kernel)
  "After the review verdict: a reject regenerates. On PASS, :coverage has
nothing to fix (the tests are authored and green), so the mission finishes;
:tdd / :spec-change advance to the inner fix dial (same step, mirroring the
adaptive dial)."
  (let ((verdict (kernel-last-verdict kernel)))
    (cond
      ((not (and verdict (verdict-pass-p verdict)))
       (%regenerate policy
                    (format nil "review rejected the tests: ~A"
                            (and verdict (verdict-reason verdict)))))
      ((eq :coverage (policy-mode policy))
       (make-decision :kind :finish
                      :reason "coverage tests added and green"))
      (t
       (setf (policy-state policy) :fix)
       (decide (policy-fix-policy policy) kernel)))))

(defmethod decide ((policy authoring-policy) kernel)
  "The test-authoring FSM (spec 2026-06-14): read source → ensure skeleton →
author → RED-first verify → review → delegate to the inner fix dial.
One decision per step; :fix hands off to FIX-POLICY's own DECIDE."
  (ecase (policy-state policy)
    (:init (%read-source policy))
    (:parse-source (%parse-source policy kernel))
    (:ensure-skeleton (%ensure-skeleton policy kernel))
    (:author-skeleton-written (%skeleton-written policy kernel))
    (:author (%author policy))
    (:author-written (%author-written policy kernel))
    (:author-loaded (%author-loaded policy kernel))
    (:author-verify (%author-verify policy kernel))
    (:author-reviewed (%author-reviewed policy kernel))
    (:fix (decide (policy-fix-policy policy) kernel))))

(defmethod policy-stop-gate ((policy authoring-policy) kernel)
  "The fix dial's stop gate, in the fix phase only: before it, the authored
tests have not passed their RED-first gate and review, so a green clean gate
says nothing of the goal."
  (when (and (eq :fix (policy-state policy)) (policy-fix-policy policy))
    (policy-stop-gate (policy-fix-policy policy) kernel)))
