;;;; tools/compat/capture-golden.lisp — capture golden cl-mcp responses.
;;;;
;;;; Replays the compat scenarios (tests/compat/scenarios.lisp) against a real
;;;; cl-mcp stdio subprocess pinned to CLH_CL_MCP_DIR (and CLH_CL_SPEC_DIR) and
;;;; writes each raw JSON-RPC response, normalized (no personal paths, stable
;;;; object ids), to tests/compat/golden/<label>/<suite>/NN-<name>.json.
;;;;
;;;; env: CLH_CL_MCP_DIR (required), CLH_CL_SPEC_DIR, CLH_GOLDEN_LABEL (default:
;;;;      the first 7 hex digits of CLH_CL_MCP_DIR/.snapshot-commit),
;;;;      CLH_GOLDEN_SUITES (default "base,spec").
;;;; Run standalone:  ros run --load tools/compat/capture-golden.lisp

(require :asdf)
(asdf:load-system :cl-harness)
(asdf:load-system "cl-harness/tests/compat/scenarios")

(defpackage #:clh-capture-golden
  (:use #:cl)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:suite-scenarios
                #:suite-environment
                #:scenario-file-name
                #:prepare-sandbox
                #:replay-suite
                #:normalize-raw
                #:golden-root)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-build-request
                #:mcp-build-notification
                #:transport-send-request
                #:transport-close)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:make-stdio-mcp-transport
                #:pinned-stdio-command))

(in-package #:clh-capture-golden)

(setf sb-ext:*invoke-debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&capture-golden: fatal: ~A~%" condition)
        (uiop:quit 3)))

(defun env (name &optional (default nil default-p))
  (or (uiop:getenvp name)
      (if default-p default (uiop:die 2 "capture-golden: ~A is required" name))))

(defparameter *cl-mcp-dir* (uiop:ensure-directory-pathname (env "CLH_CL_MCP_DIR")))

(defparameter *cl-spec-dir*
  (let ((d (env "CLH_CL_SPEC_DIR" nil))) (and d (uiop:ensure-directory-pathname d))))

(defun snapshot-commit (dir)
  (let ((file (and dir (merge-pathnames ".snapshot-commit" dir))))
    (and file (probe-file file)
         (string-trim '(#\Space #\Newline) (uiop:read-file-string file)))))

(defparameter *label*
  (or (env "CLH_GOLDEN_LABEL" nil)
      (let ((sha (snapshot-commit *cl-mcp-dir*)))
        (if sha (subseq sha 0 7) (uiop:die 2 "capture-golden: set CLH_GOLDEN_LABEL")))))

(defparameter *suites*
  (mapcar (lambda (s) (intern (string-upcase (string-trim " " s)) :keyword))
          (uiop:split-string (env "CLH_GOLDEN_SUITES" "base,spec") :separator ",")))

(defun replacements (sandbox)
  "Most specific first: sandbox, pinned trees, this checkout, then $HOME."
  (remove nil
          (list (cons (uiop:native-namestring sandbox) "$ROOT")
                (cons (uiop:native-namestring (truename sandbox)) "$ROOT")
                (cons (uiop:native-namestring *cl-mcp-dir*) "$CL_MCP")
                (and *cl-spec-dir* (cons (uiop:native-namestring *cl-spec-dir*) "$CL_SPEC"))
                (cons (uiop:native-namestring (asdf:system-source-directory "cl-harness"))
                      "$CL_HARNESS")
                (cons (uiop:native-namestring (user-homedir-pathname)) "$HOME/"))))

(defun capture-suite (suite)
  (let* ((work (uiop:ensure-directory-pathname
                (format nil "~Aclh-golden-~A-~(~A~)/" (uiop:native-namestring
                                                      (uiop:temporary-directory))
                        (get-universal-time) suite)))
         (sandbox (prepare-sandbox suite (merge-pathnames "sandbox/" work)))
         (out-dir (merge-pathnames (format nil "~A/~(~A~)/" *label* suite) (golden-root)))
         (id 0))
    (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring sandbox) 1)
    (uiop:delete-directory-tree out-dir :validate t :if-does-not-exist :ignore)
    (ensure-directories-exist out-dir)
    (let ((transport (make-stdio-mcp-transport
                      :command (pinned-stdio-command
                                (remove nil (list *cl-mcp-dir* *cl-spec-dir*))
                                :environment (suite-environment suite))
                      :request-timeout 600)))
      (unwind-protect
           (let ((responses
                   (replay-suite suite
                              (lambda (method params)
                                (transport-send-request
                                 transport (mcp-build-request (incf id) method :params params)))
                              sandbox
                              :after-initialize
                              (lambda ()
                                (transport-send-request
                                 transport (mcp-build-notification
                                            "notifications/initialized"))))))
             (loop for scenario in (suite-scenarios suite)
                   for index from 1
                   for (nil . raw) in responses
                   do (let ((text (normalize-raw raw (replacements sandbox))))
                        (when (or (search (uiop:native-namestring (user-homedir-pathname)) text)
                                  (search (uiop:native-namestring work) text))
                          (format *error-output* "~&;; WARNING ~A keeps an absolute path~%"
                                  (scenario-file-name index scenario)))
                        (with-open-file (s (merge-pathnames (scenario-file-name index scenario)
                                                            out-dir)
                                           :direction :output :if-exists :supersede)
                          (write-string text s)
                          (terpri s))))
             (format t "~&;; ~(~A~): ~D responses -> ~A~%" suite (length responses)
                     (uiop:native-namestring out-dir)))
        (transport-close transport)
        (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)))))

(defun main ()
  (dolist (suite *suites*) (capture-suite suite))
  (let ((manifest (merge-pathnames (format nil "~A/manifest.json" *label*) (golden-root))))
    (with-open-file (s manifest :direction :output :if-exists :supersede)
      (yason:encode (alexandria:plist-hash-table
                     (list "label" *label*
                           "cl_mcp_commit" (or (snapshot-commit *cl-mcp-dir*) :null)
                           "cl_spec_commit" (or (snapshot-commit *cl-spec-dir*) :null)
                           "suites" (mapcar (lambda (s) (string-downcase (symbol-name s)))
                                            *suites*)
                           "captured_at" (local-time:format-timestring
                                          nil (local-time:now)
                                          :format local-time:+iso-8601-date-format+))
                     :test #'equal)
                    s)
      (terpri s)))
  (uiop:quit 0))

(main)
