;;;; tests/main-test.lisp — examples that happen to miss the bug.

(defpackage #:contract-max-of/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-max-of/src/main
                #:max-of))

(in-package #:contract-max-of/tests/main-test)

(deftest max-of-examples
  (ok (= 9 (max-of '(3 9 4))))
  (ok (= 7 (max-of '(7)))))
