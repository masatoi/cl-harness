(asdf:defsystem "rename-function"
  :class :package-inferred-system
  :description "Phase 5 task fixture: defun name typo for the exported symbol."
  :license "MIT"
  :version "0.0.1"
  :depends-on ("rename-function/src/main")
  :in-order-to ((test-op (test-op "rename-function/tests"))))

(asdf:defsystem "rename-function/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "rename-function"
               "rename-function/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "rename-function/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
