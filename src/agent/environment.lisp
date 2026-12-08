;;;; src/agent/environment.lisp
;;;;
;;;; L1 environment (spec §5): wraps a cl-mcp client as an
;;;; observation/action space. The action space is restricted by an
;;;; ACTION-SPACE allow-list, and every action and its observation are
;;;; recorded into the attached L0 event log (原則3「すべての実行は
;;;; 実験である」).

(defpackage #:cl-harness/src/agent/environment
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-error
                #:mcp-error-message
                #:initialize-mcp
                #:list-tools
                #:call-tool
                #:close-mcp-client)
  (:import-from #:cl-harness/src/agent/mcp-stdio
                #:make-stdio-mcp-client
                #:*default-stdio-command*)
  (:import-from #:cl-harness/src/agent/projection
                #:+patch-tool-names+)
  (:import-from #:cl-harness/src/agent/action-space
                #:make-action-space
                #:action-allowed-p
                #:action-space-mode)
  (:import-from #:cl-harness/src/agent/event-log
                #:emit-event)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:export #:action-not-allowed
           #:action-not-allowed-tool
           #:action-not-allowed-mode
           #:environment
           #:environment-action-space
           #:perform-action
           #:environment-close
           #:cl-mcp-environment
           #:make-cl-mcp-environment
           #:environment-event-log
           #:environment-project-root))

(in-package #:cl-harness/src/agent/environment)

(define-condition action-not-allowed (error)
  ((tool :initarg :tool :initform nil :reader action-not-allowed-tool)
   (mode :initarg :mode :initform nil :reader action-not-allowed-mode)
   (reason :initarg :reason :initform nil :reader action-not-allowed-reason
           :documentation "Why the action was refused, when it is not the
tool itself (a write to a protected path)."))
  (:report (lambda (condition stream)
             (if (action-not-allowed-reason condition)
                 (format stream "Action ~A refused: ~A"
                         (action-not-allowed-tool condition)
                         (action-not-allowed-reason condition))
                 (format stream "Action ~A is outside the ~A action space."
                         (action-not-allowed-tool condition)
                         (action-not-allowed-mode condition)))))
  (:documentation "Signaled by PERFORM-ACTION for a policy-denied tool."))

(defclass environment ()
  ()
  (:documentation "Abstract L1 environment protocol (spec §5)."))

(defgeneric environment-action-space (env)
  (:documentation
   "Return the tool descriptors (hash-tables from tools/list) the agent
may invoke — the policy-filtered action space."))

(defgeneric perform-action (env tool-name arguments)
  (:documentation
   "Invoke TOOL-NAME with ARGUMENTS (a hash-table) in ENV and return
the tools/call result hash-table. Signals ACTION-NOT-ALLOWED when the
action space denies TOOL-NAME. Records :action and :observation events
when ENV carries an event log. Harness-owned arguments are dropped and the
rest go out with the JSON types the tool's schema declares (a model's false
must not reach cl-mcp as null). A read's path that names nothing under the
project root goes to the one it was meant to name (a system name in front
dropped, or an invented root), and a patch's old_text off only by whitespace
is re-anchored on the file's text. The :action event lists every change."))

(defgeneric environment-close (env)
  (:documentation "Release ENV's resources (subprocess, streams, a sandbox's
container). Safe to call more than once.")
  (:method ((env environment))
    "An environment that holds nothing has nothing to release."
    nil))

(defclass cl-mcp-environment (environment)
  ((client :initarg :client :reader environment-client)
   (space :initarg :space :reader environment-space)
   (tools :initarg :tools :initform nil :reader environment-tools
          :documentation "Cached tools/list descriptors (list).")
   (event-log :initarg :event-log :initform nil
              :reader environment-event-log)
   (project-root :initarg :project-root :initform nil
                 :reader environment-project-root
                 :documentation "Directory relative write paths resolve against.")
   (protected-paths :initarg :protected-paths :initform nil
                    :reader environment-protected-paths
                    :documentation "Directories (relative to PROJECT-ROOT, or
absolute) no patch tool may write under: the frozen oracles of a fix
mission, e.g. its contract (spec) files.")
   (exempt-paths :initarg :exempt-paths :initform nil
                 :reader environment-exempt-paths
                 :documentation "Files (relative to PROJECT-ROOT, or absolute) under a
protected directory that patch tools may still write: a tdd mission's test file,
which its authoring phase writes while the rest of tests/ stays frozen.")
   (allowed-paths :initarg :allowed-paths :initform nil
                  :reader environment-allowed-paths
                  :documentation "Globs (relative to PROJECT-ROOT; * within one
directory, ** across any number, a trailing / for everything under) a patch tool
may write to: a mission spec's scope. NIL allows every path not protected.")
   (cleanup :initarg :cleanup :initform nil :accessor environment-cleanup
            :documentation "A function of no arguments ENVIRONMENT-CLOSE calls once,
after the client: what the server leaves behind it, e.g. a sandbox's
container (docker rm -f)."))
  (:documentation "L1 environment over a live cl-mcp client."))

(defun %tool-descriptor-name (descriptor)
  (gethash "name" descriptor))

(alexandria:define-constant +harness-owned-arguments+
    '("agent_id" "allow_unparseable_overwrite" "dependency_warnings")
  :test #'equal
  :documentation
  "Tool arguments only the harness may set; PERFORM-ACTION drops them from
every call. agent_id routes a call to another REPL worker (cl-mcp 3.3 put it
on every tool and a weak model invented one on 39% of its guided calls),
allow_unparseable_overwrite bypasses the guard on broken Lisp files, and
dependency_warnings relaxes load strictness.")

(defun %strip-harness-owned (arguments)
  "(values ARGUMENTS-WITHOUT-HARNESS-OWNED-KEYS DROPPED-KEY-NAMES). ARGUMENTS
is returned unchanged (EQ) when nothing is dropped."
  (let ((dropped (remove-if-not (lambda (key) (nth-value 1 (gethash key arguments)))
                                +harness-owned-arguments+)))
    (if dropped
        (let ((copy (make-hash-table :test #'equal)))
          (maphash (lambda (key value)
                     (unless (member key dropped :test #'equal)
                       (setf (gethash key copy) value)))
                   arguments)
          (values copy dropped))
        (values arguments nil))))

(defun %descriptor-property-types (descriptor)
  "Hash-table from each property of tools/list DESCRIPTOR's input schema to
its declared JSON type (\"boolean\", \"integer\", ...), or NIL when DESCRIPTOR
has no schema. A property whose type is not a single string is left out."
  (let* ((schema (and (hash-table-p descriptor) (gethash "inputSchema" descriptor)))
         (properties (and (hash-table-p schema) (gethash "properties" schema))))
    (when (hash-table-p properties)
      (let ((types (make-hash-table :test #'equal)))
        (maphash (lambda (name property)
                   (let ((type (and (hash-table-p property) (gethash "type" property))))
                     (when (stringp type)
                       (setf (gethash name types) type))))
                 properties)
        types))))

(defun %tool-property-types (env tool-name)
  "%DESCRIPTOR-PROPERTY-TYPES of TOOL-NAME's descriptor in ENV's tools/list."
  (%descriptor-property-types (find tool-name (environment-tools env)
                                    :key #'%tool-descriptor-name :test #'equal)))

(defun %integer-literal (string)
  "The integer STRING spells (an optional sign and decimal digits, spaces
around them allowed), or NIL."
  (let* ((text (string-trim '(#\Space #\Tab) string))
         (digits (if (and (plusp (length text)) (find (char text 0) "+-"))
                     (subseq text 1)
                     text)))
    (when (and (plusp (length digits)) (every #'digit-char-p digits))
      (parse-integer text))))

(defun %json-array-literal (string)
  "(values ITEMS T) when STRING is a JSON array (its items as a list), else NIL."
  (when (eql 0 (position #\[ (string-left-trim '(#\Space #\Tab) string)))
    (handler-case
        (let ((items (parse-json string)))
          (when (listp items)
            (values items t)))
      (error () nil))))

(defun %wire-value (value type)
  "(values WIRE-VALUE CHANGE) for an argument VALUE whose schema declares TYPE.
CHANGE is NIL when VALUE goes out as it is, :OMIT when the argument must be
left out, or a short note on the rewrite."
  (cond
    ((null type) (values value nil))
    ((null value)
     (if (equal type "boolean")
         (values 'yason:false "nil -> false")
         (values nil :omit)))
    ((not (stringp value)) (values value nil))
    ((equal type "integer")
     (let ((integer (%integer-literal value)))
       (if integer
           (values integer "string -> integer")
           (values value nil))))
    ((equal type "boolean")
     (cond ((string-equal value "true") (values t "string -> boolean"))
           ((string-equal value "false") (values 'yason:false "string -> boolean"))
           (t (values value nil))))
    ((equal type "array")
     (multiple-value-bind (items array-p) (%json-array-literal value)
       (cond ((not array-p) (values value nil))
             (items (values items "string -> array"))
             (t (values nil :omit)))))
    (t (values value nil))))

(defun %normalize-wire-arguments (arguments types)
  "(values WIRE-ARGUMENTS CHANGES): ARGUMENTS as cl-mcp must receive them, given
TYPES (see %TOOL-PROPERTY-TYPES), and a hash-table of the rewritten keys (NIL
when nothing changed; ARGUMENTS is then returned EQ).

A model's arguments are decoded by PARSE-JSON, which reads JSON false, null and
[] alike as NIL, and yason writes NIL back as null. cl-mcp rejects null for a
boolean (since af1e611, 2026-11), so a NIL under a boolean property goes out
as false. Under any other declared type a NIL is left out, so cl-mcp's default
applies, as it did when cl-mcp still read a null as an absent argument. A
string that spells the declared integer, boolean or array (\"40\", \"true\",
\"[\\\"defun\\\"]\") is sent as that value. A key the schema does not declare goes
out as it came."
  (let ((copy nil)
        (changes nil))
    (when types
      (maphash (lambda (key value)
                 (multiple-value-bind (wire change) (%wire-value value (gethash key types))
                   (when change
                     (unless copy
                       (setf copy (alexandria:copy-hash-table arguments)
                             changes (make-hash-table :test #'equal)))
                     (if (eq change :omit)
                         (progn (remhash key copy)
                                (setf (gethash key changes) "nil -> omitted"))
                         (setf (gethash key copy) wire
                               (gethash key changes) change)))))
               arguments))
    (if copy
        (values copy changes)
        (values arguments nil))))

(alexandria:define-constant +whitespace-characters+
    '(#\Space #\Tab #\Newline #\Return #\Page)
  :test #'equal
  :documentation "What %REANCHORED-OLD-TEXT treats as whitespace.")

(defun %collapse-whitespace (text)
  "(values COLLAPSED ORIGINS): TEXT with each run of whitespace written as one
space, and a vector giving, for each character of COLLAPSED, the index in TEXT
it comes from (for a run, its first character)."
  (let ((collapsed (make-string-output-stream))
        (origins (make-array (length text) :fill-pointer 0))
        (in-run nil))
    (loop for char across text
          for index from 0
          do (cond ((not (member char +whitespace-characters+))
                    (write-char char collapsed)
                    (vector-push index origins)
                    (setf in-run nil))
                   ((not in-run)
                    (write-char #\Space collapsed)
                    (vector-push index origins)
                    (setf in-run t))))
    (values (get-output-stream-string collapsed) origins)))

(defun %reanchored-old-text (file-text old-text)
  "The span of FILE-TEXT that OLD-TEXT names when the two differ only in
whitespace: OLD-TEXT without its leading and trailing whitespace, matched with
every run of whitespace standing for any run, exactly once. NIL when OLD-TEXT
occurs in FILE-TEXT as written, or matches no span or more than one."
  (let ((core (string-trim +whitespace-characters+ old-text)))
    (when (and (plusp (length core)) (not (search old-text file-text)))
      (multiple-value-bind (collapsed origins) (%collapse-whitespace file-text)
        (let* ((needle (%collapse-whitespace core))
               (first (search needle collapsed)))
          (when (and first (not (search needle collapsed :start2 (1+ first))))
            (subseq file-text
                    (aref origins first)
                    (1+ (aref origins (+ first (length needle) -1))))))))))

(defun %shared-edge (edge-of old new)
  "NEW without the whitespace EDGE-OF (:leading or :trailing) it shares with
OLD, or NEW itself."
  (let* ((trimmed (if (eq edge-of :leading)
                      (string-left-trim +whitespace-characters+ old)
                      (string-right-trim +whitespace-characters+ old)))
         (edge (if (eq edge-of :leading)
                   (subseq old 0 (- (length old) (length trimmed)))
                   (subseq old (length trimmed)))))
    (cond ((zerop (length edge)) new)
          ((and (eq edge-of :leading) (alexandria:starts-with-subseq edge new))
           (subseq new (length edge)))
          ((and (eq edge-of :trailing) (alexandria:ends-with-subseq edge new))
           (subseq new 0 (- (length new) (length edge))))
          (t new))))

(defun %reanchor-patch (env tool-name arguments)
  "(values ARGUMENTS CHANGES) for a lisp-patch-form call. cl-mcp matches
old_text exactly, and a model copying a form often gets the indentation of its
continuation lines wrong (2026-11-29 Phase 2 pilot: 13 refusals, one run parked
after four in a row on the right form). When old_text differs from the file
only in whitespace (%REANCHORED-OLD-TEXT), it is replaced by the file's own
text, and new_text loses the whitespace at either edge it shares with the
old_text written. CHANGES (NIL when nothing changed; ARGUMENTS is then
returned EQ) records the rewrite."
  (let ((old (gethash "old_text" arguments))
        (new (gethash "new_text" arguments))
        (path (gethash "file_path" arguments)))
    (when (and (string= tool-name "lisp-patch-form") (stringp old) (stringp new) (stringp path))
      (let* ((file (%resolve-under path (environment-project-root env)))
             (text (and (uiop:absolute-pathname-p file)
                        (handler-case (uiop:read-file-string file)
                          (file-error () nil))))
             (anchored (and text (%reanchored-old-text text old))))
        (when anchored
          (let ((copy (alexandria:copy-hash-table arguments))
                (changes (make-hash-table :test #'equal))
                (trimmed (%shared-edge :trailing old (%shared-edge :leading old new))))
            (setf (gethash "old_text" copy) anchored
                  (gethash "old_text" changes) "re-anchored on the file's text (whitespace differed)")
            (unless (string= trimmed new)
              (setf (gethash "new_text" copy) trimmed
                    (gethash "new_text" changes) "whitespace shared with old_text's edges dropped"))
            (return-from %reanchor-patch (values copy changes))))))
    (values arguments nil)))

(alexandria:define-constant +rerooted-read-tools+
    '("fs-read-file" "fs-list-directory" "lisp-read-file" "clgrep-search"
      "lisp-check-parens" "lisp-macroexpand")
  :test #'equal
  :documentation
  "The read-only tools whose path argument %REROOT-PATH may rewrite. A write's
target is left as written: a rewritten one could be another file (the
2026-11-30 P2c runs sent 6 of their 480 missing paths to a patch tool).")

(defun %path-components (path root)
  "The components of PATH (a string) below ROOT (a directory pathname): of the
part after ROOT when PATH is absolute and under it, else of PATH as written.
Empty and \".\" components are dropped. NIL when a component is \"..\"."
  (let* ((root-namestring (uiop:native-namestring root))
         (below (if (uiop:string-prefix-p root-namestring path)
                    (subseq path (length root-namestring))
                    path))
         (components (remove-if (lambda (component)
                                  (member component '("" ".") :test #'string=))
                                (uiop:split-string below :separator "/"))))
    (unless (member ".." components :test #'string=)
      components)))

(defun %existing-under-p (root components)
  "True when COMPONENTS, joined with / below ROOT, name a file or directory."
  (and components
       (probe-file (merge-pathnames
                    (uiop:parse-native-namestring (format nil "~{~A~^/~}" components))
                    root))
       t))

(defun %rerooted-path (path root)
  "The path below ROOT (a directory pathname) that PATH was meant to name, when
PATH itself names nothing there: relative, with / separators, and \".\" for
ROOT itself. Else NIL.
- A leading component that names a system defined at ROOT (NAME.asd) goes. In a
  package-inferred system the package cl-spec/src/x lives in src/x.lisp:
  cl-spec is no directory, and a bare cl-spec is the root.
- Else PATH's longest tail of two or more components that exists below ROOT:
  /artifact/tests/x.lisp is tests/x.lisp. One component is not enough of a tail,
  as a bare file or directory name can match the wrong one."
  (let ((components (%path-components path root)))
    (when (and components (not (%existing-under-p root components)))
      (flet ((joined (parts) (format nil "~{~A~^/~}" parts)))
        (or (when (%existing-under-p root (list (format nil "~A.asd" (first components))))
              (let ((rest (rest components)))
                (cond ((null rest) ".")
                      ((%existing-under-p root rest) (joined rest)))))
            (loop for tail on (rest components)
                  when (and (rest tail) (%existing-under-p root tail))
                    return (joined tail)))))))

(defun %reroot-path (env tool-name arguments)
  "(values ARGUMENTS CHANGES) for a read-only tool's call whose path names
nothing under ENV's project root but was meant to name something there
(%REROOTED-PATH): the path is rewritten to that one. Tasks name their tests by
package (cl-spec/tests/x-test::...), and models wrote the package as a path or
put an invented root in front of a real one (2026-11-30 P2c: 480 of
Ornith-1.5's 2015 calls named nothing, 33 of Qwen3.8's 2067). CHANGES (NIL when
nothing changed; ARGUMENTS is then returned EQ) records the rewrite."
  (let ((root (environment-project-root env))
        (path (gethash "path" arguments)))
    (when (and root (stringp path)
               (member tool-name +rerooted-read-tools+ :test #'string=))
      (let ((rerooted (%rerooted-path path (uiop:ensure-directory-pathname root))))
        (when rerooted
          (let ((copy (alexandria:copy-hash-table arguments))
                (changes (make-hash-table :test #'equal)))
            (setf (gethash "path" copy) rerooted
                  (gethash "path" changes)
                  (format nil "~A -> ~A (it named nothing under the project root)"
                          path rerooted))
            (return-from %reroot-path (values copy changes))))))
    (values arguments nil)))

(defun %spawn-command (command tool-groups)
  "COMMAND with cl-mcp's opt-in TOOL-GROUPS enabled through the environment
the server (and its pool workers) inherit."
  (if tool-groups
      (list* "env" (format nil "MCP_ENABLE_TOOL_GROUPS=~{~A~^,~}" tool-groups) command)
      command))

(defun %resolve-under (path root)
  "PATH (a string) as the pathname a write to it lands on when no symlink is on
the way: against ROOT when it is relative, with each . dropped, each .. taking
away the name before it, and a .. at / staying at /, as POSIX resolves it.
cl-mcp resolves all three before it writes, so the guards must judge
src/../tests/x.lisp as tests/x.lisp, ./src/x.lisp as src/x.lisp, and, under the
root /p/, ../../../p/tests/x.lisp as /p/tests/x.lisp however many .. climb past
/ (PR #14 review and re-review). NIL when where PATH lands is not known here:
PATH is relative, ROOT is NIL, and a .. climbs above where PATH starts or PATH
names nothing (\"\", \".\")."
  (let* ((full (if (and root (not (uiop:string-prefix-p "/" path)))
                   (concatenate 'string
                                (uiop:native-namestring (uiop:ensure-directory-pathname root))
                                path)
                   path))
         (absolute (uiop:string-prefix-p "/" full))
         (names '()))
    (dolist (name (uiop:split-string full :separator "/"))
      (cond ((member name '("" ".") :test #'string=))
            ((string/= name "..") (push name names))
            (names (pop names))
            (absolute)                  ; .. at / stays at /
            (t (return-from %resolve-under nil))))
    (when (or absolute names)
      (uiop:parse-native-namestring
       (format nil "~:[~;/~]~{~A~^/~}~:[~;/~]"
               absolute (reverse names) (and names (uiop:string-suffix-p full "/")))))))

(defun %protected-target (env tool-name arguments)
  "(PATH . PROTECTED-DIRECTORY) when TOOL-NAME is a patch tool whose target
path lies under one of ENV's protected directories and is none of its exempt
files, else NIL. A target %RESOLVE-UNDER cannot place (a relative path that
climbs above its start, with no project root) might land under any of them, so
it is refused too: (PATH . PROTECTED-DIRECTORIES), the list of them."
  (when (and (environment-protected-paths env)
             (member tool-name +patch-tool-names+ :test #'string=))
    (let ((path (or (gethash "file_path" arguments) (gethash "path" arguments)))
          (root (environment-project-root env)))
      (when (stringp path)
        (let ((target (%resolve-under path root)))
          (cond ((null target) (cons path (environment-protected-paths env)))
                ((some (lambda (exempt)
                         (uiop:pathname-equal target (%resolve-under exempt root)))
                       (environment-exempt-paths env))
                 nil)
                (t
                 (loop for protected in (environment-protected-paths env)
                       for directory = (%resolve-under protected root)
                       when (and directory
                                 (uiop:subpathp target
                                                (uiop:ensure-directory-pathname directory)))
                         return (cons path protected)))))))))

(defun %segment-match-p (pattern segment)
  "True when one path SEGMENT matches PATTERN, where * is any run of characters
and ? is one."
  (let ((plen (length pattern)) (slen (length segment)))
    (labels ((match (p s)
               (cond ((= p plen) (= s slen))
                     ((char= #\* (char pattern p))
                      (loop for next from s to slen thereis (match (1+ p) next)))
                     ((= s slen) nil)
                     ((or (char= #\? (char pattern p)) (char= (char pattern p) (char segment s)))
                      (match (1+ p) (1+ s)))
                     (t nil))))
      (match 0 0))))

(defun %glob-match-p (glob relative)
  "True when RELATIVE (a path under the project, with / separators) matches
GLOB: ** stands for any number of directories, a trailing / for everything
under that directory."
  (let ((patterns (uiop:split-string (if (and (plusp (length glob))
                                              (char= #\/ (char glob (1- (length glob)))))
                                         (concatenate 'string glob "**")
                                         glob)
                                     :separator "/"))
        (segments (uiop:split-string relative :separator "/")))
    (labels ((match (patterns segments)
               (cond ((null patterns) (null segments))
                     ((string= "**" (first patterns))
                      ;; ** takes none, one, ... or all of the remaining segments
                      (loop for tail = segments then (rest tail)
                            thereis (match (rest patterns) tail)
                            while tail))
                     ((null segments) nil)
                     ((%segment-match-p (first patterns) (first segments))
                      (match (rest patterns) (rest segments)))
                     (t nil))))
      (match patterns segments))))

(defun %out-of-scope-target (env tool-name arguments)
  "The target path when TOOL-NAME is a patch tool writing outside every glob of
ENV's allowed paths, else NIL (also when ENV allows every path)."
  (when (and (environment-allowed-paths env)
             (member tool-name +patch-tool-names+ :test #'string=))
    (let ((path (or (gethash "file_path" arguments) (gethash "path" arguments))))
      (when (stringp path)
        (let* ((root (%resolve-under "" (environment-project-root env)))
               (target (%resolve-under path root))
               (relative (and target root (uiop:subpathp target root)
                              (uiop:native-namestring (uiop:enough-pathname target root)))))
          (unless (and relative
                       (some (lambda (glob) (%glob-match-p glob relative))
                             (environment-allowed-paths env)))
            path))))))

(defun %first-form-start (text)
  "Index of the first character of TEXT outside whitespace and ; comments."
  (let ((index 0)
        (length (length text)))
    (loop
      (cond ((>= index length) (return index))
            ((member (char text index) '(#\Space #\Tab #\Newline #\Return #\Page))
             (incf index))
            ((char= (char text index) #\;)
             (let ((newline (position #\Newline text :start index)))
               (setf index (if newline (1+ newline) length))))
            (t (return index))))))

(defun %head-operator (text)
  "The operator of the first form in TEXT, lower-cased and without a package
qualifier, or NIL when TEXT does not start with a list."
  (let ((start (%first-form-start text)))
    (when (and (< start (length text)) (char= (char text start) #\())
      (let* ((token-start (1+ start))
             (token-end (or (position-if (lambda (c)
                                           (member c '(#\Space #\Tab #\Newline #\Return
                                                       #\( #\) #\")))
                                         text :start token-start)
                            (length text)))
             (token (string-downcase (subseq text token-start token-end)))
             (colon (position #\: token :from-end t)))
        (if colon (subseq token (1+ colon)) token)))))

(defun %body-only-replace (tool-name arguments)
  "Refusal reason when ARGUMENTS ask lisp-edit-form to REPLACE a definition
with content that is not a definition of the same kind — typically a bare
body — else NIL. cl-mcp accepts such a call and puts the content in place of
the whole definition, so the definition vanishes from the file while the
image keeps the old one (2026-11-29 S2 sweep). A rename (another name, same
kind of definition) is allowed."
  (when (string= tool-name "lisp-edit-form")
    (let ((operation (gethash "operation" arguments))
          (form-type (gethash "form_type" arguments))
          (content (gethash "content" arguments)))
      (when (and (equal operation "replace") (stringp form-type) (stringp content)
                 (uiop:string-prefix-p "def" (string-downcase form-type)))
        (let ((head (%head-operator content))
              (wanted (let ((type (string-downcase form-type)))
                        (subseq type (1+ (or (position #\: type :from-end t) -1))))))
          (unless (equal head wanted)
            (format nil "content must be the complete (~A ~A ...) form: a replace puts ~
content in place of the whole definition, and this content ~:[is not a form~;~:*starts ~
with (~A ...)~]" wanted (gethash "form_name" arguments) head)))))))

(defun make-cl-mcp-environment (&key client command
                                     (condition :runtime-native)
                                     rules event-log
                                     (request-timeout 60)
                                     tool-groups project-root protected-paths
                                     exempt-paths allowed-paths cleanup)
  "Build a CL-MCP-ENVIRONMENT.

CLIENT, when supplied, is an already-constructed MCP-CLIENT (tests
inject a scripted transport this way); otherwise a cl-mcp subprocess is
spawned over stdio with COMMAND / REQUEST-TIMEOUT. Runs the MCP
initialize handshake and tools/list, then restricts the action space to
CONDITION's built-in rules — or explicit RULES, e.g. a policy pack's
:tool-policies entry. EVENT-LOG, when supplied, receives
:action/:observation events for every PERFORM-ACTION. TOOL-GROUPS names
cl-mcp's opt-in tool groups to enable in the spawned server (\"cl-spec\" for
the contract tools). PROTECTED-PATHS lists directories (relative to
PROJECT-ROOT, or absolute) that patch tools are refused under, before
dispatch, but for the files of EXEMPT-PATHS (a tdd mission's test file);
ALLOWED-PATHS, globs relative to PROJECT-ROOT, are the only places patch tools
may write when given (a mission spec's scope). CLEANUP, a
function of no arguments, runs once when the environment is closed, after its
client — and at once, after the client is closed, when the server does not
get through the handshake (a sandbox's container must not outlive either)."
  (let ((client (or client (make-stdio-mcp-client
                            :command (%spawn-command
                                      (or command *default-stdio-command*)
                                      tool-groups)
                            :request-timeout request-timeout)))
        (environment nil))
    (unwind-protect
         (progn
           (initialize-mcp client)
           (let* ((tools (coerce (list-tools client) 'list))
                  (space (make-action-space
                          condition
                          :rules rules
                          :available-tools (mapcar #'%tool-descriptor-name tools))))
             (setf environment (make-instance 'cl-mcp-environment
                                              :client client
                                              :space space
                                              :tools tools
                                              :event-log event-log
                                              :project-root project-root
                                              :protected-paths protected-paths
                                              :exempt-paths exempt-paths
                                              :allowed-paths allowed-paths
                                              :cleanup cleanup))))
      (unless environment
        (unwind-protect (close-mcp-client client)
          (when cleanup (funcall cleanup)))))))

(defmethod environment-action-space ((env cl-mcp-environment))
  (remove-if-not (lambda (descriptor)
                   (action-allowed-p (environment-space env)
                                     (%tool-descriptor-name descriptor)))
                 (environment-tools env)))

(defun %emit (env type payload)
  (let ((log (environment-event-log env)))
    (when log (emit-event log type payload))))

(defun %write-refusal (env tool-name arguments)
  "Why a patch tool's call must not reach cl-mcp, or NIL: a write under a
protected path or outside the mission's scope, or a body-only replace that would
destroy a definition."
  (let ((protected (%protected-target env tool-name arguments))
        (outside (%out-of-scope-target env tool-name arguments)))
    (cond ((and protected (listp (cdr protected)))
           (format nil "~S cannot be placed without a project root (it climbs above where ~
it starts, or names nothing), so it may be under a protected path (~{~A~^, ~}): the files ~
this mission is judged by are frozen" (car protected) (cdr protected)))
          (protected
           (format nil "~A is under a protected path (~A): the files this mission ~
is judged by are frozen" (car protected) (cdr protected)))
          (outside
           (format nil "~A is outside this mission's scope (~{~A~^, ~}): edit only the ~
files it allows" outside (environment-allowed-paths env)))
          (t (%body-only-replace tool-name arguments)))))

(defun %prepared-arguments (env tool-name arguments)
  "(values WIRE-ARGUMENTS CHANGES): ARGUMENTS after each rewrite made before
dispatch, in order: the JSON types the tool's schema declares, a read's path
re-rooted, a patch's old_text re-anchored. CHANGES is one hash-table of what
they changed, NIL when nothing changed."
  (let ((changes nil))
    (flet ((note (more)
             (when more
               (if changes
                   (maphash (lambda (key change) (setf (gethash key changes) change)) more)
                   (setf changes more)))))
      (multiple-value-bind (typed retyped)
          (%normalize-wire-arguments arguments (%tool-property-types env tool-name))
        (note retyped)
        (multiple-value-bind (rerooted moved) (%reroot-path env tool-name typed)
          (note moved)
          (multiple-value-bind (anchored reanchored) (%reanchor-patch env tool-name rerooted)
            (note reanchored)
            (values anchored changes)))))))

(defmethod perform-action ((env cl-mcp-environment) tool-name arguments)
  (check-type tool-name string)
  (check-type arguments hash-table)
  (let ((space (environment-space env)))
    ;; A tool outside the action space is a policy violation: refused with no
    ;; event, as it never was an action.
    (unless (action-allowed-p space tool-name)
      (error 'action-not-allowed
             :tool tool-name
             :mode (action-space-mode space)))
    (multiple-value-bind (stripped dropped) (%strip-harness-owned arguments)
      (multiple-value-bind (wire normalized) (%prepared-arguments env tool-name stripped)
        (setf arguments wire)
        (%emit env :action (let ((payload (alexandria:plist-hash-table
                                           (list "tool" tool-name "arguments" arguments)
                                           :test #'equal)))
                             (when dropped
                               (setf (gethash "dropped_arguments" payload) dropped))
                             (when normalized
                               (setf (gethash "normalized_arguments" payload) normalized))
                             payload))))
    ;; A refused write IS an attempted patch that failed: recorded as an
    ;; error observation, so the governor counts it (a model repeating it
    ;; stalls and is parked or demoted) and the log shows the attempt.
    (let ((refusal (%write-refusal env tool-name arguments)))
      (when refusal
        (%emit env :observation (alexandria:plist-hash-table
                                 (list "tool" tool-name "error" refusal "refused" t)
                                 :test #'equal))
        (error 'action-not-allowed :tool tool-name :mode (action-space-mode space)
                                   :reason refusal))))
  (handler-case
      (let ((result (call-tool (environment-client env)
                               tool-name arguments)))
        (%emit env :observation (alexandria:plist-hash-table
                                 (list "tool" tool-name "result" result)
                                 :test #'equal))
        result)
    (mcp-error (e)
      (%emit env :observation (alexandria:plist-hash-table
                               (list "tool" tool-name
                                     "error" (mcp-error-message e))
                               :test #'equal))
      (error e))))

(defmethod environment-close ((env cl-mcp-environment))
  (unwind-protect (close-mcp-client (environment-client env))
    (let ((cleanup (environment-cleanup env)))
      (when cleanup
        (setf (environment-cleanup env) nil)
        (funcall cleanup)))))
