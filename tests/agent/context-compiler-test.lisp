;;;; tests/agent/context-compiler-test.lisp
;;;;
;;;; Unit tests for src/agent/context-compiler.lisp (spec §8.3, doc
;;;; §4/§5/§6): hard token budget, empty-section elision, staleness
;;;; and promotion annotations, failure-analysis prioritisation.

(defpackage #:cl-harness/tests/agent/context-compiler-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/event
                #:make-harness-event)
  (:import-from #:cl-harness/src/agent/world-model
                #:make-standard-world-model
                #:update-world-model)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:read-golden)
  (:import-from #:cl-harness/src/agent/governor
                #:governor)
  (:import-from #:cl-harness/src/agent/context-compiler
                #:compile-context
                #:estimate-tokens
                #:render-tool-schemas))

(in-package #:cl-harness/tests/agent/context-compiler-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defvar *seq* 0)

(defun %feed (world-model type &rest plist)
  (update-world-model world-model
                      (make-harness-event
                       type (when plist (apply #'%hash plist))
                       :seq (incf *seq*))))

(defun %feed-interaction (world-model tool &key arguments result error)
  (%feed world-model :action "tool" tool "arguments" arguments)
  (if error
      (%feed world-model :observation "tool" tool "error" error)
      (%feed world-model :observation "tool" tool
             "result" (or result (%hash "ok" t)))))

(defun %sample-world-model ()
  "A world model with content in every section."
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed world-model :run-start
           "goal" "Fix the cache eviction bug"
           "acceptance_criteria" (list "tests pass"))
    (%feed world-model :decision
           "kind" "decision" "text" "no macro" "rationale" "one call site")
    (%feed world-model :decision
           "kind" "finding" "hypothesis" "lru list ordering"
           "probe" "repl" "finding" "reversed" "decision" "fix compare")
    (%feed-interaction world-model "lisp-read-file"
                       :arguments (%hash "path" "src/cache.lisp"))
    (%feed-interaction world-model "repl-eval"
                       :arguments (%hash "code" "(evict)")
                       :result (%hash "content"
                                      (list (%hash "type" "text"
                                                   "text" "NIL"))))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/cache.lisp"
                                         "form_type" "defun"
                                         "form_name" "evict"
                                         "operation" "replace"
                                         "content" "lru list ordering fix"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 4 "failed" 1
                                      "failed_tests"
                                      (list (%hash "test_name" "evict-test"
                                                   "reason" "boom"))))
    world-model))

(defun %green-world-model ()
  "Sample world model driven to a clean green finish."
  (let ((world-model (%sample-world-model)))
    (let ((*seq* 20))
      (%feed-interaction world-model "pool-kill-worker")
      (%feed-interaction world-model "load-system")
      (%feed-interaction world-model "run-tests"
                         :result (%hash "passed" 5 "failed" 0)))
    world-model))

(deftest estimate-tokens-is-ceiling-of-quarter
  (ok (= 1 (estimate-tokens "abc")))
  (ok (= 1 (estimate-tokens "abcd")))
  (ok (= 2 (estimate-tokens "abcde")))
  (ok (= 0 (estimate-tokens ""))))

(deftest generous-budget-includes-all-sections
  (let ((view (compile-context (%sample-world-model))))
    (ok (search "Fix the cache eviction bug" view))
    (ok (search "## Verification" view))
    (ok (search "evict-test" view))
    (ok (search "no macro" view))
    (ok (search "## Recent patches" view))
    (ok (search "## Runtime probes" view))
    (ok (search "src/cache.lisp" view))))

(deftest empty-sections-are-elided
  (let ((view (compile-context (make-standard-world-model))))
    (ok (not (search "## Decisions" view)))
    (ok (not (search "## Recent patches" view)))
    (ok (not (search "## Findings" view)))))

(deftest tiny-budget-is-hard-bounded
  (let* ((budget 35)
         (view (compile-context (%sample-world-model)
                                :token-budget budget)))
    (ok (<= (estimate-tokens view) budget))
    (ok (search "Fix the cache eviction bug" view))
    (ok (search "omitted" view))))

(deftest annotations-are-rendered
  (let ((view (compile-context (%green-world-model))))
    ;; The probe predates the patch → [STALE]; the patch content
    ;; contains the finding hypothesis → [PROMOTED].
    (ok (search "[STALE]" view))
    (ok (search "[PROMOTED]" view))
    (ok (search "clean-verified: YES" view))
    (ok (search "regression watch" view))
    (ok (search "evict-test" view))))

(deftest failure-analysis-prioritises-failures
  (let ((view (compile-context (%sample-world-model)
                               :decision-point :failure-analysis)))
    (let ((failures-at (search "## Active failures" view))
          (patches-at (search "## Recent patches" view)))
      (ok failures-at)
      (ok patches-at)
      (ok (< failures-at patches-at)))
    (ok (search "## Next step" view))
    ;; Stale probes are filtered out of failure analysis (fresh only).
    (ok (not (search "[STALE]" view)))))

(deftest source-facts-render-content-and-dedupe-repeats
  ;; What the guided live run was missing: the read CONTENT must reach
  ;; the view, and identical repeated reads must not multiply it.
  (flet ((%count-substring (needle haystack)
           (loop with start = 0
                 for position = (search needle haystack :start2 start)
                 while position
                 count 1
                 do (setf start (1+ position)))))
    (let ((*seq* 0)
          (world-model (make-standard-world-model)))
      (%feed world-model :run-start
             "goal" "g" "acceptance_criteria" (list "a"))
      (dotimes (i 3)
        (%feed-interaction world-model "lisp-read-file"
                           :arguments (%hash "path" "src/main.lisp")
                           :result (%hash "content"
                                          (list (%hash "type" "text"
                                                       "text" "(defun add (a b)
  (- a b))")))))
      (let ((view (compile-context world-model)))
        (ok (search "(- a b)" view))
        (ok (= 1 (%count-substring "(- a b)" view)))))))

(deftest stale-source-facts-withhold-misleading-content
  ;; After a patch the old read content is actively misleading — the
  ;; guided rerun kept re-patching because the view still showed the
  ;; pre-patch source. Stale facts keep their entry (annotate, don't
  ;; filter, §9) but withhold the content with a re-read hint.
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed world-model :run-start
           "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "lisp-read-file"
                       :arguments (%hash "path" "src/main.lisp")
                       :result (%hash "content"
                                      (list (%hash "type" "text"
                                                   "text" "(- a b)"))))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/main.lisp"
                                         "form_type" "defun"
                                         "form_name" "add"
                                         "operation" "replace"
                                         "content" "(+ a b)"))
    (let ((view (compile-context world-model)))
      (ok (search "[STALE]" view))
      (ok (not (search "(- a b)" view)))
      (ok (search "re-read" view)))))

(deftest superseded-stale-facts-drop-from-the-view
  ;; Run 5's loop: the agent re-read after the patch as hinted, but
  ;; the stale entry (and its standing \"re-read to refresh\" hint)
  ;; stayed in the view — so it re-read forever. Once a newer read of
  ;; the same file exists, the superseded stale fact must not render.
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed world-model :run-start
           "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "lisp-read-file"
                       :arguments (%hash "path" "src/main.lisp")
                       :result (%hash "content"
                                      (list (%hash "type" "text"
                                                   "text" "(- a b)"))))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/main.lisp"
                                         "form_type" "defun"
                                         "form_name" "add"
                                         "operation" "replace"
                                         "content" "(+ a b)"))
    (%feed-interaction world-model "lisp-read-file"
                       :arguments (%hash "path" "src/main.lisp")
                       :result (%hash "content"
                                      (list (%hash "type" "text"
                                                   "text" "(+ a b)"))))
    (let ((view (compile-context world-model)))
      (ok (search "(+ a b)" view))
      (ok (not (search "re-read to refresh" view)))
      (ok (not (search "[STALE]" view))))))

