;;;; tests/main-test.lisp

(defpackage #:contract-clamp/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-clamp/src/main
                #:clamp))

(in-package #:contract-clamp/tests/main-test)

(deftest clamp-limits-both-ends
  (ok (= 0 (clamp -5 0 10)))
  (ok (= 10 (clamp 50 0 10)))
  (ok (= 7 (clamp 7 0 10))))
