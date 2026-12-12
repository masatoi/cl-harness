;;;; src/agent/spec-oracle.lisp
;;;;
;;;; cl-spec contracts as an acceptance oracle (cl-spec oracle design
;;;; 2026-11-29 §2.1, §3). Runs THROUGH the L1 environment like the
;;;; verification oracle, so its load/check trail lands in the event log and
;;;; the spec ledger. A pass needs positive evidence only: the batch
;;;; completed and is verified (cl-mcp: at least one trial per item, every
;;;; item passed), every acceptance name was checked and verified, and every
;;;; definition digest still matches the mission's baseline — a contract
;;;; weakened during the mission fails the gate even when it passes.

(defpackage #:cl-harness/src/agent/spec-oracle
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict)
  (:import-from #:cl-harness/src/agent/environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/projection
                #:result-status-error-message)
  (:import-from #:cl-harness/src/agent/spec-ledger
                #:contract-name-equal)
  (:export #:spec-oracle
           #:oracle-spec-system
           #:oracle-contract-functions
           #:oracle-contract-properties
           #:oracle-baseline-digests
           #:capture-contract-baseline
           #:narrow-spec-oracle
           #:contract-acceptance))

(in-package #:cl-harness/src/agent/spec-oracle)

(defclass spec-oracle (oracle)
  ((spec-system :initarg :spec-system :reader oracle-spec-system
                :documentation "ASDF system that registers the contracts,
e.g. \"my-app/specs\".")
   (functions :initarg :functions :initform nil :reader oracle-contract-functions
              :documentation "Qualified names of the function specs that must verify.")
   (properties :initarg :properties :initform nil :reader oracle-contract-properties
               :documentation "Qualified names of the properties that must verify.")
   (seed :initarg :seed :initform "42" :reader %seed
         :documentation "Decimal seed string, fixed per mission and recorded.")
   (trials :initarg :trials :initform 100 :reader %trials
           :documentation "Trial budget per function spec.")
   (timeout :initarg :timeout :initform 120 :reader %timeout
            :documentation "Whole-batch deadline in seconds.")
   (mode :initarg :mode :initform :incremental :reader oracle-mode
         :documentation ":incremental, or :clean (pool-kill-worker first).")
   (backend-system :initarg :backend-system :initform "cl-spec/check-it"
                   :reader %backend-system)
   (baseline-digests :initarg :baseline-digests
                     :initform nil
                     :accessor oracle-baseline-digests
                     :documentation "Name → definition digest captured before the
mission (CAPTURE-CONTRACT-BASELINE), an EQUALP hash-table shared by a mission's
oracles; NIL when the oracle keeps no baseline (a grade on restored specs). With
a table, every requested name must have its digest there, unchanged: a capture
that failed, or missed a name, fails the gate (design
2026-11-29-cl-spec-oracle-design.md §3.2)."))
  (:documentation "Acceptance oracle over cl-spec function specs and
properties, through cl-mcp's spec tools."))

(defmethod initialize-instance :after ((oracle spec-oracle) &key)
  (unless (or (oracle-contract-functions oracle) (oracle-contract-properties oracle))
    (error "spec-oracle needs at least one function spec or property: a gate ~
with nothing to verify would pass without checking anything")))

(defmethod oracle-name ((oracle spec-oracle))
  (if (eq :clean (oracle-mode oracle)) :clean-contracts :contracts))

(defun %args (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %tool-failure (result)
  "Failure text of a tool RESULT (isError or status error), or NIL."
  (when (hash-table-p result)
    (or (result-status-error-message result)
        (multiple-value-bind (value present-p) (gethash "isError" result)
          (when (and present-p value)
            (let ((content (gethash "content" result)))
              (or (and (consp content) (hash-table-p (first content))
                       (gethash "text" (first content)))
                  "tool reported an error")))))))

(defun %requested (oracle)
  (append (oracle-contract-functions oracle) (oracle-contract-properties oracle)))

(defun %run-batch (oracle environment)
  "Load the backend and the spec system, then run the acceptance batch.
Returns (values RESULT NIL) or (values NIL FAILURE-REASON)."
  (handler-case
      (progn
        (dolist (system (list (%backend-system oracle) (oracle-spec-system oracle)))
          (let ((failure (%tool-failure (perform-action environment "load-system"
                                                        (%args "system" system)))))
            (when failure
              (return-from %run-batch
                (values nil (format nil "load-system ~A failed: ~A" system failure))))))
        (let ((arguments (%args "seed" (%seed oracle)
                                "trials" (%trials oracle)
                                "timeout_seconds" (%timeout oracle))))
          ;; An empty list would encode as JSON null, which cl-mcp refuses
          ;; ("properties must be an array"): omit the key instead.
          (when (oracle-contract-functions oracle)
            (setf (gethash "functions" arguments) (oracle-contract-functions oracle)))
          (when (oracle-contract-properties oracle)
            (setf (gethash "properties" arguments) (oracle-contract-properties oracle)))
          (values (perform-action environment "spec-check-batch" arguments) nil)))
    (error (condition)
      (values nil (format nil "spec-check-batch refused: ~A" condition)))))

(defun %item-name (item)
  (or (let ((name (gethash "name" item))) (and (stringp name) name))
      (let ((property (gethash "property" item)))
        (and (hash-table-p property) (gethash "qualified" property)))))

(defun %counterexample-text (item)
  (let ((bindings (or (gethash "shrunk_counterexample" item) (gethash "counterexample" item))))
    (format nil "~{~A~^ ~}"
            (loop for binding in (and (listp bindings) bindings)
                  when (hash-table-p binding)
                    collect (format nil "~A=~A"
                                    (gethash "name" (gethash "variable" binding))
                                    (gethash "printed" (gethash "value" binding)))))))

(defun %item-evidence (item)
  (alexandria:plist-hash-table
   (list "name" (%item-name item)
         "kind" (gethash "kind" item)
         "status" (gethash "status" item)
         "verified" (and (gethash "verified" item) t)
         "seed" (gethash "seed" item)
         "definition_digest" (gethash "definition_digest" item)
         "verification_gaps" (gethash "verification_gaps" item)
         "failure_reason" (let ((contract (gethash "contract" item)))
                            (and (hash-table-p contract) (gethash "failure_reason" contract)))
         "counterexample" (%counterexample-text item)
         "replay" (gethash "replay" item))
   :test #'equal))

(defun %judge (oracle result)
  "(values PASS-P REASON) for a spec-check-batch RESULT."
  (let* ((items (remove-if-not #'hash-table-p (gethash "results" result)))
         (by-name (lambda (name)
                    (find name items :key #'%item-name :test #'contract-name-equal)))
         (baseline (oracle-baseline-digests oracle)))
    (dolist (name (%requested oracle))
      (let ((item (funcall by-name name)))
        (unless item
          (return-from %judge (values nil (format nil "~A was not checked" name))))
        (unless (and (equal "passed" (gethash "status" item)) (gethash "verified" item))
          (return-from %judge
            (values nil (format nil "~A ~A~@[ (~A)~]~@[ on ~A~] (seed ~A)"
                                (%item-name item) (or (gethash "status" item) "unverified")
                                (let ((contract (gethash "contract" item)))
                                  (and (hash-table-p contract)
                                       (gethash "failure_reason" contract)))
                                (let ((text (%counterexample-text item)))
                                  (and (plusp (length text)) text))
                                (gethash "seed" item)))))
        (when baseline
          (multiple-value-bind (expected present-p) (gethash (%item-name item) baseline)
            (unless present-p
              (return-from %judge
                (values nil (format nil "~A has no baseline digest: the capture before the ~
mission recorded none, so a changed definition cannot be told"
                                    (%item-name item)))))
            (unless (equal expected (gethash "definition_digest" item))
              (return-from %judge
                (values nil (format nil "~A definition changed during the mission ~
(digest ~A, baseline ~A)"
                                    (%item-name item) (gethash "definition_digest" item)
                                    expected))))))))
    (cond
      ((not (equal "completed" (gethash "status" result)))
       (values nil (format nil "spec-check-batch status ~A~@[: ~A~]" (gethash "status" result)
                           (gethash "message" result))))
      ((not (gethash "verified" result))
       (values nil "spec-check-batch is not verified"))
      ((member (gethash "worker_reuse" result) '("unknown") :test #'equal)
       (values nil "a check timed out; the worker's state is unknown"))
      (t (values t nil)))))

(defmethod evaluate ((oracle spec-oracle) environment)
  (let ((seed (%seed oracle)))
    (when (eq :clean (oracle-mode oracle))
      (let ((failure (handler-case (%tool-failure (perform-action environment
                                                                  "pool-kill-worker" (%args)))
                       (error (condition) (princ-to-string condition)))))
        (when failure
          (return-from evaluate
            (make-verdict :oracle (oracle-name oracle) :pass-p nil
                          :reason (format nil "pool-kill-worker failed: ~A" failure))))))
    (multiple-value-bind (result failure) (%run-batch oracle environment)
      (if failure
          (make-verdict :oracle (oracle-name oracle) :pass-p nil :reason failure)
          (multiple-value-bind (pass-p reason) (%judge oracle result)
            (let ((items (remove-if-not #'hash-table-p (gethash "results" result))))
              (make-verdict
               :oracle (oracle-name oracle)
               :pass-p pass-p
               :reason (if pass-p
                           (format nil "contracts: ~D verified (seed ~A~:[~;, clean image~])"
                                   (length items) seed (eq :clean (oracle-mode oracle)))
                           (format nil "contracts: ~A" reason))
               :evidence (alexandria:plist-hash-table
                          (list "status" (gethash "status" result)
                                "verified" (and (gethash "verified" result) t)
                                "seed" seed
                                "items" (mapcar #'%item-evidence items))
                          :test #'equal))))))))

(defun %baseline-gaps (oracle result)
  "Each of ORACLE's requested names the batch RESULT gave no definition digest
for, as \"NAME: why\", matched to the items as %JUDGE matches them."
  (let ((items (and (hash-table-p result)
                    (remove-if-not #'hash-table-p (gethash "results" result)))))
    (loop for name in (%requested oracle)
          for item = (find name items :key #'%item-name :test #'contract-name-equal)
          unless (and item (stringp (gethash "definition_digest" item)))
            collect (format nil "~A: ~:[not in the batch's results~;its definition digest ~
is not complete~]" name item))))

(defun capture-contract-baseline (oracle environment)
  "Run ORACLE's batch through ENVIRONMENT (no kill) and record every item's
definition digest as the mission baseline in ORACLE-BASELINE-DIGESTS. Call it
once before the mission starts; the events it records also put the starting
counterexamples in front of the agent. Returns the batch result, or NIL, with a
failure reason as the second value: the batch's own, or the requested names it
recorded no digest for. ORACLE keeps a baseline from then on, even when the
capture failed: a name it did not record fails the gate, so a mission must not
start on a capture that names a failure (PR #14 re-review)."
  (let ((digests (or (oracle-baseline-digests oracle)
                     (setf (oracle-baseline-digests oracle)
                           (make-hash-table :test #'equalp)))))
    (multiple-value-bind (result failure) (%run-batch oracle environment)
      (when result
        (dolist (item (gethash "results" result))
          (when (and (hash-table-p item) (%item-name item)
                     (stringp (gethash "definition_digest" item)))
            (setf (gethash (%item-name item) digests)
                  (gethash "definition_digest" item)))))
      (values result
              (or failure
                  (let ((gaps (%baseline-gaps oracle result)))
                    (and gaps (format nil "no definition digest for ~{~A~^; ~}" gaps))))))))

(defun narrow-spec-oracle (oracle &key functions properties (mode (oracle-mode oracle)))
  "A spec oracle that checks only FUNCTIONS and PROPERTIES (qualified names)
with ORACLE's spec system, backend, seed, trial budget and timeout, sharing
its mission baseline digests (a definition changed during the mission still
fails the narrower check)."
  (make-instance 'spec-oracle
                 :spec-system (oracle-spec-system oracle)
                 :functions functions
                 :properties properties
                 :seed (%seed oracle)
                 :trials (%trials oracle)
                 :timeout (%timeout oracle)
                 :mode mode
                 :backend-system (%backend-system oracle)
                 :baseline-digests (oracle-baseline-digests oracle)))

(defun contract-acceptance (&key spec-system functions properties (seed "42") (trials 100)
                                 (timeout 120))
  "An ACCEPTANCE-ORACLES-FN for a policy: MODE (:incremental / :clean) →
a one-element list holding a SPEC-ORACLE in that mode. The oracles of both
modes share one baseline-digest table, so the baseline captured before the
mission is what the final clean gate checks."
  (let ((digests (make-hash-table :test #'equalp))
        (cache (make-hash-table :test #'eq)))
    (lambda (mode)
      (list (or (gethash mode cache)
                (setf (gethash mode cache)
                      (make-instance 'spec-oracle :spec-system spec-system
                                                  :functions functions
                                                  :properties properties
                                                  :seed seed :trials trials
                                                  :timeout timeout :mode mode
                                                  :baseline-digests digests)))))))
