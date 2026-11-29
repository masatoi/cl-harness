;;;; next/src/mission-run.lisp
;;;;
;;;; A mission from its spec file to a branch and a report (Phase 3c over Phase
;;;; 4: docs/superpowers/specs/2026-11-30-mission-spec-and-report-design.md).

(defpackage #:cl-harness-next/src/mission-run
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-id
                #:mission-spec-goal
                #:mission-spec-project
                #:mission-spec-system
                #:mission-spec-test-system
                #:mission-spec-acceptance-tests
                #:mission-spec-contracts
                #:mission-spec-scope
                #:mission-spec-protected
                #:mission-spec-keep-api
                #:mission-spec-budget-actions
                #:mission-spec-budget-minutes
                #:mission-spec-budget-usd
                #:mission-spec-error)
  (:import-from #:cl-harness/src/agent/mission-report
                #:build-mission-report
                #:render-mission-report)
  (:import-from #:cl-harness/src/agent/mission
                #:mission
                #:mission-queue
                #:enqueue-mission
                #:mission-reason)
  (:import-from #:cl-harness/src/agent/mission-runner
                #:run-mission)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment
                #:perform-action)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:*default-stdio-command*)
  (:import-from #:cl-harness/src/agent/governor
                #:governor)
  (:import-from #:cl-harness/src/agent/model
                #:provider-model)
  (:import-from #:cl-harness/src/agent/usage
                #:find-model-price
                #:model-price-input
                #:model-price-output)
  (:import-from #:cl-harness/src/agent/model-profile
                #:find-model-profile
                #:model-profile-api
                #:make-profiled-provider)
  (:import-from #:cl-harness/src/agent/judge
                #:make-judge-fn)
  (:import-from #:cl-harness/src/agent/spec-oracle
                #:contract-acceptance
                #:capture-contract-baseline)
  (:import-from #:cl-harness/src/agent/api-oracle
                #:api-acceptance
                #:capture-api-baseline)
  (:import-from #:cl-harness-next/src/llm-policies
                #:guided-policy
                #:+guided-system-prompt+)
  (:export #:run-mission-spec
           #:prepare-mission-worktree
           #:commit-mission-worktree
           #:mission-acceptance-fn
           #:provider-from-environment
           #:check-mission-budget))

(in-package #:cl-harness-next/src/mission-run)

(defun %git (directory &rest arguments)
  "(values OUTPUT EXIT-CODE ERROR-OUTPUT) of git ARGUMENTS run in DIRECTORY."
  (multiple-value-bind (output error-output code)
      (uiop:run-program (list* "git" "-C" (uiop:native-namestring directory) arguments)
                        :output :string :error-output :string :ignore-error-status t)
    (values (string-right-trim '(#\Newline) output) code error-output)))

(defun %git-or-fail (directory &rest arguments)
  (multiple-value-bind (output code error-output) (apply #'%git directory arguments)
    (unless (zerop code)
      (error "git ~{~A~^ ~} failed in ~A: ~A" arguments (uiop:native-namestring directory)
             (string-trim '(#\Newline #\Space) error-output)))
    output))

(defun %first-line (text)
  (let ((text (string-trim '(#\Space #\Newline) text)))
    (subseq text 0 (or (position #\Newline text) (length text)))))

(defun %stamp ()
  (multiple-value-bind (second minute hour day month year) (decode-universal-time (get-universal-time))
    (format nil "~4,'0D~2,'0D~2,'0D-~2,'0D~2,'0D~2,'0D" year month day hour minute second)))

(defun prepare-mission-worktree (spec &key state-root (stamp (%stamp)))
  "(values WORKTREE MISSION-DIR BRANCH): a new git worktree of SPEC's project on
a new branch cl-harness/<id>-<stamp> from HEAD, under MISSION-DIR (STATE-ROOT's
<id>-<stamp>/). The project must be a git repository; its working tree is not
touched, and uncommitted changes there are not part of the mission."
  (let* ((project (uiop:ensure-directory-pathname (mission-spec-project spec)))
         (name (format nil "~A-~A" (mission-spec-id spec) stamp))
         (mission-dir (uiop:ensure-directory-pathname
                       (merge-pathnames name (uiop:ensure-directory-pathname
                                              (or state-root
                                                  (merge-pathnames
                                                   ".local/share/cl-harness/missions/"
                                                   (user-homedir-pathname)))))))
         (worktree (merge-pathnames "worktree/" mission-dir))
         (branch (format nil "cl-harness/~A" name)))
    (unless (equal "true" (%git project "rev-parse" "--is-inside-work-tree"))
      (error "~A is not a git repository: a mission works on a branch of it"
             (uiop:native-namestring project)))
    (ensure-directories-exist mission-dir)
    (%git-or-fail project "worktree" "add" "-b" branch (uiop:native-namestring worktree) "HEAD")
    (values worktree mission-dir branch)))

(defun commit-mission-worktree (worktree message)
  "Commit everything WORKTREE's mission changed, with MESSAGE; the commit's
hash, or NIL when nothing changed. Uses the repository's git identity, else
cl-harness's."
  (when (plusp (length (%git worktree "status" "--porcelain")))
    (%git-or-fail worktree "add" "-A")
    (let ((identity (if (plusp (length (%git worktree "config" "user.email")))
                        '()
                        '("-c" "user.name=cl-harness" "-c" "user.email=cl-harness@localhost"))))
      (apply #'%git-or-fail worktree (append identity (list "commit" "-q" "-m" message))))
    (%git-or-fail worktree "rev-parse" "--short" "HEAD")))

(defun mission-acceptance-fn (spec)
  "(values ACCEPTANCE-ORACLES-FN API-ORACLE): SPEC's acceptance beyond the test
system — its contracts, its public API — for the guided dial's gates, or NIL;
the API oracle, when SPEC keeps an API, for CAPTURE-API-BASELINE."
  (let* ((contracts (mission-spec-contracts spec))
         (contracts-fn
           (and contracts
                (contract-acceptance :spec-system (gethash "spec_system" contracts)
                                     :functions (gethash "functions" contracts)
                                     :properties (gethash "properties" contracts)
                                     :seed (or (gethash "seed" contracts) "42")
                                     :trials (or (gethash "trials" contracts) 100)))))
    (multiple-value-bind (api-fn api-oracle)
        (and (mission-spec-keep-api spec) (api-acceptance (mission-spec-keep-api spec)))
      (values (and (or contracts-fn api-fn)
                   (lambda (mode)
                     (append (and contracts-fn (funcall contracts-fn mode))
                             (and api-fn (funcall api-fn mode)))))
              api-oracle))))

(defun provider-from-environment (&key (getenv #'uiop:getenv))
  "The mission's provider, from the environment variables GETENV (a function of
a name returning its value or NIL) reads; an empty value counts as unset.
CL_HARNESS_LLM_MODEL names the model. A Claude model (its profile's api is
:anthropic) takes ANTHROPIC_API_KEY and, when set, ANTHROPIC_BASE_URL;
CL_HARNESS_LLM_BASE_URL and _API_KEY belong to the OpenAI-compatible endpoint,
so they are never sent to it. Any other model takes CL_HARNESS_LLM_BASE_URL and
_API_KEY. A missing variable is an error that names it."
  (labels ((value (name)
             (let ((value (funcall getenv name)))
               (and (stringp value) (plusp (length value)) value)))
           (need (name why)
             (or (value name) (error "~A is not set: ~A" name why))))
    (let ((model (need "CL_HARNESS_LLM_MODEL" "the mission needs a model")))
      (if (eq :anthropic (model-profile-api (find-model-profile model)))
          (make-profiled-provider
           :base-url (value "ANTHROPIC_BASE_URL")
           :api-key (need "ANTHROPIC_API_KEY" "a Claude model needs an Anthropic API key")
           :model model
           :purpose :action)
          (make-profiled-provider
           :base-url (need "CL_HARNESS_LLM_BASE_URL"
                           "the mission needs an OpenAI-compatible endpoint")
           :api-key (need "CL_HARNESS_LLM_API_KEY" "the mission needs the endpoint's API key")
           :model model
           :purpose :action)))))

(defun check-mission-budget (spec provider)
  "Signal MISSION-SPEC-ERROR when SPEC's cost budget does not fit PROVIDER's
model: a model with a known price needs budget.usd (what a mission may spend is
the user's call), and a budget on a model without a known price could not be
kept (2026-11-30-cost-budget-design.md §3)."
  (let* ((model (provider-model provider))
         (price (find-model-price model))
         (usd (mission-spec-budget-usd spec)))
    (cond ((and price (null usd))
           (error 'mission-spec-error
                  :message (format nil "budget.usd is required: ~A is a paid model ($~,2F in, ~
$~,2F out per million tokens)"
                                   model (model-price-input price) (model-price-output price))))
          ((and usd (null price))
           (error 'mission-spec-error
                  :message (format nil "budget.usd is set, but no price is known for ~A, so ~
the budget could not be kept"
                                   model))))))

(defun %cl-mcp-environment (spec root log)
  "A stdio cl-mcp rooted at ROOT (the worktree), with SPEC's scope and
protections, and cl-spec's tools when SPEC names contracts."
  (make-cl-mcp-environment
   :command (list* "env" (format nil "MCP_PROJECT_ROOT=~A" root) *default-stdio-command*)
   :condition :runtime-native :event-log log :request-timeout 600
   :tool-groups (and (mission-spec-contracts spec) '("cl-spec"))
   :project-root root
   :protected-paths (mission-spec-protected spec)
   :allowed-paths (mission-spec-scope spec)))

(defun %capture-baselines (spec environment acceptance api-oracle)
  "Before the mission: the contracts' definition digests and the public API,
taken in ENVIRONMENT with the system loaded. A failed capture stays a failure:
the final gate then fails on the missing baseline instead of passing."
  (when api-oracle
    (perform-action environment "load-system"
                    (alexandria:plist-hash-table
                     (list "system" (mission-spec-system spec)) :test #'equal))
    (capture-api-baseline api-oracle environment))
  (when (and acceptance (mission-spec-contracts spec))
    (let ((contract-oracle (first (funcall acceptance :incremental))))
      (when contract-oracle
        (capture-contract-baseline contract-oracle environment)))))

(defun run-mission-spec (spec &key state-root provider step-fn environment-factory
                                (stream *standard-output*))
  "Run the mission SPEC (a MISSION-SPEC) and return (values STATUS REPORT-PATH
BRANCH): STATUS is :done, :parked or :failed, REPORT-PATH the Markdown report,
BRANCH the mission branch its changes are committed on.

The mission works in a git worktree of SPEC's project, on a fresh branch from
HEAD; the project's own working tree is never written (I4). The guided dial
runs there with SPEC's scope and protected paths, its acceptance (the test
system green in a clean image, plus the contracts and the public API it names)
and its budget: actions, minutes and, for a paid model, USD (a paid model
without budget.usd is refused before anything starts; CHECK-MISSION-BUDGET).
Whatever the mission changed is committed on the branch, done or not — a
parked mission's attempt is part of its handoff. The event log, the report
(JSON and Markdown) and the worktree live in a directory under STATE-ROOT
(default ~/.local/share/cl-harness/missions/).

PROVIDER defaults to PROVIDER-FROM-ENVIRONMENT (CL_HARNESS_LLM_MODEL, and the
endpoint's URL and key, or ANTHROPIC_API_KEY for a Claude model). STEP-FN
(prompt → reply) and ENVIRONMENT-FACTORY ((root log) → environment) replace the
model and cl-mcp in tests."
  (let ((provider (and (null step-fn) (or provider (provider-from-environment)))))
    (when provider
      (check-mission-budget spec provider))
    (multiple-value-bind (worktree mission-dir branch)
        (prepare-mission-worktree spec :state-root state-root)
      (let* ((log-path (merge-pathnames "events.jsonl" mission-dir))
             (root (uiop:native-namestring worktree))
             (started (get-internal-real-time))
             (mission (make-instance 'mission
                                     :id (mission-spec-id spec)
                                     :goal (mission-spec-goal spec)
                                     :acceptance-criteria
                                     (cons (format nil "~A is green" (mission-spec-test-system spec))
                                           (mission-spec-acceptance-tests spec))
                                     :log-path log-path))
             (queue (make-instance 'mission-queue)))
        (multiple-value-bind (acceptance api-oracle) (mission-acceptance-fn spec)
          (let ((step-fn (or step-fn
                             (make-judge-fn provider :system-prompt +guided-system-prompt+))))
            (enqueue-mission queue mission)
            (format stream "~&;; mission ~A: worktree ~A, branch ~A~%" (mission-spec-id spec)
                    root branch)
            (multiple-value-bind (status reason)
                (run-mission
                 mission queue
                 :environment-factory
                 (lambda (m log)
                   (declare (ignore m))
                   (let ((environment (if environment-factory
                                          (funcall environment-factory root log)
                                          (%cl-mcp-environment spec root log))))
                     (%capture-baselines spec environment acceptance api-oracle)
                     environment))
                 :policy-factory
                 (lambda (m)
                   (declare (ignore m))
                   (make-instance 'guided-policy
                                  :system (mission-spec-system spec)
                                  :test-system (mission-spec-test-system spec)
                                  :step-fn step-fn
                                  :acceptance-oracles-fn acceptance
                                  :clear-fasls t))
                 :governor-factory
                 (lambda (m)
                   (declare (ignore m))
                   (make-instance 'governor
                                  :max-actions (mission-spec-budget-actions spec)
                                  :max-seconds (round (* 60 (mission-spec-budget-minutes spec)))
                                  :max-usd (mission-spec-budget-usd spec)
                                  :max-consecutive-failed-patches 4
                                  :max-consecutive-identical-actions 5))
                 :max-steps 400)
              (let* ((seconds (round (- (get-internal-real-time) started)
                                     internal-time-units-per-second))
                     (commit (commit-mission-worktree
                              worktree (format nil "cl-harness: ~A [~(~A~)]~%~%~A~%~%~A"
                                               (mission-spec-id spec) status
                                               (%first-line (mission-spec-goal spec))
                                               (or reason ""))))
                     (report (build-mission-report log-path :spec spec :status status
                                                            :reason (or reason
                                                                        (mission-reason mission))
                                                            :seconds seconds))
                     (markdown (render-mission-report report))
                     (report-path (merge-pathnames "report.md" mission-dir)))
                (setf (gethash "branch" (gethash "mission" report)) branch
                      (gethash "commit" (gethash "mission" report)) commit)
                (with-open-file (out (merge-pathnames "report.json" mission-dir)
                                     :direction :output :if-exists :supersede)
                  (yason:encode report out))
                (with-open-file (out report-path :direction :output :if-exists :supersede)
                  (write-string markdown out)
                  (format out "~%- branch: ~A~@[ (commit ~A)~]~%" branch commit))
                (format stream "~&~A~%- branch: ~A~@[ (commit ~A)~]~%- report: ~A~%"
                        markdown branch commit (uiop:native-namestring report-path))
                (values status report-path branch)))))))))
