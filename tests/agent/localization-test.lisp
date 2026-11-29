(defpackage #:cl-harness/tests/agent/localization-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/localization
                #:+spectrum-probe-marker+
                #:spectrum-probe-code
                #:spectrum-probe-arguments
                #:spectrum-probe-p
                #:parse-spectrum-output
                #:failure-mentions
                #:localization-ledger
                #:ledger-spectrum
                #:ledger-probe-error
                #:ledger-probe-seq)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-interaction
                #:interaction))

(in-package #:cl-harness/tests/agent/localization-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %read-all (code)
  "The forms CODE reads as, in a scratch package."
  (let ((*package* (make-package (format nil "CLH-LOCALIZATION-READ-~D" (random 1000000))
                                 :use '(#:cl)))
        (*read-eval* nil))
    (unwind-protect
         (with-input-from-string (in code)
           (loop for form = (read in nil in)
                 until (eq form in)
                 collect form))
      (delete-package *package*))))

(deftest spectrum-probe-code-fills-every-placeholder
  (let ((code (spectrum-probe-code :root "/tmp/project/" :failing-tests '("A-TEST" "B-TEST")
                                   :mentions '("FOO-READER") :time-limit 7 :top 3)))
    (ok (eql 0 (search +spectrum-probe-marker+ code)))
    (ok (search "\"/tmp/project/\"" code))
    (ok (search "(\"A-TEST\" \"B-TEST\")" code))
    (ok (search "(\"FOO-READER\")" code))
    (ok (not (search "@" code)))
    (ok (= 1 (length (%read-all code))))))

(deftest spectrum-probe-arguments-give-the-probe-its-time
  (let ((arguments (spectrum-probe-arguments :root "/tmp/project/" :failing-tests '("A")
                                             :time-limit 30)))
    (ok (equal "CL-USER" (gethash "package" arguments)))
    (ok (= 150 (gethash "timeout_seconds" arguments)))
    (ok (search +spectrum-probe-marker+ (gethash "code" arguments)))))

(deftest failure-mentions-names-what-a-reason-says-is-missing
  ;; pr25: the fix is the defclass whose slot has :reader, not :accessor
  (ok (equal '("CALL-ARGUMENTS-SPEC-LAYOUT")
             (failure-mentions
              '("UNDEFINED-FUNCTION: The function (COMMON-LISP:SETF CL-SPEC/SRC/CALL-SCHEMA:CALL-ARGUMENTS-SPEC-LAYOUT) is undefined."
                "Expect (= 1 (FOO::BAR)) to be true."))))
  (ok (equal '("WIDTH")
             (failure-mentions '("The slot APP::WIDTH is unbound in the object."))))
  (ok (null (failure-mentions '(nil "Expect (EQ :A (APP::B)) to be true.")))))

(deftest parse-spectrum-output-reads-the-report-line
  (let ((report (parse-spectrum-output
                 (format nil "noise~%{\"spectrum\":1,\"failing\":1,\"suspects\":[{\"name\":\"APP::F\",\"line\":3}]}~%"))))
    (ok (hash-table-p report))
    (ok (= 1 (gethash "failing" report)))
    (ok (equal "APP::F" (gethash "name" (first (gethash "suspects" report))))))
  (ok (null (parse-spectrum-output "no report here")))
  (ok (null (parse-spectrum-output nil))))

(defun %probe-interaction (stdout &key (code +spectrum-probe-marker+) error-context (seq 7))
  (make-instance 'interaction
                 :tool "repl-eval"
                 :arguments (%hash "code" code)
                 :result (apply #'%hash "stdout" stdout
                                (and error-context (list "error_context" error-context)))
                 :action-seq (1- seq)
                 :observation-seq seq))

(deftest spectrum-probe-p-knows-the-probe-by-its-marker
  (ok (spectrum-probe-p (%probe-interaction "")))
  (ok (not (spectrum-probe-p (%probe-interaction "" :code "(list 1)")))))

(deftest the-ledger-keeps-the-probe-report
  (let ((ledger (make-instance 'localization-ledger)))
    (apply-interaction ledger (%probe-interaction
                               "{\"spectrum\":1,\"failing\":2,\"suspects\":[]}"))
    (ok (= 2 (gethash "failing" (ledger-spectrum ledger))))
    (ok (= 7 (ledger-probe-seq ledger)))
    (ok (null (ledger-probe-error ledger)))
    ;; the agent's own repl-eval is not the probe
    (apply-interaction ledger (%probe-interaction "{\"spectrum\":1,\"failing\":9}"
                                                  :code "(+ 1 2)" :seq 9))
    (ok (= 2 (gethash "failing" (ledger-spectrum ledger))))
    (ok (= 7 (ledger-probe-seq ledger)))))

(deftest a-probe-without-a-report-says-why
  (let ((ledger (make-instance 'localization-ledger)))
    (apply-interaction ledger (%probe-interaction
                               "" :error-context (%hash "message" "The function X is undefined.")))
    (ok (null (ledger-spectrum ledger)))
    (ok (equal "The function X is undefined." (ledger-probe-error ledger)))
    (apply-interaction ledger (%probe-interaction
                               "{\"spectrum\":1,\"error\":\"no rove tests are loaded\"}"))
    (ok (equal "no rove tests are loaded" (ledger-probe-error ledger)))))

(defparameter +fixture-source+
  ;; non-ASCII text before BUGGY-DOUBLE: SBCL's definition offsets count bytes;
  ;; the export of MISSING-READER: a package form, not where a fix goes
  "(defpackage #:clh-spectrum-fixture (:use #:cl) (:export #:missing-reader))
(in-package #:clh-spectrum-fixture)

(defun helper (x)
  \"Identity — a docstring with non-ASCII text.\"
  (* x 1))

(defun buggy-double (x)
  (helper (+ x x 1)))

(defun triple (x)
  (helper (* 3 x)))

(defun uses-missing (x)
  (missing-reader x))
")

(defparameter +fixture-tests+
  "(defpackage #:clh-spectrum-fixture/tests (:use #:cl #:rove))
(in-package #:clh-spectrum-fixture/tests)

(deftest double-doubles
  (ok (= 4 (clh-spectrum-fixture::buggy-double 2))))

(deftest triple-triples
  (ok (= 6 (clh-spectrum-fixture::triple 2))))

(deftest helper-is-identity
  (ok (= 5 (clh-spectrum-fixture::helper 5))))
")

(defun %compile-and-load (path text)
  (with-open-file (out path :direction :output :if-exists :supersede)
    (write-string text out))
  (let ((*error-output* (make-broadcast-stream))
        (*standard-output* (make-broadcast-stream)))
    ;; its own unit, so the fixture's warnings are reported (to nowhere) here
    ;; and not at the end of the enclosing test run
    (with-compilation-unit (:override t)
      (load (compile-file path)))))

(defun %run-probe (root &rest keys)
  "Run the spectrum probe for ROOT and KEYS in this image, the way repl-eval
runs it in a worker (its source loaded in CL-USER); its report."
  (let ((output (make-string-output-stream)))
    (let ((*standard-output* output)
          (*package* (find-package "CL-USER")))
      (with-input-from-string (in (apply #'spectrum-probe-code :root root keys))
        (load in)))
    (parse-spectrum-output (get-output-stream-string output))))

(defmacro with-spectrum-fixture ((root) &body body)
  "Compile and load a two-file project under a fresh directory ROOT, run BODY,
then delete its packages, rove suites and files."
  `(let ((,root (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "clh-spectrum-~D/" (random 1000000))
                                  (uiop:temporary-directory)))))
     (unwind-protect
          (progn
            (ensure-directories-exist (merge-pathnames "src/" ,root))
            (ensure-directories-exist (merge-pathnames "tests/" ,root))
            (%compile-and-load (merge-pathnames "src/calc.lisp" ,root) +fixture-source+)
            (%compile-and-load (merge-pathnames "tests/calc-test.lisp" ,root) +fixture-tests+)
            ,@body)
       (dolist (name '("CLH-SPECTRUM-FIXTURE/TESTS" "CLH-SPECTRUM-FIXTURE"))
         (let ((package (find-package name)))
           (when package
             (remhash package rove/core/suite/package::*package-suites*)
             (delete-package package))))
       (uiop:delete-directory-tree ,root :validate t :if-does-not-exist :ignore))))

(deftest the-spectrum-probe-ranks-what-only-the-failing-test-runs
  (with-spectrum-fixture (root)
    (let* ((report (%run-probe (namestring (truename root))
                               :failing-tests '("DOUBLE-DOUBLES") :mentions '("MISSING-READER")
                               :time-limit 30))
           (names (mapcar (lambda (suspect) (gethash "name" suspect))
                          (gethash "suspects" report)))
           (best (first (gethash "suspects" report)))
           (mention (first (gethash "mentions" report))))
      (ok (null (gethash "error" report)))
      (ok (= 1 (gethash "failing" report)))
      (ok (= 2 (gethash "passing" report)))
      ;; BUGGY-DOUBLE only the failing test runs; HELPER every test runs;
      ;; TRIPLE the failing test does not run at all
      (ok (equal '("CLH-SPECTRUM-FIXTURE::BUGGY-DOUBLE" "CLH-SPECTRUM-FIXTURE::HELPER") names))
      (ok (equal "src/calc.lisp" (gethash "file" best)))
      (ok (= 8 (gethash "line" best)))
      (ok (equal "(defun buggy-double (x)" (gethash "head" best)))
      (ok (equal '(1 0) (list (gethash "ef" best) (gethash "ep" best))))
      ;; the form that names a missing function; the export list is skipped
      (ok (equal "MISSING-READER" (gethash "name" mention)))
      (ok (equal '("(defun uses-missing (x)")
                 (mapcar (lambda (form) (gethash "head" form)) (gethash "forms" mention))))
      ;; the wrappers are gone
      (ok (not (sb-int:encapsulated-p (find-symbol "BUGGY-DOUBLE" "CLH-SPECTRUM-FIXTURE")
                                      'cl-user::cl-harness-spectrum))))))

(deftest the-spectrum-probe-says-when-a-failing-test-is-not-loaded
  (with-spectrum-fixture (root)
    (let ((report (%run-probe (namestring (truename root)) :failing-tests '("NO-SUCH-TEST"))))
      (ok (equal "none of the failing tests is a loaded rove test" (gethash "error" report)))
      (ok (equal '("NO-SUCH-TEST") (gethash "unresolved" report))))))
