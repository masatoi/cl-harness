;;;; tools/bench/localize-task.lisp — run the spectrum probe on one mined task.
;;;;
;;;; Offline (no LLM): loads the task's test system from a copy of its starting
;;;; state, then runs the probe the guided dial sends to repl-eval, for the
;;;; failing tests and reasons a mission's baseline run reported. Driven by
;;;; tools/bench/localize-eval.py, which also scores the report.
;;;;
;;;;   CLH_LOCALIZE_INPUT   JSON: {"root", "test_system", "failing": [...], "reasons": [...]}
;;;;   CLH_LOCALIZE_OUT     where the probe's report line goes
;;;;
;;;; The driver puts the task copy first in CL_SOURCE_REGISTRY.

(require :asdf)

(asdf:load-system "cl-harness")

(defpackage #:clh-localize-task
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/localization
                #:spectrum-probe-code
                #:failure-mentions))

(in-package #:clh-localize-task)

(defun run-probe ()
  "Load the task's test system, run the probe, write its standard output."
  (let* ((input (yason:parse (uiop:read-file-string (uiop:getenv "CLH_LOCALIZE_INPUT"))))
         (root (gethash "root" input))
         (reasons (coerce (gethash "reasons" input) 'list))
         (code (spectrum-probe-code :root root
                                    :failing-tests (coerce (gethash "failing" input) 'list)
                                    :mentions (failure-mentions reasons)))
         (output (make-string-output-stream)))
    (let ((*compile-verbose* nil) (*load-verbose* nil))
      (handler-bind ((warning #'muffle-warning))
        (asdf:load-system (gethash "test_system" input))))
    (let ((*standard-output* output)
          (*package* (find-package "CL-USER")))
      (with-input-from-string (in code)
        (load in)))
    (with-open-file (out (uiop:getenv "CLH_LOCALIZE_OUT") :direction :output
                                                          :if-exists :supersede)
      (write-string (get-output-stream-string output) out))))

(run-probe)

(uiop:quit 0)
