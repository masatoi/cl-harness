(defpackage #:missing-import-src/src/util
  (:use #:cl)
  (:export #:add-one))

(in-package #:missing-import-src/src/util)

(defun add-one (n)
  "Return N + 1."
  (1+ n))
