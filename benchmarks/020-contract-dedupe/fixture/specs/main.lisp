;;;; specs/main.lisp — the contract DEDUPE is judged by.

(defpackage #:contract-dedupe/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-dedupe/src/main
                #:dedupe))

(in-package #:contract-dedupe/specs/main)

(defun first-occurrences (items)
  "ITEMS without repeats, first occurrence first (the reference reading)."
  (let ((seen '())
        (out '()))
    (dolist (item items (nreverse out))
      (unless (member item seen)
        (push item seen)
        (push item out)))))

(cl-spec:defspec-function dedupe
  (:args (items (list-of (range integer 0 5) :max-length 8)))
  (:returns (list-of integer))
  (:post (equal result (first-occurrences items))))
