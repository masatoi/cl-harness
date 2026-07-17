(asdf:defsystem "missing-import-src"
  :class :package-inferred-system
  :description "Phase 5 task fixture: defpackage import-from clause names a misspelled symbol."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("missing-import-src/src/main")
  :in-order-to ((test-op (test-op "missing-import-src/tests"))))

(asdf:defsystem "missing-import-src/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "missing-import-src"
               "missing-import-src/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "missing-import-src/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
