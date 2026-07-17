(asdf:defsystem "method-specializer"
  :class :package-inferred-system
  :description "Phase 5 task fixture: defmethod specialized on the wrong class."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("method-specializer/src/main")
  :in-order-to ((test-op (test-op "method-specializer/tests"))))

(asdf:defsystem "method-specializer/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "method-specializer"
               "method-specializer/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "method-specializer/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
