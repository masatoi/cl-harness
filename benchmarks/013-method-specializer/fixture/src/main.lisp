(defpackage #:method-specializer/src/main
  (:nicknames #:method-specializer)
  (:use #:cl)
  (:export #:dog #:cat #:speak))

(in-package #:method-specializer/src/main)

(defclass dog () ())

(defclass cat () ())

(defgeneric speak (animal)
  (:documentation "Return the sound ANIMAL makes as a string."))

;; BUG: the method is specialized on CAT but the suite exercises DOG.
(defmethod speak ((animal cat))
  "Woof")
