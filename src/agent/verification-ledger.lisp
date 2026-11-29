;;;; src/agent/verification-ledger.lisp
;;;;
;;;; Verification context (§3.9) with the §7 three-state separation
;;;; (runtime-observed / source-persisted / clean-verified) and the
;;;; §8 failure ledger (active vs resolved). Clean verification is
;;;; DERIVED from event order — kill < load < test, no repl-eval
;;;; since the kill, no successful patch since the load — so no new
;;;; event convention is needed (spec: 最終判定は clean runtime).

(defpackage #:cl-harness/src/agent/verification-ledger
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/projection
                #:projection
                #:apply-interaction
                #:interaction-tool
                #:interaction-succeeded-p
                #:interaction-result
                #:interaction-error-message
                #:interaction-observation-seq
                #:result-text
                #:result-status-error-message
                #:+patch-tool-names+)
  (:export #:verification-ledger
           #:last-load
           #:last-test
           #:load-result-ok-p
           #:load-result-summary
           #:load-result-seq
           #:test-run-passed
           #:test-run-failed
           #:test-run-clean-p
           #:test-run-seq
           #:last-invocation-error
           #:invocation-error-text
           #:invocation-error-seq
           #:run-tests-no-signal-reason
           #:clean-verified-p
           #:active-failures
           #:resolved-failures
           #:failure-record-test-name
           #:failure-record-reason
           #:failure-record-seq
           #:failure-record-patch-seq
           #:failure-record-resolved-seq))

(in-package #:cl-harness/src/agent/verification-ledger)

(defstruct (load-result (:conc-name load-result-))
  ok-p summary seq)

(defun %compiler-error-detail (result)
  "The compiler's first caught ERROR or WARNING block in a failed load-system
RESULT's compiler_output, with the form it was in, on one line (bounded), or
NIL. That block is the cause; the status message only says that compile-file
failed (P15b 020: the agent reloaded ~60 times on \"COMPILE-FILE-ERROR while
compiling\" alone)."
  (let ((output (and (hash-table-p result) (gethash "compiler_output" result))))
    (when (stringp output)
      (let* ((lines (mapcar (lambda (line) (string-trim '(#\; #\Space #\Tab #\Return) line))
                            (uiop:split-string output :separator '(#\Newline))))
             (at (position-if (lambda (line)
                                (member line '("caught ERROR:" "caught WARNING:") :test #'string=))
                              lines)))
        (when at
          (let* ((in (find-if (lambda (line) (uiop:string-prefix-p "in: " line))
                              lines :end at :from-end t))
                 (body (loop for line in (nthcdr (1+ at) lines)
                             until (or (uiop:string-prefix-p "caught " line)
                                       (uiop:string-prefix-p "compilation unit" line))
                             unless (zerop (length line)) collect line))
                 (text (format nil "~@[~A: ~]~{~A~^ ~}" in body)))
            (if (> (length text) 400)
                (concatenate 'string (subseq text 0 400) " …")
                text)))))))

(defun %load-summary (interaction)
  "The view's summary of a failed load-system INTERACTION: the error or
status message on one line, then the compiler's caught block when the result
carries one."
  (let* ((result (interaction-result interaction))
         (message (or (interaction-error-message interaction)
                      (result-status-error-message result)
                      (result-text interaction)))
         (detail (%compiler-error-detail result)))
    (format nil "~@[~A~]~@[ — ~A~]"
            (and message (substitute #\Space #\Newline message))
            detail)))

(defstruct (test-run (:conc-name test-run-))
  passed failed clean-p seq)

(defstruct (invocation-error (:conc-name invocation-error-))
  ;; A run-tests call that carried no verification signal (0 tests ran,
  ;; or every failure was a "No test found for ..." crash): the CALL
  ;; was wrong, not the code. Kept out of LAST-TEST and the failure
  ;; ledger, but remembered so the view can tell the model its
  ;; invocation — not its fix — failed.
  text seq)

(defstruct (failure-record (:conc-name failure-record-))
  test-name reason seq patch-seq (resolved-seq nil))

(defclass verification-ledger (projection)
  ((last-load :initform nil :accessor last-load)
   (last-test :initform nil :accessor last-test)
   (kill-seq :initform nil :accessor %kill-seq)
   (load-seq :initform nil :accessor %load-seq)
   (patch-seq :initform nil :accessor %patch-seq)
   (repl-seq :initform nil :accessor %repl-seq)
   (active-failures :initform nil :accessor active-failures
                    :documentation "FAILURE-RECORD structs, newest first.")
   (resolved-failures :initform nil :accessor resolved-failures
                      :documentation "Newest resolved first (§6.5).")
   (last-invocation-error :initform nil :accessor last-invocation-error
                          :documentation "Latest INVOCATION-ERROR
struct, or NIL — a discarded run-tests call (see the struct)."))
  (:documentation "Verification state (§3.9/§7/§8)."))

(defun %clean-test-p (ledger)
  "Kill < load < (this test), no repl-eval since the kill, no
successful patch since the load."
  (let ((kill (%kill-seq ledger))
        (load (%load-seq ledger))
        (patch (%patch-seq ledger))
        (repl (%repl-seq ledger)))
    (and kill load (> load kill)
         (or (null repl) (< repl kill))
         (or (null patch) (< patch load))
         t)))

(defun %result-int (result key)
  (when (hash-table-p result)
    (multiple-value-bind (value present-p) (gethash key result)
      (when (and present-p (integerp value)) value))))

(defun %failure-reason (entry)
  "Human-readable reason from a failed_tests ENTRY. Load errors carry
an explicit \"reason\"; Rove assertion entries carry the information
in \"description\" and \"values\" instead — compose those so the view
never renders \"?\" for a structured failure."
  (let ((reason (gethash "reason" entry))
        (description (gethash "description" entry))
        (values (gethash "values" entry)))
    (or reason
        (when description
          (if (and values (plusp (length values)))
              (format nil "~A [values:~{ ~A~}]"
                      description (coerce values 'list))
              description)))))

(defun %note-failure (ledger test-name reason seq)
  "Record an active failure. An equivalent one already active — same test
name, or same reason for unnamed (unstructured) failures — is REFRESHED to
this latest sighting (seq/patch-seq/reason) rather than left untouched: a
failure re-seen after a patch is current, not stale, and the staleness check
keys off the record's seq."
  (let ((duplicate
          (if test-name
              (find test-name (active-failures ledger)
                    :key #'failure-record-test-name :test #'equal)
              (find-if (lambda (failure)
                         (and (null (failure-record-test-name failure))
                              (equal reason (failure-record-reason failure))))
                       (active-failures ledger)))))
    (if duplicate
        (setf (failure-record-seq duplicate) seq
              (failure-record-patch-seq duplicate) (%patch-seq ledger)
              (failure-record-reason duplicate) reason)
        (push (make-failure-record :test-name test-name
                                   :reason reason
                                   :seq seq
                                   :patch-seq (%patch-seq ledger))
              (active-failures ledger)))))

(defun %resolve-all-failures (ledger seq)
  (dolist (failure (active-failures ledger))
    (setf (failure-record-resolved-seq failure) seq)
    (push failure (resolved-failures ledger)))
  (setf (active-failures ledger) nil))

(defun %not-found-reason-p (reason)
  "True for cl-mcp's mis-scoped run-tests entry (\"Test runner
crashed: No test found for ...\")."
  (and (stringp reason) (search "No test found for" reason) t))

(defparameter +no-signal-verdicts+
  '("unresolved" "result-unknown" "no-tests-ran" "all-skipped" "pass-incomplete")
  "run-tests verdicts (cl-mcp ≥ 3.3) under which the run says nothing about
the code: a resolution failure, an uncounted fallback run, nothing run, only
skips, or a pass with tests left unrun. None may resolve a failure or count
as green.")

(defun %first-failure-reason (result)
  "The first failed_tests entry's reason in RESULT, or NIL."
  (let ((entries (and (hash-table-p result) (gethash "failed_tests" result))))
    (when (and (consp entries) (hash-table-p (first entries)))
      (%failure-reason (first entries)))))

(defun %invocation-error-text (result passed failed)
  "Reason string when a run-tests RESULT carries no verification signal —
the CALL was wrong, not the code — else NIL.

cl-mcp ≥ 3.3 says so itself through \"verdict\": unresolved (a test name
that does not resolve; reported as a TEST-RESOLUTION entry with failed=1),
result-unknown (the ASDF fallback, e.g. the MAIN system named instead of
the test system), no-tests-ran, all-skipped and pass-incomplete. Older
cl-mcp has no verdict, so two shapes are recognised from the counts
(blind-guided trace, 2026-07-12): 0/0 — folding failed=0 as green RESOLVED
every active failure — and every failed_tests entry a \"No test found for\"
crash — folding it as red sent a model that had already landed the correct
fix chasing a phantom. The verdict check comes first: on cl-mcp 3.3 the
July text no longer appears and a mis-scoped call read as a real red
(2026-11-29 compat golden E2)."
  (let ((verdict (and (hash-table-p result) (gethash "verdict" result))))
    (cond
      ((member verdict +no-signal-verdicts+ :test #'equal)
       (format nil "run-tests verdict ~A — the call carried no verification signal~@[: ~A~]"
               verdict (%first-failure-reason result)))
      ((and (eql passed 0) (eql failed 0))
       "run-tests ran 0 tests (wrong system? name the TEST system)")
      ((and failed (plusp failed))
       (let ((entries (when (hash-table-p result)
                        (gethash "failed_tests" result))))
         (when (and (consp entries)
                    (every (lambda (entry)
                             (and (hash-table-p entry)
                                  (%not-found-reason-p
                                   (%failure-reason entry))))
                           entries))
           (%failure-reason (first entries))))))))

(defun run-tests-no-signal-reason (result)
  "Why the run-tests RESULT verified nothing (the call was wrong, not the code:
an unresolved test name, the main system's 0/0, ...), or NIL when it carries a
verification signal. The ledger records such a run as an invocation error, and
the governor's stall counter skips it."
  (%invocation-error-text result (%result-int result "passed") (%result-int result "failed")))

(defun %record-test-run (ledger interaction)
  (let* ((result (interaction-result interaction))
         (seq (interaction-observation-seq interaction))
         (passed (%result-int result "passed"))
         (failed (%result-int result "failed"))
         (invocation-error (%invocation-error-text result passed failed)))
    (when invocation-error
      ;; The call was wrong, not the code: remember it for the view,
      ;; touch neither LAST-TEST nor the failure ledger.
      (setf (last-invocation-error ledger)
            (make-invocation-error :text invocation-error :seq seq))
      (return-from %record-test-run))
    (setf (last-test ledger)
          (make-test-run :passed passed :failed failed
                         :clean-p (%clean-test-p ledger) :seq seq))
    (cond
      ((and failed (plusp failed))
       (let ((entries (when (hash-table-p result)
                        (gethash "failed_tests" result))))
         (if (consp entries)
             (dolist (entry entries)
               (when (hash-table-p entry)
                 (%note-failure ledger
                                (gethash "test_name" entry)
                                (%failure-reason entry)
                                seq)))
             (%note-failure ledger nil
                            (format nil "~A test(s) failed" failed)
                            seq))))
      ((eql failed 0)
       (%resolve-all-failures ledger seq)))))

(defmethod apply-interaction ((ledger verification-ledger) interaction)
  (let ((tool (interaction-tool interaction))
        (seq (interaction-observation-seq interaction))
        (ok (interaction-succeeded-p interaction)))
    (cond
      ((string= tool "pool-kill-worker")
       (when ok (setf (%kill-seq ledger) seq)))
      ((string= tool "repl-eval")
       (setf (%repl-seq ledger) seq))
      ((member tool +patch-tool-names+ :test #'string=)
       (when ok (setf (%patch-seq ledger) seq)))
      ((string= tool "load-system")
       (setf (last-load ledger)
             (make-load-result
              :ok-p ok
              :summary (or (interaction-error-message interaction)
                           (unless ok (%load-summary interaction)))
              :seq seq))
       (when ok (setf (%load-seq ledger) seq)))
      ((string= tool "run-tests")
       (%record-test-run ledger interaction))))
  ledger)

(defun clean-verified-p (ledger)
  "True when the LATEST test run was clean (kill→load→test order) and
fully green — the only state the spec accepts as final truth (§7)."
  (let ((run (last-test ledger)))
    (and run (test-run-clean-p run) (eql 0 (test-run-failed run)) t)))
