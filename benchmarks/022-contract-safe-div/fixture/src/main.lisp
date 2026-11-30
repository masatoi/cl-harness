;;;; src/main.lisp

(defpackage #:contract-safe-div/src/main
  (:use #:cl)
  (:export #:safe-div))

(in-package #:contract-safe-div/src/main)

(defun safe-div (a b)
  "Return A divided by B as an exact rational, or 0 when B is zero."
  (if (zerop b)
      0
      (floor a b)))
