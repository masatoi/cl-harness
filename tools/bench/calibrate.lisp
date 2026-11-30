;;;; tools/bench/calibrate.lisp — calibrate fixtures before they count.
;;;;
;;;; cl-mcp design 2026-10-23 §5: before a task is registered, its reference
;;;; must pass every grader, its starting state must fail what it should
;;;; fail, and unrelated checks must pass. For every fixture given, in a
;;;; fresh pinned cl-mcp (cl-spec tool group on), this evaluates the test
;;;; suite (verification oracle) and, when task.json declares "contracts",
;;;; the contracts (spec oracle) — once on the starting state and once with
;;;; the fixture's reference/ files copied over it — and prints one line per
;;;; fixture. Exit 0 only when every fixture behaves as its family says:
;;;;   expect "red-red"   (F-A) start: tests red,   contracts red
;;;;   expect "green-red" (F-B) start: tests green, contracts red
;;;;   reference: tests green, contracts verified
;;;;
;;;; env: CLH_CALIBRATE_FIXTURES (space-separated benchmark dirs), CLH_CL_MCP_DIR,
;;;;      CLH_CL_SPEC_DIR.   Run: ros run --load tools/bench/calibrate.lisp

;;;; Mined PR tasks (tools/tasks/mine_pr.py; task.json "acceptance-tests")
;;;; run without the cl-spec tool group: the acceptance tests (a scoped
;;;; run-tests) and the whole suite, on the start and twice on the reference.
;;;; Classes (only usable counts; CLH_CALIBRATE_OUT, when set, gets one JSON
;;;; line per task):
;;;;   usable            start: the suite runs and fails only acceptance
;;;;                     tests; reference: all green, the same both times
;;;;   reference-red     the reference does not pass
;;;;   nondeterministic  the two reference runs differ
;;;;   start-green       the acceptance tests pass without the fix
;;;;   load-red          the start does not load or run (the fix adds what
;;;;                     the tests need to compile); kept apart
;;;;   collateral        the start fails tests outside the acceptance set

(require :asdf)
(asdf:load-system :cl-harness)

