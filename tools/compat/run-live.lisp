;;;; tools/compat/run-live.lisp — run the live cl-mcp compat suite and exit
;;;; non-zero on any failure. Standalone only (CI, or a shell):
;;;;   CL_HARNESS_COMPAT_CL_MCP_DIR=/path/to/cl-mcp ros run --load tools/compat/run-live.lisp
;;;; See tests/compat/live-test.lisp for the environment variables.

(require :asdf)

;; A non-interactive run must never wait in the debugger.
(setf sb-ext:*invoke-debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&run-live: fatal: ~A~%" condition)
        (uiop:quit 3)))

(asdf:load-system "cl-harness/compat")

(uiop:quit (if (uiop:symbol-call :rove :run :cl-harness/tests/compat/live-test) 0 1))
