;;;; tests/agent/anthropic-test.lisp
;;;;
;;;; Tests for src/agent/anthropic.lisp, the Claude provider on the Anthropic
;;;; Messages API. A recording fake transport stands in for the network
;;;; (roadmap U3: no paid calls).

(defpackage #:cl-harness/tests/agent/anthropic-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:import-from #:cl-harness/src/agent/model
                #:make-chat-message
                #:complete-chat
                #:chat-response-content
                #:chat-response-role
                #:chat-response-finish-reason
                #:chat-response-prompt-tokens
                #:chat-response-completion-tokens
                #:chat-response-total-tokens
                #:model-error
                #:model-error-type
                #:model-error-message)
  (:import-from #:cl-harness/src/agent/anthropic
                #:make-anthropic-provider))

(in-package #:cl-harness/tests/agent/anthropic-test)

(defun %json (value)
  (with-output-to-string (out)
    (yason:encode value out)))

(defun %reply (text &key (stop-reason "end_turn") (stop-details "null"))
  "A Messages API response: an empty thinking block (the default display omits
the reasoning), then TEXT as a text block unless TEXT is NIL."
  (format nil "{\"id\":\"msg_01\",\"type\":\"message\",\"role\":\"assistant\",~
               \"model\":\"claude-opus-5-5\",\"content\":[{\"type\":\"thinking\",~
               \"thinking\":\"\",\"signature\":\"c2ln\"}~@[,{\"type\":\"text\",\"text\":~A}~]],~
               \"stop_reason\":~A,\"stop_details\":~A,\"usage\":{\"input_tokens\":120,~
               \"output_tokens\":30,\"cache_creation_input_tokens\":0,~
               \"cache_read_input_tokens\":8}}"
          (and text (%json text)) (%json stop-reason) stop-details))

(defun %error-body (type message &optional error-code)
  "A Messages API error envelope."
  (format nil "{\"type\":\"error\",\"error\":{\"type\":~A,\"message\":~A~
               ~@[,\"details\":{\"error_code\":~A}~]},\"request_id\":\"req_011\"}"
          (%json type) (%json message) (and error-code (%json error-code))))

(defun %transport (responses)
  "(values TRANSPORT CALLS). TRANSPORT answers each call with the next of
RESPONSES, the last one repeating: a condition is signalled; a list (BODY STATUS
. HEADERS), HEADERS an alist, is returned as (values BODY STATUS TABLE). CALLS
returns every call's (URL HEADERS BODY), the first first."
  (let ((remaining responses)
        (calls '()))
    (values (lambda (url headers body)
              (push (list url headers body) calls)
              (let ((response (if (rest remaining) (pop remaining) (first remaining))))
                (when (typep response 'condition)
                  (error response))
                (destructuring-bind (response-body status &rest response-headers) response
                  (let ((table (make-hash-table :test #'equal)))
                    (loop for (name . value) in response-headers
                          do (setf (gethash name table) value))
                    (values response-body status table)))))
            (lambda () (reverse calls)))))

(defun %provider (responses &rest arguments)
  "(values PROVIDER CALLS SLEPT): an Anthropic provider made with ARGUMENTS on
%TRANSPORT of RESPONSES. SLEPT returns the seconds it waited before each retry,
in order; it does not really wait."
  (multiple-value-bind (transport calls) (%transport responses)
    (let ((slept '()))
      (values (apply #'make-anthropic-provider
                     :api-key "sk-ant-test" :transport transport
                     :sleep-function (lambda (seconds) (push seconds slept))
                     arguments)
              calls
              (lambda () (reverse slept))))))

(defun %ask (provider &rest arguments)
  (apply #'complete-chat provider
         (list (make-chat-message "system" "You are the harness.")
               (make-chat-message "user" "Fix the bug."))
         arguments))

(defun %sent (calls &optional (index 0))
  "(values BODY HEADERS) of call INDEX: its JSON body parsed, its header table."
  (destructuring-bind (url headers body) (nth index (funcall calls))
    (declare (ignore url))
    (values (parse-json body) headers)))

(defun %turns (body)
  (mapcar (lambda (turn) (cons (gethash "role" turn) (gethash "content" turn)))
          (gethash "messages" body)))

(defun %failure (thunk)
  "The MODEL-ERROR that THUNK signals, or NIL."
  (handler-case (progn (funcall thunk) nil)
    (model-error (condition) condition)))

(deftest a-request-follows-the-messages-api
  (multiple-value-bind (provider calls)
      (%provider (list (list (%reply "{\"type\":\"finish\"}") 200)))
    (let ((response (%ask provider)))
      (testing "the reply is the text block; the thinking block is skipped"
        (ok (equal "{\"type\":\"finish\"}" (chat-response-content response)))
        (ok (equal "assistant" (chat-response-role response)))
        (ok (equal "stop" (chat-response-finish-reason response))))
      (testing "the prompt tokens include the cached input"
        (ok (= 128 (chat-response-prompt-tokens response)))
        (ok (= 30 (chat-response-completion-tokens response)))
        (ok (= 158 (chat-response-total-tokens response)))))
    (multiple-value-bind (body headers) (%sent calls)
      (testing "the endpoint and the headers"
        (ok (equal "https://api.anthropic.com/v1/messages" (first (first (funcall calls)))))
        (ok (equal "sk-ant-test" (gethash "x-api-key" headers)))
        (ok (equal "2026-10-21" (gethash "anthropic-version" headers)))
        (ok (equal "application/json" (gethash "content-type" headers))))
      (testing "the body: the system prompt apart, the turns, the token ceiling"
        (ok (equal "claude-opus-5-5" (gethash "model" body)))
        (ok (= 16000 (gethash "max_tokens" body)))
        (ok (equal "You are the harness." (gethash "system" body)))
        (ok (equal '(("user" . "Fix the bug.")) (%turns body))))
      (testing "neither temperature nor thinking is sent"
        (ok (null (nth-value 1 (gethash "temperature" body))))
        (ok (null (nth-value 1 (gethash "thinking" body))))))))

(deftest openai-style-messages-become-alternating-turns
  (multiple-value-bind (provider calls) (%provider (list (list (%reply "ok") 200)))
    (let ((messages (list (make-chat-message "system" "A")
                          (make-chat-message "user" "u1")
                          (make-chat-message "user" "u2")
                          (make-chat-message "system" "B")
                          (make-chat-message "assistant" "a1")
                          (make-chat-message "user" "u3"))))
      (complete-chat provider messages)
      (let ((body (%sent calls)))
        (ok (equal (format nil "A~%~%B") (gethash "system" body)))
        (ok (equal (list (cons "user" (format nil "u1~%~%u2"))
                         (cons "assistant" "a1")
                         (cons "user" "u3"))
                   (%turns body))))
      (ok (equal "u1" (gethash "content" (second messages)))
          "the caller's messages are unchanged")))
  (testing "a conversation that does not open with the user is refused before any request"
    (multiple-value-bind (provider calls) (%provider (list (list (%reply "ok") 200)))
      (ok (handler-case
              (progn (complete-chat provider (list (make-chat-message "assistant" "hi"))) nil)
            (error () t)))
      (ok (null (funcall calls))))))

(deftest effort-is-sent-and-temperature-is-not
  (multiple-value-bind (provider calls)
      (%provider (list (list (%reply "ok") 200)) :effort "high")
    (%ask provider :temperature 0.0)
    (%ask provider :reasoning-effort "low")
    (let ((plain (%sent calls 0))
          (lowered (%sent calls 1)))
      (ok (null (nth-value 1 (gethash "temperature" plain))))
      (ok (equal "high" (gethash "effort" (gethash "output_config" plain))))
      (ok (equal "low" (gethash "effort" (gethash "output_config" lowered))))))
  (multiple-value-bind (provider calls) (%provider (list (list (%reply "ok") 200)))
    (%ask provider)
    (ok (null (nth-value 1 (gethash "output_config" (%sent calls))))
        "no effort: the model's own default"))
  (ok (handler-case (progn (make-anthropic-provider :api-key "k" :effort "hihg") nil)
        (error () t))
      "a misspelt effort is refused before any request"))

(deftest fallbacks-are-on-for-the-models-that-take-them
  (testing "claude-opus-5-5: the API's default route, under its beta"
    (multiple-value-bind (provider calls) (%provider (list (list (%reply "ok") 200)))
      (%ask provider)
      (multiple-value-bind (body headers) (%sent calls)
        (ok (equal "default" (gethash "fallbacks" body)))
        (ok (equal "server-side-fallback-2026-07-01" (gethash "anthropic-beta" headers))))))
  (testing "claude-haiku-5-5 takes none, so none is sent"
    (multiple-value-bind (provider calls)
        (%provider (list (list (%reply "ok") 200)) :model "claude-haiku-5-5")
      (%ask provider)
      (multiple-value-bind (body headers) (%sent calls)
        (ok (null (nth-value 1 (gethash "fallbacks" body))))
        (ok (null (nth-value 1 (gethash "anthropic-beta" headers)))))))
  (testing "named models go in the array form, beside other betas; NIL turns them off"
    (multiple-value-bind (provider calls)
        (%provider (list (list (%reply "ok") 200))
                   :fallbacks '("claude-opus-4-8") :betas '("example-beta-2026-01-01"))
      (%ask provider)
      (multiple-value-bind (body headers) (%sent calls)
        (ok (equal '("claude-opus-4-8")
                   (mapcar (lambda (entry) (gethash "model" entry)) (gethash "fallbacks" body))))
        (ok (equal "example-beta-2026-01-01,server-side-fallback-2026-07-01"
                   (gethash "anthropic-beta" headers)))))
    (multiple-value-bind (provider calls)
        (%provider (list (list (%reply "ok") 200)) :fallbacks nil)
      (%ask provider)
      (ok (null (nth-value 1 (gethash "fallbacks" (%sent calls))))))))

(deftest a-refusal-is-a-model-error-and-is-not-retried
  (multiple-value-bind (provider calls)
      (%provider (list (list (%reply nil :stop-reason "refusal"
                                         :stop-details
                                         (format nil "{\"type\":\"refusal\",~
                                                      \"category\":\"cyber\",~
                                                      \"explanation\":\"Declined.\"}"))
                             200)))
    (let ((failure (%failure (lambda () (%ask provider)))))
      (ok (eq :refusal (model-error-type failure)))
      (ok (search "cyber" (model-error-message failure)))
      (ok (search "Declined." (model-error-message failure))))
    (ok (= 1 (length (funcall calls))))))

(deftest failures-are-classified-by-status
  (flet ((outcome (status body &rest headers)
           (multiple-value-bind (provider calls) (%provider (list (list* body status headers)))
             (let ((failure (%failure (lambda () (%ask provider)))))
               (list (and failure (model-error-type failure)) (length (funcall calls)))))))
    (testing "the caller's errors are not retried"
      (ok (equal '(:auth-failed 1)
                 (outcome 401 (%error-body "authentication_error" "invalid x-api-key"))))
      (ok (equal '(:http-client-error 1)
                 (outcome 400 (%error-body "invalid_request_error" "prompt is too long"))))
      (ok (equal '(:http-client-error 1)
                 (outcome 404 (%error-body "not_found_error" "model: claude-x"))))
      (ok (equal '(:spend-limit 1)
                 (outcome 429 (%error-body "rate_limit_error" "spend cap reached"
                                           "enforced_spend_limit_reached"))))
      (ok (equal '(:malformed-response 1) (outcome 200 "<html>bad gateway</html>"))))
    (testing "transient errors are retried twice"
      (ok (equal '(:rate-limited 3) (outcome 429 (%error-body "rate_limit_error" "slow down"))))
      (ok (equal '(:http-server-error 3) (outcome 529 (%error-body "overloaded_error" "Overloaded"))))
      (ok (equal '(:http-server-error 3) (outcome 502 "<html>bad gateway</html>")))))
  (testing "the message names the API's error type, its message and the request"
    (let ((failure (%failure
                    (lambda ()
                      (%ask (%provider (list (list (%error-body "invalid_request_error"
                                                                "prompt is too long")
                                                   400))))))))
      (ok (search "invalid_request_error" (model-error-message failure)))
      (ok (search "prompt is too long" (model-error-message failure)))
      (ok (search "req_011" (model-error-message failure))))))

(deftest transient-failures-wait-before-the-retry
  (testing "half a second, then doubled"
    (multiple-value-bind (provider calls slept)
        (%provider (list (make-condition 'usocket:connection-refused-error :socket nil)
                         (make-condition 'usocket:timeout-error :socket nil)
                         (list (%reply "ok") 200)))
      (ok (equal "ok" (chat-response-content (%ask provider))))
      (ok (= 3 (length (funcall calls))))
      (ok (equal '(0.5 1.0) (funcall slept)))))
  (testing "a connection that breaks off mid-reply"
    (multiple-value-bind (provider calls)
        (%provider (list (make-condition 'end-of-file :stream (make-string-input-stream ""))
                         (list (%reply "ok") 200)))
      (ok (equal "ok" (chat-response-content (%ask provider))))
      (ok (= 2 (length (funcall calls))))))
  (testing "the retry-after header's seconds"
    (multiple-value-bind (provider calls slept)
        (%provider (list (list (%error-body "rate_limit_error" "slow down") 429
                               '("retry-after" . "3"))
                         (list (%reply "ok") 200)))
      (ok (equal "ok" (chat-response-content (%ask provider))))
      (ok (= 2 (length (funcall calls))))
      (ok (equal '(3) (funcall slept)))))
  (testing "x-should-retry false, or retry-p NIL, means one attempt"
    (multiple-value-bind (provider calls)
        (%provider (list (list (%error-body "api_error" "Internal error") 500
                               '("x-should-retry" . "false"))))
      (ok (eq :http-server-error (model-error-type (%failure (lambda () (%ask provider))))))
      (ok (= 1 (length (funcall calls)))))
    (multiple-value-bind (provider calls)
        (%provider (list (list (%error-body "api_error" "Internal error") 500)) :retry-p nil)
      (%failure (lambda () (%ask provider)))
      (ok (= 1 (length (funcall calls))))))
  (testing "a reply without text was billed, so it is not resent; a cut-off one is length"
    (multiple-value-bind (provider calls)
        (%provider (list (list (%reply nil :stop-reason "max_tokens") 200)
                         (list (%reply "ok") 200)))
      (ok (eq :empty-content (model-error-type (%failure (lambda () (%ask provider))))))
      (ok (= 1 (length (funcall calls)))))
    (ok (equal "length"
               (chat-response-finish-reason
                (%ask (%provider (list (list (%reply "{\"type\":" :stop-reason "max_tokens")
                                             200)))))))))
