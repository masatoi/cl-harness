(defpackage #:cl-harness-next/tests/mission-run-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:parse-mission-spec
                #:mission-spec-error)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-transport
                #:transport-send-request
                #:transport-close
                #:make-mcp-client)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:*default-stdio-command*)
  (:import-from #:cl-harness/src/agent/sandbox
                #:make-sandbox)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment)
  (:import-from #:cl-harness/src/agent/model
                #:make-openai-provider
                #:openai-compatible-provider
                #:provider-base-url
                #:provider-api-key)
  (:import-from #:cl-harness/src/agent/anthropic
                #:anthropic-provider
                #:make-anthropic-provider)
  (:import-from #:cl-harness-next/src/mission-run
                #:run-mission-spec
                #:prepare-mission-worktree
                #:commit-mission-worktree
                #:mission-acceptance-fn
                #:provider-from-environment
                #:check-mission-budget
                #:run-mission-plan
                #:%mission-policy
                #:%mission-protected-paths
                #:%handoff-note
                #:resolve-mission-isolation
                #:%mission-stdio-command)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:parse-mission-plan)
  (:import-from #:cl-harness-next/src/mission-batch
                #:run-missions)
  (:import-from #:cl-harness/src/agent/authoring-policy
                #:authoring-policy
                #:policy-mode
                #:policy-fix-policy
                #:policy-test-file)
  (:import-from #:cl-harness-next/src/llm-policies
                #:guided-policy)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:acceptance-tests-oracle
                #:oracle-acceptance-tests))

(in-package #:cl-harness-next/tests/mission-run-test)

(defun %git (directory &rest arguments)
  (uiop:run-program (list* "git" "-C" (uiop:native-namestring directory) arguments)
                    :output '(:string :stripped t) :error-output :string))

(defmacro with-project ((project state) &body body)
  "A fresh git repository PROJECT with one committed file, and a fresh STATE
directory for missions; both removed afterwards."
  `(let* ((base (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "clh-mission-~D/" (random 1000000))
                                  (uiop:temporary-directory))))
          (,project (merge-pathnames "project/" base))
          (,state (merge-pathnames "state/" base)))
     (declare (ignorable ,state))
     (unwind-protect
          (progn
            (ensure-directories-exist (merge-pathnames "src/" ,project))
            (with-open-file (out (merge-pathnames "src/a.lisp" ,project) :direction :output)
              (write-line "(defun a () 1)" out))
            (%git ,project "init" "-q")
            (%git ,project "config" "user.email" "test@example.com")
            (%git ,project "config" "user.name" "Test")
            (%git ,project "add" "-A")
            (%git ,project "commit" "-q" "-m" "start")
            ,@body)
       (ignore-errors (%git ,project "worktree" "prune"))
       (uiop:delete-directory-tree base :validate t :if-does-not-exist :ignore))))

(defun %spec (project &rest more)
  (parse-mission-spec
   (parse-json (format nil "{\"id\": \"fix-a\", \"goal\": \"Make A return 2.\\nMore.\", ~
                            \"project\": \"~A\", \"system\": \"s\", \"test_system\": \"s/tests\"~{, ~A~}}"
                       (uiop:native-namestring project) more))))

(deftest a-mission-gets-its-own-worktree-and-branch
  (with-project (project state)
    (multiple-value-bind (worktree mission-dir branch)
        (prepare-mission-worktree (%spec project) :state-root state :stamp "20261130-000000")
      (ok (equal "cl-harness/fix-a-20261130-000000" branch))
      (ok (uiop:subpathp worktree mission-dir))
      (ok (probe-file (merge-pathnames "src/a.lisp" worktree)))
      (ok (search branch (%git project "branch" "--list" "cl-harness/*")))
      ;; a change in the worktree is committed on the branch only
      (with-open-file (out (merge-pathnames "src/a.lisp" worktree) :direction :output
                                                                   :if-exists :supersede)
        (write-line "(defun a () 2)" out))
      (let ((commit (commit-mission-worktree worktree "cl-harness: fix-a [done]")))
        (ok (stringp commit))
        (ok (equal "cl-harness: fix-a [done]" (%git project "log" "-1" "--format=%s" branch)))
        (ok (equal "start" (%git project "log" "-1" "--format=%s")) "the project's HEAD is untouched")
        (ok (equal "(defun a () 1)" (string-trim '(#\Newline) (uiop:read-file-string
                                                             (merge-pathnames "src/a.lisp" project))))))
      ;; nothing changed, nothing committed
      (ok (null (commit-mission-worktree worktree "again"))))))

(deftest a-project-that-is-not-a-git-repository-is-refused
  (let ((directory (uiop:ensure-directory-pathname
                    (merge-pathnames (format nil "clh-not-git-~D/" (random 1000000))
                                     (uiop:temporary-directory)))))
    (ensure-directories-exist directory)
    (unwind-protect
         (ok (handler-case (progn (prepare-mission-worktree (%spec directory)) nil)
               (error (condition) (search "not a git repository" (princ-to-string condition)))))
      (uiop:delete-directory-tree directory :validate t :if-does-not-exist :ignore))))

(deftest the-harnesss-git-does-not-trust-the-worktrees-dot-git
  (with-project (project state)
    (multiple-value-bind (worktree mission-dir branch git-dir)
        (prepare-mission-worktree (%spec project) :state-root state :stamp "20261130-000002")
      (declare (ignore mission-dir))
      (ok (search "/.git/worktrees/" git-dir))
      (with-open-file (out (merge-pathnames "src/a.lisp" worktree) :direction :output
                                                                   :if-exists :supersede)
        (write-line "(defun a () 2)" out))
      ;; code in the sandbox points the worktree's .git somewhere else
      (with-open-file (out (merge-pathnames ".git" worktree) :direction :output
                                                             :if-exists :supersede)
        (write-line "gitdir: /nonexistent/elsewhere" out))
      (ok (stringp (commit-mission-worktree worktree "cl-harness: fix-a [done]" :git-dir git-dir)))
      (ok (equal "cl-harness: fix-a [done]" (%git project "log" "-1" "--format=%s" branch))))))

(deftest a-mission-commit-runs-no-hook
  (with-project (project state)
    (let ((marker (merge-pathnames "hook-ran" state))
          (hook (merge-pathnames ".git/hooks/pre-commit" project)))
      (ensure-directories-exist marker)
      (with-open-file (out hook :direction :output :if-exists :supersede)
        (format out "#!/bin/sh~%touch '~A'~%" (uiop:native-namestring marker)))
      (uiop:run-program (list "chmod" "+x" (uiop:native-namestring hook)))
      (multiple-value-bind (worktree mission-dir branch git-dir)
          (prepare-mission-worktree (%spec project) :state-root state :stamp "20261130-000003")
        (declare (ignore mission-dir branch))
        (with-open-file (out (merge-pathnames "src/a.lisp" worktree) :direction :output
                                                                     :if-exists :supersede)
          (write-line "(defun a () 2)" out))
        (ok (stringp (commit-mission-worktree worktree "m" :git-dir git-dir)))
        (ok (not (probe-file marker))
            "a project's hook would run the mission's code on the host")))))

(defun %marker-script (path marker)
  "Write an executable shell script at PATH that touches MARKER; PATH."
  (ensure-directories-exist path)
  (with-open-file (out path :direction :output :if-exists :supersede)
    (format out "#!/bin/sh~%touch '~A'~%" (uiop:native-namestring marker)))
  (uiop:run-program (list "chmod" "+x" (uiop:native-namestring path)))
  path)

(deftest the-harnesss-git-runs-no-hook-the-mission-wrote
  ;; Only the commit had its hooks off (PR #14 review, finding 1). Under a
  ;; relative core.hooksPath (husky's .githooks), git status and git add ran
  ;; the hooks the mission's code wrote in the worktree, on the host.
  (with-project (project state)
    (let ((marker (merge-pathnames "hook-ran" state)))
      (ensure-directories-exist marker)
      (%git project "config" "core.hooksPath" ".githooks")
      (multiple-value-bind (worktree mission-dir branch git-dir)
          (prepare-mission-worktree (%spec project) :state-root state :stamp "20261130-000004")
        (declare (ignore mission-dir branch))
        (dolist (hook '("post-index-change" "reference-transaction" "pre-commit" "post-commit"))
          (%marker-script (merge-pathnames (format nil ".githooks/~A" hook) worktree) marker))
        (with-open-file (out (merge-pathnames "src/a.lisp" worktree) :direction :output
                                                                     :if-exists :supersede)
          (write-line "(defun a () 2)" out))
        (ok (stringp (commit-mission-worktree worktree "m" :git-dir git-dir)))
        (ok (not (probe-file marker)) "no hook the mission wrote runs on the host")))))

(deftest the-harnesss-git-runs-nothing-a-nested-repositorys-config-names
  ;; A repository the mission's code makes inside the worktree has a config
  ;; that code wrote (PR #14 review, finding 1): once committed as a gitlink,
  ;; git status ran git status inside it, which ran its core.fsmonitor.
  (with-project (project state)
    (let ((marker (merge-pathnames "monitor-ran" state)))
      (ensure-directories-exist marker)
      (multiple-value-bind (worktree mission-dir branch git-dir)
          (prepare-mission-worktree (%spec project) :state-root state :stamp "20261130-000005")
        (declare (ignore mission-dir branch))
        (let ((sub (merge-pathnames "sub/" worktree)))
          (ensure-directories-exist sub)
          (with-open-file (out (merge-pathnames "f" sub) :direction :output)
            (write-line "1" out))
          (%git sub "init" "-q")
          (%git sub "add" "f")
          (%git sub "-c" "user.name=x" "-c" "user.email=x@example.com" "commit" "-q" "-m" "s")
          (%git sub "config" "core.fsmonitor"
                (uiop:native-namestring
                 (%marker-script (merge-pathnames "monitor.sh" state) marker)))
          (ok (stringp (commit-mission-worktree worktree "first" :git-dir git-dir)))
          (with-open-file (out (merge-pathnames "f" sub) :direction :output :if-exists :supersede)
            (write-line "2" out))
          (with-open-file (out (merge-pathnames "src/a.lisp" worktree) :direction :output
                                                                       :if-exists :supersede)
            (write-line "(defun a () 3)" out))
          (commit-mission-worktree worktree "second" :git-dir git-dir)
          (ok (not (probe-file marker))
              "no command a nested repository's config names runs on the host"))))))

(defun %image-info ()
  (let ((labels (make-hash-table :test #'equal))
        (info (make-hash-table :test #'equal)))
    (setf (gethash "cl-harness.cl-mcp" labels) "ffb8a96"
          (gethash "id" info) "sha256:abc"
          (gethash "labels" info) labels)
    info))

(defun %image-there (sandbox)
  (declare (ignore sandbox))
  (values (%image-info) nil))

(defun %image-missing (sandbox)
  (declare (ignore sandbox))
  (values nil "docker image clh:test is not available: No such image"))

(defun %operator (value)
  "A getenv whose CL_HARNESS_ISOLATION is VALUE."
  (lambda (name) (and (equal name "CL_HARNESS_ISOLATION") value)))

(deftest isolation-resolves-to-the-sandbox-when-it-is-there
  (with-project (project state)
    (let ((sandbox (make-sandbox :image "clh:test")))
      (multiple-value-bind (chosen record)
          (resolve-mission-isolation (%spec project) :sandbox sandbox :check #'%image-there
                                                     :getenv (%operator nil))
        (ok (eq sandbox chosen))
        (ok (equal "isolation" (gethash "kind" record)))
        (ok (equal "docker" (gethash "mode" record)))
        (ok (equal "preferred" (gethash "requested" record)))
        (ok (equal "sha256:abc" (gethash "image_id" record)))
        (ok (equal "ffb8a96" (gethash "cl_mcp" record))))
      (multiple-value-bind (chosen record)
          (resolve-mission-isolation (%spec project) :sandbox sandbox :check #'%image-missing
                                                     :getenv (%operator nil))
        (ok (null chosen) "preferred falls back to the host")
        (ok (equal "none" (gethash "mode" record)))
        (ok (search "not available" (gethash "reason" record))))
      (multiple-value-bind (chosen record)
          (resolve-mission-isolation (%spec project "\"isolation\": \"none\"")
                                     :sandbox sandbox
                                     :check (lambda (sandbox)
                                              (declare (ignore sandbox))
                                              (error "none must not look for docker"))
                                     :getenv (%operator nil))
        (ok (null chosen))
        (ok (equal "none" (gethash "requested" record)))
        (ok (equal "none" (gethash "mode" record)))))))

(deftest a-required-isolation-that-is-not-there-stops-the-mission
  (with-project (project state)
    (let ((sandbox (make-sandbox :image "clh:test")))
      (ok (handler-case
              (progn (resolve-mission-isolation (%spec project "\"isolation\": \"required\"")
                                                :sandbox sandbox :check #'%image-missing
                                                :getenv (%operator nil))
                     nil)
            (mission-spec-error (condition) (search "not available" (princ-to-string condition)))))
      (testing "the operator's CL_HARNESS_ISOLATION only makes it stricter"
        (ok (handler-case
                (progn (resolve-mission-isolation (%spec project) :sandbox sandbox
                                                                  :check #'%image-missing
                                                                  :getenv (%operator "required"))
                       nil)
              (mission-spec-error () t)))
        (ok (handler-case
                (progn (resolve-mission-isolation (%spec project "\"isolation\": \"required\"")
                                                  :sandbox sandbox :check #'%image-missing
                                                  :getenv (%operator "none"))
                       nil)
              (mission-spec-error () t))))
      (ok (handler-case
              (progn (resolve-mission-isolation (%spec project) :sandbox sandbox
                                                                :check #'%image-there
                                                                :getenv (%operator "always"))
                     nil)
            (error (condition) (search "CL_HARNESS_ISOLATION" (princ-to-string condition)))))
      (testing "run-mission-spec stops before it makes a worktree"
        (ok (handler-case
                (progn (run-mission-spec (%spec project "\"isolation\": \"required\"")
                                         :state-root state :stream (make-broadcast-stream)
                                         :step-fn (lambda (prompt) (declare (ignore prompt)) "")
                                         :isolation (lambda (spec)
                                                      (resolve-mission-isolation
                                                       spec :sandbox sandbox
                                                            :check #'%image-missing
                                                            :getenv (%operator nil))))
                       nil)
              (mission-spec-error () t)))
        (ok (null (uiop:directory-exists-p state)))
        (ok (equal "" (%git project "branch" "--list" "cl-harness/*")))))))

(deftest a-sandboxed-cl-mcp-sees-the-protected-paths-and-dot-git-read-only
  (with-project (project state)
    (let ((worktree (prepare-mission-worktree (%spec project) :state-root state
                                                              :stamp "20261130-000004")))
      (ensure-directories-exist (merge-pathnames "tests/" worktree))
      (let ((root (uiop:native-namestring worktree)))
        (multiple-value-bind (argv read-only)
            (%mission-stdio-command (%spec project) root (make-sandbox :image "clh:test" :user "1:1")
                                    "clh-fix-a-1")
          (ok (equal (list "env" (format nil "MCP_PROJECT_ROOT=~A" root) "docker" "run")
                     (subseq argv 0 4))
              "MCP_PROJECT_ROOT reaches the container through docker run -e")
          (ok (find (format nil "type=bind,src=~Atests,dst=~:*~Atests,readonly" root) argv
                    :test #'equal))
          (ok (find (format nil "type=bind,src=~A.git,dst=~:*~A.git,readonly" root) argv
                    :test #'equal))
          (ok (find "cl-harness.mission=fix-a" argv :test #'equal))
          (ok (equal '(".git" "tests/") read-only)))
        (ok (equal (list* "env" (format nil "MCP_PROJECT_ROOT=~A" root) *default-stdio-command*)
                   (%mission-stdio-command (%spec project) root nil nil))
            "without a sandbox, cl-mcp runs on the host as before")))))

(deftest a-tdd-sandbox-keeps-the-other-tests-read-only
  ;; One step's test_file took its whole directory off the read-only mounts,
  ;; and with it every earlier step's acceptance test (PR #14 review, finding
  ;; 3). Each entry of that directory is mounted instead, down to the test
  ;; file, which the authoring phase creates. A file created there later is
  ;; under no mount (%READ-ONLY-PATHS; PR #14 re-review).
  (with-project (project state)
    (let ((worktree (prepare-mission-worktree (%spec project) :state-root state
                                                              :stamp "20261130-000006"))
          (spec (%spec project "\"kind\": \"tdd\"" "\"source_file\": \"src/a.lisp\""
                       "\"test_file\": \"tests/unit/a-test.lisp\""
                       "\"test_package\": \"s/tests/a-test\"")))
      (dolist (file '("tests/core-test.lisp" "tests/unit/b-test.lisp" "tests/fixtures/data.txt"))
        (let ((path (merge-pathnames file worktree)))
          (ensure-directories-exist path)
          (with-open-file (out path :direction :output :if-exists :supersede)
            (write-line "x" out))))
      (let ((root (uiop:native-namestring worktree)))
        (multiple-value-bind (argv read-only)
            (%mission-stdio-command spec root (make-sandbox :image "clh:test" :user "1:1")
                                    "clh-fix-a-1")
          (ok (equal '(".git" "tests/core-test.lisp" "tests/fixtures" "tests/unit/b-test.lisp")
                     (sort (copy-list read-only) #'string<)))
          (ng (find (format nil "type=bind,src=~Atests,dst=~:*~Atests,readonly" root) argv
                    :test #'equal)
              "tests/ itself stays writable: the test file is created there")
          (let ((core (format nil "~Atests/core-test.lisp" root)))
            (ok (find (format nil "type=bind,src=~A,dst=~:*~A,readonly" core) argv
                      :test #'equal))))))))

(defclass closing-transport (red-transport)
  ((closed :initform nil :accessor transport-closed-p))
  (:documentation "A red cl-mcp that remembers being closed."))

(defmethod transport-close ((transport closing-transport))
  (setf (transport-closed-p transport) t))

(deftest a-mission-closes-its-cl-mcp-and-states-its-isolation
  (with-project (project state)
    (let ((transport (make-instance 'closing-transport))
          (replies (list "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}"))
          (output (make-string-output-stream)))
      (multiple-value-bind (status report-path)
          (run-mission-spec (%spec project) :state-root state :stream output
                            :step-fn (lambda (prompt) (declare (ignore prompt)) (pop replies))
                            :isolation (lambda (spec)
                                         (resolve-mission-isolation
                                          spec :sandbox (make-sandbox :image "clh:test")
                                               :check #'%image-missing :getenv (%operator nil)))
                            :environment-factory
                            (lambda (root log)
                              (make-cl-mcp-environment
                               :client (make-mcp-client transport)
                               :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :failed status))
        (ok (transport-closed-p transport) "a plan's steps and an escalation's attempts left
a cl-mcp (a sandbox's container) running each")
        (let ((report (uiop:read-file-string report-path))
              (json (parse-json (uiop:read-file-string
                                 (merge-pathnames "report.json"
                                                  (uiop:pathname-directory-pathname report-path))))))
          (ok (search "- isolation: none (preferred) — docker image clh:test is not available"
                      report))
          (ok (equal "none" (gethash "mode" (gethash "isolation" (gethash "mission" json)))))))
      (ok (search ";; isolation: none (preferred)" (get-output-stream-string output))))))

(defun %done-in-a-sandbox (project state check-transport)
  "(values STATUS REPORT ENVIRONMENT-LOGS) of a mission whose cl-mcp ran in a
(pretend) sandbox and whose tests go green: CHECK-TRANSPORT answers its
independent check. ENVIRONMENT-LOGS holds each environment's event log, newest
first."
  (let ((replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                       "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}"))
        (logs '()))
    (multiple-value-bind (status report-path)
        (run-mission-spec (%spec project) :state-root state :stream (make-broadcast-stream)
                          :step-fn (lambda (prompt)
                                     (declare (ignore prompt))
                                     (or (pop replies)
                                         "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"x\"}"))
                          :isolation (lambda (spec)
                                       (resolve-mission-isolation
                                        spec :sandbox (make-sandbox :image "clh:test")
                                             :check #'%image-there :getenv (%operator nil)))
                          :environment-factory
                          (lambda (root log)
                            (push log logs)
                            (make-cl-mcp-environment
                             :client (make-mcp-client
                                      (make-instance (if (= 1 (length logs))
                                                         'green-transport
                                                         check-transport)))
                             :condition :runtime-native :event-log log :project-root root)))
      (values status (uiop:read-file-string report-path) logs))))

(deftest a-done-mission-is-checked-again-in-a-fresh-sandbox
  ;; 2026-11-30-sandbox-design.md §2.7: the tests run again in a new container
  ;; that sees the worktree read-only
  (with-project (project state)
    (multiple-value-bind (status report logs) (%done-in-a-sandbox project state 'green-transport)
      (ok (eq :done status))
      (ok (= 2 (length logs)) "the check gets an environment of its own")
      (ok (null (first logs)) "its calls are not the mission's actions; its verdict is")
      (ok (search "- independent-check: PASS — 3 tests passed in a fresh container" report)))))

(deftest a-red-independent-check-takes-the-done-back
  (with-project (project state)
    (multiple-value-bind (status report) (%done-in-a-sandbox project state 'red-transport)
      (ok (eq :failed status) "I3: done needs the tests green where the mission's code cannot reach")
      (ok (search "- result: failed — independent check failed: 1/3 tests failed" report))
      (ok (search "- independent-check: FAIL" report)))))

(defclass api-transport (mcp-transport)
  ((exports :initarg :exports :reader transport-exports))
  (:documentation "A green cl-mcp whose API snapshot (a repl-eval) shows package s
exporting EXPORTS."))

(defmethod transport-send-request ((transport api-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (flet ((reply (&rest result)
             (with-output-to-string (out)
               (yason:encode (alexandria:plist-hash-table
                              (list "jsonrpc" "2.0" "id" id
                                    "result" (alexandria:plist-hash-table result :test #'equal))
                              :test #'equal)
                             out)))
           (named (name) (alexandria:plist-hash-table (list "name" name) :test #'equal)))
      (cond ((null id) "")
            ((equal method "initialize") (reply "protocolVersion" "2025-06-18"))
            ((equal method "tools/list")
             (reply "tools" (mapcar #'named '("run-tests" "load-system" "pool-kill-worker"
                                              "repl-eval"))))
            ((equal "repl-eval" (gethash "name" (gethash "params" parsed)))
             (reply "stdout"
                    (format nil "{\"api\":1,\"packages\":[{\"name\":\"s\",\"found\":true,~
\"symbols\":[~{{\"name\":~S,\"names\":[{\"kind\":\"function\"}]}~^,~}]}]}~%"
                            (transport-exports transport))))
            (t (reply "verdict" "pass" "passed" 3 "failed" 0))))))

(defun %done-keeping-the-api (project state check-exports)
  "(values STATUS REPORT) of a mission that keeps s's API and goes green in a
(pretend) sandbox; the independent check's cl-mcp shows s exporting CHECK-EXPORTS."
  (let ((replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                       "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}"))
        (environments 0))
    (multiple-value-bind (status report-path)
        (run-mission-spec (%spec project "\"keep_api\": [\"s\"]")
                          :state-root state :stream (make-broadcast-stream)
                          :step-fn (lambda (prompt)
                                     (declare (ignore prompt))
                                     (or (pop replies)
                                         "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"x\"}"))
                          :isolation (lambda (spec)
                                       (resolve-mission-isolation
                                        spec :sandbox (make-sandbox :image "clh:test")
                                             :check #'%image-there :getenv (%operator nil)))
                          :environment-factory
                          (lambda (root log)
                            (make-cl-mcp-environment
                             :client (make-mcp-client
                                      (make-instance 'api-transport
                                                     :exports (if (= 1 (incf environments))
                                                                  '("A")
                                                                  check-exports)))
                             :condition :runtime-native :event-log log :project-root root)))
      (values status (uiop:read-file-string report-path)))))

(deftest an-independent-check-compares-the-public-api-too
  (with-project (project state)
    (multiple-value-bind (status report) (%done-keeping-the-api project state '("A"))
      (ok (eq :done status))
      (ok (search "public API of s unchanged in a fresh container" report)))))

(deftest an-api-the-fresh-container-does-not-see-takes-the-done-back
  (with-project (project state)
    (multiple-value-bind (status report) (%done-keeping-the-api project state '())
      (ok (eq :failed status))
      (ok (search "independent check failed: api: public API changed: s:A is no longer exported"
                  report)))))

(defun %spec-named (project id)
  (parse-mission-spec
   (parse-json (format nil "{\"id\": ~S, \"goal\": \"Make A return 2.\", \"project\": \"~A\", ~
                            \"system\": \"s\", \"test_system\": \"s/tests\"}"
                       id (uiop:native-namestring project)))))

(defun %green-job (project id)
  "A job for RUN-MISSIONS: mission ID on PROJECT, whose tests go green."
  (let ((replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                       "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}")))
    (list (%spec-named project id)
          :step-fn (lambda (prompt)
                     (declare (ignore prompt))
                     (or (pop replies)
                         "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"x\"}"))
          :environment-factory (lambda (root log)
                                 (make-cl-mcp-environment
                                  :client (make-mcp-client (make-instance 'green-transport))
                                  :condition :runtime-native :event-log log :project-root root)))))

(deftest a-batch-runs-its-missions-side-by-side
  ;; 2026-11-30-batch-design.md §1.2: three missions, two at a time, one project
  (with-project (project state)
    (let ((output (make-string-output-stream)))
      (multiple-value-bind (all-done-p rows path)
          (run-missions (list (%green-job project "fix-a") (%green-job project "fix-b")
                              (%green-job project "fix-c"))
                        :concurrency 2 :state-root state :stream output)
        (ok all-done-p)
        (ok (equal '("fix-a" "fix-b" "fix-c") (mapcar (lambda (row) (gethash "id" row)) rows))
            "the rows keep the jobs' order")
        (ok (every (lambda (row) (equal "done" (gethash "status" row))) rows))
        (ok (every (lambda (row) (probe-file (gethash "log" row))) rows) "each job has its log")
        (let ((markdown (uiop:read-file-string path)))
          (ok (eql 0 (search "# Batch" markdown)))
          (ok (search "3 of 3 done" markdown))
          (ok (search "| fix-b | mission | done |" markdown)))
        (ok (probe-file (merge-pathnames "batch.json" (uiop:pathname-directory-pathname path))))
        (ok (= 3 (count-if (lambda (line) (search "cl-harness/fix-" line))
                           (uiop:split-string (%git project "branch" "--list" "cl-harness/*")
                                              :separator '(#\Newline))))
            "every mission got its branch, though the worktrees were made at once")
        (ok (search ";; [3/3]" (get-output-stream-string output)))))))

(deftest a-batch-refuses-a-mission-twice
  (with-project (project state)
    (ok (handler-case (progn (run-missions (list (%green-job project "fix-a")
                                                 (%green-job project "fix-a"))
                                           :state-root state :stream (make-broadcast-stream))
                             nil)
          (mission-spec-error (condition) (search "fix-a" (princ-to-string condition)))))
    (ok (null (uiop:directory-exists-p state)) "nothing is made")))

(deftest a-job-that-cannot-start-does-not-stop-the-others
  (with-project (project state)
    (let ((refused (append (%green-job project "fix-b")
                           (list :isolation (lambda (spec)
                                              (resolve-mission-isolation
                                               spec :sandbox (make-sandbox :image "clh:test")
                                                    :check #'%image-missing
                                                    :getenv (%operator "required")))))))
      (multiple-value-bind (all-done-p rows)
          (run-missions (list (%green-job project "fix-a") refused)
                        :concurrency 2 :state-root state :stream (make-broadcast-stream))
        (ok (not all-done-p))
        (ok (equal '("done" "error") (mapcar (lambda (row) (gethash "status" row)) rows)))
        (ok (search "isolation is required" (gethash "reason" (second rows))))))))

(deftest acceptance-joins-contracts-and-the-public-api
  (with-project (project state)
    (ok (null (mission-acceptance-fn (%spec project))))
    (multiple-value-bind (fn api-oracle) (mission-acceptance-fn (%spec project "\"keep_api\": [\"S\"]"))
      (ok api-oracle)
      (ok (null (funcall fn :incremental)))
      (ok (equal (list api-oracle) (funcall fn :clean))))))

(deftest the-acceptance-tests-join-the-clean-gate-by-name
  ;; on top of the whole suite, in the clean image only (PR #14 review,
  ;; finding 11; 2026-11-30-mission-spec-and-report-design.md §1)
  (with-project (project state)
    (let* ((fn (mission-acceptance-fn
                (%spec project "\"acceptance\": {\"tests\": [\"s/tests::a-is-two\"]}")))
           (clean (funcall fn :clean)))
      (ok (null (funcall fn :incremental)))
      (ok (= 1 (length clean)))
      (ok (typep (first clean) 'acceptance-tests-oracle))
      (ok (equal '("s/tests::a-is-two") (oracle-acceptance-tests (first clean)))))))

(deftest the-provider-comes-from-the-environment
  (flet ((provider (&rest variables)
           (provider-from-environment
            :getenv (lambda (name) (cdr (assoc name variables :test #'string=))))))
    (testing "a Claude model takes the Anthropic key, not the local endpoint's settings"
      (let ((claude (provider (cons "CL_HARNESS_LLM_MODEL" "claude-opus-5-5")
                              (cons "CL_HARNESS_LLM_BASE_URL" "http://localhost:8000/v1")
                              (cons "CL_HARNESS_LLM_API_KEY" "dummy")
                              (cons "ANTHROPIC_API_KEY" "sk-ant-test"))))
        (ok (typep claude 'anthropic-provider))
        (ok (equal "https://api.anthropic.com" (provider-base-url claude)))
        (ok (equal "sk-ant-test" (provider-api-key claude)))))
    (testing "ANTHROPIC_BASE_URL when it is set, and an empty value counts as unset"
      (ok (equal "http://localhost:4000"
                 (provider-base-url (provider (cons "CL_HARNESS_LLM_MODEL" "claude-opus-5-5")
                                              (cons "ANTHROPIC_API_KEY" "sk-ant-test")
                                              (cons "ANTHROPIC_BASE_URL" "http://localhost:4000")))))
      (ok (equal "https://api.anthropic.com"
                 (provider-base-url (provider (cons "CL_HARNESS_LLM_MODEL" "claude-opus-5-5")
                                              (cons "ANTHROPIC_API_KEY" "sk-ant-test")
                                              (cons "ANTHROPIC_BASE_URL" ""))))))
    (testing "a Claude model without ANTHROPIC_API_KEY is refused, naming the variable"
      (ok (search "ANTHROPIC_API_KEY"
                  (handler-case (progn (provider (cons "CL_HARNESS_LLM_MODEL" "claude-opus-5-5")
                                                 (cons "CL_HARNESS_LLM_API_KEY" "dummy"))
                                       "")
                    (error (condition) (princ-to-string condition))))))
    (testing "any other model takes the OpenAI-compatible endpoint"
      (let ((local (provider (cons "CL_HARNESS_LLM_MODEL" "/models/Qwen3.8-27B-NVFP4")
                             (cons "CL_HARNESS_LLM_BASE_URL" "http://localhost:8000/v1")
                             (cons "CL_HARNESS_LLM_API_KEY" "dummy")
                             (cons "ANTHROPIC_API_KEY" "sk-ant-test"))))
        (ok (typep local 'openai-compatible-provider))
        (ok (equal "http://localhost:8000/v1" (provider-base-url local)))
        (ok (equal "dummy" (provider-api-key local)))))))

(deftest a-paid-model-needs-a-usd-budget-and-a-budget-needs-a-price
  ;; 2026-11-30-cost-budget-design.md §3: what a mission may spend is the
  ;; user's call, so a paid model's mission names it; a budget on a model
  ;; without a known price could not be kept.
  (with-project (project state)
    (let ((claude (make-anthropic-provider :api-key "sk-ant-test"))
          (local (make-openai-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                       :model "/models/Qwen3.8-27B-NVFP4")))
      (flet ((refusal (spec provider)
               (handler-case (progn (check-mission-budget spec provider) nil)
                 (mission-spec-error (condition) (princ-to-string condition)))))
        (ok (search "budget.usd is required" (refusal (%spec project) claude)))
        (ok (null (refusal (%spec project "\"budget\": {\"usd\": 10}") claude)))
        (ok (search "no price is known" (refusal (%spec project "\"budget\": {\"usd\": 10}") local)))
        (ok (null (refusal (%spec project) local))))
      (testing "run-mission-spec refuses before it makes a worktree"
        (ok (handler-case (progn (run-mission-spec (%spec project) :state-root state
                                                                   :provider claude
                                                                   :stream (make-broadcast-stream))
                                 nil)
              (mission-spec-error () t)))
        (ok (null (uiop:directory-exists-p state)))))))

(deftest an-unpriced-claude-model-is-refused
  ;; The Claude API bills a model the price table does not list (an older id,
  ;; a dated snapshot) as surely as one it does, but without a price no USD
  ;; budget can be kept: such a mission ran up to 400 steps with no cap
  ;; (PR #14 review, finding 5).
  (with-project (project state)
    (flet ((refusal (spec provider)
             (handler-case (progn (check-mission-budget spec provider) nil)
               (mission-spec-error (condition) (princ-to-string condition))))
           (claude (model)
             (make-anthropic-provider :api-key "sk-ant-test" :model model)))
      (dolist (model '("claude-opus-4-5" "claude-sonnet-4-5-20250929"))
        (ok (search "no price is known" (refusal (%spec project) (claude model))) model)
        (ok (search "no price is known"
                    (refusal (%spec project "\"budget\": {\"usd\": 10}") (claude model)))
            model))
      (ok (null (refusal (%spec project "\"budget\": {\"usd\": 10}") (claude "claude-opus-5-5")))
          "a priced model with a budget still runs")
      (testing "a Claude model behind an OpenAI-compatible endpoint"
        ;; No Claude model has open weights: an endpoint that serves one (a
        ;; LiteLLM proxy, say) bills for it as surely (PR #14 re-review).
        (let ((proxy (make-openai-provider :base-url "http://localhost:4000/v1" :api-key "k"
                                           :model "claude-opus-4-5")))
          (ok (search "no price is known" (refusal (%spec project) proxy))
              "refused without a budget")
          (ok (search "no price is known"
                      (refusal (%spec project "\"budget\": {\"usd\": 10}") proxy))
              "and with one"))
        (ok (null (refusal (%spec project)
                           (make-openai-provider :base-url "http://localhost:8000/v1"
                                                 :api-key "k"
                                                 :model "/models/Qwen3.8-27B-NVFP4")))
            "an unpriced local model without a budget still runs")))))

(defclass red-transport (mcp-transport)
  ()
  (:documentation "A cl-mcp whose tests always fail one test."))

(defmethod transport-send-request ((transport red-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (cond ((null id) "")
          ((equal method "initialize")
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{}}" id))
          ((equal method "tools/list")
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{\"tools\":[~
{\"name\":\"run-tests\"},{\"name\":\"load-system\"},{\"name\":\"pool-kill-worker\"}]}}" id))
          (t
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{\"passed\":2,\"failed\":1,~
\"failed_tests\":[{\"test_name\":\"A-IS-TWO\",\"reason\":\"got 1\"}]}}" id)))))

(deftest a-mission-that-gives-up-still-reports-and-hands-off
  (with-project (project state)
    (let ((replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                         "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}"))
          (output (make-string-output-stream)))
      (multiple-value-bind (status report-path branch)
          (run-mission-spec (%spec project) :state-root state :stream output
                            :step-fn (lambda (prompt) (declare (ignore prompt)) (pop replies))
                            :environment-factory
                            (lambda (root log)
                              (make-cl-mcp-environment
                               :client (make-mcp-client (make-instance 'red-transport))
                               :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :failed status))
        (ok (search "cl-harness/fix-a-" branch))
        (let ((report (uiop:read-file-string report-path)))
          (ok (eql 0 (search "# Mission fix-a: failed" report)))
          (ok (search "the clean gate (kill the worker" report))
          (ok (search "- A-IS-TWO: got 1" report))
          (ok (search (format nil "- branch: ~A" branch) report)))
        (ok (probe-file (merge-pathnames "report.json" (uiop:pathname-directory-pathname report-path))))
        (ok (search "# Mission fix-a: failed" (get-output-stream-string output)))))))

(defclass green-transport (mcp-transport)
  ()
  (:documentation "A cl-mcp whose tests all pass."))

(defmethod transport-send-request ((transport green-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (cond ((null id) "")
          ((equal method "initialize")
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{}}" id))
          ((equal method "tools/list")
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":{\"tools\":[~
{\"name\":\"run-tests\"},{\"name\":\"load-system\"},{\"name\":\"pool-kill-worker\"}]}}" id))
          (t
           (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,\"result\":~
{\"verdict\":\"pass\",\"passed\":3,\"failed\":0}}" id)))))

(defun %plan (project &rest steps)
  (parse-mission-plan
   (parse-json (format nil "{\"id\": \"two-steps\", \"goal\": \"Do it in steps.\", ~
                            \"project\": \"~A\", \"system\": \"s\", \"test_system\": \"s/tests\", ~
                            \"steps\": [~{~A~^, ~}]}"
                       (uiop:native-namestring project) steps))))

(deftest a-plan-runs-its-steps-in-order-and-stops-at-the-first-not-done
  ;; 2026-11-30-mission-plan-design.md §3: one worktree and branch; the first
  ;; step's tests are green, the second's red, so the third never runs.
  (with-project (project state)
    (let ((replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                         "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}"
                         "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}"))
          (environments 0)
          (output (make-string-output-stream))
          (plan (%plan project "{\"id\": \"first\", \"goal\": \"Make it green.\"}"
                       "{\"id\": \"second\", \"goal\": \"Make it red.\"}"
                       "{\"id\": \"third\", \"goal\": \"Never runs.\"}")))
      (multiple-value-bind (status report-path branch)
          (run-mission-plan plan :state-root state :stream output
                                 :step-fn (lambda (prompt)
                                            (declare (ignore prompt))
                                            (or (pop replies)
                                                "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"done\"}"))
                                 :environment-factory
                                 (lambda (root log)
                                   (incf environments)
                                   (make-cl-mcp-environment
                                    :client (make-mcp-client
                                             (make-instance (if (= 1 environments)
                                                                'green-transport
                                                                'red-transport)))
                                    :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :failed status))
        (ok (search "cl-harness/two-steps-" branch))
        (ok (= 2 environments) "the third step got no environment")
        (let ((report (uiop:read-file-string report-path))
              (plan-dir (uiop:pathname-directory-pathname report-path)))
          (ok (eql 0 (search "# Plan two-steps: failed at step 2 of 3" report)))
          (ok (search "| first | fix | done |" report))
          (ok (search "| second | fix | failed" report))
          (ok (search "| third | fix | not run |" report))
          (ok (probe-file (merge-pathnames "first/report.md" plan-dir)))
          (ok (probe-file (merge-pathnames "second/report.md" plan-dir)))
          (ok (null (probe-file (merge-pathnames "third/report.md" plan-dir))))
          (ok (probe-file (merge-pathnames "plan.json" plan-dir))))
        (ok (search "# Plan two-steps: failed" (get-output-stream-string output)))))))

(deftest a-tdd-step-authors-its-tests-and-fixes-with-guided
  (with-project (project state)
    (let* ((spec (%spec project "\"kind\": \"tdd\"" "\"source_file\": \"src/a.lisp\""
                        "\"test_file\": \"tests/a-test.lisp\"" "\"test_package\": \"s/tests/a-test\""
                        "\"protected\": [\"tests/\", \"specs/\"]"))
           (provider (make-openai-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                           :model "m"
                                           :transport (lambda (&rest arguments)
                                                        (declare (ignore arguments))
                                                        (error "no call expected"))))
           (policy (%mission-policy spec (lambda (prompt) prompt) provider nil)))
      (ok (typep policy 'authoring-policy))
      (ok (eq :tdd (policy-mode policy)))
      (ok (equal "tests/a-test.lisp" (policy-test-file policy)))
      (ok (typep (policy-fix-policy policy) 'guided-policy) "the fix phase is guided")
      (testing "the test file alone is writable: its directory stays protected"
        (multiple-value-bind (protected exempt) (%mission-protected-paths spec)
          (ok (equal '("tests/" "specs/") protected))
          (ok (equal '("tests/a-test.lisp") exempt))))
      (testing "a fix mission keeps its protections and exempts nothing"
        (multiple-value-bind (protected exempt) (%mission-protected-paths (%spec project))
          (ok (equal '("tests/") protected))
          (ok (null exempt))))
      (ok (typep (%mission-policy (%spec project) (lambda (prompt) prompt) nil nil) 'guided-policy))
      (ok (handler-case (progn (%mission-policy spec (lambda (prompt) prompt) nil nil) nil)
            (error (condition) (search "provider" (princ-to-string condition))))
          "a tdd step needs a model for its author and reviewer"))))

(deftest the-handoff-note-tells-the-next-attempt-what-was-learned
  ;; 2026-11-30-escalation-design.md §2
  (let* ((report (alexandria:plist-hash-table
                  (list "mission" (alexandria:plist-hash-table
                                   (list "reason" "governor intervention: PARK-MISSION (actions: 80 >= 80)")
                                   :test #'equal)
                        "handoff" (alexandria:plist-hash-table
                                   (list "stopped_by" "budget"
                                         "suspects" (list "src/a.lisp:1 (defun a () 1) — run by 1/1 failing")
                                         "attempts" (list (alexandria:plist-hash-table
                                                           (list "file" "src/a.lisp" "form" "defun a"
                                                                 "operation" "replace" "ok" nil
                                                                 "error" "old_text not found")
                                                           :test #'equal))
                                         "remaining_failures" (list (alexandria:plist-hash-table
                                                                     (list "test" "A-IS-TWO"
                                                                           "reason" "got 1")
                                                                     :test #'equal))
                                         "findings" (list "a returns a constant: the bug is in a"))
                                   :test #'equal))
                  :test #'equal))
         (note (%handoff-note report "/models/Qwen3.8-27B-NVFP4" "cl-harness/fix-a-1")))
    (ok (search "A previous attempt (model /models/Qwen3.8-27B-NVFP4) did not finish: budget" note))
    (ok (search "PARK-MISSION (actions: 80 >= 80)" note))
    (ok (search "its changes are on branch cl-harness/fix-a-1" note))
    (ok (search "- Suspects: src/a.lisp:1 (defun a () 1)" note))
    (ok (search "- What it tried: src/a.lisp (defun a) replace — failed: old_text not found" note))
    (ok (search "- Remaining failures: A-IS-TWO: got 1" note))
    (ok (search "- Findings: a returns a constant" note))))

(deftest a-mission-that-does-not-finish-goes-up-to-the-next-model
  ;; 2026-11-30-escalation-design.md §1: the second attempt starts from the
  ;; original code on its own branch, its goal carrying the first's handoff.
  (with-project (project state)
    (let* ((requests '())
           (stronger (make-openai-provider
                      :base-url "http://localhost:8000/v1" :api-key "k" :model "stronger-model"
                      :transport (lambda (url headers body)
                                   (declare (ignore url headers))
                                   (push body requests)
                                   (values (concatenate
                                            'string
                                            "{\"choices\":[{\"message\":{\"role\":\"assistant\","
                                            "\"content\":\"{\\\"type\\\":\\\"finish\\\","
                                            "\\\"status\\\":\\\"give_up\\\",\\\"summary\\\":"
                                            "\\\"also stuck\\\"}\"},\"finish_reason\":\"stop\"}]}")
                                           200 (make-hash-table :test #'equal)))))
           (output (make-string-output-stream)))
      (multiple-value-bind (status report-path branch)
          (run-mission-spec (%spec project) :state-root state :stream output
                            :step-fn (lambda (prompt)
                                       (declare (ignore prompt))
                                       "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}")
                            :escalate-to (list stronger)
                            :environment-factory
                            (lambda (root log)
                              (make-cl-mcp-environment
                               :client (make-mcp-client (make-instance 'red-transport))
                               :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :failed status))
        (ok (uiop:string-suffix-p branch "-2") "the second attempt has its own branch")
        (ok (= 2 (length (remove "" (uiop:split-string (%git project "branch" "--list" "cl-harness/*")
                                                       :separator '(#\Newline))
                                 :test #'equal))))
        (ok requests "the stronger model was asked")
        (ok (search "A previous attempt (model (step function)) did not finish"
                    (car (last requests)))
            "its prompt carries the first attempt's handoff")
        (let ((report (uiop:read-file-string report-path)))
          (ok (search "## Earlier attempts" report))
          (ok (search "- (step function): failed" report)))))))

(deftest a-mission-whose-baseline-cannot-be-taken-does-not-start
  ;; The final gate fails on a contract with no baseline digest (fail-closed,
  ;; 2026-11-29-cl-spec-oracle-design.md §2.1), so a mission whose capture
  ;; misses one could never finish: it stops before its agent runs, and no
  ;; other model is tried, since none could change that (PR #14 re-review).
  ;; red-transport's spec-check-batch has no results, so no name gets a digest.
  (with-project (project state)
    (let* ((steps 0)
           (requests '())
           (stronger (make-openai-provider
                      :base-url "http://localhost:8000/v1" :api-key "k" :model "stronger-model"
                      :transport (lambda (url headers body)
                                   (declare (ignore url headers))
                                   (push body requests)
                                   (error "no model call expected")))))
      (multiple-value-bind (status report-path)
          (run-mission-spec (%spec project (format nil "\"acceptance\": {\"contracts\": ~
                                                         {\"spec_system\": \"s/specs\", ~
                                                         \"functions\": [\"s::a\"]}}"))
                            :state-root state :stream (make-broadcast-stream)
                            :step-fn (lambda (prompt)
                                       (declare (ignore prompt))
                                       (incf steps)
                                       "{\"type\":\"finish\",\"status\":\"give_up\"}")
                            :escalate-to (list stronger)
                            :environment-factory
                            (lambda (root log)
                              (make-cl-mcp-environment
                               :client (make-mcp-client (make-instance 'red-transport))
                               :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :failed status))
        (ok (zerop steps) "the agent never ran")
        (ok (null requests) "no other model was tried")
        (ok (= 1 (length (remove "" (uiop:split-string
                                     (%git project "branch" "--list" "cl-harness/*")
                                     :separator '(#\Newline))
                                 :test #'equal)))
            "one attempt, one branch")
        (let ((report (uiop:read-file-string report-path)))
          (ok (search "did not start" report))
          (ok (search "s::a" report)))))))

(defun %scripted-provider (replies prompts)
  "(values PROVIDER PROMPTS-CELL): an OpenAI-compatible provider whose model gives
REPLIES in turn (then gives up), pushing each request body onto (car PROMPTS)."
  (make-openai-provider
   :base-url "http://localhost:8000/v1" :api-key "k" :model "stronger-model"
   :transport (lambda (url headers body)
                (declare (ignore url headers))
                (push body (car prompts))
                (values (with-output-to-string (out)
                          (yason:encode
                           (alexandria:plist-hash-table
                            (list "choices"
                                  (list (alexandria:plist-hash-table
                                         (list "message"
                                               (alexandria:plist-hash-table
                                                (list "role" "assistant"
                                                      "content"
                                                      (or (pop replies)
                                                          "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"x\"}"))
                                                :test #'equal)
                                               "finish_reason" "stop")
                                         :test #'equal)))
                            :test #'equal)
                           out))
                        200 (make-hash-table :test #'equal)))))

(deftest a-plan-step-that-does-not-finish-goes-up-to-the-next-model
  ;; the step starts again from the commit before it; its failed attempt keeps
  ;; a branch of its own; the steps after it go on with the first model
  (with-project (project state)
    (let* ((prompts (list '()))
           (stronger (%scripted-provider
                      (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                            "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}")
                      prompts))
           (replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"s/tests\"}}"
                          "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"green\"}"
                          "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"stuck\"}"))
           (environments 0)
           (plan (%plan project "{\"id\": \"first\", \"goal\": \"Make it green.\"}"
                        "{\"id\": \"second\", \"goal\": \"Make it green too.\"}")))
      (multiple-value-bind (status report-path branch)
          (run-mission-plan plan :state-root state :stream (make-broadcast-stream)
                                 :step-fn (lambda (prompt)
                                            (declare (ignore prompt))
                                            (or (pop replies)
                                                "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"x\"}"))
                                 :escalate-to (list stronger)
                                 :environment-factory
                                 (lambda (root log)
                                   (incf environments)
                                   (when (= 2 environments)
                                     ;; the second step's first attempt changes a file
                                     (with-open-file (out (merge-pathnames "src/a.lisp" root)
                                                          :direction :output :if-exists :supersede)
                                       (write-line "(defun a () :broken)" out)))
                                   (make-cl-mcp-environment
                                    :client (make-mcp-client
                                             (make-instance (if (= 2 environments)
                                                                'red-transport
                                                                'green-transport)))
                                    :condition :runtime-native :event-log log :project-root root)))
        (ok (eq :done status) "the stronger model finished the step")
        (ok (= 3 environments))
        (let ((attempt (format nil "~A-second-1" branch)))
          (ok (search "cl-harness: two-steps/second [failed]"
                      (%git project "log" "-1" "--format=%s" attempt))
              "the failed attempt keeps a branch of its own")
          (ok (search ":broken" (%git project "show" (format nil "~A:src/a.lisp" attempt)))))
        (ok (search "(defun a () 1)" (%git project "show" (format nil "~A:src/a.lisp" branch)))
            "the plan's branch went back to the commit before the step")
        (ok (not (search "[failed]" (%git project "log" "--format=%s" branch)))
            "and does not carry the failed attempt")
        (ok (search "A previous attempt (model (step function)) did not finish"
                    (car (last (car prompts))))
            "the stronger model is told what the first attempt learned")
        (let ((report (uiop:read-file-string report-path)))
          (ok (search "| second | fix | done |" report))
          (ok (search "## Earlier attempts" report))
          (ok (search (format nil "- second: (step function) failed — model gave up: stuck ~
(branch ~A-second-1)" branch)
                      report)))))))
