;;;; run-template-bench.lisp — drive the template dial against a benchmarks/
;;;; fixture sandbox. Targets are injected via CLH_TARGETS_JSON (a JSON array
;;;; of target specs) until the dispatcher lands (P4 adds CLH_DISPATCH=1).
;;;;   env: CL_HARNESS_LLM_* MCP_PROJECT_ROOT CLH_SYSTEM CLH_TEST_SYSTEM
;;;;        CLH_GOAL CLH_TARGETS_JSON [CLH_SOURCE_FILES=src/main.lisp,...]
;;;;   ros run --load tools/run-template-bench.lisp

(require :asdf)
(asdf:load-system :cl-harness)
;; template-policy is not reachable from the cl-harness-agent facade
;; (adaptive wiring is a follow-up), so pull its package in explicitly;
;; it drags template-protocol and template-body along.
(asdf:load-system "cl-harness/src/agent/template-policy")

(defpackage #:run-template-bench (:use #:cl #:cl-harness-agent))
(in-package #:run-template-bench)

(defun env (n &optional default)
  (or (uiop:getenv n) default (error "missing ~A" n)))

(defun thinking-off ()
  (let ((ctk (make-hash-table :test 'equal))
        (top (make-hash-table :test 'equal)))
    (setf (gethash "enable_thinking" ctk) 'yason:false
          (gethash "chat_template_kwargs" top) ctk)
    top))

(defparameter *provider*
  (make-openai-provider :base-url (env "CL_HARNESS_LLM_BASE_URL")
                        :api-key (env "CL_HARNESS_LLM_API_KEY")
                        :model (env "CL_HARNESS_LLM_MODEL")
                        :max-tokens 2048
                        :extra-body (thinking-off)))

(defun parse-target (h)
  (cl-harness/src/agent/template-protocol:make-edit-target
   :kind (intern (string-upcase (gethash "kind" h "body")) :keyword)
   :symbol (gethash "symbol" h)
   :file (gethash "file" h)
   :form-type (gethash "form_type" h "defun")
   :form-name (gethash "form_name" h)
   :head (gethash "head" h)
   :contract (gethash "contract" h)
   :payload (let ((p (gethash "payload" h)))
              (when (hash-table-p p)
                (loop for k being the hash-keys of p using (hash-value v)
                      append (list (intern (string-upcase k) :keyword) v))))))

(defun targets-from-env ()
  ;; parse-json pins arrays to lists, so the decoded array maps directly.
  (let ((json (uiop:getenv "CLH_TARGETS_JSON")))
    (when (and json (plusp (length json)))
      (mapcar #'parse-target (cl-harness/src/agent/json:parse-json json)))))

(defun source-files ()
  (uiop:split-string (env "CLH_SOURCE_FILES" "src/main.lisp")
                     :separator ","))

(defun policy-factory (mission)
  (declare (ignore mission))
  (make-instance
   'cl-harness/src/agent/template-policy:template-fix-policy
   :system (env "CLH_SYSTEM") :test-system (env "CLH_TEST_SYSTEM")
   :goal (env "CLH_GOAL" "fix the failing tests")
   ;; 2-arg snippet contract: the FSM hands each call the current
   ;; template's own system prompt (body / head / ... differ).
   :snippet-fn (lambda (system-prompt user-prompt)
                 (funcall (make-judge-fn *provider*
                                         :system-prompt system-prompt)
                          user-prompt))
   :targets (targets-from-env)
   :source-files (source-files)
   :clear-fasls t :k 3))

(defun env-factory (mission log)
  (declare (ignore mission))
  (make-cl-mcp-environment :condition :runtime-native :event-log log))

(defun governor-factory (mission)
  (declare (ignore mission))
  ;; The FSM's own K+park bounds futility; relax the governor's guards.
  (make-instance 'governor :max-actions 300
                 :max-consecutive-failed-patches nil
                 :max-stalled-verify-cycles nil
                 :max-consecutive-identical-actions nil))

(defun main ()
  (let* ((log-path (merge-pathnames
                    (format nil "tmplbench-~A.jsonl" (get-universal-time))
                    (uiop:temporary-directory)))
         (mission (make-instance 'mission :id "template-bench"
                                 :goal (env "CLH_GOAL" "fix the failing tests")
                                 :log-path log-path))
         (queue (make-instance 'mission-queue)))
    (enqueue-mission queue mission)
    (format t "~&;;; template-bench log: ~A~%" log-path)
    (finish-output)
    (multiple-value-bind (status reason)
        (run-mission mission queue
                     :environment-factory #'env-factory
                     :policy-factory #'policy-factory
                     :governor-factory #'governor-factory
                     :max-steps 300)
      (format t "~&;;; status : ~A~%;;; reason : ~A~%" status reason)
      (finish-output)
      (uiop:quit (if (eq status :done) 0 1)))))

(main)
