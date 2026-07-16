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

(defconstant +source-fact-content-limit+ 480
  "Capture bound for a source fact's content excerpt. Keeps the
ledger (and every later context view) within budget even for large
reads.")

(defun %result-excerpt (interaction)
  "Bounded excerpt of INTERACTION's result content text, or NIL.
RESULT-TEXT is asked for the ledger's own +SOURCE-FACT-CONTENT-LIMIT+
explicitly — its default 200-char limit silently capped every fact far
below this bound, so even a small file's substance never reached the
view (blind-guided re-read loop, 2026-07-12)."
  (let ((text (result-text interaction :limit +source-fact-content-limit+)))
    (when (and (stringp text) (plusp (length text)))
      text)))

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
