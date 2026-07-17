(defpackage #:rename-function/src/main
  (:nicknames #:rename-function)
  (:use #:cl)
  (:export #:farewell))

(in-package #:rename-function/src/main)

;; BUG: the definition is named `farewel`, but the package exports
;; `farewell`. Calling rename-function:farewell errors with
;; "undefined function".
(defun farewel (name)
  "Return a farewell message for NAME."
  (format nil "Bye ~A" name))
