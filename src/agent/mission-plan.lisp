;;;; src/agent/mission-plan.lisp
;;;;
;;;; A mission plan (Phase 3b, develop's equivalent): mission specs that share a
;;;; project and run one after another on one branch. A step is an ordinary
;;;; mission spec that inherits the plan's shared fields, so it is checked as
;;;; one. Design: docs/superpowers/specs/2026-11-30-mission-plan-design.md.

(defpackage #:cl-harness/src/agent/mission-plan
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-error
                #:mission-spec-error-message
                #:parse-mission-spec
                #:mission-spec-id
                #:mission-spec-goal
                #:mission-spec-project)
  (:export #:mission-plan
           #:mission-plan-id
           #:mission-plan-goal
           #:mission-plan-project
           #:mission-plan-steps
           #:mission-plan-table-p
           #:parse-mission-plan
           #:read-mission-file))

(in-package #:cl-harness/src/agent/mission-plan)

(defstruct (mission-plan (:conc-name mission-plan-))
  "A parsed mission plan (design §2): its ID, its overall GOAL, its PROJECT (a
directory namestring ending in /) and its STEPS, MISSION-SPECs in the order they
run."
  (id nil :type string)
  (goal nil :type string)
  (project nil :type string)
  (steps nil :type list))

(alexandria:define-constant +plan-keys+
    '("id" "goal" "project" "system" "test_system" "protected" "keep_api" "budget" "steps"
      "isolation")
  :test #'equal
  :documentation "The keys of a plan.")

(alexandria:define-constant +shared-keys+
    '("project" "system" "test_system" "protected" "keep_api" "budget" "isolation")
  :test #'equal
  :documentation "The plan's keys that every step inherits unless it has its own.")

(defun %plan-error (control &rest arguments)
  (error 'mission-spec-error :message (apply #'format nil control arguments)))

(defun mission-plan-table-p (table)
  "True when TABLE, a parsed mission file, is a plan: it has steps."
  (and (hash-table-p table) (nth-value 1 (gethash "steps" table)) t))

(defun %copy-keys (from keys)
  "A fresh EQUAL hash-table of FROM's entries under KEYS."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (key keys table)
      (multiple-value-bind (value present) (gethash key from)
        (when present
          (setf (gethash key table) value))))))

(defun %inherit (plan step)
  "STEP, a plan's step (a table), with what it inherits from PLAN: every shared
key it does not have itself, and the plan's budget under the step's own budget
fields."
  (let ((table (%copy-keys plan +shared-keys+)))
    (maphash (lambda (key value) (setf (gethash key table) value)) step)
    (let ((plan-budget (gethash "budget" plan))
          (step-budget (gethash "budget" step)))
      (when (and (hash-table-p plan-budget) (hash-table-p step-budget))
        (let ((budget (make-hash-table :test #'equal)))
          (maphash (lambda (key value) (setf (gethash key budget) value)) plan-budget)
          (maphash (lambda (key value) (setf (gethash key budget) value)) step-budget)
          (setf (gethash "budget" table) budget))))
    table))

(defun %step-name (step index)
  (let ((id (gethash "id" step)))
    (if (and (stringp id) (plusp (length id))) id index)))

(defun parse-mission-plan (table)
  "The MISSION-PLAN that TABLE (a plan file parsed as JSON, an EQUAL hash-table)
describes. Its head (id, goal and the shared fields) is checked as a mission
spec, and each step, with what it inherits, as one too. Signals
MISSION-SPEC-ERROR, naming the step, for a malformed step, a key a plan does
not have, no steps, or a step id used twice."
  (unless (hash-table-p table)
    (%plan-error "the plan must be a JSON object"))
  (maphash (lambda (key value)
             (declare (ignore value))
             (unless (member key +plan-keys+ :test #'equal)
               (%plan-error "~S is not a key of a plan (a plan has ~{~A~^, ~})"
                            key +plan-keys+)))
           table)
  (let ((head (parse-mission-spec (%copy-keys table (remove "steps" +plan-keys+
                                                            :test #'equal))))
        (steps (gethash "steps" table)))
    (unless (and (listp steps) steps)
      (%plan-error "steps must be a non-empty list of steps"))
    (let* ((specs (loop for step in steps
                        for index from 1
                        collect (if (hash-table-p step)
                                    (handler-case (parse-mission-spec (%inherit table step))
                                      (mission-spec-error (condition)
                                        (%plan-error "step ~A: ~A" (%step-name step index)
                                                     (mission-spec-error-message condition))))
                                    (%plan-error "step ~D must be an object" index))))
           (ids (mapcar #'mission-spec-id specs))
           (twice (find-if (lambda (id) (> (count id ids :test #'string=) 1)) ids)))
      (when twice
        (%plan-error "step id ~S is used twice" twice))
      (make-mission-plan :id (mission-spec-id head)
                         :goal (mission-spec-goal head)
                         :project (mission-spec-project head)
                         :steps specs))))

(defun read-mission-file (path)
  "The mission in the JSON file at PATH: a MISSION-PLAN when it has steps, else a
MISSION-SPEC. Signals MISSION-SPEC-ERROR when it is not valid JSON or not a valid
mission."
  (let ((table (handler-case (parse-json (uiop:read-file-string path))
                 (error (condition)
                   (%plan-error "~A is not valid JSON: ~A" path condition)))))
    (if (mission-plan-table-p table)
        (parse-mission-plan table)
        (parse-mission-spec table))))
