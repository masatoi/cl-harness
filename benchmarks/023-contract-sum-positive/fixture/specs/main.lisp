;;;; specs/main.lisp — the contract SUM-POSITIVE is judged by.

(defpackage #:contract-sum-positive/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-sum-positive/src/main
                #:sum-positive))

(in-package #:contract-sum-positive/specs/main)

(cl-spec:defspec-function sum-positive
  (:args (numbers (list-of (range integer -20 20) :max-length 6)))
  (:returns integer)
  (:post (= result (reduce #'+ (remove-if-not #'plusp numbers)))))
