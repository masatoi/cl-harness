(defpackage #:method-specializer/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:method-specializer #:dog #:speak))

(in-package #:method-specializer/tests/main-test)

(deftest speak-dog-woofs
  (testing "speak on a dog returns \"Woof\""
    (ok (equal "Woof" (speak (make-instance 'dog))))))
