;;;; tests/main-test.lisp

(defpackage #:contract-dedupe/tests/main-test
  (:use #:cl #:rove)
  (:import-from #:contract-dedupe/src/main
                #:dedupe))

(in-package #:contract-dedupe/tests/main-test)

(deftest dedupe-keeps-first-occurrences
  (ok (equal '(1 2 3) (dedupe '(1 2 1 3))))
  (ok (equal '() (dedupe '()))))
