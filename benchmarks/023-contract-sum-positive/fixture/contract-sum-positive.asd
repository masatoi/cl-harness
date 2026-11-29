;;;; contract-sum-positive.asd — SUM-POSITIVE skips the first element. The Rove
;;;; examples start with a non-positive number and pass; only the cl-spec
;;;; contract catches the bug (family F-B).

(asdf:defsystem "contract-sum-positive"
  :class :package-inferred-system
  :depends-on ("contract-sum-positive/src/main"))

(asdf:defsystem "contract-sum-positive/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-sum-positive" "contract-sum-positive/specs/main"))

(asdf:defsystem "contract-sum-positive/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-sum-positive" "contract-sum-positive/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-sum-positive/tests/main-test)))
