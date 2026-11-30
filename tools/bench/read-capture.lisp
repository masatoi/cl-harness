;;;; tools/bench/read-capture.lisp — the named reads the change ledger cut, replayed.
;;;;
;;;; Offline (no LLM, no cl-mcp): for each experiment, the lisp-read-file results
;;;; its runs logged; how many passed the change ledger's capture bound
;;;; (+SOURCE-FACT-CONTENT-LIMIT+); and how many still pass it once the outline is
;;;; shortened (%SHORTEN-OUTLINE, d963572), counted by how the read asked. Used for
;;;; the P3c section of docs/benchmarks/results-2026-11-30-phase3-ornith.md.
;;;;
;;;;   CLH_READ_CAPTURE_EXPS  experiment ids, separated by spaces
;;;;   CLH_BENCH_OUT          the bench directory (default ~/.local/share/cl-harness/bench)

(require :asdf)

(asdf:load-system "cl-harness")

(defpackage #:clh-read-capture
  (:use #:cl)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:%shorten-outline
                #:+source-fact-content-limit+))

(in-package #:clh-read-capture)

(defun bench-directory ()
  "The bench output directory: CLH_BENCH_OUT, else the default."
  (uiop:ensure-directory-pathname
   (or (uiop:getenvp "CLH_BENCH_OUT")
       (merge-pathnames ".local/share/cl-harness/bench/" (user-homedir-pathname)))))

(defun first-text (result)
  "The first content element's text of a tools/call RESULT, or NIL."
  (let ((content (and (hash-table-p result) (gethash "content" result))))
    (and (consp content)
         (hash-table-p (first content))
         (let ((text (gethash "text" (first content))))
           (and (stringp text) text)))))

(defun read-shape (arguments)
  "How a lisp-read-file call with ARGUMENTS asked: :WHOLE-FILE (collapsed false),
:CONTENT-PATTERN (which expands every form whose body matches, with or without a
name_pattern), :NAME-PATTERN or :OUTLINE. An empty pattern counts as none."
  (flet ((given-p (key)
           (let ((value (gethash key arguments)))
             (and (stringp value) (plusp (length value))))))
    (multiple-value-bind (collapsed present-p) (gethash "collapsed" arguments)
      (cond ((and present-p (member collapsed '(nil "false") :test #'equal)) :whole-file)
            ((given-p "content_pattern") :content-pattern)
            ((given-p "name_pattern") :name-pattern)
            (t :outline)))))

(defun map-reads (run-directory function)
  "Call FUNCTION with the arguments and the result text of each lisp-read-file
that RUN-DIRECTORY's event log holds."
  (let ((events (merge-pathnames "events.jsonl" run-directory))
        (arguments nil))
    (when (probe-file events)
      (with-open-file (in events :external-format :utf-8)
        (loop for line = (read-line in nil)
              while line
              do (let* ((event (yason:parse line))
                        (type (gethash "type" event))
                        (payload (gethash "payload" event)))
                   (when (and (hash-table-p payload)
                              (equal "lisp-read-file" (gethash "tool" payload)))
                     (cond ((equal "action" type)
                            (setf arguments (gethash "arguments" payload)))
                           ((equal "observation" type)
                            (let ((text (first-text (gethash "result" payload))))
                              (when text
                                (funcall function
                                         (if (hash-table-p arguments)
                                             arguments
                                             (make-hash-table :test #'equal))
                                         text)))
                            (setf arguments nil))))))))))

(defun report (experiment)
  "Print EXPERIMENT's lisp-read-file results: over the capture bound, still over
once the outline is shortened, and those by shape."
  (let ((reads 0) (over 0) (still 0)
        (shapes (make-hash-table)))
    (dolist (run-directory (directory (merge-pathnames (format nil "~A/runs/*/" experiment)
                                                       (bench-directory))))
      (map-reads run-directory
                 (lambda (arguments text)
                   (incf reads)
                   (when (> (length text) +source-fact-content-limit+)
                     (incf over)
                     (when (> (length (%shorten-outline text)) +source-fact-content-limit+)
                       (incf still)
                       (incf (gethash (read-shape arguments) shapes 0)))))))
    (format t "== ~A: lisp-read-file results ~D; over ~D chars ~D; still over once the ~
outline is shortened ~D~%"
            experiment reads +source-fact-content-limit+ over still)
    (format t "   still over, by how the read asked:~{ ~(~A~) ~D~^,~}~%"
            (loop for shape in '(:whole-file :content-pattern :name-pattern :outline)
                  collect shape
                  collect (gethash shape shapes 0)))))

(defun main ()
  "Report each experiment CLH_READ_CAPTURE_EXPS names."
  (let ((experiments (uiop:getenvp "CLH_READ_CAPTURE_EXPS")))
    (unless experiments
      (uiop:die 2 "read-capture: CLH_READ_CAPTURE_EXPS is required"))
    (dolist (experiment (uiop:split-string experiments :separator " "))
      (when (plusp (length experiment))
        (report experiment)))))

(main)

(uiop:quit 0)
