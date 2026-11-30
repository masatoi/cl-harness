(defpackage #:cl-harness/tests/agent/model-profile-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/model-profile
                #:make-model-profile
                #:model-profile-name
                #:model-profile-api
                #:find-model-profile
                #:profile-extra-body
                #:make-profiled-provider)
  (:import-from #:cl-harness/src/agent/model
                #:openai-compatible-provider
                #:provider-base-url
                #:provider-model
                #:provider-default-extra-body
                #:provider-default-max-tokens)
  (:import-from #:cl-harness/src/agent/anthropic
                #:anthropic-provider
                #:provider-effort))

(in-package #:cl-harness/tests/agent/model-profile-test)

(deftest a-qwen3-model-gets-the-qwen3-profile
  (ok (equal "qwen3" (model-profile-name (find-model-profile "/models/Qwen3.8-27B-NVFP4"))))
  (ok (equal "qwen3" (model-profile-name (find-model-profile "nvidia/Qwen3.6-35B-A3B-NVFP4"))))
  (ok (equal "default" (model-profile-name (find-model-profile "gpt-4o"))))
  (ok (equal "default" (model-profile-name (find-model-profile nil)))))

(deftest an-action-call-asks-for-json-and-a-code-call-does-not
  (let* ((profile (find-model-profile "/models/Qwen3.8-27B-NVFP4"))
         (action (profile-extra-body profile :purpose :action))
         (code (profile-extra-body profile :purpose :code)))
    (ok (eq 'yason:false (gethash "enable_thinking" (gethash "chat_template_kwargs" action))))
    (ok (equal "json_object" (gethash "type" (gethash "response_format" action))))
    (ok (eq 'yason:false (gethash "enable_thinking" (gethash "chat_template_kwargs" code))))
    (ok (null (nth-value 1 (gethash "response_format" code))))))

(deftest the-default-profile-asks-for-nothing
  (ok (null (profile-extra-body (find-model-profile "gpt-4o"))))
  (ok (null (profile-extra-body (make-model-profile :json-actions nil)))))

(deftest a-profiled-provider-carries-the-profile
  (let ((provider (make-profiled-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                          :model "/models/Qwen3.8-27B-NVFP4"
                                          :transport (lambda (&rest arguments)
                                                       (declare (ignore arguments))
                                                       (error "no call expected")))))
    (ok (= 8192 (provider-default-max-tokens provider)))
    (ok (equal "json_object"
               (gethash "type" (gethash "response_format"
                                        (provider-default-extra-body provider))))))
  (let ((provider (make-profiled-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                          :model "/models/Qwen3.8-27B-NVFP4" :purpose :code
                                          :max-tokens 2048)))
    (ok (= 2048 (provider-default-max-tokens provider)))
    (ok (null (nth-value 1 (gethash "response_format"
                                    (provider-default-extra-body provider)))))))

(deftest a-claude-model-goes-to-the-messages-api
  (let ((profile (find-model-profile "claude-opus-5-5")))
    (ok (equal "claude" (model-profile-name profile)))
    (ok (eq :anthropic (model-profile-api profile)))
    (ok (null (profile-extra-body profile)) "no thinking or JSON-mode fields for Claude"))
  (let ((provider (make-profiled-provider :api-key "sk-ant-test" :model "claude-opus-5-5"
                                          :transport (lambda (&rest arguments)
                                                       (declare (ignore arguments))
                                                       (error "no call expected")))))
    (ok (typep provider 'anthropic-provider))
    (ok (equal "https://api.anthropic.com" (provider-base-url provider)))
    (ok (equal "claude-opus-5-5" (provider-model provider)))
    (ok (equal "high" (provider-effort provider)))
    (ok (= 16000 (provider-default-max-tokens provider))))
  (ok (equal "http://localhost:4000"
             (provider-base-url (make-profiled-provider :base-url "http://localhost:4000"
                                                        :api-key "k" :model "claude-sonnet-5-5")))
      "a given base URL (a proxy, say) is kept")
  (ok (typep (make-profiled-provider :base-url "http://localhost:8000/v1" :api-key "k"
                                     :model "/models/Qwen3.8-27B-NVFP4")
             'openai-compatible-provider)))
