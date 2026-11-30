;;;; src/agent/usage.lisp
;;;;
;;;; What the model calls cost (roadmap Phase 6, the cost budget): the price
;;;; table; CALL-MODEL, the one path every model call takes, which reports each
;;;; billed reply to the recorder the kernel binds for a step; and the refusal,
;;;; before it is sent, of a call that could pass the mission's USD budget.
;;;; Design: docs/superpowers/specs/2026-11-30-cost-budget-design.md.

(defpackage #:cl-harness/src/agent/usage
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/model
                #:model-error
                #:model-error-raw
                #:complete-chat
                #:provider-model
                #:provider-default-max-tokens
                #:chat-response-raw)
  (:import-from #:cl-harness/src/agent/endpoint-limit
                #:call-with-endpoint-slot)
  (:export #:model-price
           #:make-model-price
           #:model-price-model
           #:model-price-input
           #:model-price-output
           #:*model-prices*
           #:find-model-price
           #:call-usd
           #:model-budget-exhausted
           #:usage-recorder
           #:make-usage-recorder
           #:*usage-recorder*
           #:call-model
           #:model-usage-payload-p))

(in-package #:cl-harness/src/agent/usage)

(defstruct (model-price (:conc-name model-price-))
  "What a model's tokens cost, in USD per million: INPUT and OUTPUT, and, for a
call of more than LONG-INPUT-ABOVE input tokens (NIL: no such tier), LONG-INPUT
and LONG-OUTPUT."
  (model "" :type string)
  (input 0 :type (real 0))
  (output 0 :type (real 0))
  (long-input-above nil :type (or null (integer 1)))
  (long-input nil :type (or null (real 0)))
  (long-output nil :type (or null (real 0))))

(defparameter *model-prices*
  (mapcar (lambda (entry) (apply #'make-model-price entry))
          '((:model "claude-fable-5-2" :input 8 :output 40)
            (:model "claude-mythos-5-2" :input 8 :output 40)
            (:model "claude-fable-5-1" :input 10 :output 50)
            (:model "claude-mythos-5-1" :input 10 :output 50)
            (:model "claude-fable-5" :input 10 :output 50)
            (:model "claude-opus-5-5" :input 4 :output 20)
            (:model "claude-opus-5" :input 5 :output 25)
            (:model "claude-opus-4-8" :input 5 :output 25)
            (:model "claude-opus-4-7" :input 5 :output 25)
            (:model "claude-opus-4-6" :input 5 :output 25)
            (:model "claude-sonnet-5-5" :input 2 :output 10)
            (:model "claude-sonnet-5" :input 2 :output 10)
            (:model "claude-sonnet-4-6" :input 3 :output 15)
            (:model "claude-haiku-5-5" :input 1/10 :output 1/2
             :long-input-above 100000 :long-input 1/2 :long-output 5/2)
            (:model "claude-haiku-4-5" :input 1 :output 5)))
  "The models whose price is known, as of 2026-11-03 (the claude-api skill's
model table: Anthropic's first-party rates). A cached read or write is counted
at the input price, more than it costs, which errs on the safe side of a budget.
A model not listed (a local endpoint's) has no price.")

(defun find-model-price (model)
  "The MODEL-PRICE of the model id MODEL, or NIL when its price is not known."
  (and (stringp model)
       (find model *model-prices* :key #'model-price-model :test #'string=)))

(defun call-usd (price input-tokens output-tokens)
  "The USD, a rational, that a call of INPUT-TOKENS in and OUTPUT-TOKENS out
costs at PRICE (a MODEL-PRICE)."
  (let ((long (and (model-price-long-input-above price)
                   (> input-tokens (model-price-long-input-above price)))))
    (/ (+ (* input-tokens (if long (model-price-long-input price) (model-price-input price)))
          (* output-tokens (if long (model-price-long-output price) (model-price-output price))))
       1000000)))

(define-condition model-budget-exhausted (model-error)
  ()
  (:default-initargs :kind :budget-exhausted)
  (:documentation "A model call refused before it was sent: with what the mission
had spent, the call's reservation would pass its USD budget, or the model's price
is not known so the budget cannot be kept. Not a transient failure: OBTAIN-ACTION
does not retry it, and the kernel parks the mission."))

(defstruct (usage-recorder (:conc-name usage-recorder-))
  "What CALL-MODEL reports to during a kernel step. EMIT is a function of a
model_usage payload (an EQUAL hash-table), called once for each billed reply.
MAX-USD is the mission's budget (NIL: none), SPENT-USD what it had spent before
the step; STEP-USD adds up what the step spends."
  (emit #'identity :type function)
  (max-usd nil :type (or null real))
  (spent-usd 0 :type real)
  (step-usd 0 :type real))

(defvar *usage-recorder* nil
  "The USAGE-RECORDER that CALL-MODEL reports to, or NIL: then nothing is
recorded and nothing refused. The kernel binds a fresh one for each step.")

(defun model-usage-payload-p (payload)
  "True when PAYLOAD (an event's) is a model call's usage."
  (and (hash-table-p payload) (equal "model_usage" (gethash "kind" payload))))

(defun %payload (&rest keys-and-values)
  (let ((table (make-hash-table :test #'equal)))
    (loop for (key value) on keys-and-values by #'cddr
          do (setf (gethash key table) value))
    table))

(defun %served-model (provider raw)
  "The model that answered: the one RAW (a reply's parsed body) names, else
PROVIDER's (a server-side fallback answers under its own name)."
  (let ((named (and (hash-table-p raw) (gethash "model" raw))))
    (if (and (stringp named) (plusp (length named)))
        named
        (provider-model provider))))

(defun %raw-tokens (raw)
  "(values INPUT OUTPUT) of the usage in RAW, a reply's parsed body, in either
API's words: the Messages API's input tokens (the cached parts included) and
output tokens, or Chat Completions' prompt and completion tokens. NIL when RAW
carries no usage (an error envelope: such a reply is not billed)."
  (let ((usage (and (hash-table-p raw) (gethash "usage" raw))))
    (when (hash-table-p usage)
      (flet ((tokens (key)
               (let ((value (gethash key usage)))
                 (if (integerp value) value 0))))
        (if (nth-value 1 (gethash "input_tokens" usage))
            (values (+ (tokens "input_tokens")
                       (tokens "cache_creation_input_tokens")
                       (tokens "cache_read_input_tokens"))
                    (tokens "output_tokens"))
            (values (tokens "prompt_tokens") (tokens "completion_tokens")))))))

(defun %usd (amount)
  "AMOUNT, a rational number of USD or NIL, as a JSON number rounded to a millionth."
  (and amount (/ (round (* amount 1000000)) 1d6)))

(defun %estimated-input-tokens (messages)
  "The input tokens of MESSAGES, estimated on the high side: one for every three
characters of their content."
  (ceiling (reduce #'+ (map 'list (lambda (message)
                                    (let ((content (gethash "content" message)))
                                      (if (stringp content) (length content) 0)))
                            messages))
           3))

(defun %reserve (recorder provider messages)
  "Signal MODEL-BUDGET-EXHAUSTED, before the call is sent, when RECORDER has a
budget and the call could pass it: what was spent, before and during this step,
plus the call's reservation (its input estimated from MESSAGES, its output the
provider's max tokens, at the model's price) is more than the budget. A model
without a known price, or a provider without a max-tokens ceiling, cannot be
held to a budget, so its calls are refused too."
  (let ((max-usd (usage-recorder-max-usd recorder)))
    (when max-usd
      (let ((model (provider-model provider))
            (price (find-model-price (provider-model provider)))
            (max-tokens (provider-default-max-tokens provider)))
        (unless (and price max-tokens)
          (error 'model-budget-exhausted
                 :message (format nil "no ~:[price is known for ~A~;max-tokens ceiling is set ~
for ~A~], so the $~,2F budget cannot be kept"
                                  price model max-usd)))
        (let ((reserve (call-usd price (%estimated-input-tokens messages) max-tokens))
              (spent (+ (usage-recorder-spent-usd recorder) (usage-recorder-step-usd recorder))))
          (when (> (+ spent reserve) max-usd)
            (error 'model-budget-exhausted
                   :message (format nil "the next call to ~A could cost up to $~,4F; with ~
$~,4F spent, that passes the $~,2F budget"
                                    model reserve spent max-usd))))))))

(defun %record (recorder provider raw)
  "Emit through RECORDER the usage of RAW, a billed reply's parsed body (nothing
when it has no usage), and add its cost to the step's spending. The payload's
reserve_usd is what a call like it reserves: its input plus a quarter, and the
provider's max tokens out."
  (multiple-value-bind (input output) (%raw-tokens raw)
    (when input
      (let* ((model (%served-model provider raw))
             (price (or (find-model-price model) (find-model-price (provider-model provider))))
             (max-tokens (provider-default-max-tokens provider))
             (usd (and price (call-usd price input output)))
             (reserve (and price max-tokens (call-usd price (ceiling (* 5 input) 4) max-tokens))))
        (when usd
          (incf (usage-recorder-step-usd recorder) usd))
        (funcall (usage-recorder-emit recorder)
                 (%payload "kind" "model_usage"
                           "model" model
                           "input_tokens" input
                           "output_tokens" output
                           "max_tokens" max-tokens
                           "usd" (%usd usd)
                           "reserve_usd" (%usd reserve)))))))

(defun call-model (provider messages)
  "COMPLETE-CHAT on PROVIDER and MESSAGES, reported to *USAGE-RECORDER* when one
is bound: before the call, a call that could pass the budget is refused with
MODEL-BUDGET-EXHAUSTED and not sent; after it, every billed reply is recorded —
a failed one too (a refusal, a reply without text), from the MODEL-ERROR's raw
body, before the error goes on to the caller. The request holds one of its
endpoint's slots while it is out (CALL-WITH-ENDPOINT-SLOT): a local server takes
one request at a time, however many missions a batch runs."
  (let ((recorder *usage-recorder*))
    (if (null recorder)
        (call-with-endpoint-slot provider (lambda () (complete-chat provider messages)))
        (progn
          (%reserve recorder provider messages)
          (let ((response (handler-bind ((model-error
                                           (lambda (condition)
                                             (%record recorder provider
                                                      (model-error-raw condition)))))
                            (call-with-endpoint-slot
                             provider (lambda () (complete-chat provider messages))))))
            (%record recorder provider (chat-response-raw response))
            response)))))
