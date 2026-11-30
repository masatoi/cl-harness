;;;; tools/sandbox/smoke.lisp — check a sandbox image end to end.
;;;;
;;;;   [CL_HARNESS_SANDBOX_IMAGE=cl-harness-sandbox:latest] \
;;;;     ros run --load tools/sandbox/smoke.lisp
;;;;
;;;; Starts the image's stdio cl-mcp the way a mission does (src/agent/sandbox.lisp,
;;;; on a fixture worktree with tests/ and .git read-only) and checks, through the
;;;; harness's own MCP client, that cl-mcp works there and that the sandbox holds:
;;;; the tools answer, the worktree's system loads and its tests run (again in a
;;;; fresh worker), the worktree is writable and its new files are the user's,
;;;; and nothing else is — not the root file system, not the directory around the
;;;; worktree, not the protected tests/ or .git — and the network is unreachable.
;;;; Exit code: 0 when every check passes, 1 otherwise.
;;;; Design: docs/superpowers/specs/2026-11-30-sandbox-design.md §4.

(require :asdf)

(asdf:load-system "cl-harness")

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

(defun %fixture (root)
  "A worktree at ROOT: system clh-smoke, its rove tests, and a .git file."
  (%write (merge-pathnames "clh-smoke.asd" root)
          "(asdf:defsystem \"clh-smoke\" :components ((:file \"src\")))"
          "(asdf:defsystem \"clh-smoke/tests\" :depends-on (\"clh-smoke\" \"rove\")"
          "  :components ((:module \"tests\" :components ((:file \"smoke-test\")))))")
  (%write (merge-pathnames "src.lisp" root)
          "(defpackage #:clh-smoke (:use #:cl) (:export #:add))"
          "(in-package #:clh-smoke)"
          "(defun add (a b) (+ a b))")
  (%write (merge-pathnames "tests/smoke-test.lisp" root)
          "(defpackage #:clh-smoke/tests (:use #:cl #:rove))"
          "(in-package #:clh-smoke/tests)"
          "(deftest add-adds (ok (= 3 (clh-smoke:add 1 2))))")
  (%write (merge-pathnames ".git" root) "gitdir: /nowhere/.git/worktrees/worktree"))

(defun %output (&rest argv)
  (string-trim '(#\Newline #\Space)
               (uiop:run-program argv :output :string :ignore-error-status t)))

(defun %writes-p (client path)
  "What the sandbox says when it tries to write PATH, upper-cased (cl-mcp prints
in lower case): :WROTE, or the error's type."
  (string-upcase
   (%text (cl-harness/src/agent/mcp-client:call-tool
           client "repl-eval"
           (%hash "code" (format nil "(handler-case (with-open-file (s ~S :direction :output ~
:if-exists :supersede) (write-line \"x\" s) :wrote) (error (e) (type-of e)))" path)
                  "package" "CL-USER")))))

(defun %green-p (result)
  (and (equal "pass" (gethash "verdict" result))
       (eql 1 (gethash "passed" result))
       (eql 0 (gethash "failed" result))))

