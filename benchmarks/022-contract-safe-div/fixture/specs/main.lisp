;;;; specs/main.lisp — the contract SAFE-DIV is judged by.

(defpackage #:contract-safe-div/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-safe-div/src/main
                #:safe-div))

(in-package #:contract-safe-div/specs/main)

(cl-spec:defspec-function safe-div
  (:args (a (range integer -100 100))
         (b (range integer -10 10)))
  (:returns (satisfies rationalp))
  (:post (if (zerop b)
             (= result 0)
             (= result (/ a b)))))
