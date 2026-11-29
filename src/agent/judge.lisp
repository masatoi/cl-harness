;;;; src/agent/judge.lisp
;;;;
;;;; Bridge from an LLM provider to the review oracle's judge-fn
;;;; contract (closes SP4's deferred item): the oracle stays
;;;; provider-agnostic, the provider stays oracle-agnostic.

(defpackage #:cl-harness/src/agent/judge
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/model
                #:make-chat-message
                #:chat-response-content)
  (:import-from #:cl-harness/src/agent/usage
                #:call-model)
  (:export #:make-judge-fn
           #:make-snippet-fn))

(in-package #:cl-harness/src/agent/judge)

(defun make-judge-fn (provider &key system-prompt)
  "Return a judge function (prompt-string → response-string) backed by
PROVIDER. SYSTEM-PROMPT, when supplied, is prepended as a system
message. Each call goes through CALL-MODEL, so a kernel step records its
usage and holds it to the mission's budget. MODEL-ERRORs propagate — the
review oracle's evaluate already fails closed on judge errors."
  (lambda (prompt)
    (let ((messages (append (when system-prompt
                              (list (make-chat-message "system"
                                                       system-prompt)))
                            (list (make-chat-message "user" prompt)))))
      (chat-response-content (call-model provider messages)))))

(defun make-snippet-fn (provider)
  "Return a 2-arg snippet function (system-prompt user-prompt →
response-string) backed by PROVIDER — the template-fix policy's
snippet-fn contract, where the FSM hands each call the current
template's own system prompt (body / head / ... differ). MODEL-ERRORs
propagate; the policy's %GEN already feeds them back as retries."
  (lambda (system-prompt user-prompt)
    (funcall (make-judge-fn provider :system-prompt system-prompt)
             user-prompt)))
