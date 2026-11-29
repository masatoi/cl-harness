;;;; tests/agent/change-ledger-test.lisp
;;;;
;;;; Unit tests for src/agent/change-ledger.lisp (§3.8 patch context,
;;;; §3.5 source context, §9 staleness of source facts).

(defpackage #:cl-harness/tests/agent/change-ledger-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/projection
                #:apply-interaction
                #:interaction)
  (:import-from #:cl-harness/src/agent/change-ledger
                #:change-ledger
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

(in-package #:cl-harness/tests/agent/change-ledger-test)

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %interaction (tool &key arguments result error (observation-seq 2))
  (make-instance 'interaction
                 :tool tool
                 :arguments arguments
                 :result result
                 :error-message error
                 :action-seq (1- observation-seq)
                 :observation-seq observation-seq))

(deftest patch-entries-record-success-and-failure
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-edit-form"
                          :arguments (%hash "file_path" "src/a.lisp"
                                            "form_type" "defun"
                                            "form_name" "f"
                                            "operation" "replace")
                          :observation-seq 4))
    (apply-interaction
     ledger (%interaction "lisp-patch-form"
                          :arguments (%hash "file_path" "src/a.lisp"
                                            "form_name" "g")
                          :error "no match"
                          :observation-seq 6))
    (let ((failed (first (patches ledger)))
          (succeeded (second (patches ledger))))
      (ok (= 2 (length (patches ledger))))
      (ok (not (patch-entry-ok-p failed)))
      (ok (= 6 (patch-entry-seq failed)))
      (ok (patch-entry-ok-p succeeded))
      (ok (equal "src/a.lisp" (patch-entry-file succeeded)))
      (ok (equal "defun" (patch-entry-form-type succeeded)))
      (ok (equal "f" (patch-entry-form-name succeeded)))
      (ok (equal "replace" (patch-entry-operation succeeded))))))

(deftest patch-entries-capture-content
  ;; The new form text (lisp-edit-form content / lisp-patch-form new_text)
  ;; must be retained so the view can show the agent what it wrote —
  ;; otherwise it patches blind and cannot tell whether its own edit was
  ;; correct (clh-histogram live run, 2026-06-13).
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-edit-form"
                          :arguments (%hash "file_path" "src/a.lisp"
                                            "form_type" "defmethod"
                                            "form_name" "observe ((h histogram) key)"
                                            "operation" "replace"
                                            "content"
                                            "(defmethod observe ((h histogram) key) 1)")
                          :observation-seq 4))
    (apply-interaction
     ledger (%interaction "lisp-patch-form"
                          :arguments (%hash "file_path" "src/a.lisp"
                                            "form_name" "g"
                                            "old_text" "0" "new_text" "42")
                          :observation-seq 6))
    (let ((patch-form (first (patches ledger)))
          (edit-form (second (patches ledger))))
      (ok (equal "(defmethod observe ((h histogram) key) 1)"
                 (patch-entry-content edit-form)))
      (ok (equal "42" (patch-entry-content patch-form))))))

(deftest source-facts-capture-the-read-content
  ;; The guided live run looped forever because reads recorded only
  ;; THAT a file was read, never WHAT it said — the agent's view
  ;; carried zero content. Facts must keep a bounded excerpt.
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-read-file"
                          :arguments (%hash "path" "src/main.lisp")
                          :result (%hash "content"
                                         (list (%hash "type" "text"
                                                      "text" "(defun add (a b)
  (- a b))")))))
    (let ((fact (first (source-facts ledger))))
      (ok (search "(- a b)" (source-fact-content fact)))))
  ;; A fixture-sized file is kept whole: at 480 chars the excerpt stopped
  ;; before the buggy form and the agent re-read the same file until the
  ;; governor parked it (S3 guided, 2026-11-29).
  (let ((ledger (make-instance 'change-ledger))
        (text (make-string 2000 :initial-element #\x)))
    (apply-interaction
     ledger (%interaction "fs-read-file"
                          :arguments (%hash "path" "src/main.lisp")
                          :result (%hash "content" (list (%hash "type" "text" "text" text)))))
    (ok (equal text (source-fact-content (first (source-facts ledger))))))
  ;; A long read keeps its head and says how to read the rest.
  (let ((ledger (make-instance 'change-ledger))
        (long-text (make-string 20000 :initial-element #\x)))
    (apply-interaction
     ledger (%interaction "fs-read-file"
                          :arguments (%hash "path" "src/big.lisp")
                          :result (%hash "content"
                                         (list (%hash "type" "text"
                                                      "text" long-text)))))
    (let ((content (source-fact-content (first (source-facts ledger)))))
      (ok (< (length content) 8400))
      (ok (search "truncated: 8000 of 20000 chars" content))
      (ok (search "lisp-read-file name_pattern" content))
      (ok (search "fs-read-file offset 8000" content)))))

(deftest read-tools-create-source-facts
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-read-file"
                          :arguments (%hash "path" "src/a.lisp"
                                            "name_pattern" "^f$")
                          :observation-seq 3))
    (let ((fact (first (source-facts ledger))))
      (ok (equal "src/a.lisp" (source-fact-file fact)))
      (ok (equal "^f$" (source-fact-detail fact)))
      (ok (= 3 (source-fact-seq fact))))))

(deftest clgrep-fact-has-pattern-without-file
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "clgrep-search"
                          :arguments (%hash "pattern" "defclass")
                          :observation-seq 3))
    (let ((fact (first (source-facts ledger))))
      (ok (null (source-fact-file fact)))
      (ok (equal "defclass" (source-fact-detail fact)))
      ;; File-less facts can never go stale by file matching.
      (ok (not (source-fact-stale-p fact ledger))))))

(deftest staleness-tracks-same-file-patches
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-read-file"
                          :arguments (%hash "path" "src/a.lisp")
                          :observation-seq 3))
    (apply-interaction
     ledger (%interaction "lisp-read-file"
                          :arguments (%hash "path" "src/b.lisp")
                          :observation-seq 4))
    (apply-interaction
     ledger (%interaction "lisp-edit-form"
                          :arguments (%hash "file_path" "src/a.lisp")
                          :observation-seq 8))
    (let ((fact-b (first (source-facts ledger)))
          (fact-a (second (source-facts ledger))))
      (ok (source-fact-stale-p fact-a ledger))
      (ok (not (source-fact-stale-p fact-b ledger))))))

(deftest iserror-patch-is-not-ok
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "lisp-read-file"
                          :arguments (%hash "path" "src/a.lisp")
                          :observation-seq 3))
    (apply-interaction
     ledger (%interaction "lisp-edit-form"
                          :arguments (%hash "file_path" "src/a.lisp")
                          :result (%hash "isError" t)
                          :observation-seq 5))
    (ok (not (patch-entry-ok-p (first (patches ledger)))))
    (ok (not (source-fact-stale-p (first (source-facts ledger)) ledger)))))

