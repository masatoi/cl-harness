(asdf:defsystem "missing-export"
  :class :package-inferred-system
  :description "Phase 5 task fixture: defpackage export clause omits a defined symbol."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("missing-export/src/main")
  :in-order-to ((test-op (test-op "missing-export/tests"))))

(asdf:defsystem "missing-export/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "missing-export"
               "missing-export/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "missing-export/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
