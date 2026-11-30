;;;; tools/mission-plan.lisp — have the model write a plan's steps.
;;;;
;;;;   CL_HARNESS_LLM_BASE_URL=... CL_HARNESS_LLM_API_KEY=... CL_HARNESS_LLM_MODEL=... \
;;;;   CLH_PLAN_HEAD=head.json CLH_PLAN_OUT=plan.json ros run --load tools/mission-plan.lisp
;;;;
;;;; The head is a plan file without steps: the id, goal, project, system and
;;;; test_system, and the budget, isolation, protected and keep_api every step
;;;; inherits (docs/superpowers/specs/2026-11-30-mission-plan-design.md §2). The
;;;; model is told the goal and an inventory of the project, and writes the steps.
;;;; It writes only each step's id, goal, kind and files; what a step may touch
;;;; and spend stays the head's. The plan must pass a plan file's own checks, and
;;;; with CLH_PLAN_REVIEW=1 a strict reviewer on the same model too. A refusal goes
;;;; back to the model, which writes the plan again (CLH_PLAN_ATTEMPTS, default 3).
;;;; The plan is written to CLH_PLAN_OUT for a person to read, and edit if need
;;;; be, before CLH_MISSION_SPEC=plan.json ros run --load tools/mission-run.lisp
;;;; runs it (§5).
;;;;
;;;; The model comes from the environment as for tools/mission-run.lisp; a Claude
;;;; model is a paid call, one per attempt (two with the review).
;;;; CLH_PLAN_DRY_RUN=reply.json gives the model's reply from that file instead,
;;;; to try the plumbing without a model.
;;;;
;;;; Exit code: 0 the plan is written, 1 no plan (the goal cannot be planned as
;;;; it stands, or every attempt was refused), 2 a setup error.

(require :asdf)

(asdf:load-system "cl-harness-next")

(defpackage #:clh-mission-plan
  (:use #:cl))

(in-package #:clh-mission-plan)

(defun %variable (name)
  (let ((value (uiop:getenv name)))
    (and value (plusp (length value)) value)))

(defun %write-plan (table path)
  "Write the plan TABLE as indented JSON to PATH."
  (with-open-file (out (ensure-directories-exist path) :direction :output
                                                       :if-exists :supersede)
    (yason:encode table (yason:make-json-output-stream out :indent 2))
    (terpri out)))

(defun main ()
  (let ((head-path (%variable "CLH_PLAN_HEAD"))
        (out-path (%variable "CLH_PLAN_OUT")))
    (unless (and head-path out-path)
      (format *error-output* "usage: CLH_PLAN_HEAD=head.json CLH_PLAN_OUT=plan.json ~
ros run --load tools/mission-plan.lisp~%")
      (uiop:quit 2))
    (handler-case
        (let* ((head (let ((table (cl-harness/src/agent/json:parse-json
                                   (uiop:read-file-string head-path))))
                       (unless (hash-table-p table)
                         (error "~A is not a JSON object" head-path))
                       (when (gethash "steps" table)
                         (error "~A already has steps: a head has none" head-path))
                       table))
               (dry-run (%variable "CLH_PLAN_DRY_RUN"))
               (provider (and (not dry-run)
                              (cl-harness-next/src/mission-run:provider-from-environment)))
               (step-fn (and dry-run
                             (let ((reply (uiop:read-file-string dry-run)))
                               (lambda (prompt)
                                 (declare (ignore prompt))
                                 reply))))
               (review-fn (and provider (equal "1" (uiop:getenv "CLH_PLAN_REVIEW"))
                               (cl-harness/src/agent/judge:make-judge-fn provider)))
               (attempts (let ((value (%variable "CLH_PLAN_ATTEMPTS")))
                           (if value (parse-integer value) 3))))
          (multiple-value-bind (plan table)
              (cl-harness-next:plan-mission head :step-fn step-fn :provider provider
                                                 :review-fn review-fn :attempts attempts)
            (%write-plan table out-path)
            (format t "~&;; plan ~A: ~D step~:P, written to ~A~%"
                    (cl-harness/src/agent/mission-plan:mission-plan-id plan)
                    (length (cl-harness/src/agent/mission-plan:mission-plan-steps plan))
                    (uiop:native-namestring out-path))
            (dolist (step (cl-harness/src/agent/mission-plan:mission-plan-steps plan))
              (format t "~&- ~A (~(~A~)): ~A~%"
                      (cl-harness/src/agent/mission-spec:mission-spec-id step)
                      (cl-harness/src/agent/mission-spec:mission-spec-kind step)
                      (cl-harness/src/agent/mission-spec:mission-spec-goal step)))
            (format t "~&;; read it, then: CLH_MISSION_SPEC=~A ros run --load tools/mission-run.lisp~%"
                    (uiop:native-namestring out-path))
            (uiop:quit 0)))
      (cl-harness-next:planner-gap (condition)
        (format *error-output* "~A~%" condition)
        (uiop:quit 1))
      (cl-harness-next:planner-failed (condition)
        (format *error-output* "~A~%" condition)
        (uiop:quit 1))
      (error (condition)
        (format *error-output* "mission-plan: ~A~%" condition)
        (uiop:quit 2)))))

(main)
