;;;; src/agent/mission-planner.lisp
;;;;
;;;; The planner of roadmap Phase 3b-2: a person writes a plan's head (its id,
;;;; goal, project, systems, budget, isolation: a plan file without steps), and a
;;;; model writes its steps from the goal and an inventory of the project. The
;;;; steps go through the plan's own validation (PARSE-MISSION-PLAN) and,
;;;; optionally, a reviewer; a refusal goes back to the model, which writes the
;;;; whole plan again. The model writes only the steps' id, goal, kind and files:
;;;; what a step may touch and spend stays the head's.
;;;; Design: docs/superpowers/specs/2026-11-30-mission-plan-design.md §5.

(defpackage #:cl-harness/src/agent/mission-planner
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:parse-mission-plan)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-error
                #:mission-spec-error-message)
  (:import-from #:cl-harness/src/agent/review-oracle
                #:review-oracle)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/judge
                #:make-judge-fn)
  (:export #:+planner-system-prompt+
           #:project-inventory
           #:planner-prompt
           #:plan-mission
           #:planner-gap
           #:planner-gap-text
           #:planner-failed
           #:planner-failed-message))

(in-package #:cl-harness/src/agent/mission-planner)

(define-condition planner-gap (error)
  ((text :initarg :text :reader planner-gap-text))
  (:report (lambda (condition stream)
             (format stream "the planner cannot plan this goal: ~A" (planner-gap-text condition))))
  (:documentation "The model says the goal cannot be planned as it stands: too vague,
or too large for one plan. TEXT says what is missing or what to split off."))

(define-condition planner-failed (error)
  ((message :initarg :message :reader planner-failed-message))
  (:report (lambda (condition stream)
             (format stream "the planner wrote no valid plan: ~A"
                     (planner-failed-message condition))))
  (:documentation "Every attempt's plan was refused; MESSAGE is the last reason."))

(defparameter +planner-system-prompt+
  "You are the planner of cl-harness, a coding agent for Common Lisp projects (ASDF,
rove). From a goal and an inventory of the project, write a plan: an ordered list
of steps that an agent carries out one after another, on one branch. Each step is
test-driven: its agent first writes the rove tests of the step into its test file,
then the code into its source file, until those tests and every earlier test pass.

Reply with exactly one JSON object, with no prose and no Markdown fence:

{\"steps\": [{\"id\": \"put-get\", \"kind\": \"tdd\",
             \"goal\": \"Add my-app/cache:cache-put (cache key value) ...\",
             \"source_file\": \"src/cache.lisp\", \"test_file\": \"tests/cache-test.lisp\",
             \"test_package\": \"my-app/tests/cache-test\"}]}

- id: lower-case letters, digits and hyphens; unique in the plan.
- goal: one paragraph that stands alone. It says what the step adds or changes, the
  package-qualified symbols it defines or uses, and what its tests must check. The
  step's agent reads this goal, the project, and the code the steps before it left.
- kind: \"tdd\" for new or changed behaviour. \"fix\" only for tests that exist and
  fail; a fix step has no files.
- source_file, test_file: paths relative to the project, the one file each step's
  code and tests go into. Prefer a test file the test system already loads (the
  inventory shows them). A new test file must also be added to the .asd; say so in
  the goal.
- test_package: the package of the test file's tests, as the inventory names it
  (for a package-inferred system, the test file's system name).

Rules:
- 1 to 7 steps, each small enough for about three edits.
- Steps are cumulative: a step may use what an earlier one defines; its goal says so.
- Do not write the code or the tests: the steps' agents write them.
- When the goal is too vague to plan, or too large for 7 steps, reply instead with
  {\"gap\": \"<what is missing, or what to split off>\"} and no steps."
  "The system prompt of the planner's model (2026-11-30-mission-plan-design.md §5.2).")

(alexandria:define-constant +step-keys+
    '("id" "goal" "kind" "source_file" "test_file" "test_package")
  :test #'equal
  :documentation "The step fields the model writes. Anything else in its reply — a
scope, a budget, the isolation, the project — is dropped: it is the head's.")

(defparameter +plan-review-instructions+
  "The subject is a plan: a goal and the ordered steps that should reach it, each run
by an agent that writes the step's tests and then its code. Approve only if the
steps together cover the goal, come in an order where each one can build on the
ones before it, are each small enough for a few edits, and each have a goal that
stands alone (an agent reading only that goal and the code knows what to do and
what to test). Otherwise reject, and say which step to change and how."
  "What the plan's reviewer checks (2026-11-30-mission-plan-design.md §5.4).")

(defun %read-forms (path limit)
  "Up to LIMIT top-level forms of the file at PATH, read with *READ-EVAL* NIL in a
throwaway package that is deleted afterwards; the forms before the first one the
reader refuses."
  (let ((package (make-package (format nil "CLH-PLANNER-READ-~36R" (random (expt 36 12)))
                               :use '())))
    (unwind-protect
         (with-open-file (in path :external-format :utf-8)
           (let ((*package* package)
                 (*read-eval* nil))
             (loop repeat limit
                   for form = (handler-case (read in nil in)
                                (error () in))
                   until (eq form in)
                   collect form)))
      (delete-package package))))

(defun %operator-p (form name)
  "True when FORM is a list whose operator is a symbol named NAME, in any package."
  (and (consp form) (symbolp (first form)) (string= name (symbol-name (first form)))))

(defun %name (designator)
  (string-downcase (string designator)))

(defun %file-line (project file)
  "FILE's inventory line: its .asd's systems, or its first package and its exports."
  (let* ((path (merge-pathnames file project))
         (forms (handler-case (%read-forms path 40)
                  (error () '()))))
    (if (uiop:string-suffix-p file ".asd")
        (let ((systems (loop for form in forms
                             when (and (%operator-p form "DEFSYSTEM") (second form))
                               collect (%name (second form)))))
          (format nil "- ~A~@[: systems ~{~A~^, ~}~]" file systems))
        (let ((package (find-if (lambda (form)
                                  (or (%operator-p form "DEFPACKAGE")
                                      (%operator-p form "DEFINE-PACKAGE")))
                                forms)))
          (if (and package (second package))
              (let ((exports (loop for option in (cddr package)
                                   when (and (consp option) (eq :export (first option)))
                                     append (mapcar #'%name (rest option)))))
                (format nil "- ~A: package ~A~@[, exports ~{~A~^ ~}~]~@[ (+~D more)~]"
                        file (%name (second package))
                        (subseq exports 0 (min 12 (length exports)))
                        (and (> (length exports) 12) (- (length exports) 12))))
              (format nil "- ~A" file))))))

(defun project-inventory (project &key (max-files 80))
  "What the planner is told of PROJECT (a directory): each .asd and .lisp file git
tracks there, with an .asd's systems, or a file's first package and what it
exports (the first 12 names). Read from the host's tree before any mission, with
the reader's evaluation off; a file the reader refuses is listed by name. Past
MAX-FILES files, only their number is given."
  (let* ((project (uiop:ensure-directory-pathname project))
         (files (multiple-value-bind (output error-output code)
                    (uiop:run-program (list "git" "-C" (uiop:native-namestring project)
                                            "ls-files" "--" "*.asd" "*.lisp")
                                      :output :string :error-output :string
                                      :ignore-error-status t)
                  (declare (ignore error-output))
                  (if (eql code 0)
                      (sort (remove "" (uiop:split-string output :separator '(#\Newline))
                                    :test #'string=)
                            #'string<)
                      '()))))
    (with-output-to-string (out)
      (format out "Project files (tracked by git):~%")
      (if files
          (loop for file in files
                for index from 0
                while (< index max-files)
                do (format out "~A~%" (%file-line project file))
                finally (when (> (length files) max-files)
                          (format out "- and ~D more files~%" (- (length files) max-files))))
          (format out "- none~%")))))

(defun planner-prompt (head inventory &optional feedback)
  "The user prompt for a plan of HEAD (a plan file's table: goal, system,
test_system) given the project's INVENTORY; FEEDBACK, when given, is why the
previous reply was refused."
  (with-output-to-string (out)
    (format out "Goal:~%~A~%~%System: ~A~%Test system: ~A~%~%~A"
            (gethash "goal" head) (gethash "system" head) (gethash "test_system" head)
            inventory)
    (when feedback
      (format out "~%Your previous reply was refused: ~A~%Write the whole plan again, fixed.~%"
              feedback))
    (format out "~%Reply with the plan as one JSON object.")))

(defun %reply-table (reply)
  "The JSON object in REPLY (a Markdown fence around it is allowed), or NIL."
  (let* ((text (or reply ""))
         (start (position #\{ text))
         (end (position #\} text :from-end t)))
    (when (and start end (< start end))
      (let ((parsed (handler-case (parse-json (subseq text start (1+ end)))
                      (error () nil))))
        (and (hash-table-p parsed) parsed)))))

(defun %step-table (step)
  "STEP (one step of the model's reply) with only the fields the model writes."
  (let ((table (make-hash-table :test #'equal)))
    (when (hash-table-p step)
      (dolist (key +step-keys+)
        (multiple-value-bind (value present-p) (gethash key step)
          (when present-p
            (setf (gethash key table) value)))))
    table))

(defun %plan-text (table)
  "The plan TABLE as a reviewer reads it: the goal, then one line per step."
  (with-output-to-string (out)
    (format out "Goal:~%~A~%~%Steps:~%" (gethash "goal" table))
    (loop for step in (gethash "steps" table)
          for index from 1
          do (format out "~D. ~A (~A~@[, source ~A~]~@[, tests ~A~]): ~A~%"
                     index (gethash "id" step) (or (gethash "kind" step) "fix")
                     (gethash "source_file" step) (gethash "test_file" step)
                     (gethash "goal" step)))))

(defun plan-mission (head &key step-fn provider review-fn (attempts 3) inventory)
  "(values PLAN TABLE): the MISSION-PLAN a model writes for HEAD, a plan file's
table without steps (id, goal, project, system, test_system, and the budget,
isolation, protected and keep_api every step inherits), and the table a plan file
of it holds (2026-11-30-mission-plan-design.md §5).

STEP-FN (prompt → reply) is the model; by default PROVIDER's, with
+PLANNER-SYSTEM-PROMPT+. It is given the goal, the systems and INVENTORY
(default PROJECT-INVENTORY of the head's project). Of its reply only the steps'
id, goal, kind and files are kept (+STEP-KEYS+). The plan must pass
PARSE-MISSION-PLAN, then REVIEW-FN's judge (a review-oracle, :plan-review,
strict) when given. A refusal (the reply is no JSON object, has no steps, fails
the validation or the review) goes back to the model with its reason; after
ATTEMPTS replies, PLANNER-FAILED is signalled with the last reason. A reply
{\"gap\": ...} signals PLANNER-GAP at once."
  (unless (or step-fn provider)
    (error "plan-mission needs a STEP-FN or a PROVIDER"))
  (let ((step-fn (or step-fn (make-judge-fn provider :system-prompt +planner-system-prompt+)))
        (inventory (or inventory (project-inventory (gethash "project" head))))
        (feedback nil))
    (loop repeat attempts
          do (let* ((reply (funcall step-fn (planner-prompt head inventory feedback)))
                    (reply-table (%reply-table reply))
                    (gap (and reply-table (gethash "gap" reply-table)))
                    (steps (and reply-table (gethash "steps" reply-table))))
               (cond ((null reply-table)
                      (setf feedback "your reply is not a JSON object"))
                     ((and (stringp gap) (plusp (length gap)))
                      (error 'planner-gap :text gap))
                     ((not (and (consp steps) (every #'hash-table-p steps)))
                      (setf feedback "your reply has no \"steps\" list of objects"))
                     (t
                      (let ((table (alexandria:copy-hash-table head)))
                        (setf (gethash "steps" table) (mapcar #'%step-table steps))
                        (handler-case
                            (let ((plan (parse-mission-plan table))
                                  (verdict (and review-fn
                                                (evaluate (make-instance
                                                           'review-oracle
                                                           :profile (list :id :plan-review
                                                                          :strictness :strict
                                                                          :instructions
                                                                          +plan-review-instructions+)
                                                           :judge-fn review-fn)
                                                          (%plan-text table)))))
                              (if (and verdict (not (verdict-pass-p verdict)))
                                  (setf feedback (format nil "a reviewer sent the plan back: ~A"
                                                         (verdict-reason verdict)))
                                  (return-from plan-mission (values plan table))))
                          (mission-spec-error (condition)
                            (setf feedback (mission-spec-error-message condition)))))))))
    (error 'planner-failed :message feedback)))
