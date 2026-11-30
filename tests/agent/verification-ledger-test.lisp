;;;; tests/agent/verification-ledger-test.lisp
;;;;
;;;; Unit tests for src/agent/verification-ledger.lisp (§3.9 / §7
;;;; runtime-source-verified separation, §8 failure ledger). Clean
;;;; verification is DERIVED from event order: kill < load < test,
;;;; no repl-eval since the kill, no successful patch since the load.

(defpackage #:cl-harness/tests/agent/verification-ledger-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-interaction
                #:interaction)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:verification-ledger
                #:last-load
                #:last-test
                #:load-result-ok-p
                #:load-result-seq
                #:load-result-summary
                #:test-run-passed
                #:test-run-seq
                #:test-run-clean-p
                #:last-invocation-error
                #:invocation-error-text
                #:invocation-error-seq
                #:clean-verified-p
                #:active-failures
                #:resolved-failures
                #:failure-record-test-name
                #:failure-record-reason
                #:failure-record-seq
                #:failure-record-patch-seq
                #:failure-record-resolved-seq))

(in-package #:cl-harness/tests/agent/verification-ledger-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %feed (ledger tool seq &key arguments result error)
  (apply-interaction ledger
                     (make-instance 'interaction
                                    :tool tool
                                    :arguments arguments
                                    :result result
                                    :error-message error
                                    :action-seq (1- seq)
                                    :observation-seq seq)))

(defun %tests-result (passed failed &rest failure-plists)
  (%hash "passed" passed "failed" failed
         "failed_tests" (mapcar (lambda (plist) (apply #'%hash plist))
                                failure-plists)))

(deftest load-results-are-recorded
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "load-system" 2)
    (ok (load-result-ok-p (last-load ledger)))
    (ok (= 2 (load-result-seq (last-load ledger))))
    (%feed ledger "load-system" 4 :error "compile failed")
    (ok (not (load-result-ok-p (last-load ledger))))))

(deftest a-failed-load-keeps-the-compilers-caught-error
  ;; P15b 020: the load line said only "COMPILE-FILE-ERROR while compiling
  ;; ..."; the cause sat in compiler_output, and the agent re-read and
  ;; reloaded ~60 times without editing again.
  (let ((ledger (make-instance 'verification-ledger))
        (output (format nil "~{~A~%~}"
                        (list "; file: /x/src/main.lisp"
                              "; in: DEFUN DEDUPE"
                              ";     (LOOP :FOR ITEM ...)"
                              "; "
                              "; caught ERROR:"
                              ";   during macroexpansion of (LOOP :FOR ITEM ...). Use *BREAK-ON-SIGNALS* to"
                              ";   intercept."
                              ";   "
                              ";    A compound form was expected, but :RETURN found."
                              ";   current LOOP context: :FINALLY :RETURN RESULT."
                              "; "
                              "; compilation unit aborted"))))
    (%feed ledger "load-system" 5
           :result (%hash "status" "error"
                          "message" (format nil "COMPILE-FILE-ERROR while~%compiling #<CL-SOURCE-FILE ~
\"demo/src/main\" \"lisp\">")
                          "compiler_output" output))
    (let ((summary (load-result-summary (last-load ledger))))
      (ng (load-result-ok-p (last-load ledger)))
      (ok (search "COMPILE-FILE-ERROR while compiling" summary) "the message, on one line")
      (ok (search "in: DEFUN DEDUPE" summary))
      (ok (search "A compound form was expected, but :RETURN found." summary))
      (ok (search ":FINALLY :RETURN RESULT" summary))))
  ;; a full WARNING (an undefined variable) fails compile-file the same way
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "load-system" 6
           :result (%hash "status" "error" "message" "COMPILE-FILE-ERROR while compiling"
                          "compiler_output"
                          (format nil "; in: DEFUN ADD~%; caught WARNING:~%;   undefined variable: ~
SMOKE/SRC/ADD::ZZZ~%; ~%; compilation unit finished~%")))
    (ok (search "undefined variable: SMOKE/SRC/ADD::ZZZ" (load-result-summary (last-load ledger))))))

(deftest dirty-run-is-not-clean
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "load-system" 2)
    (%feed ledger "run-tests" 3 :result (%tests-result 5 0))
    (ok (not (test-run-clean-p (last-test ledger))))
    (ok (not (clean-verified-p ledger)))))

(deftest kill-load-test-is-clean
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "pool-kill-worker" 5)
    (%feed ledger "load-system" 6)
    (%feed ledger "run-tests" 7 :result (%tests-result 5 0))
    (ok (test-run-clean-p (last-test ledger)))
    (ok (clean-verified-p ledger))))

