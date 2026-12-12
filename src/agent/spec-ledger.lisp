;;;; src/agent/spec-ledger.lisp
;;;;
;;;; cl-spec contract state in the world model (cl-spec oracle design
;;;; 2026-11-29 §2.2): the latest result of every contract (function spec)
;;;; and property cl-mcp's spec tools have reported, with the seed, the
;;;; definition digest, the verification gaps, the shrunk counterexample and
;;;; the replay arguments. A refusal (cl-spec not loaded, an unknown name, the
;;;; tool group disabled) is a call error, never a verdict. Clean derivation
;;;; mirrors the verification ledger: kill < load < check, no repl-eval since
;;;; the kill, no successful patch since the load.

(defpackage #:cl-harness/src/agent/spec-ledger
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/projection
                #:projection
                #:apply-interaction
                #:interaction-tool
                #:interaction-result
                #:interaction-arguments
                #:interaction-error-message
                #:interaction-observation-seq
                #:interaction-succeeded-p
                #:+patch-tool-names+)
  (:export #:spec-ledger
           #:contract-results
           #:contract-name-equal
           #:find-contract-result
           #:active-counterexamples
           #:contracts-verified-p
           #:last-spec-call-error
           #:last-input-check
           #:contract-result
           #:contract-result-name
           #:contract-result-kind
           #:contract-result-status
           #:contract-result-seed
           #:contract-result-digest
           #:contract-result-verified
           #:contract-result-gaps
           #:contract-result-counterexample
           #:contract-result-failure-reason
           #:contract-result-replay
           #:contract-result-seq
           #:contract-result-clean-p
           #:input-check
           #:input-check-function
           #:input-check-arguments
           #:input-check-status
           #:input-check-outcome
           #:input-check-seq
           #:+spec-check-tool-names+))

(in-package #:cl-harness/src/agent/spec-ledger)

(alexandria:define-constant +spec-check-tool-names+
    '("spec-check" "spec-check-batch")
  :test #'equal
  :documentation "cl-mcp tools whose result carries per-contract verdicts.")

(defstruct (contract-result (:conc-name contract-result-))
  name kind status seed digest verified gaps counterexample failure-reason replay seq
  clean-p)

(defstruct (input-check (:conc-name input-check-))
  function arguments status outcome seq)

(defclass spec-ledger (projection)
  ((results :initform nil :accessor %results
            :documentation "Latest CONTRACT-RESULT per name, newest first.")
   (input-checks :initform nil :accessor %input-checks
                 :documentation "Latest INPUT-CHECK per function, newest first.")
   (last-call-error :initform nil :accessor last-spec-call-error
                    :documentation "Why the latest spec call produced no
verdict (refusal text), or NIL after a call that did.")
   (kill-seq :initform nil :accessor %kill-seq)
   (load-seq :initform nil :accessor %load-seq)
   (patch-seq :initform nil :accessor %patch-seq)
   (repl-seq :initform nil :accessor %repl-seq))
  (:documentation "Contract (cl-spec) verification state, rebuilt from the
event log like every other projection."))

(defun contract-results (ledger)
  "Latest result of every contract and property seen, newest first."
  (%results ledger))

(defun contract-name-equal (a b)
  "True when A and B name the same contract. Ignores case and the number of
colons that separates the package from the symbol: cl-mcp reports the canonical
HOME-PACKAGE::NAME, while a spec system's own callers write HOME-PACKAGE:NAME
(#27), and both must match."
  (and (stringp a) (stringp b)
       (string-equal (remove #\: a) (remove #\: b))))

(defun find-contract-result (ledger name)
  "Latest result for NAME (a qualified symbol name, case-insensitive and
colon-count-insensitive), or NIL."
  (find name (%results ledger) :key #'contract-result-name :test #'contract-name-equal))

(defun active-counterexamples (ledger)
  "Contracts and properties whose latest result is a failure or an error."
  (remove-if-not (lambda (result)
                   (member (contract-result-status result) '("failed" "error")
                           :test #'equal))
                 (%results ledger)))

(defun last-input-check (ledger function)
  "Latest single-input check of FUNCTION (case-insensitive), or NIL."
  (find function (%input-checks ledger) :key #'input-check-function :test #'string-equal))

(defun %clean-now-p (ledger)
  (let ((kill (%kill-seq ledger))
        (load (%load-seq ledger))
        (patch (%patch-seq ledger))
        (repl (%repl-seq ledger)))
    (and kill load (> load kill)
         (or (null repl) (< repl kill))
         (or (null patch) (< patch load))
         t)))

(defun contracts-verified-p (ledger names &key clean)
  "True when NAMES is non-empty and each name's latest result passed with
verification (cl-mcp's verified: at least one trial, no gap that voids it),
after the latest successful patch — and, when CLEAN, in a clean image."
  (and names
       (every (lambda (name)
                (let ((result (find-contract-result ledger name)))
                  (and result
                       (equal "passed" (contract-result-status result))
                       (contract-result-verified result)
                       (or (null (%patch-seq ledger))
                           (> (contract-result-seq result) (%patch-seq ledger)))
                       (or (not clean) (contract-result-clean-p result)))))
              names)
       t))

(defun %item-name (item)
  (or (let ((name (gethash "name" item))) (and (stringp name) name))
      (let ((property (gethash "property" item)))
        (and (hash-table-p property) (gethash "qualified" property)))))

(defun %counterexample (item)
  "Shrunk counterexample of ITEM as an alist (VARIABLE . PRINTED), falling
back to the original when no shrunk one was kept."
  (let ((bindings (or (gethash "shrunk_counterexample" item)
                      (gethash "counterexample" item))))
    (loop for binding in (and (listp bindings) bindings)
          when (hash-table-p binding)
            collect (cons (let ((variable (gethash "variable" binding)))
                            (if (hash-table-p variable)
                                (gethash "name" variable)
                                (princ-to-string variable)))
                          (let ((value (gethash "value" binding)))
                            (if (hash-table-p value)
                                (gethash "printed" value)
                                (princ-to-string value)))))))

(defun %failure-reason (item)
  (or (let ((contract (gethash "contract" item)))
        (and (hash-table-p contract) (gethash "failure_reason" contract)))
      (let ((reason (gethash "reason" item))) (and (stringp reason) reason))))

(defun %executed-trials (item)
  (let ((trials (gethash "trials" item)))
    (and (hash-table-p trials) (gethash "executed" trials))))

(defun %item-verified-p (item result single-p)
  "Per-item verification: a batch item says so itself; a single-selection
spec-check is covered by the call's own verified; otherwise a passed item
that ran at least one trial."
  (multiple-value-bind (value present-p) (gethash "verified" item)
    (cond (present-p (and value t))
          (single-p (and (gethash "verified" result) t))
          (t (and (equal "passed" (gethash "status" item))
                  (let ((executed (%executed-trials item)))
                    (and (integerp executed) (plusp executed))))))))

(defun %upsert (ledger record)
  (setf (%results ledger)
        (cons record (remove (contract-result-name record) (%results ledger)
                             :key #'contract-result-name :test #'string-equal))))

(defun %record-check (ledger interaction)
  (let* ((result (interaction-result interaction))
         (status (and (hash-table-p result) (gethash "status" result)))
         (items (and (hash-table-p result) (gethash "results" result)))
         (seq (interaction-observation-seq interaction)))
    (cond
      ((interaction-error-message interaction)
       (setf (last-spec-call-error ledger) (interaction-error-message interaction)))
      ((not (and (member status '("completed" "incomplete") :test #'equal) (consp items)))
       (setf (last-spec-call-error ledger)
             (format nil "~A: ~A" (or status "no status")
                     (or (and (hash-table-p result) (gethash "message" result))
                         "the call produced no verdict"))))
      (t
       (setf (last-spec-call-error ledger) nil)
       (let ((single-p (null (rest items)))
             (clean-p (%clean-now-p ledger)))
         (dolist (item items)
           (when (and (hash-table-p item) (%item-name item))
             (%upsert ledger
                      (make-contract-result
                       :name (%item-name item)
                       :kind (gethash "kind" item)
                       :status (gethash "status" item)
                       :seed (gethash "seed" item)
                       :digest (gethash "definition_digest" item)
                       :verified (%item-verified-p item result single-p)
                       :gaps (or (gethash "verification_gaps" item)
                                 (gethash "verification_gaps" result))
                       :counterexample (%counterexample item)
                       :failure-reason (%failure-reason item)
                       :replay (gethash "replay" item)
                       :seq seq
                       :clean-p clean-p)))))))))

(defun %first-printed-value (result)
  (let* ((outcome (gethash "outcome" result))
         (value (and (hash-table-p outcome) (gethash "value" outcome)))
         (values (and (hash-table-p value) (gethash "values" value)))
         (first (and (consp values) (first values))))
    (and (hash-table-p first) (gethash "printed" first))))

(defun %record-input-check (ledger interaction)
  (let ((result (interaction-result interaction)))
    (if (or (interaction-error-message interaction) (not (hash-table-p result)))
        (setf (last-spec-call-error ledger)
              (or (interaction-error-message interaction) "spec-check-input gave no result"))
        (let ((function (string-upcase (or (gethash "function" result) "")))
              (arguments (interaction-arguments interaction)))
          (setf (%input-checks ledger)
                (cons (make-input-check
                       :function function
                       :arguments (and (hash-table-p arguments)
                                       (gethash "arguments" arguments))
                       :status (gethash "status" result)
                       :outcome (%first-printed-value result)
                       :seq (interaction-observation-seq interaction))
                      (remove function (%input-checks ledger)
                              :key #'input-check-function :test #'string-equal)))))))

(defmethod apply-interaction ((ledger spec-ledger) interaction)
  (let ((tool (interaction-tool interaction))
        (seq (interaction-observation-seq interaction))
        (ok (interaction-succeeded-p interaction)))
    (cond
      ((string= tool "pool-kill-worker")
       (when ok (setf (%kill-seq ledger) seq)))
      ((string= tool "repl-eval")
       (setf (%repl-seq ledger) seq))
      ((member tool +patch-tool-names+ :test #'string=)
       (when ok (setf (%patch-seq ledger) seq)))
      ((string= tool "load-system")
       (when ok (setf (%load-seq ledger) seq)))
      ((member tool +spec-check-tool-names+ :test #'string=)
       (%record-check ledger interaction))
      ((string= tool "spec-check-input")
       (%record-input-check ledger interaction))
      ((uiop:string-prefix-p "spec-" tool)
       (when (interaction-error-message interaction)
         (setf (last-spec-call-error ledger) (interaction-error-message interaction))))))
  ledger)
