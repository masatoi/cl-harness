;;;; tests/main-test.lisp — Rove example tests for CLAMP.

(defpackage #:clh-compat-clamp/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:clh-compat-clamp/src/main
                #:clamp))

(in-package #:clh-compat-clamp/tests/main-test)

(deftest clamp-limits-both-ends
  (ok (= 0 (clamp -5 0 10)))
  (ok (= 10 (clamp 50 0 10)))
  (ok (= 7 (clamp 7 0 10))))
