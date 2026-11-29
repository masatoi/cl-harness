;;;; contract-safe-div.asd — SAFE-DIV truncates with FLOOR instead of dividing
;;;; exactly. The Rove examples divide evenly and pass; only the cl-spec contract
;;;; catches the bug (family F-B).

(asdf:defsystem "contract-safe-div"
  :class :package-inferred-system
  :depends-on ("contract-safe-div/src/main"))

(asdf:defsystem "contract-safe-div/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "contract-safe-div" "contract-safe-div/specs/main"))

(asdf:defsystem "contract-safe-div/tests"
  :class :package-inferred-system
  :depends-on ("rove" "contract-safe-div" "contract-safe-div/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :contract-safe-div/tests/main-test)))
