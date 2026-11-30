;;;; tests/agent/mission-plan-test.lisp
;;;;
;;;; Tests for src/agent/mission-plan.lisp: a plan's steps are mission specs
;;;; that inherit the plan's shared fields (2026-11-30-mission-plan-design.md §2).

(defpackage #:cl-harness/tests/agent/mission-plan-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-error
                #:mission-spec-error-message
                #:mission-spec-id
                #:mission-spec-goal
                #:mission-spec-project
                #:mission-spec-system
                #:mission-spec-kind
                #:mission-spec-protected
                #:mission-spec-budget-actions
                #:mission-spec-budget-usd
                #:mission-spec-isolation)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:mission-plan-id
                #:mission-plan-goal
                #:mission-plan-project
                #:mission-plan-steps
                #:parse-mission-plan
                #:mission-plan-table-p))

(in-package #:cl-harness/tests/agent/mission-plan-test)

(defparameter +plan+
  "{\"id\": \"lru-cache\", \"goal\": \"Add an LRU cache.\\nWith statistics.\",
    \"project\": \"/home/me/src/my-app\", \"system\": \"my-app\", \"test_system\": \"my-app/tests\",
    \"protected\": [\"tests/\", \"specs/\"],
    \"budget\": {\"actions\": 80, \"usd\": 10},
    \"steps\": [
      {\"id\": \"put-get\", \"kind\": \"tdd\", \"goal\": \"Put and get entries.\",
       \"source_file\": \"src/cache.lisp\", \"test_file\": \"tests/cache-test.lisp\",
       \"test_package\": \"my-app/tests/cache-test\", \"budget\": {\"actions\": 40}},
      {\"id\": \"evict\", \"goal\": \"Evict the oldest entry.\", \"protected\": [\"tests/\"]}]}")

(defun %plan (json)
  (parse-mission-plan (parse-json json)))

(defun %error-message (json)
  (handler-case (progn (%plan json) nil)
    (mission-spec-error (condition) (mission-spec-error-message condition))))

(deftest a-plan-gives-each-step-the-shared-fields
  (let* ((plan (%plan +plan+))
         (steps (mission-plan-steps plan)))
    (ok (equal "lru-cache" (mission-plan-id plan)))
    (ok (equal (format nil "Add an LRU cache.~%With statistics.") (mission-plan-goal plan)))
    (ok (equal "/home/me/src/my-app/" (mission-plan-project plan)))
    (ok (equal '("put-get" "evict") (mapcar #'mission-spec-id steps)))
    (ok (equal '(:tdd :fix) (mapcar #'mission-spec-kind steps)))
    (ok (equal '("Put and get entries." "Evict the oldest entry.") (mapcar #'mission-spec-goal steps)))
    (ok (every (lambda (step) (equal "/home/me/src/my-app/" (mission-spec-project step))) steps))
    (ok (every (lambda (step) (equal "my-app" (mission-spec-system step))) steps))
    (testing "a step's own field wins; a budget merges field by field"
      (ok (equal '(("tests/" "specs/") ("tests/")) (mapcar #'mission-spec-protected steps)))
      (ok (equal '(40 80) (mapcar #'mission-spec-budget-actions steps)))
      (ok (equal '(10 10) (mapcar #'mission-spec-budget-usd steps))))))

(deftest every-step-inherits-the-plans-isolation
  (let ((steps (mission-plan-steps
                (%plan (format nil "{\"id\": \"p\", \"goal\": \"g\", \"project\": \"/p\", ~
\"system\": \"s\", \"test_system\": \"s/tests\", \"isolation\": \"required\", \"steps\": [~
{\"id\": \"a\", \"goal\": \"a\"}, {\"id\": \"b\", \"goal\": \"b\", \"isolation\": \"none\"}]}")))))
    (ok (equal '(:required :none) (mapcar #'mission-spec-isolation steps)))))

(deftest a-plan-is-told-from-a-spec-by-its-steps
  (ok (mission-plan-table-p (parse-json +plan+)))
  (ok (not (mission-plan-table-p (parse-json "{\"id\": \"m\", \"goal\": \"g\"}")))))

(deftest a-bad-plan-says-where
  (flet ((plan (&rest steps)
           (format nil "{\"id\": \"p\", \"goal\": \"g\", \"project\": \"/p\", \"system\": \"s\", ~
                        \"test_system\": \"s/tests\", \"steps\": [~{~A~^, ~}]}" steps)))
    (ok (search "steps" (%error-message (plan))))
    (ok (search "steps" (%error-message "{\"id\": \"p\", \"goal\": \"g\", \"project\": \"/p\",
                                          \"system\": \"s\", \"test_system\": \"s/tests\"}")))
    (ok (search "scope" (%error-message
                         "{\"id\": \"p\", \"goal\": \"g\", \"project\": \"/p\", \"system\": \"s\",
                           \"test_system\": \"s/tests\", \"scope\": [\"src/\"], \"steps\": []}"))
        "a key the plan does not share is refused at the plan's level")
    (ok (search "twice" (%error-message (plan "{\"id\": \"a\", \"goal\": \"g\"}"
                                              "{\"id\": \"a\", \"goal\": \"h\"}"))))
    (let ((message (%error-message (plan "{\"id\": \"a\", \"goal\": \"g\"}"
                                         "{\"id\": \"b\", \"kind\": \"tdd\", \"goal\": \"h\"}"))))
      (ok (search "step b" message) "a step's error names the step")
      (ok (search "source_file" message)))
    (ok (search "project" (%error-message
                           "{\"id\": \"p\", \"goal\": \"g\", \"project\": \"rel\", \"system\": \"s\",
                             \"test_system\": \"s/tests\", \"steps\": [{\"id\": \"a\", \"goal\": \"g\"}]}")))))
