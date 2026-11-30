;;;; specs/main.lisp — the contract CLAMP is judged by.

(defpackage #:contract-clamp/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:contract-clamp/src/main
                #:clamp))

(in-package #:contract-clamp/specs/main)

(cl-spec:defspec-function clamp
  (:args (x (range integer -1000 1000))
         (lo (range integer -100 0))
         (hi (range integer 0 100)))
  (:returns integer)
  (:post (= result (max lo (min hi x)))))