(deftest pre-patch-verification-is-annotated
  ;; Run 3's loop: source fixed, but the failure record and the red
  ;; run-tests line predate the patch — the model read them as "still
  ;; broken" and kept double-checking the source. Verification info
  ;; older than the last successful patch must say so explicitly.
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed world-model :run-start
           "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 0 "failed" 1
                                      "failed_tests"
                                      (list (%hash "test_name" "ADD-ADDS"
                                                   "description" "boom"))))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/main.lisp"
                                         "form_type" "defun"
                                         "form_name" "add"
                                         "operation" "replace"
                                         "content" "(+ a b)"))
    (let ((view (compile-context world-model)))
      (ok (search "re-run tests" view))))
  ;; A test run after the patch clears the annotation.
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed world-model :run-start
           "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/main.lisp"
                                         "form_type" "defun"
                                         "form_name" "add"
                                         "operation" "replace"
                                         "content" "(+ a b)"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 1 "failed" 0))
    (let ((view (compile-context world-model)))
      (ok (not (search "re-run tests" view))))))

(deftest render-tool-schemas-marks-required-params
  (let* ((desc (%hash "name" "lisp-read-file"
                      "inputSchema"
                      (%hash "properties"
                             (%hash "path" (%hash) "collapsed" (%hash))
                             "required" (vector "path"))))
         (out (render-tool-schemas (list desc))))
    (ok (search "lisp-read-file" out))
    (ok (search "path*" out))
    (ok (search "collapsed" out))
    (ok (not (search "collapsed*" out)))))

