;;;; src/main.lisp

(defpackage #:contract-max-of/src/main
  (:use #:cl)
  (:export #:max-of))

(in-package #:contract-max-of/src/main)

(defun max-of (numbers)
  "Return the largest element of the non-empty list NUMBERS."
  (reduce (function max) numbers))
