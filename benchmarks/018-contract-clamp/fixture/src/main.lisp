;;;; src/main.lisp

(defpackage #:contract-clamp/src/main
  (:use #:cl)
  (:export #:clamp))

(in-package #:contract-clamp/src/main)

(defun clamp (x lo hi)
  "Return X limited to the closed interval [LO, HI]."
  (cond ((< x lo) lo)
        ((> x hi) lo)
        (t x)))