(deftest render-tool-schemas-handles-missing-schema
  (let ((out (render-tool-schemas (list (%hash "name" "run-tests")))))
    (ok (search "run-tests" out))))

(deftest render-tool-schemas-empty-is-nil
  (ok (null (render-tool-schemas '()))))

(deftest render-tool-schemas-drops-noise-optionals
  ;; G1: niche optional keys a weak model fills spuriously (esp. readtable) must
  ;; NOT be rendered — showing them tempts the model to pass e.g.
  ;; readtable=:common-lisp, which cl-mcp rejects ("Readtable :X not found"),
  ;; stalling the patch loop. Required + genuinely-useful optionals still render.
  (let* ((desc
          (%hash "name" "lisp-patch-form" "inputSchema"
           (%hash "properties"
                  (%hash "file_path" (%hash) "form_name" (%hash)
                         "old_text" (%hash) "new_text" (%hash)
                         "readtable" (%hash) "dry_run" (%hash))
                  "required" (vector "file_path" "form_name" "old_text" "new_text"))))
         (out (render-tool-schemas (list desc))))
    (ok (search "file_path*" out))
    (ok (search "old_text*" out))
    (ok (not (search "readtable" out)))
    (ok (not (search "dry_run" out)))))

(deftest render-tool-schemas-shows-types-units-and-choices
  ;; Phase 2 pilot (2026-11-29): the view listed fs-read-file(limit, offset,
  ;; path*) and lisp-read-file(..., limit, ..., offset, ...) alike, though
  ;; cl-mcp's schema says fs-read-file counts characters and lisp-read-file
  ;; lines. Guided read .lisp files 60-200 characters at a time, counting in
  ;; lines (233 of its 342 fs-read-file calls asked for under 2000
  ;; characters), and wrote integers as strings ("offset": "440").
  (let* ((fs (%hash "name" "fs-read-file" "inputSchema"
                    (%hash "properties"
                           (%hash "path" (%hash "type" "string")
                                  "offset" (%hash "type" "integer"
                                                  "description" "0-based character offset to start reading")
                                  "limit" (%hash "type" "integer"
                                                 "description" "Maximum characters to return"))
                           "required" (vector "path"))))
         (lisp (%hash "name" "lisp-read-file" "inputSchema"
                      (%hash "properties"
                             (%hash "collapsed" (%hash "type" "boolean")
                                    "offset" (%hash "type" "integer"
                                                    "description" "0-based line offset; used when collapsed=false")
                                    "limit" (%hash "type" "integer"
                                                   "description" "Maximum lines to return; defaults to 500"))
                             "required" (vector))))
         (edit (%hash "name" "lisp-edit-form" "inputSchema"
                      (%hash "properties"
                             (%hash "operation" (%hash "type" "string"
                                                       "enum" (list "replace" "insert_before"
                                                                    "insert_after" "delete")))
                             "required" (vector "operation"))))
         (grep (%hash "name" "clgrep-search" "inputSchema"
                      (%hash "properties"
                             (%hash "form_types" (%hash "type" "array"
                                                        "items" (%hash "type" "string"))
                                    "timeout_seconds" (%hash "type" "number"
                                                             "description" "Stop after this many seconds")
                                    "pattern" (%hash "type" "string"
                                                     "description" "matched per line")))))
         (out (render-tool-schemas (list fs lisp edit grep))))
    (ok (search "fs-read-file(limit: int chars, offset: int chars, path*: str)" out))
    (ok (search "lisp-read-file(collapsed: bool, limit: int lines, offset: int lines)" out))
    (ok (search "operation*: replace|insert_before|insert_after|delete" out))
    (ok (search "form_types: [str]" out))
    (ok (search "pattern: str, timeout_seconds: num)" out)
        "only an integer that counts characters or lines carries a unit")))

(deftest failure-view-shows-current-patch-content
  ;; The agent must see the source it just wrote (the latest successful
  ;; patch's content), not only that a form was patched — otherwise it
  ;; patches blind and cannot tell whether its own edit was correct
  ;; (clh-histogram live run, 2026-06-13).
  (let ((view (compile-context (%sample-world-model)
                               :decision-point :failure-analysis)))
    (ok (search "lru list ordering fix" view))))

(deftest source-facts-dedupe-before-the-recent-window
  ;; A thrashing model re-reading one file must not evict older distinct
  ;; facts from the view: dedupe across ALL facts first, then take the
  ;; recent window. With take-then-dedupe, six identical re-reads pushed
  ;; every other fact out and the view forgot the layout (blind guided
  ;; re-read loop, 2026-07-12).
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "lisp-read-file"
                       :arguments (%hash "path" "src/main.lisp")
                       :result (%hash "content"
                                      (list (%hash "type" "text"
                                                   "text" "(defun add (a b) (- a b))"))))
    (dotimes (i 6)
      (%feed-interaction world-model "fs-read-file"
                         :arguments (%hash "path" "tests/t.lisp")
                         :result (%hash "content"
                                        (list (%hash "type" "text"
                                                     "text" "(deftest add-works)")))))
    (let ((view (compile-context world-model)))
      (ok (search "src/main.lisp" view))
      (ok (search "(defun add (a b) (- a b))" view))
      (ok (search "(deftest add-works)" view)))))

(deftest a-fixture-sized-read-reaches-the-view-whole
  ;; S3 guided 008-macro-expansion: the 1.2 KB file's excerpt stopped at 480
  ;; chars, right before the buggy expansion, so the agent re-read the file
  ;; five times and was parked. The whole file must reach the view.
  (let ((*seq* 0)
        (world-model (make-standard-world-model))
        (source (format nil "(defpackage #:demo (:use #:cl))~%(in-package #:demo)~%~
(defmacro with-counter ((name init) &body body)~%  ~S~%  `(let ((,name ,init)) ,@body ,init))~%"
                        (make-string 900 :initial-element #\d))))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "fs-read-file"
                       :arguments (%hash "path" "src/main.lisp")
                       :result (%hash "content" (list (%hash "type" "text" "text" source))))
    (let ((view (compile-context world-model)))
      (ok (search "`(let ((,name ,init)) ,@body ,init))" view))
      (ng (search "truncated" view)))))

(deftest discarded-run-tests-render-an-invocation-note
  ;; A mis-invoked run-tests (0 tests ran / test not found) is not a
  ;; verification result — but the model must SEE that its call was
  ;; discarded, or it re-issues the same wrong invocation forever.
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 2 "failed" 1 "failed_tests"
                                      (list (%hash "test_name" "T-X"
                                                   "reason" "boom"))))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 0 "failed" 0))
    (let ((view (compile-context world-model)))
      ;; The red run at seq 3 is still the authoritative verification...
      (ok (search "passed 2, failed 1" view))
      ;; ...and the discarded call is annotated, not silently dropped.
      (ok (search "DISCARDED" view))
      (ok (search "0 tests" view)))))

