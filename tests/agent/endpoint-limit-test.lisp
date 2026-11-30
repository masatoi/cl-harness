;;;; tests/agent/endpoint-limit-test.lisp
;;;;
;;;; Tests for src/agent/endpoint-limit.lisp: the endpoint a request goes to,
;;;; its limit, and that CALL-MODEL never has more requests in flight to one
;;;; endpoint than that limit, however many threads call it. The provider is a
;;;; fake that counts the calls it is in at once.

(defpackage #:cl-harness/tests/agent/endpoint-limit-test
  (:use #:cl #:rove)
  (:import-from #:bordeaux-threads)
  (:import-from #:cl-harness/src/agent/model
                #:model-provider
                #:complete-chat
                #:provider-endpoint
                #:make-openai-provider)
  (:import-from #:cl-harness/src/agent/anthropic
                #:make-anthropic-provider)
  (:import-from #:cl-harness/src/agent/usage
                #:call-model)
  (:import-from #:cl-harness/src/agent/endpoint-limit
                #:*endpoint-limits*
                #:*default-endpoint-limit*
                #:endpoint-key
                #:endpoint-limit))

(in-package #:cl-harness/tests/agent/endpoint-limit-test)

(defclass counting-provider (model-provider)
  ((endpoint :initarg :endpoint :initform nil :reader counting-endpoint)
   (lock :initform (bt:make-lock "counting") :reader counting-lock)
   (in-flight :initform 0 :accessor counting-in-flight)
   (most :initform 0 :accessor counting-most))
  (:documentation "A provider that answers after 0.2 s and counts the calls it is in at once."))

(defmethod provider-endpoint ((provider counting-provider))
  (counting-endpoint provider))

(defmethod complete-chat ((provider counting-provider) messages &key temperature max-tokens)
  (declare (ignore messages temperature max-tokens))
  (bt:with-lock-held ((counting-lock provider))
    (setf (counting-most provider)
          (max (counting-most provider) (incf (counting-in-flight provider)))))
  (sleep 0.2)
  (bt:with-lock-held ((counting-lock provider))
    (decf (counting-in-flight provider)))
  :reply)

(defun %most-at-once (provider &key (threads 4))
  "The most calls PROVIDER was in at once while THREADS threads each made one
CALL-MODEL, with this thread's *ENDPOINT-LIMITS*."
  (let ((workers (loop repeat threads
                       collect (bt:make-thread
                                (lambda () (call-model provider '()))
                                ;; a binding's cdr is a form the new thread evaluates
                                :initial-bindings (list (cons '*endpoint-limits*
                                                              (list 'quote *endpoint-limits*)))))))
    (mapc #'bt:join-thread workers)
    (counting-most provider)))

(defun %fresh-host ()
  "A host no earlier test used: an endpoint's slots are kept for the process."
  (format nil "clh-limit-~36R.invalid" (random (expt 36 8))))

(deftest an-endpoint-is-its-host-and-port
  (ok (equal "192.168.0.17:8000" (endpoint-key "http://192.168.0.17:8000/v1")))
  (ok (equal "api.anthropic.com" (endpoint-key "https://API.anthropic.com/v1/messages")))
  (ok (equal "localhost:8080" (endpoint-key "localhost:8080/v1"))))

(deftest a-limit-is-looked-up-by-endpoint-then-host
  (let ((*endpoint-limits* '(("gpu.local:9000" . 3) ("api.anthropic.com" . 8))))
    (ok (eql 3 (endpoint-limit "gpu.local:9000")))
    (ok (eql 8 (endpoint-limit "api.anthropic.com")))
    (ok (eql *default-endpoint-limit* (endpoint-limit "gpu.local:9001")))
    (ok (eql 1 *default-endpoint-limit*) "a local server takes one request at a time")))

(deftest no-more-requests-in-flight-than-the-endpoints-limit
  (let* ((host (%fresh-host))
         (*endpoint-limits* (list (cons host 2))))
    (ok (eql 2 (%most-at-once (make-instance 'counting-provider
                                             :endpoint (format nil "http://~A/v1" host))))))
  (let ((host (%fresh-host)))
    (ok (eql 1 (%most-at-once (make-instance 'counting-provider
                                             :endpoint (format nil "http://~A:8000/v1" host))))
        "the default: one at a time"))
  (ok (eql 4 (%most-at-once (make-instance 'counting-provider)))
      "a provider without an endpoint is not held back"))

(deftest the-real-providers-name-their-endpoints
  (ok (equal "http://192.168.0.17:8000/v1"
             (provider-endpoint (make-openai-provider :base-url "http://192.168.0.17:8000/v1"
                                                      :api-key "k" :model "m"))))
  (ok (equal "https://api.anthropic.com"
             (provider-endpoint (make-anthropic-provider :api-key "k"))))
  (ok (null (provider-endpoint :not-a-provider))
      "anything else names none"))
