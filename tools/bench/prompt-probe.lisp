;;;; tools/bench/prompt-probe.lisp — resample a guided run's last step prompt.
;;;;
;;;; Rebuilds the prompt the guided dial built at a run's last step (world
;;;; model replayed from the run's events.jsonl, tool list from the e22cf9e
;;;; golden tools/list) and samples the served model on it K times, printing
;;;; how each reply begins and whether it parses as an action. A prompt-level
;;;; A/B for the reply-format layer: no mission, a few calls per variant.
;;;;
;;;;   PROBE_RUNS="RUN-DIR ..."          rebuild and sample each run's last prompt
;;;;   PROBE_PROMPT_FILES="FILE ..."     sample saved prompts instead
;;;;   PROBE_K=4                         samples per prompt and variant
;;;;   PROBE_OUT=DIR/                    where rebuilt prompts (and replies) go
;;;;   PROBE_DUMP=1                      also save every reply
;;;;   PROBE_JSON_MODE=1                 response_format json_object
;;;;   PROBE_REMINDER=1                  also sample with a closing format line
;;;;   CL_HARNESS_LLM_BASE_URL / _API_KEY / _MODEL
;;;;
;;;;   ros run --load tools/bench/prompt-probe.lisp
;;;;
;;;; The prompt is rebuilt from the CURRENT tree's context compiler, so a run
;;;; made by an older harness shows today's view of its state. Sequential calls
;;;; only (the local endpoint). Used for docs/benchmarks/
;;;; results-2026-11-30-phase2-pilot.md § P2b.

(require :asdf)
(asdf:load-system "cl-harness")
(asdf:load-system "cl-harness-next")

(defpackage #:clh-prompt-probe
  (:use #:cl))

(in-package #:clh-prompt-probe)

(defun env (name &optional default)
  "The non-empty value of environment variable NAME, else DEFAULT."
  (let ((value (uiop:getenv name)))
    (if (and value (plusp (length value))) value default)))

(defun golden-tools ()
  "The e22cf9e tools/list descriptors."
  (let* ((path (merge-pathnames "tests/compat/golden/e22cf9e/base/02-tools-list.json"
                                (asdf:system-source-directory "cl-harness")))
         (response (cl-harness/src/agent/json:parse-json (uiop:read-file-string path))))
    (coerce (gethash "tools" (gethash "result" response)) 'list)))

(defun offline-environment (sandbox)
  "A cl-mcp environment with no client: enough for the action space the view lists."
  (let ((tools (golden-tools)))
    (make-instance 'cl-harness/src/agent/environment::cl-mcp-environment
                   :client nil
                   :space (cl-harness/src/agent/action-space::make-action-space
                           :runtime-native
                           :available-tools (mapcar (lambda (d) (gethash "name" d)) tools))
                   :tools tools
                   :project-root sandbox)))

(defun last-step-prompt (run-dir)
  "The guided step prompt for RUN-DIR's final state."
  (let* ((world-model (cl-harness/src/agent/world-model::build-world-model
                       (merge-pathnames "events.jsonl" run-dir)))
         (policy (make-instance 'cl-harness-next:guided-policy
                                :system "cl-spec" :test-system "cl-spec/tests"
                                :step-fn #'identity :clear-fasls t))
         (kernel (make-instance 'cl-harness/src/agent/kernel::kernel
                                :environment (offline-environment
                                              (namestring (merge-pathnames "sandbox/" run-dir)))
                                :world-model world-model
                                :policy policy)))
    (cl-harness-next/src/llm-policies::%step-prompt policy kernel)))

(defun extra-body ()
  "Thinking off, as the bench sends it, plus response_format under PROBE_JSON_MODE."
  (let ((kwargs (make-hash-table :test 'equal))
        (body (make-hash-table :test 'equal)))
    (setf (gethash "enable_thinking" kwargs) 'yason:false
          (gethash "chat_template_kwargs" body) kwargs)
    (when (env "PROBE_JSON_MODE")
      (let ((format (make-hash-table :test 'equal)))
        (setf (gethash "type" format) "json_object"
              (gethash "response_format" body) format)))
    body))

(defun step-fn ()
  "The guided dial's step function against the configured endpoint."
  (cl-harness-next:make-judge-fn
   (cl-harness-agent:make-openai-provider
    :base-url (env "CL_HARNESS_LLM_BASE_URL")
    :api-key (env "CL_HARNESS_LLM_API_KEY")
    :model (env "CL_HARNESS_LLM_MODEL")
    :max-tokens 8192
    :extra-body (extra-body))
   :system-prompt cl-harness-next:+guided-system-prompt+))

(defun one-line (text limit)
  (let ((flat (substitute #\Space #\Newline text)))
    (subseq flat 0 (min limit (length flat)))))

(defun sample (fn prompt k name label)
  "Sample FN on PROMPT K times; print each reply's start and the parse count."
  (let ((parsed-count 0))
    (dotimes (i k)
      (let* ((reply (handler-case (funcall fn prompt)
                      (error (c) (format nil "<transport error: ~A>" c))))
             (parsed (handler-case
                         (progn (cl-harness/src/agent/action::parse-action reply) t)
                       (error () nil))))
        (when parsed (incf parsed-count))
        (when (env "PROBE_DUMP")
          (with-open-file (out (format nil "~A~A.~A.~D.reply.txt" (env "PROBE_OUT" "./")
                                       name label (1+ i))
                               :direction :output :if-exists :supersede)
            (write-string reply out)))
        (format t "  ~A #~D ~:[PROSE~;json ~] ~D chars ~S~%"
                label (1+ i) parsed (length reply) (one-line reply 140))
        (finish-output)))
    (format t "  ~A: ~D/~D parse~%" label parsed-count k)))

(defparameter +reminder+
  (format nil "~2%Reply now with EXACTLY ONE JSON action object and nothing else."))

(defun probe (fn prompt k name)
  (let ((label (if (env "PROBE_JSON_MODE") "json-mode" "as-is")))
    (sample fn prompt k name label)
    (when (env "PROBE_REMINDER")
      (sample fn (concatenate 'string prompt +reminder+) k name (concatenate 'string label
                                                                             "+reminder")))))

(let ((k (parse-integer (env "PROBE_K" "4")))
      (fn (step-fn)))
  (dolist (file (uiop:split-string (env "PROBE_PROMPT_FILES" "") :separator " "))
    (unless (string= file "")
      (let ((prompt (uiop:read-file-string file)))
        (format t "== ~A: ~D chars~%" file (length prompt))
        (probe fn prompt k (pathname-name file)))))
  (dolist (run (uiop:split-string (env "PROBE_RUNS" "") :separator " "))
    (unless (string= run "")
      (let* ((dir (uiop:ensure-directory-pathname run))
             (name (car (last (pathname-directory dir))))
             (prompt (last-step-prompt dir)))
        (format t "== ~A: ~D chars~%" run (length prompt))
        (with-open-file (out (format nil "~A~A.prompt.txt" (env "PROBE_OUT" "./") name)
                             :direction :output :if-exists :supersede)
          (write-string prompt out))
        (probe fn prompt k name)))))

(uiop:quit 0)
