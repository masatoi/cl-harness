;;;; tests/agent/mcp-stdio-test.lisp
;;;;
;;;; Tests for src/agent/mcp-stdio.lisp. Spawning a real cl-mcp
;;;; subprocess is gated on CL_HARNESS_INTEGRATION=1; everything else
;;;; drives the transport through injected in-memory streams plus
;;;; %ROUTE-RESPONSE-LINE so routing/lifecycle logic is exercised
;;;; without needing ros/cl-mcp at test time (legacy-proven pattern).

(defpackage #:cl-harness/tests/agent/mcp-stdio-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:transport-send-request
                #:transport-close
                #:initialize-mcp
                #:list-tools
                #:close-mcp-client)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:stdio-mcp-transport
                #:make-stdio-mcp-client
                #:stdio-mcp-error
                #:stdio-request-stream
                #:pinned-stdio-command
                #:%route-response-line))

(in-package #:cl-harness/tests/agent/mcp-stdio-test)

(defun %make-test-transport (&key (timeout 2))
  "STDIO-MCP-TRANSPORT bound to harmless in-memory streams. The reader
thread is NOT started; tests deliver responses via %ROUTE-RESPONSE-LINE
directly, so delivery runs under controlled timing without a live
subprocess."
  (make-instance 'stdio-mcp-transport
                 :request-stream (make-string-output-stream)
                 :response-stream (make-string-input-stream "")
                 :request-timeout timeout))

(deftest routes-response-by-id
  (let* ((transport (%make-test-transport))
         (out (cons nil nil))
         (sender (bordeaux-threads:make-thread
                  (lambda ()
                    (handler-case
                        (setf (car out)
                              (transport-send-request
                               transport
                               "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"foo\",\"params\":{}}"))
                      (error (c) (setf (cdr out) c))))
                  :name "stdio-test-sender")))
    (sleep 0.1)
    (%route-response-line
     transport "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"value\":42}}")
    (bordeaux-threads:join-thread sender)
    (ok (null (cdr out)))
    (ok (search "\"value\":42" (car out)))))

(deftest request-times-out
  (let ((transport (%make-test-transport :timeout 1))
        (outcome nil))
    (let ((sender (bordeaux-threads:make-thread
                   (lambda ()
                     (handler-case
                         (progn (transport-send-request
                                 transport
                                 "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"x\"}")
                                (setf outcome :returned))
                       (stdio-mcp-error () (setf outcome :timeout)))))))
      (bordeaux-threads:join-thread sender)
      (ok (eq :timeout outcome)))))

(deftest an-early-wakeup-keeps-waiting-for-the-response
  ;; CONDITION-WAIT may return before any response arrived (a spurious
  ;; wakeup, or a signal handled in the waiting thread). Reading that as a
  ;; timeout failed CI's compat-live job "after 600 s" within one second.
  (let* ((transport (%make-test-transport :timeout 5))
         (out (cons nil nil))
         (sender (bordeaux-threads:make-thread
                  (lambda ()
                    (handler-case
                        (setf (car out)
                              (transport-send-request
                               transport "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x\"}"))
                      (error (c) (setf (cdr out) c))))
                  :name "stdio-test-early-wakeup")))
    (sleep 0.1)
    ;; wake the waiter with no response for it (internal access: the test
    ;; plays the part of the runtime's spurious wakeup)
    (bordeaux-threads:with-lock-held ((cl-harness/src/agent/mcp-stdio::stdio-lock transport))
      (bordeaux-threads:condition-notify
       (cl-harness/src/agent/mcp-stdio::%pending-cv
        (gethash 5 (cl-harness/src/agent/mcp-stdio::stdio-pending transport)))))
    (sleep 0.2)
    (%route-response-line transport "{\"jsonrpc\":\"2.0\",\"id\":5,\"result\":{\"value\":1}}")
    (bordeaux-threads:join-thread sender)
    (ok (null (cdr out)) (format nil "no error (got ~A)" (cdr out)))
    (ok (search "\"value\":1" (or (car out) "")))))

(deftest notification-writes-and-returns-empty
  (let ((transport (%make-test-transport)))
    (ok (equal "" (transport-send-request
                   transport
                   "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}")))
    (ok (search "notifications/initialized"
                (get-output-stream-string
                 (stdio-request-stream transport))))))

(deftest closed-transport-rejects-send
  (let ((transport (%make-test-transport)))
    (transport-close transport)
    (ok (handler-case
            (progn (transport-send-request
                    transport "{\"jsonrpc\":\"2.0\",\"id\":9,\"method\":\"x\"}")
                   nil)
          (stdio-mcp-error () t)))))

(deftest close-wakes-blocked-sender
  (let* ((transport (%make-test-transport :timeout 30))
         (outcome nil)
         (sender (bordeaux-threads:make-thread
                  (lambda ()
                    (handler-case
                        (progn (transport-send-request
                                transport
                                "{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"x\"}")
                               (setf outcome :returned))
                      (stdio-mcp-error () (setf outcome :error)))))))
    (sleep 0.1)
    (transport-close transport)
    (bordeaux-threads:join-thread sender)
    (ok (eq :error outcome))))

(deftest stdio-error-prints-without-initargs
  (ok (stringp (princ-to-string (make-condition 'stdio-mcp-error)))))

(deftest pinned-stdio-command-pins-every-directory-through-the-environment
  ;; The pin must travel in the environment: cl-mcp's pool workers inherit
  ;; the server's environment but not its ASDF state (measured 2026-11-29).
  (let ((one (pinned-stdio-command "/opt/cl-mcp"))
        (two (pinned-stdio-command '("/opt/cl-mcp/" "/opt/cl-spec"))))
    (ok (equal "env" (first one)))
    (ok (equal "CL_SOURCE_REGISTRY=(:source-registry (:directory \"/opt/cl-mcp/\") :inherit-configuration)"
               (second one)))
    (ok (equal cl-harness/src/agent/mcp-stdio:*default-stdio-command* (cddr one)))
    (ok (equal (concatenate 'string
                            "CL_SOURCE_REGISTRY=(:source-registry"
                            " (:directory \"/opt/cl-mcp/\") (:directory \"/opt/cl-spec/\")"
                            " :inherit-configuration)")
               (second two)))
    (ok (equal '("echo" "x")
               (cddr (pinned-stdio-command "/opt/cl-mcp" :base '("echo" "x")))))
    ;; extra assignments ride the same env wrapper (cl-spec's tool group is
    ;; opt-in through MCP_ENABLE_TOOL_GROUPS)
    (let ((with-env (pinned-stdio-command "/opt/cl-mcp"
                                          :environment '("MCP_ENABLE_TOOL_GROUPS=cl-spec")
                                          :base '("echo"))))
      (ok (equal "MCP_ENABLE_TOOL_GROUPS=cl-spec" (third with-env)))
      (ok (equal '("echo") (cdddr with-env))))))

(deftest stdio-integration-against-real-cl-mcp
  (if (equal "1" (uiop:getenv "CL_HARNESS_INTEGRATION"))
      (let ((client (make-stdio-mcp-client :request-timeout 120)))
        (unwind-protect
             (progn
               (initialize-mcp client)
               (ok (plusp (length (coerce (list-tools client) 'list)))))
          (close-mcp-client client)))
      (ok t "skipped real-subprocess test (set CL_HARNESS_INTEGRATION=1)")))