(deftest assertion-failures-compose-reason-from-description-and-values
  ;; Rove assertion entries carry no "reason" key — the information
  ;; lives in description/values. The guided live run showed the cost
  ;; of dropping it: the view rendered "ADD-ADDS: ?" and the agent had
  ;; nothing to reason from.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3
           :result (%tests-result
                    0 1
                    (list "test_name" "ADD-ADDS"
                          "description" "Expect (= 5 (ADD 2 3)) to be true."
                          "values" (list "5" "2" "3" "-1"))))
    (let ((failure (first (active-failures ledger))))
      (ok (equal "ADD-ADDS" (failure-record-test-name failure)))
      (ok (equal "Expect (= 5 (ADD 2 3)) to be true. [values: 5 2 3 -1]"
                 (failure-record-reason failure))))))

(deftest repl-eval-after-kill-breaks-clean
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "pool-kill-worker" 5)
    (%feed ledger "repl-eval" 6)
    (%feed ledger "load-system" 7)
    (%feed ledger "run-tests" 8 :result (%tests-result 5 0))
    (ok (not (clean-verified-p ledger)))))

(deftest patch-after-load-breaks-clean
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "pool-kill-worker" 5)
    (%feed ledger "load-system" 6)
    (%feed ledger "lisp-edit-form" 7 :arguments (%hash "file_path" "a"))
    (%feed ledger "run-tests" 8 :result (%tests-result 5 0))
    (ok (not (clean-verified-p ledger)))))

(deftest failures-activate-then-resolve
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "lisp-edit-form" 3 :arguments (%hash "file_path" "a"))
    (%feed ledger "run-tests" 4
           :result (%tests-result 4 1 (list "test_name" "t-one"
                                            "reason" "boom")))
    (let ((failure (first (active-failures ledger))))
      (ok (= 1 (length (active-failures ledger))))
      (ok (equal "t-one" (failure-record-test-name failure)))
      (ok (equal "boom" (failure-record-reason failure)))
      (ok (= 3 (failure-record-patch-seq failure))))
    ;; Same failure again: no duplicate.
    (%feed ledger "run-tests" 6
           :result (%tests-result 4 1 (list "test_name" "t-one"
                                            "reason" "boom")))
    (ok (= 1 (length (active-failures ledger))))
    ;; Green run resolves.
    (%feed ledger "run-tests" 9 :result (%tests-result 5 0))
    (ok (null (active-failures ledger)))
    (ok (= 1 (length (resolved-failures ledger))))
    (ok (= 9 (failure-record-resolved-seq
              (first (resolved-failures ledger)))))))

(deftest graceful-without-structured-counts
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3
           :result (%hash "content" (list (%hash "type" "text"
                                                 "text" "ok"))))
    (ok (last-test ledger))
    (ok (null (test-run-passed (last-test ledger))))
    (ok (null (active-failures ledger)))
    (ok (not (clean-verified-p ledger)))))

(deftest unnamed-failures-deduplicate-by-reason
  ;; Final-review fix: consecutive unstructured red runs must not
  ;; accumulate one record each.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3 :result (%hash "passed" 4 "failed" 2))
    (%feed ledger "run-tests" 5 :result (%hash "passed" 4 "failed" 2))
    (ok (= 1 (length (active-failures ledger))))))

