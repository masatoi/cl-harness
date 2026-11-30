;;;; tests/compat/scenarios.lisp
;;;;
;;;; The fixed cl-mcp call sequences the compat suite replays: captured once
;;;; per cl-mcp revision as golden responses (tools/compat/capture-golden.lisp)
;;;; and replayed live against a real cl-mcp subprocess
;;;; (tests/compat/live-test.lisp). Both feed the same expectations
;;;; (tests/compat/expectations.lisp), which run the responses through
;;;; cl-harness's real projections. Scenarios are data: argument values
;;;; :ROOT and (:PATH "rel") resolve against the suite's sandbox.

(defpackage #:cl-harness/tests/compat/scenarios
  (:use #:cl)
  (:import-from #:cl-ppcre)
  (:export #:+suites+
           #:suite-fixture
           #:suite-environment
           #:suite-scenarios
           #:scenario-name
           #:scenario-file-name
           #:prepare-sandbox
           #:replay-suite
           #:normalize-raw
           #:golden-root
           #:read-golden))

(in-package #:cl-harness/tests/compat/scenarios)

(defparameter +suites+ '(:base :spec)
  "Scenario suites. :BASE replays the agent loop's load/test/edit/error
shapes on benchmarks/000-smoke; :SPEC replays the cl-spec tools on the
contract fixture tests/compat/fixtures/clamp.")

(defparameter +base-scenarios+
  '((:name "initialize" :method "initialize")
    (:name "tools-list" :method "tools/list")
    (:name "set-project-root" :tool "fs-set-project-root" :args (("path" . :root)))
    (:name "worker-identity" :tool "repl-eval"
     :args (("code" . "(list (asdf:system-source-directory \"cl-mcp\") (lisp-implementation-version))")))
    (:name "load-ok" :tool "load-system" :args (("system" . "smoke")))
    (:name "run-tests-red" :tool "run-tests" :args (("system" . "smoke/tests")))
    (:name "run-tests-main-system" :tool "run-tests" :args (("system" . "smoke")))
    (:name "run-tests-unknown-name" :tool "run-tests"
     :args (("system" . "smoke/tests") ("test" . "smoke/tests/add-test::no-such-test")))
    (:name "run-tests-scoped-red" :tool "run-tests"
     :args (("system" . "smoke/tests") ("test" . "smoke/tests/add-test::add-returns-sum")))
    (:name "edit-undefined-var" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun") ("form_name" . "add")
            ("operation" . "replace")
            ("content" . "(defun add (x y) (+ x zzz-undefined-variable))")))
    (:name "load-undefined-var" :tool "load-system" :args (("system" . "smoke")))
    (:name "run-tests-undefined-var" :tool "run-tests" :args (("system" . "smoke/tests")))
    (:name "edit-reader-error" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun") ("form_name" . "add")
            ("operation" . "replace")
            ("content" . "(defun add (x y) (nosuchpkg-zzz::frob x y))")))
    (:name "load-reader-error" :tool "load-system" :args (("system" . "smoke")))
    (:name "run-tests-reader-error" :tool "run-tests" :args (("system" . "smoke/tests")))
    (:name "edit-fix" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun") ("form_name" . "add")
            ("operation" . "replace") ("content" . "(defun add (x y) (+ x y))")))
    (:name "load-after-fix" :tool "load-system" :args (("system" . "smoke") ("clear_fasls" . t)))
    (:name "run-tests-green" :tool "run-tests" :args (("system" . "smoke/tests")))
    (:name "kill-worker" :tool "pool-kill-worker" :args (("reset" . t)))
    (:name "clean-load" :tool "load-system" :args (("system" . "smoke")))
    (:name "clean-run-tests" :tool "run-tests" :args (("system" . "smoke/tests")))
    (:name "patch-old-text-miss" :tool "lisp-patch-form"
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun") ("form_name" . "add")
            ("old_text" . "(- x y)") ("new_text" . "(+ x y)")))
    (:name "edit-form-not-found" :tool "lisp-edit-form"
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun")
            ("form_name" . "no-such-fn") ("operation" . "replace")
            ("content" . "(defun no-such-fn () 1)")))
    (:name "read-outside-root" :tool "fs-read-file" :args (("path" . "/etc/hostname")))
    (:name "repl-error" :tool "repl-eval" :args (("code" . "(car 1)")))
    (:name "code-find" :tool "code-find" :args (("symbol" . "smoke/src/add:add")))
    (:name "read-collapsed" :tool "lisp-read-file" :args (("path" . (:path "src/add.lisp"))))
    (:name "clgrep" :tool "clgrep-search" :args (("pattern" . "defun add")))
    (:name "list-dir" :tool "fs-list-directory" :args (("path" . :root)))
    (:name "project-info" :tool "fs-get-project-info" :args ())
    ;; the base server runs without the cl-spec group: the refusal a spec
    ;; oracle must turn into an actionable reason
    (:name "spec-tools-disabled" :tool "spec-list" :args ())
    ;; the harness's own restore operations: a whole-file write over an
    ;; existing .lisp is refused (the template's fs-write-file restore failed
    ;; silently in every run until 2026-11-29), and delete undoes an insert
    (:name "overwrite-lisp-refused" :tool "fs-write-file"
     :args (("path" . "src/add.lisp") ("content" . "(in-package #:cl-user)")))
    (:name "insert-form" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun") ("form_name" . "add")
            ("operation" . "insert_after") ("content" . "(defun clh-compat-probe () :probe)")))
    (:name "delete-form" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/add.lisp")) ("form_type" . "defun")
            ("form_name" . "clh-compat-probe") ("operation" . "delete")))
    ;; a boolean false as the harness sends a model's false (E16)
    (:name "read-collapsed-false" :tool "lisp-read-file"
     :args (("path" . (:path "src/add.lisp")) ("collapsed" . yason:false))))
  "Agent-loop shapes on the smoke fixture, in state order: red → broken
