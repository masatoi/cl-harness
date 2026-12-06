;;;; tools/bench/reread-view.lisp — reads that returned an earlier read's text, and the view
;;;; the model had when it asked again.
;;;;
;;;; Offline (no LLM, no cl-mcp): replays each run's events.jsonl through the world model the
;;;; next dials run on (with the bench governor, so the Budget section is there) and, at every
;;;; model call, compiles the view its step prompt carried (COMPILE-CONTEXT, default budget).
;;;; A lisp-read-file / fs-read-file whose result text equals an earlier successful read's in
;;;; the same run is
;;;;   (a) the same request (arguments compared as CANONICAL-ARGUMENTS gives them) while the
;;;;       earlier result was not wholly in the view: beyond the newest +RECENT-LIMIT+ facts,
;;;;       cut by the token budget (wholly or partly), withheld as stale, or superseded;
;;;;   (b) the same request while the earlier result was wholly in the view;
;;;;   (c) a different request that returned the same text.
;;;; Each is also counted by whether it asked with an argument cl-mcp ignores (offset/limit on
;;;; a collapsed Lisp read, a pattern on a raw one) and whether the earlier result was cut at
;;;; the change ledger's capture bound. Used for issue #15 (P3e on Qwen4).
;;;;
;;;;   CLH_REREAD_VIEW_EXPS      experiment ids, separated by spaces
;;;;   CLH_REREAD_VIEW_FIXTURES  optional fixture ids: also report them alone, before the
;;;;                             first edit
;;;;   CLH_BENCH_OUT             the bench directory (default ~/.local/share/cl-harness/bench)
;;;;
;;;;   CLH_REREAD_VIEW_EXPS=p3e-qwen4-json-baseline ros run --load tools/bench/reread-view.lisp
;;;;
;;;; Loaded without CLH_REREAD_VIEW_EXPS (in a REPL), it only defines REPORT.

(require :asdf)

(asdf:load-system "cl-harness")

