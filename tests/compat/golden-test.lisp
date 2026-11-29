;;;; tests/compat/golden-test.lisp
;;;;
;;;; Offline compat suite: every captured golden label (one per cl-mcp
;;;; revision, tests/compat/golden/<label>/) is run through the shared
;;;; expectations. Runs in the ordinary unit suite — no subprocess.

(defpackage #:cl-harness/tests/compat/golden-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:read-golden
                #:golden-root)
  (:import-from #:cl-harness/tests/compat/expectations
                #:check-base
                #:check-spec))

(in-package #:cl-harness/tests/compat/golden-test)

(defparameter +required-labels+ '("db9f5fa" "e22cf9e")
  "Labels that must stay captured: the 2026-07-18 cl-mcp the July
measurements ran on, and the 2026-11-29 cl-mcp this harness targets.")

(defun %labels-with (suite)
  "Every captured label holding SUITE, sorted."
  (sort (loop for dir in (uiop:subdirectories (golden-root))
              for label = (car (last (pathname-directory dir)))
              when (uiop:directory-exists-p
                    (merge-pathnames (format nil "~(~A~)/" suite) dir))
                collect label)
        #'string<))

(defun %provider (label suite)
  (lambda (name) (read-golden label suite name)))

(deftest golden-labels-are-present
  (dolist (label +required-labels+)
    (ok (member label (%labels-with :base) :test #'equal)
        (format nil "base goldens for ~A" label)))
  (ok (member "e22cf9e" (%labels-with :spec) :test #'equal)))

(deftest golden-base-derivations-hold-for-every-label
  (dolist (label (%labels-with :base))
    (check-base (%provider label :base) label)))

(deftest golden-spec-fields-hold-for-every-label
  (dolist (label (%labels-with :spec))
    (check-spec (%provider label :spec) label)))
