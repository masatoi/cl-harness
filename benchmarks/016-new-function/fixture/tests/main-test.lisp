(defpackage #:new-function/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:new-function #:average))

(in-package #:new-function/tests/main-test)

(deftest average-of-list
  (testing "average of (1 2 3) is 2"
    (ok (= 2 (average '(1 2 3))))))
