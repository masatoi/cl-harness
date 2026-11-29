;;;; src/agent/model-profile.lisp
;;;;
;;;; Per-model provider settings (Phase 6's model profile, pulled forward by the
;;;; Phase 2 checkpoint): which request options a model needs so that the
;;;; replies the harness parses come back parseable.

(defpackage #:cl-harness/src/agent/model-profile
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/model
                #:make-openai-provider)
  (:export #:model-profile
           #:make-model-profile
           #:model-profile-name
           #:model-profile-match
           #:model-profile-thinking
           #:model-profile-json-actions
           #:model-profile-max-tokens
           #:*model-profiles*
           #:find-model-profile
           #:profile-extra-body
           #:make-profiled-provider))

(in-package #:cl-harness/src/agent/model-profile)

(defstruct (model-profile (:conc-name model-profile-))
  "Request options for the models whose id contains MATCH (case-insensitive;
NIL matches any model). THINKING :off asks a Qwen-style chat template not to
think (chat_template_kwargs enable_thinking false), NIL leaves the server's
default. JSON-ACTIONS true asks for one JSON object (response_format
json_object) on calls whose reply is read as an action."
  (name "default" :type string)
  (match nil :type (or null string))
  (thinking nil :type (member nil :off))
  (json-actions nil :type boolean)
  (max-tokens 8192 :type (integer 1)))

(defparameter *model-profiles*
  (list (make-model-profile :name "qwen3" :match "qwen3" :thinking :off :json-actions t))
  "Profiles tried in order; the first whose MATCH occurs in the model id
applies, else a default profile that changes nothing. Qwen3 (Phase 2,
2026-11-30): with thinking on, the hidden reasoning ate the completion budget;
unconstrained, Qwen3.8-27B sometimes answered a step with a sentence that
announced it and no action (3 of 10 P2b guided runs ended so), and on the
failing prompts 12 of 12 samples were valid actions under json_object.")

(defun find-model-profile (model)
  "The first of *MODEL-PROFILES* whose match occurs in the model id MODEL, or
a default profile."
  (or (and (stringp model)
           (find-if (lambda (profile)
                      (let ((match (model-profile-match profile)))
                        (or (null match) (search match model :test #'char-equal))))
                    *model-profiles*))
      (make-model-profile)))

(defun profile-extra-body (profile &key (purpose :action))
  "The request's extra body (an EQUAL hash-table) PROFILE asks for, or NIL when
it asks for nothing. PURPOSE :action is a call whose reply the harness parses as
one action; :code is one whose reply is Lisp source (a template snippet), which
JSON mode would break."
  (check-type purpose (member :action :code))
  (let ((body (make-hash-table :test #'equal)))
    (when (eq :off (model-profile-thinking profile))
      (let ((kwargs (make-hash-table :test #'equal)))
        (setf (gethash "enable_thinking" kwargs) 'yason:false
              (gethash "chat_template_kwargs" body) kwargs)))
    (when (and (eq purpose :action) (model-profile-json-actions profile))
      (let ((format (make-hash-table :test #'equal)))
        (setf (gethash "type" format) "json_object"
              (gethash "response_format" body) format)))
    (and (plusp (hash-table-count body)) body)))

(defun make-profiled-provider (&key base-url api-key model (purpose :action) profile
                                 temperature max-tokens transport read-timeout)
  "An OpenAI-compatible provider for MODEL with its profile's options:
PROFILE, or the one FIND-MODEL-PROFILE picks for MODEL. PURPOSE (:action or
:code) is what the provider's replies are read as; build one provider per
purpose. MAX-TOKENS, when given, overrides the profile's."
  (let ((profile (or profile (find-model-profile model))))
    (make-openai-provider :base-url base-url :api-key api-key :model model
                          :temperature temperature
                          :max-tokens (or max-tokens (model-profile-max-tokens profile))
                          :extra-body (profile-extra-body profile :purpose purpose)
                          :transport transport
                          :read-timeout read-timeout)))
