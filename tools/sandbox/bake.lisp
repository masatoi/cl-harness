;;;; tools/sandbox/bake.lisp — compile the sandbox image's systems at build time.
;;;;
;;;; The Dockerfile runs this three times with bare SBCL, by CLH_BAKE_MODE:
;;;;
;;;;   bake     load each system of /opt/clh/etc/systems.txt, so its FASLs (and its
;;;;            dependencies') land in /opt/clh/fasl/ (ASDF_OUTPUT_TRANSLATIONS),
;;;;            which a running sandbox reads but cannot write
;;;;   warm-up  drive the image's stdio cl-mcp through what a mission's agent does,
;;;;            so that what cl-mcp loads only on first use is compiled too
;;;;   check    fail the build if a fresh image would still compile one of them

(require :asdf)
(require :sb-posix)

(defpackage #:clh-sandbox-bake
  (:use #:cl))

(in-package #:clh-sandbox-bake)

(defun %systems ()
  "The systems of /opt/clh/etc/systems.txt (tools/sandbox/collect.lisp)."
  (with-open-file (in "/opt/clh/etc/systems.txt")
    (loop for line = (read-line in nil)
          while line
          for name = (string-trim '(#\Space #\Tab #\Return) line)
          unless (string= name "")
            collect name)))

(defun %left-to-compile (name)
  "What a fresh image would still compile to load the system NAME: the actions
of its load plan that produce files (cl-mcp's worker bootstrap asks the same)."
  (asdf/session:with-asdf-session ()
    (loop for (operation . component)
            in (asdf/plan:plan-actions
                (asdf:make-plan nil 'asdf:load-op (asdf:find-system name)))
          when (asdf:output-files operation component)
            collect (format nil "~A" component))))

(defun %write (path &rest lines)
  (with-open-file (out (ensure-directories-exist path) :direction :output :if-exists :supersede)
    (dolist (line lines)
      (write-line line out))))

(defun %request (process id method params)
  "Send PROCESS (the stdio server) the request ID; return its response line, or
signal when it is an error. A request without ID is a notification."
  (let ((in (uiop:process-info-input process))
        (out (uiop:process-info-output process)))
    (format in "{\"jsonrpc\":\"2.0\",~@[\"id\":~D,~]\"method\":~S,\"params\":~A}~%"
            id method params)
    (force-output in)
    (when id
      (loop for line = (read-line out nil nil)
            do (unless line
                 (error "cl-mcp closed its output before answering ~A" method))
               ;; the id may come last in the object: "id":1} as well as "id":1,
               (when (or (search (format nil "\"id\":~D," id) line)
                         (search (format nil "\"id\":~D}" id) line))
                 (when (or (search "\"isError\":true" line)
                           (search "\"error\":{" line))
                   (error "~A failed: ~A" method (subseq line 0 (min 600 (length line)))))
                 (return line))))))

(defun %warm-up ()
  "Drive the image's stdio cl-mcp — the entry point a mission starts — through
what a mission's agent does: start a worker, load a system and run its rove
tests, look up the HyperSpec, list contracts. Whatever cl-mcp or its worker
loads only on first use (the worker's system, a tool group's provider, rove's
reporters) is compiled now, while /opt/clh/ is writable; a running sandbox could
not. The Dockerfile sets MCP_PROJECT_ROOT and MCP_ENABLE_TOOL_GROUPS for it."
  (let ((root "/tmp/clh-bake/"))
    (%write (format nil "~Aclh-bake.asd" root)
            "(asdf:defsystem \"clh-bake\" :components ((:file \"src\")))"
            "(asdf:defsystem \"clh-bake/tests\" :depends-on (\"clh-bake\" \"rove\")"
            "  :components ((:module \"tests\" :components ((:file \"bake-test\")))))")
    (%write (format nil "~Asrc.lisp" root)
            "(defpackage #:clh-bake (:use #:cl) (:export #:add))"
            "(in-package #:clh-bake)"
            "(defun add (a b) (+ a b))")
    (%write (format nil "~Atests/bake-test.lisp" root)
            "(defpackage #:clh-bake/tests (:use #:cl #:rove))"
            "(in-package #:clh-bake/tests)"
            "(deftest add-adds (ok (= 3 (clh-bake:add 1 2))))")
    (let ((process (uiop:launch-program '("/opt/clh/bin/cl-mcp-stdio")
                                        :input :stream :output :stream
                                        :error-output :interactive)))
      (unwind-protect
           (sb-ext:with-timeout 900
             (%request process 1 "initialize"
                       "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{},\"clientInfo\":{\"name\":\"clh-bake\",\"version\":\"1\"}}")
             (%request process nil "notifications/initialized" "{}")
             (loop for (id tool arguments) in
                   '((2 "repl-eval" "{\"code\":\"(+ 1 2)\",\"package\":\"CL-USER\"}")
                     (3 "load-system" "{\"system\":\"clh-bake\"}")
                     (4 "run-tests" "{\"system\":\"clh-bake/tests\"}")
                     (5 "clhs-lookup" "{\"query\":\"car\"}")
                     (6 "spec-list" "{}"))
                   do (format *error-output* "~&;; warm-up: ~A~%" tool)
                      (%request process id "tools/call"
                                (format nil "{\"name\":~S,\"arguments\":~A}" tool arguments))))
        (close (uiop:process-info-input process))
        (uiop:wait-process process)))))

(defun main ()
  (let ((systems (%systems))
        (mode (or (uiop:getenv "CLH_BAKE_MODE") "bake")))
    (cond
      ((string= mode "check")
       (let ((left (remove-duplicates (loop for name in systems
                                            append (%left-to-compile name))
                                      :test #'string=)))
         (when left
           (format *error-output* "~&bake: a fresh image would still compile ~D file~:P: ~
~{~A~^, ~}~%" (length left) left)
           (uiop:quit 1))
         (format *error-output* "~&;; bake check: nothing left to compile for ~D system~:P~%"
                 (length systems))))
      ((string= mode "warm-up")
       (%warm-up)
       (format *error-output* "~&;; warm-up: done~%"))
      (t
       (dolist (name systems)
         (format *error-output* "~&;; baking ~A~%" name)
         (asdf:load-system name))))))

(handler-case (progn (main) (uiop:quit 0))
  (error (condition)
    (format *error-output* "~&bake: ~A~%" condition)
    (uiop:quit 1)))
