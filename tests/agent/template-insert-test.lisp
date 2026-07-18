;;;; tests/agent/template-insert-test.lisp
;;;;
;;;; Unit tests for src/agent/template-insert.lisp: the insert-definition
;;;; template extract/edit-decision contract (Task 14).

(defpackage #:cl-harness/tests/agent/template-insert-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target #:find-template
                #:template-extract #:template-edit-decision)
  (:import-from #:cl-harness/src/agent/template-insert))

(in-package #:cl-harness/tests/agent/template-insert-test)

(defun %insert-target ()
  (make-edit-target :kind :insert-definition :symbol "AVERAGE"
                    :file "src/main.lisp" :form-type "defun"))

(deftest insert-extract-accepts-full-definition
  (let ((raw "(defun average (numbers)
  (/ (reduce #'+ numbers) (length numbers)))"))
    (multiple-value-bind (candidate reason)
        (template-extract (find-template :insert-definition) raw
                          (%insert-target))
      (declare (ignore reason))
      (ok (equal raw candidate)))))

(deftest insert-extract-rejects-wrong-name
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :insert-definition)
                        "(defun mean (xs) (/ (reduce #'+ xs) (length xs)))"
                        (%insert-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (search "average" (string-downcase feedback)))))

(deftest insert-extract-rejects-degenerate
  (multiple-value-bind (candidate)
      (template-extract (find-template :insert-definition)
                        "(defun average (n) nil)"
                        (%insert-target))
    (ok (null candidate))))

(deftest insert-extract-rejects-non-definition
  (multiple-value-bind (candidate)
      (template-extract (find-template :insert-definition)
                        "(/ (reduce #'+ xs) (length xs))"
                        (%insert-target))
    (ok (null candidate))))

(deftest insert-extract-rejects-dotted-reply
  ;; A dotted reply ("name . 5") must never reach ALEXANDRIA:PROPER-LIST-P
  ;; assumptions downstream — rejected up front, same as the head
  ;; template's %HEADERP guard.
  (multiple-value-bind (candidate)
      (template-extract (find-template :insert-definition)
                        "(defun average . 5)"
                        (%insert-target))
    (ok (null candidate))))

(deftest insert-extract-rejects-operator-form-type-mismatch
  ;; A reply whose operator does not match the target's declared
  ;; form_type must be rejected — a (defun area ...) reply for a target
  ;; declared form_type "defmethod" would silently shadow an EXISTING
  ;; generic function (and any sibling methods on it), which no test in
  ;; this fixture necessarily exercises. Caught via a real dispatch run
  ;; against 017-new-method (the model correctly named the target
  ;; "defmethod" but then replied with a plain defun on a later retry).
  (let ((tgt (make-edit-target :kind :insert-definition :symbol "AREA"
                               :file "src/main.lisp" :form-type "defmethod")))
    (multiple-value-bind (candidate reason feedback)
        (template-extract (find-template :insert-definition)
                          "(defun area (rect) (* (rect-w rect) (rect-h rect)))"
                          tgt)
      (declare (ignore reason))
      (ok (null candidate))
      (ok (search "defmethod" feedback))))
  ;; and the matching case still accepts
  (let ((tgt (make-edit-target :kind :insert-definition :symbol "AREA"
                               :file "src/main.lisp" :form-type "defmethod")))
    (multiple-value-bind (candidate)
        (template-extract (find-template :insert-definition)
                          "(defmethod area ((shape rect)) (* (rect-w shape) (rect-h shape)))"
                          tgt)
      (ok (stringp candidate)))))

(deftest insert-decision-anchors-after-last-form
  (let ((file-text "(in-package :x)

(defun total (numbers)
  (reduce #'+ numbers :initial-value 0))"))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :insert-definition)
                                (%insert-target)
                                "(defun average (xs) (/ (total xs) (length xs)))"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (cl-harness/src/agent/kernel:decision-arguments decision)))
        (ok (equal "insert_after" (gethash "operation" args)))
        (ok (equal "total" (gethash "form_name" args)))
        (ok (equal "defun" (gethash "form_type" args)))))))

(deftest insert-decision-anchors-after-last-defmethod-with-specializers
  ;; The 017 shape: the anchor is a defmethod, so form_name must carry
  ;; the specializer-qualified head (the lisp-edit-form matcher), not the
  ;; bare operator name.
  (let ((file-text "(in-package :x)

(defclass circle () ((radius :initarg :radius :reader radius)))
(defclass rect () ((w :initarg :w :reader rect-w) (h :initarg :h :reader rect-h)))
(defgeneric area (shape))
(defmethod area ((shape circle))
  (* pi (radius shape) (radius shape)))"))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :insert-definition)
                                (make-edit-target :kind :insert-definition
                                                  :symbol "AREA"
                                                  :file "src/main.lisp")
                                "(defmethod area ((shape rect)) (* (rect-w shape) (rect-h shape)))"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (cl-harness/src/agent/kernel:decision-arguments decision)))
        (ok (equal "insert_after" (gethash "operation" args)))
        (ok (equal "area ((shape circle))" (gethash "form_name" args)))
        (ok (equal "defmethod" (gethash "form_type" args)))))))

(deftest insert-decision-fails-closed-on-empty-file
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :insert-definition)
                              (%insert-target)
                              "(defun average (xs) xs)"
                              :file-text "")
    (ok (null decision))
    (ok (stringp feedback))))

(deftest insert-decision-fails-closed-with-no-definitions-to-anchor
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :insert-definition)
                              (%insert-target)
                              "(defun average (xs) xs)"
                              :file-text "(in-package :x)")
    (ok (null decision))
    (ok (stringp feedback))))
