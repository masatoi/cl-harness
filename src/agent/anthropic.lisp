;;;; src/agent/anthropic.lisp
;;;;
;;;; A Claude provider on the Anthropic Messages API (roadmap Phase 6). It
;;;; answers COMPLETE-CHAT as the OpenAI-compatible provider does, so the
;;;; policies and the judge glue do not change: the OpenAI-style system, user
;;;; and assistant messages become the request's system field and its
;;;; alternating turns, and the reply's text blocks become the CHAT-RESPONSE
;;;; content. Raw HTTP through the same transport contract, since Common Lisp
;;;; has no official SDK. Tested only through fake transports (roadmap U3: no
;;;; paid calls). Design: docs/superpowers/specs/2026-11-30-anthropic-adapter-design.md.

(defpackage #:cl-harness/src/agent/anthropic
  (:use #:cl)
  (:import-from #:usocket
                #:timeout-error
                #:connection-refused-error
                #:socket-error)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  ;; No symbols: the dependency on yason, whose YASON:ENCODE writes the body.
  (:import-from #:yason)
  (:import-from #:cl-harness/src/agent/model
                #:model-provider
                #:chat-response
                #:model-error
                #:model-error-type
                #:complete-chat
                #:default-llm-transport
                #:provider-base-url
                #:provider-endpoint
                #:provider-api-key
                #:provider-model
                #:provider-default-max-tokens
                #:provider-default-extra-body
                #:provider-transport
                #:provider-retry-p)
  (:export #:anthropic-provider
           #:make-anthropic-provider
           #:+anthropic-base-url+
           #:+anthropic-api-version+
           #:+anthropic-default-model+
           #:default-fallbacks
           #:provider-api-version
           #:provider-effort
           #:provider-fallbacks
           #:provider-betas
           #:provider-max-retries
           #:anthropic-request-body
           #:anthropic-parse-response
           #:anthropic-failure-kind))

(in-package #:cl-harness/src/agent/anthropic)

(defparameter +anthropic-base-url+ "https://api.anthropic.com"
  "The Claude API; the provider posts to its /v1/messages.")

(defparameter +anthropic-api-version+ "2026-10-21"
  "The anthropic-version header. On this version a Messages request that sends
temperature, top_p or top_k is refused (400) on every model, so the provider
never sends them.")

(defparameter +anthropic-default-model+ "claude-opus-5-5"
  "The model of a provider made without one.")

(defparameter +fallback-beta+ "server-side-fallback-2026-07-01"
  "The beta under which a request may carry fallbacks, \"default\" included.")

(defparameter +fallback-models+
  '("claude-opus-5-5" "claude-opus-5" "claude-sonnet-5-5" "claude-fable-5-2" "claude-fable-5-1")
  "The models whose refusals (stop_reason refusal: a safety classifier declined
the request) the API re-runs on a fallback model when the request asks for it.
Others, Claude Haiku 5.5 among them, refuse a fallbacks field.")

(defparameter +efforts+ '("low" "medium" "high" "xhigh" "max")
  "The values of output_config.effort.")

(defparameter +retriable-kinds+
  '(:http-server-error :rate-limited :transport-timeout :transport-unavailable)
  "The MODEL-ERROR kinds the provider retries: what the Anthropic SDKs retry (5xx,
529 overloaded among them; 429 other than the spend cap; timeouts and dropped
connections) — failures that were not billed. A reply without text was billed,
so it is not resent here: it goes to the caller, CALL-MODEL records its usage,
and OBTAIN-ACTION retries the step.")

(defclass anthropic-provider (model-provider)
  ((base-url :initarg :base-url :reader provider-base-url)
   (api-key :initarg :api-key :reader provider-api-key)
   (model :initarg :model :reader provider-model)
   (api-version :initarg :api-version :reader provider-api-version)
   (max-tokens :initarg :max-tokens :reader provider-default-max-tokens)
   (effort :initarg :effort :reader provider-effort)
   (fallbacks :initarg :fallbacks :reader provider-fallbacks)
   (betas :initarg :betas :reader provider-betas)
   (extra-body :initarg :extra-body :reader provider-default-extra-body)
   (transport :initarg :transport :reader provider-transport)
   (retry-p :initarg :retry-p :reader provider-retry-p)
   (max-retries :initarg :max-retries :reader provider-max-retries)
   (sleep-function :initarg :sleep-function :reader provider-sleep-function))
  (:documentation "A Claude model on the Anthropic Messages API (POST
BASE-URL/v1/messages). TRANSPORT is a function of (URL HEADERS BODY) returning
(values RESPONSE-BODY STATUS RESPONSE-HEADERS), as for the OpenAI-compatible
provider; SLEEP-FUNCTION waits the seconds before a retry. Make one with
MAKE-ANTHROPIC-PROVIDER."))

(defun default-fallbacks (model)
  "The fallbacks of a provider for MODEL unless told otherwise: \"default\" (the
API picks the fallback model by the refusal's category) for the models in
+FALLBACK-MODELS+, else NIL."
  (and (member model +fallback-models+ :test #'equal) "default"))

(defun %effort-p (value)
  (and (member value +efforts+ :test #'equal) t))

(defun make-anthropic-provider (&key api-key (base-url +anthropic-base-url+)
                                     (model +anthropic-default-model+)
                                     (api-version +anthropic-api-version+)
                                     (max-tokens 16000) effort
                                     (fallbacks (default-fallbacks model))
                                     betas extra-body transport (retry-p t)
                                     (max-retries 2) (read-timeout 600)
                                     (sleep-function #'sleep))
  "An ANTHROPIC-PROVIDER for MODEL (default claude-opus-5-5) with API-KEY.

MAX-TOKENS (default 16000, the usual ceiling of a request that does not stream)
caps each reply, thinking included. EFFORT, one of low, medium, high, xhigh and
max, is output_config.effort; NIL leaves the model's default (medium on Claude
Opus 5.5). FALLBACKS is \"default\", a list of model ids, or NIL (see
DEFAULT-FALLBACKS); any adds its beta to BETAS, the anthropic-beta header's
values. EXTRA-BODY (a hash-table with string keys, or an alist) is merged into
every request body last. A transient failure is retried up to MAX-RETRIES times
unless RETRY-P is NIL. READ-TIMEOUT (seconds, default 600: an adaptive thinking
turn may take minutes) applies to the default transport; a given TRANSPORT is
used as it is."
  (check-type api-key string)
  (check-type base-url string)
  (check-type model string)
  (check-type api-version string)
  (check-type max-tokens (integer 1))
  (check-type effort (or null (satisfies %effort-p)))
  (check-type fallbacks (or string list))
  (check-type betas list)
  (check-type max-retries (integer 0))
  (make-instance 'anthropic-provider
                 :base-url base-url
                 :api-key api-key
                 :model model
                 :api-version api-version
                 :max-tokens max-tokens
                 :effort effort
                 :fallbacks fallbacks
                 :betas betas
                 :extra-body extra-body
                 :transport (or transport
                                (lambda (url headers body)
                                  (default-llm-transport url headers body
                                    :read-timeout read-timeout)))
                 :retry-p retry-p
                 :max-retries max-retries
                 :sleep-function sleep-function))

(defun %table (&rest keys-and-values)
  "An EQUAL hash-table of the alternating KEYS-AND-VALUES."
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          do (setf (gethash key table) value))
    table))

(defun %field (table &rest keys)
  "The value at the path KEYS through the nested hash-tables from TABLE, or NIL."
  (let ((value table))
    (dolist (key keys value)
      (setf value (and (hash-table-p value) (gethash key value))))))

(defun %turns (messages)
  "(values SYSTEM TURNS) of the OpenAI-style MESSAGES (hash-tables with role and
content). SYSTEM joins the content of every system message with blank lines, or
is NIL; TURNS are fresh role/content tables in order, consecutive messages of
one role joined into one turn, as the API takes user and assistant turns in
alternation. Signals an error, so before any request, for another role or when
the first turn is not the user's."
  (let ((system '())
        (turns '()))
    (map nil
         (lambda (message)
           (let ((role (gethash "role" message))
                 (content (gethash "content" message)))
             (cond ((equal role "system")
                    (push content system))
                   ((not (member role '("user" "assistant") :test #'equal))
                    (error "A Messages API turn is the user's or the assistant's, not ~S" role))
                   ((and turns (equal role (gethash "role" (first turns))))
                    (setf (gethash "content" (first turns))
                          (format nil "~A~%~%~A" (gethash "content" (first turns)) content)))
                   (t
                    (push (%table "role" role "content" content) turns)))))
         messages)
    (setf turns (nreverse turns))
    (unless (and turns (equal "user" (gethash "role" (first turns))))
      (error "A Messages API conversation opens with a user turn"))
    (values (and system (format nil "~{~A~^~%~%~}" (nreverse system)))
            turns)))

(defun %merge (body extra)
  "BODY with the keys of EXTRA (a hash-table with string keys, an alist, or NIL)
set on it."
  (etypecase extra
    (null)
    (hash-table
     (maphash (lambda (key value) (setf (gethash key body) value)) extra))
    (list
     (loop for (key . value) in extra
           do (setf (gethash key body) value))))
  body)

(defun anthropic-request-body (model messages &key max-tokens effort fallbacks extra-body)
  "The JSON body of POST /v1/messages: MODEL, MAX-TOKENS (required by the API),
and the OpenAI-style MESSAGES as the system field and the turns (see %TURNS).
EFFORT, when given, is output_config.effort. FALLBACKS is \"default\" (the API
picks the fallback model by the refusal's category), a list of model ids tried
in order, or NIL. EXTRA-BODY (a hash-table with string keys, or an alist) is
merged last, so its keys replace the fields above.

Never sent: temperature, top_p and top_k (refused on API version 2026-10-21),
and thinking (left out, the current models think adaptively; several refuse to
have it disabled)."
  (check-type model string)
  (check-type max-tokens (integer 1))
  (multiple-value-bind (system turns) (%turns messages)
    (let ((body (%table "model" model "max_tokens" max-tokens "messages" turns)))
      (when system
        (setf (gethash "system" body) system))
      (when effort
        (setf (gethash "output_config" body) (%table "effort" effort)))
      (when fallbacks
        (setf (gethash "fallbacks" body)
              (if (stringp fallbacks)
                  fallbacks
                  (mapcar (lambda (id) (%table "model" id)) fallbacks))))
      (with-output-to-string (out)
        (yason:encode (%merge body extra-body) out)))))

(defun %request-headers (provider)
  "The request headers (an EQUAL hash-table): the content type, the API key, the
API version and, when there are any, the betas (PROVIDER's own, then the one
its fallbacks need)."
  (let ((headers (%table "content-type" "application/json"
                         "x-api-key" (provider-api-key provider)
                         "anthropic-version" (provider-api-version provider)))
        (betas (remove-duplicates
                (append (provider-betas provider)
                        (and (provider-fallbacks provider) (list +fallback-beta+)))
                :test #'equal :from-end t)))
    (when betas
      (setf (gethash "anthropic-beta" headers) (format nil "~{~A~^,~}" betas)))
    headers))

(defun anthropic-failure-kind (status envelope)
  "The MODEL-ERROR kind of a failed request: by its HTTP STATUS or, without a
status that says, by the type of its parsed error ENVELOPE ({type: error,
error: {type, message}}; NIL when the body had none). 401 is :auth-failed; 429
is :rate-limited, but :spend-limit when the organisation reached its spend cap
(no retry can help until access resumes); 408 is :transport-timeout; 5xx (500
api_error, 529 overloaded_error) is :http-server-error; any other is
:http-client-error (400 invalid request, 402 billing, 403 permission, 404
unknown model, 413 too large)."
  (let ((type (%field envelope "error" "type")))
    (cond ((or (eql status 401) (equal type "authentication_error"))
           :auth-failed)
          ((or (eql status 429) (equal type "rate_limit_error"))
           (if (equal "enforced_spend_limit_reached"
                      (%field envelope "error" "details" "error_code"))
               :spend-limit
               :rate-limited))
          ((eql status 408)
           :transport-timeout)
          ((or (and (integerp status) (<= 500 status 599))
               (member type '("api_error" "overloaded_error") :test #'equal))
           :http-server-error)
          (t
           :http-client-error))))

(defun %clip (text limit)
  (let ((text (if (stringp text) text (princ-to-string text))))
    (if (> (length text) limit)
        (concatenate 'string (subseq text 0 limit) "...")
        text)))

(defun %failure-message (status envelope body)
  "One line for a failed request: its STATUS, and the error type, the message and
the request id of its ENVELOPE, or the start of its BODY when it had none."
  (if (hash-table-p (%field envelope "error"))
      (format nil "Messages API~@[ HTTP ~A~]: ~A: ~A~@[ (request ~A)~]"
              status
              (or (%field envelope "error" "type") "error")
              (or (%field envelope "error" "message") "(no message)")
              (%field envelope "request_id"))
      (format nil "Messages API~@[ HTTP ~A~]: ~A" status (%clip body 200))))

(defun %envelope (body)
  "BODY, a JSON string, parsed when it is a JSON object, else NIL (a body that is
not JSON: a proxy's HTML page, say)."
  (let ((parsed (and (stringp body)
                     (handler-case (parse-json body)
                       (error () nil)))))
    (and (hash-table-p parsed) parsed)))

(defun %count (usage key)
  (let ((value (and (hash-table-p usage) (gethash key usage))))
    (if (integerp value) value 0)))

(defun %finish-reason (stop-reason)
  "STOP-REASON in the OpenAI words of a CHAT-RESPONSE: end_turn and stop_sequence
are \"stop\", max_tokens is \"length\", any other stays as it came."
  (cond ((member stop-reason '("end_turn" "stop_sequence") :test #'equal) "stop")
        ((equal stop-reason "max_tokens") "length")
        (t stop-reason)))

(defun anthropic-parse-response (body)
  "The CHAT-RESPONSE of the Messages API response BODY (a JSON string): its
content is the reply's text blocks joined (thinking and fallback blocks are
skipped), its finish reason the stop reason in OpenAI words (%FINISH-REASON),
its prompt tokens the input including the cached part.

Signals MODEL-ERROR: :malformed-response when BODY is not a message; the
error's kind (ANTHROPIC-FAILURE-KIND) for an error envelope; :refusal when the
model declined (stop_reason refusal; with fallbacks on, every model asked
declined); :empty-content for a reply without text."
  (let ((parsed (%envelope body)))
    (cond ((and parsed (equal "error" (gethash "type" parsed)))
           (error 'model-error :kind (anthropic-failure-kind nil parsed)
                               :message (%failure-message nil parsed body)
                               :raw parsed))
          ((not (and parsed
                     (equal "message" (gethash "type" parsed))
                     (listp (gethash "content" parsed))))
           (error 'model-error :kind :malformed-response
                               :message (%failure-message nil nil body)
                               :raw body)))
    (let ((stop-reason (gethash "stop_reason" parsed)))
      (when (equal stop-reason "refusal")
        (error 'model-error
               :kind :refusal
               :message (format nil "Messages API: the model declined~@[ (~A)~]~@[: ~A~]"
                                (%field parsed "stop_details" "category")
                                (%field parsed "stop_details" "explanation"))
               :raw parsed))
      (let ((text (with-output-to-string (out)
                    (dolist (block (gethash "content" parsed))
                      (when (and (equal "text" (%field block "type"))
                                 (stringp (%field block "text")))
                        (write-string (%field block "text") out))))))
        (when (zerop (length text))
          (error 'model-error
                 :kind :empty-content
                 :message (format nil "Messages API: the reply has no text (stop_reason ~A)"
                                  stop-reason)
                 :raw parsed))
        (let* ((usage (gethash "usage" parsed))
               (prompt (+ (%count usage "input_tokens")
                          (%count usage "cache_creation_input_tokens")
                          (%count usage "cache_read_input_tokens")))
               (completion (%count usage "output_tokens")))
          (make-instance 'chat-response
                         :content text
                         :role (or (gethash "role" parsed) "assistant")
                         :finish-reason (%finish-reason stop-reason)
                         :prompt-tokens prompt
                         :completion-tokens completion
                         :total-tokens (+ prompt completion)
                         :raw parsed))))))

(defun %header (headers name)
  "The value of the response header NAME, in any case, in HEADERS (a hash-table
or an alist), or NIL."
  (typecase headers
    (hash-table
     (loop for key being the hash-keys of headers using (hash-value value)
           when (and (stringp key) (string-equal key name))
             return value))
    (list
     (cdr (assoc name headers :test #'string-equal)))))

(defun %seconds (text)
  "TEXT, digits with an optional fraction (\"3\", \"1.5\"), as a number of
seconds, or NIL (an HTTP date, say)."
  (let* ((text (string-trim " " text))
         (dot (position #\. text))
         (whole (subseq text 0 dot))
         (fraction (if dot (subseq text (1+ dot)) "")))
    (and (plusp (length whole))
         (every #'digit-char-p whole)
         (every #'digit-char-p fraction)
         (+ (parse-integer whole)
            (if (plusp (length fraction))
                (/ (parse-integer fraction) (expt 10 (length fraction)))
                0)))))

(defun %retry-hints (headers)
  "(values RETRY-AFTER SHOULD-RETRY) of the response HEADERS: the seconds the API
asks to wait (NIL when it does not say), and :yes or :no when its
x-should-retry header says so (else NIL)."
  (let ((after (%header headers "retry-after"))
        (should (%header headers "x-should-retry")))
    (values (and (stringp after) (%seconds after))
            (cond ((and (stringp should) (string-equal should "true")) :yes)
                  ((and (stringp should) (string-equal should "false")) :no)))))

(defun %transport-failure (kind message)
  (values nil (make-condition 'model-error :kind kind
                                           :message (format nil "Messages API: ~A" message))))

(defun %attempt (provider url headers body)
  "One request: (values CHAT-RESPONSE) when it succeeds, else (values NIL
MODEL-ERROR RETRY-AFTER SHOULD-RETRY), the last two from the response headers."
  (multiple-value-bind (response-body status response-headers)
      (handler-case (funcall (provider-transport provider) url headers body)
        (timeout-error ()
          (return-from %attempt
            (%transport-failure :transport-timeout "timed out reading the response")))
        (connection-refused-error ()
          (return-from %attempt
            (%transport-failure :transport-unavailable "the connection was refused")))
        (socket-error ()
          (return-from %attempt
            (%transport-failure :transport-unavailable "unreachable (socket error)")))
        (stream-error ()
          (return-from %attempt
            (%transport-failure :transport-unavailable "the connection broke off"))))
    (multiple-value-bind (retry-after should-retry) (%retry-hints response-headers)
      (if (and (integerp status) (not (<= 200 status 299)))
          (let ((envelope (%envelope response-body)))
            (values nil
                    (make-condition 'model-error
                                    :kind (anthropic-failure-kind status envelope)
                                    :message (%failure-message status envelope response-body)
                                    :raw (or envelope response-body))
                    retry-after
                    should-retry))
          (handler-case (values (anthropic-parse-response response-body))
            (model-error (condition)
              (values nil condition retry-after should-retry)))))))

(defun %retry-p (provider failure should-retry attempt)
  "True when FAILURE, that of attempt ATTEMPT (from 0), is to be retried."
  (and (provider-retry-p provider)
       (< attempt (provider-max-retries provider))
       (ecase should-retry
         (:yes t)
         (:no nil)
         ((nil) (and (member (model-error-type failure) +retriable-kinds+) t)))))

(defun %backoff (retry-after attempt)
  "The seconds to wait after the failure of attempt ATTEMPT (from 0): RETRY-AFTER
when the API gave one of at most a minute, else half a second doubled each
attempt, at most eight."
  (if (and retry-after (<= retry-after 60))
      retry-after
      (min 8.0 (* 0.5 (expt 2 attempt)))))

(defmethod provider-endpoint ((provider anthropic-provider))
  (provider-base-url provider))

(defmethod complete-chat ((provider anthropic-provider) messages
                          &key temperature max-tokens
                            (reasoning-effort nil reasoning-effort-p)
                            (extra-body nil extra-body-p))
  "POST the OpenAI-style MESSAGES to PROVIDER's Messages API and return the
CHAT-RESPONSE. TEMPERATURE is accepted, as the generic takes it, and never sent
(see +ANTHROPIC-API-VERSION+). MAX-TOKENS, when non-NIL, replaces the
provider's; REASONING-EFFORT, when supplied, replaces its effort (NIL: the
model's default); EXTRA-BODY, when supplied, replaces its extra body.

A failure whose kind is in +RETRIABLE-KINDS+, or one the x-should-retry header
says to retry, is retried up to the provider's max-retries times, after the
retry-after header's seconds (up to a minute) or a backoff from half a second
doubling to eight; the last failure is signalled as a MODEL-ERROR."
  (declare (ignore temperature))
  (let ((url (concatenate 'string (string-right-trim "/" (provider-base-url provider))
                          "/v1/messages"))
        (headers (%request-headers provider))
        (body (anthropic-request-body
               (provider-model provider) messages
               :max-tokens (or max-tokens (provider-default-max-tokens provider))
               :effort (if reasoning-effort-p reasoning-effort (provider-effort provider))
               :fallbacks (provider-fallbacks provider)
               :extra-body (if extra-body-p extra-body (provider-default-extra-body provider)))))
    (loop for attempt from 0
          do (multiple-value-bind (response failure retry-after should-retry)
                 (%attempt provider url headers body)
               (cond (response
                      (return response))
                     ((%retry-p provider failure should-retry attempt)
                      (funcall (provider-sleep-function provider)
                               (%backoff retry-after attempt)))
                     (t
                      (error failure)))))))
