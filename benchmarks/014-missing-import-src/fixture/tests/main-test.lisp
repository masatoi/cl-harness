(defpackage #:missing-import-src/tests/main-test
  (:use #:cl #:rove))

(in-package #:missing-import-src/tests/main-test)

(deftest bump-twice-adds-two
  (ok (= 7 (missing-import-src:bump-twice 5))))
