(asdf:defsystem "new-method"
  :class :package-inferred-system
  :description "Phase 5 task fixture: a generic function with a missing method."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("new-method/src/main")
  :in-order-to ((test-op (test-op "new-method/tests"))))

(asdf:defsystem "new-method/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "new-method"
               "new-method/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "new-method/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
