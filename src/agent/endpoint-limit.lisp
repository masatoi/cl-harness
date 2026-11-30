;;;; src/agent/endpoint-limit.lisp
;;;;
;;;; How many model requests may be in flight to one endpoint at once (roadmap
;;;; Phase 6, parallel runs). Every model call goes through CALL-MODEL, which
;;;; holds one of its endpoint's slots while the request is out. A local server
;;;; (vLLM on one GPU) falls over under parallel requests, so it takes one at a
;;;; time; the Claude API takes more. The slots are this process's: they keep the
;;;; threads of one process (a batch of missions) in line, not two processes.
;;;; Design: docs/superpowers/specs/2026-11-30-batch-design.md §1.1.

(defpackage #:cl-harness/src/agent/endpoint-limit
  (:use #:cl)
  (:import-from #:bordeaux-threads
                #:make-lock
                #:with-lock-held
                #:make-semaphore
                #:wait-on-semaphore
                #:signal-semaphore)
  (:import-from #:cl-harness/src/agent/model
                #:provider-endpoint)
  (:export #:*endpoint-limits*
           #:*default-endpoint-limit*
           #:endpoint-key
           #:endpoint-limit
           #:call-with-endpoint-slot))

(in-package #:cl-harness/src/agent/endpoint-limit)

(defvar *endpoint-limits* '(("api.anthropic.com" . 8))
  "The requests that may be in flight at once to an endpoint, as (KEY . COUNT):
KEY is a host:port, or a host for all its ports. An endpoint named nowhere here
takes *DEFAULT-ENDPOINT-LIMIT*.")

(defvar *default-endpoint-limit* 1
  "The limit of an endpoint *ENDPOINT-LIMITS* does not name: one request at a
time, what a local server on one GPU survives.")

(defvar *slots* (make-hash-table :test #'equal)
  "(KEY . LIMIT) → the semaphore of that endpoint's slots, for this process.")

(defvar *slots-lock* (make-lock "endpoint slots"))

(defun endpoint-key (url)
  "The host, with the port when URL names one, that URL's requests go to,
lower-cased: http://192.168.0.17:8000/v1 → \"192.168.0.17:8000\"."
  (let* ((scheme (search "://" url))
         (start (if scheme (+ scheme 3) 0))
         (end (or (position-if (lambda (char) (find char "/?#")) url :start start)
                  (length url))))
    (string-downcase (subseq url start end))))

(defun endpoint-limit (key)
  "The requests that may be in flight at once to the endpoint KEY (host:port):
its entry in *ENDPOINT-LIMITS*, else its host's, else *DEFAULT-ENDPOINT-LIMIT*;
never less than one."
  (let ((host (subseq key 0 (or (position #\: key) (length key)))))
    (max 1 (or (cdr (assoc key *endpoint-limits* :test #'string-equal))
               (cdr (assoc host *endpoint-limits* :test #'string-equal))
               *default-endpoint-limit*))))

(defun %slots (key)
  "The semaphore of KEY's slots at its current limit, made on first use."
  (let ((limit (endpoint-limit key)))
    (with-lock-held (*slots-lock*)
      (or (gethash (cons key limit) *slots*)
          (setf (gethash (cons key limit) *slots*)
                (make-semaphore :name key :count limit))))))

(defun call-with-endpoint-slot (provider thunk)
  "Call THUNK, a request to PROVIDER's model, holding one slot of PROVIDER's
endpoint (PROVIDER-ENDPOINT) until it returns or unwinds: a thread finding all
of them held waits. A provider that names no endpoint is not held back."
  (let ((url (provider-endpoint provider)))
    (if (stringp url)
        (let ((slots (%slots (endpoint-key url))))
          (wait-on-semaphore slots)
          (unwind-protect (funcall thunk)
            (signal-semaphore slots)))
        (funcall thunk))))
