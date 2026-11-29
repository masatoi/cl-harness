;;;; specs/main.lisp — the contract PERCENT is judged by.

(defpackage #:contract-percent/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-percent/src/main
                #:percent))

(in-package #:contract-percent/specs/main)

(cl-spec:defspec-function percent
  (:args (part (range integer 1 100))
         (whole (range integer 1 100)))
  (:pre (<= part whole))
  (:returns (satisfies rationalp))
  (:post (= result (* 100 (/ part whole)))))
