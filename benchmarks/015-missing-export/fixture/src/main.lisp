(defpackage #:missing-export/src/main
  (:nicknames #:missing-export)
  (:use #:cl)
  ;; BUG: scale is defined below but missing from the :export clause,
  ;; so other packages cannot see missing-export:scale.
  (:export #:main-entry))

(in-package #:missing-export/src/main)

(defun main-entry ()
  "Return the answer, computed via SCALE."
  (scale 21 2))

(defun scale (n factor)
  "Return N * FACTOR."
  (* n factor))
