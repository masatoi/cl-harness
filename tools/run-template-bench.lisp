;;;; run-template-bench.lisp — drive the template dial against a benchmarks/
;;;; fixture sandbox. Three explicit modes (highest precedence first, no
;;;; silent fallback):
;;;;   CLH_TARGETS_JSON  injected targets (a JSON array of target specs)
;;;;   CLH_DISPATCH=1    diagnosis dispatcher picks kind + target (Task 11)
;;;;   CLH_DISCOVER=1    stub discovery over CLH_SOURCE_FILES
;;;;   env: CL_HARNESS_LLM_* MCP_PROJECT_ROOT CLH_SYSTEM CLH_TEST_SYSTEM
;;;;        CLH_GOAL [CLH_SOURCE_FILES=src/main.lisp,...]
;;;;   ros run --load tools/run-template-bench.lisp

(require :asdf)
;; :cl-harness depends on template-policy/head/clause/dispatch directly
;; (cl-harness.asd), so all template kinds are registered by this load.
(asdf:load-system :cl-harness)

(defpackage #:run-template-bench (:use #:cl #:cl-harness-agent))
(in-package #:run-template-bench)

(defun env (n &optional default)
  (or (uiop:getenvp n) default (uiop:die 2 "missing ~A" n)))

(defparameter *mode*
  ;; explicit precedence: injected > dispatch > discover; anything else
  ;; is a usage error at startup, never a silent fallback.
  (cond ((uiop:getenvp "CLH_TARGETS_JSON") :injected)
        ((equal (uiop:getenv "CLH_DISPATCH") "1") :dispatch)
        ((equal (uiop:getenv "CLH_DISCOVER") "1") :discover)
        (t (uiop:die 2 "set CLH_TARGETS_JSON (injected targets), ~
CLH_DISPATCH=1 (dispatcher), or CLH_DISCOVER=1 (stub discovery)"))))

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
  (let ((kind (intern (string-upcase (gethash "kind" h "body")) :keyword)))
    ;; eager kind validation: a typo'd kind dies with a clear error at
    ;; startup instead of mid-run
    (cl-harness/src/agent/template-protocol:find-template kind)
    (cl-harness/src/agent/template-protocol:make-edit-target
     :kind kind
     :symbol (gethash "symbol" h)
     :file (gethash "file" h)
     :form-type (gethash "form_type" h "defun")
     :form-name (gethash "form_name" h)
     :head (gethash "head" h)
     :contract (gethash "contract" h)
     :payload (let ((p (gethash "payload" h)))
                (when (hash-table-p p)
                  (loop for k being the hash-keys of p using (hash-value v)
                        append (list (intern (string-upcase k) :keyword) v)))))))

(defun targets-from-env ()
  ;; parse-json pins arrays to lists, so the decoded array maps directly.
  (let ((json (uiop:getenvp "CLH_TARGETS_JSON")))
    (when json
      (mapcar #'parse-target (cl-harness/src/agent/json:parse-json json)))))

(defun source-files ()
  (remove "" (uiop:split-string (env "CLH_SOURCE_FILES" "src/main.lisp")
                                :separator ",")
          :test #'equal))

(defun policy-factory (mission)
  (declare (ignore mission))
  (make-instance
   'cl-harness/src/agent/template-policy:template-fix-policy
   :system (env "CLH_SYSTEM") :test-system (env "CLH_TEST_SYSTEM")
   :goal (env "CLH_GOAL" "fix the failing tests")
   ;; 2-arg snippet contract: the FSM hands each call the current
   ;; template's own system prompt (body / head / ... differ).
   :snippet-fn (cl-harness/src/agent/judge:make-snippet-fn *provider*)
   :targets (when (eq *mode* :injected) (targets-from-env))
   ;; 1-arg dispatch contract (prompt → raw reply); the dispatch system
   ;; prompt is pinned to the template vocabulary.
   :dispatch-fn
   (when (eq *mode* :dispatch)
     (cl-harness/src/agent/judge:make-judge-fn
      *provider*
      :system-prompt
      cl-harness/src/agent/template-dispatch:+dispatch-system-prompt+))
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
    (format t "~&;;; mode : ~(~A~)~%;;; template-bench log: ~A~%"
            *mode* log-path)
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