(defun %golden-result (name)
  (gethash "result" (read-golden "e22cf9e" :spec name)))

(deftest failing-contracts-render-their-counterexample
  ;; The view must show WHICH contract broke, HOW, and ON WHAT input — the
  ;; concrete hint a test failure's message rarely gives a weak model.
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "spec-check-batch" :result (%golden-result "batch-red"))
    (dolist (view (list (compile-context world-model)
                        (compile-context world-model :decision-point :failure-analysis)))
      (ok (search "Contracts" view))
      (ok (search "CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP" view))
      (ok (search "postcondition" view))
      (ok (search "X=93" view))
      (ok (search "seed 42" view)))))

(deftest a-pre-patch-contract-failure-says-how-to-recheck-it
  ;; P15 guided-contracts 023 r1: after a correct patch the contract line
  ;; said "predates the last patch — re-run tests"; run-tests never
  ;; refreshes a contract, so the agent re-ran the tests until the governor
  ;; parked it. The note on a contract must name the contract check.
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "spec-check-batch" :result (%golden-result "batch-red"))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/main.lisp" "form_type" "defun"
                                         "form_name" "clamp" "operation" "replace"
                                         "content" "(defun clamp (x lo hi) (max lo (min hi x)))")
                       :result (%hash "content" (list (%hash "type" "text" "text" "ok"))))
    (let* ((view (compile-context world-model))
           (line (find-if (lambda (line) (search "FAILED CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP" line))
                          (uiop:split-string view :separator '(#\Newline)))))
      (ok line)
      (ok (search "[predates the last patch — load-system, then re-check it with the replay]"
                  line))
      (ng (search "re-run tests" line)))))

(deftest a-mission-without-contracts-has-no-contracts-section
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 1 "failed" 0 "verdict" "pass"))
    (ng (search "Contracts" (compile-context world-model)))))

