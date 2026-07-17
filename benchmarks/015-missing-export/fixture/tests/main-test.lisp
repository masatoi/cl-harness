(defpackage #:missing-export/tests/main-test
  (:use #:cl #:rove))

(in-package #:missing-export/tests/main-test)

(deftest scale-is-exported-and-works
  (multiple-value-bind (sym status) (find-symbol "SCALE" '#:missing-export)
    (ok (eq :external status))
    (ok (= 10 (funcall sym 5 2)))))
