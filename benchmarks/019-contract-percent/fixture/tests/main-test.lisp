;;;; tests/main-test.lisp

(defpackage #:contract-percent/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-percent/src/main
                #:percent))

(in-package #:contract-percent/tests/main-test)

(deftest percent-of-a-whole
  (ok (= 25 (percent 1 4)))
  (ok (= 100 (percent 3 3))))
