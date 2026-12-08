;;;; src/agent/api-oracle.lisp
;;;;
;;;; The public API a mission must keep (Phase 4 design §2, keep_api): a
;;;; snapshot of the named packages' external symbols before the mission, the
;;;; same snapshot in the final gate's clean image, and the difference as the
;;;; verdict.

(defpackage #:cl-harness/src/agent/api-oracle
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict)
  (:import-from #:cl-harness/src/agent/environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:export #:+api-snapshot-marker+
           #:api-snapshot-code
           #:parse-api-snapshot
           #:api-changes
           #:api-oracle
           #:oracle-api-packages
           #:oracle-api-baseline
           #:capture-api-baseline
           #:api-acceptance))

(in-package #:cl-harness/src/agent/api-oracle)

(alexandria:define-constant +api-snapshot-marker+ ";; cl-harness: api snapshot v1"
  :test #'string=
  :documentation "The first line of the snapshot's code.")

(defun api-snapshot-code (packages)
  "The source the API snapshot sends to repl-eval for PACKAGES (package names),
from its marker line on."
  (let* ((template (uiop:read-file-string
                    (asdf:system-relative-pathname "cl-harness" "src/agent/probes/api.lisp")))
         (code (subseq template (search +api-snapshot-marker+ template)))
         (slot "(\"@PACKAGES@\")")
         (start (search slot code)))
    (assert start () "the API snapshot template lacks ~A" slot)
    (concatenate 'string (subseq code 0 start)
                 (format nil "(~{~S~^ ~})" packages)
                 (subseq code (+ start (length slot))))))

(defun parse-api-snapshot (text)
  "The snapshot in TEXT (the probe's standard output) as an EQUAL hash-table:
package name → NIL when the package was not found, else symbol name → list of
\"kind\" or \"kind signature\" strings. NIL when TEXT holds no report."
  (when (stringp text)
    (let ((line (find-if (lambda (line) (eql 0 (search "{\"api\":" line)))
                         (reverse (uiop:split-string text :separator '(#\Newline))))))
      (when line
        (let ((report (handler-case (parse-json line) (error () nil)))
              (snapshot (make-hash-table :test #'equal)))
          (when (hash-table-p report)
            (dolist (package (gethash "packages" report) snapshot)
              (setf (gethash (gethash "name" package) snapshot)
                    (and (gethash "found" package)
                         (let ((symbols (make-hash-table :test #'equal)))
                           (dolist (symbol (gethash "symbols" package) symbols)
                             (setf (gethash (gethash "name" symbol) symbols)
                                   (mapcar (lambda (entry)
                                             (format nil "~A~@[ (~A)~]" (gethash "kind" entry)
                                                     (gethash "signature" entry)))
                                           (gethash "names" symbol))))))))))))))

(defun %sorted-keys (table)
  (sort (loop for key being the hash-keys of table collect key) #'string<))

(defun api-changes (baseline current)
  "What a caller of BASELINE's packages would see broken in CURRENT (both
PARSE-API-SNAPSHOT tables), one line each: a package or an external symbol gone,
or a symbol that names something else or takes other arguments. Additions are
not changes."
  (let ((changes '()))
    (dolist (package (%sorted-keys baseline) (nreverse changes))
      (let ((before (gethash package baseline))
            (after (gethash package current)))
        (cond ((null before))
              ((null after)
               (push (format nil "package ~A is gone" package) changes))
              (t
               (dolist (name (%sorted-keys before))
                 (multiple-value-bind (now present-p) (gethash name after)
                   (let ((was (gethash name before)))
                     (cond ((not present-p)
                            (push (format nil "~A:~A is no longer exported" package name)
                                  changes))
                           ((not (equal was now))
                            (push (format nil "~A:~A was ~{~A~^; ~} — now ~:[nothing~;~:*~{~A~^; ~}~]"
                                          package name was now)
                                  changes))))))))))))

(defclass api-oracle (oracle)
  ((packages :initarg :packages :reader oracle-api-packages
             :documentation "Names of the packages whose external API must survive.")
   (baseline :initarg :baseline :initform nil :accessor oracle-api-baseline
             :documentation "The snapshot taken before the mission
(CAPTURE-API-BASELINE), or NIL."))
  (:documentation "Passes when the packages' external API is what it was before
the mission: nothing a caller used is gone or changed."))

(defmethod oracle-name ((oracle api-oracle))
  :api)

(defun %take-snapshot (oracle environment)
  "(values SNAPSHOT FAILURE) from running the probe through ENVIRONMENT."
  (handler-case
      (let* ((arguments (alexandria:plist-hash-table
                         (list "code" (api-snapshot-code (oracle-api-packages oracle))
                               "package" "CL-USER")
                         :test #'equal))
             (result (perform-action environment "repl-eval" arguments))
             (snapshot (and (hash-table-p result) (parse-api-snapshot (gethash "stdout" result)))))
        (if snapshot
            (values snapshot nil)
            (values nil "the API snapshot printed no report")))
    (error (condition)
      (values nil (princ-to-string condition)))))

(defun %unknown-packages (oracle snapshot)
  "ORACLE's packages that SNAPSHOT did not find: a package with no API there has
none to compare, so its changes cannot be told."
  (remove-if (lambda (package) (gethash package snapshot)) (oracle-api-packages oracle)))

(defmethod evaluate ((oracle api-oracle) environment)
  (let* ((baseline (oracle-api-baseline oracle))
         ;; the gate must not pass on a package the capture did not find
         (unknown (and baseline (%unknown-packages oracle baseline))))
    (cond
      ((null baseline)
       (make-verdict :oracle :api :pass-p nil
                     :reason "no API baseline was taken before the mission"))
      (unknown
       (make-verdict :oracle :api :pass-p nil
                     :reason (format nil "no API baseline for ~{~A~^, ~}: not found before ~
the mission" unknown)))
      (t
       (multiple-value-bind (current failure) (%take-snapshot oracle environment)
         (if failure
             (make-verdict :oracle :api :pass-p nil :reason failure)
             (let ((changes (api-changes baseline current)))
               (make-verdict :oracle :api :pass-p (null changes)
                             :reason (if changes
                                         (format nil "public API changed: ~{~A~^; ~}" changes)
                                         (format nil "public API of ~{~A~^, ~} unchanged"
                                                 (oracle-api-packages oracle)))
                             :evidence (alexandria:plist-hash-table
                                        (list "changes" changes) :test #'equal)))))))))

(defun capture-api-baseline (oracle environment)
  "Take the snapshot ORACLE compares against, through ENVIRONMENT, before the
mission starts (the system loaded). Returns the snapshot, or NIL, with a failure
as the second value: the probe's, or the packages of ORACLE the snapshot did not
find. The gate fails on such a package, so a mission must not start on a
capture that names a failure (PR #14 re-review)."
  (multiple-value-bind (snapshot failure) (%take-snapshot oracle environment)
    (when snapshot
      (setf (oracle-api-baseline oracle) snapshot))
    (values snapshot
            (or failure
                (let ((unknown (%unknown-packages oracle snapshot)))
                  (and unknown (format nil "no API baseline for ~{~A~^, ~}: not found before ~
the mission" unknown)))))))

(defun api-acceptance (packages)
  "An ACCEPTANCE-ORACLES-FN for a policy: the API oracle for PACKAGES in the
final (:clean) gate, nothing in the incremental one — an image mid-mission
holds stale definitions. Its second value is the oracle, for
CAPTURE-API-BASELINE."
  (let ((oracle (make-instance 'api-oracle :packages packages)))
    (values (lambda (mode) (and (eq mode :clean) (list oracle)))
            oracle)))
