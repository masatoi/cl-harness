(defpackage #:wrong-operator/src/main
  (:nicknames #:wrong-operator)
  (:use #:cl)
  (:export #:max-of))

(in-package #:wrong-operator/src/main)

(defun max-of (a b)
  "Return the larger of A and B."
  ;; BUG: comparison is inverted — should be > not <.
  (if (< a b) a b))
