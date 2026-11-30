;;;; cl-harness.asd

(asdf:defsystem "cl-harness"
  :class :package-inferred-system
  :description "Runtime-native coding agent harness for Common Lisp."
  :author "cl-harness contributors"
  :license "MIT"
  :version "0.7.0"
  :depends-on ("alexandria"
               "yason"
               "local-time"
               "dexador"
               "usocket"
               "bordeaux-threads"
               "clingon"
               "cl-harness/src/scaffold"
               "cl-harness/src/main"
               "cl-harness/src/agent/main"
               "cl-harness/src/agent/template-policy"
               "cl-harness/src/agent/template-head"
               "cl-harness/src/agent/template-clause"
               "cl-harness/src/agent/template-insert"
               "cl-harness/src/agent/template-dispatch")
  :in-order-to ((test-op (test-op "cl-harness/tests"))))

(asdf:defsystem "cl-harness/tests"
  :class :package-inferred-system
  :depends-on ("rove"
               "cl-harness"
               "cl-harness/tests/main-test"
               "cl-harness/tests/mcp-test"
               "cl-harness/tests/mcp-stdio-test"
               "cl-harness/tests/mcp-resolve-test"
               "cl-harness/tests/model-test"
               "cl-harness/tests/action-test"
               "cl-harness/tests/policy-test"
               "cl-harness/tests/verify-test"
               "cl-harness/tests/agent-test"
               "cl-harness/tests/bench-test"
               "cl-harness/tests/planner-test"
               "cl-harness/tests/orchestrator-test"
               "cl-harness/tests/explore-test"
               "cl-harness/tests/compact-test"
               "cl-harness/tests/inventory-test"
               "cl-harness/tests/abstraction-test"
               "cl-harness/tests/integration-test"
               "cl-harness/tests/mode-selector-test"
               "cl-harness/tests/develop-bench-test"
               "cl-harness/tests/state-test"
               "cl-harness/tests/runtime-vocabulary-test"
               "cl-harness/tests/source-fact-test"
               "cl-harness/tests/patch-record-test"
               "cl-harness/tests/project-summary-test"
               "cl-harness/tests/repl-finding-test"
               "cl-harness/tests/subtask-summary-test"
               "cl-harness/tests/transport-test"
               "cl-harness/tests/failure-ledger-test"
               "cl-harness/tests/context-view-test"
               "cl-harness/tests/report-test"
               "cl-harness/tests/review-test"
               "cl-harness/tests/scaffold-test"
               "cl-harness/tests/agent/action-test"
               "cl-harness/tests/agent/all-of-oracle-test"
               "cl-harness/tests/agent/anthropic-test"
               "cl-harness/tests/agent/api-oracle-test"
               "cl-harness/tests/agent/action-space-test"
               "cl-harness/tests/agent/authoring-policy-test"
               "cl-harness/tests/agent/change-ledger-test"
               "cl-harness/tests/agent/context-compiler-test"
               "cl-harness/tests/agent/environment-test"
               "cl-harness/tests/agent/event-test"
               "cl-harness/tests/agent/event-log-test"
               "cl-harness/tests/agent/endpoint-limit-test"
               "cl-harness/tests/agent/exploration-ledger-test"
               "cl-harness/tests/agent/goal-projection-test"
               "cl-harness/tests/agent/governor-test"
               "cl-harness/tests/agent/invariant-oracle-test"
               "cl-harness/tests/agent/json-test"
               "cl-harness/tests/agent/judge-test"
               "cl-harness/tests/agent/kernel-test"
               "cl-harness/tests/agent/localization-test"
               "cl-harness/tests/agent/mcp-client-test"
               "cl-harness/tests/agent/mcp-stdio-test"
               "cl-harness/tests/agent/mission-test"
               "cl-harness/tests/agent/mission-spec-test"
               "cl-harness/tests/agent/mission-plan-test"
               "cl-harness/tests/agent/mission-planner-test"
               "cl-harness/tests/agent/mission-report-test"
               "cl-harness/tests/agent/mission-runner-test"
               "cl-harness/tests/agent/model-test"
               "cl-harness/tests/agent/model-profile-test"
               "cl-harness/tests/agent/oracle-test"
               "cl-harness/tests/agent/projection-test"
               "cl-harness/tests/agent/review-oracle-test"
               "cl-harness/tests/agent/sandbox-test"
               "cl-harness/tests/agent/scripted-policy-test"
               "cl-harness/tests/agent/spec-ledger-test"
               "cl-harness/tests/agent/spec-oracle-test"
               "cl-harness/tests/agent/template-body-test"
               "cl-harness/tests/agent/template-clause-test"
               "cl-harness/tests/agent/template-dispatch-test"
               "cl-harness/tests/agent/template-head-test"
               "cl-harness/tests/agent/template-insert-test"
               "cl-harness/tests/agent/template-policy-test"
               "cl-harness/tests/agent/template-protocol-test"
               "cl-harness/tests/agent/usage-test"
               "cl-harness/tests/agent/verification-ledger-test"
               "cl-harness/tests/agent/verification-oracle-test"
               "cl-harness/tests/agent/world-model-test"
               "cl-harness/tests/compat/golden-test")
  :perform (test-op (o c)
                    (declare (ignore o))
                    (let ((test-packages
                           (remove-if-not
                            (lambda (dep)
                              (and (stringp dep)
                                   (uiop:string-prefix-p "cl-harness/tests/" dep)))
                            (asdf:system-depends-on c))))
                      (uiop:symbol-call :rove :run test-packages))))

(asdf:defsystem "cl-harness/compat"
  :description "Live compat suite: the compat scenarios against a real cl-mcp
subprocess, judged by the same expectations as the golden suite. Run
standalone with tools/compat/run-live.lisp (cl-harness CI and cl-mcp CI)."
  :class :package-inferred-system
  :depends-on ("rove"
               "cl-harness"
               "cl-harness/tests/compat/live-test")
  :perform (test-op (o c)
                    (declare (ignore o c))
                    (uiop:symbol-call :rove :run :cl-harness/tests/compat/live-test)))

(asdf:defsystem "cl-harness/binary"
  :description "Build target that produces a `cl-harness` executable.
ASDF:MAKE on this system invokes program-op with the cli-main entry
point. The library system stays pure; this is just a thin wrapper so
`cl-harness fix --project ...` and `cl-harness bench --suite ...` work
from a shell."
  :depends-on ("cl-harness")
  :build-operation "program-op"
  :build-pathname "cl-harness"
  :entry-point "cl-harness/src/cli-main:main")
