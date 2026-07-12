(asdf:defsystem "wrong-operator"
  :class :package-inferred-system
  :description "Phase 5 task fixture: max-of uses the wrong comparison."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("wrong-operator/src/main")
  :in-order-to ((test-op (test-op "wrong-operator/tests"))))

(asdf:defsystem "wrong-operator/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "wrong-operator"
               "wrong-operator/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "wrong-operator/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
