;;;; clh-compat-clamp.asd
;;;;
;;;; Compat-suite fixture: a deliberately broken CLAMP with a cl-spec function
;;;; contract, properties and a Rove test, so the live and golden compat
;;;; scenarios see every spec-tool verdict cl-harness reads (failed, passed,
;;;; verified, counterexample, digest) on one small system.

(asdf:defsystem "clh-compat-clamp"
  :class :package-inferred-system
  :description "cl-harness compat fixture: CLAMP with a seeded bug."
  :license "MIT"
  :depends-on ("clh-compat-clamp/src/main"))

(asdf:defsystem "clh-compat-clamp/specs"
  :class :package-inferred-system
  :depends-on ("cl-spec" "clh-compat-clamp" "clh-compat-clamp/specs/main"))

(asdf:defsystem "clh-compat-clamp/tests"
  :class :package-inferred-system
  :depends-on ("rove" "clh-compat-clamp" "clh-compat-clamp/tests/main-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :clh-compat-clamp/tests/main-test)))
