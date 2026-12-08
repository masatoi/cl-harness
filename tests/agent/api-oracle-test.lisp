(defpackage #:cl-harness/tests/agent/api-oracle-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/api-oracle
                #:api-snapshot-code
                #:parse-api-snapshot
                #:api-changes
                #:api-oracle
                #:capture-api-baseline
                #:api-acceptance)
  (:import-from #:cl-harness/src/agent/environment
                #:environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:verdict-pass-p
                #:verdict-reason))

(in-package #:cl-harness/tests/agent/api-oracle-test)

(defparameter +api-package+ "CLH-API-FIXTURE")

(defun %define-fixture (&key (keyword "LIMIT") (class-p t) (required "ITEM"))
  "A package with an exported function, macro, generic function, variable and
class; KEYWORD is the function's &key, REQUIRED its required parameter's name."
  (let ((package (or (find-package +api-package+)
                     (make-package +api-package+ :use '(#:cl)))))
    (flet ((sym (name) (intern name package)))
      (export (mapcar #'sym '("LOOKUP" "WITH-CACHE" "SIZE-OF" "*CAPACITY*" "CACHE")) package)
      (setf (fdefinition (sym "LOOKUP"))
            (compile nil `(lambda (,(sym required) &key ((,(intern keyword :keyword) limit) 10))
                            (list ,(sym required) limit))))
      (setf (macro-function (sym "WITH-CACHE"))
            (compile nil '(lambda (form environment)
                           (declare (ignore environment))
                           `(progn ,@(cddr form)))))
      (ensure-generic-function (sym "SIZE-OF") :lambda-list '(thing))
      (proclaim `(special ,(sym "*CAPACITY*")))
      (setf (symbol-value (sym "*CAPACITY*")) 64)
      (if class-p
          (sb-mop:ensure-class (sym "CACHE"))
          (setf (find-class (sym "CACHE")) nil))
      package)))

(defun %snapshot ()
  "The API snapshot of the fixture package, run in this image as repl-eval
would run it in a worker."
  (let ((output (make-string-output-stream)))
    (let ((*standard-output* output)
          (*package* (find-package "CL-USER")))
      (with-input-from-string (in (api-snapshot-code (list +api-package+ "CLH-NO-SUCH-PACKAGE")))
        (load in)))
    (parse-api-snapshot (get-output-stream-string output))))

(defmacro with-api-fixture (() &body body)
  `(unwind-protect (progn ,@body)
     (let ((package (find-package +api-package+)))
       (when package
         (let ((class (find-symbol "CACHE" package)))
           (when class (setf (find-class class) nil)))
         (delete-package package)))))

(deftest the-snapshot-lists-what-each-external-symbol-names
  (with-api-fixture ()
    (%define-fixture)
    (let* ((snapshot (%snapshot))
           (symbols (gethash +api-package+ snapshot)))
      (ok (equal '("function (1 required, 0 optional, keys :limit)")
                 (gethash "LOOKUP" symbols)))
      (ok (equal "macro" (subseq (first (gethash "WITH-CACHE" symbols)) 0 5)))
      (ok (equal '("generic-function (1 required, 0 optional)") (gethash "SIZE-OF" symbols)))
      (ok (equal '("variable") (gethash "*CAPACITY*" symbols)))
      (ok (equal '("class") (gethash "CACHE" symbols)))
      ;; a package the image does not have is reported, not skipped
      (multiple-value-bind (value present-p) (gethash "CLH-NO-SUCH-PACKAGE" snapshot)
        (ok (and present-p (null value)))))))

(deftest a-package-name-is-found-in-lower-case-too
  ;; a spec writes the package as its defpackage does: "my-app" for MY-APP
  (with-api-fixture ()
    (%define-fixture)
    (let ((output (make-string-output-stream)))
      (let ((*standard-output* output)
            (*package* (find-package "CL-USER")))
        (with-input-from-string (in (api-snapshot-code (list (string-downcase +api-package+))))
          (load in)))
      (let ((snapshot (parse-api-snapshot (get-output-stream-string output))))
        (ok (gethash "LOOKUP" (gethash (string-downcase +api-package+) snapshot)))))))

(deftest api-changes-are-what-a-caller-would-see-broken
  (with-api-fixture ()
    (%define-fixture)
    (let ((before (%snapshot)))
      ;; a renamed required parameter is not a change
      (%define-fixture :required "ENTRY")
      (ok (null (api-changes before (%snapshot))))
      ;; a different keyword, a class gone, a symbol no longer exported are
      (%define-fixture :keyword "MAX" :class-p nil)
      (unexport (find-symbol "*CAPACITY*" +api-package+) +api-package+)
      (let ((changes (api-changes before (%snapshot))))
        (ok (= 3 (length changes)))
        (ok (find-if (lambda (change) (search "LOOKUP was function (1 required, 0 optional, keys :limit) — now function (1 required, 0 optional, keys :max)" change)) changes))
        (ok (find-if (lambda (change) (search "CACHE was class — now nothing" change)) changes))
        (ok (find-if (lambda (change) (search "*CAPACITY* is no longer exported" change)) changes)))
      ;; additions are not changes
      (%define-fixture)
      (export (intern "*CAPACITY*" +api-package+) +api-package+)
      (export (intern "NEW-THING" +api-package+) +api-package+)
      (ok (null (api-changes before (%snapshot)))))))

(defclass canned-environment (environment)
  ((stdout :initarg :stdout :accessor canned-stdout))
  (:documentation "Answers every repl-eval with STDOUT."))

(defmethod perform-action ((environment canned-environment) tool-name arguments)
  (declare (ignore tool-name arguments))
  (alexandria:plist-hash-table (list "stdout" (canned-stdout environment)) :test #'equal))

(defparameter +baseline-stdout+
  "{\"api\":1,\"packages\":[{\"name\":\"APP\",\"found\":true,\"symbols\":[{\"name\":\"RUN\",\"names\":[{\"kind\":\"function\",\"signature\":\"1 required, 0 optional\"}]}]}]}")

(deftest the-oracle-compares-the-final-image-with-the-baseline
  (let ((oracle (make-instance 'api-oracle :packages '("APP")))
        (environment (make-instance 'canned-environment :stdout +baseline-stdout+)))
    (ok (not (verdict-pass-p (evaluate oracle environment))) "no baseline, no pass")
    (ok (capture-api-baseline oracle environment))
    (ok (verdict-pass-p (evaluate oracle environment)))
    (setf (canned-stdout environment)
          "{\"api\":1,\"packages\":[{\"name\":\"APP\",\"found\":true,\"symbols\":[]}]}")
    (let ((verdict (evaluate oracle environment)))
      (ok (not (verdict-pass-p verdict)))
      (ok (search "APP:RUN is no longer exported" (verdict-reason verdict))))
    (setf (canned-stdout environment) "no report")
    (ok (search "printed no report" (verdict-reason (evaluate oracle environment))))))

(deftest a-package-the-baseline-did-not-find-fails-the-gate
  ;; keep_api names APP, but the capture before the mission did not find it
  ;; (its system failed to load): the gate cannot tell what a caller used, so
  ;; it must not report the API unchanged (PR #14 review, finding 4).
  (let ((oracle (make-instance 'api-oracle :packages '("APP")))
        (environment (make-instance
                      'canned-environment
                      :stdout "{\"api\":1,\"packages\":[{\"name\":\"APP\",\"found\":false}]}")))
    (ok (search "APP" (nth-value 1 (capture-api-baseline oracle environment)))
        "the capture says so, so a mission can stop before it starts (PR #14 re-review)")
    (setf (canned-stdout environment) +baseline-stdout+)
    (ng (nth-value 1 (capture-api-baseline (make-instance 'api-oracle :packages '("APP"))
                                           environment))
        "a capture that found every package has nothing to say")
    (let ((verdict (evaluate oracle environment)))
      (ng (verdict-pass-p verdict))
      (ok (search "APP" (verdict-reason verdict)))
      (ng (search "unchanged" (verdict-reason verdict))))))

(deftest the-api-oracle-joins-only-the-final-gate
  (multiple-value-bind (acceptance oracle) (api-acceptance '("APP"))
    (ok (typep oracle 'api-oracle))
    (ok (null (funcall acceptance :incremental)))
    (ok (equal (list oracle) (funcall acceptance :clean)))))
