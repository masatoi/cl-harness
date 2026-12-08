;;;; next/src/mission-run.lisp
;;;;
;;;; A mission from its spec file to a branch and a report (Phase 3c over Phase
;;;; 4: docs/superpowers/specs/2026-11-30-mission-spec-and-report-design.md).

(defpackage #:cl-harness-next/src/mission-run
  (:use #:cl)
  (:import-from #:bordeaux-threads
                #:make-recursive-lock
                #:with-recursive-lock-held)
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
                #:mission-spec-error
                #:mission-spec-kind
                #:mission-spec-source-file
                #:mission-spec-test-file
                #:mission-spec-test-package
                #:mission-spec-isolation
                #:copy-mission-spec)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:mission-plan-id
                #:mission-plan-goal
                #:mission-plan-project
                #:mission-plan-steps)
  (:import-from #:cl-harness/src/agent/authoring-policy
                #:authoring-policy
                #:+test-author-system-prompt+)
  (:import-from #:cl-harness/src/agent/review-oracle
                #:review-oracle)
  (:import-from #:cl-harness/src/agent/mission-report
                #:build-mission-report
                #:render-mission-report
                #:isolation-summary)
  (:import-from #:cl-harness/src/agent/mission
                #:mission
                #:mission-queue
                #:enqueue-mission
                #:mission-reason)
  (:import-from #:cl-harness/src/agent/mission-runner
                #:run-mission)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment
                #:perform-action
                #:environment-close)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log
                #:emit-event)
  (:import-from #:cl-harness/src/agent/oracle
                #:evaluate
                #:make-verdict
                #:verdict-pass-p
                #:verdict-reason)
  (:import-from #:cl-harness/src/agent/verification-oracle
                #:verification-oracle
                #:acceptance-tests-oracle)
  (:import-from #:cl-harness/src/agent/all-of-oracle
                #:with-acceptance)
  (:import-from #:cl-harness/src/agent/sandbox
                #:stricter-isolation
                #:sandbox-from-environment
                #:check-sandbox
                #:sandbox-record
                #:sandbox-container-name
                #:sandbox-stdio-command
                #:sandbox-remove)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:*default-stdio-command*)
  (:import-from #:cl-harness/src/agent/governor
                #:governor)
  (:import-from #:cl-harness/src/agent/model
                #:provider-model)
  (:import-from #:cl-harness/src/agent/anthropic
                #:anthropic-provider)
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
           #:check-mission-budget
           #:resolve-mission-isolation
           #:run-mission-plan))

(in-package #:cl-harness-next/src/mission-run)

(defvar *git-lock* (make-recursive-lock "mission git")
  "Held while a mission's worktree is made or committed: missions a batch runs at
once share their project's repository (2026-11-30-batch-design.md §1.2).")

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

(defun %prepare-worktree (project name state-root)
  "(values WORKTREE DIRECTORY BRANCH GIT-DIR): a new git worktree of PROJECT (a
directory namestring) on a new branch cl-harness/NAME from HEAD, under DIRECTORY
(STATE-ROOT's NAME/, by default under ~/.local/share/cl-harness/missions/).
GIT-DIR is the worktree's own git directory, read before the mission's code can
touch the worktree: the harness's later git runs on it and not on the worktree's
.git file, which that code can rewrite (2026-11-30-sandbox-design.md §2.5)."
  (let* ((project (uiop:ensure-directory-pathname project))
         (directory (uiop:ensure-directory-pathname
                     (merge-pathnames name (uiop:ensure-directory-pathname
                                            (or state-root
                                                (merge-pathnames
                                                 ".local/share/cl-harness/missions/"
                                                 (user-homedir-pathname)))))))
         (worktree (merge-pathnames "worktree/" directory))
         (branch (format nil "cl-harness/~A" name)))
    (with-recursive-lock-held (*git-lock*)
      (unless (equal "true" (%git project "rev-parse" "--is-inside-work-tree"))
        (error "~A is not a git repository: a mission works on a branch of it"
               (uiop:native-namestring project)))
      (ensure-directories-exist directory)
      (%git-or-fail project "worktree" "add" "-b" branch (uiop:native-namestring worktree) "HEAD")
      (values worktree directory branch
              (%git-or-fail worktree "rev-parse" "--absolute-git-dir")))))

(defun prepare-mission-worktree (spec &key state-root (stamp (%stamp)))
  "(values WORKTREE MISSION-DIR BRANCH GIT-DIR): a new git worktree of SPEC's
project on a new branch cl-harness/<id>-<stamp> from HEAD, under MISSION-DIR
(STATE-ROOT's <id>-<stamp>/), and its git directory (for COMMIT-MISSION-WORKTREE's
:GIT-DIR). The project must be a git repository; its working tree is not
touched, and uncommitted changes there are not part of the mission."
  (%prepare-worktree (mission-spec-project spec)
                     (format nil "~A-~A" (mission-spec-id spec) stamp)
                     state-root))

(alexandria:define-constant +worktree-git-options+
    '("-c" "core.hooksPath=/dev/null" "-c" "core.fsmonitor=false"
      "-c" "diff.ignoreSubmodules=all" "-c" "submodule.recurse=false")
  :test #'equal
  :documentation
  "Options of every git the harness runs on a mission's worktree once the
mission's code could have written there; that code must get no command run on
the host (PR #14 review, finding 1). No hook runs, under a relative
core.hooksPath (husky's .githooks) too; no fsmonitor command runs; and no git
runs inside a repository nested in the worktree, whose config that code could
have written (a gitlink's status runs git status in it), nor recurses into one.
git passes -c on to the gits it starts.")

(defun %worktree-git-arguments (worktree git-dir arguments)
  "ARGUMENTS of a git on WORKTREE preceded by +WORKTREE-GIT-OPTIONS+ and, given
GIT-DIR, the options that use it in place of WORKTREE's .git file."
  (append +worktree-git-options+
          (and git-dir
               (list (format nil "--git-dir=~A" git-dir)
                     (format nil "--work-tree=~A" (uiop:native-namestring worktree))))
          arguments))

(defun commit-mission-worktree (worktree message &key git-dir)
  "Commit everything WORKTREE's mission changed, with MESSAGE; the commit's
hash, or NIL when nothing changed. Uses the repository's git identity, else
cl-harness's. GIT-DIR, the worktree's git directory as PREPARE-MISSION-WORKTREE
read it, is used in place of the worktree's .git file, which the mission's code
could have pointed at a config of its own. Every git runs with
+WORKTREE-GIT-OPTIONS+: no hook, fsmonitor or nested repository's config runs
that code on the host (2026-11-30-sandbox-design.md §2.5)."
  (flet ((git (function &rest arguments)
           (apply function worktree (%worktree-git-arguments worktree git-dir arguments))))
    (with-recursive-lock-held (*git-lock*)
      (when (plusp (length (git #'%git "status" "--porcelain")))
        (git #'%git-or-fail "add" "-A")
        (let ((identity (if (plusp (length (git #'%git "config" "user.email")))
                            '()
                            '("-c" "user.name=cl-harness" "-c" "user.email=cl-harness@localhost"))))
          (apply #'git #'%git-or-fail
                 (append identity (list "commit" "-q" "--no-verify" "-m" message))))
        (git #'%git-or-fail "rev-parse" "--short" "HEAD")))))

(defun %worktree-git (worktree git-dir &rest arguments)
  "git ARGUMENTS in WORKTREE on its git directory GIT-DIR (not its .git file), with
+WORKTREE-GIT-OPTIONS+, or an error; the output."
  (with-recursive-lock-held (*git-lock*)
    (apply #'%git-or-fail worktree (%worktree-git-arguments worktree git-dir arguments))))

(defun mission-acceptance-fn (spec)
  "(values ACCEPTANCE-ORACLES-FN API-ORACLE): SPEC's acceptance beyond the test
system — its acceptance tests by name and its public API in the clean gate, its
contracts in every gate — for the guided dial's gates, or NIL; the API oracle,
when SPEC keeps an API, for CAPTURE-API-BASELINE."
  (let* ((tests (mission-spec-acceptance-tests spec))
         (tests-oracle (and tests
                            (make-instance 'acceptance-tests-oracle
                                           :test-system (mission-spec-test-system spec)
                                           :tests tests)))
         (contracts (mission-spec-contracts spec))
         (contracts-fn
           (and contracts
                (contract-acceptance :spec-system (gethash "spec_system" contracts)
                                     :functions (gethash "functions" contracts)
                                     :properties (gethash "properties" contracts)
                                     :seed (or (gethash "seed" contracts) "42")
                                     :trials (or (gethash "trials" contracts) 100)))))
    (multiple-value-bind (api-fn api-oracle)
        (and (mission-spec-keep-api spec) (api-acceptance (mission-spec-keep-api spec)))
      (values (and (or tests-oracle contracts-fn api-fn)
                   (lambda (mode)
                     (append (and tests-oracle (eq mode :clean) (list tests-oracle))
                             (and contracts-fn (funcall contracts-fn mode))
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
kept (2026-11-30-cost-budget-design.md §3). A Claude model whose price is not
known is refused whatever the budget: its spend could not be capped (PR #14
review, finding 5). That holds through any provider: no Claude model has open
weights, so an endpoint that serves one (a proxy on the OpenAI-compatible API,
say) bills for it (PR #14 re-review). A Claude model is one whose profile's api
is :anthropic (PROVIDER-FROM-ENVIRONMENT's test), or any model on the Messages
API."
  (let* ((model (provider-model provider))
         (price (find-model-price model))
         (usd (mission-spec-budget-usd spec)))
    (cond ((and price (null usd))
           (error 'mission-spec-error
                  :message (format nil "budget.usd is required: ~A is a paid model ($~,2F in, ~
$~,2F out per million tokens)"
                                   model (model-price-input price) (model-price-output price))))
          ((and (null price)
                (or (typep provider 'anthropic-provider)
                    (eq :anthropic (model-profile-api (find-model-profile model)))))
           (error 'mission-spec-error
                  :message (format nil "no price is known for ~A, a Claude model, which is billed ~
wherever it is served, so its spend could not be capped: pick a model whose price is known, or ~
add its price to *model-prices*"
                                   model)))
          ((and usd (null price))
           (error 'mission-spec-error
                  :message (format nil "budget.usd is set, but no price is known for ~A, so ~
the budget could not be kept"
                                   model))))))

(defun %mission-protected-paths (spec)
  "(values PROTECTED EXEMPT): SPEC's protected directories, and the files under
them it may still write: for a :tdd mission its test file, which the authoring
phase writes (guided's own veto keeps the fix phase off test files;
2026-11-30-mission-plan-design.md §1). The patch guard still refuses every
other file under the test file's directory, an earlier plan step's acceptance
tests among them (PR #14 review, finding 3). In a sandbox the read-only mounts
cover only the files there when the container starts (%READ-ONLY-PATHS): a file
code run in the container creates there later is not protected."
  (values (mission-spec-protected spec)
          (and (eq :tdd (mission-spec-kind spec))
               (list (mission-spec-test-file spec)))))

(defun %path-names (path)
  "PATH (relative, / separators) as its names, without empty and . ones."
  (remove-if (lambda (name) (member name '("" ".") :test #'string=))
             (uiop:split-string path :separator "/")))

(defun %read-only-paths (root protected exempt)
  "The paths, relative to ROOT (a directory), to mount read-only for the
protected directories PROTECTED but the files EXEMPT: a directory that holds
none of EXEMPT is mounted whole; one that holds one is not, so that the file can
be written (it need not exist yet), but each entry under it is, down to the
exempt file. Those are the entries there now: a file created later in such a
directory is under no mount, so only the patch guard keeps it out, and only
from patch tools (PR #14 re-review)."
  (let ((root (uiop:ensure-directory-pathname
               (if (stringp root) (uiop:parse-native-namestring root) root)))
        (exempt (mapcar #'%path-names exempt)))
    (labels ((joined (names) (format nil "~{~A~^/~}" names))
             (exempt-p (names) (member names exempt :test #'equal))
             (holds-p (names)
               (some (lambda (file)
                       (and (> (length file) (length names)) (every #'string= names file)))
                     exempt))
             (entry-name (entry)
               (if (uiop:directory-pathname-p entry)
                   (car (last (pathname-directory entry)))
                   (file-namestring entry)))
             (expand (names)
               (let ((directory (uiop:ensure-directory-pathname
                                 (uiop:merge-pathnames* (uiop:parse-unix-namestring (joined names))
                                                        root))))
                 (loop for entry in (append (uiop:subdirectories directory)
                                            (uiop:directory-files directory))
                       for entry-names = (append names (list (entry-name entry)))
                       unless (exempt-p entry-names)
                         if (and (uiop:directory-pathname-p entry) (holds-p entry-names))
                           append (expand entry-names)
                         else collect (joined entry-names)))))
      (loop for path in protected
            for names = (%path-names path)
            unless (exempt-p names)
              if (holds-p names) append (expand names)
              else collect path))))

(defun %isolation-level (name where)
  "The isolation level NAME (\"required\", \"preferred\" or \"none\") spells; WHERE
names its source for the error when it spells none of them."
  (cond ((equal name "required") :required)
        ((equal name "preferred") :preferred)
        ((equal name "none") :none)
        (t (error "~A must be required, preferred or none, not ~S" where name))))

(defun %isolation-hash (&rest plist)
  (alexandria:plist-hash-table (list* "kind" "isolation" plist) :test #'equal))

(defun resolve-mission-isolation (spec &key sandbox (check #'check-sandbox)
                                            (getenv #'uiop/os:getenv))
  "(values SANDBOX RECORD): where SPEC's cl-mcp runs (2026-11-30-sandbox-design.md
§2.3). The level is the stricter of SPEC's isolation and CL_HARNESS_ISOLATION (read
with GETENV; the operator can make it stricter, never weaker). Below :none,
CHECK (CHECK-SANDBOX's contract) looks for docker and SANDBOX's image (SANDBOX
defaults to SANDBOX-FROM-ENVIRONMENT). SANDBOX is NIL when cl-mcp runs on the
host: for :none, and for :preferred when the image is not there. A :required
level that cannot have its sandbox signals MISSION-SPEC-ERROR, before anything is
made. RECORD is the {kind: isolation, requested, mode, ...} table the mission's
log and report state (SANDBOX-RECORD's fields in docker mode, the reason when a
preferred sandbox was not there)."
  (let* ((operator (let ((value (funcall getenv "CL_HARNESS_ISOLATION")))
                     (and value (plusp (length value))
                          (%isolation-level value "CL_HARNESS_ISOLATION"))))
         (level (stricter-isolation (mission-spec-isolation spec) operator))
         (requested (string-downcase (symbol-name level))))
    (if (eq level :none)
        (values nil (%isolation-hash "requested" requested "mode" "none"))
        (let ((sandbox (or sandbox (sandbox-from-environment :getenv getenv))))
          (multiple-value-bind (info reason) (funcall check sandbox)
            (cond (info
                   (let ((record (sandbox-record sandbox info)))
                     (setf (gethash "kind" record) "isolation"
                           (gethash "requested" record) requested
                           (gethash "mode" record) "docker")
                     (values sandbox record)))
                  ((eq level :required)
                   (error 'mission-spec-error
                          :message (format nil "isolation is required, but ~A (tools/sandbox/build.sh ~
builds the image)" reason)))
                  (t
                   (values nil (%isolation-hash "requested" requested "mode" "none"
                                                "reason" reason)))))))))

(defun %mission-stdio-command (spec root sandbox name)
  "(values ARGV READ-ONLY): the argv of SPEC's stdio cl-mcp rooted at ROOT (a
native directory namestring). Without SANDBOX it runs on the host. With one it
runs in SANDBOX's container NAME, with the worktree's .git and SPEC's protected
paths (%MISSION-PROTECTED-PATHS) read-only, but for the files the mission may
write (%READ-ONLY-PATHS): READ-ONLY lists those of them that exist, so are
mounted so."
  (let ((root-variable (format nil "MCP_PROJECT_ROOT=~A" root)))
    (if sandbox
        (multiple-value-bind (argv mounted)
            (sandbox-stdio-command sandbox root
                                   :name name
                                   :read-only (cons ".git"
                                                    (multiple-value-call #'%read-only-paths
                                                      root (%mission-protected-paths spec)))
                                   :labels (list (format nil "cl-harness.mission=~A"
                                                         (mission-spec-id spec))))
          (values (list* "env" root-variable argv) mounted))
        (values (list* "env" root-variable *default-stdio-command*) nil))))

(defun %mission-policy (spec step-fn provider acceptance)
  "The dial of SPEC's mission: guided on STEP-FN, with ACCEPTANCE in its gates,
for a :fix mission; for a :tdd mission, the authoring dial, its test author and
reviewer on PROVIDER, with that guided as its fix phase
(2026-11-30-mission-plan-design.md §1)."
  (let ((guided (make-instance 'guided-policy
                               :system (mission-spec-system spec)
                               :test-system (mission-spec-test-system spec)
                               :step-fn step-fn
                               :acceptance-oracles-fn acceptance
                               :clear-fasls t)))
    (ecase (mission-spec-kind spec)
      (:fix guided)
      (:tdd
       (unless provider
         (error "a tdd mission needs a provider: its test author and reviewer are model calls"))
       (make-instance 'authoring-policy
                      :mode :tdd
                      :goal (mission-spec-goal spec)
                      :system (mission-spec-system spec)
                      :test-system (mission-spec-test-system spec)
                      :source-file (mission-spec-source-file spec)
                      :test-file (mission-spec-test-file spec)
                      :test-package (mission-spec-test-package spec)
                      :author-fn (make-judge-fn provider
                                                :system-prompt +test-author-system-prompt+)
                      :reviewer (make-instance
                                 'review-oracle
                                 :judge-fn (make-judge-fn provider)
                                 :profile (list :id :tests-review :strictness :strict
                                                :instructions "Approve only rove tests that ~
genuinely assert the goal."))
                      :fix-policy guided
                      :clear-fasls t
                      :k 3)))))

(defun %cl-mcp-environment (spec root log &key sandbox record)
  "A stdio cl-mcp rooted at ROOT (the worktree), with SPEC's scope and
protections (%MISSION-PROTECTED-PATHS), and cl-spec's tools when SPEC names
contracts: in SANDBOX's container when given (closing the environment removes
it), else on the host. RECORD, the mission's isolation (RESOLVE-MISSION-ISOLATION),
goes to LOG first, with what is mounted read-only."
  (let ((name (and sandbox (sandbox-container-name (mission-spec-id spec)))))
    (multiple-value-bind (command read-only) (%mission-stdio-command spec root sandbox name)
      (when record
        (let ((record (alexandria:copy-hash-table record)))
          (when sandbox
            (setf (gethash "read_only" record) read-only))
          (emit-event log :note record)))
      (make-cl-mcp-environment
       :command command
       :condition :runtime-native :event-log log :request-timeout 600
       ;; clhs: since cl-mcp #497 (128b84c) clhs-lookup is an opt-in group; an
       ;; older cl-mcp has it always and ignores a group it does not know
       :tool-groups (cons "clhs" (and (mission-spec-contracts spec) (list "cl-spec")))
       :project-root root
       :protected-paths (%mission-protected-paths spec)
       :exempt-paths (nth-value 1 (%mission-protected-paths spec))
       :allowed-paths (mission-spec-scope spec)
       :cleanup (and sandbox (lambda () (sandbox-remove sandbox name)))))))

(define-condition mission-not-started (error)
  ((reason :initarg :reason :reader mission-not-started-reason))
  (:report (lambda (condition stream)
             (write-string (mission-not-started-reason condition) stream)))
  (:documentation "Signalled before a mission's agent runs when its final gate
could never pass, whatever the agent did: a baseline it compares against could
not be taken."))

(defun %capture-baselines (spec environment acceptance api-oracle)
  "Before the mission: the contracts' definition digests and the public API,
taken in ENVIRONMENT with the system loaded. The final gate fails on a contract
or package without a baseline (fail-closed, 2026-11-29-cl-spec-oracle-design.md
§2.1), so a capture that fails, or misses a name SPEC gives, signals
MISSION-NOT-STARTED instead of starting a mission that could never finish
(PR #14 re-review)."
  (when api-oracle
    (perform-action environment "load-system"
                    (alexandria:plist-hash-table
                     (list "system" (mission-spec-system spec)) :test #'equal))
    (let ((failure (nth-value 1 (capture-api-baseline api-oracle environment))))
      (when failure
        (error 'mission-not-started
               :reason (format nil "the public API's baseline could not be taken: ~A"
                               failure)))))
  (when (and acceptance (mission-spec-contracts spec))
    (let ((contract-oracle (first (funcall acceptance :incremental))))
      (when contract-oracle
        (let ((failure (nth-value 1 (capture-contract-baseline contract-oracle environment))))
          (when failure
            (error 'mission-not-started
                   :reason (format nil "the contracts' baseline could not be taken: ~A"
                                   failure))))))))

(defun %check-environment (spec root sandbox)
  "A fresh cl-mcp for SPEC's independent check: SANDBOX's image in a new container
that sees the worktree ROOT read-only, with the tool groups the mission had (its
contracts need cl-spec's). It logs nothing itself: its verdict goes to the
mission's log."
  (let ((name (sandbox-container-name (format nil "~A-check" (mission-spec-id spec)))))
    (make-cl-mcp-environment
     :command (list* "env" (format nil "MCP_PROJECT_ROOT=~A" root)
                     (sandbox-stdio-command sandbox root
                                            :name name :writable nil
                                            :labels (list (format nil "cl-harness.mission=~A"
                                                                  (mission-spec-id spec))
                                                          "cl-harness.check=1")))
     :condition :runtime-native :request-timeout 600 :project-root root
     :tool-groups (cons "clhs" (and (mission-spec-contracts spec) (list "cl-spec")))
     :cleanup (lambda () (sandbox-remove sandbox name)))))

(defun %independent-check (spec root log-path sandbox environment-factory &optional acceptance)
  "After a done mission whose cl-mcp ran in SANDBOX, load SPEC's system and run
its test system again, in a fresh container that sees the worktree ROOT
read-only (2026-11-30-sandbox-design.md §2.7); then ACCEPTANCE's final oracles
(the contracts, the public API), against the baselines taken before the mission.
That container is out of reach of anything the mission's code left running in
its own. The verdict goes to the mission's log at LOG-PATH as the
independent-check oracle's result, and is returned. Without a sandbox, return
NIL and log nothing. ENVIRONMENT-FACTORY, when given (tests), makes the check's
environment the way it makes the mission's."
  (when sandbox
    (let ((environment nil))
      (unwind-protect
           (let* ((verdict
                    (handler-case
                        (progn
                          (setf environment (if environment-factory
                                                (funcall environment-factory root nil)
                                                (%check-environment spec root sandbox)))
                          (evaluate (with-acceptance
                                        (make-instance 'verification-oracle
                                                       :system (mission-spec-system spec)
                                                       :test-system (mission-spec-test-system spec)
                                                       :mode :incremental)
                                      acceptance :clean)
                                    environment))
                      (error (condition)
                        (make-verdict :oracle :independent-check :pass-p nil
                                      :reason (format nil "its cl-mcp did not start: ~A"
                                                      condition)))))
                  (pass (and (verdict-pass-p verdict) t))
                  (reason (if pass
                              (format nil "~A in a fresh container, the worktree read-only"
                                      (verdict-reason verdict))
                              (verdict-reason verdict))))
             (emit-event (open-event-log log-path) :oracle-result
                         (alexandria:plist-hash-table
                          (list "oracle" "independent-check" "pass" pass "reason" reason)
                          :test #'equal))
             (make-verdict :oracle :independent-check :pass-p pass :reason reason))
        (when environment
          (environment-close environment))))))

(defun %run-in-worktree (spec worktree mission-dir &key provider step-fn environment-factory
                                                        isolation)
  "Run SPEC's mission in WORKTREE, an existing git worktree, with its event log in
MISSION-DIR, and return (values STATUS REASON REPORT NOT-STARTED): REPORT is the
evidence report's table; NOT-STARTED is true when the mission stopped, :failed,
before its agent ran, for a reason no other model could change (a baseline its
final gate needs could not be taken: MISSION-NOT-STARTED). STEP-FN defaults to
guided's on PROVIDER. ISOLATION is (SANDBOX . RECORD) from
RESOLVE-MISSION-ISOLATION, or NIL: the sandbox cl-mcp runs in (NIL: on the host)
and the record the log states before it starts. The environment is closed when
the mission ends, its sandbox's container with it. A done mission in a sandbox is
checked once more in a fresh container that sees the worktree read-only
(%INDEPENDENT-CHECK); when that is red, the mission is :failed, not done."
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
         (queue (make-instance 'mission-queue))
         (step-fn (or step-fn (make-judge-fn provider :system-prompt +guided-system-prompt+)))
         (opened nil))
    (multiple-value-bind (acceptance api-oracle) (mission-acceptance-fn spec)
      (enqueue-mission queue mission)
      (multiple-value-bind (status reason not-started)
          (unwind-protect
               (handler-case
                   (run-mission
                    mission queue
                    :environment-factory
                    (lambda (m log)
                      (declare (ignore m))
                      (let ((environment
                              (if environment-factory
                                  (progn (when (cdr isolation)
                                           (emit-event log :note (cdr isolation)))
                                         (funcall environment-factory root log))
                                  (%cl-mcp-environment spec root log :sandbox (car isolation)
                                                                     :record (cdr isolation)))))
                        (setf opened environment)
                        (%capture-baselines spec environment acceptance api-oracle)
                        environment))
                    :policy-factory
                    (lambda (m)
                      (declare (ignore m))
                      (%mission-policy spec step-fn provider acceptance))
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
                 (mission-not-started (condition)
                   (values :failed (format nil "the mission did not start: ~A" condition) t)))
            (when opened
              (environment-close opened)))
        (when (eq status :done)
          (let ((verdict (%independent-check spec root log-path (car isolation)
                                             environment-factory acceptance)))
            (when (and verdict (not (verdict-pass-p verdict)))
              (setf status :failed
                    reason (format nil "independent check failed: ~A"
                                   (verdict-reason verdict))))))
        (let ((reason (or reason (mission-reason mission)))
              (seconds (round (- (get-internal-real-time) started)
                              internal-time-units-per-second)))
          (values status reason
                  (build-mission-report log-path :spec spec :status status :reason reason
                                                 :seconds seconds)
                  not-started))))))

(defun %write-report (report mission-dir branch commit)
  "Write REPORT, with BRANCH and COMMIT, as report.json and report.md in
MISSION-DIR; (values MARKDOWN REPORT-PATH)."
  (setf (gethash "branch" (gethash "mission" report)) branch
        (gethash "commit" (gethash "mission" report)) commit)
  (with-open-file (out (merge-pathnames "report.json" mission-dir)
                       :direction :output :if-exists :supersede)
    (yason:encode report out))
  (let ((markdown (render-mission-report report))
        (report-path (merge-pathnames "report.md" mission-dir)))
    (with-open-file (out report-path :direction :output :if-exists :supersede)
      (write-string markdown out)
      (format out "~%- branch: ~A~@[ (commit ~A)~]~%" branch commit))
    (values markdown report-path)))

(defun %clip-line (text limit)
  "TEXT on one line, cut to LIMIT characters."
  (let ((line (substitute #\Space #\Newline (or text ""))))
    (if (> (length line) limit)
        (concatenate 'string (subseq line 0 limit) "...")
        line)))

(defun %handoff-note (report model branch)
  "What the next attempt is told of an attempt that did not finish, from that
attempt's evidence REPORT: who tried (MODEL) and why it stopped, that its
changes are on BRANCH and not carried over, and its handoff — the suspects,
what it tried, the remaining failures and its findings, at most five of each
(2026-11-30-escalation-design.md §2)."
  (let ((mission (gethash "mission" report))
        (handoff (or (gethash "handoff" report) (make-hash-table :test #'equal))))
    (with-output-to-string (out)
      (format out "~%~%A previous attempt (model ~A) did not finish: ~A~@[ (~A)~].~%~
You start from the original code; ~:[it changed nothing~;its changes are on branch ~:*~A~].~%"
              model (or (gethash "stopped_by" handoff) "other")
              (and (gethash "reason" mission) (%clip-line (gethash "reason" mission) 200))
              branch)
      (flet ((items (label entries render)
               (when entries
                 (format out "- ~A: ~{~A~^; ~}~%" label
                         (mapcar (lambda (entry) (%clip-line (funcall render entry) 200))
                                 (subseq entries 0 (min 5 (length entries))))))))
        (items "Suspects" (gethash "suspects" handoff) #'identity)
        (items "What it tried" (gethash "attempts" handoff)
               (lambda (attempt)
                 (format nil "~A (~A) ~A — ~:[failed~@[: ~A~]~;ok~]"
                         (gethash "file" attempt) (gethash "form" attempt)
                         (gethash "operation" attempt) (gethash "ok" attempt)
                         (gethash "error" attempt))))
        (items "Remaining failures" (gethash "remaining_failures" handoff)
               (lambda (failure)
                 (format nil "~A: ~A" (gethash "test" failure) (gethash "reason" failure))))
        (items "Findings" (gethash "findings" handoff) #'identity)))))

(defun %escalated-spec (spec report model branch)
  "SPEC for the next attempt: its goal followed by %HANDOFF-NOTE of the attempt
REPORT describes."
  (let ((next (copy-mission-spec spec)))
    (setf (mission-spec-goal next)
          (concatenate 'string (mission-spec-goal spec) (%handoff-note report model branch)))
    next))

(defun %attempt-model (provider)
  (if provider (provider-model provider) "(step function)"))

(defun run-mission-spec (spec &key state-root provider step-fn environment-factory escalate-to
                                isolation (stream *standard-output*))
  "Run the mission SPEC (a MISSION-SPEC) and return (values STATUS REPORT-PATH
BRANCH): STATUS is :done, :parked or :failed, REPORT-PATH the Markdown report,
BRANCH the mission branch its changes are committed on.

The mission works in a git worktree of SPEC's project, on a fresh branch from
HEAD; the project's own working tree is never written (I4). Its dial is guided
for a fix mission, the authoring dial with guided as its fix phase for a tdd
one (%MISSION-POLICY), with SPEC's scope and protected paths, its acceptance
(the test system green in a clean image, plus the contracts and the public API
it names) and its budget: actions, minutes and, for a paid model, USD (a paid
model without budget.usd is refused before anything starts;
CHECK-MISSION-BUDGET). Whatever the mission changed is committed on the
branch, done or not — a parked mission's attempt is part of its handoff. The
event log, the report (JSON and Markdown) and the worktree live in a directory
under STATE-ROOT (default ~/.local/share/cl-harness/missions/).

Its cl-mcp runs in the sandbox SPEC's isolation asks for
(RESOLVE-MISSION-ISOLATION, 2026-11-30-sandbox-design.md): a required sandbox
that is not there is refused before anything starts, and the log and the report
state where cl-mcp ran. ISOLATION, a function of a spec returning (values
SANDBOX RECORD), replaces RESOLVE-MISSION-ISOLATION; with an
ENVIRONMENT-FACTORY and no ISOLATION, nothing is resolved (the factory's
environment is not a cl-mcp this function starts).

ESCALATE-TO is a list of providers tried in turn while the mission does not
finish, unless it did not start (a baseline its final gate needs could not be
taken, which no model can change; %RUN-IN-WORKTREE): each attempt starts from
the original code on a branch of its own (<id>-<stamp>-<k>), its goal followed
by what the attempt before it learned (%HANDOFF-NOTE), and the last attempt's
report lists the earlier ones (2026-11-30-escalation-design.md). The returned
values are the last attempt's.

PROVIDER defaults to PROVIDER-FROM-ENVIRONMENT (CL_HARNESS_LLM_MODEL, and the
endpoint's URL and key, or ANTHROPIC_API_KEY for a Claude model) unless STEP-FN
is given. STEP-FN (prompt → reply) and ENVIRONMENT-FACTORY ((root log) →
environment) replace guided's model and cl-mcp in tests; STEP-FN drives the
first attempt only."
  (let* ((provider (or provider (and (null step-fn) (provider-from-environment))))
         (stamp (%stamp))
         (attempt-spec spec)
         (attempt-provider provider)
         (attempt-step-fn step-fn)
         (remaining escalate-to)
         (earlier '())
         (resolver (or isolation (and (null environment-factory) #'resolve-mission-isolation))))
    (dolist (candidate (if provider (cons provider escalate-to) escalate-to))
      (check-mission-budget spec candidate))
    (multiple-value-bind (sandbox record) (if resolver (funcall resolver spec) (values nil nil))
      (when record
        (format stream "~&;; isolation: ~A~%" (isolation-summary record)))
      (loop for attempt from 1
            do (multiple-value-bind (worktree mission-dir branch git-dir)
                   (prepare-mission-worktree attempt-spec
                                             :state-root state-root
                                             :stamp (if (= attempt 1)
                                                        stamp
                                                        (format nil "~A-~D" stamp attempt)))
                 (format stream "~&;; mission ~A~:[~*~; (attempt ~D)~]: worktree ~A, branch ~A~%"
                         (mission-spec-id spec) (> attempt 1) attempt
                         (uiop:native-namestring worktree) branch)
                 (multiple-value-bind (status reason report not-started)
                     (%run-in-worktree attempt-spec worktree mission-dir
                                       :provider attempt-provider :step-fn attempt-step-fn
                                       :environment-factory environment-factory
                                       :isolation (and record (cons sandbox record)))
                   (let ((commit (commit-mission-worktree
                                  worktree (format nil "cl-harness: ~A [~(~A~)]~%~%~A~%~%~A"
                                                   (mission-spec-id spec) status
                                                   (%first-line (mission-spec-goal spec))
                                                   (or reason ""))
                                  :git-dir git-dir))
                         (model (%attempt-model attempt-provider)))
                     (when earlier
                       (setf (gethash "escalation" report) (reverse earlier)))
                     (multiple-value-bind (markdown report-path)
                         (%write-report report mission-dir branch commit)
                       (when (or (eq status :done) (null remaining) not-started)
                         (format stream "~&~A~%- branch: ~A~@[ (commit ~A)~]~%- report: ~A~%"
                                 markdown branch commit (uiop:native-namestring report-path))
                         (return (values status report-path branch)))
                       (format stream "~&;; attempt ~D (~A): ~(~A~); going up to ~A~%"
                               attempt model status (%attempt-model (first remaining)))
                       (push (alexandria:plist-hash-table
                              (list "model" model
                                    "status" (string-downcase (symbol-name status))
                                    "reason" reason
                                    "branch" branch
                                    "commit" commit
                                    "report" (uiop:native-namestring report-path))
                              :test #'equal)
                             earlier)
                       (setf attempt-spec (%escalated-spec spec report model branch)
                             attempt-provider (pop remaining)
                             attempt-step-fn nil)))))))))

(defun %run-plan-step (step worktree git-dir plan-dir branch plan-id
                       &key provider step-fn environment-factory isolation escalate-to
                            (stream *standard-output*))
  "Run the plan's STEP in WORKTREE (on its git directory GIT-DIR), going up to the
providers of ESCALATE-TO while it does not finish (but not when it did not
start: %RUN-IN-WORKTREE), and return (values ROW STATUS):
its row (%STEP-ROW) and the last attempt's status.
Each attempt starts from the commit before the step: an attempt that did not
finish keeps its commit on a branch of its own, <BRANCH>-<step id>-<k>, and the
worktree goes back. The next attempt's goal carries what that one learned
(%HANDOFF-NOTE). The first attempt runs on PROVIDER or STEP-FN, its report in
PLAN-DIR's <step id>/; the k-th in <step id>-<k>/."
  (let ((before (%worktree-git worktree git-dir "rev-parse" "HEAD"))
        (attempt-spec step)
        (attempt-provider provider)
        (attempt-step-fn step-fn)
        (remaining escalate-to)
        (earlier '()))
    (loop for attempt from 1
          do (let ((step-dir (uiop:ensure-directory-pathname
                              (merge-pathnames (if (= attempt 1)
                                                   (mission-spec-id step)
                                                   (format nil "~A-~D" (mission-spec-id step) attempt))
                                               plan-dir))))
               (ensure-directories-exist step-dir)
               (multiple-value-bind (status reason report not-started)
                   (%run-in-worktree attempt-spec worktree step-dir
                                     :provider attempt-provider :step-fn attempt-step-fn
                                     :environment-factory environment-factory
                                     :isolation isolation)
                 (let ((commit (commit-mission-worktree
                                worktree
                                (format nil "cl-harness: ~A/~A [~(~A~)]~%~%~A~%~%~A"
                                        plan-id (mission-spec-id step) status
                                        (%first-line (mission-spec-goal step)) (or reason ""))
                                :git-dir git-dir)))
                   (multiple-value-bind (markdown report-path)
                       (%write-report report step-dir branch commit)
                     (declare (ignore markdown))
                     (when (or (eq status :done) (null remaining) not-started)
                       (return (values (%step-row step status reason commit report report-path
                                                  (reverse earlier))
                                       status)))
                     (let ((model (%attempt-model attempt-provider))
                           (attempt-branch (and commit
                                                (format nil "~A-~A-~D" branch
                                                        (mission-spec-id step) attempt))))
                       (when commit
                         (%worktree-git worktree git-dir "branch" attempt-branch commit)
                         (%worktree-git worktree git-dir "reset" "-q" "--hard" before)
                         (%worktree-git worktree git-dir "clean" "-q" "-fdx"))
                       (format stream "~&;; step ~A attempt ~D (~A): ~(~A~); going up to ~A~%"
                               (mission-spec-id step) attempt model status
                               (%attempt-model (first remaining)))
                       (push (alexandria:plist-hash-table
                              (list "model" model
                                    "status" (string-downcase (symbol-name status))
                                    "reason" reason
                                    "branch" attempt-branch
                                    "report" (uiop:native-namestring report-path))
                              :test #'equal)
                             earlier)
                       (setf attempt-spec (%escalated-spec step report model attempt-branch)
                             attempt-provider (pop remaining)
                             attempt-step-fn nil)))))))))

(defun %step-row (spec status reason commit report report-path &optional earlier)
  "The plan report's entry for the step SPEC: its STATUS (NIL: not run), REASON,
COMMIT, cost (from its REPORT) and REPORT-PATH; EARLIER, the attempts before the
last one (models that did not finish the step)."
  (let ((usd (and report (gethash "usd" (gethash "cost" (gethash "mission" report))))))
    (alexandria:plist-hash-table
     (list "id" (mission-spec-id spec)
           "kind" (string-downcase (symbol-name (mission-spec-kind spec)))
           "status" (if status (string-downcase (symbol-name status)) "not run")
           "reason" reason
           "commit" commit
           "usd" usd
           "report" (and report-path (uiop:native-namestring report-path))
           "earlier" earlier)
     :test #'equal)))

(defun %table-cell (text)
  "TEXT on one line, without the | that would end a Markdown table cell."
  (substitute #\/ #\| (substitute #\Space #\Newline (%first-line (or text "")))))

(defun %plan-markdown (plan rows status stopped-at branch)
  "The plan report in Markdown: the outcome, one table row per step, the branch
and where each step's own report is."
  (with-output-to-string (out)
    (format out "# Plan ~A: ~(~A~)~@[ at step ~A~]~%~%~A~%~%" (mission-plan-id plan) status
            (and stopped-at (format nil "~D of ~D" stopped-at (length rows)))
            (%first-line (mission-plan-goal plan)))
    (format out "| step | kind | result | commit | cost |~%|---|---|---|---|---|~%")
    (dolist (row rows)
      (let ((status (gethash "status" row))
            (usd (gethash "usd" row)))
        (format out "| ~A | ~A | ~A~:[ — ~A~;~*~] | ~@[~A~] | ~@[$~,4F~] |~%"
                (gethash "id" row) (gethash "kind" row) status
                (or (member status '("done" "not run") :test #'equal)
                    (null (gethash "reason" row)))
                (%table-cell (gethash "reason" row))
                (gethash "commit" row)
                (and (realp usd) (plusp usd) usd))))
    (when (some (lambda (row) (gethash "earlier" row)) rows)
      (format out "~%## Earlier attempts~%~%")
      (dolist (row rows)
        (dolist (attempt (gethash "earlier" row))
          (format out "- ~A: ~A ~A~@[ — ~A~]~:[ (no changes)~; (branch ~:*~A)~]~%"
                  (gethash "id" row) (gethash "model" attempt) (gethash "status" attempt)
                  (and (gethash "reason" attempt) (%clip-line (gethash "reason" attempt) 200))
                  (gethash "branch" attempt)))))
    (format out "~%- branch: ~A~%" branch)
    (dolist (row rows)
      (when (gethash "report" row)
        (format out "- ~A: ~A~%" (gethash "id" row) (gethash "report" row))))))

(defun run-mission-plan (plan &key state-root provider step-fn environment-factory isolation
                                escalate-to (stream *standard-output*))
  "Run the steps of PLAN (a MISSION-PLAN) one after another on one branch, each a
mission on the worktree as the steps before it left it, and return (values
STATUS PLAN-REPORT-PATH BRANCH) (2026-11-30-mission-plan-design.md §3). STATUS
is :done when every step is, else the status of the step that stopped the plan;
the steps after it do not run. Each step's change is committed on the branch
and its report is in <plan-dir>/<step-id>/; the plan's report is plan.md (and
plan.json) in <plan-dir>. PROVIDER, STEP-FN, ENVIRONMENT-FACTORY and ISOLATION
are as for RUN-MISSION-SPEC, for every step; every step's budget and isolation
are checked before the first runs. ESCALATE-TO, as for RUN-MISSION-SPEC, goes
up a step that does not finish, from the commit before it (%RUN-PLAN-STEP); the
steps after it start again on PROVIDER."
  (let ((provider (or provider (and (null step-fn) (provider-from-environment))))
        (steps (mission-plan-steps plan))
        (resolver (or isolation (and (null environment-factory) #'resolve-mission-isolation))))
    (dolist (candidate (if provider (cons provider escalate-to) escalate-to))
      (dolist (step steps)
        (check-mission-budget step candidate)))
    (let ((isolations (mapcar (lambda (step)
                                (and resolver
                                     (multiple-value-bind (sandbox record) (funcall resolver step)
                                       (and record (cons sandbox record)))))
                              steps)))
      (multiple-value-bind (worktree plan-dir branch git-dir)
          (%prepare-worktree (mission-plan-project plan)
                             (format nil "~A-~A" (mission-plan-id plan) (%stamp))
                             state-root)
        (format stream "~&;; plan ~A, ~D step~:P: worktree ~A, branch ~A~%" (mission-plan-id plan)
                (length steps) (uiop:native-namestring worktree) branch)
        (let ((rows '())
              (status :done)
              (stopped-at nil))
          (loop for step in steps
                for step-isolation in isolations
                for index from 1
                do (if stopped-at
                       (push (%step-row step nil nil nil nil nil) rows)
                       (progn
                         (when step-isolation
                           (format stream "~&;; step ~D/~D ~A: isolation: ~A~%" index (length steps)
                                   (mission-spec-id step) (isolation-summary (cdr step-isolation))))
                         (multiple-value-bind (row step-status)
                             (%run-plan-step step worktree git-dir plan-dir branch
                                             (mission-plan-id plan)
                                             :provider provider :step-fn step-fn
                                             :environment-factory environment-factory
                                             :isolation step-isolation
                                             :escalate-to escalate-to :stream stream)
                           (push row rows)
                           (format stream "~&;; step ~D/~D ~A: ~(~A~)~@[ — ~A~]~%" index
                                   (length steps) (mission-spec-id step) step-status
                                   (gethash "reason" row))
                           (unless (eq step-status :done)
                             (setf status step-status
                                   stopped-at index))))))
          (let* ((rows (nreverse rows))
                 (markdown (%plan-markdown plan rows status stopped-at branch))
                 (path (merge-pathnames "plan.md" plan-dir)))
            (with-open-file (out (merge-pathnames "plan.json" plan-dir)
                                 :direction :output :if-exists :supersede)
              (yason:encode (alexandria:plist-hash-table
                             (list "plan" (alexandria:plist-hash-table
                                           (list "id" (mission-plan-id plan)
                                                 "goal" (mission-plan-goal plan)
                                                 "status" (string-downcase (symbol-name status))
                                                 "stopped_at" stopped-at
                                                 "branch" branch)
                                           :test #'equal)
                                   "steps" rows)
                             :test #'equal)
                            out))
            (with-open-file (out path :direction :output :if-exists :supersede)
              (write-string markdown out))
            (format stream "~&~A~%- plan report: ~A~%" markdown (uiop:native-namestring path))
            (values status path branch)))))))
