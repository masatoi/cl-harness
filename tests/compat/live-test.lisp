;;;; tests/compat/live-test.lisp
;;;;
;;;; Live compat suite: replays the compat scenarios against a REAL cl-mcp
;;;; subprocess and runs the same expectations as the golden suite. This is
;;;; what cl-harness CI and cl-mcp's own CI run (tools/compat/run-live.lisp)
;;;; to learn, before release, whether a cl-mcp change breaks a derivation
;;;; cl-harness relies on. Run it from a standalone process: inside a cl-mcp
;;;; worker the pool is disabled and pool-kill-worker is a no-op.
;;;;
;;;; Which cl-mcp (highest priority first):
;;;;   CL_HARNESS_COMPAT_MCP_COMMAND  whitespace-separated argv
;;;;   CL_HARNESS_COMPAT_CL_MCP_DIR   a cl-mcp source tree, pinned for the
;;;;                                  server and its workers; with
;;;;                                  CL_HARNESS_COMPAT_CL_SPEC_DIR for cl-spec
;;;;   otherwise                      whatever cl-mcp ASDF finds
;;;; CL_HARNESS_COMPAT_SKIP_SPEC=1 skips the cl-spec suite.

(defpackage #:cl-harness/tests/compat/live-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:suite-environment
                #:prepare-sandbox
                #:replay-suite)
  (:import-from #:cl-harness/tests/compat/expectations
                #:check-base
                #:check-spec)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-build-request
                #:mcp-build-notification
                #:transport-send-request
                #:transport-close)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:make-stdio-mcp-transport
                #:pinned-stdio-command
                #:*default-stdio-command*)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json))

(in-package #:cl-harness/tests/compat/live-test)

(defun %command (suite)
  "The argv that starts the cl-mcp under test, with SUITE's environment."
  (let ((explicit (uiop:getenvp "CL_HARNESS_COMPAT_MCP_COMMAND"))
        (dirs (remove nil (list (uiop:getenvp "CL_HARNESS_COMPAT_CL_MCP_DIR")
                                (uiop:getenvp "CL_HARNESS_COMPAT_CL_SPEC_DIR"))))
        (environment (suite-environment suite)))
    (cond
      (explicit
       (append (when environment (cons "env" environment))
               (remove "" (uiop:split-string explicit :separator '(#\Space #\Tab))
                       :test #'equal)))
      (dirs (pinned-stdio-command dirs :environment environment))
      (t (append (when environment (cons "env" environment)) *default-stdio-command*)))))

(defun %live-provider (suite)
  "Replay SUITE once against a fresh cl-mcp and return a provider over the
parsed responses."
  (let* ((work (uiop:ensure-directory-pathname
                (format nil "~Aclh-compat-live-~A-~(~A~)/"
                        (uiop:native-namestring (uiop:temporary-directory))
                        (get-universal-time) suite)))
         (sandbox (prepare-sandbox suite (merge-pathnames "sandbox/" work)))
         (id 0))
    (sb-posix:setenv "MCP_PROJECT_ROOT" (uiop:native-namestring sandbox) 1)
    (let ((transport (make-stdio-mcp-transport :command (%command suite)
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
             (let ((parsed (mapcar (lambda (pair) (cons (car pair) (parse-json (cdr pair))))
                                   responses)))
               (lambda (name) (cdr (assoc name parsed :test #'equal)))))
        (transport-close transport)
        (uiop:delete-directory-tree work :validate t :if-does-not-exist :ignore)))))

(deftest live-base-derivations
  (check-base (%live-provider :base) "live"))

(deftest live-spec-fields
  (if (uiop:getenvp "CL_HARNESS_COMPAT_SKIP_SPEC")
      (skip "CL_HARNESS_COMPAT_SKIP_SPEC is set")
      (check-spec (%live-provider :spec) "live")))