(defpackage #:clh-reread-view
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/event-log
                #:read-events)
  (:import-from #:cl-harness/src/agent/event
                #:event-payload
                #:event-seq
                #:event-type)
  (:import-from #:cl-harness/src/agent/world-model
                #:make-standard-world-model
                #:update-world-model
                #:world-model-projection)
  (:import-from #:cl-harness/src/agent/context-compiler
                #:%source-fact-lines
                #:%superseded-p
                #:%take
                #:+recent-limit+
                #:compile-context)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:change-ledger
                #:patches
                #:source-fact-content
                #:source-fact-detail
                #:source-fact-file
                #:source-fact-seq
                #:source-fact-stale-p
                #:source-facts)
  (:import-from #:cl-harness/src/agent/governor
                #:governor))

(in-package #:clh-reread-view)

(defparameter *read-tools* '("lisp-read-file" "fs-read-file")
  "The reads counted: the tools whose results the view keeps as source facts' content.")

(defparameter *edit-tools* '("lisp-edit-form" "lisp-patch-form" "fs-write-file")
  "The tools whose first call ends the reading before the first edit.")

(defparameter *withheld-line*
  "    (content withheld — file patched since this read; re-read to refresh)"
  "The line %SOURCE-FACT-LINES renders in place of a stale fact's content.")

(defun bench-directory ()
  "The bench output directory: CLH_BENCH_OUT, else the default."
  (uiop:ensure-directory-pathname
   (or (uiop:getenvp "CLH_BENCH_OUT")
       (merge-pathnames ".local/share/cl-harness/bench/" (user-homedir-pathname)))))

(defun bench-governor ()
  "The governor the guided dial's bench runs under (tools/bench/run-fixture.lisp): its
action budget is what the view's Budget section shows."
  (make-instance 'governor :max-actions 80 :max-consecutive-failed-patches 4
                           :max-consecutive-identical-actions 5))

;;; --- the view at each model call ----------------------------------------------------------

(defstruct (fact-block (:conc-name block-))
  "One source fact as %SOURCE-FACT-LINES renders it: its lines from START (the header) to
END (exclusive), its content as rendered, and whether that content was withheld."
  start end header content withheld-p)

(defun header-line-p (line)
  "True when LINE starts a fact: content lines are indented four spaces, headers are not."
  (alexandria:starts-with-subseq "- " line))

(defun fact-blocks (lines)
  "LINES, as %SOURCE-FACT-LINES renders them, cut into one FACT-BLOCK per fact."
  (let* ((vector (coerce lines 'vector))
         (count (length vector))
         (blocks '()))
    (loop for start from 0 below count
          when (header-line-p (aref vector start))
            do (let* ((end (or (position-if #'header-line-p vector :start (1+ start)) count))
                      (body (coerce (subseq vector (1+ start) end) 'list)))
                 (push (make-fact-block
                        :start start :end end :header (aref vector start)
                        :withheld-p (equal body (list *withheld-line*))
                        :content (format nil "~{~A~^~%~}"
                                         (mapcar (lambda (line)
                                                   (subseq line (min 4 (length line))))
                                                 body)))
                       blocks)))
    (nreverse blocks)))

(defun shown-source-fact-lines (view)
  "How many of the Source facts section's lines VIEW renders: the lines after its title that
start a fact or are indented as content (COMPILE-CONTEXT adds a section's lines in order and
stops at the first that does not fit)."
  (let ((inside nil)
        (count 0))
    (dolist (line (uiop:split-string view :separator '(#\Newline)) count)
      (cond ((string= line "## Source facts") (setf inside t))
            ((not inside))
            ((or (header-line-p line) (alexandria:starts-with-subseq "    " line))
             (incf count))
            (t (return count))))))

(defstruct view-snapshot
  "The view one model call's prompt carried: its text, the Source facts lines before the
budget, how many of them it shows, their FACT-BLOCKs, and the change ledger as it stood."
  view lines shown blocks ledger)

(defun ledger-copy (changes)
  "A change ledger holding CHANGES' patches and source facts as they are now: both lists only
grow at their head, so the copy keeps this moment's state."
  (let ((copy (make-instance 'change-ledger)))
    (setf (patches copy) (patches changes)
          (source-facts copy) (source-facts changes))
    copy))

(defun take-snapshot (world-model)
  "The VIEW-SNAPSHOT of WORLD-MODEL. Signals an error unless the view's Source facts section
is a prefix of the section's lines, the premise SHOWN-SOURCE-FACT-LINES rests on."
  (let* ((changes (world-model-projection world-model :changes))
         (view (compile-context world-model))
         (lines (%source-fact-lines changes))
         (shown (shown-source-fact-lines view))
         (view-lines (uiop:split-string view :separator '(#\Newline)))
         (title (position "## Source facts" view-lines :test #'string=)))
    (when (and title
               (plusp shown)
               (not (equal (subseq view-lines (1+ title) (+ 1 title shown))
                           (subseq lines 0 shown))))
      (error "The view's Source facts are not a prefix of the section's lines."))
    (make-view-snapshot :view view :lines lines :shown shown :blocks (fact-blocks lines)
                        :ledger (ledger-copy changes))))

;;; --- the replay -----------------------------------------------------------------------------

(defstruct read-record
  "One lisp-read-file / fs-read-file call: its 1-based action INDEX, TOOL, ARGUMENTS, result
TEXT, whether it succeeded (OK-P: the change ledger made a source fact of it), that fact's
content (EXCERPT), and the VIEW-SNAPSHOT of the prompt that chose it."
  index tool arguments text ok-p excerpt snapshot)

(defun first-content-text (observation)
  "The first content element's text of OBSERVATION's result, or NIL."
  (let* ((payload (event-payload observation))
         (result (and (hash-table-p payload) (gethash "result" payload)))
         (content (and (hash-table-p result) (gethash "content" result))))
    (and (consp content)
         (hash-table-p (first content))
         (let ((text (gethash "text" (first content))))
           (and (stringp text) text)))))

(defun replay-run (run-directory)
  "Replay RUN-DIRECTORY's events.jsonl. Returns (values READS FIRST-EDIT): each read as a
READ-RECORD, and the 1-based action index of the first edit call, or NIL. A prompt is
compiled from the world model as it stood before the step's first model call (its first
metric event), as the kernel compiled it; a step without one is taken at its decision."
  (let* ((world-model (make-standard-world-model
                       :extra-projections (list :governor (bench-governor))))
         (changes (world-model-projection world-model :changes))
         (snapshot nil)
         (step-snapshot nil)
         (pending nil)
         (index 0)
         (first-edit nil)
         (reads '()))
    (dolist (event (read-events (merge-pathnames "events.jsonl" run-directory)))
      (let ((type (event-type event))
            (payload (event-payload event)))
        (when (and (member type '(:metric :decision)) (null snapshot))
          (setf snapshot (take-snapshot world-model)))
        (when (eq type :decision)
          (setf step-snapshot snapshot))
        (update-world-model world-model event)
        (case type
          (:decision (setf snapshot nil))
          (:action
           (let ((tool (gethash "tool" payload)))
             (incf index)
             (when (and (null first-edit) (member tool *edit-tools* :test #'string=))
               (setf first-edit index))
             (setf pending (when (member tool *read-tools* :test #'string=)
                             (make-read-record :index index :tool tool
                                               :arguments (gethash "arguments" payload)
                                               :snapshot step-snapshot)))))
          (:observation
           (when pending
             (let ((newest (first (source-facts changes))))
               (setf (read-record-text pending) (first-content-text event))
               (when (and newest (eql (source-fact-seq newest) (event-seq event)))
                 (setf (read-record-ok-p pending) t
                       (read-record-excerpt pending) (source-fact-content newest))))
             (push pending reads)
             (setf pending nil))))))
    (values (nreverse reads) first-edit)))

;;; --- comparing requests ---------------------------------------------------------------------

(defun canonical-value (value)
  "VALUE with JSON's true and false (T and NIL once parsed) as :TRUE and :FALSE."
  (case value
    ((t) :true)
    ((nil) :false)
    (t value)))

(defun canonical-path (path sandbox)
  "PATH relative to SANDBOX (a directory namestring) when under it, without a leading ./."
  (let ((path (if (alexandria:starts-with-subseq sandbox path)
                  (subseq path (length sandbox))
                  path)))
    (loop while (alexandria:starts-with-subseq "./" path)
          do (setf path (subseq path 2)))
    path))

(defun canonical-arguments (tool arguments sandbox)
  "ARGUMENTS as an alist sorted by key, so that two requests asking the same are EQUAL: a
key's trailing * dropped (the schema's required mark, copied by the model), a path made
relative to SANDBOX, and a default value left out (collapsed true for lisp-read-file, offset
0, an empty string)."
  (let ((pairs '()))
    (when (hash-table-p arguments)
      (maphash (lambda (key value)
                 (let ((key (string-right-trim "*" key))
                       (value (canonical-value value)))
                   (when (and (member key '("path" "file_path") :test #'string=)
                              (stringp value))
                     (setf value (canonical-path value sandbox)))
                   (unless (or (and (string= tool "lisp-read-file")
                                    (string= key "collapsed")
                                    (eq value :true))
                               (and (string= key "offset") (eql value 0))
                               (and (stringp value) (zerop (length value))))
                     (push (cons key value) pairs))))
               arguments))
    (sort pairs #'string< :key #'car)))

(defun differing-keys (a b)
  "The keys whose values differ between canonical argument alists A and B, sorted."
  (let ((keys (remove-duplicates (append (mapcar #'car a) (mapcar #'car b))
                                 :test #'string=)))
    (sort (remove-if (lambda (key)
                       (equal (assoc key a :test #'string=) (assoc key b :test #'string=)))
                     keys)
          #'string<)))

(defun lisp-file-p (path)
  "True when PATH names a Lisp source, which lisp-read-file collapses."
  (and (stringp path)
       (some (lambda (suffix) (alexandria:ends-with-subseq suffix path :test #'char-equal))
             '(".lisp" ".asd" ".ros"))))

(defun request-shape (tool canonical)
  "How a read with CANONICAL arguments asked. cl-mcp ignores an argument of three shapes:
:WINDOW-ON-OUTLINE and :PATTERN+WINDOW (offset/limit on a collapsed Lisp read) and
:RAW+PATTERN (name_pattern/content_pattern with collapsed false)."
  (flet ((given (key) (assoc key canonical :test #'string=)))
    (let ((window (or (given "offset") (given "limit")))
          (pattern (or (given "name_pattern") (given "content_pattern"))))
      (cond ((string= tool "fs-read-file") (if window :fs-window :fs-whole))
            ((not (lisp-file-p (cdr (given "path")))) :not-lisp)
            ((eq (cdr (given "collapsed")) :false) (if pattern :raw+pattern :raw))
            (pattern (if window :pattern+window :pattern))
            (window :window-on-outline)
            (t :outline)))))

(defun ignored-argument-p (shape)
  "True when SHAPE asks with an argument cl-mcp ignores."
  (and (member shape '(:window-on-outline :pattern+window :raw+pattern)) t))

(defun closest-twin (tool canonical twins sandbox)
  "The read in TWINS whose request is closest to TOOL with CANONICAL arguments: the same tool
first, then the fewest differing keys, then the newest. Returns (values TWIN DIFFERENCES),
DIFFERENCES naming the other tool when it differs, and the differing keys; NIL when the
request is the same."
  (let ((best nil)
        (best-score nil)
        (best-differences nil))
    (dolist (twin twins (values best best-differences))
      (let* ((same-tool-p (string= tool (read-record-tool twin)))
             (keys (differing-keys canonical
                                   (canonical-arguments (read-record-tool twin)
                                                        (read-record-arguments twin)
                                                        sandbox)))
             (score (+ (if same-tool-p 0 100) (length keys))))
        (when (or (null best-score) (< score best-score))
          (setf best twin
                best-score score
                best-differences (if same-tool-p
                                     keys
                                     (cons (format nil "tool ~A" (read-record-tool twin))
                                           keys))))))))

;;; --- what the view showed -------------------------------------------------------------------

(defun fact-key (fact)
  "What %SOURCE-FACT-LINES deduplicates facts on."
  (list (source-fact-file fact) (source-fact-detail fact) (source-fact-content fact)))

(defun considered-facts (ledger)
  "LEDGER's facts as %SOURCE-FACT-LINES considers them before it takes the newest
+RECENT-LIMIT+: stale facts a newer read of their file supersedes dropped, duplicates
removed, newest first."
  (let ((all (source-facts ledger)))
    (remove-duplicates (remove-if (lambda (fact)
                                    (and (source-fact-stale-p fact ledger)
                                         (%superseded-p fact all)))
                                  all)
                       :key #'fact-key :test #'equal :from-end t)))

(defun visibility (excerpts snapshot)
  "How SNAPSHOT's view rendered the best-shown fact whose content is one of EXCERPTS: :FULL,
:PARTIAL (its header and part of its content), :CUT (the token budget dropped it) or
:ABSENT (the section does not hold it)."
  (let ((matches (remove-if-not (lambda (block)
                                  (member (block-content block) excerpts :test #'string=))
                                (view-snapshot-blocks snapshot)))
        (shown (view-snapshot-shown snapshot)))
    (cond ((null matches) :absent)
          ((some (lambda (block) (<= (block-end block) shown)) matches) :full)
          ((some (lambda (block) (< (block-start block) shown)) matches) :partial)
          (t :cut))))

(defun absence-reason (excerpts ledger)
  "Why the section holds no fact whose content is one of EXCERPTS: :BEYOND-LIMIT (not among
the newest +RECENT-LIMIT+ distinct facts), :WITHHELD (among them but stale, its content
withheld), :SUPERSEDED (stale, and a newer read of its file exists) or :NO-FACT."
  (let* ((considered (considered-facts ledger))
         (newest (%take +recent-limit+ considered))
         (matching (remove-if-not (lambda (fact)
                                    (member (source-fact-content fact) excerpts :test #'equal))
                                  (source-facts ledger))))
    (flet ((among (facts fact)
             (member (fact-key fact) facts :key #'fact-key :test #'equal)))
      (cond ((null matching) :no-fact)
            ((some (lambda (fact) (among newest fact)) matching)
             (if (some (lambda (fact)
                         (and (among newest fact) (source-fact-stale-p fact ledger)))
                       matching)
                 :withheld
                 (error "A fact among the newest ~D is missing from the view." +recent-limit+)))
            ((some (lambda (fact) (among considered fact)) matching) :beyond-limit)
            (t :superseded)))))

(defun fact-rank (excerpts ledger)
  "The 1-based rank, newest first among the facts the view considers, of the newest one
whose content is one of EXCERPTS, or NIL."
  (let ((position (position-if (lambda (fact)
                                 (member (source-fact-content fact) excerpts :test #'equal))
                               (considered-facts ledger))))
    (and position (1+ position))))

;;; --- classification -------------------------------------------------------------------------

(defun classify-reads (reads sandbox)
  "A plist for each successful read in READS whose result text equals an earlier successful
read's (its twins): :CATEGORY :A, :B or :C (see the header), :VISIBILITY, :REASON (when
absent), :RANK (of the twins' newest fact among those the view considered), :DIFFER (for
:C, what changed against the closest twin), :SHAPE, :TRUNCATED (a twin was cut at capture)
and :INDEX."
  (let ((earlier '())
        (rows '()))
    (dolist (read reads (nreverse rows))
      (when (read-record-ok-p read)
        (let ((twins (remove-if-not (lambda (twin)
                                      (equal (read-record-text twin) (read-record-text read)))
                                    earlier)))
          (when twins
            (let* ((tool (read-record-tool read))
                   (canonical (canonical-arguments tool (read-record-arguments read) sandbox))
                   (differences (nth-value 1 (closest-twin tool canonical twins sandbox)))
                   (excerpts (remove-duplicates (remove nil (mapcar #'read-record-excerpt twins))
                                                :test #'string=))
                   (snapshot (read-record-snapshot read))
                   (ledger (view-snapshot-ledger snapshot))
                   (visibility (visibility excerpts snapshot)))
              (push (list :index (read-record-index read)
                          :category (cond (differences :c)
                                          ((eq visibility :full) :b)
                                          (t :a))
                          :visibility visibility
                          :reason (and (eq visibility :absent)
                                       (absence-reason excerpts ledger))
                          :rank (fact-rank excerpts ledger)
                          :differ differences
                          :shape (request-shape tool canonical)
                          :truncated (and (some (lambda (excerpt)
                                                  (search "…[truncated:" excerpt))
                                                excerpts)
                                          t))
                    rows))))
        (push read earlier)))))

(defun experiment-rows (experiment)
  "Replay EXPERIMENT's runs. Returns (values ROWS TOTALS): a CLASSIFY-READS plist for each
identical read, with :FIXTURE and :BEFORE (it came before the run's first edit), and a plist
of :RUNS, :READS and :OK."
  (let ((rows '())
        (runs 0)
        (read-count 0)
        (ok-count 0))
    (dolist (run-directory (directory (merge-pathnames (format nil "~A/runs/*/" experiment)
                                                       (bench-directory))))
      (when (probe-file (merge-pathnames "events.jsonl" run-directory))
        (multiple-value-bind (reads first-edit) (replay-run run-directory)
          (let* ((run (car (last (pathname-directory run-directory))))
                 (fixture (subseq run 0 (search "-r" run :from-end t)))
                 (sandbox (namestring (merge-pathnames "sandbox/" run-directory))))
            (incf runs)
            (incf read-count (length reads))
            (incf ok-count (count-if #'read-record-ok-p reads))
            (dolist (row (classify-reads reads sandbox))
              (push (list* :fixture fixture
                           :before (or (null first-edit) (< (getf row :index) first-edit))
                           row)
                    rows))))))
    (values (nreverse rows) (list :runs runs :reads read-count :ok ok-count))))

;;; --- the report -----------------------------------------------------------------------------

(defun rows-where (rows key value)
  "The ROWS whose KEY is EQUAL to VALUE."
  (remove-if-not (lambda (row) (equal value (getf row key))) rows))

(defun tally (rows key)
  "An alist of (VALUE . COUNT) over ROWS' KEY values, most frequent first."
  (let ((table (make-hash-table :test #'equal)))
    (dolist (row rows)
      (incf (gethash (getf row key) table 0)))
    (sort (alexandria:hash-table-alist table) #'> :key #'cdr)))

(defun rank-band (rank)
  "RANK as the band the report counts it in."
  (cond ((null rank) "none")
        ((<= rank 7) (princ-to-string rank))
        ((<= rank 10) "8-10")
        (t "over 10")))

(defun print-breakdown (label rows)
  "Print ROWS, identical reads, by category under LABEL."
  (let ((a (rows-where rows :category :a))
        (b (rows-where rows :category :b))
        (c (rows-where rows :category :c))
        (ignored (remove-if-not (lambda (row) (ignored-argument-p (getf row :shape))) rows)))
    (flet ((honored (rows)
             (remove-if (lambda (row) (ignored-argument-p (getf row :shape))) rows))
           (in (category rows)
             (count category rows :key (lambda (row) (getf row :category)))))
      (format t "~%   ~A: ~D = (a) ~D + (b) ~D + (c) ~D~%"
              label (length rows) (length a) (length b) (length c))
      (format t "     (a) the same request, the earlier result not wholly in the view: beyond ~
the ~D newest facts ~D, dropped by the token budget ~D, partly shown ~D, withheld ~D, ~
superseded ~D~%"
              +recent-limit+ (length (rows-where a :reason :beyond-limit))
              (length (rows-where a :visibility :cut))
              (length (rows-where a :visibility :partial))
              (length (rows-where a :reason :withheld))
              (length (rows-where a :reason :superseded)))
      (format t "         beyond the newest, the earlier result's rank:~{ ~A ~D~^,~}~%"
              (loop for (band . n) in (tally (mapcar (lambda (row)
                                                        (list :band (rank-band (getf row :rank))))
                                                      (rows-where a :reason :beyond-limit))
                                              :band)
                    collect band
                    collect n))
      (format t "     (b) the same request, the earlier result wholly in the view: ~D of them ~
cut at capture~%"
              (length (rows-where b :truncated t)))
      (format t "     (c) a different request, what changed:~{ ~A ~D~^,~}~%"
              (loop for (keys . n) in (tally c :differ)
                    collect (format nil "~{~A~^+~}" keys)
                    collect n))
      (format t "     asked with an argument cl-mcp ignores: ~D (a ~D, b ~D, c ~D); by shape:~
~{ ~(~A~) ~D~^,~}~%"
              (length ignored) (in :a ignored) (in :b ignored) (in :c ignored)
              (loop for (shape . n) in (tally ignored :shape)
                    collect shape
                    collect n))
      (format t "     every argument honored: (a) ~D, (b) ~D (~D of them not cut at capture), ~
(c) ~D~%"
              (length (honored a)) (length (honored b))
              (count-if-not (lambda (row) (getf row :truncated)) (honored b))
              (length (honored c))))))

(defun report (experiment &key fixtures)
  "Print EXPERIMENT's identical reads: in all runs, before each run's first edit, for
FIXTURES before the first edit when given, and per fixture before the first edit."
  (multiple-value-bind (rows totals) (experiment-rows experiment)
    (let ((before (remove-if-not (lambda (row) (getf row :before)) rows)))
      (format t "== ~A: ~D runs; ~D lisp-read-file + fs-read-file calls, ~D succeeded; ~D ~
returned the text of an earlier successful read~%"
              experiment (getf totals :runs) (getf totals :reads) (getf totals :ok)
              (length rows))
      (print-breakdown "all reads" rows)
      (print-breakdown "before the first edit" before)
      (when fixtures
        (print-breakdown (format nil "~{~A~^ ~}, before the first edit" fixtures)
                         (remove-if-not (lambda (row)
                                          (member (getf row :fixture) fixtures :test #'string=))
                                        before)))
      (format t "~%   per fixture, before the first edit: identical (a b c)~%")
      (dolist (fixture (sort (remove-duplicates (mapcar (lambda (row) (getf row :fixture)) rows)
                                                :test #'string=)
                             #'string<))
        (let ((mine (rows-where before :fixture fixture)))
          (format t "     ~22A ~4D (~D ~D ~D)~%" fixture (length mine)
                  (length (rows-where mine :category :a))
                  (length (rows-where mine :category :b))
                  (length (rows-where mine :category :c))))))))

(defun words (variable)
  "The non-empty words of environment VARIABLE's value."
  (remove "" (uiop:split-string (or (uiop:getenvp variable) "") :separator " ")
          :test #'string=))

(defun main ()
  "Report each experiment CLH_REREAD_VIEW_EXPS names."
  (dolist (experiment (words "CLH_REREAD_VIEW_EXPS"))
    (report experiment :fixtures (words "CLH_REREAD_VIEW_FIXTURES"))))

(when (uiop:getenvp "CLH_REREAD_VIEW_EXPS")
  (main)
  (uiop:quit 0))
