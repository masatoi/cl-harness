(defpackage #:cl-harness/tests/agent/mission-spec-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-error
                #:mission-spec-error-message
                #:parse-mission-spec
                #:read-mission-spec
                #:mission-spec-id
                #:mission-spec-goal
                #:mission-spec-project
                #:mission-spec-system
                #:mission-spec-test-system
                #:mission-spec-acceptance-tests
                #:mission-spec-contracts
                #:mission-spec-scope
                #:mission-spec-protected
                #:mission-spec-keep-api
                #:mission-spec-budget-actions
                #:mission-spec-budget-minutes
                #:mission-spec-budget-usd
                #:mission-spec-kind
                #:mission-spec-source-file
                #:mission-spec-test-file
                #:mission-spec-test-package
                #:mission-spec-isolation))

(in-package #:cl-harness/tests/agent/mission-spec-test)

(defparameter +full-spec+
  "{\"id\": \"cache-eviction\",
    \"goal\": \"The LRU cache evicts the newest entry.\",
    \"project\": \"/home/me/src/my-app\",
    \"system\": \"my-app\", \"test_system\": \"my-app/tests\",
    \"acceptance\": {\"tests\": [\"my-app/tests/cache-test::evicts-the-oldest-entry\"],
                     \"contracts\": {\"spec_system\": \"my-app/specs\",
                                     \"functions\": [\"my-app:evict\"], \"seed\": \"7\"}},
    \"scope\": [\"src/cache.lisp\", \"src/lru/**\"],
    \"protected\": [\"tests/\", \"specs/\"],
    \"keep_api\": [\"my-app\"],
    \"budget\": {\"actions\": 120, \"minutes\": 45}}")

(defun %spec (json)
  (parse-mission-spec (parse-json json)))

(defun %error-message (json)
  "The MISSION-SPEC-ERROR message JSON's spec gets, or NIL when it parses."
  (handler-case (progn (%spec json) nil)
    (mission-spec-error (condition) (mission-spec-error-message condition))))

(defun %minimal (&rest more)
  "A minimal spec's JSON with MORE \"key\": value pairs (strings) added."
  (format nil "{\"id\": \"m1\", \"goal\": \"g\", \"project\": \"/p\", \"system\": \"s\", ~
               \"test_system\": \"s/tests\"~{, ~A~}}" more))

(deftest a-full-spec-parses
  (let ((spec (%spec +full-spec+)))
    (ok (equal "cache-eviction" (mission-spec-id spec)))
    (ok (equal "The LRU cache evicts the newest entry." (mission-spec-goal spec)))
    (ok (equal "/home/me/src/my-app/" (mission-spec-project spec)))
    (ok (equal '("my-app" "my-app/tests")
               (list (mission-spec-system spec) (mission-spec-test-system spec))))
    (ok (equal '("my-app/tests/cache-test::evicts-the-oldest-entry")
               (mission-spec-acceptance-tests spec)))
    (ok (equal "my-app/specs" (gethash "spec_system" (mission-spec-contracts spec))))
    (ok (equal '("src/cache.lisp" "src/lru/**") (mission-spec-scope spec)))
    (ok (equal '("tests/" "specs/") (mission-spec-protected spec)))
    (ok (equal '("my-app") (mission-spec-keep-api spec)))
    (ok (equal '(120 45) (list (mission-spec-budget-actions spec)
                               (mission-spec-budget-minutes spec))))))

(deftest a-minimal-spec-gets-the-defaults
  (let ((spec (%spec (%minimal))))
    (ok (null (mission-spec-acceptance-tests spec)))
    (ok (null (mission-spec-contracts spec)))
    (ok (null (mission-spec-scope spec)))
    (ok (equal '("tests/") (mission-spec-protected spec)))
    (ok (null (mission-spec-keep-api spec)))
    (ok (equal '(80 30) (list (mission-spec-budget-actions spec)
                              (mission-spec-budget-minutes spec))))))

(deftest a-mission-with-contracts-protects-specs
  ;; The contracts are the mission's oracle, and the helpers they call live
  ;; with them: cl-spec's definition_digest does not cover a helper, so a
  ;; weakened one passed the digest check (PR #14 review, finding 10; design
  ;; 2026-11-29-cl-spec-oracle-design.md §3.1 freezes the spec system's files).
  (let ((contracts (concatenate 'string "\"acceptance\": {\"contracts\": "
                                "{\"spec_system\": \"s/specs\", \"functions\": [\"s:f\"]}}")))
    (ok (equal '("tests/" "specs/") (mission-spec-protected (%spec (%minimal contracts))))
        "by default")
    (ok (equal '("src/gen/" "specs/")
               (mission-spec-protected
                (%spec (%minimal contracts "\"protected\": [\"src/gen/\"]"))))
        "and when the spec lists its own")
    (ok (equal '("tests/" "specs/")
               (mission-spec-protected
                (%spec (%minimal contracts "\"protected\": [\"tests/\", \"specs/\"]"))))
        "once")
    (ok (equal '("tests/" "./specs")
               (mission-spec-protected
                (%spec (%minimal contracts "\"protected\": [\"tests/\", \"./specs\"]"))))
        "however the spec spells it")))

(deftest a-bad-spec-says-which-field
  (ok (search "goal" (%error-message "{\"id\": \"m1\", \"project\": \"/p\", \"system\": \"s\",
                                        \"test_system\": \"s/tests\"}")))
  ;; a misspelt key is an error, not silently ignored
  (ok (search "acceptence" (%error-message (%minimal "\"acceptence\": {}"))))
  (ok (search "id" (%error-message "{\"id\": \"Bad Id\", \"goal\": \"g\", \"project\": \"/p\",
                                      \"system\": \"s\", \"test_system\": \"s/tests\"}")))
  (ok (search "project" (%error-message "{\"id\": \"m1\", \"goal\": \"g\", \"project\": \"rel/dir\",
                                           \"system\": \"s\", \"test_system\": \"s/tests\"}")))
  (ok (search "acceptance.tests"
              (%error-message (%minimal "\"acceptance\": {\"tests\": [\"no-package\"]}"))))
  (ok (search "scope" (%error-message (%minimal "\"scope\": [\"../outside\"]"))))
  (ok (search "spec_system"
              (%error-message (%minimal "\"acceptance\": {\"contracts\": {\"functions\": [\"a:b\"]}}"))))
  (ok (search "no functions or properties"
              (%error-message (%minimal "\"acceptance\": {\"contracts\": {\"spec_system\": \"s\"}}"))))
  (ok (search "budget.actions" (%error-message (%minimal "\"budget\": {\"actions\": 0}"))))
  (ok (search "budget" (%error-message (%minimal "\"budget\": {\"turns\": 3}")))))

(deftest the-usd-budget-is-optional-and-positive
  ;; Phase 6 cost budget (2026-11-30-cost-budget-design.md §3)
  (ok (null (mission-spec-budget-usd (%spec (%minimal)))))
  (ok (= 12.5 (mission-spec-budget-usd (%spec (%minimal "\"budget\": {\"usd\": 12.5}")))))
  (ok (= 10 (mission-spec-budget-usd (%spec (%minimal "\"budget\": {\"usd\": 10}")))))
  (ok (search "budget.usd" (%error-message (%minimal "\"budget\": {\"usd\": 0}"))))
  (ok (search "budget.usd" (%error-message (%minimal "\"budget\": {\"usd\": \"5\"}")))))

(deftest a-tdd-mission-names-its-files
  ;; Phase 3b (2026-11-30-mission-plan-design.md §1)
  (let ((spec (%spec (%minimal "\"kind\": \"tdd\"" "\"source_file\": \"src/cache.lisp\""
                               "\"test_file\": \"tests/cache-test.lisp\""
                               "\"test_package\": \"my-app/tests/cache-test\""))))
    (ok (eq :tdd (mission-spec-kind spec)))
    (ok (equal "src/cache.lisp" (mission-spec-source-file spec)))
    (ok (equal "tests/cache-test.lisp" (mission-spec-test-file spec)))
    (ok (equal "my-app/tests/cache-test" (mission-spec-test-package spec))))
  (ok (eq :fix (mission-spec-kind (%spec (%minimal)))) "a mission fixes by default")
  (ok (eq :fix (mission-spec-kind (%spec (%minimal "\"kind\": \"fix\"")))))
  (ok (search "kind" (%error-message (%minimal "\"kind\": \"refactor\""))))
  (ok (search "test_file" (%error-message (%minimal "\"kind\": \"tdd\""
                                                     "\"source_file\": \"src/a.lisp\""
                                                     "\"test_package\": \"p\""))))
  (ok (search "source_file" (%error-message (%minimal "\"kind\": \"tdd\""
                                                       "\"source_file\": \"../a.lisp\""
                                                       "\"test_file\": \"tests/a.lisp\""
                                                       "\"test_package\": \"p\"")))))

(deftest a-tdd-mission-names-no-acceptance-test
  ;; its author's tests become one deftest whose name the harness chooses, so
  ;; a name listed here never exists and the clean gate's check by name could
  ;; never pass (PR #14 re-review)
  (let ((tdd (list "\"kind\": \"tdd\"" "\"source_file\": \"src/a.lisp\""
                   "\"test_file\": \"tests/a-test.lisp\"" "\"test_package\": \"p/tests\""))
        (tests "\"acceptance\": {\"tests\": [\"p/tests::puts-and-gets\"]}")
        (contracts (format nil "\"acceptance\": {\"contracts\": {\"spec_system\": \"p/specs\", ~
                                \"functions\": [\"p:put\"]}}")))
    (ok (search "acceptance.tests" (%error-message (apply #'%minimal tests tdd))))
    (ok (eq :tdd (mission-spec-kind (%spec (apply #'%minimal contracts tdd))))
        "its contracts are still checked")
    (ok (equal '("p/tests::puts-and-gets")
               (mission-spec-acceptance-tests (%spec (%minimal tests))))
        "a fix mission's acceptance tests are")))

(deftest isolation-is-preferred-unless-the-spec-says
  (ok (eq :preferred (mission-spec-isolation (%spec (%minimal))))
      "the sandbox when docker and its image are there")
  (ok (eq :required (mission-spec-isolation (%spec (%minimal "\"isolation\": \"required\"")))))
  (ok (eq :none (mission-spec-isolation (%spec (%minimal "\"isolation\": \"none\"")))))
  (ok (eq :preferred (mission-spec-isolation (%spec (%minimal "\"isolation\": \"preferred\"")))))
  (ok (search "isolation" (%error-message (%minimal "\"isolation\": \"docker\""))))
  (ok (search "isolation" (%error-message (%minimal "\"isolation\": true")))))

(deftest read-mission-spec-reads-a-file
  (uiop:with-temporary-file (:stream out :pathname path :type "json")
    (write-string +full-spec+ out)
    (finish-output out)
    (ok (equal "cache-eviction" (mission-spec-id (read-mission-spec path))))))
