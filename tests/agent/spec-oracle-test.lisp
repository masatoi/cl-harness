;;;; tests/agent/spec-oracle-test.lisp
;;;;
;;;; The cl-spec acceptance oracle, judged on the REAL cl-mcp responses in
;;;; the compat goldens through a scripted environment.

(defpackage #:cl-harness/tests/agent/spec-oracle-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:read-golden)
  (:import-from #:cl-harness/src/agent/environment
                #:environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-error)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:oracle-name
                #:verdict-pass-p
                #:verdict-reason
                #:verdict-evidence)
  (:import-from #:cl-harness/src/agent/spec-oracle
                #:spec-oracle
                #:oracle-baseline-digests
                #:capture-contract-baseline
                #:contract-acceptance
                #:narrow-spec-oracle))

(in-package #:cl-harness/tests/agent/spec-oracle-test)

(defparameter +clamp+ "clh-compat-clamp/src/main::clamp")

(defparameter +properties+
  '("clh-compat-clamp/specs/main::clamp-stays-in-range"
    "clh-compat-clamp/specs/main::clamp-hits-the-upper-bound"))

(defclass scripted-environment (environment)
  ((script :initarg :script :accessor %script)
   (calls :initform nil :accessor %calls))
  (:documentation "Answers each PERFORM-ACTION with the next golden response
of the expected tool; a golden JSON-RPC error is signalled as MCP-ERROR, the
way the real environment does."))

(defmethod perform-action ((env scripted-environment) tool-name arguments)
  (push (cons tool-name arguments) (%calls env))
  (let ((step (pop (%script env))))
    (unless (and step (string= (first step) tool-name))
      (error "scripted environment: expected ~A, got ~A" (first step) tool-name))
    (let* ((response (read-golden "e22cf9e" (second step) (third step)))
           (err (gethash "error" response)))
      (if err
          (error 'mcp-error :code (gethash "code" err) :message (gethash "message" err))
          (gethash "result" response)))))

(defun %env (&rest steps)
  "STEPS are (TOOL SUITE NAME) golden responses, in call order."
  (make-instance 'scripted-environment :script steps))

(defun %oracle (&rest initargs)
  ;; INITARGS first: CLOS takes the leftmost of duplicated initargs.
  (apply #'make-instance 'spec-oracle
         (append initargs
                 (list :spec-system "clh-compat-clamp/specs"
                       :functions (list +clamp+) :properties +properties+))))

(deftest verified-contracts-pass-and-carry-their-evidence
  (let* ((env (%env '("load-system" :spec "load-check-it")
                    '("load-system" :spec "load-specs")
                    '("spec-check-batch" :spec "batch-green")))
         (verdict (evaluate (%oracle) env)))
    (ok (verdict-pass-p verdict))
    (ok (eq :contracts (oracle-name (%oracle))))
    (ok (search "3 verified" (verdict-reason verdict)))
    (ok (search "seed 42" (verdict-reason verdict)))
    (ok (= 3 (length (gethash "items" (verdict-evidence verdict)))))
    ;; the batch asks for exactly the acceptance names, seed and trials
    (let ((arguments (cdr (first (%calls env)))))
      (ok (equal (list +clamp+) (gethash "functions" arguments)))
      (ok (equal "42" (gethash "seed" arguments))))))

(deftest a-failing-contract-fails-and-names-its-counterexample
  (let ((verdict (evaluate (%oracle)
                           (%env '("load-system" :spec "load-check-it")
                                 '("load-system" :spec "load-specs")
                                 '("spec-check-batch" :spec "batch-red")))))
    (ng (verdict-pass-p verdict))
    (ok (search "CLAMP" (verdict-reason verdict)))
    (ok (search "X=" (verdict-reason verdict)))))

(deftest a-requested-name-the-run-did-not-check-fails
  (let ((verdict (evaluate (%oracle :properties (append +properties+
                                                        '("clh-compat-clamp/specs/main::ghost")))
                           (%env '("load-system" :spec "load-check-it")
                                 '("load-system" :spec "load-specs")
                                 '("spec-check-batch" :spec "batch-green")))))
    (ng (verdict-pass-p verdict))
    (ok (search "GHOST" (string-upcase (verdict-reason verdict))))))

(deftest the-clean-mode-starts-from-a-fresh-worker
  (let ((verdict (evaluate (%oracle :mode :clean)
                           (%env '("pool-kill-worker" :spec "kill-worker")
                                 '("load-system" :spec "clean-load-check-it")
                                 '("load-system" :spec "clean-load-specs")
                                 '("spec-check-batch" :spec "clean-batch")))))
    (ok (verdict-pass-p verdict))
    (ok (eq :clean-contracts (oracle-name (%oracle :mode :clean))))))

(deftest a-changed-definition-fails-the-gate
  ;; "never weaken a contract to pass": the baseline digest must still match
  (let* ((digests (make-hash-table :test #'equalp))
         (oracle (%oracle :baseline-digests digests)))
    (setf (gethash (string-upcase +clamp+) digests) "fnv1a64-v2:0000000000000000")
    (let ((verdict (evaluate oracle (%env '("load-system" :spec "load-check-it")
                                          '("load-system" :spec "load-specs")
                                          '("spec-check-batch" :spec "batch-green")))))
      (ng (verdict-pass-p verdict))
      (ok (search "definition changed" (verdict-reason verdict))))))

(deftest the-baseline-records-every-digest-before-the-mission
  (let* ((acceptance (contract-acceptance :spec-system "clh-compat-clamp/specs"
                                          :functions (list +clamp+) :properties +properties+))
         (oracle (first (funcall acceptance :incremental))))
    (capture-contract-baseline oracle (%env '("load-system" :spec "load-check-it")
                                            '("load-system" :spec "load-specs")
                                            '("spec-check-batch" :spec "batch-red")))
    (ok (= 3 (hash-table-count (oracle-baseline-digests oracle))))
    ;; both modes share the table, so the clean gate checks the same baseline
    (ok (eq (oracle-baseline-digests oracle)
            (oracle-baseline-digests (first (funcall acceptance :clean)))))))

(deftest the-capture-names-what-it-has-no-digest-for
  ;; The final gate fails on a requested name with no baseline digest, so a
  ;; mission needs to know before it starts (PR #14 re-review).
  (flet ((capture (&rest functions)
           (capture-contract-baseline
            (first (funcall (contract-acceptance :spec-system "clh-compat-clamp/specs"
                                                 :functions functions :properties +properties+)
                            :incremental))
            (%env '("load-system" :spec "load-check-it")
                  '("load-system" :spec "load-specs")
                  '("spec-check-batch" :spec "batch-red")))))
    (ng (nth-value 1 (capture +clamp+)) "every name got its digest")
    (let* ((missing "clh-compat-clamp/src/main::no-such-function")
           (failure (nth-value 1 (capture +clamp+ missing))))
      (ok (search missing failure))
      (ng (search (string-upcase +clamp+) (string-upcase failure))
          "a name that got its digest is not listed"))))

(deftest a-missing-baseline-digest-fails-the-final-gate
  ;; Without a baseline digest the gate cannot tell a weakened contract from
  ;; the original, so it must not pass (PR #14 review, finding 4; design
  ;; 2026-11-29-cl-spec-oracle-design.md §3.2).
  (let ((clean-gate (lambda () (%env '("pool-kill-worker" :spec "kill-worker")
                                     '("load-system" :spec "clean-load-check-it")
                                     '("load-system" :spec "clean-load-specs")
                                     '("spec-check-batch" :spec "clean-batch")))))
    (testing "the capture before the mission failed to load the system"
      (let* ((acceptance (contract-acceptance :spec-system "clh-compat-clamp/specs"
                                              :functions (list +clamp+)
                                              :properties +properties+))
             (incremental (first (funcall acceptance :incremental))))
        (ok (nth-value 1 (capture-contract-baseline
                          incremental (%env '("load-system" :base "load-reader-error")))))
        (let ((verdict (evaluate (first (funcall acceptance :clean)) (funcall clean-gate))))
          (ng (verdict-pass-p verdict))
          (ok (search "baseline" (verdict-reason verdict))))))
    (testing "the capture recorded the function but not the properties"
      (let ((digests (make-hash-table :test #'equalp)))
        (setf (gethash (string-upcase +clamp+) digests) "fnv1a64-v2:ff15e3008cdf2d6e")
        (let ((verdict (evaluate (%oracle :mode :clean :baseline-digests digests)
                                 (funcall clean-gate))))
          (ng (verdict-pass-p verdict))
          (ok (search "CLAMP-" (string-upcase (verdict-reason verdict)))))))
    (testing "an oracle without a baseline (a grade on restored specs) compares nothing"
      (ok (verdict-pass-p (evaluate (%oracle :mode :clean) (funcall clean-gate)))))))

(deftest a-narrowed-oracle-checks-one-name-against-the-same-baseline
  ;; the template's per-target check: one function, the mission's seed,
  ;; trials and baseline digests (a contract edited mid-mission still fails)
  (let* ((digests (let ((table (make-hash-table :test #'equalp)))
                    (setf (gethash (string-upcase +clamp+) table) "fnv1a64-v2:ff15e3008cdf2d6e")
                    table))
         (wide (%oracle :seed "7" :trials 33 :baseline-digests digests))
         (narrow (narrow-spec-oracle wide :functions (list +clamp+)))
         (env (%env '("load-system" :spec "load-check-it")
                    '("load-system" :spec "load-specs")
                    '("spec-check-batch" :spec "batch-green"))))
    (ok (eq digests (oracle-baseline-digests narrow)))
    (ok (verdict-pass-p (evaluate narrow env)))
    (let ((arguments (cdr (first (%calls env)))))
      (ok (equal (list +clamp+) (gethash "functions" arguments)))
      (ok (null (nth-value 1 (gethash "properties" arguments))) "no properties key")
      (ok (equal "7" (gethash "seed" arguments)))
      (ok (eql 33 (gethash "trials" arguments))))))

(deftest a-failing-item-carries-its-failure-reason-in-the-evidence
  (let* ((verdict (evaluate (%oracle)
                            (%env '("load-system" :spec "load-check-it")
                                  '("load-system" :spec "load-specs")
                                  '("spec-check-batch" :spec "batch-red"))))
         (item (find "CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP"
                     (gethash "items" (verdict-evidence verdict))
                     :key (lambda (item) (gethash "name" item)) :test #'string-equal)))
    (ok item)
    (ok (equal "postcondition" (gethash "failure_reason" item)))
    (ok (search "X=93" (gethash "counterexample" item)))))

(deftest refusals-fail-closed-with-an-actionable-reason
  (let ((disabled (evaluate (%oracle)
                            (%env '("load-system" :spec "load-check-it")
                                  '("load-system" :spec "load-specs")
                                  '("spec-check-batch" :base "spec-tools-disabled")))))
    (ng (verdict-pass-p disabled))
    (ok (search "MCP_ENABLE_TOOL_GROUPS" (verdict-reason disabled))))
  (let ((broken-load (evaluate (%oracle)
                               (%env '("load-system" :base "load-reader-error")))))
    (ng (verdict-pass-p broken-load))
    (ok (search "load" (verdict-reason broken-load)))))

(deftest an-oracle-with-nothing-to-verify-is-refused
  (ok (handler-case (progn (make-instance 'spec-oracle :spec-system "x/specs") nil)
        (error () t))))

(deftest an-empty-selection-list-is-omitted-not-sent-as-null
  ;; yason writes NIL as null, and cl-mcp refuses "properties must be an
  ;; array" (found by tools/bench/calibrate.lisp against the real server).
  (let ((env (%env '("load-system" :spec "load-check-it")
                   '("load-system" :spec "load-specs")
                   '("spec-check-batch" :spec "batch-green"))))
    (evaluate (%oracle :properties nil) env)
    (let ((arguments (cdr (first (%calls env)))))
      (ok (gethash "functions" arguments))
      (ng (nth-value 1 (gethash "properties" arguments))))))

(deftest a-one-colon-requested-name-is-matched-not-refused
  ;; #27: %judge compared names with string-equal, so `my-app:evict` never
  ;; matched the canonical item and the mission stopped with "was not checked".
  (let ((verdict (evaluate (%oracle :functions (list "clh-compat-clamp/src/main:clamp"))
                           (%env '("load-system" :spec "load-check-it")
                                 '("load-system" :spec "load-specs")
                                 '("spec-check-batch" :spec "batch-green")))))
    (ok (verdict-pass-p verdict) (verdict-reason verdict))))
