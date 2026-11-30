;;;; src/main.lisp

(defpackage #:contract-percent/src/main
  (:use #:cl)
  (:export #:percent))

(in-package #:contract-percent/src/main)

(defun percent (part whole)
  "Return PART as a percentage of WHOLE (an exact rational)."
  (* 100 (/ whole part)))
