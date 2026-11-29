;;;; tools/ci/compile-check.lisp — recompile every cl-harness subsystem from
;;;; source and fail on a full WARNING.
;;;;
;;;; cl-harness is a package-inferred system: its code lives in per-file
;;;; subsystems, so (asdf:compile-system :cl-harness :force t) recompiles
;;;; nothing, and :force :all would recompile (and judge) every dependency.
;;;; This forces exactly the cl-harness* / cl-harness-next* systems, after a
;;;; first load has registered them. STYLE-WARNINGs are counted and listed,
;;;; never fatal. Run standalone:  ros run --load tools/ci/compile-check.lisp

(require :asdf)

(setf sb-ext:*invoke-debugger-hook*
      (lambda (condition hook)
        (declare (ignore hook))
        (format *error-output* "~&compile-check: fatal: ~A~%" condition)
        (uiop:quit 2)))

(defparameter *targets* '("cl-harness/tests" "cl-harness-next/tests" "cl-harness/compat"))

(dolist (target *targets*)
  (asdf:load-system target))

(defun ours-p (name)
  (or (member name '("cl-harness" "cl-harness-next") :test #'string=)
      (uiop:string-prefix-p "cl-harness/" name)
      (uiop:string-prefix-p "cl-harness-next/" name)))

(let ((systems (remove-if-not #'ours-p (asdf:registered-systems)))
      (full 0)
      (style 0))
  (handler-case
      (handler-bind ((warning
                       (lambda (condition)
                         (cond
                           ;; UIOP's per-file "had style-warnings" summary and
                           ;; SBCL's redefinition notices (a forced reload
                           ;; redefines everything) are not findings.
                           ((typep condition '(or uiop/lisp-build:compile-warned-warning
                                               sb-kernel:redefinition-warning)))
                           ((typep condition 'style-warning)
                            (incf style))
                           (t
                            (incf full)
                            (format t "~&WARNING [~S]: ~A~%"
                                    (type-of condition) condition))))))
        (dolist (target *targets*)
          (asdf:load-system target :force systems)))
    (error (condition)
      (format t "~&compile-check: the forced rebuild failed: ~A~%" condition)
      (uiop:quit 1)))
  (format t "~&compile-check: ~D systems rebuilt; ~D full warning(s), ~D style warning(s)~%"
          (length systems) full style)
  (uiop:quit (if (zerop full) 0 1)))
