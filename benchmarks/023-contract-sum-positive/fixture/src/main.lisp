;;;; src/main.lisp

(defpackage #:contract-sum-positive/src/main
  (:use #:cl)
  (:export #:sum-positive))

(in-package #:contract-sum-positive/src/main)

(defun sum-positive (numbers)
  "Return the sum of the strictly positive elements of NUMBERS."
  (loop for n in (rest numbers)
        when (plusp n)
          sum n))