(defpackage #:clh-calibrate
  (:use #:cl))

(in-package #:clh-calibrate)

(setf sb-ext:*invoke-debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&calibrate: fatal: ~A~%" condition)
        (uiop:quit 3)))

(defun env (name &optional default)
  (or (uiop:getenvp name) default (uiop:die 2 "calibrate: ~A is required" name)))

(defun command ()
  (cl-harness-agent:pinned-stdio-command
   (list (env "CLH_CL_MCP_DIR") (env "CLH_CL_SPEC_DIR"))))

(defun copy-tree* (from to)
  "Replace directory TO with a copy of directory FROM (parents created)."
  (uiop:delete-directory-tree to :validate t :if-does-not-exist :ignore)
  (ensure-directories-exist (uiop:pathname-parent-directory-pathname to))
  (uiop:run-program (list "cp" "-a" (uiop:native-namestring from)
                          (string-right-trim "/" (uiop:native-namestring to)))))

(defun %no-verdict-text (result)
  "Why a run-tests RESULT carries no verdict: its error message or first
content text, shortened."
  (let ((text (or (and (hash-table-p result)
                       (or (cl-harness/src/agent/projection:result-status-error-message result)
                           (let ((content (gethash "content" result)))
                             (and (consp content) (hash-table-p (first content))
                                  (gethash "text" (first content))))))
                  "no detail")))
    (format nil "no verdict: ~A" (subseq text 0 (min 300 (length text))))))

(defun run-tests* (environment test-system &optional names)
  "Plist (:pass P :verdict V :passed N :failed M :reason R :seconds S) of
run-tests on TEST-SYSTEM, scoped to NAMES when given. A pass needs verdict
pass, failed 0 and a test per name."
  (let ((arguments (alexandria:plist-hash-table
                    (list "system" test-system "timeout_seconds" 1500) :test #'equal))
        (start (get-internal-real-time)))
    (when names
      (setf (gethash "tests" arguments) names))
    (flet ((seconds ()
             (round (- (get-internal-real-time) start) internal-time-units-per-second)))
      (handler-case
          (let* ((result (cl-harness-agent:perform-action environment "run-tests" arguments))
                 (verdict (gethash "verdict" result))
                 (passed (gethash "passed" result))
                 (failed (gethash "failed" result)))
            (list :pass (and (equal verdict "pass") (eql failed 0) (integerp passed)
                             (>= passed (max 1 (length names))))
                  :verdict verdict :passed passed :failed failed
                  :reason (if verdict
                              (format nil "verdict ~A, passed ~A, failed ~A" verdict passed failed)
                              (%no-verdict-text result))
                  :seconds (seconds)))
        (error (e)
          (list :pass nil :reason (princ-to-string e) :seconds (seconds)))))))

(defun evaluate-state (task sandbox)
  "Plist (:tests RUN [:acceptance RUN] [:contracts (:pass P :reason R)]) for
SANDBOX in a fresh cl-mcp, each RUN as RUN-TESTS* returns it."
  (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring sandbox) 1)
  (let* ((contracts (gethash "contracts" task))
         (accept (gethash "acceptance-tests" task))
         (test-system (gethash "test-system" task))
         (environment (cl-harness-agent:make-cl-mcp-environment
                       :command (command) :request-timeout 1800
                       ;; a task whose project IS cl-spec must not have the
                       ;; server's cl-spec adapter in the way
                       :tool-groups (and contracts '("cl-spec")))))
    (unwind-protect
         (append
          (when accept
            (list :acceptance (run-tests* environment test-system accept)))
          (list :tests (run-tests* environment test-system))
          (when contracts
            (let ((spec (cl-harness-agent:evaluate
                         (make-instance 'cl-harness-agent:spec-oracle
                                        :spec-system (gethash "spec-system" contracts)
                                        :functions (gethash "functions" contracts)
                                        :properties (gethash "properties" contracts)
                                        :seed (gethash "seed" contracts "42")
                                        :trials (gethash "trials" contracts 100))
                         environment)))
              (list :contracts (list :pass (cl-harness-agent:verdict-pass-p spec)
                                     :reason (cl-harness-agent:verdict-reason spec))))))
      (cl-harness-agent:environment-close environment))))

(defun %outcome (state)
  "What must repeat between two evaluations: verdict and counts of each run."
  (loop for key in '(:acceptance :tests)
        for run = (getf state key)
        collect (list (getf run :verdict) (getf run :passed) (getf run :failed))))

(defun %total (run)
  (and (integerp (getf run :passed)) (integerp (getf run :failed))
       (+ (getf run :passed) (getf run :failed))))

(defun classify-pr (start reference repeat)
  "The class of a mined PR task from its START and two REFERENCE evaluations."
  (let ((start-accept (getf start :acceptance))
        (start-tests (getf start :tests)))
    (cond ((not (and (getf (getf reference :acceptance) :pass)
                     (getf (getf reference :tests) :pass)))
           :reference-red)
          ((not (equal (%outcome reference) (%outcome repeat)))
           :nondeterministic)
          ((getf start-accept :pass) :start-green)
          ((not (equal "fail" (getf start-tests :verdict))) :load-red)
          ((not (and (eql (getf start-tests :failed) (getf start-accept :failed))
                     (eql (%total start-tests) (%total (getf reference :tests)))))
           :collateral)
          (t :usable))))

(defun classify-contract-fixture (family start reference)
  "USABLE when a contract fixture's START matches FAMILY and its REFERENCE
passes both graders, else MISMATCH."
  (if (and (eq (and (getf (getf start :tests) :pass) t) (eq family :green-red))
           (not (getf (getf start :contracts) :pass))
           (getf (getf reference :tests) :pass)
           (getf (getf reference :contracts) :pass))
      :usable
      :mismatch))

(defun %json-state (state)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key run) on state by #'cddr
          do (setf (gethash (string-downcase (symbol-name key)) table)
                   (alexandria:plist-hash-table
                    (list "pass" (and (getf run :pass) t) "verdict" (getf run :verdict)
                          "passed" (getf run :passed) "failed" (getf run :failed)
                          "reason" (getf run :reason) "seconds" (getf run :seconds))
                    :test #'equal)))
    table))

(defun write-record (task family class seconds start reference repeat)
  "Append one JSON line for TASK to CLH_CALIBRATE_OUT, when that is set."
  (let ((path (uiop:getenvp "CLH_CALIBRATE_OUT")))
    (when path
      (with-open-file (out path :direction :output :if-exists :append
                                :if-does-not-exist :create)
        (yason:encode (alexandria:plist-hash-table
                       (list "id" (gethash "id" task)
                             "family" (string-downcase (symbol-name family))
                             "class" (string-downcase (symbol-name class))
                             "seconds" seconds
                             "start" (%json-state start)
                             "reference" (%json-state reference)
                             "reference_again" (and repeat (%json-state repeat)))
                       :test #'equal)
                      out)
        (terpri out)))))

(defun calibrate (dir)
  "Calibrate the task at DIR (see the file header), print one block, record
it, and return true when the task is usable."
  (let* ((dir (uiop:ensure-directory-pathname dir))
         (task (cl-harness/src/agent/json:parse-json
                (uiop:read-file-string (merge-pathnames "task.json" dir))))
         (family (cond ((gethash "acceptance-tests" task) :pr)
                       ((search "F-B" (gethash "description" task "")) :green-red)
                       (t :red-red)))
         (work (uiop:ensure-directory-pathname
                (format nil "~Aclh-calibrate-~A/" (uiop:native-namestring
                                                   (uiop:temporary-directory))
                        (gethash "id" task))))
         (sandbox (merge-pathnames "sandbox/" work))
         (began (get-universal-time)))
    (copy-tree* (merge-pathnames "fixture/" dir) sandbox)
    (let ((start (evaluate-state task sandbox)))
      (let ((reference (merge-pathnames "reference/" dir)))
        (when (uiop:directory-exists-p reference)
          (uiop:run-program (list "cp" "-a" (concatenate 'string
                                                         (uiop:native-namestring reference) ".")
                                  (uiop:native-namestring sandbox)))))
      (let* ((end (evaluate-state task sandbox))
             (repeat (and (eq family :pr) (evaluate-state task sandbox)))
             (class (if (eq family :pr)
                        (classify-pr start end repeat)
                        (classify-contract-fixture family start end)))
             (ok (eq class :usable)))
        (format t "~&~:[FAIL~;ok  ~] ~A [~(~A~)] ~(~A~)~%" ok (gethash "id" task) family class)
        (loop for (label state) in (list (list "start" start) (list "reference" end)
                                         (list "reference again" repeat))
              when state
                do (loop for key in '(:acceptance :tests :contracts)
                         for run = (getf state key)
                         when run
                           do (format t "  ~A: ~(~A~) ~:[red~;green~] (~A)~%"
                                      label key (getf run :pass) (getf run :reason))))
        (finish-output)
        (write-record task family class (- (get-universal-time) began) start end repeat)
        (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)
        ok))))

(let ((results (mapcar #'calibrate
                       (uiop:split-string (env "CLH_CALIBRATE_FIXTURES") :separator " "))))
  (uiop:quit (if (every #'identity results) 0 1)))
