(defpackage #:cl-harness/tests/agent/model-profile-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/model-profile
                #:make-model-profile
                #:model-profile-name
                #:find-model-profile
                #:profile-extra-body
                #:make-profiled-provider)
  (:import-from #:cl-harness/src/agent/model
                #:provider-default-extra-body
                #:provider-default-max-tokens))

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
