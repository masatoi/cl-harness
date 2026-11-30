;;;; contract-clamp.asd — CLAMP answers LO above HI; a Rove test and a cl-spec
;;;; function contract both catch it (family F-A: test and contract agree).

(asdf:defsystem "contract-clamp"
  :class :package-inferred-system
  :depends-on ("contract-clamp/src/main"))

(asdf:defsystem "contract-clamp/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-clamp" "contract-clamp/specs/main"))

(asdf:defsystem "contract-clamp/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-clamp" "contract-clamp/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-clamp/tests/main-test)))
