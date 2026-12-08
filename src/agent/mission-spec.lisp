;;;; src/agent/mission-spec.lisp
;;;;
;;;; The mission spec (Phase 4, docs/superpowers/specs/
;;;; 2026-11-30-mission-spec-and-report-design.md §1): the file a person hands
;;;; the harness — what to fix, how acceptance is judged, where edits may go,
;;;; which API must survive, and the budget.

(defpackage #:cl-harness/src/agent/mission-spec
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:export #:mission-spec
           #:copy-mission-spec
           #:mission-spec-id
           #:mission-spec-goal
           #:mission-spec-project
           #:mission-spec-system
           #:mission-spec-test-system
           #:mission-spec-acceptance-tests
           #:mission-spec-contracts
           #:mission-spec-scope
           #:mission-spec-protected
           #:mission-spec-keep-api
           #:mission-spec-budget-actions
           #:mission-spec-budget-minutes
           #:mission-spec-budget-usd
           #:mission-spec-kind
           #:mission-spec-source-file
           #:mission-spec-test-file
           #:mission-spec-test-package
           #:mission-spec-isolation
           #:mission-spec-error
           #:mission-spec-error-message
           #:parse-mission-spec
           #:read-mission-spec))

(in-package #:cl-harness/src/agent/mission-spec)

(define-condition mission-spec-error (error)
  ((message :initarg :message :reader mission-spec-error-message))
  (:report (lambda (condition stream)
             (format stream "mission spec: ~A" (mission-spec-error-message condition))))
  (:documentation "A mission spec that cannot be run as written."))

(defstruct (mission-spec (:conc-name mission-spec-))
  "A parsed mission spec (design §1). PROJECT is a directory namestring ending
in /; SCOPE and PROTECTED are relative to it. CONTRACTS is the acceptance
contracts object as written (the bench task.json shape), or NIL; with contracts,
PROTECTED holds specs/ too, whatever the spec lists. BUDGET-USD
is the cost budget of the model calls, or NIL (none; a model with a known price
requires one: docs/superpowers/specs/2026-11-30-cost-budget-design.md §3). KIND
is :fix (turn failing tests green) or :tdd (write the tests, then the code, in
SOURCE-FILE and TEST-FILE, whose package is TEST-PACKAGE; Phase 3b,
2026-11-30-mission-plan-design.md §1). ISOLATION is where its cl-mcp runs: :required
in the sandbox or not at all, :preferred in the sandbox when docker and its image
are there, :none on the host (2026-11-30-sandbox-design.md §2.3)."
  (id nil :type string)
  (goal nil :type string)
  (project nil :type string)
  (system nil :type string)
  (test-system nil :type string)
  (acceptance-tests nil :type list)
  (contracts nil)
  (scope nil :type list)
  (protected nil :type list)
  (keep-api nil :type list)
  (budget-actions 80 :type (integer 1))
  (budget-minutes 30 :type (real (0)))
  (budget-usd nil :type (or null (real (0))))
  (kind :fix :type (member :fix :tdd))
  (source-file nil :type (or null string))
  (test-file nil :type (or null string))
  (test-package nil :type (or null string))
  (isolation :preferred :type (member :none :preferred :required)))

(alexandria:define-constant +spec-keys+
    '("id" "goal" "project" "system" "test_system" "acceptance" "scope" "protected"
      "keep_api" "budget" "kind" "source_file" "test_file" "test_package"
      "isolation")
  :test #'equal
  :documentation "The top-level keys of a mission spec.")

(alexandria:define-constant +acceptance-keys+ '("tests" "contracts")
  :test #'equal)

(alexandria:define-constant +budget-keys+ '("actions" "minutes" "usd")
  :test #'equal)

(alexandria:define-constant +contracts-keys+
    '("spec_system" "functions" "properties" "seed" "trials")
  :test #'equal
  :documentation "acceptance.contracts: the cl-spec system that registers the
contracts, the function specs and properties that must verify, and the seed and
trial budget (Phase 1.5's contract acceptance).")

(defun %spec-error (control &rest arguments)
  (error 'mission-spec-error :message (apply #'format nil control arguments)))

(defun %check-keys (table allowed where)
  "Signal when TABLE has a key outside ALLOWED; WHERE names the object."
  (maphash (lambda (key value)
             (declare (ignore value))
             (unless (member key allowed :test #'equal)
               (%spec-error "unknown key ~S~@[ in ~A~] (known: ~{~A~^, ~})"
                            key where allowed)))
           table))

(defun %required-string (table key)
  (let ((value (gethash key table)))
    (unless (and (stringp value) (plusp (length (string-trim " " value))))
      (%spec-error "~A is required and must be a non-empty string" key))
    value))

(defun %object (table key)
  "TABLE's KEY when it is an object, NIL when absent or null."
  (let ((value (gethash key table)))
    (unless (or (null value) (hash-table-p value))
      (%spec-error "~A must be an object" key))
    value))

(defun %string-list (table key where)
  "TABLE's KEY as a list of strings (NIL when absent or null)."
  (let ((value (gethash key table)))
    (unless (and (listp value) (every #'stringp value))
      (%spec-error "~A must be a list of strings" where))
    value))

(defun %id-p (id)
  (and (<= 1 (length id) 64)
       (or (digit-char-p (char id 0)) (lower-case-p (char id 0)))
       (every (lambda (char) (or (digit-char-p char) (lower-case-p char) (char= char #\-)))
              id)))

(defun %project-directory (project)
  "PROJECT as an absolute directory namestring ending in /."
  (let ((pathname (uiop:parse-native-namestring project)))
    (unless (uiop:absolute-pathname-p pathname)
      (%spec-error "project ~S must be an absolute directory" project))
    (uiop:native-namestring (uiop:ensure-directory-pathname pathname))))

(defun %check-relative (path where)
  "Signal unless PATH is relative to the project and stays inside it."
  (when (or (zerop (length path)) (char= #\/ (char path 0)) (search ".." path))
    (%spec-error "~A: ~S must be relative to the project and stay inside it" where path)))

(defun %relative-file (table key)
  "TABLE's KEY, a required path relative to the project that stays inside it."
  (let ((path (%required-string table key)))
    (%check-relative path key)
    path))

(defun %specs-directory-p (path)
  "True when PATH (relative) names the project's specs/ directory, however it is
spelled (specs, specs/, ./specs/): where a mission's contracts and the helpers
they call conventionally live."
  (equal '("specs")
         (remove-if (lambda (name) (member name '("" ".") :test #'string=))
                    (uiop:split-string path :separator "/"))))

(defun %positive (table budget key default type)
  "BUDGET's KEY, a positive number of TYPE, or DEFAULT when absent."
  (declare (ignore table))
  (let ((value (and budget (gethash key budget))))
    (cond ((null value) default)
          ((and (typep value type) (plusp value)) value)
          (t (%spec-error "budget.~A must be a positive ~(~A~)" key type)))))

(defun parse-mission-spec (table)
  "The MISSION-SPEC that TABLE (a mission spec file parsed as JSON, an EQUAL
hash-table) describes. Signals MISSION-SPEC-ERROR, naming the field, when a
required field is missing, a value is malformed, or a key is unknown (a typo
must not be silently ignored)."
  (unless (hash-table-p table)
    (%spec-error "the spec must be a JSON object"))
  (%check-keys table +spec-keys+ nil)
  (let ((acceptance (%object table "acceptance"))
        (budget (%object table "budget"))
        (kind (let ((kind (gethash "kind" table)))
                (cond ((or (null kind) (equal kind "fix")) :fix)
                      ((equal kind "tdd") :tdd)
                      (t (%spec-error "kind must be \"fix\" or \"tdd\", not ~S" kind)))))
        (isolation (let ((isolation (gethash "isolation" table)))
                     (cond ((null isolation) :preferred)
                           ((equal isolation "required") :required)
                           ((equal isolation "preferred") :preferred)
                           ((equal isolation "none") :none)
                           (t (%spec-error "isolation must be \"required\", \"preferred\" ~
or \"none\", not ~S" isolation))))))
    (when acceptance (%check-keys acceptance +acceptance-keys+ "acceptance"))
    (when budget (%check-keys budget +budget-keys+ "budget"))
    (make-mission-spec
     :id (let ((id (%required-string table "id")))
           (unless (%id-p id)
             (%spec-error "id ~S must be lower-case letters, digits and hyphens, ~
starting with a letter or digit" id))
           id)
     :goal (%required-string table "goal")
     :project (%project-directory (%required-string table "project"))
     :system (%required-string table "system")
     :test-system (%required-string table "test_system")
     :acceptance-tests (let ((tests (and acceptance (%string-list acceptance "tests"
                                                                  "acceptance.tests"))))
                         ;; the clean gate runs them by name, and the tests a
                         ;; tdd mission's author writes are one deftest the
                         ;; harness names: a name listed here would never exist
                         (when (and tests (eq kind :tdd))
                           (%spec-error "acceptance.tests is for a fix mission: a tdd ~
mission's author writes its tests as one deftest whose name the harness chooses, so no test ~
it writes can be named here; say what the tests must check in the goal"))
                         (dolist (name tests tests)
                           (unless (search "::" name)
                             (%spec-error "acceptance.tests: ~S is not package::test-name"
                                          name))))
     :contracts (let ((contracts (and acceptance (%object acceptance "contracts"))))
                  (when contracts
                    (%check-keys contracts +contracts-keys+ "acceptance.contracts")
                    (%required-string contracts "spec_system")
                    (%string-list contracts "functions" "acceptance.contracts.functions")
                    (%string-list contracts "properties" "acceptance.contracts.properties")
                    (unless (or (gethash "functions" contracts) (gethash "properties" contracts))
                      (%spec-error "acceptance.contracts names no functions or properties")))
                  contracts)
     :scope (let ((globs (%string-list table "scope" "scope")))
              (dolist (glob globs globs)
                (%check-relative glob "scope")))
     :protected (let ((dirs (or (%string-list table "protected" "protected")
                                (list "tests/"))))
                  (dolist (dir dirs)
                    (%check-relative dir "protected"))
                  ;; the contracts are the oracle, with the helpers they call
                  ;; (design 2026-11-29-cl-spec-oracle-design.md §3.1)
                  (if (and acceptance (%object acceptance "contracts")
                           (notany #'%specs-directory-p dirs))
                      (append dirs (list "specs/"))
                      dirs))
     :keep-api (%string-list table "keep_api" "keep_api")
     :budget-actions (%positive table budget "actions" 80 'integer)
     :budget-minutes (%positive table budget "minutes" 30 'real)
     :budget-usd (%positive table budget "usd" nil 'real)
     :kind kind
     :source-file (and (eq kind :tdd) (%relative-file table "source_file"))
     :test-file (and (eq kind :tdd) (%relative-file table "test_file"))
     :test-package (and (eq kind :tdd) (%required-string table "test_package"))
     :isolation isolation)))

(defun read-mission-spec (path)
  "The MISSION-SPEC in the JSON file at PATH."
  (let ((table (handler-case (parse-json (uiop:read-file-string path))
                 (error (condition)
                   (%spec-error "~A is not valid JSON: ~A" path condition)))))
    (parse-mission-spec table)))
