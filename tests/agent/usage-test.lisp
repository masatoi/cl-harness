;;;; tests/agent/usage-test.lisp
;;;;
;;;; Tests for src/agent/usage.lisp: the price table, CALL-MODEL's report of
;;;; every billed reply to the bound recorder, and the refusal of a call that
;;;; could pass the USD budget. Providers run on fake transports (roadmap U3).

(defpackage #:cl-harness/tests/agent/usage-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/model
                #:make-openai-provider
                #:make-chat-message
                #:chat-response-content
                #:model-error
                #:model-error-type)
  (:import-from #:cl-harness/src/agent/anthropic
                #:make-anthropic-provider)
  (:import-from #:cl-harness/src/agent/usage
                #:find-model-price
                #:call-usd
                #:call-model
                #:make-usage-recorder
                #:*usage-recorder*
                #:model-budget-exhausted))

(in-package #:cl-harness/tests/agent/usage-test)

(defun %claude-reply (text &key (stop-reason "end_turn") (model "claude-opus-5-5")
                               (output-tokens 30))
  "A Messages API reply that used 128 input tokens (8 of them cached) and
OUTPUT-TOKENS output tokens; TEXT NIL leaves only a thinking block."
  (format nil "{\"type\":\"message\",\"role\":\"assistant\",\"model\":~S,~
               \"content\":[{\"type\":\"thinking\",\"thinking\":\"\"}~
               ~@[,{\"type\":\"text\",\"text\":~S}~]],\"stop_reason\":~S,~
               \"usage\":{\"input_tokens\":120,\"output_tokens\":~D,~
               \"cache_creation_input_tokens\":0,\"cache_read_input_tokens\":8}}"
          model text stop-reason output-tokens))

(defun %provider (bodies &rest arguments)
  "(values PROVIDER CALLS): a provider (Anthropic unless ARGUMENTS make an
OpenAI-compatible one with :openai t) answering each request with the next of
BODIES (status 200, the last repeating); CALLS counts the requests."
  (let ((remaining bodies)
        (calls 0))
    (flet ((transport (url headers body)
             (declare (ignore url headers body))
             (incf calls)
             (values (if (rest remaining) (pop remaining) (first remaining))
                     200 (make-hash-table :test #'equal))))
      (values (if (getf arguments :openai)
                  (make-openai-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                        :model "/models/Qwen3.8-27B-NVFP4"
                                        :transport #'transport)
                  (apply #'make-anthropic-provider :api-key "sk-ant-test"
                         :transport #'transport arguments))
              (lambda () calls)))))

(defun %ask (provider)
  (call-model provider (list (make-chat-message "system" "You are the harness.")
                             (make-chat-message "user" "Fix the bug."))))

(defun %close-p (expected actual)
  (and (numberp actual) (< (abs (- expected actual)) 1d-9)))

(deftest prices-follow-the-table
  (let ((opus (find-model-price "claude-opus-5-5"))
        (haiku (find-model-price "claude-haiku-5-5")))
    (ok (= 4 (call-usd opus 1000000 0)))
    (ok (= 20 (call-usd opus 0 1000000)))
    (testing "Claude Haiku 5.5 costs more past 100K input tokens"
      (ok (= 1/100 (call-usd haiku 100000 0)))
      (ok (= 1/10 (call-usd haiku 200000 0)))
      (ok (= (+ 1/10 5/2) (call-usd haiku 200000 1000000)))))
  (ok (null (find-model-price "/models/Qwen3.8-27B-NVFP4")) "a local model has no price"))

(deftest every-billed-reply-is-recorded
  (testing "a reply: its tokens, its cost, and the reservation for a call like it"
    (let ((payloads '()))
      (let ((*usage-recorder* (make-usage-recorder :emit (lambda (payload) (push payload payloads)))))
        (ok (equal "ok" (chat-response-content (%ask (%provider (list (%claude-reply "ok"))))))))
      (ok (= 1 (length payloads)))
      (let ((payload (first payloads)))
        (ok (equal "model_usage" (gethash "kind" payload)))
        (ok (equal "claude-opus-5-5" (gethash "model" payload)))
        (ok (= 128 (gethash "input_tokens" payload)))
        (ok (= 30 (gethash "output_tokens" payload)))
        (ok (= 16000 (gethash "max_tokens" payload)))
        (ok (%close-p (/ (+ (* 128 4) (* 30 20)) 1d6) (gethash "usd" payload)))
        (ok (%close-p (/ (+ (* 160 4) (* 16000 20)) 1d6) (gethash "reserve_usd" payload))))))
  (testing "the model that answered sets the price (a server-side fallback)"
    (let ((payloads '()))
      (let ((*usage-recorder* (make-usage-recorder :emit (lambda (payload) (push payload payloads)))))
        (%ask (%provider (list (%claude-reply "ok" :model "claude-opus-4-8")))))
      (ok (equal "claude-opus-4-8" (gethash "model" (first payloads))))
      (ok (%close-p (/ (+ (* 128 5) (* 30 25)) 1d6) (gethash "usd" (first payloads))))))
  (testing "a refused or textless reply is billed, so it is recorded, then signalled"
    (dolist (reply (list (%claude-reply nil :stop-reason "refusal")
                         (%claude-reply nil :stop-reason "max_tokens")))
      (let ((payloads '()))
        (multiple-value-bind (provider calls) (%provider (list reply))
          (let ((*usage-recorder* (make-usage-recorder
                                   :emit (lambda (payload) (push payload payloads)))))
            (ok (typep (handler-case (progn (%ask provider) nil)
                         (model-error (condition) condition))
                       'model-error)))
          (ok (= 1 (funcall calls)) "the provider does not resend a billed reply"))
        (ok (= 1 (length payloads)))
        (ok (= 30 (gethash "output_tokens" (first payloads)))))))
  (testing "a local model's calls are counted, at no known price"
    (let ((payloads '()))
      (let ((*usage-recorder* (make-usage-recorder :emit (lambda (payload) (push payload payloads)))))
        (%ask (%provider (list (concatenate 'string
                                            "{\"choices\":[{\"message\":{\"role\":\"assistant\","
                                            "\"content\":\"hi\"},\"finish_reason\":\"stop\"}],"
                                            "\"usage\":{\"prompt_tokens\":10,"
                                            "\"completion_tokens\":2,\"total_tokens\":12}}"))
                         :openai t)))
      (ok (= 10 (gethash "input_tokens" (first payloads))))
      (ok (= 2 (gethash "output_tokens" (first payloads))))
      (multiple-value-bind (usd present) (gethash "usd" (first payloads))
        (ok (and present (null usd)) "usd is null"))))
  (testing "without a recorder, CALL-MODEL is COMPLETE-CHAT"
    (ok (equal "ok" (chat-response-content (%ask (%provider (list (%claude-reply "ok")))))))))

(deftest a-call-that-could-pass-the-budget-is-not-sent
  (testing "spent plus the call's reservation over the budget"
    (multiple-value-bind (provider calls) (%provider (list (%claude-reply "ok")))
      ;; the reservation: 16000 output tokens at $20 per million alone is $0.32
      (let ((*usage-recorder* (make-usage-recorder :emit #'identity
                                                   :max-usd 1/2 :spent-usd 1/5)))
        (ok (typep (handler-case (progn (%ask provider) nil)
                     (model-budget-exhausted (condition) condition))
                   'model-budget-exhausted)))
      (ok (zerop (funcall calls)))))
  (testing "what this step already spent counts"
    ;; each call reserves about $0.02 (1000 output tokens at $20 per million)
    ;; and spends about $0.0205: the second no longer fits in $0.03
    (multiple-value-bind (provider calls)
        (%provider (list (%claude-reply "ok" :output-tokens 1000)) :max-tokens 1000)
      (let ((*usage-recorder* (make-usage-recorder :emit #'identity :max-usd 3/100)))
        (%ask provider)
        (ok (eq :budget-exhausted
                (handler-case (progn (%ask provider) nil)
                  (model-error (condition) (model-error-type condition))))))
      (ok (= 1 (funcall calls)))))
  (testing "a budget on a model without a price cannot be kept, so nothing is sent"
    (multiple-value-bind (provider calls) (%provider (list "{}") :openai t)
      (let ((*usage-recorder* (make-usage-recorder :emit #'identity :max-usd 5)))
        (ok (typep (handler-case (progn (%ask provider) nil)
                     (model-budget-exhausted (condition) condition))
                   'model-budget-exhausted)))
      (ok (zerop (funcall calls))))))
