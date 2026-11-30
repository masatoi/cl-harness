;;;; tools/sandbox/smoke.lisp — check a sandbox image end to end.
;;;;
;;;;   [CL_HARNESS_SANDBOX_IMAGE=cl-harness-sandbox:latest] \
;;;;     ros run --load tools/sandbox/smoke.lisp
;;;;
;;;; Four parts, all through the harness's own code and no model:
;;;;
;;;; 1. The image's stdio cl-mcp started the way a mission starts it
;;;;    (src/agent/sandbox.lisp), on a fixture worktree with tests/ and .git
;;;;    read-only. The tools answer, the worktree's system loads and its tests
;;;;    run (again in a fresh worker), the worktree is writable and its new files
;;;;    are the user's. Nothing else is writable — not the root file system, not
;;;;    the directory around the worktree, not tests/ or .git — and the network
;;;;    is unreachable.
;;;; 2. The container of an independent check, which sees the whole worktree
;;;;    read-only: the system still loads and its tests still run.
;;;; 3. A mission whose replies are scripted, run with isolation "required": it
;;;;    fixes the fixture's bug in the sandbox, passes the clean gate and the
;;;;    independent check, commits the fix on its branch, and leaves no container.
;;;; 4. The same with a cl-spec contract in the acceptance, on a copy of fixture
;;;;    018: the clean gate runs the contract through cl-mcp's cl-spec tools in
;;;;    the sandbox, and the independent check runs it again in a container that
;;;;    sees the worktree read-only.
;;;;
;;;; Exit code: 0 when every check passes, 1 otherwise.
;;;; Design: docs/superpowers/specs/2026-11-30-sandbox-design.md §4.

(require :asdf)

(asdf:load-system "cl-harness-next")

