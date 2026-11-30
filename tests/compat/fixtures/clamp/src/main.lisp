;;;; src/main.lisp — CLAMP with a seeded bug (above HI it answers LO).

(defpackage #:clh-compat-clamp/src/main
  (:use #:cl)
  (:export #:clamp))

(in-package #:clh-compat-clamp/src/main)

(defun clamp (x lo hi)
  "Return X limited to the closed interval [LO, HI]."
  (cond ((< x lo) lo)
        ((> x hi) lo)
        (t x)))
