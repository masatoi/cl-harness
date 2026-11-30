;;;; src/agent/change-ledger.lisp
;;;;
;;;; Patch context (§3.8) and source context (§3.5): every patch
;;;; attempt (including failures), and which files/forms were read.
;;;; Source facts go stale when a later successful patch touches the
;;;; same file (§9, annotate-not-filter).

(defpackage #:cl-harness/src/agent/change-ledger
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/projection
                #:projection
                #:apply-interaction
                #:interaction-tool
                #:interaction-succeeded-p
                #:interaction-observation-seq
                #:argument-string
                #:result-text
                #:+patch-tool-names+)
  (:export #:change-ledger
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
           #:source-fact-stale-p))

(in-package #:cl-harness/src/agent/change-ledger)

(alexandria:define-constant +read-tool-names+
    '("lisp-read-file" "fs-read-file" "clgrep-search"
      "fs-list-directory" "fs-get-project-info")
  :test #'equal
  :documentation "Tools whose successful use establishes a source fact.
Includes layout discovery (fs-list-directory / fs-get-project-info):
without them the view carries no memory of the project structure and a
blind LLM policy re-lists and re-roots forever (guided 0/12,
2026-07-12).")

(defstruct (patch-entry (:conc-name patch-entry-))
  file form-type form-name operation content ok-p seq)

(defstruct (source-fact (:conc-name source-fact-))
  ;; CONTENT is a bounded excerpt of what the read returned — without
  ;; it the agent's view only says THAT a file was read, and an
  ;; LLM-driven policy loops re-reading it (guided live run,
  ;; 2026-06-13).
  file detail content seq)

(defclass change-ledger (projection)
  ((patches :initform nil :accessor patches
            :documentation "PATCH-ENTRY structs, newest first. Failed
attempts are recorded too (ok-p NIL) — patch oscillation is a signal.")
   (source-facts :initform nil :accessor source-facts
                 :documentation "SOURCE-FACT structs, newest first."))
  (:documentation "Source (§3.5) + patch (§3.8) context."))

(defun %interaction-file (interaction)
  (or (argument-string interaction "file_path")
      (argument-string interaction "path")))

(defconstant +source-fact-content-limit+ 8000
  "Capture bound (chars) for a source fact's content excerpt. A fixture-sized
file is kept whole: at 480 the excerpt stopped before the buggy form and the
agent re-read the same file until the governor parked it (S3 guided,
2026-11-29: 7 of the 14 identical-action parks). A longer read keeps its
head and says how to read the rest; the view's token budget still bounds
what is rendered (newest facts first).")

(defun %outline-summary (line)
  "LINE cut to its line number, operator and name when it is the one-line summary
of a collapsed top-level form in a lisp-read-file outline (\"  98: (defparameter
*base-size* 10 ... ;; doc\" becomes \"  98: (defparameter *base-size* ...)\");
any other LINE (a line of an expanded form) as it is."
  (let ((colon (search ": (" line))
        (marker (or (search " ...)" line) (search " ... ;;" line))))
    (if (and colon marker (< colon marker)
             (find-if #'digit-char-p line :end colon)
             (every (lambda (char) (or (digit-char-p char) (char= char #\Space)))
                    (subseq line 0 colon)))
        (let* ((start (+ colon 3))
               (operator-end (position #\Space line :start start))
               (name-start (and operator-end
                                (position #\Space line :start operator-end :test-not #'char=)))
               (name-end (and name-start
                              (if (char= #\( (char line name-start))
                                  ;; (defun (setf name) ...)
                                  (let ((close (position #\) line :start name-start)))
                                    (and close (1+ close)))
                                  (position-if (lambda (char) (member char '(#\Space #\( #\))))
                                               line :start name-start)))))
          (if (and name-end (<= name-end marker))
              (format nil "~A: (~A ~A ...)" (subseq line 0 colon)
                      (subseq line start operator-end) (subseq line name-start name-end))
              line))
        line)))

(defun %shorten-outline (text)
  "TEXT, a lisp-read-file result, with each collapsed form's summary line cut to
its line number, operator and name (%OUTLINE-SUMMARY); expanded forms stay
whole."
  (format nil "~{~A~^~%~}"
          (mapcar #'%outline-summary (uiop:split-string text :separator '(#\Newline)))))

(defun %result-excerpt (interaction)
  "Excerpt of INTERACTION's result content text, or NIL: the whole text up
to +SOURCE-FACT-CONTENT-LIMIT+ chars, else its head and a marker naming the
size and how to read the rest. (RESULT-TEXT's own default 200-char limit once
capped every fact silently — blind-guided re-read loop, 2026-07-12.)

A lisp-read-file result over the limit first has its outline shortened
(%SHORTEN-OUTLINE): with a name_pattern it is the file's whole collapsed outline
with the matching forms expanded in place, and on a large file the outline alone
passed the limit, so the asked-for form was cut (P2c, 2026-11-30: the runs that
never edited read such files again and again)."
  (let ((text (result-text interaction :limit array-dimension-limit)))
    (when (and (stringp text) (plusp (length text)))
      (let ((text (if (and (> (length text) +source-fact-content-limit+)
                           (equal "lisp-read-file" (interaction-tool interaction)))
                      (%shorten-outline text)
                      text)))
        (if (<= (length text) +source-fact-content-limit+)
            text
            (format nil "~A …[truncated: ~D of ~D chars shown; read one form with ~
lisp-read-file name_pattern, or the rest with fs-read-file offset ~D]"
                    (subseq text 0 +source-fact-content-limit+)
                    +source-fact-content-limit+ (length text) +source-fact-content-limit+))))))

(defmethod apply-interaction ((ledger change-ledger) interaction)
  (let ((tool (interaction-tool interaction)))
    (cond
      ((member tool +patch-tool-names+ :test #'string=)
       (push (make-patch-entry
              :file (%interaction-file interaction)
              :form-type (argument-string interaction "form_type")
              :form-name (argument-string interaction "form_name")
              :operation (or (argument-string interaction "operation") tool)
              :content (or (argument-string interaction "content")
                           (argument-string interaction "new_text"))
              :ok-p (interaction-succeeded-p interaction)
              :seq (interaction-observation-seq interaction))
             (patches ledger)))
      ((and (interaction-succeeded-p interaction)
            (member tool +read-tool-names+ :test #'string=))
       (let ((file (%interaction-file interaction)))
         (push (make-source-fact
                :file file
                ;; A file-less, pattern-less read (fs-get-project-info)
                ;; is labelled by its tool name so the view entry is
                ;; not an anonymous "(search)".
                :detail (or (argument-string interaction "name_pattern")
                            (argument-string interaction "pattern")
                            (and (null file) tool))
                :content (%result-excerpt interaction)
                :seq (interaction-observation-seq interaction))
               (source-facts ledger))))))
  ledger)

(defun source-fact-stale-p (fact ledger)
  "True when a later successful patch touched FACT's file (§9).
Render-time predicate (annotate, don't filter)."
  (let ((file (source-fact-file fact)))
    (and file
         (some (lambda (patch)
                 (and (patch-entry-ok-p patch)
                      (equal file (patch-entry-file patch))
                      (> (patch-entry-seq patch) (source-fact-seq fact))))
               (patches ledger))
         t)))
