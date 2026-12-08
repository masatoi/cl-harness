(defpackage #:cl-harness/tests/agent/mission-report-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log
                #:emit-event)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/localization
                #:+spectrum-probe-marker+)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:parse-mission-spec)
  (:import-from #:cl-harness/src/agent/mission-report
                #:build-mission-report
                #:render-mission-report
                #:stop-category))

(in-package #:cl-harness/tests/agent/mission-report-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %call (log tool arguments result &key error)
  "One action/observation pair in LOG."
  (emit-event log :action (%hash "tool" tool "arguments" arguments))
  (emit-event log :observation (if error
                                   (%hash "tool" tool "error" error)
                                   (%hash "tool" tool "result" result))))

(defparameter +red-run+
  (%hash "verdict" "fail" "passed" 9 "failed" 1
         "failed_tests" (list (%hash "test_name" "EVICTS-THE-OLDEST-ENTRY"
                                     "description" "Expect (EQ :A (OLDEST)) to be true."
                                     "values" (list ":A" ":B")))))

(defparameter +green-run+ (%hash "verdict" "pass" "passed" 10 "failed" 0))

(defparameter +spec+
  (parse-mission-spec
   (parse-json "{\"id\": \"cache-eviction\", \"goal\": \"Evict the oldest entry.\\nDetails.\",
                 \"project\": \"/p\", \"system\": \"app\", \"test_system\": \"app/tests\",
                 \"acceptance\": {\"tests\": [\"app/tests::evicts-the-oldest-entry\"]}}")))

(defmacro with-log ((log path) &body body)
  `(uiop:with-temporary-file (:pathname ,path :type "jsonl")
     (uiop:delete-file-if-exists ,path)
     (let ((,log (open-event-log ,path)))
       (emit-event ,log :run-start (%hash "goal" "Evict the oldest entry.\nDetails."))
       ,@body)))

(defparameter +contract-spec+
  (parse-mission-spec
   (parse-json "{\"id\": \"clamp\", \"goal\": \"g\", \"project\": \"/p\", \"system\": \"app\",
                 \"test_system\": \"app/tests\",
                 \"acceptance\": {\"contracts\": {
                   \"spec_system\": \"app/specs\",
                   \"functions\": [\"app::clamp\", \"app::other\"]}}}")))

(defun %clean-gate (log &rest checks)
  "A clean gate oracle result in LOG whose parts are CHECKS, (ORACLE PASS) each."
  (emit-event log :oracle-result
              (%hash "oracle" "clean-verification" "pass" (every #'second checks) "reason" "r"
                     "evidence" (%hash "children"
                                       (mapcar (lambda (check)
                                                 (%hash "oracle" (first check)
                                                        "pass" (second check) "reason" "r"))
                                               checks)))))

(defun %result-of (report)
  (mapcar (lambda (test) (gethash "result" test))
          (gethash "acceptance_tests" (gethash "verification" report))))

(deftest a-done-mission-reports-its-clean-gate-and-changes
  (with-log (log path)
    (%call log "run-tests" (%hash "system" "app/tests") +red-run+)
    (%call log "lisp-edit-form" (%hash "file_path" "src/cache.lisp" "form_type" "defun"
                                       "form_name" "evict" "operation" "replace"
                                       "content" "(defun evict ())")
           (%hash "content" (list (%hash "type" "text" "text" "ok"))))
    (%call log "run-tests" (%hash "system" "app/tests") +green-run+)
    (%clean-gate log '("clean-verification" t) '("acceptance-tests" t))
    (let* ((report (build-mission-report path :spec +spec+ :status :done
                                              :reason "clean verification green" :seconds 42))
           (mission (gethash "mission" report))
           (verification (gethash "verification" report)))
      (ok (equal "cache-eviction" (gethash "id" mission)))
      (ok (equal "Evict the oldest entry." (gethash "goal" mission)))
      (ok (equal "done" (gethash "status" mission)))
      (ok (= 3 (gethash "actions" mission)))
      (ok (eq t (gethash "pass" (gethash "clean_gate" verification))))
      (ok (equal '("passed by name in the clean gate")
                 (mapcar (lambda (test) (gethash "result" test))
                         (gethash "acceptance_tests" verification))))
      (ok (null (gethash "gaps" report)))
      (ok (equal '(("src/cache.lisp" "defun evict" "replace" t))
                 (mapcar (lambda (change)
                           (list (gethash "file" change) (gethash "form" change)
                                 (gethash "operation" change) (gethash "ok" change)))
                         (gethash "changes" report))))
      (ok (null (gethash "handoff" report))))))

(deftest the-report-claims-only-what-the-log-shows
  ;; PR #14 review, finding 11: a check counts as passed only when a result
  ;; that targeted it says so, after the last change; the rest are gaps
  (testing "an acceptance test the clean gate did not run by name"
    (with-log (log path)
      (%clean-gate log '("clean-verification" t))
      (let ((report (build-mission-report path :spec +spec+ :status :done)))
        (ok (equal '("not run by name in a clean image") (%result-of report)))
        (ok (find (format nil "acceptance test app/tests::evicts-the-oldest-entry: ~
not run by name in a clean image")
                  (gethash "gaps" report) :test #'equal)))))
  (testing "an acceptance test whose check by name failed"
    (with-log (log path)
      (%clean-gate log '("clean-verification" t) '("acceptance-tests" nil))
      (let ((report (build-mission-report path :spec +spec+ :status :failed)))
        (ok (equal '("did not pass by name in the clean gate") (%result-of report)))
        (ok (find (format nil "acceptance test app/tests::evicts-the-oldest-entry: ~
did not pass by name in the clean gate")
                  (gethash "gaps" report) :test #'equal)))))
  (testing "a contract verified before the last change, and one never checked"
    (with-log (log path)
      (%call log "spec-check-batch" (%hash "functions" (list "app::clamp"))
             (%hash "status" "completed" "verified" t
                    "results" (list (%hash "name" "APP::CLAMP" "status" "passed" "verified" t
                                           "seed" "42" "definition_digest" "d"))))
      (%call log "lisp-edit-form" (%hash "file_path" "src/clamp.lisp" "form_type" "defun"
                                         "form_name" "clamp" "operation" "replace"
                                         "content" "(defun clamp (x) x)")
             (%hash "content" (list (%hash "type" "text" "text" "ok"))))
      (let* ((report (build-mission-report path :spec +contract-spec+ :status :parked
                                                :reason "gave up"))
             (contract (first (gethash "contracts" (gethash "verification" report))))
             (gaps (gethash "gaps" report)))
        (ok (equal "APP::CLAMP" (gethash "name" contract)))
        (ng (gethash "verified" contract))
        (ok (find "contract APP::CLAMP was last verified before the last change" gaps
                  :test #'equal))
        (ok (find "contract app::other was never checked" gaps :test #'equal))
        (ok (search (format nil "- contract APP::CLAMP: not verified (seed 42) — ~
last verified before the last change")
                    (render-mission-report report))))))
  (testing "a contract checked again after the last change is verified"
    (with-log (log path)
      (%call log "lisp-edit-form" (%hash "file_path" "src/clamp.lisp" "form_type" "defun"
                                         "form_name" "clamp" "operation" "replace"
                                         "content" "(defun clamp (x) x)")
             (%hash "content" (list (%hash "type" "text" "text" "ok"))))
      (%call log "spec-check-batch" (%hash "functions" (list "app::clamp" "app::other"))
             (%hash "status" "completed" "verified" t
                    "results" (list (%hash "name" "APP::CLAMP" "status" "passed" "verified" t
                                           "seed" "42" "definition_digest" "d")
                                    (%hash "name" "APP::OTHER" "status" "passed" "verified" t
                                           "seed" "42" "definition_digest" "e"))))
      (let ((report (build-mission-report path :spec +contract-spec+ :status :parked
                                               :reason "gave up")))
        (ok (every (lambda (contract) (gethash "verified" contract))
                   (gethash "contracts" (gethash "verification" report))))
        (ng (find-if (lambda (gap) (search "contract" gap)) (gethash "gaps" report))))))
  (testing "a scoped run that passes is not a green test run"
    (with-log (log path)
      (%call log "run-tests" (%hash "system" "app/tests") +red-run+)
      (%call log "run-tests"
             (%hash "system" "app/tests" "test" "app/tests::evicts-the-oldest-entry")
             (%hash "verdict" "pass" "passed" 1 "failed" 0))
      (ok (null (gethash "last_green_seq"
                         (gethash "handoff" (build-mission-report path :spec +spec+
                                                                       :status :parked
                                                                       :reason "gave up"))))))))

(deftest a-parked-mission-hands-off-what-it-knows
  (with-log (log path)
    (%call log "run-tests" (%hash "system" "app/tests") +red-run+)
    (%call log "repl-eval" (%hash "code" (format nil "~A~%(progn)" +spectrum-probe-marker+))
           (%hash "stdout" (concatenate
                            'string
                            "{\"spectrum\":1,\"failing\":1,\"passing\":9,"
                            "\"suspects\":[{\"name\":\"APP::OLDEST\",\"file\":\"src/cache.lisp\","
                            "\"line\":12,\"head\":\"(defun oldest (cache)\",\"ef\":1,\"ep\":0}],"
                            "\"mentions\":[]}")))
    (%call log "lisp-patch-form" (%hash "file_path" "src/cache.lisp" "form_type" "defun"
                                        "form_name" "oldest" "old_text" "x" "new_text" "y")
           (%hash "isError" t "content" (list (%hash "type" "text"
                                                     "text" "old_text not found in DEFUN OLDEST"))))
    (emit-event log :decision (%hash "kind" "finding" "hypothesis" "the list is reversed"
                                     "probe" "p" "finding" "first is newest" "decision" "d"))
    (let* ((report (build-mission-report
                    path :spec +spec+ :status :parked
                    :reason "governor intervention: PARK-MISSION (actions: 80 >= 80)"))
           (handoff (gethash "handoff" report)))
      (ok (equal "parked" (gethash "status" (gethash "mission" report))))
      (ok (equal "budget" (gethash "stopped_by" handoff)))
      (ok (search "clean gate" (first (gethash "gaps" report))))
      (ok (equal "src/cache.lisp:12 (defun oldest (cache)"
                 (first (gethash "suspects" handoff))))
      (ok (equal '(("src/cache.lisp" "defun oldest" nil))
                 (mapcar (lambda (attempt)
                           (list (gethash "file" attempt) (gethash "form" attempt)
                                 (gethash "ok" attempt)))
                         (gethash "attempts" handoff))))
      (ok (search "old_text not found" (gethash "error" (first (gethash "attempts" handoff)))))
      (ok (equal "EVICTS-THE-OLDEST-ENTRY"
                 (gethash "test" (first (gethash "remaining_failures" handoff)))))
      (ok (null (gethash "last_green_seq" handoff)))
      (ok (equal '("the list is reversed: first is newest") (gethash "findings" handoff))))))

(deftest the-markdown-report-reads-top-down
  (with-log (log path)
    (%call log "run-tests" (%hash "system" "app/tests") +red-run+)
    (let ((text (render-mission-report
                 (build-mission-report path :spec +spec+ :status :failed
                                            :reason "unparseable action: prose"))))
      (ok (eql 0 (search "# Mission cache-eviction: failed" text)))
      (ok (< (search "## Verification" text) (search "## Gaps" text)
             (search "## Handoff" text)))
      (ok (search "- EVICTS-THE-OLDEST-ENTRY: " text))
      (ok (search "stopped by: reply format" text)))))

(deftest the-report-counts-what-the-model-calls-cost
  ;; 2026-11-30-cost-budget-design.md §4: from the log's model_usage metrics
  (with-log (log path)
    (flet ((usage (model input output usd)
             (emit-event log :metric (%hash "kind" "model_usage" "model" model
                                            "input_tokens" input "output_tokens" output
                                            "usd" usd "reserve_usd" 0.33d0))))
      (usage "claude-opus-5-5" 1000 100 0.006d0)
      (usage "claude-opus-5-5" 2000 200 0.012d0)
      (usage "/models/local" 10 1 nil))
    (let* ((report (build-mission-report
                    path :spec +spec+ :status :parked
                    :reason "budget: the next call to claude-opus-5-5 could cost up to $0.3300"))
           (cost (gethash "cost" (gethash "mission" report))))
      (ok (= 3 (gethash "calls" cost)))
      (ok (= 3010 (gethash "input_tokens" cost)))
      (ok (= 301 (gethash "output_tokens" cost)))
      (ok (< (abs (- 0.018d0 (gethash "usd" cost))) 1d-9))
      (ok (= 1 (gethash "unpriced_calls" cost)))
      (ok (equal "budget" (gethash "stopped_by" (gethash "handoff" report))))
      (ok (search "- cost: $0.0180 (3 calls, 3010 tokens in, 301 out; 1 at no known price)"
                  (render-mission-report report)))))
  (testing "the governor's USD breach is a budget stop too"
    (ok (equal "budget"
               (stop-category :parked (format nil "governor intervention: PARK-MISSION ~
(usd: $0.65 spent + $0.40 for the next call > $1.00)")))))
  (testing "a mission without model calls has no cost line"
    (with-log (log path)
      (ok (not (search "- cost:" (render-mission-report
                                  (build-mission-report path :spec +spec+ :status :done))))))))

(deftest a-repeated-action-is-a-repetition-stop-not-a-budget-one
  ;; "identical consecutive actions: 5 >= 5" holds "actions: 5 >= 5" too: the
  ;; specific phrase must be tried first (P2c's pr25-r3 read as budget)
  (ok (equal "repetition"
             (stop-category :parked (format nil "governor intervention: PARK-MISSION ~
(identical consecutive actions: 5 >= 5)"))))
  (ok (equal "budget"
             (stop-category :parked "governor intervention: PARK-MISSION (actions: 80 >= 80)"))))

(deftest the-report-states-where-cl-mcp-ran
  ;; 2026-11-30-sandbox-design.md §2.4: from the log's isolation note
  (with-log (log path)
    (emit-event log :note (%hash "kind" "isolation" "requested" "required" "mode" "docker"
                                 "image" "cl-harness-sandbox:latest" "image_id" "sha256:abc"
                                 "cl_mcp" "ffb8a96" "network" "none" "memory" "4g" "cpus" "4"
                                 "pids" 512 "read_only" (list ".git" "tests/")))
    (let* ((report (build-mission-report path :spec +spec+ :status :failed :reason "gave up"))
           (isolation (gethash "isolation" (gethash "mission" report))))
      (ok (equal "docker" (gethash "mode" isolation)))
      (ok (equal '(".git" "tests/") (gethash "read_only" isolation)))
      (ok (null (nth-value 1 (gethash "kind" isolation))) "the note's kind is not the report's")
      (ok (search (format nil "- isolation: docker (cl-harness-sandbox:latest, cl-mcp ffb8a96; ~
network none, memory 4g, 4 cpus, 512 pids; read-only: .git, tests/)")
                  (render-mission-report report)))))
  (with-log (log path)
    (emit-event log :note (%hash "kind" "isolation" "requested" "preferred" "mode" "none"
                                 "reason" "docker image x is not available"))
    (ok (search "- isolation: none (preferred) — docker image x is not available"
                (render-mission-report
                 (build-mission-report path :spec +spec+ :status :failed :reason "gave up")))))
  (with-log (log path)
    (emit-event log :note (%hash "kind" "isolation" "requested" "none" "mode" "none"))
    (ok (search "- isolation: none (as the spec asks)"
                (render-mission-report
                 (build-mission-report path :spec +spec+ :status :failed :reason "gave up")))))
  (testing "a log without the note (a test's environment) has no isolation line"
    (with-log (log path)
      (let ((report (build-mission-report path :spec +spec+ :status :failed :reason "gave up")))
        (ok (null (gethash "isolation" (gethash "mission" report))))
        (ok (not (search "- isolation:" (render-mission-report report))))))))

(defparameter +api-spec+
  (parse-mission-spec
   (parse-json "{\"id\": \"keep-api\", \"goal\": \"g\", \"project\": \"/p\", \"system\": \"app\",
                 \"test_system\": \"app/tests\", \"keep_api\": [\"app\"]}")))

(deftest the-clean-gates-api-check-closes-the-keep-api-gap
  (flet ((gate (log checks)
           (emit-event log :oracle-result
                       (%hash "oracle" "clean-verification" "pass" t "reason" "ok"
                              "evidence" (%hash "children" checks)))))
    (with-log (log path)
      (gate log (list (%hash "oracle" "clean-verification" "pass" t "reason" "10 passed")
                      (%hash "oracle" "api" "pass" t "reason" "public API of app unchanged")))
      (let ((report (build-mission-report path :spec +api-spec+ :status :done)))
        (ok (null (gethash "gaps" report)))
        (ok (search "  - api: PASS — public API of app unchanged"
                    (render-mission-report report)))))
    (with-log (log path)
      (gate log (list (%hash "oracle" "clean-verification" "pass" t "reason" "10 passed")))
      (ok (equal '("the public API of app was not compared in a clean image")
                 (gethash "gaps" (build-mission-report path :spec +api-spec+ :status :done)))))))
