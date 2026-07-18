(defpackage #:new-function/src/main
  (:nicknames #:new-function)
  (:use #:cl)
  (:export #:total #:average))

(in-package #:new-function/src/main)

(defun total (numbers)
  "Return the sum of NUMBERS."
  (reduce #'+ numbers :initial-value 0))

;; NOTE: average is exported but never defined — the suite needs it.