(deftest recurring-failure-refreshes-its-sequence
  ;; A failure re-observed after a later patch is CURRENT, not stale. The
  ;; dedup must REFRESH the record's seq/patch-seq to the latest sighting,
  ;; else the pre-patch staleness check (context-compiler) mislabels a
  ;; still-red-after-patch failure as predating the patch and tells the model
  ;; to re-run tests it just ran.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "lisp-edit-form" 3 :arguments (%hash "file_path" "a"))
    (%feed ledger "run-tests" 4
           :result (%tests-result 4 1 (list "test_name" "t-one"
                                            "reason" "boom")))
    (let ((failure (first (active-failures ledger))))
      (ok (= 4 (failure-record-seq failure)))
      (ok (= 3 (failure-record-patch-seq failure))))
    ;; A later patch, then the SAME test fails again — still red afterwards.
    (%feed ledger "lisp-edit-form" 6 :arguments (%hash "file_path" "a"))
    (%feed ledger "run-tests" 8
           :result (%tests-result 4 1 (list "test_name" "t-one"
                                            "reason" "boom")))
    (ok (= 1 (length (active-failures ledger))))
    (let ((failure (first (active-failures ledger))))
      ;; refreshed to the post-patch observation, not the stale pre-patch seq
      (ok (= 8 (failure-record-seq failure)))
      (ok (= 6 (failure-record-patch-seq failure))))))

(deftest iserror-load-is-not-ok
  ;; SP4 coherence fix: cl-mcp reports tool failure via result isError,
  ;; not a transport error. A failed load must not enable clean-verify.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "pool-kill-worker" 5)
    (%feed ledger "load-system" 6 :result (%hash "isError" t))
    (ok (not (load-result-ok-p (last-load ledger))))
    (%feed ledger "run-tests" 7 :result (%tests-result 5 0))
    (ok (not (clean-verified-p ledger)))))

(deftest not-found-run-is-an-invocation-error-not-a-verification
  ;; Bottleneck 4 (2026-07-12): a mis-scoped run-tests (wrong test name)
  ;; returns failed=1 whose only failure is cl-mcp's "No test found for
  ;; ..." crash entry. Folding that as a red verification sent a model
  ;; that had already landed the correct fix chasing a phantom.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3
           :result (%tests-result
                    0 1
                    (list "test_name" "NONEXISTENT-TEST"
                          "reason"
                          "Test runner crashed: No test found for S/TESTS::NONEXISTENT-TEST")))
    (ok (null (last-test ledger)))
    (ok (null (active-failures ledger)))
    (let ((invocation (last-invocation-error ledger)))
      (ok invocation)
      (ok (search "No test found" (invocation-error-text invocation)))
      (ok (= 3 (invocation-error-seq invocation))))))

(deftest zero-test-run-neither-verifies-nor-resolves
  ;; run-tests against the MAIN system instead of the test system runs
  ;; 0 tests and returns passed=0/failed=0. Folding that as failed=0
  ;; used to RESOLVE every active failure — a mis-invocation faked
  ;; green (2026-07-12 blind-guided trace, run-tests {system:"smoke"}).
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3
           :result (%tests-result 2 1 (list "test_name" "T-X" "reason" "boom")))
    (%feed ledger "run-tests" 5 :result (%tests-result 0 0))
    ;; The red run at seq 3 is still the last VERIFICATION...
    (ok (= 3 (test-run-seq (last-test ledger))))
    ;; ...and T-X is still an active failure.
    (ok (= 1 (length (active-failures ledger))))
    (ok (null (resolved-failures ledger)))
    (ok (search "0 tests" (invocation-error-text
                           (last-invocation-error ledger))))))

(deftest mixed-not-found-and-real-failures-still-verify
  ;; Over-discarding is worse than noise: when a scoped run names one
  ;; missing test but ALSO reports a real failure, the run carries
  ;; genuine verification signal and must be recorded.
  (let ((ledger (make-instance 'verification-ledger)))
    (%feed ledger "run-tests" 3
           :result (%tests-result
                    1 2
                    (list "test_name" "GONE"
                          "reason" "Test runner crashed: No test found for S/TESTS::GONE")
                    (list "test_name" "T-X" "reason" "boom")))
    (ok (= 3 (test-run-seq (last-test ledger))))
    (ok (find "T-X" (active-failures ledger)
              :key #'failure-record-test-name :test #'equal))
    (ok (null (last-invocation-error ledger)))))
