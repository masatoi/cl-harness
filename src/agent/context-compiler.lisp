;;;; src/agent/context-compiler.lisp
;;;;
;;;; Context compiler (spec §8.3, doc §4/§5/§6): a pure function of
;;;; the world model producing a token-budget-bounded markdown view.
;;;; The budget is a HARD guarantee — every addition is admitted only
;;;; if the whole view still fits. Empty sections are elided (Phase J
;;;; lesson); staleness/promotion are render-time annotations
;;;; (Phase F/H lessons: annotate, don't filter — except the
;;;; failure-analysis view, which shows fresh probes only).

(defpackage #:cl-harness/src/agent/context-compiler
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/goal-projection
                #:goal-text
                #:acceptance-criteria
                #:non-goals
                #:decisions
                #:decision-text
                #:decision-rationale)
  (:import-from #:cl-harness/src/agent/exploration-ledger
                #:findings
                #:probes
                #:finding-hypothesis
                #:finding-text
                #:finding-decision
                #:finding-promoted-p
                #:probe-tool
                #:probe-code
                #:probe-summary
                #:probe-seq
                #:probe-stale-p)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:patches
                #:source-facts
                #:patch-entry-file
                #:patch-entry-form-type
                #:patch-entry-form-name
                #:patch-entry-operation
                #:patch-entry-content
                #:patch-entry-ok-p
                #:patch-entry-seq
                #:source-fact-file
                #:source-fact-detail
                #:source-fact-content
                #:source-fact-seq
                #:source-fact-stale-p)
  (:import-from #:cl-harness/src/agent/verification-ledger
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
                #:clean-verified-p
                #:active-failures
                #:resolved-failures
                #:failure-record-test-name
                #:failure-record-reason
                #:failure-record-seq
                #:failure-record-patch-seq
                #:failure-record-resolved-seq)
  (:import-from #:cl-harness/src/agent/spec-ledger
                #:contract-results
                #:active-counterexamples
                #:last-spec-call-error
                #:contract-result-name
                #:contract-result-kind
                #:contract-result-seed
                #:contract-result-verified
                #:contract-result-counterexample
                #:contract-result-failure-reason
                #:contract-result-replay
                #:contract-result-seq)
  (:import-from #:cl-harness/src/agent/localization
                #:ledger-spectrum
                #:ledger-probe-error)
  (:import-from #:cl-harness/src/agent/governor
                #:governor-max-actions
                #:governor-action-count
                #:governor-quiet-run)
  (:export #:compile-context
           #:estimate-tokens
           #:render-tool-schemas))

(in-package #:cl-harness/src/agent/context-compiler)

(defconstant +recent-limit+ 5
  "Max items rendered for recent-history sections.")

(defconstant +resolved-limit+ 3
  "Max resolved failures rendered (legacy regression-watch default).")

(defconstant +patch-content-limit+ 480
  "Capture bound for a patch's rendered content excerpt — keeps the
current-source echo within the view's token budget for large forms.")

(defun estimate-tokens (string)
  "Crude token estimate: ceiling(characters / 4)."
  (ceiling (length string) 4))

(defparameter +schema-noise-keys+
  '("readtable" "dry_run" "normalize_blank_lines"
    ;; cl-mcp 3.3 (2026-11): agent_id routes a call to another REPL worker
    ;; and was on every schema — a weak model invented one on 39% of its
    ;; guided calls; the rest are expert or safety knobs (edit guards,
    ;; multi-patch mode, unparseable overwrites, relaxed dependency warnings).
    "agent_id" "guard" "guard_token" "patches" "allow_unparseable_overwrite"
    "dependency_warnings")
  "Optional tool-schema keys omitted from RENDER-TOOL-SCHEMAS: niche knobs a
weak model fills with a hallucinated value — notably readtable, which it sets
to :common-lisp / :cl / :standard etc. and cl-mcp then rejects (\"Readtable :X
not found\"), stalling the patch loop. Dropping them removes the bait without
hiding any required or routinely-used argument. The environment also strips
the harness-owned ones from every call (+HARNESS-OWNED-ARGUMENTS+).")

(defparameter +schema-type-abbreviations+
  '(("string" . "str") ("integer" . "int") ("boolean" . "bool") ("number" . "num")
    ("array" . "array") ("object" . "object"))
  "How RENDER-TOOL-SCHEMAS writes a JSON-schema type.")

(defun %word-start (word text)
  "Index of the first occurrence of WORD in TEXT that begins a word, or NIL."
  (loop for start = (search word text) then (search word text :start2 (1+ start))
        while start
        when (or (zerop start) (not (alpha-char-p (char text (1- start)))))
          return start))

(defun %property-unit (property)
  "\"chars\" or \"lines\" when integer PROPERTY's description says it counts
characters or lines (whichever it names first), else NIL. fs-read-file counts
characters and lisp-read-file lines under the same offset/limit keys."
  (let ((description (gethash "description" property)))
    (when (and (equal "integer" (gethash "type" property)) (stringp description))
      (let* ((text (string-downcase description))
             (chars (%word-start "character" text))
             (lines (%word-start "line" text)))
        (cond ((and chars (or (null lines) (< chars lines))) "chars")
              (lines "lines"))))))

(defun %render-property (key property required-p)
  "KEY as RENDER-TOOL-SCHEMAS lists it: * when REQUIRED-P, then its choices
(a|b) or its type, an integer's unit, an array's item type ([str])."
  (let* ((name (if required-p (concatenate 'string key "*") key))
         (property (if (hash-table-p property) property (make-hash-table :test #'equal)))
         (choices (coerce (or (gethash "enum" property) '()) 'list))
         (type (gethash "type" property))
         (items (gethash "items" property))
         (item-type (and (hash-table-p items) (gethash "type" items))))
    (flet ((abbreviation (type)
             (or (cdr (assoc type +schema-type-abbreviations+ :test #'equal)) type)))
      (cond ((and choices (every #'stringp choices))
             (format nil "~A: ~{~A~^|~}" name choices))
            ((and (equal type "array") (stringp item-type))
             (format nil "~A: [~A]" name (abbreviation item-type)))
            ((stringp type)
             (format nil "~A: ~A~@[ ~A~]" name (abbreviation type) (%property-unit property)))
            (t name)))))

(defun render-tool-schemas (descriptors)
  "Render allowed tool DESCRIPTORS (tools/list hash-tables carrying
'name' and an optional 'inputSchema') as a compact block listing each
tool with its parameter keys — required ones marked with '*' — and each
key's JSON type, its choices, and the unit an offset or limit counts in.
Injected into the decision view so the model uses the right argument names
(different cl-mcp tools use different keys, e.g. lisp-edit-form's
file_path vs lisp-read-file's path), the right JSON types (true/false, not
\"false\"; 40, not \"40\") and the right unit (fs-read-file counts characters,
lisp-read-file lines) instead of guessing. Keys in +SCHEMA-NOISE-KEYS+ are
omitted so a weak model is not tempted to fill them. Returns NIL when
DESCRIPTORS is empty."
  (when descriptors
    (with-output-to-string (stream)
      (write-string
       "TOOLS (allowed actions — use these exact argument keys and JSON types; * = required, a|b = one of):"
       stream)
      (dolist (descriptor descriptors)
        (let* ((name (gethash "name" descriptor))
               (schema (gethash "inputSchema" descriptor))
               (properties
                 (and (hash-table-p schema) (gethash "properties" schema)))
               (required
                 (and (hash-table-p schema)
                      (coerce (gethash "required" schema) 'list)))
               (keys
                 (when (hash-table-p properties)
                   (let ((acc 'nil))
                     (maphash
                      (lambda (key value)
                        (declare (ignore value))
                        (unless (member key +schema-noise-keys+ :test #'equal)
                          (push key acc)))
                      properties)
                     (sort acc #'string<)))))
          (format stream "~%- ~A(~{~A~^, ~})" name
                  (mapcar
                   (lambda (key)
                     (%render-property key (gethash key properties)
                                       (member key required :test #'equal)))
                   keys)))))))

(defun %take (n list)
  (subseq list 0 (min n (length list))))

;; --- Section line builders ------------------------------------------------

(defun %goal-lines (goal)
  (when goal
    (let ((lines '()))
      (when (goal-text goal) (push (goal-text goal) lines))
      (dolist (criterion (acceptance-criteria goal))
        (push (format nil "- accept: ~A" criterion) lines))
      (dolist (non-goal (non-goals goal))
        (push (format nil "- non-goal: ~A" non-goal) lines))
      (nreverse lines))))

(defun %latest-successful-patch-seq (changes)
  "Seq of the most recent successful patch, or NIL."
  (when changes
    (loop for patch in (patches changes)
          when (patch-entry-ok-p patch)
            maximize (patch-entry-seq patch) into latest
          finally (return (and (plusp (or latest 0)) latest)))))

(alexandria:define-constant +pre-patch-note+
    " [predates the last patch — re-run tests]"
  :test #'equal
  :documentation "Annotation for verification info observed before the
most recent successful patch. Without it an LLM policy reads a
red-but-outdated run as \"still broken\" and loops re-checking the
source instead of re-running the tests (guided live run 3,
2026-06-13).")

(alexandria:define-constant +contract-pre-patch-note+
    " [predates the last patch — load-system, then re-check it with the replay]"
  :test #'equal
  :documentation "Annotation for a contract result observed before the most
recent successful patch. +PRE-PATCH-NOTE+'s \"re-run tests\" is wrong here:
run-tests never refreshes a contract, and the agent re-ran the tests until
the governor parked it on a correct fix (P15 guided-contracts 023, 2026-11-29).")

(defun %verification-lines (verification changes)
  (when verification
    (let ((lines '())
          (patch-seq (%latest-successful-patch-seq changes)))
      (let ((load (last-load verification))
            (run (last-test verification)))
        (when load
          (let ((after-patch (and patch-seq (> (load-result-seq load) patch-seq)))
                (untested (or (null run) (< (test-run-seq run) (load-result-seq load)))))
            ;; 2026-11-29 sweeps: most guided parks were load-system repeated
            ;; after a patch; say which code is loaded and what comes next.
            (push (format nil "load-system: ~A (seq ~A~:[~;, after the latest patch~])~@[ (~A)~]~@[~A~]"
                          (if (load-result-ok-p load) "OK" "FAILED")
                          (load-result-seq load)
                          after-patch
                          (load-result-summary load)
                          (when (and (load-result-ok-p load) after-patch untested)
                            " — the patched code is loaded; run the canonical run-tests command next (loading again changes nothing)"))
                  lines))))
      (let ((run (last-test verification)))
        (when run
          (push (format nil "run-tests: passed ~A, failed ~A (~A)~@[~A~]"
                        (or (test-run-passed run) "?")
                        (or (test-run-failed run) "?")
                        (if (test-run-clean-p run)
                            "clean image"
                            "runtime state only")
                        (when (and patch-seq
                                   (< (test-run-seq run) patch-seq))
                          +pre-patch-note+))
                lines)))
      ;; A discarded run-tests call (0 tests ran / test not found) is
      ;; not a verification result, but the model must SEE that its
      ;; call was discarded or it re-issues the same wrong invocation.
      (let ((invocation (last-invocation-error verification))
            (run (last-test verification)))
        (when (and invocation
                   (or (null run)
                       (> (invocation-error-seq invocation)
                          (test-run-seq run))))
          (push (format nil "run-tests DISCARDED (seq ~A): ~A — the ~
invocation was wrong, not the code; use the canonical run-tests command"
                        (invocation-error-seq invocation)
                        (invocation-error-text invocation))
                lines)))
      (push (format nil "clean-verified: ~A"
                    (if (clean-verified-p verification) "YES" "NO"))
            lines)
      (nreverse lines))))

(defun %active-failure-lines (verification changes)
  (when verification
    (let ((patch-seq (%latest-successful-patch-seq changes)))
      (mapcar (lambda (failure)
                (format nil "- ~A: ~A (seq ~A~@[, after patch seq ~A~])~@[~A~]"
                        (or (failure-record-test-name failure) "(unnamed)")
                        (or (failure-record-reason failure) "?")
                        (failure-record-seq failure)
                        (failure-record-patch-seq failure)
                        (when (and patch-seq
                                   (< (failure-record-seq failure)
                                      patch-seq))
                          +pre-patch-note+)))
              (active-failures verification)))))

(defconstant +suspect-limit+ 8
  "Suspects the view lists from the spectrum probe's report.")

(defun %suspect-lines (localization)
  "The spectrum probe's report (Phase 3a): the functions the failing tests ran,
those the passing tests ran least first, then the forms that mention a name a
failure says is missing. One line when the probe found nothing."
  (when localization
    (let ((report (ledger-spectrum localization))
          (error-text (ledger-probe-error localization)))
      (cond
        (error-text
         (list (format nil "(the spectrum probe found no suspects: ~A)" error-text)))
        (report
         (let ((suspects (%take +suspect-limit+ (gethash "suspects" report)))
               (failing (gethash "failing" report))
               (passing (gethash "passing" report)))
           (append
            (when suspects
              (cons (format nil "Functions the failing tests ran, those the ~D passing tests ran ~
least first. Read these forms first, by name:" passing)
                    (mapcar (lambda (suspect)
                              (format nil "- ~A:~A ~A — run by ~A/~A failing, ~A/~A passing"
                                      (gethash "file" suspect) (gethash "line" suspect)
                                      (gethash "head" suspect)
                                      (gethash "ef" suspect) failing
                                      (gethash "ep" suspect) passing))
                            suspects)))
            (loop for mention in (gethash "mentions" report)
                  append (mapcar (lambda (form)
                                   (format nil "- ~A is missing; ~A:~A mentions it: ~A"
                                           (gethash "name" mention) (gethash "file" form)
                                           (gethash "line" form) (gethash "head" form)))
                                 (gethash "forms" mention))))))))))

(defconstant +quiet-warning-threshold+ 30
  "Actions since the last edit or test run from which the Budget section warns.
The completed Phase 2 guided runs read 6 to 46 actions before their first edit,
most of them under 30; the runs that never edited read until the budget ended
(74 to 79 actions; 2026-11-30-budget-view-design.md §1).")

(defun %budget-lines (governor)
  "The Budget section (2026-11-30-budget-view-design.md §2): when GOVERNOR has an
action budget, the actions used and left, and, once the actions since the last
edit or test run reach +QUIET-WARNING-THRESHOLD+, a warning that more reading
will not fix the failure."
  (when (and governor (governor-max-actions governor))
    (let ((max-actions (governor-max-actions governor))
          (used (governor-action-count governor))
          (quiet (governor-quiet-run governor)))
      (cons (format nil "- Actions: ~D of ~D used; ~D left."
                    used max-actions (max 0 (- max-actions used)))
            (when (>= quiet +quiet-warning-threshold+)
              (list (format nil "- ~D actions since the last edit or test run. More reading ~
will not fix the failure: make the edit you believe fixes it (the Suspects and your ~
findings say where), or give up with a summary of what blocks you."
                            quiet)))))))

(defun %decision-lines (goal)
  (when goal
    (mapcar (lambda (decision)
              (format nil "- ~A~@[ — ~A~]"
                      (decision-text decision)
                      (decision-rationale decision)))
            (reverse (decisions goal)))))

(defun %finding-lines (exploration)
  (when exploration
    (mapcar (lambda (finding)
              (format nil "- ~A ~A → ~A (decision: ~A)"
                      (if (finding-promoted-p finding)
                          "[PROMOTED]"
                          "[NOT SHIPPED]")
                      (finding-hypothesis finding)
                      (finding-text finding)
                      (finding-decision finding)))
            (reverse (findings exploration)))))

(defun %bounded-excerpt (text limit)
  "TEXT truncated to LIMIT chars with a marker, or TEXT unchanged."
  (if (and (stringp text) (> (length text) limit))
      (concatenate 'string (subseq text 0 limit) " …[truncated]")
      text))

(defun %latest-form-patch-p (patch changes)
  "True when PATCH is the most recent SUCCESSFUL patch (with content)
for its (file . form-name) — i.e. it is the current source of that
form, worth echoing so the agent can see what it wrote."
  (and (patch-entry-ok-p patch)
       (patch-entry-content patch)
       (let ((file (patch-entry-file patch))
             (name (patch-entry-form-name patch))
             (seq (patch-entry-seq patch)))
         (notany (lambda (other)
                   (and (patch-entry-ok-p other)
                        (equal file (patch-entry-file other))
                        (equal name (patch-entry-form-name other))
                        (> (patch-entry-seq other) seq)))
                 (patches changes)))))

(defun %patch-lines (changes)
  (when changes
    (loop for patch in (%take +recent-limit+ (patches changes))
          append
          (cons (format nil "- seq ~A ~A ~@[~A ~]~@[~A ~]in ~A~@[ [FAILED]~]"
                        (patch-entry-seq patch)
                        (patch-entry-operation patch)
                        (patch-entry-form-type patch)
                        (patch-entry-form-name patch)
                        (or (patch-entry-file patch) "?")
                        (not (patch-entry-ok-p patch)))
                ;; Echo the CURRENT content of each edited form (latest
                ;; successful patch only — older oscillations stay as
                ;; metadata) so the agent sees the source it wrote, not
                ;; just that it patched (clh-histogram live run, N4).
                (when (%latest-form-patch-p patch changes)
                  (mapcar (lambda (line) (concatenate 'string "    " line))
                          (uiop:split-string
                           (%bounded-excerpt (patch-entry-content patch)
                                             +patch-content-limit+)
                           :separator '(#\Newline))))))))

(defun %probe-lines (exploration &key fresh-only)
  (when exploration
    (let ((selected (if fresh-only
                        (remove-if (lambda (probe)
                                     (probe-stale-p probe exploration))
                                   (probes exploration))
                        (probes exploration))))
      (mapcar (lambda (probe)
                (format nil "- ~@[~A ~]seq ~A ~A: ~A => ~A"
                        (when (probe-stale-p probe exploration) "[STALE]")
                        (probe-seq probe)
                        (probe-tool probe)
                        (or (probe-code probe) "?")
                        (or (probe-summary probe) "?")))
              (%take +recent-limit+ selected)))))

(defun %superseded-p (fact facts)
  "True when a newer fact in FACTS reads the same file as FACT."
  (let ((file (source-fact-file fact)))
    (and file
         (some (lambda (other)
                 (and (equal file (source-fact-file other))
                      (> (source-fact-seq other)
                         (source-fact-seq fact))))
               facts)
         t)))

(defun %source-fact-lines (changes)
  "Recent source facts WITH their content excerpts — the agent must
see what a read returned, not just that it happened (guided live run,
2026-06-13). Deduplication runs across ALL facts BEFORE the recent
window is taken: a thrashing policy re-reading one file must not evict
older distinct facts from the view (blind-guided re-read loop,
2026-07-12). Identical repeated reads render once."
  (when changes
    (let* ((all (source-facts changes))
           (facts (%take
                   +recent-limit+
                   (remove-duplicates
                    ;; A stale fact that a NEWER read of the same file
                    ;; supersedes adds nothing but a standing
                    ;; \"re-read\" instruction the agent obeys forever
                    ;; (guided live run 5) — drop it from the view.
                    (remove-if (lambda (fact)
                                 (and (source-fact-stale-p fact changes)
                                      (%superseded-p fact all)))
                               all)
                    :key (lambda (fact)
                           (list (source-fact-file fact)
                                 (source-fact-detail fact)
                                 (source-fact-content fact)))
                    :test #'equal
                    :from-end t))))
      (loop for fact in facts
            append
            (let ((stale-p (source-fact-stale-p fact changes)))
              (cons (format nil "- ~@[~A ~]~A~@[ (~A)~]"
                            (when stale-p "[STALE]")
                            (or (source-fact-file fact) "(search)")
                            (source-fact-detail fact))
                    (cond
                      ;; A stale excerpt actively misleads (the guided
                      ;; rerun kept re-patching against pre-patch
                      ;; source) — withhold it, keep the entry.
                      ((and stale-p (source-fact-content fact))
                       (list (concatenate
                              'string
                              "    (content withheld — file patched"
                              " since this read; re-read to refresh)")))
                      ((source-fact-content fact)
                       (mapcar (lambda (line)
                                 (concatenate 'string "    " line))
                               (uiop:split-string
                                (source-fact-content fact)
                                :separator '(#\Newline)))))))))))

(defun %resolved-lines (verification)
  (when verification
    (mapcar (lambda (failure)
              (format nil "- ~A (resolved seq ~A)"
                      (or (failure-record-test-name failure) "(unnamed)")
                      (failure-record-resolved-seq failure)))
            (%take +resolved-limit+ (resolved-failures verification)))))

(defun %replay-json (replay)
  (if (hash-table-p replay)
      (with-output-to-string (out) (yason:encode replay out))
      ""))

(defun %contract-lines (spec changes)
  "cl-spec contract state for the view (cl-spec oracle design §2.3): every
failing contract or property with the half that broke and its shrunk
counterexample — the concrete input a weak model can reason from — then the
verified ones, then the latest refusal. NIL (no section) when the mission
never ran a spec tool."
  (when spec
    (let ((patch-seq (%latest-successful-patch-seq changes)))
      (append
       (mapcar (lambda (result)
                 (format nil "- FAILED ~A (~A~@[, ~A~]) on~:[ (no counterexample kept)~;~:*~{ ~A~}~] ~
(seed ~A, seq ~A)~@[~A~]~@[ — replay: spec-check ~A~]"
                         (contract-result-name result)
                         (contract-result-kind result)
                         (contract-result-failure-reason result)
                         (mapcar (lambda (binding)
                                   (format nil "~A=~A" (car binding) (cdr binding)))
                                 (contract-result-counterexample result))
                         (contract-result-seed result)
                         (contract-result-seq result)
                         (when (and patch-seq (< (contract-result-seq result) patch-seq))
                           +contract-pre-patch-note+)
                         (let ((json (%replay-json (contract-result-replay result))))
                           (and (plusp (length json)) json))))
               (active-counterexamples spec))
       (let ((verified (remove-if-not #'contract-result-verified (contract-results spec))))
         (when verified
           (list (format nil "- verified: ~{~A~^, ~}"
                         (mapcar (lambda (result)
                                   (format nil "~A (seed ~A)" (contract-result-name result)
                                           (contract-result-seed result)))
                                 verified)))))
       (let ((refusal (last-spec-call-error spec)))
         (when refusal
           (list (format nil "- last spec call produced no verdict: ~A"
                         (%bounded-excerpt refusal 240)))))))))

;; --- Section selection per decision point ----------------------------------

(defun %normal-sections (world-model)
  (let ((goal (world-model-projection world-model :goal))
        (exploration (world-model-projection world-model :exploration))
        (changes (world-model-projection world-model :changes))
        (verification (world-model-projection world-model :verification))
        (spec (world-model-projection world-model :spec))
        (localization (world-model-projection world-model :localization))
        (governor (world-model-projection world-model :governor)))
    (list (cons "Goal" (%goal-lines goal))
          (cons "Budget" (%budget-lines governor))
          (cons "Verification" (%verification-lines verification changes))
          (cons "Active failures"
                (%active-failure-lines verification changes))
          (cons "Suspects" (%suspect-lines localization))
          (cons "Contracts" (%contract-lines spec changes))
          (cons "Decisions" (%decision-lines goal))
          (cons "Findings" (%finding-lines exploration))
          (cons "Recent patches" (%patch-lines changes))
          (cons "Runtime probes" (%probe-lines exploration))
          (cons "Source facts" (%source-fact-lines changes))
          (cons "Recently resolved failures (regression watch)"
                (%resolved-lines verification)))))

(defun %failure-sections (world-model)
  "Failure-analysis view (§8): failures first, linked to recent
patches; fresh probes only; explicit next-step guidance."
  (let ((goal (world-model-projection world-model :goal))
        (exploration (world-model-projection world-model :exploration))
        (changes (world-model-projection world-model :changes))
        (verification (world-model-projection world-model :verification))
        (spec (world-model-projection world-model :spec))
        (localization (world-model-projection world-model :localization))
        (governor (world-model-projection world-model :governor)))
    (list (cons "Goal" (%take 1 (%goal-lines goal)))
          (cons "Budget" (%budget-lines governor))
          (cons "Active failures"
                (%active-failure-lines verification changes))
          (cons "Suspects" (%suspect-lines localization))
          (cons "Contracts" (%contract-lines spec changes))
          (cons "Recent patches" (%patch-lines changes))
          (cons "Verification"
                (%verification-lines verification changes))
          (cons "Fresh runtime probes"
                (%probe-lines exploration :fresh-only t))
          (cons "Findings" (%finding-lines exploration))
          (cons "Next step"
                (list (concatenate 'string
                                   "Link the failure to the most recent"
                                   " patches, form one hypothesis, and"
                                   " probe it in the REPL before"
                                   " patching again."))))))

;; --- Budgeted assembly ------------------------------------------------------

(defun %try-add (current addition token-budget)
  "Return CURRENT with ADDITION appended (newline-separated) when the
result stays within TOKEN-BUDGET, else NIL."
  (let ((candidate (if (zerop (length current))
                       addition
                       (concatenate 'string current (string #\Newline)
                                    addition))))
    (when (<= (estimate-tokens candidate) token-budget)
      candidate)))

(defun %add-section (view title lines token-budget)
  "Append section TITLE/LINES to VIEW within TOKEN-BUDGET. Lines that
do not fit are dropped with an omission marker. Returns
(values new-view included-p)."
  (let ((with-title (%try-add view (format nil "## ~A" title)
                              token-budget)))
    (if (null with-title)
        (values view nil)
        (let ((current with-title)
              (included 0))
          (dolist (line lines)
            (let ((next (%try-add current line token-budget)))
              (if next
                  (progn (setf current next) (incf included))
                  (return))))
          (when (< included (length lines))
            (let ((next (%try-add current
                                  (format nil "(~D more omitted)"
                                          (- (length lines) included))
                                  token-budget)))
              (when next (setf current next))))
          (if (zerop included)
              (values view nil)
              (values current t))))))

(defun compile-context (world-model &key (decision-point :normal)
                                         (token-budget 8000)
                                         role dial)
  "Compile a bounded markdown context view from WORLD-MODEL (spec
§8.3): a pure function of the world model. DECISION-POINT is :normal
or :failure-analysis. ROLE and DIAL complete the spec'd signature;
their selection profiles arrive with the control policies (SP5/SP6)
and are currently unused. The result is guaranteed to estimate at
most TOKEN-BUDGET tokens."
  (declare (ignore role dial))
  (let ((sections (ecase decision-point
                    (:normal (%normal-sections world-model))
                    (:failure-analysis (%failure-sections world-model))))
        (view "")
        (omitted '()))
    (loop for (title . lines) in sections
          when lines
            do (multiple-value-bind (next included-p)
                   (%add-section view title lines token-budget)
                 (if included-p
                     (setf view next)
                     (push title omitted))))
    (when omitted
      (let ((next (%try-add view
                            (format nil "(omitted for budget: ~{~A~^, ~})"
                                    (nreverse omitted))
                            token-budget)))
        (when next (setf view next))))
    view))
