;;;; tools/mission-run.lisp — run one mission from its spec file.
;;;;
;;;;   CL_HARNESS_LLM_BASE_URL=... CL_HARNESS_LLM_API_KEY=... CL_HARNESS_LLM_MODEL=... \
;;;;   CLH_MISSION_SPEC=mission.json ros run --load tools/mission-run.lisp
;;;;
;;;; A Claude model (CL_HARNESS_LLM_MODEL=claude-opus-5-5, say) goes to the Anthropic
;;;; Messages API instead, and those calls are paid: it takes ANTHROPIC_API_KEY (and
;;;; ANTHROPIC_BASE_URL when set), never the two CL_HARNESS_LLM_ variables above,
;;;; which name the OpenAI-compatible endpoint. Its spec must set budget.usd, the
;;;; most the mission may spend on model calls; the mission parks before a call
;;;; that could pass it (docs/superpowers/specs/2026-11-30-cost-budget-design.md).
;;;;
;;;; (ros run --load does not pass script arguments on, hence the variables.)
;;;;
;;;; The spec format is docs/superpowers/specs/2026-11-30-mission-spec-and-report-design.md §1.
;;;; The mission works in a git worktree of the spec's project, on a new branch
;;;; cl-harness/<id>-<stamp>; the project's own working tree is not touched.
;;;; The report (Markdown and JSON), the event log and the worktree are under
;;;; CLH_MISSION_STATE (default ~/.local/share/cl-harness/missions/). Exit code: 0
;;;; done, 1 parked or failed, 2 a spec or setup error.

(require :asdf)

(asdf:load-system "cl-harness-next")

;;; CLH_MISSION_DRY_RUN=1 runs everything but the model, which gives up at once.

(defpackage #:clh-mission-run
  (:use #:cl))

(in-package #:clh-mission-run)

(defun main ()
  (let ((path (uiop:getenv "CLH_MISSION_SPEC")))
    (unless (and path (plusp (length path)))
      (format *error-output* "usage: CLH_MISSION_SPEC=mission.json ros run --load tools/mission-run.lisp~%")
      (uiop:quit 2))
    (handler-case
        (let* ((spec (cl-harness/src/agent/mission-spec:read-mission-spec path))
               (state (uiop:getenv "CLH_MISSION_STATE"))
               (dry-run-p (equal "1" (uiop:getenv "CLH_MISSION_DRY_RUN")))
               (status (cl-harness-next:run-mission-spec
                        spec :state-root (and state (plusp (length state))
                                              (uiop:ensure-directory-pathname state))
                             ;; the plumbing without a model: the worktree, cl-mcp,
                             ;; the baselines, the report — the model gives up at once
                             :step-fn (and dry-run-p
                                           (lambda (prompt)
                                             (declare (ignore prompt))
                                             "{\"type\":\"finish\",\"status\":\"give_up\",\"summary\":\"dry run\"}")))))
          (uiop:quit (if (eq status :done) 0 1)))
      (cl-harness/src/agent/mission-spec:mission-spec-error (condition)
        (format *error-output* "~A~%" condition)
        (uiop:quit 2))
      (error (condition)
        (format *error-output* "mission-run: ~A~%" condition)
        (uiop:quit 2)))))

(main)
