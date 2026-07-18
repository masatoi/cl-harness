(asdf:defsystem "new-function"
  :class :package-inferred-system
  :description "Phase 5 task fixture: an exported symbol with no definition at all."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("new-function/src/main")
  :in-order-to ((test-op (test-op "new-function/tests"))))

(asdf:defsystem "new-function/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "new-function"
               "new-function/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "new-function/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