(defpackage #:clh-sandbox-smoke
  (:use #:cl))

(in-package #:clh-sandbox-smoke)

(defvar *failures* 0)

(defun check (label passed &optional detail)
  "Print LABEL's outcome; count it when it did not pass."
  (format t "~&~:[FAIL~;ok  ~] ~A~:[~*~;~@[ — ~A~]~]~%" passed label (not passed) detail)
  (unless passed
    (incf *failures*))
  passed)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %text (result)
  "The text parts of a tools/call RESULT, joined."
  (format nil "~{~A~^~%~}"
          (loop for part in (and (hash-table-p result) (gethash "content" result))
                when (and (hash-table-p part) (gethash "text" part))
                  collect (gethash "text" part))))

(defun %write (path &rest lines)
  (with-open-file (out (ensure-directories-exist path) :direction :output :if-exists :supersede)
    (dolist (line lines)
      (write-line line out))))

(defun %project (root &key (body "(+ a b)"))
  "System clh-smoke at ROOT, whose ADD is (lambda (a b) BODY), and its rove tests."
  (%write (merge-pathnames "clh-smoke.asd" root)
          "(asdf:defsystem \"clh-smoke\" :components ((:file \"src\")))"
          "(asdf:defsystem \"clh-smoke/tests\" :depends-on (\"clh-smoke\" \"rove\")"
          "  :components ((:module \"tests\" :components ((:file \"smoke-test\")))))")
  (%write (merge-pathnames "src.lisp" root)
          "(defpackage #:clh-smoke (:use #:cl) (:export #:add))"
          "(in-package #:clh-smoke)"
          (format nil "(defun add (a b) ~A)" body))
  (%write (merge-pathnames "tests/smoke-test.lisp" root)
          "(defpackage #:clh-smoke/tests (:use #:cl #:rove))"
          "(in-package #:clh-smoke/tests)"
          "(deftest add-adds (ok (= 3 (clh-smoke:add 1 2))))"))

(defun %output (&rest argv)
  (string-trim '(#\Newline #\Space)
               (uiop:run-program argv :output :string :ignore-error-status t)))

(defun %call (client tool &rest arguments)
  (cl-harness/src/agent/mcp-client:call-tool client tool (apply #'%hash arguments)))

(defun %writes-p (client path)
  "What the sandbox says when it tries to write PATH, upper-cased (cl-mcp prints
in lower case): :WROTE, or the error's type."
  (string-upcase
   (%text (%call client "repl-eval"
                 "code" (format nil "(handler-case (with-open-file (s ~S :direction :output ~
:if-exists :supersede) (write-line \"x\" s) :wrote) (error (e) (type-of e)))" path)
                 "package" "CL-USER"))))

(defun %green-p (result)
  (and (equal "pass" (gethash "verdict" result))
       (eql 1 (gethash "passed" result))
       (eql 0 (gethash "failed" result))))

(defun %call-with-client (sandbox root function &key (writable t) read-only)
  "Call FUNCTION with an MCP client of a fresh container of SANDBOX on the worktree
ROOT (WRITABLE and READ-ONLY as for SANDBOX-STDIO-COMMAND); the container is
removed afterwards, and a check says so."
  (let* ((name (cl-harness/src/agent/sandbox:sandbox-container-name "smoke"))
         ;; the clhs group as a mission enables it (cl-mcp #497 made it opt-in)
         (argv (list* "env" (format nil "MCP_PROJECT_ROOT=~A" (uiop:native-namestring root))
                      "MCP_ENABLE_TOOL_GROUPS=clhs"
                      (cl-harness/src/agent/sandbox:sandbox-stdio-command
                       sandbox root :name name :writable writable :read-only read-only)))
         (started (get-internal-real-time))
         (client (cl-harness/src/agent/mcp-stdio:make-stdio-mcp-client :command argv
                                                                       :request-timeout 300)))
    (unwind-protect
         (progn
           (cl-harness/src/agent/mcp-client:initialize-mcp client)
           (format t "~&;; cl-mcp answered in ~,1F s~%"
                   (/ (- (get-internal-real-time) started) internal-time-units-per-second))
           (funcall function client))
      (cl-harness/src/agent/mcp-client:close-mcp-client client)
      (cl-harness/src/agent/sandbox:sandbox-remove sandbox name)
      (check "the container is gone after the close"
             (equal "" (%output "docker" "ps" "-a" "--filter" (format nil "name=~A" name)
                                "--format" "{{.Names}}"))))))

(defun %tool-checks (client root base)
  "Part 1, in a container whose worktree ROOT is writable but for tests/ and .git."
  (let ((root-name (uiop:native-namestring root)))
    (let ((tools (mapcar (lambda (tool) (gethash "name" tool))
                         (coerce (cl-harness/src/agent/mcp-client:list-tools client) 'list))))
      (check "tools/list names repl-eval, load-system, run-tests and pool-kill-worker"
             (every (lambda (name) (member name tools :test #'equal))
                    '("repl-eval" "load-system" "run-tests" "pool-kill-worker"))
             tools))
    (let ((text (%text (%call client "repl-eval" "code" "(+ 1 2)" "package" "CL-USER"))))
      (check "repl-eval evaluates" (search "3" text) text))
    (let ((path (format nil "~Asrc-new.lisp" root-name)))
      (check "the worktree is writable" (search "WROTE" (%writes-p client path)))
      (check "a file the sandbox makes is the user's"
             (equal (%output "id" "-u") (%output "stat" "-c" "%u" path))))
    (let ((text (%writes-p client "/etc/clh-escape")))
      (check "the root file system is read-only" (search "FILE-ERROR" text) text))
    (let* ((outside (merge-pathnames "escape" base))
           (text (%writes-p client (uiop:native-namestring outside))))
      (check "the directory around the worktree is read-only"
             (and (search "FILE-ERROR" text) (not (probe-file outside))) text))
    (let ((text (%writes-p client (format nil "~Atests/smoke-test.lisp" root-name))))
      (check "the protected tests/ is read-only" (search "FILE-ERROR" text) text))
    (let ((text (%writes-p client (format nil "~A.git" root-name))))
      (check "the worktree's .git is read-only" (search "FILE-ERROR" text) text))
    ;; two calls: the form that names sb-bsd-sockets is read after the require
    (%call client "repl-eval" "code" "(require :sb-bsd-sockets)" "package" "CL-USER")
    (let ((text (%text (%call client "repl-eval"
                              "code" "(handler-case
    (let ((socket (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
      (sb-bsd-sockets:socket-connect socket #(1 1 1 1) 80) :connected)
  (error (e) (type-of e)))"
                              "package" "CL-USER"))))
      (check "the network is unreachable"
             (and (search "ERROR" (string-upcase text))
                  (not (search "CONNECTED" (string-upcase text))))
             text))
    (let ((text (%text (%call client "clhs-lookup" "query" "car"))))
      (check "clhs-lookup finds the HyperSpec (clhs is baked)"
             (let ((text (string-downcase text)))
               (and (search "car" text)
                    (not (search "failed to load" text))
                    (not (search "read-only" text))))
             text))
    (let ((result (%call client "load-system" "system" "clh-smoke")))
      (check "load-system loads the worktree's system"
             (search "loaded" (string-downcase (%text result))) (%text result)))
    (let ((result (%call client "run-tests" "system" "clh-smoke/tests")))
      (check "run-tests runs the worktree's tests" (%green-p result) (%text result)))
    (%call client "pool-kill-worker" "reset" t)
    (let ((result (%call client "run-tests" "system" "clh-smoke/tests")))
      (check "a fresh worker runs them again (the clean gate's path)" (%green-p result)
             (%text result)))))

(defun %read-only-checks (client root)
  "Part 2, in a container that sees the whole worktree ROOT read-only."
  (let ((text (%writes-p client (format nil "~Asrc-other.lisp" (uiop:native-namestring root)))))
    (check "a checking container cannot write the worktree" (search "FILE-ERROR" text) text))
  (let ((result (%call client "load-system" "system" "clh-smoke")))
    (check "it still loads the system" (search "loaded" (string-downcase (%text result)))
           (%text result)))
  (let ((result (%call client "run-tests" "system" "clh-smoke/tests")))
    (check "and runs its tests" (%green-p result) (%text result))))

(defun %git (directory &rest arguments)
  (apply #'%output "git" "-C" (uiop:native-namestring directory) arguments))

(defun %mission-checks (sandbox base)
  "Part 3: a scripted mission with isolation \"required\" on a git project whose
ADD subtracts."
  (let ((project (merge-pathnames "project/" base))
        (replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"clh-smoke/tests\"}}"
                       "{\"type\":\"tool_call\",\"tool\":\"lisp-patch-form\",\"arguments\":{\"file_path\":\"src.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"old_text\":\"(- a b)\",\"new_text\":\"(+ a b)\"}}"
                       "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"clh-smoke/tests\"}}"
                       "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"ADD adds\"}"))
        (output (make-string-output-stream)))
    (%project project :body "(- a b)")
    (%git project "init" "-q")
    (%git project "add" "-A")
    (%git project "-c" "user.name=smoke" "-c" "user.email=smoke@localhost" "commit" "-q" "-m" "start")
    (let ((spec (cl-harness/src/agent/mission-spec:parse-mission-spec
                 (cl-harness/src/agent/json:parse-json
                  (format nil "{\"id\": \"sandbox-smoke\", \"goal\": \"clh-smoke/tests is red: ~
ADD subtracts. Make it add.\", \"project\": ~S, \"system\": \"clh-smoke\", ~
\"test_system\": \"clh-smoke/tests\", \"acceptance\": {\"tests\": [\"clh-smoke/tests::add-adds\"]}, ~
\"scope\": [\"src.lisp\"], \"keep_api\": [\"clh-smoke\"], \"isolation\": \"required\", ~
\"budget\": {\"actions\": 30, \"minutes\": 5}}"
                          (uiop:native-namestring project))))))
      (multiple-value-bind (status report-path branch)
          (cl-harness-next:run-mission-spec
           spec :state-root (merge-pathnames "state/" base) :stream output
                :step-fn (lambda (prompt)
                           (declare (ignore prompt))
                           (or (pop replies)
                               "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"out of script\"}"))
                :isolation (lambda (spec)
                             (cl-harness-next/src/mission-run:resolve-mission-isolation
                              spec :sandbox sandbox)))
        (let ((report (uiop:read-file-string report-path)))
          (check "the scripted mission is done" (eq :done status)
                 (format nil "~(~A~)~%~A" status report))
          (check "its report says cl-mcp ran in the sandbox" (search "- isolation: docker" report))
          (check "its clean gate passed" (search "- clean gate: PASS" report))
          (check "its independent check passed" (search "- independent-check: PASS" report)))
        (check "the fix is committed on the mission's branch"
               (search "(+ a b)" (%git project "show" (format nil "~A:src.lisp" branch))))
        (check "the project's own tree is untouched"
               (search "(- a b)" (uiop:read-file-string (merge-pathnames "src.lisp" project))))
        (check "no container of the mission is left"
               (equal "" (%output "docker" "ps" "-a" "--filter" "label=cl-harness.mission=sandbox-smoke"
                                  "--format" "{{.Names}}")))))))

(defun %contract-mission-checks (sandbox base)
  "Part 4: a scripted mission whose acceptance is also a cl-spec contract, with
isolation \"required\", on a copy of fixture 018 (CLAMP answers LO above HI)."
  (let ((project (merge-pathnames "contract-project/" base))
        (replies (list "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"contract-clamp/tests\"}}"
                       "{\"type\":\"tool_call\",\"tool\":\"lisp-patch-form\",\"arguments\":{\"file_path\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"clamp\",\"old_text\":\"((> x hi) lo)\",\"new_text\":\"((> x hi) hi)\"}}"
                       "{\"type\":\"tool_call\",\"tool\":\"run-tests\",\"arguments\":{\"system\":\"contract-clamp/tests\"}}"
                       "{\"type\":\"finish\",\"status\":\"fixed\",\"summary\":\"CLAMP limits both ends\"}"))
        (output (make-string-output-stream)))
    (%output "cp" "-r"
             (uiop:native-namestring
              (asdf:system-relative-pathname "cl-harness" "benchmarks/018-contract-clamp/fixture/"))
             (uiop:native-namestring project))
    (%git project "init" "-q")
    (%git project "add" "-A")
    (%git project "-c" "user.name=smoke" "-c" "user.email=smoke@localhost" "commit" "-q" "-m" "start")
    (let ((spec (cl-harness/src/agent/mission-spec:parse-mission-spec
                 (cl-harness/src/agent/json:parse-json
                  (format nil "{\"id\": \"sandbox-smoke-contract\", \"goal\": \"CLAMP answers LO ~
above HI; make it limit X to [LO, HI].\", \"project\": ~S, \"system\": \"contract-clamp\", ~
\"test_system\": \"contract-clamp/tests\", \"acceptance\": {\"tests\": ~
[\"contract-clamp/tests/main-test::clamp-limits-both-ends\"], \"contracts\": ~
{\"spec_system\": \"contract-clamp/specs\", \"functions\": [\"contract-clamp/src/main::clamp\"], ~
\"seed\": \"42\", \"trials\": 200}}, \"scope\": [\"src/main.lisp\"], ~
\"protected\": [\"tests/\", \"specs/\"], \"isolation\": \"required\", ~
\"budget\": {\"actions\": 40, \"minutes\": 10}}"
                          (uiop:native-namestring project))))))
      (multiple-value-bind (status report-path branch)
          (cl-harness-next:run-mission-spec
           spec :state-root (merge-pathnames "state/" base) :stream output
                :step-fn (lambda (prompt)
                           (declare (ignore prompt))
                           (or (pop replies)
                               "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"out of script\"}"))
                :isolation (lambda (spec)
                             (cl-harness-next/src/mission-run:resolve-mission-isolation
                              spec :sandbox sandbox)))
        (let ((report (uiop:read-file-string report-path)))
          (check "the contract mission is done" (eq :done status)
                 (format nil "~(~A~)~%~A" status report))
          (check "its clean gate passed, the contract among its checks"
                 (and (search "- clean gate: PASS" report)
                      (search "clean-contracts: PASS" report))
                 report)
          (let* ((start (search "- independent-check: PASS" report))
                 (line (and start (subseq report start (position #\Newline report :start start)))))
            (check "its independent check, in a read-only container, ran the contract too"
                   (and line (search "contracts: 1 verified" line))
                   report)))
        (check "the fix is committed on the mission's branch"
               (search "((> x hi) hi)"
                       (%git project "show" (format nil "~A:src/main.lisp" branch))))
        (check "no container of the contract mission is left"
               (equal "" (%output "docker" "ps" "-a" "--filter"
                                  "label=cl-harness.mission=sandbox-smoke-contract"
                                  "--format" "{{.Names}}")))))))

(defun main ()
  (let* ((sandbox (cl-harness/src/agent/sandbox:sandbox-from-environment))
         (base (uiop:ensure-directory-pathname
                (uiop:xdg-data-home "cl-harness" (format nil "sandbox-smoke-~D" (get-universal-time)))))
         (root (merge-pathnames "worktree/" base)))
    (multiple-value-bind (info reason) (cl-harness/src/agent/sandbox:check-sandbox sandbox)
      (unless info
        (format t "~&FAIL ~A~%" reason)
        (uiop:quit 1))
      (let ((labels (gethash "labels" info)))
        (format t "~&;; image ~A (~A), cl-mcp ~A~%" (cl-harness/src/agent/sandbox:sandbox-image sandbox)
                (subseq (gethash "id" info) 0 (min 19 (length (gethash "id" info))))
                (and (hash-table-p labels) (gethash "cl-harness.cl-mcp" labels)))))
    (unwind-protect
         (progn
           (%project root)
           (%write (merge-pathnames ".git" root) "gitdir: /nowhere/.git/worktrees/worktree")
           (format t "~&;; 1. the tools, in a mission's container~%")
           (%call-with-client sandbox root (lambda (client) (%tool-checks client root base))
                              :read-only '("tests/" ".git"))
           (format t "~&;; 2. an independent check's container (the worktree read-only)~%")
           (%call-with-client sandbox root (lambda (client) (%read-only-checks client root))
                              :writable nil)
           (format t "~&;; 3. a scripted mission with isolation \"required\"~%")
           (%mission-checks sandbox base)
           (format t "~&;; 4. the same with a cl-spec contract in the acceptance~%")
           (%contract-mission-checks sandbox base))
      (uiop:delete-directory-tree base :validate t :if-does-not-exist :ignore))
    (format t "~&~:[all checks passed~;~:*~D check~:P failed~]~%"
            (and (plusp *failures*) *failures*))
    (uiop:quit (if (zerop *failures*) 0 1))))

(handler-case (main)
  (error (condition)
    (format t "~&FAIL smoke: ~A~%" condition)
    (uiop:quit 1)))
