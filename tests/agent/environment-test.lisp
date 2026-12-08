;;;; tests/agent/environment-test.lisp
;;;;
;;;; Tests for src/agent/environment.lisp using a scripted transport
;;;; (no subprocess): policy-filtered action space, action/observation
;;;; event recording, denial signaling, error-observation recording,
;;;; close propagation (spec §5 + 原則3).

(defpackage #:cl-harness/tests/agent/environment-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-transport
                #:transport-send-request
                #:transport-close
                #:make-mcp-client
                #:mcp-error)
  (:import-from #:cl-harness/src/agent/event
                #:event-type
                #:event-payload)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log
                #:read-events)
  (:import-from #:cl-harness/src/agent/environment
                #:environment
                #:make-cl-mcp-environment
                #:environment-action-space
                #:perform-action
                #:environment-close
                #:action-not-allowed))

(in-package #:cl-harness/tests/agent/environment-test)

(defmacro with-log-path ((path) &body body)
  "Fresh temporary .jsonl path that does not exist yet."
  `(uiop:with-temporary-file (:pathname ,path :type "jsonl")
     (uiop:delete-file-if-exists ,path)
     ,@body))

(defclass scripted-transport (mcp-transport)
  ((script :initarg :script :reader scripted-script
           :documentation "Alist of (METHOD . RESULT-OR-ERROR-JSON-FRAGMENT).")
   (closed-p :initform nil :accessor scripted-closed-p))
  (:documentation "Canned-response transport: echoes the request id and
splices the scripted fragment for the request's method."))

(defmethod transport-send-request ((transport scripted-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (if (null id)
        ""
        (let ((entry (assoc method (scripted-script transport)
                            :test #'string=)))
          (unless entry
            (error "scripted-transport: no canned response for ~S" method))
          (format nil "{\"jsonrpc\":\"2.0\",\"id\":~A,~A}" id (cdr entry))))))

(defmethod transport-close ((transport scripted-transport))
  (setf (scripted-closed-p transport) t))

(defparameter *base-script*
  (list (cons "initialize" "\"result\":{\"protocolVersion\":\"2025-06-18\"}")
        (cons "tools/list"
              (concatenate 'string
                           "\"result\":{\"tools\":["
                           "{\"name\":\"repl-eval\"},"
                           "{\"name\":\"fs-read-file\"},"
                           "{\"name\":\"lisp-edit-form\"},"
                           "{\"name\":\"run-tests\"}]}"))
        (cons "tools/call"
              (concatenate 'string
                           "\"result\":{\"content\":"
                           "[{\"type\":\"text\",\"text\":\"3\"}]}"))))

(defun %make-scripted-env (&key (condition :runtime-native) event-log
                                (script *base-script*))
  (make-cl-mcp-environment
   :client (make-mcp-client (make-instance 'scripted-transport
                                           :script script))
   :condition condition
   :event-log event-log))

(deftest action-space-is-policy-filtered
  (let ((env (%make-scripted-env :condition :file-only)))
    (ok (equal '("fs-read-file" "run-tests")
               (mapcar (lambda (descriptor) (gethash "name" descriptor))
                       (environment-action-space env))))))

(deftest perform-action-records-action-and-observation
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (%make-scripted-env :event-log log))
           (result (perform-action env "repl-eval"
                                   (alexandria:plist-hash-table
                                    (list "code" "(+ 1 2)")
                                    :test #'equal))))
      (ok (hash-table-p result))
      (let ((events (read-events path)))
        (ok (equal '(:action :observation) (mapcar #'event-type events)))
        (ok (equal "repl-eval"
                   (gethash "tool" (event-payload (first events)))))
        (ok (equal "(+ 1 2)"
                   (gethash "code"
                            (gethash "arguments"
                                     (event-payload (first events))))))
        (ok (gethash "result" (event-payload (second events))))))))

(deftest denied-action-signals-without-events
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (%make-scripted-env :condition :file-only :event-log log)))
      (ok (handler-case
              (progn (perform-action env "repl-eval"
                                     (make-hash-table :test #'equal))
                     nil)
            (action-not-allowed () t)))
      (ok (null (probe-file path))))))

(deftest protected-paths-refuse-writes-before-dispatch
  ;; Frozen oracles (cl-spec oracle design §3): a fix mission may not edit
  ;; the contracts it is judged by. The refusal happens before cl-mcp sees
  ;; the call, so nothing is written and no event claims otherwise.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (make-cl-mcp-environment
                 :client (make-mcp-client (make-instance 'scripted-transport
                                                         :script *base-script*))
                 :event-log log :project-root "/proj/" :protected-paths '("specs/"))))
      (flet ((refused-p (file)
               (handler-case
                   (progn (perform-action env "lisp-edit-form"
                                          (alexandria:plist-hash-table
                                           (list "file_path" file) :test #'equal))
                          nil)
                 (action-not-allowed (c) (search "protected" (princ-to-string c))))))
        (ok (refused-p "/proj/specs/main.lisp"))
        (ok (refused-p "specs/main.lisp"))
        ;; never dispatched, but recorded as a failed patch attempt: the
        ;; governor must see a model that keeps writing to frozen files
        (let ((observations (remove-if-not (lambda (event) (eq :observation (event-type event)))
                                           (read-events path))))
          (ok (= 2 (length observations)))
          (ok (every (lambda (event) (gethash "refused" (event-payload event))) observations)))
        (ng (refused-p "src/main.lisp"))
        (ng (refused-p "/proj/specsheet.lisp") "a prefix match is by directory, not text")))))

(deftest a-write-outside-the-scope-is-refused-before-dispatch
  ;; A mission spec's scope (Phase 4 design §2): patch tools may write only
  ;; where the globs allow; * stays in one directory, ** spans any number.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (make-cl-mcp-environment
                 :client (make-mcp-client (make-instance 'scripted-transport
                                                         :script *base-script*))
                 :event-log log :project-root "/proj/"
                 :allowed-paths '("src/cache.lisp" "src/lru/**" "src/*-util.lisp"))))
      (flet ((refusal (file)
               (handler-case
                   (progn (perform-action env "lisp-edit-form"
                                          (alexandria:plist-hash-table
                                           (list "file_path" file) :test #'equal))
                          nil)
                 (action-not-allowed (c) (princ-to-string c)))))
        (ng (refusal "src/cache.lisp"))
        (ng (refusal "/proj/src/cache.lisp"))
        (ng (refusal "src/lru/list.lisp"))
        (ng (refusal "src/lru/deep/node.lisp"))
        (ng (refusal "src/string-util.lisp"))
        (ok (search "outside this mission's scope" (refusal "src/other.lisp")))
        (ok (search "src/lru/**" (refusal "src/other.lisp")) "the refusal names the scope")
        (ok (refusal "src/sub/string-util.lisp") "* does not cross a directory")
        (ok (refusal "/elsewhere/src/cache.lisp") "outside the project is outside the scope")))))

(deftest the-write-guards-judge-the-path-after-dot-segments
  ;; cl-mcp resolves . and .. before it writes (PR #14 review, finding 2):
  ;; src/../tests/x.lisp writes tests/x.lisp, and ./src/cache.lisp is
  ;; src/cache.lisp. The guards judge the path that will be written.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (make-cl-mcp-environment
                 :client (make-mcp-client (make-instance 'scripted-transport
                                                         :script *base-script*))
                 :event-log log :project-root "/proj/"
                 :protected-paths '("tests/")
                 :allowed-paths '("src/**"))))
      (flet ((refusal (file)
               (handler-case
                   (progn (perform-action env "lisp-edit-form"
                                          (alexandria:plist-hash-table
                                           (list "file_path" file) :test #'equal))
                          nil)
                 (action-not-allowed (c) (princ-to-string c)))))
        (ok (search "protected" (refusal "src/../tests/core-test.lisp")))
        (ok (search "protected" (refusal "./tests/core-test.lisp")))
        (ok (search "protected" (refusal "/proj/src/../tests/core-test.lisp")))
        (ok (search "outside this mission's scope" (refusal "src/../proj.asd")))
        (ok (search "outside this mission's scope" (refusal "src/../../elsewhere/src/x.lisp")))
        (ng (refusal "./src/cache.lisp"))
        (ng (refusal "src/./cache.lisp"))
        (ng (refusal "src/lru/../cache.lisp"))))))

(deftest a-path-that-climbs-past-the-top-is-judged-where-it-lands
  ;; A .. at / stays at /, as POSIX resolves it and cl-mcp writes: under the
  ;; root /proj/, ../../../../proj/tests/x.lisp is /proj/tests/x.lisp, however
  ;; many .. climb past / (PR #14 re-review). There is no scope here, so the
  ;; protected-path guard is the only one that can stop it.
  (with-log-path (path)
    (flet ((refusal (env file)
             (handler-case
                 (progn (perform-action env "lisp-edit-form"
                                        (alexandria:plist-hash-table
                                         (list "file_path" file) :test #'equal))
                        nil)
               (action-not-allowed (c) (princ-to-string c))))
           (env (&optional (root "/proj/"))
             (make-cl-mcp-environment
              :client (make-mcp-client (make-instance 'scripted-transport
                                                      :script *base-script*))
              :event-log (open-event-log path) :project-root root
              :protected-paths '("tests/"))))
      (let ((env (env)))
        (ok (search "protected" (refusal env "../../../../proj/tests/core-test.lisp")))
        (ok (search "protected" (refusal env "/../proj/tests/core-test.lisp")))
        (ok (search "protected" (refusal env "/../../proj/src/../tests/core-test.lisp")))
        (ng (refusal env "../../../../proj/src/cache.lisp")))
      (testing "without a root, a path that climbs above its start cannot be placed: refused"
        (let ((env (env nil)))
          (ok (search "protected" (refusal env "../proj/tests/core-test.lisp")))
          (ng (refusal env "src/cache.lisp")))))))

(deftest an-exempt-file-under-a-protected-directory-may-be-written
  ;; A tdd mission's test file: its authoring phase writes it, while every
  ;; other file under tests/ stays frozen (PR #14 review, finding 3).
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (env (make-cl-mcp-environment
                 :client (make-mcp-client (make-instance 'scripted-transport
                                                         :script *base-script*))
                 :event-log log :project-root "/proj/"
                 :protected-paths '("tests/") :exempt-paths '("tests/a-test.lisp"))))
      (flet ((refusal (file)
               (handler-case
                   (progn (perform-action env "lisp-edit-form"
                                          (alexandria:plist-hash-table
                                           (list "file_path" file) :test #'equal))
                          nil)
                 (action-not-allowed (c) (princ-to-string c)))))
        (ng (refusal "tests/a-test.lisp"))
        (ng (refusal "./tests/a-test.lisp"))
        (ng (refusal "/proj/tests/a-test.lisp"))
        (ok (search "protected" (refusal "tests/core-test.lisp")))
        (ok (search "protected" (refusal "tests/a-test.lisp.bak")))))))

(deftest tool-groups-ride-the-spawn-command
  (let ((with (cl-harness/src/agent/environment::%spawn-command '("ros" "run") '("cl-spec")))
        (without (cl-harness/src/agent/environment::%spawn-command '("ros" "run") nil)))
    (ok (equal '("env" "MCP_ENABLE_TOOL_GROUPS=cl-spec" "ros" "run") with))
    (ok (equal '("ros" "run") without))))

(deftest harness-owned-arguments-are-stripped-before-dispatch
  ;; cl-mcp 3.3 put agent_id (route the call to another REPL worker) on every
  ;; tool; a weak model invented one on 39% of its calls (2026-11-29 S2
  ;; sweep). Routing, unparseable overwrites and relaxed dependency warnings
  ;; belong to the harness, never to the agent.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (transport (make-instance 'scripted-transport :script *base-script*))
           (env (make-cl-mcp-environment :client (make-mcp-client transport)
                                         :event-log log)))
      (perform-action env "lisp-edit-form"
                      (alexandria:plist-hash-table
                       (list "file_path" "src/a.lisp" "agent_id" "main"
                             "allow_unparseable_overwrite" t)
                       :test #'equal))
      (let* ((events (read-events path))
             (action (event-payload (first events)))
             (arguments (gethash "arguments" action)))
        (ok (equal "src/a.lisp" (gethash "file_path" arguments)))
        (ng (nth-value 1 (gethash "agent_id" arguments)))
        (ng (nth-value 1 (gethash "allow_unparseable_overwrite" arguments)))
        (ok (member "agent_id" (gethash "dropped_arguments" action) :test #'equal))))))

(defclass recording-transport (scripted-transport)
  ((bodies :initform nil :accessor recorded-bodies
           :documentation "Request bodies, most recent first."))
  (:documentation "A scripted transport that keeps every request it is sent."))

(defmethod transport-send-request :before ((transport recording-transport) body)
  (push body (recorded-bodies transport)))

(defparameter *typed-tools-script*
  (list (cons "initialize" "\"result\":{\"protocolVersion\":\"2025-06-18\"}")
        (cons "tools/list"
              (concatenate
               'string
               "\"result\":{\"tools\":["
               "{\"name\":\"lisp-read-file\",\"inputSchema\":{\"type\":\"object\","
               "\"properties\":{\"path\":{\"type\":\"string\"},"
               "\"collapsed\":{\"type\":\"boolean\"},\"offset\":{\"type\":\"integer\"},"
               "\"name_pattern\":{\"type\":\"string\"}}}},"
               "{\"name\":\"clgrep-search\",\"inputSchema\":{\"type\":\"object\","
               "\"properties\":{\"pattern\":{\"type\":\"string\"},"
               "\"recursive\":{\"type\":\"boolean\"},\"form_types\":{\"type\":\"array\"}}}}]}"))
        (cons "tools/call"
              "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}"))
  "cl-mcp's tools/list with input schemas: the types the wire values must have.")

(defun %sent-arguments (transport)
  "The arguments of the last tools/call TRANSPORT was sent, read with JSON
false kept apart from null."
  (let ((request (yason:parse (first (recorded-bodies transport))
                              :json-booleans-as-symbols t)))
    (gethash "arguments" (gethash "params" request))))

(deftest a-models-false-reaches-cl-mcp-as-false
  ;; PARSE-JSON reads JSON false, null and [] alike as NIL, and yason writes NIL
  ;; back as null. cl-mcp reads null for a boolean as an error since af1e611
  ;; (2026-11: "collapsed must be boolean"), so a model's collapsed:false
  ;; failed outright (2026-11-29 Phase 2 pilot: 51 of legacy's 200 calls and
  ;; 26 of guided's 635). The schema of the tool says which NIL is which.
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (transport (make-instance 'recording-transport :script *typed-tools-script*))
           (env (make-cl-mcp-environment :client (make-mcp-client transport)
                                         :event-log log)))
      (perform-action env "lisp-read-file"
                      (cl-harness/src/agent/json:parse-json
                       "{\"path\":\"src/a.lisp\",\"collapsed\":false,\"name_pattern\":null,
                         \"offset\":\"40\",\"invented\":null}"))
      (let ((sent (%sent-arguments transport)))
        (ok (eq 'yason:false (gethash "collapsed" sent)) "a boolean NIL is sent as false")
        (ng (nth-value 1 (gethash "name_pattern" sent)) "a null string is left out")
        (ok (eql 40 (gethash "offset" sent)) "an integer written as a string is an integer")
        (ok (equal "src/a.lisp" (gethash "path" sent)))
        (ok (nth-value 1 (gethash "invented" sent))
            "a key the schema does not declare is passed on as it came"))
      (let ((normalized (gethash "normalized_arguments"
                                 (event-payload (first (read-events path))))))
        (ok (hash-table-p normalized) "the action event records every rewrite")
        (ok (equal '("collapsed" "name_pattern" "offset")
                   (sort (alexandria:hash-table-keys normalized) #'string<))))
      (perform-action env "clgrep-search"
                      (cl-harness/src/agent/json:parse-json
                       "{\"pattern\":\"x\",\"recursive\":true,\"form_types\":\"[\\\"defun\\\"]\"}"))
      (let ((sent (%sent-arguments transport)))
        (ok (eq 'yason:true (gethash "recursive" sent)))
        (ok (equalp #("defun") (coerce (gethash "form_types" sent) 'vector))
            "an array written as a JSON string is an array"))
      (perform-action env "clgrep-search"
                      (cl-harness/src/agent/json:parse-json
                       "{\"pattern\":\"x\",\"form_types\":[]}"))
      (ng (nth-value 1 (gethash "form_types" (%sent-arguments transport)))
          "an empty array (read as NIL) is left out: cl-mcp's default applies"))))

(defmacro with-project-file ((root relative-path content) &body body)
  "Run BODY with ROOT bound to a fresh temporary project directory holding
RELATIVE-PATH with CONTENT; the directory is removed afterwards."
  (let ((file (gensym "FILE")))
    `(let* ((,root (uiop:ensure-directory-pathname
                    (merge-pathnames (format nil "clh-env-test-~36R/" (random (expt 36 8)))
                                     (uiop:temporary-directory))))
            (,file (merge-pathnames ,relative-path ,root)))
       (unwind-protect
            (progn
              (ensure-directories-exist ,file)
              (with-open-file (out ,file :direction :output :if-exists :supersede)
                (write-string ,content out))
              ,@body)
         (uiop:delete-directory-tree ,root :validate t :if-does-not-exist :ignore)))))

(defparameter *patch-tools-script*
  (list (cons "initialize" "\"result\":{\"protocolVersion\":\"2025-06-18\"}")
        (cons "tools/list"
              (concatenate
               'string
               "\"result\":{\"tools\":[{\"name\":\"lisp-patch-form\",\"inputSchema\":"
               "{\"type\":\"object\",\"properties\":{\"file_path\":{\"type\":\"string\"},"
               "\"form_type\":{\"type\":\"string\"},\"form_name\":{\"type\":\"string\"},"
               "\"old_text\":{\"type\":\"string\"},\"new_text\":{\"type\":\"string\"}}}}]}"))
        (cons "tools/call"
              "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"patched\"}]}"))
  "cl-mcp's tools/list with lisp-patch-form only.")

(deftest a-patch-off-by-whitespace-is-re-anchored-on-the-files-text
  ;; cl-mcp matches old_text exactly. Guided wrote a continuation line's indent
  ;; as 22 and then 19 columns where the file has 18, four times in a row, and
  ;; was parked on the right form (2026-11-29 Phase 2 pilot, pr212; 13 such
  ;; refusals in the pilot, 11 in S4, 7 in S5).
  (with-project-file (root "src/a.lisp" "(defun f (x)
  (cond ((typep x 'a)
         (walk x
               1))
        ((typep x 'b) (list 1 2) (list 1
                                       2))
        (t x)))
")
    (with-log-path (path)
      (let* ((log (open-event-log path))
             (transport (make-instance 'recording-transport :script *patch-tools-script*))
             (env (make-cl-mcp-environment :client (make-mcp-client transport)
                                           :event-log log :project-root root)))
        (flet ((patch (old new)
                 (perform-action env "lisp-patch-form"
                                 (alexandria:plist-hash-table
                                  (list "file_path" "src/a.lisp" "form_type" "defun"
                                        "form_name" "f" "old_text" old "new_text" new)
                                  :test #'equal))
                 (%sent-arguments transport)))
          (let ((sent (patch "((typep x 'a)
           (walk x
                 1))" "((typep x 'a) x)")))
            (ok (equal "((typep x 'a)
         (walk x
               1))" (gethash "old_text" sent)) "the file's own text goes out")
            (ok (equal "((typep x 'a) x)" (gethash "new_text" sent))))
          (ok (equal "old_text"
                     (first (alexandria:hash-table-keys
                             (gethash "normalized_arguments"
                                      (event-payload (first (read-events path))))))))
          (let ((sent (patch "   (walk x 1))" "   (walk y 1))")))
            (ok (equal "(walk x
               1))" (gethash "old_text" sent)))
            (ok (equal "(walk y 1))" (gethash "new_text" sent))
                "the leading whitespace old_text and new_text share goes too"))
          (ok (equal "(t x)" (gethash "old_text" (patch "(t x)" "(t nil)")))
              "an exact match is left to cl-mcp")
          (ok (equal "(list  1 2)" (gethash "old_text" (patch "(list  1 2)" "(list 2)")))
              "two matches ignoring whitespace: ambiguous, left as written")
          (ok (equal "(no such form)" (gethash "old_text" (patch "(no such form)" "x")))
              "no match: cl-mcp reports it"))))))

(defparameter *path-tools-script*
  (list (cons "initialize" "\"result\":{\"protocolVersion\":\"2025-06-18\"}")
        (cons "tools/list"
              (concatenate
               'string
               "\"result\":{\"tools\":["
               "{\"name\":\"fs-read-file\",\"inputSchema\":{\"type\":\"object\","
               "\"properties\":{\"path\":{\"type\":\"string\"}}}},"
               "{\"name\":\"fs-list-directory\",\"inputSchema\":{\"type\":\"object\","
               "\"properties\":{\"path\":{\"type\":\"string\"}}}},"
               "{\"name\":\"lisp-edit-form\",\"inputSchema\":{\"type\":\"object\","
               "\"properties\":{\"file_path\":{\"type\":\"string\"}}}}]}"))
        (cons "tools/call"
              "\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"ok\"}]}"))
  "cl-mcp's tools/list with two read tools and one patch tool.")

(defun %add-project-file (root relative-path &optional (content ""))
  "Write CONTENT to RELATIVE-PATH under ROOT, creating its directories."
  (let ((file (merge-pathnames relative-path root)))
    (ensure-directories-exist file)
    (with-open-file (out file :direction :output :if-exists :supersede)
      (write-string content out))))

(deftest a-read-of-a-path-that-names-nothing-goes-to-the-tail-that-does
  ;; Tasks name their tests by package (cl-spec/tests/map-spec-test::...), and in
  ;; a package-inferred system that package lives in tests/map-spec-test.lisp: the
  ;; system name is no directory. Models wrote the package as a path, or put an
  ;; invented root in front (/artifact/tests/...): 480 of Ornith-1.5's 2015 calls
  ;; in P2c named nothing, and 33 of Qwen3.8's 2067 (2026-11-30).
  (with-project-file (root "src/a.lisp" "(in-package #:proj/src/a)")
    (%add-project-file root "proj.asd")
    (%add-project-file root "tests/a-test.lisp")
    (%add-project-file root "lib/src/a.lisp")
    (with-log-path (path)
      (let* ((log (open-event-log path))
             (transport (make-instance 'recording-transport :script *path-tools-script*))
             (env (make-cl-mcp-environment :client (make-mcp-client transport)
                                           :event-log log :project-root root)))
        (flet ((sent (tool key value)
                 (perform-action env tool (alexandria:plist-hash-table
                                           (list key value) :test #'equal))
                 (gethash key (%sent-arguments transport))))
          (loop for (tool written expected why)
                  in `(("fs-read-file" "proj/src/a.lisp" "src/a.lisp"
                        "the system name in front is dropped")
                       ("fs-list-directory" "proj/tests" "tests"
                        "also when one component is left")
                       ("fs-list-directory" "proj" "." "the bare system name is the root")
                       ("fs-read-file" ,(format nil "~Aproj/src/a.lisp"
                                                (uiop:native-namestring root))
                        "src/a.lisp" "also behind the absolute root")
                       ("fs-read-file" "/artifact/tests/a-test.lisp" "tests/a-test.lisp"
                        "an invented root goes; the tail under the root stays")
                       ("fs-read-file" "src/a.lisp" "src/a.lisp" "a path that exists stays")
                       ("fs-read-file" "lib/src/a.lisp" "lib/src/a.lisp"
                        "even when its tail exists too")
                       ("fs-list-directory" "other/tests" "other/tests"
                        "one component is not enough of a tail without the system name")
                       ("fs-read-file" "src/b.lisp" "src/b.lisp" "no tail exists: left to cl-mcp")
                       ("fs-read-file" "../src/a.lisp" "../src/a.lisp" "a path with .. stays"))
                do (ok (equal expected (sent tool "path" written)) why))
          (ok (equal "proj/src/a.lisp" (sent "lisp-edit-form" "file_path" "proj/src/a.lisp"))
              "a write keeps its target: a rewritten one could be another file"))
        (let ((normalized (gethash "normalized_arguments"
                                   (event-payload (first (read-events path))))))
          (ok (hash-table-p normalized) "the action event records the rewrite")
          (ok (search "proj/src/a.lisp" (gethash "path" normalized))
              "with the path the model wrote"))))))

(deftest a-body-only-replace-is-refused-before-it-destroys-a-definition
  ;; cl-mcp (every version measured) accepts a lisp-edit-form replace whose
  ;; content is a bare body such as (format nil ...) and puts it in place of
  ;; the whole defun; the definition is gone from the file while the image
  ;; keeps the old one (2026-11-29 S2 sweep, 006). Refuse it with a reason.
  (let ((env (%make-scripted-env)))
    (flet ((refusal (operation content &optional (form-type "defun"))
             (handler-case
                 (progn (perform-action env "lisp-edit-form"
                                        (alexandria:plist-hash-table
                                         (list "file_path" "src/main.lisp"
                                               "form_type" form-type
                                               "form_name" "describe-pair"
                                               "operation" operation
                                               "content" content)
                                         :test #'equal))
                        nil)
               (action-not-allowed (c) (princ-to-string c)))))
      (let ((reason (refusal "replace" "(format nil \"(~A and ~A)\" a b)")))
        (ok (search "complete" reason))
        (ok (search "defun" reason)))
      (ok (refusal "replace" "  ;; note
 (format nil \"x\")"))
      (ng (refusal "replace" "(defun describe-pair (a b) (format nil \"(~A and ~A)\" a b))"))
      (ng (refusal "replace" "(DEFUN describe-pair (a b) b)") "case-insensitive head")
      (ng (refusal "replace" "(defmethod area ((s square)) 1)" "defmethod"))
      (ng (refusal "insert_after" "(format nil \"x\")") "inserts may add any form")
      (ng (refusal "replace" "(cl:defun describe-pair (a b) b)") "a qualified head is fine"))))

(deftest mcp-error-is-recorded-then-resignaled
  (with-log-path (path)
    (let* ((log (open-event-log path))
           (script (list* (cons "tools/call"
                                "\"error\":{\"code\":-32000,\"message\":\"boom\"}")
                          (remove "tools/call" *base-script*
                                  :key #'car :test #'string=)))
           (env (%make-scripted-env :event-log log :script script)))
      (ok (handler-case
              (progn (perform-action env "run-tests"
                                     (make-hash-table :test #'equal))
                     nil)
            (mcp-error () t)))
      (let ((events (read-events path)))
        (ok (= 2 (length events)))
        (ok (equal "boom"
                   (gethash "error" (event-payload (second events)))))))))

(deftest environment-close-closes-transport
  (let* ((transport (make-instance 'scripted-transport
                                   :script *base-script*))
         (env (make-cl-mcp-environment
               :client (make-mcp-client transport))))
    (environment-close env)
    (ok (scripted-closed-p transport))))

(deftest environment-close-runs-the-cleanup-once-after-the-transport
  (let* ((transport (make-instance 'scripted-transport :script *base-script*))
         (calls '())
         (env (make-cl-mcp-environment
               :client (make-mcp-client transport)
               :cleanup (lambda () (push (scripted-closed-p transport) calls)))))
    (environment-close env)
    (environment-close env)
    (ok (equal '(t) calls)
        "the cleanup (the sandbox's docker rm -f) runs once, the transport closed before it")))

(deftest a-server-that-fails-the-handshake-is-closed-and-cleaned-up
  (let ((transport (make-instance 'scripted-transport
                                  :script (list (cons "initialize"
                                                      "\"error\":{\"code\":-32603,\"message\":\"no\"}"))))
        (calls '()))
    (ok (handler-case (progn (make-cl-mcp-environment
                              :client (make-mcp-client transport)
                              :cleanup (lambda () (push :cleanup calls)))
                             nil)
          (error () t)))
    (ok (scripted-closed-p transport))
    (ok (equal '(:cleanup) calls))))

(deftest an-environment-without-resources-closes-quietly
  (ok (null (environment-close (make-instance 'environment)))))

(deftest action-not-allowed-prints-without-initargs
  (ok (stringp (princ-to-string (make-condition 'action-not-allowed)))))
