;;;; specs/main.lisp — contracts about CLAMP.
;;;;
;;;; The function spec and CLAMP-HITS-THE-UPPER-BOUND catch the seeded bug;
;;;; CLAMP-STAYS-IN-RANGE holds even with it (a contract can pass on buggy
;;;; code, which is why acceptance names the contracts it relies on).

(defpackage #:clh-compat-clamp/specs/main
  (:use #:cl)
  (:import-from #:cl-spec)
  (:import-from #:clh-compat-clamp/src/main
                #:clamp))

(in-package #:clh-compat-clamp/specs/main)

(cl-spec:defspec-function clamp
  (:args (x (range integer -1000 1000))
         (lo (range integer -100 0))
         (hi (range integer 0 100)))
  (:returns integer)
  (:post (= result (max lo (min hi x)))))

(cl-spec:defproperty clamp-stays-in-range ((x (range integer -1000 1000))
                                           (lo (range integer -100 0))
                                           (hi (range integer 0 100)))
  (:about clamp)
  (<= lo (clamp x lo hi) hi))

(cl-spec:defproperty clamp-hits-the-upper-bound ((x (range integer 101 1000))
                                                 (lo (range integer -100 0))
                                                 (hi (range integer 0 100)))
  (:about clamp)
  (= (clamp x lo hi) hi))
