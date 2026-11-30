;;;; tests/agent/judge-test.lisp
;;;;
;;;; Tests for src/agent/judge.lisp — the bridge closing SP4's deferred
;;;; item: an LLM provider becomes the review oracle's judge-fn.

(defpackage #:cl-harness/tests/agent/judge-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/model
                #:make-openai-provider)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/review-oracle
                #:review-oracle)
  (:import-from #:cl-harness/src/agent/usage
                #:make-usage-recorder
                #:*usage-recorder*)
  (:import-from #:cl-harness/src/agent/judge
                #:make-judge-fn))

(in-package #:cl-harness/tests/agent/judge-test)

(defun %canned-provider (content &optional captured-bodies)
  "Provider whose transport always returns CONTENT, having used 7 prompt and 3
completion tokens; request bodies are pushed onto the CAPTURED-BODIES list head
when supplied."
  (make-openai-provider
   :base-url "http://x/v1" :api-key "k" :model "m"
   :transport
   (lambda (url headers body)
     (declare (ignore url headers))
     (when captured-bodies (push body (car captured-bodies)))
     (values (with-output-to-string (out)
               (yason:encode
                (alexandria:plist-hash-table
                 (list "choices"
                       (list (alexandria:plist-hash-table
                              (list "message"
                                    (alexandria:plist-hash-table
                                     (list "role" "assistant"
                                           "content" content)
                                     :test #'equal)
                                    "finish_reason" "stop")
                              :test #'equal))
                       "usage"
                       (alexandria:plist-hash-table
                        (list "prompt_tokens" 7 "completion_tokens" 3)
                        :test #'equal))
                 :test #'equal)
                out))
             200 (make-hash-table :test #'equal)))))

(deftest judge-fn-returns-content
  (let ((judge (make-judge-fn (%canned-provider "APPROVE fine"))))
    (ok (equal "APPROVE fine" (funcall judge "prompt")))))

(deftest a-judge-call-is-a-recorded-model-call
  (let ((payloads '()))
    (let ((*usage-recorder* (make-usage-recorder
                             :emit (lambda (payload) (push payload payloads)))))
      (ok (equal "APPROVE fine" (funcall (make-judge-fn (%canned-provider "APPROVE fine"))
                                         "prompt"))))
    (ok (= 1 (length payloads)))
    (ok (= 7 (gethash "input_tokens" (first payloads))))
    (ok (= 3 (gethash "output_tokens" (first payloads))))))

(deftest provider-drives-review-oracle-end-to-end
  (let* ((captured (list nil))
         (judge (make-judge-fn (%canned-provider "REJECT: too vague"
                                                 captured)
                               :system-prompt "Be terse."))
         (verdict (evaluate (make-instance 'review-oracle
                                           :profile '(:id :review-plan
                                                      :strictness :strict)
                                           :judge-fn judge)
                            "the plan")))
    (ok (not (verdict-pass-p verdict)))
    (ok (search "too vague" (verdict-reason verdict)))
    ;; The system prompt rode along in the request body.
    (ok (search "Be terse." (first (car captured))))))
