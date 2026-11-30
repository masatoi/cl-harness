;;;; tests/agent/sandbox-test.lisp
;;;;
;;;; Tests for src/agent/sandbox.lisp: the docker argv of a sandboxed stdio
;;;; cl-mcp, the check that docker and the image are there, and the isolation
;;;; levels. docker itself never runs here: the checks take a fake runner.

(defpackage #:cl-harness/tests/agent/sandbox-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/sandbox
                #:+sandbox-entry-point+
                #:stricter-isolation
                #:make-sandbox
                #:sandbox-image
                #:sandbox-memory
                #:sandbox-cpus
                #:sandbox-pids
                #:sandbox-from-environment
                #:sandbox-container-name
                #:sandbox-stdio-command
                #:sandbox-remove
                #:check-sandbox
                #:sandbox-record))

(in-package #:cl-harness/tests/agent/sandbox-test)

(defun %getenv (&rest plist)
  (lambda (name) (getf plist (intern name :keyword))))

(defun %after (argv flag)
  "The argument after the first FLAG in ARGV."
  (second (member flag argv :test #'equal)))

(defun %all-after (argv flag)
  "Every argument that follows FLAG in ARGV."
  (loop for (head next) on argv when (equal head flag) collect next))

(defmacro with-worktree ((root) &body body)
  "Run BODY with ROOT a fresh directory holding tests/a-test.lisp and a .git file."
  `(let ((,root (uiop:ensure-directory-pathname
                 (merge-pathnames (format nil "clh-sandbox-test-~36R/" (random (expt 36 8)))
                                  (uiop:temporary-directory)))))
     (unwind-protect
          (progn
            (ensure-directories-exist (merge-pathnames "tests/" ,root))
            (with-open-file (out (merge-pathnames "tests/a-test.lisp" ,root) :direction :output)
              (write-line "(in-package :cl-user)" out))
            (with-open-file (out (merge-pathnames ".git" ,root) :direction :output)
              (write-line "gitdir: /elsewhere/.git/worktrees/worktree" out))
            ,@body)
       (uiop:delete-directory-tree ,root :validate t :if-does-not-exist :ignore))))

(deftest stricter-isolation-takes-the-stronger-level
  (ok (eq :required (stricter-isolation :preferred :required)))
  (ok (eq :required (stricter-isolation :required :none)))
  (ok (eq :preferred (stricter-isolation :none :preferred)))
  (ok (eq :none (stricter-isolation :none nil)))
  (ok (eq :preferred (stricter-isolation nil :preferred))))

(deftest a-sandbox-from-the-environment-keeps-the-defaults-it-is-not-given
  (let ((default (sandbox-from-environment :getenv (%getenv))))
    (ok (equal "cl-harness-sandbox:latest" (sandbox-image default)))
    (ok (equal "4g" (sandbox-memory default)))
    (ok (equal "4" (sandbox-cpus default)))
    (ok (eql 512 (sandbox-pids default))))
  (let ((given (sandbox-from-environment
                :getenv (%getenv :|CL_HARNESS_SANDBOX_IMAGE| "clh:test"
                                 :|CL_HARNESS_SANDBOX_MEMORY| "2g"
                                 :|CL_HARNESS_SANDBOX_CPUS| ""
                                 :|CL_HARNESS_SANDBOX_PIDS| "128"))))
    (ok (equal "clh:test" (sandbox-image given)))
    (ok (equal "2g" (sandbox-memory given)))
    (ok (equal "4" (sandbox-cpus given)) "an empty variable keeps the default")
    (ok (eql 128 (sandbox-pids given))))
  (ok (handler-case (progn (sandbox-from-environment
                            :getenv (%getenv :|CL_HARNESS_SANDBOX_PIDS| "many"))
                           nil)
        (error () t))
      "a process limit that is not a positive integer is refused"))

(deftest a-container-name-is-docker-safe-and-fresh
  (let ((name (sandbox-container-name "fix-a")))
    (ok (eql 0 (search "clh-fix-a-" name)))
    (ok (every (lambda (char) (or (alphanumericp char) (find char "_.-"))) name)))
  (let ((name (sandbox-container-name "ä b/c")))
    (ok (every (lambda (char) (or (char<= #\a (char-downcase char) #\z) (digit-char-p char)
                                  (find char "_.-")))
               name)
        "only ASCII letters, digits and _.- survive"))
  (ok (<= (length (sandbox-container-name (make-string 100 :initial-element #\a))) 53))
  (ok (string/= (sandbox-container-name "x") (sandbox-container-name "x"))))

(deftest the-stdio-command-confines-cl-mcp-to-the-worktree
  (with-worktree (root)
    (multiple-value-bind (argv mounted)
        (sandbox-stdio-command (make-sandbox :image "clh:test" :user "1000:1000")
                               root
                               :name "clh-fix-a-0000"
                               :read-only (list "tests/" ".git" "missing/" "/etc/" "../")
                               :labels '("cl-harness.mission=fix-a"))
      (let ((root-name (string-right-trim "/" (uiop:native-namestring root)))
            (mounts (%all-after argv "--mount")))
        (ok (equal '("tests/" ".git") mounted)
            "what is missing, or outside the worktree, is not mounted at all")
        (ok (equal '("docker" "run" "-i" "--rm" "--init") (subseq argv 0 5)))
        (ok (equal "clh-fix-a-0000" (%after argv "--name")))
        (ok (equal '("cl-harness.sandbox=1" "cl-harness.mission=fix-a")
                   (%all-after argv "--label")))
        (ok (equal "none" (%after argv "--network")))
        (ok (member "--read-only" argv :test #'equal))
        (ok (search "size=1g" (%after argv "--tmpfs")))
        (ok (equal "4g" (%after argv "--memory")))
        (ok (equal "4g" (%after argv "--memory-swap")) "no swap beyond the memory limit")
        (ok (equal "4" (%after argv "--cpus")))
        (ok (equal "512" (%after argv "--pids-limit")))
        (ok (equal "ALL" (%after argv "--cap-drop")))
        (ok (equal "no-new-privileges" (%after argv "--security-opt")))
        (ok (equal "1000:1000" (%after argv "--user")))
        (ok (equal '("MCP_PROJECT_ROOT" "MCP_ENABLE_TOOL_GROUPS" "MCP_LOG_LEVEL")
                   (%all-after argv "-e"))
            "cl-mcp's variables pass on from the client's environment, without a value")
        (ok (equal (list (format nil "type=bind,src=~A,dst=~:*~A" root-name)
                         (format nil "type=bind,src=~A/tests,dst=~:*~A/tests,readonly" root-name)
                         (format nil "type=bind,src=~A/.git,dst=~:*~A/.git,readonly" root-name))
                   mounts)
            "the worktree is writable at its own path; what exists of READ-ONLY inside it is not")
        (ok (equal root-name (%after argv "-w")))
        (ok (equal (list "clh:test" +sandbox-entry-point+) (last argv 2)))))))

(deftest a-checking-container-sees-the-whole-worktree-read-only
  (with-worktree (root)
    (let ((root-name (string-right-trim "/" (uiop:native-namestring root)))
          (argv (sandbox-stdio-command (make-sandbox :user "1:1") root :writable nil)))
      (ok (equal (list (format nil "type=bind,src=~A,dst=~:*~A,readonly" root-name))
                 (%all-after argv "--mount"))
          "the independent check's container cannot change what it checks"))))

(deftest a-mount-of-a-path-with-a-comma-is-quoted
  (let ((root (uiop:ensure-directory-pathname
               (merge-pathnames (format nil "clh-sandbox,~36R/" (random (expt 36 8)))
                                (uiop:temporary-directory)))))
    (unwind-protect
         (let ((name (string-right-trim "/" (uiop:native-namestring
                                              (ensure-directories-exist root))))
               (argv (sandbox-stdio-command (make-sandbox :user "1:1") root)))
           (ok (equal (format nil "type=bind,\"src=~A\",\"dst=~:*~A\"" name)
                      (%after argv "--mount"))))
      (uiop:delete-directory-tree root :validate t :if-does-not-exist :ignore))))

(deftest check-sandbox-reads-the-image-id-and-labels
  (let* ((calls '())
         (run (lambda (argv)
                (push argv calls)
                (values "[{\"Id\":\"sha256:abc\",\"Config\":{\"Labels\":
{\"cl-harness.sandbox\":\"1\",\"cl-harness.cl-mcp\":\"ffb8a96\"}}}]" "" 0))))
    (multiple-value-bind (info reason) (check-sandbox (make-sandbox :image "clh:test") :run run)
      (ok (null reason))
      (ok (equal "sha256:abc" (gethash "id" info)))
      (ok (equal "ffb8a96" (gethash "cl-harness.cl-mcp" (gethash "labels" info))))
      (ok (equal '(("docker" "image" "inspect" "clh:test")) calls)))))

(deftest check-sandbox-says-what-is-missing
  (multiple-value-bind (info reason)
      (check-sandbox (make-sandbox :image "clh:none")
                     :run (lambda (argv)
                            (declare (ignore argv))
                            (values "" (format nil "Error response from daemon: No such image: ~
clh:none~%") 1)))
    (ok (null info))
    (ok (search "docker image clh:none is not available: Error response from daemon: No such image"
                reason)))
  (multiple-value-bind (info reason)
      (check-sandbox (make-sandbox)
                     :run (lambda (argv)
                            (declare (ignore argv))
                            (values "" "Couldn't execute \"docker\": No such file or directory" 127)))
    (ok (null info))
    (ok (search "docker cannot be run" reason)))
  (multiple-value-bind (info reason)
      (check-sandbox (make-sandbox)
                     :run (lambda (argv) (declare (ignore argv)) (values "[]" "" 0)))
    (ok (null info))
    (ok (search "said nothing" reason))))

(deftest sandbox-remove-forces-the-container-out
  (let ((calls '()))
    (sandbox-remove (make-sandbox :docker "/usr/bin/docker") "clh-x-1"
                    :run (lambda (argv) (push argv calls) (values "" "No such container" 1)))
    (ok (equal '(("/usr/bin/docker" "rm" "-f" "clh-x-1")) calls)
        "a container that is already gone is no error")))

(deftest a-sandbox-record-states-the-image-and-the-limits
  (let ((labels (make-hash-table :test #'equal))
        (info (make-hash-table :test #'equal)))
    (setf (gethash "cl-harness.cl-mcp" labels) "ffb8a96"
          (gethash "id" info) "sha256:abc"
          (gethash "labels" info) labels)
    (let ((record (sandbox-record (make-sandbox :image "clh:test" :pids 64) info)))
      (ok (equal "clh:test" (gethash "image" record)))
      (ok (equal "sha256:abc" (gethash "image_id" record)))
      (ok (equal "ffb8a96" (gethash "cl_mcp" record)))
      (ok (equal "none" (gethash "network" record)))
      (ok (equal "4g" (gethash "memory" record)))
      (ok (equal "4" (gethash "cpus" record)))
      (ok (eql 64 (gethash "pids" record))))))
