;;;; tests/agent/spec-ledger-test.lisp
;;;;
;;;; The spec ledger folds cl-mcp's cl-spec tool results into per-contract
;;;; state. Inputs are the REAL responses captured in the compat goldens
;;;; (tests/compat/golden/e22cf9e/spec/), not hand-written shapes.

(defpackage #:cl-harness/tests/agent/spec-ledger-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:read-golden)
  (:import-from #:cl-harness/src/agent/projection
                #:interaction
                #:apply-interaction)
  (:import-from #:cl-harness/src/agent/spec-ledger
                #:spec-ledger
                #:contract-results
                #:find-contract-result
                #:active-counterexamples
                #:contracts-verified-p
                #:last-spec-call-error
                #:last-input-check
                #:contract-result-kind
                #:contract-result-status
                #:contract-result-seed
                #:contract-result-digest
                #:contract-result-verified
                #:contract-result-gaps
                #:contract-result-counterexample
                #:contract-result-failure-reason
                #:contract-result-replay
                #:input-check-status
                #:input-check-outcome))

(in-package #:cl-harness/tests/agent/spec-ledger-test)

(defparameter +clamp+ "CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP")

(defvar *seq* 0)

(defun %interaction (suite name tool &optional (label "e22cf9e"))
  (let* ((response (read-golden label suite name))
         (err (gethash "error" response)))
    (make-instance 'interaction
                   :tool tool
                   :arguments (make-hash-table :test #'equal)
                   :result (unless err (gethash "result" response))
                   :error-message (and err (gethash "message" err))
                   :action-seq (incf *seq*)
                   :observation-seq (incf *seq*))))

(defun %ledger (&rest steps)
  "A SPEC-LEDGER folded over STEPS, each (NAME TOOL) of the spec suite."
  (let ((ledger (make-instance 'spec-ledger)))
    (dolist (step steps ledger)
      (apply-interaction ledger (%interaction :spec (first step) (second step))))))

(deftest a-failing-contract-records-its-shrunk-counterexample
  (let* ((ledger (%ledger '("check-function-red" "spec-check")))
         (result (find-contract-result ledger +clamp+)))
    (ok result)
    (ok (equal "contract" (contract-result-kind result)))
    (ok (equal "failed" (contract-result-status result)))
    (ok (equal "42" (contract-result-seed result)))
    (ok (stringp (contract-result-digest result)))
    (ng (contract-result-verified result))
    (ok (equal '(("X" . "93") ("LO" . "0") ("HI" . "1"))
               (contract-result-counterexample result)))
    (ok (equal "postcondition" (contract-result-failure-reason result)))
    (ok (equal (list result) (active-counterexamples ledger)))))

(deftest a-batch-records-every-item-and-its-replay
  (let ((ledger (%ledger '("batch-red" "spec-check-batch"))))
    (ok (= 3 (length (contract-results ledger))))
    (ok (= 2 (length (active-counterexamples ledger))))
    (let ((holds (find-contract-result
                  ledger "clh-compat-clamp/specs/main::clamp-stays-in-range")))
      (ok (contract-result-verified holds) "a name matches case-insensitively")
      (ok (member "input-coverage-unmeasured" (contract-result-gaps holds) :test #'equal)))
    (let ((replay (contract-result-replay (find-contract-result ledger +clamp+))))
      (ok (and (hash-table-p replay) (equal "42" (gethash "seed" replay)))))))

(deftest a-later-pass-resolves-the-counterexample
  (let ((ledger (%ledger '("batch-red" "spec-check-batch")
                         '("edit-fix" "lisp-edit-form")
                         '("reload-specs" "load-system")
                         '("batch-green" "spec-check-batch"))))
    (ok (null (active-counterexamples ledger)))
    (ok (every #'contract-result-verified (contract-results ledger)))))

(deftest refusals-are-call-errors-not-verdicts
  (let ((not-loaded (%ledger '("check-before-cl-spec" "spec-check"))))
    (ok (search "cl-spec-not-loaded" (last-spec-call-error not-loaded)))
    (ok (null (contract-results not-loaded))))
  (let ((unknown (%ledger '("check-unknown-property" "spec-check"))))
    (ok (search "unresolved-symbol" (last-spec-call-error unknown))))
  (let ((ledger (make-instance 'spec-ledger)))
    (apply-interaction ledger (%interaction :base "spec-tools-disabled" "spec-list"))
    (ok (search "MCP_ENABLE_TOOL_GROUPS" (last-spec-call-error ledger)))))

(deftest verification-must-postdate-patches-and-be-clean-when-asked
  (let ((names (list +clamp+)))
    (let ((ledger (%ledger '("edit-fix" "lisp-edit-form")
                           '("reload-specs" "load-system")
                           '("check-function-green" "spec-check"))))
      (ok (contracts-verified-p ledger names))
      (ng (contracts-verified-p ledger names :clean t) "no kill since the patch"))
    (let ((ledger (%ledger '("edit-fix" "lisp-edit-form")
                           '("kill-worker" "pool-kill-worker")
                           '("clean-load-check-it" "load-system")
                           '("clean-load-specs" "load-system")
                           '("clean-batch" "spec-check-batch"))))
      (ok (contracts-verified-p ledger names :clean t)))
    (let ((ledger (%ledger '("check-function-green" "spec-check")
                           '("edit-fix" "lisp-edit-form"))))
      (ng (contracts-verified-p ledger names) "a patch after the check makes it stale"))
    (ng (contracts-verified-p (%ledger '("batch-green" "spec-check-batch")) '())
        "an empty acceptance list verifies nothing")))

(deftest one-concrete-input-is-remembered
  (let ((red (last-input-check (%ledger '("check-input-red" "spec-check-input")) +clamp+))
        (green (last-input-check (%ledger '("check-input-green" "spec-check-input")) +clamp+)))
    (ok (equal "failed" (input-check-status red)))
    (ok (equal "0" (input-check-outcome red)))
    (ok (equal "passed" (input-check-status green)))
    (ok (equal "5" (input-check-outcome green)))))

(deftest a-one-colon-name-finds-the-canonical-contract
  ;; #27: a name written with one colon, as a spec system's own callers do,
  ;; must find the canonical HOME-PACKAGE::NAME item.
  (let* ((ledger (%ledger '("check-function-red" "spec-check")))
         (single (find-contract-result ledger "clh-compat-clamp/src/main:clamp"))
         (double (find-contract-result ledger "clh-compat-clamp/src/main::CLAMP")))
    (ok single)
    (ok (eq single double))
    (ok (equal "failed" (contract-result-status single)))))