(defparameter +spectrum-report+
  (concatenate
   'string
   "{\"spectrum\":1,\"failing\":1,\"passing\":1149,\"functions\":984,\"ran\":28,"
   "\"suspects\":[{\"name\":\"APP::COMPARED-COMPONENTS\",\"file\":\"src/field-spec.lisp\","
   "\"line\":254,\"head\":\"(defun compared-components (object test)\",\"ef\":1,\"ep\":3,"
   "\"score\":0.5}],"
   "\"mentions\":[{\"name\":\"LAYOUT\",\"forms\":[{\"file\":\"src/call-schema.lisp\","
   "\"line\":30,\"head\":\"(defclass call-arguments-spec ()\"}]}]}"))

(deftest the-spectrum-probe-report-is-the-suspects-section
  (let ((*seq* 0)
        (world-model (make-standard-world-model)))
    (%feed-interaction world-model "repl-eval"
                       :arguments (%hash "code" (format nil "~A~%(progn)"
                                                        cl-harness/src/agent/localization:+spectrum-probe-marker+))
                       :result (%hash "stdout" (format nil "~A~%" +spectrum-report+)))
    (let ((view (compile-context world-model)))
      (ok (search "## Suspects" view))
      (ok (search "- src/field-spec.lisp:254 (defun compared-components (object test) — run by 1/1 failing, 3/1149 passing"
                  view))
      (ok (search "- LAYOUT is missing; src/call-schema.lisp:30 mentions it: (defclass call-arguments-spec ()"
                  view))
      ;; the probe is not listed as one of the agent's runtime probes
      (ok (not (search "## Runtime probes" view))))))

(deftest a-mission-without-the-probe-has-no-suspects-section
  (ok (not (search "## Suspects" (compile-context (%sample-world-model))))))

(deftest the-budget-section-says-what-is-left-and-warns-of-a-long-quiet-run
  ;; 2026-11-30-budget-view-design.md §2
  (let* ((*seq* 0)
         (governor (make-instance 'governor :max-actions 80))
         (world-model (make-standard-world-model :extra-projections (list :governor governor))))
    (dotimes (i 3)
      (%feed-interaction world-model "lisp-read-file"
                         :arguments (%hash "path" (format nil "src/f~D.lisp" i))))
    (let ((view (compile-context world-model)))
      (ok (search "## Budget" view))
      (ok (search "- Actions: 3 of 80 used; 77 left." view))
      (ok (not (search "since the last edit or test run" view))))
    (dotimes (i 27)
      (%feed-interaction world-model "clgrep-search"
                         :arguments (%hash "pattern" (format nil "p~D" i))))
    (let ((view (compile-context world-model)))
      (ok (search "- Actions: 30 of 80 used; 50 left." view))
      (ok (search "- 30 actions since the last edit or test run. More reading will not fix the failure"
                  view)))
    (testing "an edit ends the quiet run"
      (%feed-interaction world-model "lisp-edit-form"
                         :arguments (%hash "file_path" "src/f0.lisp" "form_type" "defun"
                                           "form_name" "f" "operation" "replace"
                                           "content" "(defun f () 1)"))
      (ok (not (search "since the last edit or test run" (compile-context world-model))))))
  (testing "without a governor's action budget there is no Budget section"
    (ok (not (search "## Budget" (compile-context (%sample-world-model)))))))

(deftest a-load-after-the-patch-points-at-the-next-verify
  ;; 2026-11-29 S1/S2 sweeps: 10 of 16 guided parks were load-system repeated
  ;; five times after a patch — the view's bare "load-system: OK" never said
  ;; the patched code was already loaded.
  (let ((*seq* 0) (world-model (make-standard-world-model)))
    (%feed world-model :run-start "goal" "g" "acceptance_criteria" (list "a"))
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 0 "failed" 1 "verdict" "fail"))
    (%feed-interaction world-model "lisp-edit-form"
                       :arguments (%hash "file_path" "src/a.lisp" "form_type" "defun"
                                         "form_name" "f" "operation" "replace"
                                         "content" "(defun f () 1)"))
    (%feed-interaction world-model "load-system"
                       :result (%hash "status" "loaded"))
    (let ((view (compile-context world-model)))
      (ok (search "after the latest patch" view))
      (ok (search "loading again changes nothing" view)))
    ;; once the post-patch run exists the hint is gone
    (%feed-interaction world-model "run-tests"
                       :result (%hash "passed" 1 "failed" 0 "verdict" "pass"))
    (ng (search "loading again" (compile-context world-model)))))
