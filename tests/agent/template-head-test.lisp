;;;; tests/agent/template-head-test.lisp
;;;;
;;;; Unit tests for src/agent/template-head.lisp: reader-positioned
;;;; header surgery (verbatim body preservation) and the :head
;;;; template's extract / edit-decision protocol methods.

(defpackage #:cl-harness/tests/agent/template-head-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/kernel
                #:decision-tool
                #:decision-arguments)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:find-template
                #:template-extract
                #:template-edit-decision)
  (:import-from #:cl-harness/src/agent/template-head
                #:head-end-position
                #:recompose-definition))

(in-package #:cl-harness/tests/agent/template-head-test)

(defun %head-target (&key (form-name "farewel") (form-type "defun"))
  (make-edit-target :kind :head :symbol "FAREWELL" :file "src/main.lisp"
                    :form-type form-type :form-name form-name))

(deftest head-end-skips-name-and-lambda-list
  (let ((text (format nil "(defun farewel (name)~%  \"doc\"~%  (format nil \"Bye ~~A\" name))")))
    (ok (= (length "(defun farewel (name)")
           (head-end-position text (find-package :cl-user))))))

(deftest head-end-handles-defmethod-qualifier-and-specializers
  (let ((text "(defmethod speak :around ((a cat) x) x)"))
    (ok (= (length "(defmethod speak :around ((a cat) x)")
           (head-end-position text (find-package :cl-user))))))

(deftest recompose-preserves-body-verbatim
  (let ((original (format nil "(defun farewel (name)~%  \"Return a farewell.\"  ; keep this comment~%  (format nil \"Bye ~~A\" name))")))
    (let ((new (recompose-definition original "farewell (name)"
                                     (find-package :cl-user))))
      (ok (uiop:string-prefix-p "(defun farewell (name)" new))
      (ok (search "keep this comment" new))
      (ok (search "(format nil \"Bye ~A\" name))" new)))))

(deftest head-extract-accepts-bare-header
  (multiple-value-bind (candidate reason)
      (template-extract (find-template :head) "farewell (name)" (%head-target))
    (declare (ignore reason))
    (ok (equal "farewell (name)" candidate))))

(deftest head-extract-unwraps-full-definition-reply
  (multiple-value-bind (candidate)
      (template-extract (find-template :head)
                        "(defun farewell (name) (format nil \"Bye ~A\" name))"
                        (%head-target))
    (ok (equal "farewell (name)" candidate))))

(deftest head-extract-rejects-prose
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :head) "you should rename it"
                        (%head-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest head-extract-rejects-header-plus-body
  ;; A reply that smuggles body forms after the lambda-list must be
  ;; rejected — recompose would otherwise silently land a form that
  ;; differs from the advertised header-only surgery.
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :head)
                        "farewell (name) (format nil \"Bye ~A\" name)"
                        (%head-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest head-extract-rejects-dotted-reply
  ;; "farewell . 5" wraps to a dotted pair; the header check must
  ;; reject it with feedback instead of letting a TYPE-ERROR from LAST
  ;; escape through DECIDE.
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :head) "farewell . 5" (%head-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest head-edit-decision-replaces-old-form
  (let ((file-text (format nil "(in-package :x)~2%(defun farewel (name)~%  (format nil \"Bye ~~A\" name))"))
        (tgt (%head-target)))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :head) tgt "farewell (name)"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (decision-arguments decision)))
        (ok (equal "lisp-edit-form" (decision-tool decision)))
        (ok (equal "farewel" (gethash "form_name" args)))
        (ok (uiop:string-prefix-p "(defun farewell (name)"
                                  (gethash "content" args)))
        (ok (search "(format nil \"Bye ~A\" name))" (gethash "content" args)))))))

(deftest head-edit-decision-handles-defmethod-specializers
  ;; End-to-end for a defmethod target whose form-name carries
  ;; specializers, in the 013 fixture layout where the same-named
  ;; defgeneric PRECEDES the buggy defmethod: the span lookup must
  ;; honor the target's form-type and slice the defmethod — never
  ;; replace the defgeneric — and the emitted content is the corrected
  ;; header plus the verbatim body.
  (let ((file-text (format nil "(in-package :x)~2%~
(defgeneric speak (animal)~%  (:documentation \"Say something.\"))~2%~
(defmethod speak ((a cat))~%  ;; keep~%  (purr a))"))
        (tgt (make-edit-target :kind :head :symbol "SPEAK" :file "src/zoo.lisp"
                               :form-type "defmethod"
                               :form-name "speak ((animal cat))")))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :head) tgt
                                "speak ((animal dog))"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (decision-arguments decision)))
        (ok (equal "lisp-edit-form" (decision-tool decision)))
        (ok (equal "defmethod" (gethash "form_type" args)))
        (ok (equal "speak ((animal cat))" (gethash "form_name" args)))
        (ok (uiop:string-prefix-p "(defmethod speak ((animal dog))"
                                  (gethash "content" args)))
        (ok (search ";; keep" (gethash "content" args)))
        (ok (search "(purr a))" (gethash "content" args)))))))

(deftest head-edit-decision-fails-closed-when-form-missing
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :head) (%head-target)
                              "farewell (name)"
                              :file-text "(defun other () 1)")
    (ok (null decision))
    (ok (stringp feedback))))

(deftest head-edit-decision-fails-closed-without-file-text
  ;; No snapshot text at all (the :snapshot read failed) must fail
  ;; closed with feedback, never guess a location.
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :head) (%head-target)
                              "farewell (name)"
                              :file-text nil)
    (ok (null decision))
    (ok (stringp feedback))))
