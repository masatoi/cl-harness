;;;; src/main.lisp

(defpackage #:contract-max-of/src/main
  (:use #:cl)
  (:export #:max-of))

(in-package #:contract-max-of/src/main)

(defun max-of (numbers)
  "Return the largest element of the non-empty list NUMBERS."
  (let ((best 0))
    (dolist (n numbers best)
      (when (> n best)
        (setf best n)))))