edits (undefined variable, reader error) → fix → clean image → error shapes.")

(defparameter +spec-function+ "clh-compat-clamp/src/main::clamp")

(defparameter +spec-scenarios+
  `((:name "initialize" :method "initialize")
    (:name "set-project-root" :tool "fs-set-project-root" :args (("path" . :root)))
    (:name "load-app" :tool "load-system" :args (("system" . "clh-compat-clamp")))
    (:name "check-before-cl-spec" :tool "spec-check" :args (("function" . ,+spec-function+)))
    (:name "load-check-it" :tool "load-system" :args (("system" . "cl-spec/check-it")))
    (:name "load-specs" :tool "load-system" :args (("system" . "clh-compat-clamp/specs")))
    (:name "list" :tool "spec-list" :args (("detail" . "compact")))
    (:name "symbol" :tool "spec-symbol" :args (("symbol" . ,+spec-function+)))
    (:name "describe-contract" :tool "spec-describe"
     :args (("kind" . "function-spec") ("name" . ,+spec-function+)))
    (:name "check-function-red" :tool "spec-check"
     :args (("function" . ,+spec-function+) ("seed" . "42") ("trials" . 200)))
    (:name "check-property-holds" :tool "spec-check"
     :args (("property" . "clh-compat-clamp/specs/main::clamp-stays-in-range") ("seed" . "42")))
    (:name "check-property-red" :tool "spec-check"
     :args (("property" . "clh-compat-clamp/specs/main::clamp-hits-the-upper-bound")
            ("seed" . "42")))
    (:name "batch-red" :tool "spec-check-batch"
     :args (("symbol" . ,+spec-function+) ("seed" . "42") ("trials" . 100)))
    (:name "check-input-red" :tool "spec-check-input"
     :args (("function" . ,+spec-function+) ("arguments" . (10 0 5))))
    (:name "check-unknown-property" :tool "spec-check"
     :args (("property" . "clh-compat-clamp/specs/main::no-such-property")))
    (:name "check-digest-mismatch" :tool "spec-check"
     :args (("function" . ,+spec-function+) ("seed" . "42") ("trials" . 20)
            ("expect_definition_digest" . "0000000000000000")))
    (:name "edit-fix" :tool "lisp-edit-form" :settle t
     :args (("file_path" . (:path "src/main.lisp")) ("form_type" . "defun")
            ("form_name" . "clamp") ("operation" . "replace")
            ("content" . "(defun clamp (x lo hi)
  \"Return X limited to the closed interval [LO, HI].\"
  (max lo (min hi x)))")))
    (:name "reload-specs" :tool "load-system"
     :args (("system" . "clh-compat-clamp/specs") ("clear_fasls" . t)))
    (:name "check-function-green" :tool "spec-check"
     :args (("function" . ,+spec-function+) ("seed" . "42") ("trials" . 200)))
    (:name "batch-green" :tool "spec-check-batch"
     :args (("symbol" . ,+spec-function+) ("seed" . "42") ("trials" . 100)))
    (:name "check-input-green" :tool "spec-check-input"
     :args (("function" . ,+spec-function+) ("arguments" . (10 0 5))))
    (:name "kill-worker" :tool "pool-kill-worker" :args (("reset" . t)))
    (:name "clean-load-check-it" :tool "load-system" :args (("system" . "cl-spec/check-it")))
    (:name "clean-load-specs" :tool "load-system" :args (("system" . "clh-compat-clamp/specs")))
    (:name "clean-batch" :tool "spec-check-batch"
     :args (("symbol" . ,+spec-function+) ("seed" . "42") ("trials" . 100)))
    (:name "tools-list" :method "tools/list"))
  "cl-spec tool shapes on the clamp fixture: not loaded → red (contract,
property, batch, one input) → unknown name → digest mismatch → fix → green
→ clean image.")

(defun suite-scenarios (suite)
  "The scenario plists of SUITE, in replay order."
  (ecase suite
    (:base +base-scenarios+)
    (:spec +spec-scenarios+)))

(defun suite-fixture (suite)
  "The pristine fixture tree SUITE copies into its sandbox."
  (ecase suite
    (:base (asdf:system-relative-pathname "cl-harness" "benchmarks/000-smoke/fixture/"))
    (:spec (asdf:system-relative-pathname "cl-harness" "tests/compat/fixtures/clamp/"))))

(defun suite-environment (suite)
  "Extra \"NAME=value\" assignments the cl-mcp server needs for SUITE: the opt-in
tool groups a mission enables. The cl-spec tools are one: without it every
spec-* call is refused with JSON-RPC -32601 (measured on e22cf9e). Since cl-mcp
#497 (128b84c) clhs-lookup is one too, and a mission always enables it; a cl-mcp
from before has the tool anyway and ignores a group it does not know."
  (ecase suite
    (:base '("MCP_ENABLE_TOOL_GROUPS=clhs"))
    (:spec '("MCP_ENABLE_TOOL_GROUPS=cl-spec,clhs"))))

(defun scenario-name (scenario)
  (getf scenario :name))

(defun scenario-file-name (index scenario)
  "Golden file name of the INDEXth (1-based) SCENARIO."
  (format nil "~2,'0D-~A.json" index (scenario-name scenario)))

(defun prepare-sandbox (suite directory)
  "Copy SUITE's fixture into DIRECTORY (replaced if present). Returns DIRECTORY
as a directory pathname."
  (let ((target (uiop:ensure-directory-pathname directory)))
    (uiop:delete-directory-tree target :validate t :if-does-not-exist :ignore)
    (ensure-directories-exist (uiop:pathname-parent-directory-pathname target))
    (uiop:run-program (list "cp" "-a" (uiop:native-namestring (suite-fixture suite))
                            (string-right-trim "/" (uiop:native-namestring target)))
                      :output t :error-output t)
    target))

(defun %resolve-value (value root)
  (cond ((eq value :root) (uiop:native-namestring root))
        ((and (consp value) (eq (first value) :path))
         (uiop:native-namestring (merge-pathnames (second value) root)))
        (t value)))

(defun %arguments (scenario root)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key . value) in (getf scenario :args)
          do (setf (gethash key table) (%resolve-value value root)))
    table))

(defun %params (scenario root)
  (let ((method (getf scenario :method)))
    (cond
      ((equal method "initialize")
       (alexandria:plist-hash-table
        (list "protocolVersion" "2025-06-18"
              "capabilities" (make-hash-table :test #'equal)
              "clientInfo" (alexandria:plist-hash-table
                            (list "name" "cl-harness-compat" "version" "1")
                            :test #'equal))
        :test #'equal))
      (method nil)
      (t (alexandria:plist-hash-table
          (list "name" (getf scenario :tool) "arguments" (%arguments scenario root))
          :test #'equal)))))

(defun replay-suite (suite send-fn root &key (settle 1.1) after-initialize)
  "Replay SUITE through SEND-FN, a function (METHOD PARAMS) → the raw
JSON-RPC response string, with ROOT as the sandbox. After an edit the
replay waits SETTLE seconds so a same-second FASL cannot hide the edit (a
July cl-mcp then reports the OLD code as loaded). AFTER-INITIALIZE, when
given, is called once after the initialize response (the client sends
notifications/initialized there). Returns an alist (NAME . RAW) in order."
  (loop for scenario in (suite-scenarios suite)
        for method = (or (getf scenario :method) "tools/call")
        for raw = (funcall send-fn method (%params scenario root))
        collect (cons (scenario-name scenario) raw)
        do (when (and after-initialize (equal method "initialize"))
             (funcall after-initialize))
           (when (getf scenario :settle) (sleep settle))))

(defun %replace-all (text old new)
  (if (or (null old) (zerop (length old)))
      text
      (with-output-to-string (out)
        (loop with start = 0
              for hit = (search old text :start2 start)
              do (write-string text out :start start :end (or hit (length text)))
                 (if hit
                     (progn (write-string new out) (setf start (+ hit (length old))))
                     (return))))))

(defun normalize-raw (raw replacements)
  "RAW with every (FROM . TO) of REPLACEMENTS substituted, in order (put the
most specific directories first), then object ids, thread ids and heap
addresses made stable. Goldens are committed: no personal path may remain."
  (let ((text raw))
    (loop for (from . to) in replacements
          do (setf text (%replace-all text (string-right-trim "/" from)
                                      (string-right-trim "/" to))))
    (setf text (cl-ppcre:regex-replace-all "o-[0-9a-f]{32}-[0-9]+" text "o-ID"))
    (setf text (cl-ppcre:regex-replace-all "tid=[0-9]+" text "tid=N"))
    (cl-ppcre:regex-replace-all "\\{[0-9A-F]{6,16}\\}" text "{ADDR}")))

(defun golden-root ()
  "Directory holding one subdirectory of goldens per cl-mcp label."
  (asdf:system-relative-pathname "cl-harness" "tests/compat/golden/"))

(defun read-golden (label suite name)
  "The parsed golden JSON-RPC response NAME of SUITE under LABEL, or NIL when
that scenario was not captured for LABEL."
  (let* ((dir (merge-pathnames (format nil "~A/~(~A~)/" label suite) (golden-root)))
         (file (find-if (lambda (path)
                          (let ((base (pathname-name path)))
                            (and (> (length base) 3)
                                 (string= (subseq base 3) name))))
                        (directory (merge-pathnames "*.json" dir)))))
    (when file
      (cl-harness/src/agent/json:parse-json (uiop:read-file-string file)))))
