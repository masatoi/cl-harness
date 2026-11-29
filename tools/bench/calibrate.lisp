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

(defun evaluate-state (task sandbox)
  "(values TESTS-PASS-P TESTS-REASON CONTRACTS-PASS-P CONTRACTS-REASON) in a
fresh cl-mcp rooted at SANDBOX."
  (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring sandbox) 1)
  (let ((environment (cl-harness-agent:make-cl-mcp-environment
                      :command (command) :tool-groups '("cl-spec")
                      :request-timeout 600)))
    (unwind-protect
         (let* ((tests (cl-harness-agent:evaluate
                        (make-instance 'cl-harness-agent:verification-oracle
                                       :system (gethash "system" task)
                                       :test-system (gethash "test-system" task)
                                       :mode :incremental :clear-fasls t)
                        environment))
                (contracts (gethash "contracts" task))
                (spec (and contracts
                           (cl-harness-agent:evaluate
                            (make-instance 'cl-harness-agent:spec-oracle
                                           :spec-system (gethash "spec-system" contracts)
                                           :functions (gethash "functions" contracts)
                                           :properties (gethash "properties" contracts)
                                           :seed (gethash "seed" contracts "42")
                                           :trials (gethash "trials" contracts 100))
                            environment))))
           (values (cl-harness-agent:verdict-pass-p tests) (cl-harness-agent:verdict-reason tests)
                   (and spec (cl-harness-agent:verdict-pass-p spec))
                   (and spec (cl-harness-agent:verdict-reason spec))))
      (cl-harness-agent:environment-close environment))))

(defun calibrate (dir)
  (let* ((dir (uiop:ensure-directory-pathname dir))
         (task (cl-harness/src/agent/json:parse-json
                (uiop:read-file-string (merge-pathnames "task.json" dir))))
         (family (if (search "F-B" (gethash "description" task "")) :green-red :red-red))
         (work (uiop:ensure-directory-pathname
                (format nil "~Aclh-calibrate-~A/" (uiop:native-namestring
                                                   (uiop:temporary-directory))
                        (gethash "id" task))))
         (sandbox (merge-pathnames "sandbox/" work)))
    (copy-tree* (merge-pathnames "fixture/" dir) sandbox)
    (multiple-value-bind (t0 t0r c0 c0r) (evaluate-state task sandbox)
      (let ((reference (merge-pathnames "reference/" dir)))
        (when (uiop:directory-exists-p reference)
          (uiop:run-program (list "cp" "-a" (concatenate 'string
                                                         (uiop:native-namestring reference) ".")
                                  (uiop:native-namestring sandbox)))))
      (multiple-value-bind (t1 t1r c1 c1r) (evaluate-state task sandbox)
        (let ((ok (and (eq (and t0 t) (eq family :green-red))
                       (not c0)
                       t1 c1)))
          (format t "~&~:[FAIL~;ok  ~] ~A [~(~A~)]~%  start: tests ~:[red~;green~] (~A)~%  ~
start: contracts ~:[red~;green~] (~A)~%  reference: tests ~:[red~;green~] (~A)~%  ~
reference: contracts ~:[red~;green~] (~A)~%"
                  ok (gethash "id" task) family t0 t0r c0 c0r t1 t1r c1 c1r)
          (finish-output)
          (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)
          ok)))))

(let ((results (mapcar #'calibrate
                       (uiop:split-string (env "CLH_CALIBRATE_FIXTURES") :separator " "))))
  (uiop:quit (if (every #'identity results) 0 1)))
