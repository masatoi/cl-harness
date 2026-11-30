;;;; tests/agent/mission-planner-test.lisp
;;;;
;;;; Tests for src/agent/mission-planner.lisp: the project inventory, the plan a
;;;; scripted model writes and its validation, the rewrite after a refusal (a
;;;; malformed or invalid plan, a reviewer's REJECT), and the planner's gap.
;;;; No model is called: the replies are scripted.

(defpackage #:cl-harness/tests/agent/mission-planner-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/mission-planner
                #:project-inventory
                #:plan-mission
                #:planner-gap
                #:planner-gap-text
                #:planner-failed
                #:planner-failed-message)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:mission-plan-id
                #:mission-plan-goal
                #:mission-plan-project
                #:mission-plan-steps)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-id
                #:mission-spec-kind
                #:mission-spec-system
                #:mission-spec-test-file
                #:mission-spec-scope
                #:mission-spec-budget-actions
                #:mission-spec-isolation))

(in-package #:cl-harness/tests/agent/mission-planner-test)

(defun %write (path &rest lines)
  (with-open-file (out (ensure-directories-exist path) :direction :output :if-exists :supersede)
    (dolist (line lines)
      (write-line line out))))

(defmacro with-project ((project) &body body)
  "A fresh git repository PROJECT: my-app's .asd, a source file with a package
that exports two symbols, a test file, and a file the reader cannot read."
  `(let ((,project (uiop:ensure-directory-pathname
                    (merge-pathnames (format nil "clh-planner-~36R/" (random (expt 36 8)))
                                     (uiop:temporary-directory)))))
     (unwind-protect
          (progn
            (%write (merge-pathnames "my-app.asd" ,project)
                    "(asdf:defsystem \"my-app\" :components ((:file \"src/cache\")))"
                    "(asdf:defsystem \"my-app/tests\" :depends-on (\"my-app\" \"rove\")"
                    "  :components ((:file \"tests/cache-test\")))")
            (%write (merge-pathnames "src/cache.lisp" ,project)
                    ";;;; the cache"
                    "(defpackage #:my-app/cache (:use #:cl) (:export #:make-cache #:cache-get))"
                    "(in-package #:my-app/cache)")
            (%write (merge-pathnames "tests/cache-test.lisp" ,project)
                    "(defpackage #:my-app/tests/cache-test (:use #:cl #:rove))")
            (%write (merge-pathnames "src/broken.lisp" ,project)
                    "(defpackage #:my-app/broken (:use #:cl) (:export #:a")
            (uiop:run-program (list "git" "-C" (uiop:native-namestring ,project) "init" "-q"))
            (uiop:run-program (list "git" "-C" (uiop:native-namestring ,project) "add" "-A"))
            ,@body)
       (uiop:delete-directory-tree ,project :validate t :if-does-not-exist :ignore))))

(defun %replies (&rest replies)
  "(values STEP-FN PROMPTS): STEP-FN answers with REPLIES in turn; PROMPTS
returns the prompts it was given, oldest first."
  (let ((prompts '()))
    (values (lambda (prompt)
              (push prompt prompts)
              (or (pop replies) "{\"gap\": \"out of replies\"}"))
            (lambda () (reverse prompts)))))

(defparameter +good-plan+
  "{\"steps\": [
     {\"id\": \"put-get\", \"goal\": \"Add my-app/cache:cache-put; cache-get returns what it stored.\",
      \"kind\": \"tdd\", \"source_file\": \"src/cache.lisp\", \"test_file\": \"tests/cache-test.lisp\",
      \"test_package\": \"my-app/tests/cache-test\",
      \"scope\": [\"**\"], \"budget\": {\"actions\": 999}, \"isolation\": \"none\"},
     {\"id\": \"evict\", \"goal\": \"Evict the oldest entry past the capacity.\",
      \"kind\": \"tdd\", \"source_file\": \"src/cache.lisp\", \"test_file\": \"tests/cache-test.lisp\",
      \"test_package\": \"my-app/tests/cache-test\"}],
   \"project\": \"/elsewhere\", \"system\": \"other\"}")

(defun %plan (project step-fn &key head review-fn (attempts 3))
  "PLAN-MISSION on a plan head for PROJECT (id lru-cache, goal \"Add an LRU
cache.\", my-app and my-app/tests) with HEAD's further (key . value) fields."
  (let ((table (alexandria:plist-hash-table
                (list "id" "lru-cache" "goal" "Add an LRU cache."
                      "project" (uiop:native-namestring project)
                      "system" "my-app" "test_system" "my-app/tests")
                :test #'equal)))
    (loop for (key . value) in head
          do (setf (gethash key table) value))
    (plan-mission table :step-fn step-fn :review-fn review-fn :attempts attempts)))

(deftest the-inventory-lists-files-with-their-packages
  (with-project (project)
    (let ((inventory (project-inventory project)))
      (ok (search "my-app.asd: systems my-app, my-app/tests" inventory))
      (ok (search "src/cache.lisp: package my-app/cache, exports make-cache cache-get" inventory))
      (ok (search "tests/cache-test.lisp: package my-app/tests/cache-test" inventory))
      (ok (search "src/broken.lisp" inventory) "a file the reader cannot read is listed by name")
      (ok (not (search "src/broken.lisp: package" inventory))))))

(deftest a-scripted-plan-becomes-a-mission-plan-on-the-callers-terms
  (with-project (project)
    (multiple-value-bind (step-fn prompts) (%replies +good-plan+)
      (multiple-value-bind (plan table)
          (%plan project step-fn
                 :head (list (cons "budget" (alexandria:plist-hash-table '("actions" 60)
                                                                         :test #'equal))
                             (cons "isolation" "required")))
        (ok (equal "lru-cache" (mission-plan-id plan)))
        (ok (equal "Add an LRU cache." (mission-plan-goal plan)))
        (ok (equal (uiop:native-namestring project) (mission-plan-project plan))
            "the project is the caller's, not the model's")
        (ok (equal '("put-get" "evict") (mapcar #'mission-spec-id (mission-plan-steps plan))))
        (ok (equal '(:tdd :tdd) (mapcar #'mission-spec-kind (mission-plan-steps plan))))
        (let ((first (first (mission-plan-steps plan))))
          (ok (equal "my-app" (mission-spec-system first)))
          (ok (equal "tests/cache-test.lisp" (mission-spec-test-file first)))
          (ok (null (mission-spec-scope first)) "a step's scope is not the model's to widen")
          (ok (eql 60 (mission-spec-budget-actions first)) "nor its budget")
          (ok (eq :required (mission-spec-isolation first)) "nor its isolation"))
        (ok (hash-table-p table) "the table is what a plan file holds")
        (ok (equal "required" (gethash "isolation" table))))
      (let ((prompt (first (funcall prompts))))
        (ok (search "Add an LRU cache." prompt))
        (ok (search "System: my-app" prompt))
        (ok (search "Test system: my-app/tests" prompt))
        (ok (search "src/cache.lisp: package my-app/cache" prompt) "the inventory is in it")))))

(deftest a-refused-plan-is-written-again-with-the-reason
  (with-project (project)
    (multiple-value-bind (step-fn prompts)
        (%replies "Here is the plan you asked for."
                  "{\"steps\": [{\"id\": \"Put Get\", \"goal\": \"x\"}]}"
                  +good-plan+)
      (let ((plan (%plan project step-fn)))
        (ok (= 2 (length (mission-plan-steps plan))))
        (let ((prompts (funcall prompts)))
          (ok (= 3 (length prompts)))
          (ok (search "not a JSON object" (second prompts)))
          (ok (search "id \"Put Get\" must be lower-case" (third prompts))
              "the plan's own validation says what to fix"))))))

(deftest a-reviewer-can-send-the-plan-back
  (with-project (project)
    (multiple-value-bind (step-fn prompts) (%replies +good-plan+ +good-plan+)
      (let* ((reviews '("REJECT: put-get must also cover a missing key"
                        "APPROVE"))
             (plan (%plan project step-fn
                          :review-fn (lambda (prompt)
                                       (declare (ignore prompt))
                                       (pop reviews)))))
        (ok plan)
        (ok (search "put-get must also cover a missing key" (second (funcall prompts))))))))

(deftest the-planner-says-when-the-goal-cannot-be-planned
  (with-project (project)
    (ok (equal "Which backend?"
               (handler-case (progn (%plan project (%replies "{\"gap\": \"Which backend?\"}")) nil)
                 (planner-gap (condition) (planner-gap-text condition)))))
    (ok (search "id \"Bad\""
                (handler-case (progn (%plan project
                                            (%replies "{\"steps\": [{\"id\": \"Bad\", \"goal\": \"x\"}]}"
                                                      "{\"steps\": [{\"id\": \"Bad\", \"goal\": \"x\"}]}")
                                            :attempts 2)
                                     nil)
                  (planner-failed (condition) (planner-failed-message condition))))
        "after the last attempt, the last reason")))
