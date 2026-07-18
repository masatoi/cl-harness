(defpackage #:new-method/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:new-method #:area #:rect))

(in-package #:new-method/tests/main-test)

(deftest rect-area
  (testing "area of a 3x4 rect is 12"
    (ok (= 12 (area (make-instance 'rect :w 3 :h 4))))))
