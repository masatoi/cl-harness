;;;; run-tdd-template.lisp — TDD bootstrap with the dispatch-enabled
;;;; template-fix-policy (Task 15 authoring+dispatch e2e). Same as
;;;; run-tdd.lisp: the LLM authors failing tests (gated RED-first +
;;;; review); the difference is the inner fix dial's :fix-policy also
;;;; carries a :dispatch-fn, so when stub discovery finds nothing (the
;;;; SUT has no degenerate stub — only an exported-but-undefined
;;;; symbol) the diagnosis dispatcher picks a template kind + target
;;;; (typically :insert-definition for a brand-new symbol) instead of
;;;; falling straight to the final clean gate.
;;;; Needs CL_HARNESS_LLM_* + MCP_PROJECT_ROOT(=stub project).
;;;;   ros run --load run-tdd-template.lisp

(require :asdf)
(asdf:load-system :cl-harness-next)
;; :cl-harness depends on template-policy/head/clause/insert/dispatch
;; directly (cl-harness.asd), so all template kinds are registered.
(asdf:load-system :cl-harness)

(defpackage #:run-tdd-template (:use #:cl #:cl-harness-next))
(in-package #:run-tdd-template)

(defun env (n) (or (uiop:getenv n) (error "missing ~A" n)))

(defun thinking-off ()
  (let ((ctk (make-hash-table :test 'equal)) (top (make-hash-table :test 'equal)))
    (setf (gethash "enable_thinking" ctk) 'yason:false
          (gethash "chat_template_kwargs" top) ctk)
    top))

(defparameter *provider*
  (make-openai-provider :base-url (env "CL_HARNESS_LLM_BASE_URL")
                        :api-key (env "CL_HARNESS_LLM_API_KEY")
                        :model (env "CL_HARNESS_LLM_MODEL")
                        :max-tokens 2048 :extra-body (thinking-off)))

(defparameter *system* "clh-demo")
(defparameter *test-system* "clh-demo/tests")

(defun env-factory (mission log)
  (declare (ignore mission))
  (make-cl-mcp-environment :condition :runtime-native :event-log log))

(defun policy-factory (mission)
  (make-instance 'cl-harness/src/agent/authoring-policy:authoring-policy
   :mode :tdd
   :goal (mission-goal mission)
   :system *system* :test-system *test-system*
   :source-file "src/main.lisp"
   :test-file "tests/main-test.lisp"
   :test-package "clh-demo/tests/main-test"
   :author-fn (make-judge-fn
               *provider*
               :system-prompt
               cl-harness/src/agent/authoring-policy:+test-author-system-prompt+)
   :reviewer (make-instance 'cl-harness/src/agent/review-oracle:review-oracle
              :judge-fn (make-judge-fn *provider*)
              :profile (list :id :tests-review :strictness :strict
                             :instructions
                             "Approve only rove tests that genuinely assert the goal."))
   :fix-policy (make-instance 'cl-harness/src/agent/template-policy:template-fix-policy
                :system *system* :test-system *test-system*
                ;; 2-arg snippet contract: the FSM hands each call the
                ;; current template's own system prompt.
                :snippet-fn (cl-harness/src/agent/judge:make-snippet-fn
                             *provider*)
                ;; 1-arg dispatch contract (prompt -> raw reply); picks
                ;; template kind + target when stub discovery finds
                ;; nothing to fix.
                :dispatch-fn
                (cl-harness/src/agent/judge:make-judge-fn
                 *provider*
                 :system-prompt
                 cl-harness/src/agent/template-dispatch:+dispatch-system-prompt+)
                :source-files (list "src/main.lisp") :clear-fasls t :k 3)
   :clear-fasls t :k 3))

(defun governor-factory (mission)
  (declare (ignore mission))
  (make-instance 'governor :max-actions 300
                 :max-consecutive-failed-patches nil
                 :max-stalled-verify-cycles nil
                 :max-consecutive-identical-actions nil))

(defun main ()
  (let* ((log-path (merge-pathnames (format nil "tdd-template-~A.jsonl" (get-universal-time))
                                    (uiop:temporary-directory)))
         (mission (make-instance 'mission :id "tdd-template-clamp"
                    :goal "Add and test a clamp function (clamp x lo hi) that returns x restricted to the inclusive range [lo, hi]."
                    :acceptance-criteria (list "clh-demo/tests is green")
                    :log-path log-path))
         (queue (make-instance 'mission-queue)))
    (enqueue-mission queue mission)
    (format t "~&;;; tdd-template log: ~A~%" log-path) (finish-output)
    (multiple-value-bind (status reason)
        (run-mission mission queue
                     :environment-factory #'env-factory
                     :policy-factory #'policy-factory
                     :governor-factory #'governor-factory
                     :max-steps 300)
      (format t "~&;;; STATUS: ~A~%;;; REASON: ~A~%" status reason)
      (finish-output)
      (uiop:quit (if (eq status :done) 0 1)))))

(main)
