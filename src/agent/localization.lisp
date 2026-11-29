;;;; src/agent/localization.lisp
;;;;
;;;; Spectrum localization (Phase 3a, docs/superpowers/specs/
;;;; 2026-11-30-spectrum-localization-design.md): which functions of the
;;;; project did the failing tests run that the passing tests rarely ran?
;;;; The probe itself (src/agent/probes/spectrum.lisp) runs in the project's
;;;; worker through cl-mcp's repl-eval; this file builds its code, recognises
;;;; its interaction in the event log, and folds its JSON line into the
;;;; LOCALIZATION-LEDGER the view renders as "Suspects".

(defpackage #:cl-harness/src/agent/localization
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/projection
                #:projection
                #:apply-interaction
                #:interaction-tool
                #:interaction-result
                #:interaction-error-message
                #:interaction-observation-seq
                #:argument-string)
  (:import-from #:cl-harness/src/agent/json
                #:parse-json)
  (:export #:+spectrum-probe-marker+
           #:spectrum-probe-code
           #:spectrum-probe-arguments
           #:spectrum-probe-p
           #:parse-spectrum-output
           #:failure-mentions
           #:localization-ledger
           #:ledger-spectrum
           #:ledger-probe-error
           #:ledger-probe-seq))

(in-package #:cl-harness/src/agent/localization)

(alexandria:define-constant +spectrum-probe-marker+ ";; cl-harness: spectrum probe v1"
  :test #'string=
  :documentation "The first line of the probe's code: how a ledger tells the
probe's repl-eval from the agent's.")

(defun %probe-template ()
  "The worker-side probe, src/agent/probes/spectrum.lisp, as text."
  (uiop:read-file-string
   (asdf:system-relative-pathname "cl-harness" "src/agent/probes/spectrum.lisp")))

(defun %replace-once (text old new)
  "TEXT with its one occurrence of OLD replaced by NEW."
  (let ((start (search old text)))
    (assert start () "the spectrum probe template lacks ~S" old)
    (concatenate 'string (subseq text 0 start) new (subseq text (+ start (length old))))))

(defun %string-list (strings)
  "STRINGS as the source text of a list of string literals."
  (format nil "(~{~S~^ ~})" strings))

(defun spectrum-probe-code (&key root failing-tests mentions (time-limit 90) (top 10))
  "The source the spectrum probe sends to repl-eval, from its marker line on.
ROOT is the project directory (a namestring ending in /). FAILING-TESTS are
test names as the run reported them, unqualified. MENTIONS are symbol names a
failure's reason says are missing (an undefined function, an unbound slot): the
probe also reports the forms whose text mentions each. The probe gives the
passing tests TIME-LIMIT seconds and reports the TOP suspects."
  (check-type root string)
  (let* ((template (%probe-template))
         (code (subseq template (search +spectrum-probe-marker+ template))))
    (setf code (%replace-once code "\"@ROOT@\"" (prin1-to-string root))
          code (%replace-once code "(\"@FAILING@\")" (%string-list failing-tests))
          code (%replace-once code "(\"@MENTIONS@\")" (%string-list mentions))
          code (%replace-once code "@TIME-LIMIT@" (princ-to-string time-limit))
          code (%replace-once code "@TOP@" (princ-to-string top)))
    code))

(defun spectrum-probe-arguments (&rest keys &key (time-limit 90) &allow-other-keys)
  "repl-eval arguments (an EQUAL hash-table) that run the spectrum probe, KEYS
as SPECTRUM-PROBE-CODE takes them. The tool's timeout gives the probe its
TIME-LIMIT for passing tests and two minutes more for the rest."
  (let ((arguments (make-hash-table :test #'equal)))
    (setf (gethash "code" arguments) (apply #'spectrum-probe-code keys)
          (gethash "package" arguments) "CL-USER"
          (gethash "timeout_seconds" arguments) (+ time-limit 120))
    arguments))

(defun spectrum-probe-p (interaction)
  "True when INTERACTION is the spectrum probe's repl-eval."
  (and (equal "repl-eval" (interaction-tool interaction))
       (let ((code (argument-string interaction "code")))
         (and code (search +spectrum-probe-marker+ code) t))))

(defun parse-spectrum-output (text)
  "The probe's report in TEXT (its standard output): the last line that starts
with {\"spectrum\": parsed as JSON (an EQUAL hash-table), or NIL."
  (when (stringp text)
    (let ((line (find-if (lambda (line)
                           (let ((start (string-left-trim '(#\Space #\Tab #\Return) line)))
                             (and (>= (length start) 12)
                                  (string= "{\"spectrum\":" start :end2 12))))
                         (reverse (uiop:split-string text :separator '(#\Newline))))))
      (when line
        (handler-case (let ((parsed (parse-json line)))
                        (and (hash-table-p parsed) parsed))
          (error () nil))))))

(defun %symbol-char-p (char)
  (or (alphanumericp char) (find char "-*+/<>=!?%&$_.")))

(defun %qualified-names (text)
  "The symbol names of the package-qualified symbols in TEXT (PKG:NAME or
PKG::NAME), upper-cased, outside the COMMON-LISP and SB- packages."
  (let ((names '()) (index 0) (end (length text)))
    (loop
      (let ((colon (position #\: text :start index)))
        (unless colon (return))
        (let* ((package-start (or (position-if-not #'%symbol-char-p text :end colon :from-end t) -1))
               (package (subseq text (1+ package-start) colon))
               (name-start (if (and (< (1+ colon) end) (char= #\: (char text (1+ colon))))
                               (+ colon 2)
                               (1+ colon)))
               (name-end (or (position-if-not #'%symbol-char-p text :start name-start) end))
               (name (string-upcase (subseq text name-start name-end))))
          (when (and (plusp (length package)) (plusp (length name))
                     (not (member (string-upcase package) '("COMMON-LISP" "CL" "KEYWORD")
                                  :test #'string=))
                     (not (and (> (length package) 3) (string-equal "SB-" package :end2 3))))
            (pushnew name names :test #'string=))
          (setf index (max (1+ colon) name-end)))))
    (nreverse names)))

(defparameter +missing-definition-phrases+
  '("is undefined" "is unbound" "no applicable method" "is missing" "not found")
  "Phrases of a failure reason that says a definition is missing: the symbols it
names are what the fix must define, so the probe looks for their mentions.")

(defun failure-mentions (reasons)
  "Symbol names the failure REASONS say are missing (an undefined function, an
unbound variable or slot, a generic function with no applicable method). The
fix often lives where the name is mentioned but not defined: a defclass whose
slot has a :reader where the tests need an :accessor."
  (let ((names '()))
    (dolist (reason reasons (nreverse names))
      (when (and (stringp reason)
                 (some (lambda (phrase) (search phrase reason :test #'char-equal))
                       +missing-definition-phrases+))
        (dolist (name (%qualified-names reason))
          (pushnew name names :test #'string=))))))

(defclass localization-ledger (projection)
  ((spectrum :initform nil :accessor ledger-spectrum
             :documentation "The latest probe's report (an EQUAL hash-table from its
JSON line), or NIL.")
   (probe-error :initform nil :accessor ledger-probe-error
                :documentation "Why the latest probe gave no suspects, or NIL.")
   (probe-seq :initform nil :accessor ledger-probe-seq
              :documentation "The latest probe's observation seq, or NIL when none ran."))
  (:documentation "The spectrum probe's suspects (Phase 3a), folded from its
repl-eval interaction, so a replayed log rebuilds them."))

(defun %error-context-message (result)
  "The message of a repl-eval RESULT's error_context, or NIL."
  (let ((context (and (hash-table-p result) (gethash "error_context" result))))
    (and (hash-table-p context) (gethash "message" context))))

(defmethod apply-interaction ((ledger localization-ledger) interaction)
  (when (spectrum-probe-p interaction)
    (let* ((result (interaction-result interaction))
           (report (and (hash-table-p result)
                        (parse-spectrum-output (gethash "stdout" result)))))
      (setf (ledger-probe-seq ledger) (interaction-observation-seq interaction)
            (ledger-spectrum ledger) report
            (ledger-probe-error ledger)
            (cond ((interaction-error-message interaction))
                  ((null report)
                   (or (%error-context-message result) "the probe printed no report"))
                  (t (gethash "error" report))))))
  ledger)