(deftest directory-listings-and-project-info-become-source-facts
  ;; Blind guided collapsed (0/12, 2026-07-12) because layout discovery
  ;; never accumulated: fs-list-directory / fs-get-project-info results
  ;; were not source facts, so the view carried no memory of them and
  ;; the model re-listed / re-rooted forever.
  (let ((ledger (make-instance 'change-ledger)))
    (apply-interaction
     ledger (%interaction "fs-list-directory"
                          :arguments (%hash "path" ".")
                          :result (%hash "content"
                                         (list (%hash "type" "text"
                                                      "text" "3 entries in .
[dir]  src
[dir]  tests
[file] smoke.asd")))
                          :observation-seq 2))
    (apply-interaction
     ledger (%interaction "fs-get-project-info"
                          :result (%hash "content"
                                         (list (%hash "type" "text"
                                                      "text" "Project root: /sandbox/000-smoke/")))
                          :observation-seq 4))
    (let ((info (first (source-facts ledger)))
          (listing (second (source-facts ledger))))
      (ok (= 2 (length (source-facts ledger))))
      (ok (equal "." (source-fact-file listing)))
      (ok (search "[dir]  src" (source-fact-content listing)))
      ;; No path argument: the tool name labels the fact instead.
      (ok (null (source-fact-file info)))
      (ok (equal "fs-get-project-info" (source-fact-detail info)))
      (ok (search "Project root:" (source-fact-content info))))))

(deftest source-fact-content-reaches-the-ledger-capture-bound
  ;; %result-excerpt used to call RESULT-TEXT with its default 200-char
  ;; limit, silently capping every fact far below the ledger's own
  ;; 480-char bound — even a small test file's deftest body never
  ;; reached the view (blind guided re-read loop, 2026-07-12).
  (let ((ledger (make-instance 'change-ledger))
        (text (make-string 400 :initial-element #\x)))
    (apply-interaction
     ledger (%interaction "fs-read-file"
                          :arguments (%hash "path" "tests/t.lisp")
                          :result (%hash "content"
                                         (list (%hash "type" "text"
                                                      "text" text)))
                          :observation-seq 2))
    (ok (equal text (source-fact-content (first (source-facts ledger)))))))

(deftest a-long-named-read-keeps-the-form-and-shortens-the-outline
  ;; P2c (2026-11-30): lisp-read-file with name_pattern returns the file's whole
  ;; collapsed outline with the matching form expanded in place. On a large file
  ;; the outline alone passed the 8000-char capture, so the asked-for form was
  ;; cut, and the runs that never edited read such files again and again.
  (let* ((outline (loop for i from 1 to 60
                        collect (format nil "~4D: (defun helper-~D (alpha beta gamma) ... ;; ~
Helper number ~D, which does something long enough to fill an outline line.)"
                                        (* 10 i) i i)))
         (form (cons " 699: (defun target (x)"
                     (loop for i from 0 below 30
                           collect (format nil "~4D:   (step-~D)" (+ 700 i) i))))
         (text (format nil "~{~A~%~}~{~A~%~}" outline form))
         (ledger (make-instance 'change-ledger)))
    (ok (> (length text) 8000))
    (apply-interaction ledger
                       (%interaction "lisp-read-file"
                                     :arguments (%hash "path" "src/big.lisp"
                                                       "name_pattern" "^target$")
                                     :result (%hash "content"
                                                    (list (%hash "type" "text" "text" text)))))
    (let ((content (source-fact-content (first (source-facts ledger)))))
      (ok (<= (length content) 8000) "it fits the capture")
      (ok (search " 699: (defun target (x)" content) "the asked-for form is whole")
      (ok (search " 729:   (step-29)" content))
      (ok (search "  10: (defun helper-1 ...)" content) "the outline keeps each form's name")
      (ok (search " 600: (defun helper-60 ...)" content))
      (ok (not (search "Helper number" content)) "but not its arguments and docstring")))
  (testing "a short read is kept as it came"
    (let ((ledger (make-instance 'change-ledger))
          (text (format nil "  10: (defun helper-1 (alpha) ... ;; Helper.)~% 20: (defun f (x)~% 21:   x)")))
      (apply-interaction ledger
                         (%interaction "lisp-read-file"
                                       :arguments (%hash "path" "src/small.lisp" "name_pattern" "^f$")
                                       :result (%hash "content"
                                                      (list (%hash "type" "text" "text" text)))))
      (ok (equal text (source-fact-content (first (source-facts ledger))))))))
