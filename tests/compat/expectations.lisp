;;;; tests/compat/expectations.lisp
;;;;
;;;; What cl-harness must DERIVE from cl-mcp's responses, checked by running
;;;; them through the real projections, oracles and parsers — not by
;;;; comparing JSON shapes. A PROVIDER is a function (NAME) → the parsed
;;;; JSON-RPC response of that scenario (a hash-table holding "result" or
;;;; "error"), or NIL when the scenario was not captured. The golden suite
;;;; (golden-test.lisp) and the live suite (live-test.lisp) call the same
;;;; checks, so a cl-mcp change that breaks a derivation fails both.

(defpackage #:cl-harness/tests/compat/expectations
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/projection
                #:interaction
                #:apply-interaction
                #:result-error-p)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:verification-ledger
                #:last-load
                #:last-test
                #:load-result-ok-p
                #:test-run-failed
                #:test-run-seq
                #:last-invocation-error
                #:clean-verified-p
                #:active-failures
                #:resolved-failures
                #:failure-record-test-name
                #:failure-record-reason)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:default-symbol-resolved-p)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:verification-oracle)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/environment
                #:environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/action
                #:action-error-hint)
  (:import-from #:cl-harness/src/agent/action-space
                #:make-action-space
                #:allowed-tools
                #:condition-rules)
  (:import-from #:cl-harness/src/agent/context-compiler
                #:render-tool-schemas)
  (:import-from #:cl-harness/src/verify
                #:parse-verify-result
                #:verify-result-status)
  (:export #:check-base
           #:check-spec
           #:+reviewed-runtime-native-tools+))

(in-package #:cl-harness/tests/compat/expectations)

(defparameter +opt-in-group-rules+ '("spec-*")
  "Action-space rules whose tools exist only when the server enables an
opt-in tool group (cl-spec). The base suite runs without groups, so these
rules are checked by the spec suite (S9) instead.")

(defparameter +reviewed-runtime-native-tools+
  '("clgrep-search" "clhs-lookup" "code-describe" "code-find" "code-find-references"
    "fs-get-project-info" "fs-list-directory" "fs-read-file"
    ;; not fs-set-project-root: the write guards resolve paths against the
    ;; harness's root, so the root is the harness's alone (PR #14 review)
    "fs-write-file" "inspect-object" "lisp-check-parens" "lisp-edit-form"
    "lisp-macroexpand" "lisp-patch-form" "lisp-read-file" "load-system"
    "pool-kill-worker" "pool-status" "repl-eval" "run-tests"
    ;; cl-spec tool group (2026-11-29): read a contract, check it, check one
    ;; input — the agent re-checks its counterexample with spec-check-input
    "spec-list" "spec-symbol" "spec-describe" "spec-check" "spec-check-batch"
    "spec-check-input")
  "Every tool the :runtime-native action space may admit, reviewed by hand.
A new cl-mcp tool that a glob rule happens to match (repl-close, which retires
the session's REPL for good, matched repl-* on 2026-11-29) must fail this
suite until someone decides it belongs to an agent's action space.")

;;; --- response access -------------------------------------------------------------

(defun %response (provider name)
  (or (funcall provider name)
      (error "compat: scenario ~A was not captured" name)))

(defun %result (provider name)
  (gethash "result" (%response provider name)))

(defun %error-message (provider name)
  (let ((err (gethash "error" (%response provider name))))
    (and (hash-table-p err) (gethash "message" err))))

(defvar *seq* 0)

(defun %interaction (provider name tool)
  "A paired INTERACTION for scenario NAME as the environment would record it:
a JSON-RPC error becomes the error message, anything else the result."
  (let ((message (%error-message provider name)))
    (make-instance 'interaction
                   :tool tool
                   :arguments (make-hash-table :test #'equal)
                   :result (unless message (%result provider name))
                   :error-message message
                   :action-seq (incf *seq*)
                   :observation-seq (incf *seq*))))

(defun %ledger (provider &rest steps)
  "A VERIFICATION-LEDGER folded over STEPS, each (NAME TOOL)."
  (let ((ledger (make-instance 'verification-ledger)))
    (dolist (step steps ledger)
      (apply-interaction ledger (%interaction provider (first step) (second step))))))

(defun %failure-names (ledger)
  (mapcar #'failure-record-test-name (active-failures ledger)))

(defun %target (symbol)
  (make-edit-target :kind :body :symbol symbol :file "src/add.lisp"
                    :form-type "defun" :form-name "add"))

;;; --- a scripted environment for the oracle checks ----------------------------------

(defclass %golden-environment (environment)
  ((script :initarg :script :accessor %script))
  (:documentation "Answers each PERFORM-ACTION with the next scripted result,
after checking the tool name — the oracle must call tools in this order."))

(defmethod perform-action ((env %golden-environment) tool-name arguments)
  (declare (ignore arguments))
  (let ((step (pop (%script env))))
    (unless (and step (string= (car step) tool-name))
      (error "golden environment: expected ~A, got ~A" (car step) tool-name))
    (cdr step)))

(defun %clean-verdict (provider &rest steps)
  "The :clean verification-oracle's verdict over STEPS, each (TOOL NAME)."
  (evaluate (make-instance 'verification-oracle :system "smoke"
                                                :test-system "smoke/tests" :mode :clean)
            (make-instance '%golden-environment
                           :script (mapcar (lambda (step)
                                             (cons (first step)
                                                   (%result provider (second step))))
                                           steps))))

;;; --- base suite ---------------------------------------------------------------------

(defun check-base (provider label)
  "Every derivation the agent loop relies on, for the base suite of LABEL."
  (testing (format nil "[~A] E1 a red run lands in the failure ledger" label)
    (let ((ledger (%ledger provider '("load-ok" "load-system") '("run-tests-red" "run-tests"))))
      (ok (and (last-test ledger) (plusp (test-run-failed (last-test ledger)))))
      (ok (member "ADD-RETURNS-SUM" (%failure-names ledger) :test #'equal))
      (ok (every (lambda (f) (search "Expect" (or (failure-record-reason f) "")))
                 (active-failures ledger)))))
  (testing (format nil "[~A] E2 a mis-scoped test name is discarded, not a red" label)
    (let* ((ledger (%ledger provider '("load-ok" "load-system")
                            '("run-tests-red" "run-tests")
                            '("run-tests-unknown-name" "run-tests")))
           (red-seq (test-run-seq (last-test ledger))))
      (ok (last-invocation-error ledger))
      (ok (equal '("ADD-RETURNS-SUM") (%failure-names ledger)))
      (ok (eql red-seq (test-run-seq (last-test ledger))))))
  (testing (format nil "[~A] E3 naming the main system is discarded" label)
    (let ((ledger (%ledger provider '("run-tests-main-system" "run-tests"))))
      (ok (null (last-test ledger)))
      (ok (last-invocation-error ledger))))
  (testing (format nil "[~A] E4 a compile failure is a failed load everywhere" label)
    (let ((ledger (%ledger provider '("load-reader-error" "load-system")))
          (result (%result provider "load-reader-error")))
      (ng (load-result-ok-p (last-load ledger)))
      (ok (result-error-p (%interaction provider "load-reader-error" "load-system")))
      (ok (cl-harness/src/agent/kernel::%result-error-text result))
      (ok (eq :load-failed
              (verify-result-status
               (parse-verify-result result (%result provider "run-tests-reader-error")))))))
  (testing (format nil "[~A] E5 tests behind a failed load never read as resolved" label)
    (let ((result (%result provider "run-tests-reader-error")))
      (ng (default-symbol-resolved-p (%target "ADD") result))
      (ng (eq :passed (verify-result-status
                       (parse-verify-result (%result provider "load-ok") result))))))
  (testing (format nil "[~A] E6 a green run resolves the ledger and the target" label)
    (let ((ledger (%ledger provider '("load-ok" "load-system")
                            '("run-tests-red" "run-tests")
                            '("load-after-fix" "load-system")
                            '("run-tests-green" "run-tests"))))
      (ok (null (active-failures ledger)))
      (ok (member "ADD-RETURNS-SUM" (mapcar #'failure-record-test-name (resolved-failures ledger))
                  :test #'equal))
      (ok (default-symbol-resolved-p (%target "ADD") (%result provider "run-tests-green")))
      (ok (eq :passed (verify-result-status
                       (parse-verify-result (%result provider "load-after-fix")
                                            (%result provider "run-tests-green")))))))
  (testing (format nil "[~A] E7 clean verification needs kill < load < test" label)
    (let ((steps '(("load-ok" "load-system") ("run-tests-red" "run-tests")
                   ("edit-fix" "lisp-edit-form") ("load-after-fix" "load-system")
                   ("run-tests-green" "run-tests"))))
      (ng (clean-verified-p (apply #'%ledger provider steps)))
      (ok (clean-verified-p
           (apply #'%ledger provider
                  (append steps '(("kill-worker" "pool-kill-worker")
                                  ("clean-load" "load-system")
                                  ("clean-run-tests" "run-tests"))))))))
  (testing (format nil "[~A] E8 a package prefix is not a mention of the symbol" label)
    (let ((red (%result provider "run-tests-red")))
      (ok (default-symbol-resolved-p (%target "SRC") red))
      (ng (default-symbol-resolved-p (%target "ADD") red))))
  (testing (format nil "[~A] E9 the clean gate passes only on positive evidence" label)
    (ok (verdict-pass-p (%clean-verdict provider '("pool-kill-worker" "kill-worker")
                                        '("load-system" "clean-load")
                                        '("run-tests" "clean-run-tests"))))
    (ng (verdict-pass-p (%clean-verdict provider '("pool-kill-worker" "kill-worker")
                                        '("load-system" "load-ok")
                                        '("run-tests" "run-tests-main-system"))))
    (let ((verdict (%clean-verdict provider '("pool-kill-worker" "kill-worker")
                                   '("load-system" "load-reader-error")
                                   '("run-tests" "run-tests-reader-error"))))
      (ng (verdict-pass-p verdict))
      (ok (search "load-system" (verdict-reason verdict)))))
  (testing (format nil "[~A] E10 dead-end errors still get their hints" label)
    (ok (action-error-hint (%error-message provider "patch-old-text-miss")))
    (ok (action-error-hint (%error-message provider "edit-form-not-found"))))
  (testing (format nil "[~A] E11 action-space rules and schemas fit tools/list" label)
    (let* ((tools (coerce (gethash "tools" (%result provider "tools-list")) 'list))
           (names (mapcar (lambda (d) (gethash "name" d)) tools)))
      (dolist (mode '(:file-only :generic-mcp :runtime-native))
        (dolist (rule (set-difference (condition-rules mode) +opt-in-group-rules+
                                      :test #'equal))
          (ok (if (char= #\* (char rule (1- (length rule))))
                  (some (lambda (n) (uiop:string-prefix-p (subseq rule 0 (1- (length rule))) n))
                        names)
                  (member rule names :test #'equal))
              (format nil "~(~A~) rule ~A matches a tool" mode rule))))
      (let ((schema (render-tool-schemas
                     (remove-if-not (lambda (d) (equal (gethash "name" d) "lisp-edit-form"))
                                    tools))))
        (ok (and schema (search "file_path*" schema) (search "form_name*" schema))))))
  (testing (format nil "[~A] E12 no unreviewed tool enters :runtime-native" label)
    (let* ((names (mapcar (lambda (d) (gethash "name" d))
                          (coerce (gethash "tools" (%result provider "tools-list")) 'list)))
           (allowed (allowed-tools (make-action-space :runtime-native :available-tools names)))
           (unreviewed (set-difference allowed +reviewed-runtime-native-tools+ :test #'equal)))
      (ok (null unreviewed) (format nil "unreviewed tools admitted: ~{~A~^, ~}" unreviewed))))
  (testing (format nil "[~A] E13 a disabled cl-spec group is refused with a readable error" label)
    (ok (stringp (%error-message provider "spec-tools-disabled"))))
  (testing (format nil "[~A] E14 the agent's view advertises no harness-owned or noise key"
                   label)
    ;; cl-mcp 3.3 added agent_id (routes a call to another REPL worker) to
    ;; every schema, plus guard/guard_token, patches, allow_unparseable_overwrite
    ;; and dependency_warnings; a weak model fills what it is shown (July:
    ;; readtable; November: agent_id on 39% of guided calls).
    (let* ((tools (coerce (gethash "tools" (%result provider "tools-list")) 'list))
           (names (mapcar (lambda (d) (gethash "name" d)) tools))
           (allowed (allowed-tools (make-action-space :runtime-native :available-tools names)))
           (view (render-tool-schemas
                  (remove-if-not (lambda (d) (member (gethash "name" d) allowed :test #'equal))
                                 tools))))
      (dolist (key '("agent_id" "guard_token" "allow_unparseable_overwrite"
                     "dependency_warnings" "readtable"))
        (ng (search key view) (format nil "~A is not rendered" key)))))
  (testing (format nil "[~A] E15 a restore is a structural edit: no whole-file overwrite, ~
delete undoes an insert" label)
    ;; the template's restores were whole-file fs-write-files that cl-mcp
    ;; refused in every run until 2026-11-29; UNDO-EDIT-ARGUMENTS relies on
    ;; replace and delete instead
    (ok (or (stringp (%error-message provider "overwrite-lisp-refused"))
            (result-error-p (%interaction provider "overwrite-lisp-refused" "fs-write-file")))
        "fs-write-file over an existing .lisp file is refused (a JSON-RPC error up to 3.3)")
    (ng (result-error-p (%interaction provider "insert-form" "lisp-edit-form")))
    (ng (result-error-p (%interaction provider "delete-form" "lisp-edit-form"))))
  (testing (format nil "[~A] E16 a model's false reaches cl-mcp as false" label)
    ;; PARSE-JSON reads JSON false, null and [] alike as NIL and yason writes
    ;; NIL as null, which cl-mcp refuses for a boolean since af1e611 (2026-11):
    ;; the environment rewrites each argument by the type tools/list declares
    ;; (2026-11-29 Phase 2 pilot: a quarter of legacy's calls were refused).
    (let* ((tools (coerce (gethash "tools" (%result provider "tools-list")) 'list))
           (read-file (find "lisp-read-file" tools
                            :key (lambda (d) (gethash "name" d)) :test #'equal))
           (types (cl-harness/src/agent/environment::%descriptor-property-types read-file))
           (wire (cl-harness/src/agent/environment::%normalize-wire-arguments
                  (cl-harness/src/agent/json:parse-json
                   "{\"path\":\"src/add.lisp\",\"collapsed\":false}")
                  types)))
      (ok (equal "boolean" (and types (gethash "collapsed" types)))
          "lisp-read-file declares collapsed a boolean")
      (ok (eq 'yason:false (gethash "collapsed" wire)) "the model's false goes out as false"))
    (when (%response provider "read-collapsed-false") ; captured for this label
      (ng (%error-message provider "read-collapsed-false"))
      (ng (result-error-p (%interaction provider "read-collapsed-false" "lisp-read-file"))
          "cl-mcp reads a file with collapsed false"))))

;;; --- spec suite ---------------------------------------------------------------------

(defun %item (result index)
  (nth index (gethash "results" result)))

(defun %printed-values (counterexample)
  (mapcar (lambda (binding) (gethash "printed" (gethash "value" binding))) counterexample))

(defun check-spec (provider label)
  "The cl-spec tool fields the spec oracle and spec ledger read (Phase 1.5),
for the spec suite of LABEL."
  (testing (format nil "[~A] S1 cl-spec not loaded is a status, not a verdict" label)
    (let ((r (%result provider "check-before-cl-spec")))
      (ok (equal "cl-spec-not-loaded" (gethash "status" r)))
      (ng (gethash "verified" r))))
  (testing (format nil "[~A] S2 a failing contract carries a shrunk counterexample" label)
    (let* ((r (%result provider "check-function-red"))
           (item (%item r 0)))
      (ok (equal "completed" (gethash "status" r)))
      (ng (gethash "verified" r))
      (ok (equal "failed" (gethash "status" item)))
      (ok (equal "contract" (gethash "kind" item)))
      (ok (equal "42" (gethash "seed" item)))
      (ok (stringp (gethash "definition_digest" item)))
      (ok (= 3 (length (%printed-values (gethash "shrunk_counterexample" item)))))
      (ok (equal "postcondition" (gethash "failure_reason" (gethash "contract" item))))))
  (testing (format nil "[~A] S3 a pass is verified and still names its gaps" label)
    (let ((r (%result provider "check-property-holds")))
      (ok (gethash "verified" r))
      (ok (member "input-coverage-unmeasured" (gethash "verification_gaps" r) :test #'equal))))
  (testing (format nil "[~A] S4 batch items carry name, seed, digest and replay" label)
    (let ((r (%result provider "batch-red")))
      (ng (gethash "verified" r))
      (ok (= 3 (gethash "selected" (gethash "counts" r))))
      (dolist (item (gethash "results" r))
        (ok (and (gethash "name" item) (gethash "kind" item) (gethash "status" item)
                 (gethash "seed" item) (gethash "definition_digest" item)))
        (let ((replay (gethash "replay" item)))
          (ok (and (hash-table-p replay)
                   (or (gethash "function" replay) (gethash "property" replay))
                   (gethash "seed" replay) (gethash "expect_definition_digest" replay)))))))
  (testing (format nil "[~A] S5 one concrete input is checked deterministically" label)
    (let ((red (%result provider "check-input-red"))
          (green (%result provider "check-input-green")))
      (ok (equal "failed" (gethash "status" red)))
      (ok (equal "passed" (gethash "status" green)))))
  (testing (format nil "[~A] S6 an unknown name is not a verdict" label)
    (let ((r (%result provider "check-unknown-property")))
      (ng (gethash "verified" r))
      (ok (member (gethash "status" r) '("unresolved-symbol" "not-registered") :test #'equal))))
  (testing (format nil "[~A] S7 a moved definition is reported as unfaithful" label)
    (ok (equal "unfaithful"
               (gethash "reproduction_faithful" (%result provider "check-digest-mismatch")))))
  (testing (format nil "[~A] S8 the fixed function verifies, singly, in batch and clean" label)
    (ok (gethash "verified" (%result provider "check-function-green")))
    (ok (gethash "verified" (%result provider "batch-green")))
    (ok (gethash "verified" (%result provider "clean-batch"))))
  (testing (format nil "[~A] S9 with the group on, the agent may check contracts" label)
    (let* ((names (mapcar (lambda (d) (gethash "name" d))
                          (coerce (gethash "tools" (%result provider "tools-list")) 'list)))
           (allowed (allowed-tools (make-action-space :runtime-native :available-tools names))))
      (ok (member "spec-check-batch" allowed :test #'equal))
      (ok (member "spec-check-input" allowed :test #'equal))
      (ok (null (set-difference allowed +reviewed-runtime-native-tools+ :test #'equal))
          "every admitted tool is reviewed"))))
