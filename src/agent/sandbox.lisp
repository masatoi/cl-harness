;;;; src/agent/sandbox.lisp
;;;;
;;;; The sandbox a mission's stdio cl-mcp runs in (roadmap Phase 5, U4 = B): a
;;;; docker container of an image with SBCL, cl-mcp and the project's
;;;; dependencies baked in (tools/sandbox/). No network, a read-only root and a
;;;; tmpfs /tmp; the worktree is the one writable place, with its protected
;;;; paths and .git read-only on top; memory, CPUs and processes are limited.
;;;; This file builds the docker argv, checks that docker and the image are
;;;; there, and orders the isolation levels a mission spec asks for.
;;;; Design: docs/superpowers/specs/2026-11-30-sandbox-design.md.

(defpackage #:cl-harness/src/agent/sandbox
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:export #:+default-sandbox-image+
           #:+sandbox-entry-point+
           #:+sandbox-passthrough-variables+
           #:+isolation-levels+
           #:stricter-isolation
           #:sandbox
           #:make-sandbox
           #:sandbox-image
           #:sandbox-memory
           #:sandbox-cpus
           #:sandbox-pids
           #:sandbox-tmp-size
           #:sandbox-docker
           #:sandbox-user
           #:sandbox-from-environment
           #:sandbox-container-name
           #:sandbox-stdio-command
           #:sandbox-remove
           #:check-sandbox
           #:sandbox-record))

(in-package #:cl-harness/src/agent/sandbox)

(alexandria:define-constant +default-sandbox-image+ "cl-harness-sandbox:latest"
  :test #'string=
  :documentation "The tag tools/sandbox/build.sh gives the image it builds last.")

(alexandria:define-constant +sandbox-entry-point+ "/opt/clh/bin/cl-mcp-stdio"
  :test #'string=
  :documentation "The image's stdio cl-mcp server (tools/sandbox/cl-mcp-stdio): bare
SBCL loads the baked cl-mcp and serves JSON-RPC on stdin and stdout.")

(alexandria:define-constant +sandbox-passthrough-variables+
    '("MCP_PROJECT_ROOT" "MCP_ENABLE_TOOL_GROUPS" "MCP_LOG_LEVEL")
  :test #'equal
  :documentation "cl-mcp's environment variables a sandboxed server takes from the
docker client's environment (docker run -e NAME, no value): the env NAME=value
wrappers the harness puts before a stdio command reach the container this way.
Not CL_SOURCE_REGISTRY: its host paths do not exist in the image.")

(alexandria:define-constant +isolation-levels+ '(:none :preferred :required)
  :test #'equal
  :documentation "A mission spec's isolation, weakest first. :none runs cl-mcp on the
host; :preferred in the sandbox when docker and its image are there, on the host
(and the report says why) when not; :required in the sandbox or not at all.")

(defun stricter-isolation (a b)
  "The stricter of the isolation levels A and B (members of +ISOLATION-LEVELS+;
NIL has no say)."
  (cond ((null a) b)
        ((null b) a)
        ((> (position a +isolation-levels+) (position b +isolation-levels+)) a)
        (t b)))

(defstruct (sandbox (:conc-name sandbox-))
  "How a mission's stdio cl-mcp is confined. IMAGE is the docker image with SBCL,
cl-mcp and the project's dependencies baked in. MEMORY (docker's --memory, the
swap limit too), CPUS and PIDS are the container's limits. TMP-SIZE bounds its
/tmp, a tmpfs that holds the FASLs of the worktree's code and cl-mcp's caches.
DOCKER is the client program. USER is the uid:gid the container's processes run
as; NIL means this process's, so the files they make in the worktree are the
user's."
  (image +default-sandbox-image+ :type string)
  (memory "4g" :type string)
  (cpus "4" :type string)
  (pids 512 :type (integer 1))
  (tmp-size "1g" :type string)
  (docker "docker" :type string)
  (user nil :type (or null string)))

(defun sandbox-from-environment (&key (getenv #'uiop:getenv))
  "A SANDBOX from CL_HARNESS_SANDBOX_IMAGE, CL_HARNESS_SANDBOX_MEMORY,
CL_HARNESS_SANDBOX_CPUS and CL_HARNESS_SANDBOX_PIDS, read with GETENV (a function
of a variable's name); one that is unset or empty keeps its default."
  (flet ((value (name)
           (let ((value (funcall getenv name)))
             (and value (plusp (length value)) value))))
    (let ((image (value "CL_HARNESS_SANDBOX_IMAGE"))
          (memory (value "CL_HARNESS_SANDBOX_MEMORY"))
          (cpus (value "CL_HARNESS_SANDBOX_CPUS"))
          (pids (value "CL_HARNESS_SANDBOX_PIDS")))
      (apply #'make-sandbox
             (append (and image (list :image image))
                     (and memory (list :memory memory))
                     (and cpus (list :cpus cpus))
                     (and pids
                          (let ((count (handler-case (parse-integer pids)
                                         (error () nil))))
                            (unless (and count (plusp count))
                              (error "CL_HARNESS_SANDBOX_PIDS must be a positive integer, ~
not ~S" pids))
                            (list :pids count))))))))

(defun %name-char-p (char)
  "True for the characters a docker container name may hold anywhere."
  (or (char<= #\a char #\z) (char<= #\A char #\Z) (char<= #\0 char #\9) (find char "_.-")))

(defun sandbox-container-name (label)
  "A fresh docker container name for a sandbox of LABEL (a mission id):
clh-<LABEL, cut to 40 characters, each one docker does not allow a hyphen>-<8
random hexadecimal digits>."
  (let ((clean (map 'string (lambda (char) (if (%name-char-p char) char #\-)) label)))
    (format nil "clh-~A-~(~8,'0X~)" (subseq clean 0 (min 40 (length clean)))
            (random #x100000000 (make-random-state t)))))

(defun %current-user ()
  "uid:gid of this process, from id(1)."
  (flet ((id (flag)
           (string-trim '(#\Newline #\Space)
                        (uiop:run-program (list "id" flag) :output :string))))
    (format nil "~A:~A" (id "-u") (id "-g"))))

(defun %without-slash (namestring)
  "NAMESTRING without a trailing / (but / itself)."
  (if (and (> (length namestring) 1)
           (char= #\/ (char namestring (1- (length namestring)))))
      (subseq namestring 0 (1- (length namestring)))
      namestring))

(defun %csv-field (field)
  "FIELD as one field of docker's --mount value, which docker reads as CSV: in
double quotes, its own doubled, when it holds a comma or a double quote."
  (if (find-if (lambda (char) (find char ",\"")) field)
      (with-output-to-string (out)
        (write-char #\" out)
        (loop for char across field
              do (when (char= char #\") (write-char #\" out))
                 (write-char char out))
        (write-char #\" out))
      field))

(defun %bind (path read-only-p)
  "docker's --mount value that binds PATH (a native namestring) at the same path."
  (format nil "type=bind,~A,~A~:[~;,readonly~]"
          (%csv-field (format nil "src=~A" path)) (%csv-field (format nil "dst=~A" path))
          read-only-p))

(defun %read-only-target (path root)
  "Where to mount PATH (absolute, or relative to ROOT) read-only: a native
namestring under ROOT's own (no trailing /) when PATH exists and its truename is
inside ROOT's, else NIL. Nothing outside the worktree is mounted, not even
read-only, and neither .. nor a symlink can lead there."
  (let ((truename (probe-file (uiop:merge-pathnames* (uiop:parse-unix-namestring path) root)))
        (root-truename (probe-file root)))
    (when (and truename root-truename
               (uiop:subpathp truename root-truename)
               (not (uiop:pathname-equal truename root-truename)))
      (%without-slash
       (concatenate 'string (uiop:native-namestring root)
                    (uiop:native-namestring (uiop:enough-pathname truename root-truename)))))))

(defun sandbox-stdio-command (sandbox worktree &key name read-only labels (writable t))
  "(values ARGV MOUNTED). ARGV runs the image's stdio cl-mcp (+SANDBOX-ENTRY-POINT+)
in a fresh container of SANDBOX, named NAME when given. WORKTREE (a directory) is
mounted at its own path, writable unless WRITABLE is NIL (an independent check's
container must not change what it checks). Each path of READ-ONLY (absolute, or
relative to WORKTREE: a mission's protected directories, the worktree's .git)
that exists inside WORKTREE is mounted read-only over it; MOUNTED lists those, as
READ-ONLY gives them. The rest of the file system is read-only, /tmp a tmpfs,
and there is no network; SANDBOX's limits hold. cl-mcp's variables
(+SANDBOX-PASSTHROUGH-VARIABLES+) pass on from the client's environment, so an
env NAME=value wrapper before ARGV reaches the server. LABELS, \"key=value\"
strings, label the container after cl-harness.sandbox=1."
  (let* ((root (uiop:ensure-directory-pathname worktree))
         (root-name (%without-slash (uiop:native-namestring root)))
         (mounted '())
         (read-only-mounts
           (loop for path in read-only
                 for target = (%read-only-target path root)
                 when target
                   do (push path mounted)
                   and append (list "--mount" (%bind target t)))))
    (values
     (append
      (list (sandbox-docker sandbox) "run" "-i" "--rm" "--init")
      (and name (list "--name" name))
      (list "--label" "cl-harness.sandbox=1")
      (loop for label in labels append (list "--label" label))
      (list "--network" "none"
            "--read-only"
            "--tmpfs" (format nil "/tmp:rw,noexec,nosuid,nodev,size=~A" (sandbox-tmp-size sandbox))
            "--memory" (sandbox-memory sandbox)
            "--memory-swap" (sandbox-memory sandbox)
            "--cpus" (sandbox-cpus sandbox)
            "--pids-limit" (princ-to-string (sandbox-pids sandbox))
            "--cap-drop" "ALL"
            "--security-opt" "no-new-privileges"
            "--user" (or (sandbox-user sandbox) (%current-user))
            "--log-driver" "none")
      (loop for variable in +sandbox-passthrough-variables+ append (list "-e" variable))
      (list "--mount" (%bind root-name (not writable)))
      read-only-mounts
      (list "-w" root-name (sandbox-image sandbox) +sandbox-entry-point+))
     (nreverse mounted))))

(defun %run (argv)
  "(values OUTPUT ERROR-OUTPUT EXIT-CODE) of ARGV; 127 when it cannot be run."
  (handler-case
      (multiple-value-bind (output error-output code)
          (uiop:run-program argv :output :string :error-output :string
                                 :ignore-error-status t)
        (values output error-output code))
    (error (condition)
      (values "" (princ-to-string condition) 127))))

(defun sandbox-remove (sandbox name &key (run #'%run))
  "Remove SANDBOX's container NAME, running or not (docker rm -f), through RUN
(ARGV → output, error output, exit code). A container already gone is no error."
  (funcall run (list (sandbox-docker sandbox) "rm" "-f" name))
  nil)

(defun %first-line (text)
  (let ((text (string-trim '(#\Newline #\Space #\Return) (or text ""))))
    (subseq text 0 (or (position #\Newline text) (length text)))))

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun check-sandbox (sandbox &key (run #'%run))
  "(values INFO REASON). INFO, when docker answers and has SANDBOX's image, is an
EQUAL table of the image's \"id\" and \"labels\" (a table, or NIL). Otherwise
INFO is NIL and REASON says what is missing. RUN runs an argv (→ output, error
output, exit code; 127 when the program cannot be run)."
  (multiple-value-bind (output error-output code)
      (funcall run (list (sandbox-docker sandbox) "image" "inspect" (sandbox-image sandbox)))
    (cond ((eql code 127)
           (values nil (format nil "docker cannot be run: ~A" (%first-line error-output))))
          ((not (eql code 0))
           (values nil (format nil "docker image ~A is not available: ~A"
                               (sandbox-image sandbox) (%first-line error-output))))
          (t
           (let* ((parsed (handler-case (parse-json output) (error () nil)))
                  (image (and (consp parsed) (first parsed))))
             (if (hash-table-p image)
                 (let ((config (gethash "Config" image)))
                   (values (%hash "id" (gethash "Id" image)
                                  "labels" (and (hash-table-p config)
                                                (gethash "Labels" config)))
                           nil))
                 (values nil (format nil "docker image inspect ~A said nothing usable"
                                     (sandbox-image sandbox)))))))))

(defun sandbox-record (sandbox info)
  "What a report states of SANDBOX: its image (with INFO's id and the cl-mcp the
image was baked with, its cl-harness.cl-mcp label), its network and its limits;
an EQUAL hash-table. INFO is CHECK-SANDBOX's, or NIL."
  (let ((labels (and info (gethash "labels" info))))
    (%hash "image" (sandbox-image sandbox)
           "image_id" (and info (gethash "id" info))
           "cl_mcp" (and (hash-table-p labels) (gethash "cl-harness.cl-mcp" labels))
           "network" "none"
           "memory" (sandbox-memory sandbox)
           "cpus" (sandbox-cpus sandbox)
           "pids" (sandbox-pids sandbox))))
