;;;; contract-percent.asd — PERCENT divides the wrong way round; a Rove test and
;;;; a cl-spec function contract both catch it (family F-A).

(asdf:defsystem "contract-percent"
  :class :package-inferred-system
  :depends-on ("contract-percent/src/main"))

(asdf:defsystem "contract-percent/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-percent" "contract-percent/specs/main"))

(asdf:defsystem "contract-percent/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-percent" "contract-percent/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-percent/tests/main-test)))
