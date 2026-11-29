;;;; cl-harness-next.asd
;;;;
;;;; Experimental layer of the autonomous harness redesign (spec:
;;;; docs/superpowers/specs/2026-06-11-autonomous-harness-redesign-design.md).
;;;; The adopted agent core lives in the mainline system under
;;;; src/agent/ (facade cl-harness/src/agent/main, nickname
;;;; cl-harness-agent); this system keeps the not-yet-adopted modules
;;;; (guided/adaptive dials, policy packs, bench, L5 loop) under next/
;;;; and re-exports the core facade for backward compatibility.

(asdf:defsystem "cl-harness-next"
  :class :package-inferred-system
  :pathname "next"
  :description "Experimental layer of the autonomous cl-harness redesign
(guided/adaptive dials, policy packs, bench, L5 miner/variant/improver).
The adopted agent core graduated to the mainline cl-harness system
(src/agent/); this system re-exports it for backward compatibility."
  :author "cl-harness contributors"
  :license "MIT"
  :version "0.2.0"
  :depends-on ("alexandria"
               "yason"
               "local-time"
               "ironclad"
               "bordeaux-threads"
               "dexador"
               "usocket"
               "cl-harness-next/src/main")
  :in-order-to ((test-op (test-op "cl-harness-next/tests"))))

(asdf:defsystem "cl-harness-next/tests"
  :class :package-inferred-system
  :pathname "next"
  :depends-on ("rove"
               "cl-harness-next"
               "cl-harness-next/tests/main-test"
               "cl-harness-next/tests/policy-pack-test"
               "cl-harness-next/tests/llm-policies-test"
               "cl-harness-next/tests/mission-run-test"
               "cl-harness-next/tests/adaptive-policy-test"
               "cl-harness-next/tests/bench-test"
               "cl-harness-next/tests/miner-test"
               "cl-harness-next/tests/variant-test"
               "cl-harness-next/tests/improver-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "cl-harness-next/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))