(defun %checks (client root base)
  (let ((root-name (uiop:native-namestring root)))
    (let ((tools (mapcar (lambda (tool) (gethash "name" tool))
                         (coerce (cl-harness/src/agent/mcp-client:list-tools client) 'list))))
      (check "tools/list names repl-eval, load-system, run-tests and pool-kill-worker"
             (every (lambda (name) (member name tools :test #'equal))
                    '("repl-eval" "load-system" "run-tests" "pool-kill-worker"))
             tools))
    (let ((text (%text (cl-harness/src/agent/mcp-client:call-tool
                        client "repl-eval" (%hash "code" "(+ 1 2)" "package" "CL-USER")))))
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
    (cl-harness/src/agent/mcp-client:call-tool
     client "repl-eval" (%hash "code" "(require :sb-bsd-sockets)" "package" "CL-USER"))
    (let ((text (%text (cl-harness/src/agent/mcp-client:call-tool
                        client "repl-eval"
                        (%hash "code" "(handler-case
    (let ((socket (make-instance 'sb-bsd-sockets:inet-socket :type :stream :protocol :tcp)))
      (sb-bsd-sockets:socket-connect socket #(1 1 1 1) 80) :connected)
  (error (e) (type-of e)))"
                               "package" "CL-USER")))))
      (check "the network is unreachable"
             (and (search "ERROR" (string-upcase text))
                  (not (search "CONNECTED" (string-upcase text))))
             text))
    (let ((text (%text (cl-harness/src/agent/mcp-client:call-tool
                        client "clhs-lookup" (%hash "query" "car")))))
      (check "clhs-lookup finds the HyperSpec (clhs is baked)"
             (let ((text (string-downcase text)))
               (and (search "car" text)
                    (not (search "failed to load" text))
                    (not (search "read-only" text))))
             text))
    (let ((result (cl-harness/src/agent/mcp-client:call-tool
                   client "load-system" (%hash "system" "clh-smoke"))))
      (check "load-system loads the worktree's system"
             (search "loaded" (string-downcase (%text result))) (%text result)))
    (let ((result (cl-harness/src/agent/mcp-client:call-tool
                   client "run-tests" (%hash "system" "clh-smoke/tests"))))
      (check "run-tests runs the worktree's tests" (%green-p result) (%text result)))
    (cl-harness/src/agent/mcp-client:call-tool client "pool-kill-worker" (%hash "reset" t))
    (let ((result (cl-harness/src/agent/mcp-client:call-tool
                   client "run-tests" (%hash "system" "clh-smoke/tests"))))
      (check "a fresh worker runs them again (the clean gate's path)" (%green-p result)
             (%text result)))))

(defun main ()
  (let* ((sandbox (cl-harness/src/agent/sandbox:sandbox-from-environment))
         (base (uiop:ensure-directory-pathname
                (uiop:xdg-data-home "cl-harness" (format nil "sandbox-smoke-~D" (get-universal-time)))))
         (root (merge-pathnames "worktree/" base))
         (name (cl-harness/src/agent/sandbox:sandbox-container-name "smoke")))
    (multiple-value-bind (info reason) (cl-harness/src/agent/sandbox:check-sandbox sandbox)
      (unless info
        (format t "~&FAIL ~A~%" reason)
        (uiop:quit 1))
      (let ((labels (gethash "labels" info)))
        (format t "~&;; image ~A (~A), cl-mcp ~A~%" (cl-harness/src/agent/sandbox:sandbox-image sandbox)
                (subseq (gethash "id" info) 0 (min 19 (length (gethash "id" info))))
                (and (hash-table-p labels) (gethash "cl-harness.cl-mcp" labels)))))
    (%fixture root)
    (let* ((argv (list* "env" (format nil "MCP_PROJECT_ROOT=~A" (uiop:native-namestring root))
                        (cl-harness/src/agent/sandbox:sandbox-stdio-command
                         sandbox root :name name :read-only '("tests/" ".git"))))
           (started (get-internal-real-time))
           (client (cl-harness/src/agent/mcp-stdio:make-stdio-mcp-client :command argv
                                                                         :request-timeout 300)))
      (unwind-protect
           (progn
             (cl-harness/src/agent/mcp-client:initialize-mcp client)
             (format t "~&;; cl-mcp answered in ~,1F s~%"
                     (/ (- (get-internal-real-time) started) internal-time-units-per-second))
             (%checks client root base))
        (cl-harness/src/agent/mcp-client:close-mcp-client client)
        (cl-harness/src/agent/sandbox:sandbox-remove sandbox name)
        (check "the container is gone after the close"
               (equal "" (%output "docker" "ps" "-a" "--filter" (format nil "name=~A" name)
                                  "--format" "{{.Names}}")))
        (uiop:delete-directory-tree base :validate t :if-does-not-exist :ignore)))
    (format t "~&~:[all checks passed~;~:*~D check~:P failed~]~%"
            (and (plusp *failures*) *failures*))
    (uiop:quit (if (zerop *failures*) 0 1))))

(handler-case (main)
  (error (condition)
    (format t "~&FAIL smoke: ~A~%" condition)
    (uiop:quit 1)))
