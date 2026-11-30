;;;; src/agent/all-of-oracle.lisp
;;;;
;;;; Conjunction of oracles (cl-spec oracle design 2026-11-29 §2.4): a dial's
;;;; gate becomes "tests green AND every acceptance contract verified" without
;;;; any policy learning what a contract is. Children run in order and the
;;;; first failure stops the run (a red suite does not spend a contract run).
;;;; The conjunction keeps its FIRST child's name, so a clean gate stays
;;;; :clean-verification for the event log, the I3 audit and every reader of
;;;; oracle results; the children's own verdicts travel in the evidence.

(defpackage #:cl-harness/src/agent/all-of-oracle
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict
                #:verdict-pass-p
                #:verdict-reason
                #:verdict-oracle
                #:verdict-evidence)
  (:export #:all-of-oracle
           #:oracle-children
           #:with-acceptance))

(in-package #:cl-harness/src/agent/all-of-oracle)

(defclass all-of-oracle (oracle)
  ((children :initarg :children :initform nil :reader oracle-children
             :documentation "Oracles that must all pass, in evaluation order."))
  (:documentation "Passes only when every child passes; evaluates children in
order and stops at the first failure."))

(defmethod initialize-instance :after ((oracle all-of-oracle) &key)
  (unless (oracle-children oracle)
    (error "all-of-oracle needs at least one child: an empty conjunction ~
would pass without checking anything")))

(defmethod oracle-name ((oracle all-of-oracle))
  (oracle-name (first (oracle-children oracle))))

(defun %child-evidence (verdict)
  (let ((table (alexandria:plist-hash-table
                (list "oracle" (string-downcase (symbol-name (verdict-oracle verdict)))
                      "pass" (and (verdict-pass-p verdict) t)
                      "reason" (or (verdict-reason verdict) ""))
                :test #'equal)))
    (when (verdict-evidence verdict)
      (setf (gethash "evidence" table) (verdict-evidence verdict)))
    table))

(defmethod evaluate ((oracle all-of-oracle) subject)
  (let ((verdicts '()))
    (dolist (child (oracle-children oracle))
      (let ((verdict (evaluate child subject)))
        (push verdict verdicts)
        (unless (verdict-pass-p verdict)
          (return))))
    (setf verdicts (nreverse verdicts))
    (let ((failed (find-if-not #'verdict-pass-p verdicts)))
      (make-verdict
       :oracle (oracle-name oracle)
       :pass-p (and (null failed)
                    (= (length verdicts) (length (oracle-children oracle))))
       :reason (if failed
                   (format nil "~(~A~): ~A" (verdict-oracle failed) (verdict-reason failed))
                   (format nil "~{~A~^; ~}" (mapcar #'verdict-reason verdicts)))
       :evidence (alexandria:plist-hash-table
                  (list "children" (mapcar #'%child-evidence verdicts))
                  :test #'equal)))))

(defun with-acceptance (oracle acceptance-oracles-fn mode)
  "ORACLE alone, or an ALL-OF-ORACLE of ORACLE followed by the oracles
ACCEPTANCE-ORACLES-FN returns for MODE (:incremental or :clean). This is how
a policy's gates take on a mission's acceptance contracts: the policy builds
its verification oracles as before and wraps each with this."
  (let ((extra (and acceptance-oracles-fn (funcall acceptance-oracles-fn mode))))
    (if extra
        (make-instance 'all-of-oracle :children (cons oracle extra))
        oracle)))
