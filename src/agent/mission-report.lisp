;;;; src/agent/mission-report.lisp
;;;;
;;;; The evidence report and the handoff (Phase 4, docs/superpowers/specs/
;;;; 2026-11-30-mission-spec-and-report-design.md §3-§4): what a mission
;;;; verified, what it left unverified, what it changed, and — when it did not
;;;; finish — what the next person (or a stronger model) starts from. Built
;;;; from the mission's event log alone (I2), never from its own status (I3).

(defpackage #:cl-harness/src/agent/mission-report
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/event
                #:event-type
                #:event-seq
                #:event-payload)
  (:import-from #:cl-harness/src/agent/event-log
                #:read-events)
  (:import-from #:cl-harness/src/agent/world-model
                #:build-world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/goal-projection
                #:goal-text)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:patches
                #:patch-entry-file
                #:patch-entry-form-type
                #:patch-entry-form-name
                #:patch-entry-operation
                #:patch-entry-ok-p
                #:patch-entry-seq)
  (:import-from #:cl-harness/src/agent/verification-ledger
                #:active-failures
                #:failure-record-test-name
                #:failure-record-reason
                #:run-tests-no-signal-reason)
  (:import-from #:cl-harness/src/agent/exploration-ledger
                #:findings
                #:finding-hypothesis
                #:finding-text)
  (:import-from #:cl-harness/src/agent/spec-ledger
                #:contract-results
                #:contracts-verified-p
                #:contract-result-name
                #:contract-result-status
                #:contract-result-verified
                #:contract-result-seed)
  (:import-from #:cl-harness/src/agent/localization
                #:ledger-spectrum)
  (:import-from #:cl-harness/src/agent/usage
                #:model-usage-payload-p)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-id
                #:mission-spec-goal
                #:mission-spec-acceptance-tests
                #:mission-spec-contracts
                #:mission-spec-keep-api)
  (:export #:build-mission-report
           #:render-mission-report
           #:stop-category
           #:isolation-summary))

(in-package #:cl-harness/src/agent/mission-report)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %first-line (text)
  (let ((text (string-trim '(#\Space #\Tab #\Newline #\Return) text)))
    (subseq text 0 (or (position #\Newline text) (length text)))))

(defun %clip (text limit)
  "TEXT on one line (each run of whitespace one space), cut to LIMIT characters."
  (let ((flat (with-output-to-string (out)
                (let ((in-space nil))
                  (loop for char across (string-trim '(#\Space #\Tab #\Newline #\Return) text)
                        do (if (member char '(#\Space #\Tab #\Newline #\Return))
                               (unless in-space (write-char #\Space out) (setf in-space t))
                               (progn (write-char char out) (setf in-space nil))))))))
    (if (> (length flat) limit)
        (concatenate 'string (subseq flat 0 limit) "…")
        flat)))

(defun %status-name (status)
  (if (symbolp status)
      (string-downcase (symbol-name status))
      (princ-to-string status)))

(alexandria:define-constant +stop-categories+
    '(;; before "actions: ", which "identical consecutive actions: 5 >= 5" holds too
      ("identical consecutive actions" . "repetition")
      ("actions: " . "budget") ("max-turns" . "budget") ("wall-clock" . "budget")
      ("seconds: " . "budget") ("usd: " . "budget") ("budget: " . "budget")
      ("unparseable action" . "reply format") ("max-action-parse-errors" . "reply format")
      ("consecutive failed patches" . "failed patches") ("patches: " . "failed patches")
      ("stalled verify cycles" . "stall rule")
      ("model gave up" . "model gave up")
      ("independent check failed" . "independent check")
      ("unhandled error" . "error"))
  :test #'equal
  :documentation "Phrases of a mission's end reason and the layer they name (the
same classes as tools/bench/analyze.py endings). \"usd: \" is the governor's
cost breach, \"budget: \" a model call refused for the cost budget.")

(defun stop-category (status reason)
  "The layer that ended a mission: \"done\", \"budget\", \"reply format\",
\"failed patches\", \"stall rule\", \"repetition\", \"model gave up\", \"error\" or
\"other\", from STATUS and its REASON."
  (if (eq status :done)
      "done"
      (or (and (stringp reason)
               (cdr (find-if (lambda (entry) (search (car entry) reason))
                             +stop-categories+)))
          "other")))

(defun %oracle-results (events)
  "The payloads of EVENTS' oracle results, oldest first."
  (loop for event in events
        when (eq :oracle-result (event-type event))
          collect (event-payload event)))

(defun %last-clean-gate (events)
  "{pass, reason, checks} of the last clean-verification oracle result, or NIL.
CHECKS are the gate's parts when it is a conjunction (the test system, then the
acceptance contracts, the API comparison), as {oracle, pass, reason}."
  (let ((result (find "clean-verification" (%oracle-results events)
                      :key (lambda (payload) (gethash "oracle" payload))
                      :test #'equal :from-end t)))
    (and result
         (let* ((evidence (gethash "evidence" result))
                (children (and (hash-table-p evidence) (gethash "children" evidence))))
           (%hash "pass" (and (gethash "pass" result) t)
                  "reason" (gethash "reason" result)
                  "checks" (mapcar (lambda (child)
                                     (%hash "oracle" (gethash "oracle" child)
                                            "pass" (and (gethash "pass" child) t)
                                            "reason" (%clip (or (gethash "reason" child) "") 300)))
                                   (remove-if-not #'hash-table-p children)))))))

(defun %other-oracles (events)
  "The last result of every oracle other than the clean gate (an acceptance
contract, a review), as {oracle, pass, reason}."
  (let ((latest '()))
    (dolist (payload (%oracle-results events) (nreverse latest))
      (let ((name (gethash "oracle" payload)))
        (unless (equal name "clean-verification")
          (setf latest (remove name latest :key (lambda (entry) (gethash "oracle" entry))
                                           :test #'equal))
          (push (%hash "oracle" name "pass" (and (gethash "pass" payload) t)
                       "reason" (gethash "reason" payload))
                latest))))))

(defun %result-error (payload)
  "The failure text of an observation PAYLOAD, or NIL when the call succeeded."
  (let ((error-text (gethash "error" payload))
        (result (gethash "result" payload)))
    (cond (error-text (princ-to-string error-text))
          ((and (hash-table-p result) (gethash "isError" result))
           (let ((content (gethash "content" result)))
             (or (and (consp content) (hash-table-p (first content))
                      (gethash "text" (first content)))
                 "the tool reported an error"))))))

(defun %observation-errors (events)
  "Observation seq → failure text, for every call that failed."
  (let ((errors (make-hash-table)))
    (dolist (event events errors)
      (when (eq :observation (event-type event))
        (let ((text (%result-error (event-payload event))))
          (when text
            (setf (gethash (event-seq event) errors) (%clip text 300))))))))

(defun %last-green-seq (events)
  "The seq of the last run-tests that ran the whole test system (no test or
tests selection) and failed none, or NIL: a scoped run that passes says nothing
of the rest of the suite."
  (let ((seq nil)
        (scoped nil))
    (dolist (event events seq)
      (let ((payload (event-payload event)))
        (when (equal "run-tests" (gethash "tool" payload))
          (case (event-type event)
            (:action
             (let ((arguments (gethash "arguments" payload)))
               (setf scoped (and (hash-table-p arguments)
                                 (or (gethash "test" arguments) (gethash "tests" arguments))
                                 t))))
            (:observation
             (let ((result (gethash "result" payload)))
               (when (and (not scoped)
                          (hash-table-p result)
                          (not (run-tests-no-signal-reason result))
                          (eql 0 (gethash "failed" result))
                          (integerp (gethash "passed" result))
                          (plusp (gethash "passed" result)))
                 (setf seq (event-seq event)))))))))))

(defun %bare-test-name (name)
  (let ((colon (search "::" name :from-end t)))
    (if colon (subseq name (+ colon 2)) name)))

(defun %acceptance-tests (spec clean-gate failures)
  "Each of SPEC's acceptance tests and what the log says of it. It passed only
when the clean gate's check by name (the acceptance-tests oracle) passed: the
gate's run of the whole suite does not say which tests it ran."
  (when spec
    (let ((check (and clean-gate
                      (find "acceptance-tests" (gethash "checks" clean-gate)
                            :key (lambda (check) (gethash "oracle" check))
                            :test #'equal))))
      (mapcar (lambda (name)
                (%hash "name" name
                       "result"
                       (cond ((and check (gethash "pass" check))
                              "passed by name in the clean gate")
                             ((find (%bare-test-name name) failures
                                    :key (lambda (failure)
                                           (or (failure-record-test-name failure) ""))
                                    :test #'string-equal)
                              "failing")
                             (check "did not pass by name in the clean gate")
                             (t "not run by name in a clean image"))))
              (mission-spec-acceptance-tests spec)))))

(defun %contracts (world-model)
  "Every contract and property the log checked, oldest first, as {name, verified,
seed, stale}: verified only when its latest result passed with verification
after the latest successful patch (CONTRACTS-VERIFIED-P); stale when it passed
so before that patch, which a later change may have broken."
  (let ((ledger (world-model-projection world-model :spec)))
    (and ledger
         (mapcar (lambda (result)
                   (let* ((name (contract-result-name result))
                          (verified (contracts-verified-p ledger (list name)))
                          (passed (and (equal "passed" (contract-result-status result))
                                       (contract-result-verified result))))
                     (%hash "name" name
                            "verified" (and verified t)
                            "seed" (contract-result-seed result)
                            "stale" (and passed (not verified) t))))
                 (reverse (contract-results ledger))))))

(defun %gaps (spec clean-gate acceptance-tests contracts)
  "What the mission was asked to verify and did not (design §3): the clean gate;
each of ACCEPTANCE-TESTS (%ACCEPTANCE-TESTS) not passed by name in it; each of
CONTRACTS (%CONTRACTS) not verified after the last change, and each contract
SPEC names that no check reached; the public API when it was not compared."
  (let ((gaps '()))
    (cond ((null clean-gate)
           (push "the clean gate (kill the worker, load afresh, run the test system) never ran"
                 gaps))
          ((not (gethash "pass" clean-gate))
           (push (format nil "the clean gate failed: ~A" (gethash "reason" clean-gate)) gaps)))
    (dolist (test acceptance-tests)
      (unless (equal "passed by name in the clean gate" (gethash "result" test))
        (push (format nil "acceptance test ~A: ~A" (gethash "name" test) (gethash "result" test))
              gaps)))
    (dolist (contract contracts)
      (unless (gethash "verified" contract)
        (push (format nil (if (gethash "stale" contract)
                              "contract ~A was last verified before the last change"
                              "contract ~A is not verified")
                      (gethash "name" contract))
              gaps)))
    (when spec
      (let ((requested (mission-spec-contracts spec)))
        (dolist (name (and requested (append (gethash "functions" requested)
                                             (gethash "properties" requested))))
          (unless (find name contracts :key (lambda (contract) (gethash "name" contract))
                                       :test #'string-equal)
            (push (format nil "contract ~A was never checked" name) gaps))))
      (when (and (mission-spec-keep-api spec)
                 (not (and clean-gate
                           (find "api" (gethash "checks" clean-gate)
                                 :key (lambda (check) (gethash "oracle" check))
                                 :test #'equal))))
        (push (format nil "the public API of ~{~A~^, ~} was not compared in a clean image"
                      (mission-spec-keep-api spec))
              gaps)))
    (nreverse gaps)))

(defun %form-label (patch)
  (format nil "~@[~A ~]~@[~A~]" (patch-entry-form-type patch) (patch-entry-form-name patch)))

(defun %changes (world-model errors with-errors-p)
  "The patch attempts, oldest first, as {file, form, operation, ok} — and their
failure text when WITH-ERRORS-P."
  (let ((changes (world-model-projection world-model :changes)))
    (and changes
         (mapcar (lambda (patch)
                   (let ((entry (%hash "file" (patch-entry-file patch)
                                       "form" (%form-label patch)
                                       "operation" (patch-entry-operation patch)
                                       "ok" (and (patch-entry-ok-p patch) t))))
                     (when (and with-errors-p (not (patch-entry-ok-p patch)))
                       (setf (gethash "error" entry)
                             (gethash (patch-entry-seq patch) errors)))
                     entry))
                 (reverse (patches changes))))))

(defun %suspects (world-model)
  "The spectrum probe's suspects and missing names' mentions, one line each."
  (let* ((localization (world-model-projection world-model :localization))
         (report (and localization (ledger-spectrum localization))))
    (when report
      (append
       (mapcar (lambda (suspect)
                 (format nil "~A:~A ~A" (gethash "file" suspect) (gethash "line" suspect)
                         (gethash "head" suspect)))
               (gethash "suspects" report))
       (loop for mention in (gethash "mentions" report)
             append (mapcar (lambda (form)
                              (format nil "~A is missing; ~A:~A mentions it: ~A"
                                      (gethash "name" mention) (gethash "file" form)
                                      (gethash "line" form) (gethash "head" form)))
                            (gethash "forms" mention)))))))

(defun %cost (events)
  "{calls, input_tokens, output_tokens, usd, unpriced_calls} of EVENTS'
model_usage metrics (2026-11-30-cost-budget-design.md §4). USD adds up the calls
at a known price; UNPRICED_CALLS counts the others (a local endpoint's)."
  (let ((calls 0) (input 0) (output 0) (usd 0) (unpriced 0))
    (dolist (event events)
      (let ((payload (event-payload event)))
        (when (and (eq :metric (event-type event)) (model-usage-payload-p payload))
          (let ((in (gethash "input_tokens" payload))
                (out (gethash "output_tokens" payload))
                (cost (gethash "usd" payload)))
            (incf calls)
            (when (integerp in) (incf input in))
            (when (integerp out) (incf output out))
            (if (realp cost) (incf usd cost) (incf unpriced))))))
    (%hash "calls" calls "input_tokens" input "output_tokens" output
           "usd" (/ (round (* usd 1000000)) 1d6) "unpriced_calls" unpriced)))

(defun %isolation (events)
  "Where the mission's cl-mcp ran, as its log states it (the last :note of kind
isolation, 2026-11-30-sandbox-design.md §2.4), without that kind; NIL when the
log does not say (an environment a test made)."
  (let ((payload nil))
    (dolist (event events)
      (when (and (eq :note (event-type event))
                 (hash-table-p (event-payload event))
                 (equal "isolation" (gethash "kind" (event-payload event))))
        (setf payload (event-payload event))))
    (when payload
      (let ((copy (alexandria:copy-hash-table payload)))
        (remhash "kind" copy)
        copy))))

(defun isolation-summary (isolation)
  "ISOLATION (a mission's isolation record, or its report's mission.isolation) on
one line: docker (image, cl-mcp; network, limits; read-only paths), or none and
why — the level asked for, and the reason a preferred sandbox was not there."
  (cond ((equal "docker" (gethash "mode" isolation))
         (format nil "docker (~A~@[, cl-mcp ~A~]; network ~A, memory ~A, ~A cpus, ~A pids~
~@[; read-only: ~{~A~^, ~}~])"
                 (gethash "image" isolation) (gethash "cl_mcp" isolation)
                 (gethash "network" isolation) (gethash "memory" isolation)
                 (gethash "cpus" isolation) (gethash "pids" isolation)
                 (gethash "read_only" isolation)))
        ((equal "none" (gethash "requested" isolation))
         "none (as the spec asks)")
        (t
         (format nil "none (~A)~@[ — ~A~]" (gethash "requested" isolation)
                 (gethash "reason" isolation)))))

(defun build-mission-report (log-path &key spec status reason seconds)
  "The evidence report of the mission whose event log is LOG-PATH, as an EQUAL
hash-table ready for YASON:ENCODE (design §3; NIL encodes as null). SPEC is its
MISSION-SPEC, or NIL; STATUS (:done, :parked or :failed) and REASON are how it
ended; SECONDS its wall clock. The verification section is read from the log's
oracle results, not from STATUS: a :done whose clean gate the log does not show
green is reported as a gap. A handoff (§4) is added unless STATUS is :done."
  (let* ((events (read-events log-path))
         (world-model (build-world-model log-path))
         (verification (world-model-projection world-model :verification))
         (clean-gate (%last-clean-gate events))
         (failures (and verification (active-failures verification)))
         (acceptance-tests (%acceptance-tests spec clean-gate failures))
         (contracts (%contracts world-model))
         (errors (%observation-errors events))
         (report (make-hash-table :test #'equal)))
    (setf (gethash "mission" report)
          (%hash "id" (and spec (mission-spec-id spec))
                 "goal" (%first-line (or (and spec (mission-spec-goal spec))
                                         (goal-text (world-model-projection world-model :goal))
                                         ""))
                 "status" (%status-name status)
                 "reason" reason
                 "actions" (count :action events :key #'event-type)
                 "seconds" seconds
                 "cost" (%cost events)
                 "isolation" (%isolation events))
          (gethash "verification" report)
          (%hash "clean_gate" clean-gate
                 "acceptance_tests" acceptance-tests
                 "contracts" contracts
                 "oracles" (%other-oracles events))
          (gethash "gaps" report) (%gaps spec clean-gate acceptance-tests contracts)
          (gethash "changes" report) (%changes world-model errors nil))
    (unless (eq status :done)
      (setf (gethash "handoff" report)
            (%hash "stopped_by" (stop-category status reason)
                   "suspects" (%suspects world-model)
                   "attempts" (%changes world-model errors t)
                   "remaining_failures"
                   (mapcar (lambda (failure)
                             (%hash "test" (or (failure-record-test-name failure) "(unnamed)")
                                    "reason" (%clip (or (failure-record-reason failure) "") 300)))
                           (reverse failures))
                   "last_green_seq" (%last-green-seq events)
                   "findings" (mapcar (lambda (finding)
                                        (%clip (format nil "~A: ~A" (finding-hypothesis finding)
                                                       (finding-text finding))
                                               300))
                                      (reverse (findings (world-model-projection
                                                          world-model :exploration)))))))
    report))

(defun render-mission-report (report)
  "REPORT (BUILD-MISSION-REPORT's table) as Markdown, in the order a reviewer
decides: the result, what was verified, what was not, what changed, and the
handoff when the mission did not finish."
  (let* ((mission (gethash "mission" report))
         (verification (gethash "verification" report))
         (clean-gate (gethash "clean_gate" verification))
         (handoff (gethash "handoff" report)))
    (with-output-to-string (out)
      (format out "# Mission ~A: ~A~%~%~A~%~%" (or (gethash "id" mission) "(unnamed)")
              (gethash "status" mission) (gethash "goal" mission))
      (format out "- result: ~A~@[ — ~A~]~%- actions: ~A~@[, seconds: ~A~]~%"
              (gethash "status" mission) (gethash "reason" mission)
              (gethash "actions" mission) (gethash "seconds" mission))
      (let ((cost (gethash "cost" mission)))
        (when (and cost (plusp (gethash "calls" cost)))
          (format out "- cost: $~,4F (~D call~:P, ~D tokens in, ~D out~
~[~:;; ~:*~D at no known price~])~%"
                  (gethash "usd" cost) (gethash "calls" cost) (gethash "input_tokens" cost)
                  (gethash "output_tokens" cost) (gethash "unpriced_calls" cost))))
      (let ((isolation (gethash "isolation" mission)))
        (when isolation
          (format out "- isolation: ~A~%" (isolation-summary isolation))))
      (when (gethash "escalation" report)
        (format out "~%## Earlier attempts~%~%")
        (dolist (attempt (gethash "escalation" report))
          (format out "- ~A: ~A~@[ — ~A~] (branch ~A~@[, commit ~A~])~%"
                  (gethash "model" attempt) (gethash "status" attempt)
                  (gethash "reason" attempt) (gethash "branch" attempt)
                  (gethash "commit" attempt))))
      (format out "~%## Verification~%~%- clean gate: ~A~%"
              (if clean-gate
                  (format nil "~:[FAIL~;PASS~] — ~A" (gethash "pass" clean-gate)
                          (gethash "reason" clean-gate))
                  "not run"))
      (dolist (check (and clean-gate (gethash "checks" clean-gate)))
        (format out "  - ~A: ~:[FAIL~;PASS~] — ~A~%" (gethash "oracle" check)
                (gethash "pass" check) (gethash "reason" check)))
      (dolist (test (gethash "acceptance_tests" verification))
        (format out "- acceptance test ~A: ~A~%" (gethash "name" test) (gethash "result" test)))
      (dolist (contract (gethash "contracts" verification))
        (format out "- contract ~A: ~:[not verified~;verified~]~@[ (seed ~A)~]~
~:[~; — last verified before the last change~]~%"
                (gethash "name" contract) (gethash "verified" contract)
                (gethash "seed" contract) (gethash "stale" contract)))
      (dolist (oracle (gethash "oracles" verification))
        (format out "- ~A: ~:[FAIL~;PASS~]~@[ — ~A~]~%" (gethash "oracle" oracle)
                (gethash "pass" oracle) (gethash "reason" oracle)))
      (format out "~%## Gaps~%~%~:[- none~%~;~:*~{- ~A~%~}~]" (gethash "gaps" report))
      (format out "~%## Changes~%~%")
      (if (gethash "changes" report)
          (dolist (change (gethash "changes" report))
            (format out "- ~A (~A) ~A — ~:[failed~;ok~]~%" (gethash "file" change)
                    (gethash "form" change) (gethash "operation" change) (gethash "ok" change)))
          (format out "- none~%"))
      (when handoff
        (format out "~%## Handoff~%~%- stopped by: ~A~@[ (~A)~]~%- last green test run: ~
~:[never~;~:*seq ~A~]~%"
                (gethash "stopped_by" handoff) (gethash "reason" mission)
                (gethash "last_green_seq" handoff))
        (format out "~%### Suspects~%~%~:[- none (no spectrum probe ran)~%~;~:*~{- ~A~%~}~]"
                (gethash "suspects" handoff))
        (format out "~%### What was tried~%~%")
        (if (gethash "attempts" handoff)
            (dolist (attempt (gethash "attempts" handoff))
              (format out "- ~A (~A) ~A — ~:[failed~@[: ~A~]~;ok~]~%" (gethash "file" attempt)
                      (gethash "form" attempt) (gethash "operation" attempt)
                      (gethash "ok" attempt) (gethash "error" attempt)))
            (format out "- no patch~%"))
        (format out "~%### Remaining failures~%~%")
        (if (gethash "remaining_failures" handoff)
            (dolist (failure (gethash "remaining_failures" handoff))
              (format out "- ~A: ~A~%" (gethash "test" failure) (gethash "reason" failure)))
            (format out "- none~%"))
        (format out "~%### Findings~%~%~:[- none~%~;~:*~{- ~A~%~}~]"
                (gethash "findings" handoff))))))
