(defpackage #:new-method/src/main
  (:nicknames #:new-method)
  (:use #:cl)
  (:export #:rect #:circle #:area))

(in-package #:new-method/src/main)

(defclass circle ()
  ((radius :initarg :radius :reader radius)))

(defclass rect ()
  ((w :initarg :w :reader rect-w)
   (h :initarg :h :reader rect-h)))

(defgeneric area (shape)
  (:documentation "Return SHAPE's area as a number."))

(defmethod area ((shape circle))
  (* pi (radius shape) (radius shape)))

;; NOTE: rect has no area method — the suite needs one.
