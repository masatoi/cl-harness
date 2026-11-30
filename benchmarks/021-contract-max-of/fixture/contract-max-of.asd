;;;; contract-max-of.asd — MAX-OF starts its running maximum at 0, so it is
;;;; wrong for all-negative lists. The Rove examples only use positive
;;;; numbers and pass; only the cl-spec contract catches the bug (family F-B).

(asdf:defsystem "contract-max-of"
  :class :package-inferred-system
  :depends-on ("contract-max-of/src/main"))

(asdf:defsystem "contract-max-of/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-max-of" "contract-max-of/specs/main"))

(asdf:defsystem "contract-max-of/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-max-of" "contract-max-of/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-max-of/tests/main-test)))
