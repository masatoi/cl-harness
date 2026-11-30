;;;; src/main.lisp

(defpackage #:contract-dedupe/src/main
  (:use #:cl)
  (:export #:dedupe))

(in-package #:contract-dedupe/src/main)

(defun dedupe (items)
  "Return ITEMS without repeats, keeping the FIRST occurrence of each element
in its original order."
  (remove-duplicates items :from-end t))
