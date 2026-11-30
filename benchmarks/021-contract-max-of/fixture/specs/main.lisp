;;;; specs/main.lisp — the contract MAX-OF is judged by.

(defpackage #:contract-max-of/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-max-of/src/main
                #:max-of))

(in-package #:contract-max-of/specs/main)

(cl-spec:defspec-function max-of
  (:args (numbers (list-of (range integer -50 50) :min-length 1 :max-length 6)))
  (:returns integer)
  (:post (and (member result numbers)
              (every (lambda (n) (<= n result)) numbers))))
