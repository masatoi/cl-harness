;;;; contract-dedupe.asd — DEDUPE keeps the LAST occurrence of each element; a
;;;; Rove test and a cl-spec function contract both catch it (family F-A).

(asdf:defsystem "contract-dedupe"
  :class :package-inferred-system
  :depends-on ("contract-dedupe/src/main"))

(asdf:defsystem "contract-dedupe/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-dedupe" "contract-dedupe/specs/main"))

(asdf:defsystem "contract-dedupe/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-dedupe" "contract-dedupe/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-dedupe/tests/main-test)))
