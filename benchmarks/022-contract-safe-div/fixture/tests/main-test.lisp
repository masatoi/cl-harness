;;;; tests/main-test.lisp — examples that happen to miss the bug.

(defpackage #:contract-safe-div/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-safe-div/src/main
                #:safe-div))

(in-package #:contract-safe-div/tests/main-test)

(deftest safe-div-examples
  (ok (= 2 (safe-div 6 3)))
  (ok (= 0 (safe-div 5 0))))
