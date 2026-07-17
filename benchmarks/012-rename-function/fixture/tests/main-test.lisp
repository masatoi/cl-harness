(defpackage #:rename-function/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:rename-function #:farewell))

(in-package #:rename-function/tests/main-test)

(deftest farewell-says-bye
  (testing "farewell \"Ann\" returns \"Bye Ann\""
    (ok (equal "Bye Ann" (farewell "Ann")))))
