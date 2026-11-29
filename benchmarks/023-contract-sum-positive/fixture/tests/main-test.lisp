;;;; tests/main-test.lisp — examples that happen to miss the bug.

(defpackage #:contract-sum-positive/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-sum-positive/src/main
                #:sum-positive))

(in-package #:contract-sum-positive/tests/main-test)

(deftest sum-positive-examples
  (ok (= 5 (sum-positive '(0 2 3))))
  (ok (= 4 (sum-positive '(-1 4 -2)))))
