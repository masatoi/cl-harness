;;;; tests/agent/template-policy-test.lisp
;;;;
;;;; Tests for src/agent/template-policy.lisp: target discovery and the
;;;; template-fix FSM. The body extractor's tests moved to
;;;; template-body-test.lisp with extract-method-body.

(defpackage #:cl-harness/tests/agent/template-policy-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-policy
                #:template-fix-policy
                #:make-fix-target
                #:discover-targets
                #:contract-targets
                #:target-symbol
                #:target-file
                #:target-original-body
                #:target-form-type
                #:target-form-name
                #:target-head
                #:target-contract
                #:policy-state
                #:policy-parked
                #:policy-snapshots)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:target-payload
                #:find-named-spans
                #:bare-form-name
                #:definition-head-text
                #:+whitespace+
                #:register-template
                #:*templates*
                #:template-system-prompt
                #:template-prompt
                #:template-extract
                #:template-edit-decision)
  ;; side-effect dependencies: register the :head / :defpackage-clause
  ;; templates
  (:import-from #:cl-harness/src/agent/template-head)
  ;; load dependencies of the acceptance-gate test
  (:import-from #:cl-harness/src/agent/oracle)
  (:import-from #:cl-harness/src/agent/spec-oracle
                #:contract-acceptance
                #:capture-contract-baseline)
  (:import-from #:cl-harness/tests/compat/scenarios
                #:read-golden)
  (:import-from #:cl-harness/src/agent/all-of-oracle)
  (:import-from #:cl-harness/src/agent/verification-oracle)
  (:import-from #:cl-harness/src/agent/template-clause)
  (:import-from #:cl-harness/src/agent/mcp-client
                #:mcp-transport
                #:transport-send-request
                #:make-mcp-client)
  (:import-from #:cl-harness/src/agent/environment
                #:make-cl-mcp-environment)
  (:import-from #:cl-harness/src/agent/event-log
                #:open-event-log)
  (:import-from #:cl-harness/src/agent/kernel
                #:make-kernel
                #:run-kernel
                #:kernel-step
                #:kernel-policy))

(in-package #:cl-harness/tests/agent/template-policy-test)

(deftest discover-finds-stub-defmethods
  ;; Stub defmethods (constant / declare+constant body) are discovered from
  ;; source; real methods and defuns are not; the class + package + contract
  ;; are captured.
  (let* ((lines (list
                 "(defpackage #:demo/main (:use #:cl) (:export #:observe #:total))"
                 "(in-package #:demo/main)"
                 "(defclass histogram () ((table :initform (make-hash-table :test 'eql) :accessor histogram-table)))"
                 "(defgeneric observe (h key) (:documentation \"Increment KEY count and return it.\"))"
                 "(defmethod observe ((h histogram) key) (declare (ignore key)) 0)"
                 "(defgeneric total (h) (:documentation \"Sum of counts.\"))"
                 "(defmethod total ((h histogram)) 0)"
                 "(defmethod done-method ((h histogram)) (hash-table-count (histogram-table h)))"
                 "(defun helper (x) x)"))
         (source (format nil "~{~A~%~}" lines)))
    (multiple-value-bind (targets class-text pkg)
        (discover-targets source "src/main.lisp")
      (ok (= 2 (length targets)))
      (ok (equal "DEMO/MAIN" pkg))
      (ok (search "defclass histogram" class-text))
      (let ((obs (find "OBSERVE" targets :key #'target-symbol :test #'equal)))
        (ok obs)
        (ok (equal "defmethod" (target-form-type obs)))
        (ok (equal "observe ((h histogram) key)" (target-form-name obs)))
        (ok (equal "observe ((h histogram) key)" (target-head obs)))
        (ok (and (target-contract obs) (search "Increment" (target-contract obs)))))
      (ok (find "TOTAL" targets :key #'target-symbol :test #'equal))
      (ok (not (find "DONE-METHOD" targets :key #'target-symbol :test #'equal)))
      (ok (not (find "HELPER" targets :key #'target-symbol :test #'equal))))))

(deftest a-discovered-stub-carries-its-docstring
  ;; a leading string followed by more forms is documentation, kept for the
  ;; filled body; a lone string is the stub's return value, not documentation
  (let ((source (format nil "~{~A~%~}"
                        (list "(in-package #:cl-user)"
                              "(defun total (h) \"Sum of counts.\" (declare (ignore h)) 0)"
                              "(defun lone (h) (declare (ignore h)) \"value\")"))))
    (let ((targets (discover-targets source "src/main.lisp")))
      (ok (equal '(:docstring "Sum of counts.")
                 (target-payload (find "TOTAL" targets :key #'target-symbol :test #'equal))))
      (ok (null (target-payload (find "LONE" targets :key #'target-symbol :test #'equal)))))))

(deftest discover-handles-overloaded-methods
  ;; Form-by-form parsing means an overloaded generic's two stub methods
  ;; become two distinct targets (distinct specializer form-names) — no
  ;; symbol->form ambiguity to resolve.
  (let ((source (format nil "~{~A~%~}"
                        (list "(in-package #:cl-user)"
                              "(defclass shape () ())"
                              "(defclass circle (shape) ())"
                              "(defgeneric area (s))"
                              "(defmethod area ((s shape)) 0)"
                              "(defmethod area ((s circle)) nil)"))))
    (let ((targets (discover-targets source "f.lisp")))
      (ok (= 2 (length targets)))
      (ok (find "area ((s shape))" targets :key #'target-form-name :test #'equal))
      (ok (find "area ((s circle))" targets :key #'target-form-name :test #'equal)))))

;;; --- FSM full-loop tests over a canned cl-mcp transport -------------------
;;; The transport tracks which form_names have been patched correctly (a
;;; patch is "correct" unless its content contains the marker BAD) and
;;; answers run-tests with one failed entry per still-unresolved symbol.

(defclass template-transport (mcp-transport)
  ((symbols :initarg :symbols :initform nil :reader tt-symbols)
   (source :initarg :source :initform nil :accessor tt-source
           :documentation "The modeled on-disk file text: fs-read-file
returns it, lisp-patch-form applies old_text→new_text to it, and
fs-write-file replaces it — enough disk fidelity for the snapshot
refresh/restore tests.")
   (original-source :initform nil :accessor tt-original-source
                    :documentation "SOURCE as given: an edit whose content is
one of its forms is a restore, which leaves its target unresolved.")
   (resolved :initform (make-hash-table :test 'equal) :reader tt-resolved)
   (bad-p :initform nil :accessor tt-bad-p)
   (load-fail-p :initform nil :accessor tt-load-fail-p)
   (silent-load-fail-p :initform nil :accessor tt-silent-load-fail-p
    :documentation "Set when the edited content carries SILENTFAIL: models
the real cl-mcp server's load-system failure shape — the tool call
succeeds at the protocol layer (no isError) but its own \"status\" field
reports \"error\".")
   (aggregate-only-p :initform nil :accessor tt-aggregate-only-p)
   (kill-count :initform 0 :accessor tt-kill-count)
   (read-fail-p :initform nil :accessor tt-read-fail-p)
   (read-count :initform 0 :accessor tt-read-count)
   (fail-reads-after :initform nil :accessor tt-fail-reads-after
                     :documentation "When an integer N, fs-read-file
calls after the Nth return isError — models a snapshot refresh read
failing while the initial snapshot read succeeded.")
   (calls :initform nil :accessor tt-calls
          :documentation "tools/call log, most recent first: (tool . args).")))

(defmethod initialize-instance :after ((transport template-transport) &key source)
  (setf (tt-original-source transport) source))

(defun %tt-apply-edit-form (source arguments)
  "SOURCE with the lisp-edit-form ARGUMENTS applied to the named form —
replace, delete or insert_after, on the form's own text so the whitespace
around it is kept — or SOURCE unchanged when the form is not there (the
model cl-mcp's structural editor stands in for)."
  (let* ((package (find-package :cl-user))
         (form-type (gethash "form_type" arguments))
         (form-name (or (gethash "form_name" arguments) ""))
         (content (or (gethash "content" arguments) ""))
         (spans (and (stringp source)
                     (find-named-spans source (bare-form-name form-name) package form-type)))
         (span (or (and (cdr spans)
                        (find-if (lambda (span)
                                   (string-equal form-name
                                                 (or (definition-head-text (first span) package)
                                                     "")))
                                 spans))
                   (first spans))))
    (flet ((blank-p (char) (member char +whitespace+)))
      (if (null span)
          source
          (let* ((text (subseq source (second span) (third span)))
                 (start (+ (second span) (or (position-if-not #'blank-p text) 0)))
                 (end (+ (second span) 1
                         (or (position-if-not #'blank-p text :from-end t) -1))))
            (alexandria:switch ((gethash "operation" arguments) :test #'equal)
              ("replace" (concatenate 'string (subseq source 0 start) content
                                      (subseq source end)))
              ("delete" (concatenate 'string (subseq source 0 start) (subseq source end)))
              ("insert_after" (concatenate 'string (subseq source 0 end) (string #\Newline)
                                           content (subseq source end)))
              (t source)))))))

(defun %tt-run-tests-result (transport)
  (let ((unresolved (loop for (fn . sym) in (tt-symbols transport)
                          unless (gethash fn (tt-resolved transport))
                            collect sym)))
    (cond
      ((null unresolved)
       (alexandria:plist-hash-table (list "passed" 1 "failed" 0) :test 'equal))
      ((tt-aggregate-only-p transport)
       ;; red, but with no per-test detail (failed_tests omitted)
       (alexandria:plist-hash-table (list "passed" 0 "failed" 1) :test 'equal))
      (t
       (alexandria:plist-hash-table
        (list "passed" 0 "failed" 1
              "failed_tests"
              (mapcar (lambda (sym)
                        (alexandria:plist-hash-table
                         (list "test_name" "histogram-counts"
                               "form" (format nil "(= 1 (~A H A))" sym)
                               "reason" "stub")
                         :test 'equal))
                      unresolved))
        :test 'equal)))))

(defun %tt-encode (id result-hash)
  (with-output-to-string (s)
    (yason:encode
     (alexandria:plist-hash-table
      (list "jsonrpc" "2.0" "id" id "result" result-hash) :test 'equal)
     s)))

(defun %tt-ok () (alexandria:plist-hash-table (list "content" nil) :test 'equal))

(defun %tt-error (text)
  (alexandria:plist-hash-table
   (list "isError" t "content"
         (list (alexandria:plist-hash-table
                (list "type" "text" "text" text) :test 'equal)))
   :test 'equal))

(defun %tt-status-error (message)
  "A load-system failure shaped like the REAL cl-mcp server's response: the
tool call succeeds at the protocol layer (no isError) and instead reports
the compile failure through its own \"status\"/\"message\" fields."
  (alexandria:plist-hash-table
   (list "status" "error" "message" message "content"
         (list (alexandria:plist-hash-table
                (list "type" "text" "text"
                      (format nil "Error loading: ~A" message))
                :test 'equal)))
   :test 'equal))

(defmethod transport-send-request ((transport template-transport) body)
  (let* ((parsed (yason:parse body))
         (id (gethash "id" parsed))
         (method (gethash "method" parsed)))
    (cond
      ((null id) "")
      ((equal method "initialize")
       (%tt-encode id (make-hash-table :test 'equal)))
      ((equal method "tools/list")
       (%tt-encode
        id (alexandria:plist-hash-table
            (list "tools"
                  (mapcar (lambda (n)
                            (alexandria:plist-hash-table (list "name" n) :test 'equal))
                          '("lisp-edit-form" "lisp-patch-form" "load-system"
                            "run-tests" "pool-kill-worker" "lisp-read-file"
                            "fs-read-file" "fs-write-file" "clgrep-search")))
            :test 'equal)))
      ((equal method "tools/call")
       (let* ((params (gethash "params" parsed))
              (tool (gethash "name" params))
              (args (gethash "arguments" params)))
         (push (cons tool args) (tt-calls transport))
         (cond
           ((member tool '("lisp-edit-form" "lisp-patch-form") :test #'equal)
            (let ((fn (gethash "form_name" args))
                  (content (or (gethash "content" args) (gethash "new_text" args) "")))
              (setf (tt-bad-p transport) (and (search "NOCOMPILE" content) t)
                    (tt-load-fail-p transport) (and (search "STALEGREEN" content) t)
                    (tt-silent-load-fail-p transport) (and (search "SILENTFAIL" content) t)
                    (tt-aggregate-only-p transport) (and (search "NODETAIL" content) t))
              (when fn
                (setf (gethash fn (tt-resolved transport))
                      ;; writing back a form of the original source (or
                      ;; deleting an inserted one) is a restore: unresolved
                      (and (not (and (equal tool "lisp-edit-form")
                                     (or (equal (gethash "operation" args) "delete")
                                         (and (plusp (length content))
                                              (stringp (tt-original-source transport))
                                              (search content (tt-original-source transport))))))
                           (not (or (search "BAD" content) (search "NOCOMPILE" content)
                                    (search "NODETAIL" content))))))
              ;; model the disk: a lisp-edit-form edits the named form, a
              ;; patch applies its old_text→new_text once
              (when (equal tool "lisp-edit-form")
                (setf (tt-source transport) (%tt-apply-edit-form (tt-source transport) args)))
              (when (equal tool "lisp-patch-form")
                (let ((old (gethash "old_text" args))
                      (src (tt-source transport)))
                  (when (and (stringp src) (stringp old))
                    (let ((at (search old src)))
                      (when at
                        (setf (tt-source transport)
                              (concatenate 'string (subseq src 0 at) content
                                           (subseq src (+ at (length old)))))))))))
            (%tt-encode id (%tt-ok)))
           ((equal tool "pool-kill-worker")
            (incf (tt-kill-count transport))
            (%tt-encode id (%tt-ok)))
           ((equal tool "load-system")
            ;; NOCOMPILE breaks load AND tests; STALEGREEN breaks only the
            ;; load (run-tests still reports the form passing — sub-case b).
            ;; SILENTFAIL also breaks only the load, but in the REAL cl-mcp
            ;; server's shape: no protocol-level isError, just a
            ;; "status":"error" field on an otherwise-normal response.
            (cond
              ((or (tt-bad-p transport) (tt-load-fail-p transport))
               (%tt-encode id (%tt-error "compile error in source")))
              ((tt-silent-load-fail-p transport)
               (%tt-encode id (%tt-status-error "compile error in source")))
              (t (%tt-encode id (%tt-ok)))))
           ((equal tool "run-tests")
            (if (tt-bad-p transport)
                (%tt-encode id (%tt-error "test system failed to load"))
                (%tt-encode id (%tt-run-tests-result transport))))
           ((equal tool "fs-write-file")
            ;; like cl-mcp (since 2026-02): an existing Lisp file is never
            ;; overwritten whole; other writes replace the modeled source
            (let ((content (gethash "content" args))
                  (path (or (gethash "path" args) "")))
              (if (or (uiop:string-suffix-p path ".lisp") (uiop:string-suffix-p path ".asd"))
                  (%tt-encode id (%tt-error "Cannot overwrite existing .lisp/.asd with fs-write-file; use lisp-edit-form."))
                  (progn
                    (when (stringp content)
                      (setf (tt-source transport) content))
                    (%tt-encode id (%tt-ok))))))
           ((equal tool "fs-read-file")
            (incf (tt-read-count transport))
            (if (or (tt-read-fail-p transport)
                    (let ((limit (tt-fail-reads-after transport)))
                      (and limit (> (tt-read-count transport) limit))))
                (%tt-encode id (%tt-error "read failed"))
                (%tt-encode
                 id (alexandria:plist-hash-table
                     (list "content"
                           (list (alexandria:plist-hash-table
                                  (list "type" "text" "text" (or (tt-source transport) ""))
                                  :test 'equal)))
                     :test 'equal))))
           (t (%tt-encode id (%tt-ok))))))
      (t (error "unexpected method ~S" method)))))

(defun %tt-call-names (transport)
  "Names of TRANSPORT's tools/call invocations in chronological order."
  (mapcar #'car (reverse (tt-calls transport))))

(defmacro with-template-kernel ((kernel &key targets class-text snippet-fn
                                        dispatch-fn
                                        (sut-package "CL-USER") symbols source
                                        transport-var (k 3))
                                &body body)
  (let ((transport (or transport-var (gensym "TR"))))
    `(uiop:with-temporary-file (:pathname log-path :type "jsonl")
       (uiop:delete-file-if-exists log-path)
       (let* ((,transport (make-instance 'template-transport
                                         :symbols ,symbols :source ,source))
              (log (open-event-log log-path))
              (environment (make-cl-mcp-environment
                            :client (make-mcp-client ,transport)
                            :condition :runtime-native
                            :event-log log))
              (,kernel (make-kernel
                        :environment environment
                        :event-log log
                        :policy (make-instance 'template-fix-policy
                                               :system "s" :test-system "s/tests"
                                               :sut-package ,sut-package
                                               :snippet-fn ,snippet-fn
                                               :dispatch-fn ,dispatch-fn
                                               :class-text ,class-text
                                               :k ,k
                                               :targets ,targets))))
         (declare (ignorable ,transport))
         ,@body))))

(defparameter *hist-class*
  "(defclass histogram () ((table :initform (make-hash-table :test 'eql) :accessor histogram-table)))")

(defun %hist-targets ()
  (flet ((tg (sym head)
           (make-fix-target :symbol sym :file "src/main.lisp"
                            :form-type "defmethod" :form-name head :head head
                            :contract (format nil "implement ~A" sym))))
    (list (tg "OBSERVE"  "observe ((h histogram) key)")
          (tg "COUNT-OF" "count-of ((h histogram) key)")
          (tg "TOTAL"    "total ((h histogram))")
          (tg "DISTINCT" "distinct ((h histogram))")
          (tg "TOP-KEY"  "top-key ((h histogram))"))))

(defparameter *hist-symbols*
  '(("observe ((h histogram) key)" . "OBSERVE")
    ("count-of ((h histogram) key)" . "COUNT-OF")
    ("total ((h histogram))" . "TOTAL")
    ("distinct ((h histogram))" . "DISTINCT")
    ("top-key ((h histogram))" . "TOP-KEY")))

(defparameter *hist-bodies*
  '(("OBSERVE" . "(incf (gethash key (histogram-table h) 0))")
    ("COUNT-OF" . "(gethash key (histogram-table h) 0)")
    ("TOTAL" . "(let ((s 0)) (maphash (lambda (k v) (declare (ignore k)) (incf s v)) (histogram-table h)) s)")
    ("DISTINCT" . "(hash-table-count (histogram-table h))")
    ("TOP-KEY" . "(let ((best nil) (n -1)) (maphash (lambda (k v) (when (> v n) (setf best k n v))) (histogram-table h)) best)")))

(defun %snippet (bodies)
  "A 2-arg snippet-fn returning the body whose symbol appears in the
user prompt; the system prompt is ignored."
  (lambda (system prompt)
    (declare (ignore system))
    (loop for (sym . body) in bodies
          when (search sym prompt :test #'char-equal)
            return body)))

(defparameter *hist-source*
  (format nil "~{~A~%~}"
          (list "(defpackage #:clh-histogram/src/main (:use #:cl) (:export #:observe #:count-of #:total #:distinct #:top-key))"
                "(in-package #:clh-histogram/src/main)"
                "(defclass histogram () ((table :initform (make-hash-table :test 'eql) :accessor histogram-table)))"
                "(defgeneric observe (h key) (:documentation \"Increment KEY count and return it.\"))"
                "(defmethod observe ((h histogram) key) (declare (ignore key)) 0)"
                "(defgeneric count-of (h key) (:documentation \"Count of KEY (0 if unseen).\"))"
                "(defmethod count-of ((h histogram) key) (declare (ignore key)) 0)"
                "(defgeneric total (h) (:documentation \"Sum of counts.\"))"
                "(defmethod total ((h histogram)) 0)"
                "(defgeneric distinct (h) (:documentation \"Number of distinct keys.\"))"
                "(defmethod distinct ((h histogram)) 0)"
                "(defgeneric top-key (h) (:documentation \"Key with the highest count.\"))"
                "(defmethod top-key ((h histogram)) nil)")))

(deftest template-happy-path-canned-oracle-drives-to-done
  (with-template-kernel (kernel :targets (%hist-targets)
                                :class-text *hist-class*
                                :symbols *hist-symbols*
                                :snippet-fn (%snippet *hist-bodies*)
                                :transport-var tr)
    (multiple-value-bind (status reason) (run-kernel kernel :max-steps 100)
      (ok (eq :done status))
      (ok (and (stringp reason) (search "clean" reason))))
    (ok (= 1 (tt-kill-count tr)))))

(deftest template-malformed-snippet-recovers-within-k
  ;; The first reply is junk; the in-decide re-sample yields a valid body
  ;; and the mission still reaches :done.
  (let ((calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (incf calls)
             (if (= calls 1)
                 "I cannot help with that"
                 (funcall (%snippet *hist-bodies*) nil prompt))))
      (with-template-kernel (kernel :targets (%hist-targets)
                                    :class-text *hist-class*
                                    :symbols *hist-symbols*
                                    :snippet-fn #'snip)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 100)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        (ok (>= calls 6))))))

(deftest template-unfixable-form-parks-then-gives-up
  ;; A persistently wrong body for one form (marker BAD keeps it red) is
  ;; parked after K tries; the other four are patched; the run gives up
  ;; naming the parked form. Partial progress, not 0/5.
  (flet ((snip (system prompt)
           (declare (ignore system))
           (if (search "TOP-KEY" prompt :test #'char-equal)
               "(progn 'BAD nil)"
               (funcall (%snippet *hist-bodies*) nil prompt))))
    (with-template-kernel (kernel :targets (%hist-targets)
                                  :class-text *hist-class*
                                  :symbols *hist-symbols*
                                  :snippet-fn #'snip
                                  :transport-var tr)
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
        (ok (eq :given-up status))
        (ok (and (stringp reason) (search "TOP-KEY" reason))))
      ;; the four easy forms did get patched (resolved in the transport)
      (ok (= 4 (loop for (fn . sym) in *hist-symbols*
                     count (gethash fn (tt-resolved tr))))))))

(deftest template-discovery-drives-to-done
  ;; No injected :targets — the FSM reads the source (fs-read-file),
  ;; discovers the 5 stub defmethods + the class, and drives to :done.
  (with-template-kernel (kernel :class-text ""
                                :source *hist-source*
                                :symbols *hist-symbols*
                                :snippet-fn (%snippet *hist-bodies*)
                                :transport-var tr)
    (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
      (ok (eq :done status))
      (ok (and (stringp reason) (search "clean" reason))))
    (ok (= 1 (tt-kill-count tr)))
    (ok (= 5 (loop for (fn . sym) in *hist-symbols*
                   count (gethash fn (tt-resolved tr)))))))

(deftest discovery-cross-check-skips-untested-stubs
  ;; A stub no test exercises ('unused', absent from the run-tests
  ;; failures) is filtered out of the work queue; only the tested stubs
  ;; are fixed, and the run still reaches :done.
  (let ((source (format nil "~{~A~%~}"
                         (list "(defpackage #:cc/main (:use #:cl) (:export #:observe #:count-of #:unused))"
                               "(in-package #:cc/main)"
                               "(defclass histogram () ((table :initform (make-hash-table) :accessor histogram-table)))"
                               "(defmethod observe ((h histogram) key) (declare (ignore key)) 0)"
                               "(defmethod count-of ((h histogram) key) (declare (ignore key)) 0)"
                               "(defmethod unused ((h histogram)) nil)")))
         (symbols '(("observe ((h histogram) key)" . "OBSERVE")
                    ("count-of ((h histogram) key)" . "COUNT-OF")))
         (bodies '(("OBSERVE" . "(incf (gethash key (histogram-table h) 0))")
                   ("COUNT-OF" . "(gethash key (histogram-table h) 0)"))))
    (with-template-kernel (kernel :class-text "" :source source
                                  :symbols symbols :snippet-fn (%snippet bodies)
                                  :transport-var tr)
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
        (ok (eq :done status))
        (ok (and (stringp reason) (search "clean" reason))))
      (ok (not (gethash "unused ((h histogram))" (tt-resolved tr)))))))

(deftest dispatch-runs-when-discovery-finds-nothing
  ;; No stubs in the source (the body is wrong, not degenerate) — the
  ;; dispatcher names the fix as a :body target from the very file the
  ;; FSM read during discovery, and the FSM queues it and drives it to
  ;; an edit and :done.
  (let* ((source (format nil "~{~A~%~}"
                         (list "(in-package #:cl-user)"
                               "(defun add (x y) (- x y))")))
         (dispatch-prompts '())
         (dispatch-fn
           (lambda (prompt)
             (push prompt dispatch-prompts)
             "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\",\"contract\":\"add X and Y\"}]")))
    (with-template-kernel (kernel :class-text ""
                                  :source source
                                  :symbols '(("add" . "ADD"))
                                  :snippet-fn (%snippet '(("ADD" . "(+ x y)")))
                                  :dispatch-fn dispatch-fn
                                  :transport-var tr)
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
        (ok (eq :done status))
        (ok (and (stringp reason) (search "clean" reason))))
      (ok (= 1 (length dispatch-prompts)))
      ;; the dispatch prompt quoted the discovered source text
      (ok (search "src/main.lisp" (first dispatch-prompts)))
      (ok (search "(defun add (x y) (- x y))" (first dispatch-prompts)))
      ;; the dispatched target landed as a lisp-edit-form edit
      (ok (member "lisp-edit-form" (%tt-call-names tr) :test #'equal))
      (ok (gethash "add" (tt-resolved tr))))))

(deftest dispatch-exhaustion-parks-and-consults
  ;; Dispatch replies that never validate: the run parks
  ;; ("dispatch" . reason), still runs the final clean verification,
  ;; and gives up honestly (fail-closed — no guessed targets).
  (let ((dispatch-calls 0))
    (with-template-kernel (kernel :class-text ""
                                  :source "(defun add (x y) (- x y))"
                                  :symbols '(("add" . "ADD"))
                                  :snippet-fn (%snippet '(("ADD" . "(+ x y)")))
                                  :dispatch-fn (lambda (prompt)
                                                 (declare (ignore prompt))
                                                 (incf dispatch-calls)
                                                 "I would rewrite everything")
                                  :transport-var tr
                                  :k 2)
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
        (ok (eq :given-up status))
        (ok (and (stringp reason) (search "dispatch" reason))))
      (ok (= 2 dispatch-calls))
      (let ((parked (policy-parked (kernel-policy kernel))))
        (ok (= 1 (length parked)))
        (ok (equal "dispatch" (car (first parked))))
        (ok (stringp (cdr (first parked)))))
      ;; no edit was ever guessed, and the clean gate still ran
      (ok (not (member "lisp-edit-form" (%tt-call-names tr) :test #'equal)))
      (ok (= 1 (tt-kill-count tr))))))

(deftest template-tool-error-is-not-treated-as-resolved
  ;; A first body that breaks the build (load-system AND run-tests return a
  ;; tool error with no failure detail) must NOT be read as "this form is
  ;; fixed" — that empty failed_tests would make notany vacuously true. The
  ;; policy retries within K on the missing positive signal and reaches :done.
  (let ((calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (incf calls)
             (if (= calls 1)
                 "(NOCOMPILE)"
                 (funcall (%snippet *hist-bodies*) nil prompt))))
      (with-template-kernel (kernel :targets (%hist-targets)
                                    :class-text *hist-class*
                                    :symbols *hist-symbols*
                                    :snippet-fn #'snip
                                    :transport-var tr)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        (ok (= 5 (loop for (fn . sym) in *hist-symbols*
                       count (gethash fn (tt-resolved tr)))))))))

(deftest template-overloaded-generic-resolves-each-method
  ;; Two stubs of the same generic (different specializers) share one symbol.
  ;; Per-form done-detection keys off the operator symbol, which cannot tell
  ;; the overloads apart, so it must not retry/park an already-patched overload
  ;; just because a sibling overload still mentions the shared symbol. Both are
  ;; patched exactly once and the run reaches :done.
  (let ((calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (incf calls)
             (funcall (%snippet '(("AREA" . "(* 2 2)"))) nil prompt)))
      (let ((targets (list (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s square))"
                                            :head "area ((s square))"
                                            :contract "area of a square")
                           (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s circle))"
                                            :head "area ((s circle))"
                                            :contract "area of a circle")))
            (symbols '(("area ((s square))" . "AREA")
                       ("area ((s circle))" . "AREA"))))
        (with-template-kernel (kernel :targets targets
                                      :class-text "(defclass shape () ())"
                                      :symbols symbols
                                      :snippet-fn #'snip
                                      :transport-var tr)
          (multiple-value-bind (status reason) (run-kernel kernel :max-steps 100)
            (ok (eq :done status))
            (ok (and (stringp reason) (search "clean" reason))))
          (ok (= 2 (loop for (fn . sym) in symbols
                         count (gethash fn (tt-resolved tr)))))
          ;; one edit per overload — no spurious retries on the shared symbol
          (ok (= 2 calls)))))))

(deftest template-overloaded-wrong-body-is-retried-not-advanced
  ;; A *compiling but semantically wrong* body for one overload (marker BAD:
  ;; the build is clean but the shared symbol's assertion still fails) must
  ;; consume the per-form retry budget — it must NOT be advanced just because
  ;; run-tests returned without a tool error. A correct retry then drives :done.
  (let ((square-calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (cond
               ((search "SQUARE" prompt :test #'char-equal)
                (incf square-calls)
                (if (= square-calls 1)
                    "(progn 'BAD 0)"   ; compiles, wrong → AREA stays failing
                    "(* 2 2)"))         ; correct on retry
               (t "(* 3 3)"))))         ; circle: correct first try
      (let ((targets (list (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s square))"
                                            :head "area ((s square))"
                                            :contract "area of a square")
                           (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s circle))"
                                            :head "area ((s circle))"
                                            :contract "area of a circle")))
            (symbols '(("area ((s square))" . "AREA")
                       ("area ((s circle))" . "AREA"))))
        (with-template-kernel (kernel :targets targets
                                      :class-text "(defclass shape () ())"
                                      :symbols symbols
                                      :snippet-fn #'snip
                                      :transport-var tr)
          (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
            (ok (eq :done status))
            (ok (and (stringp reason) (search "clean" reason))))
          (ok (= 2 (loop for (fn . sym) in symbols
                         count (gethash fn (tt-resolved tr)))))
          ;; the wrong square body was retried, not advanced on a clean build
          (ok (>= square-calls 2)))))))

(deftest template-load-failure-is-not-treated-as-resolved
  ;; A body that EDITS cleanly but makes load-system return isError must be
  ;; fed back and retried — NOT silently followed by run-tests, which clears
  ;; the load error. Even when run-tests would then report the symbol passing
  ;; (a stale image — the load did not take), the form must not advance as
  ;; resolved. STALEGREEN models exactly that: edit OK, load isError, but the
  ;; form's symbol is marked resolved so run-tests would call it green.
  (let ((observe-calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (if (search "OBSERVE" prompt :test #'char-equal)
                 (progn
                   (incf observe-calls)
                   (if (= observe-calls 1)
                       "(STALEGREEN 0)"
                       (funcall (%snippet *hist-bodies*) nil prompt)))
                 (funcall (%snippet *hist-bodies*) nil prompt))))
      (with-template-kernel (kernel :targets (%hist-targets)
                                    :class-text *hist-class*
                                    :symbols *hist-symbols*
                                    :snippet-fn #'snip
                                    :transport-var tr)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        ;; the load failure was retried (≥2 OBSERVE calls), not advanced on
        ;; the first attempt despite run-tests reporting it green
        (ok (>= observe-calls 2))
        (ok (= 5 (loop for (fn . sym) in *hist-symbols*
                       count (gethash fn (tt-resolved tr)))))))))

(deftest template-status-error-load-not-treated-as-resolved
  ;; The real cl-mcp server does not always signal a compile failure via
  ;; protocol-level isError — load-system can return a normal response
  ;; whose own "status" field says "error" instead. %VERIFY must catch
  ;; that shape too, not just KERNEL-LAST-ACTION-ERROR, or a broken edit
  ;; silently reaches run-tests on a stale (never-reloaded) image and its
  ;; symbol-absent-from-failures fallback marks it resolved.
  (let ((observe-calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (if (search "OBSERVE" prompt :test #'char-equal)
                 (progn
                   (incf observe-calls)
                   (if (= observe-calls 1)
                       "(SILENTFAIL 0)"
                       (funcall (%snippet *hist-bodies*) nil prompt)))
                 (funcall (%snippet *hist-bodies*) nil prompt))))
      (with-template-kernel (kernel :targets (%hist-targets)
                                    :class-text *hist-class*
                                    :symbols *hist-symbols*
                                    :snippet-fn #'snip
                                    :transport-var tr)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        ;; the silent load failure was retried (≥2 OBSERVE calls), not
        ;; advanced on the first attempt despite no protocol-level isError
        (ok (>= observe-calls 2))
        (ok (= 5 (loop for (fn . sym) in *hist-symbols*
                       count (gethash fn (tt-resolved tr)))))))))

(deftest template-overload-detail-less-red-is-not-resolved
  ;; Re-review: %symbol-fail-count returns 0 when failed_tests is missing, so a
  ;; detail-less red run ({passed:0,failed:1}, no failed_tests) made the overload
  ;; path read now=0 and advance as resolved despite a red suite. An overloaded
  ;; target must require positive evidence too: NODETAIL keeps the form red with
  ;; no per-test detail, so it must be retried, not advanced.
  (let ((square-calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (cond
               ((search "SQUARE" prompt :test #'char-equal)
                (incf square-calls)
                (if (= square-calls 1) "(NODETAIL 0)" "(* 2 2)"))
               (t "(* 3 3)"))))
      (let ((targets (list (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s square))"
                                            :head "area ((s square))"
                                            :contract "area of a square")
                           (make-fix-target :symbol "AREA" :file "src/main.lisp"
                                            :form-type "defmethod"
                                            :form-name "area ((s circle))"
                                            :head "area ((s circle))"
                                            :contract "area of a circle")))
            (symbols '(("area ((s square))" . "AREA")
                       ("area ((s circle))" . "AREA"))))
        (with-template-kernel (kernel :targets targets
                                      :class-text "(defclass shape () ())"
                                      :symbols symbols
                                      :snippet-fn #'snip
                                      :transport-var tr)
          (multiple-value-bind (status reason) (run-kernel kernel :max-steps 120)
            (ok (eq :done status))
            (ok (and (stringp reason) (search "clean" reason))))
          ;; the detail-less red attempt was retried, not advanced as resolved
          (ok (>= square-calls 2))
          (ok (= 2 (loop for (fn . sym) in symbols
                         count (gethash fn (tt-resolved tr))))))))))

;;; --- Snapshot-based park restore ------------------------------------------

(deftest snapshot-read-precedes-first-edit
  ;; The first gen for a file must first capture its pre-edit text
  ;; (:snapshot state, fs-read-file on the target's file) and only then
  ;; emit the lisp-edit-form replace.
  (with-template-kernel (kernel :targets (list (first (%hist-targets)))
                                :class-text *hist-class*
                                :symbols (list (first *hist-symbols*))
                                :snippet-fn (%snippet *hist-bodies*)
                                :source "ORIGINAL-SOURCE"
                                :transport-var tr)
    (let ((policy (kernel-policy kernel)))
      ;; :init → baseline load; :disc-baseline-test → baseline run-tests
      (kernel-step kernel)
      (kernel-step kernel)
      ;; first gen: the decision after gen is the snapshot read
      (kernel-step kernel)
      (ok (eq :snapshot (policy-state policy)))
      (destructuring-bind (tool . args) (first (tt-calls tr))
        (ok (equal "fs-read-file" tool))
        (ok (equal "src/main.lisp" (gethash "path" args))))
      ;; after feeding the canned file text, the NEXT decision is the edit
      (kernel-step kernel)
      (ok (eq :await-edit (policy-state policy)))
      (destructuring-bind (tool . args) (first (tt-calls tr))
        (ok (equal "lisp-edit-form" tool))
        (ok (equal "replace" (gethash "operation" args)))
        (ok (equal "src/main.lisp" (gethash "file_path" args)))))))

(deftest park-after-edit-restores-snapshot
  ;; A target whose edit landed (edited-p set) but which keeps failing
  ;; verification is parked AND its wrong edit is undone before the run
  ;; proceeds to the clean gate. cl-mcp refuses fs-write-file over an
  ;; existing .lisp file, so the undo is a lisp-edit-form that puts the
  ;; form's pre-edit text back; the file ends as it started.
  (with-template-kernel (kernel :targets (list (first (%hist-targets)))
                                :class-text *hist-class*
                                :symbols (list (first *hist-symbols*))
                                :snippet-fn (lambda (system prompt)
                                              (declare (ignore system prompt))
                                              "(progn 'BAD 0)")
                                :source *hist-source*
                                :transport-var tr)
    (multiple-value-bind (status reason) (run-kernel kernel :max-steps 60)
      (ok (eq :given-up status))
      (ok (and (stringp reason) (search "OBSERVE" reason))))
    (let* ((calls (reverse (tt-calls tr)))
           (names (mapcar #'car calls))
           (restores (remove-if-not (lambda (call)
                                      (and (equal "lisp-edit-form" (car call))
                                           (not (search "BAD" (or (gethash "content" (cdr call)) "")))))
                                    calls))
           (last-restore (car (last restores))))
      (ok (not (find "fs-write-file" names :test #'equal)) "no whole-file write")
      (ok last-restore)
      (when last-restore
        (ok (equal "src/main.lisp" (gethash "file_path" (cdr last-restore))))
        (ok (equal "replace" (gethash "operation" (cdr last-restore))))
        (ok (search (gethash "content" (cdr last-restore)) *hist-source*)
            "the restore writes the form's original text"))
      ;; the restore precedes the clean gate's kill→load→test
      (ok (< (position last-restore calls)
             (position "pool-kill-worker" names :test #'equal)))
      (ok (equal *hist-source* (tt-source tr)) "the file ends as it started"))))

(deftest clause-retry-restores-snapshot-before-repatching
  ;; A clause edit lands (its lisp-patch-form old_text is anchored on
  ;; the pre-edit snapshot), the check fails, and the retry must NOT
  ;; re-patch directly: the original clause text no longer exists on
  ;; disk, so every re-patch would fail until K is spent. The FSM must
  ;; first write the snapshot back (fs-write-file) and only then
  ;; re-patch — the second lisp-patch-form's old_text again matches
  ;; the on-disk text.
  (let ((clause-source (format nil "(defpackage #:clause-demo/main~%~:
  (:use #:cl)~%~:
  (:import-from #:util-pkg~%~:
                #:add-1)~%~:
  (:export #:bump))~2%~:
(in-package #:clause-demo/main)~2%~:
(defun bump (n) (add-one n))"))
        (calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system prompt))
             (incf calls)
             (if (= calls 1)
                 "(:import-from #:util-pkg #:the-BAD-guess)"
                 "(:import-from #:util-pkg #:add-one)")))
      (with-template-kernel (kernel
                             :targets (list (make-edit-target
                                             :kind :defpackage-clause
                                             :symbol "ADD-ONE"
                                             :file "src/main.lisp"
                                             :form-type "defpackage"
                                             :form-name "clause-demo/main"
                                             :payload (list :clause-key
                                                            :import-from)))
                             :class-text ""
                             :symbols '(("clause-demo/main" . "ADD-ONE"))
                             :source clause-source
                             :snippet-fn #'snip
                             :transport-var tr)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 60)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        (let* ((calls-chrono (reverse (tt-calls tr)))
               (patches (loop for c in calls-chrono for i from 0
                              when (equal "lisp-patch-form" (car c))
                                collect i))
               (writes (loop for c in calls-chrono for i from 0
                             when (equal "lisp-edit-form" (car c))
                               collect i)))
          (ok (= 2 (length patches)))
          ;; a restore edit sits between the two patches...
          (let ((between (remove-if-not (lambda (i)
                                          (< (first patches) i
                                             (second patches)))
                                        writes)))
            (ok (= 1 (length between))
                "one restore lisp-edit-form between the two lisp-patch-form calls")
            ;; ...and puts the defpackage's exact pre-edit text back
            (when between
              (let ((args (cdr (nth (first between) calls-chrono))))
                (ok (equal "src/main.lisp" (gethash "file_path" args)))
                (ok (equal "defpackage" (gethash "form_type" args)))
                (ok (equal "replace" (gethash "operation" args)))
                (ok (search (gethash "content" args) clause-source))
                (ok (search "#:add-1)" (gethash "content" args))))))
          ;; the second patch anchors on the ORIGINAL clause text again
          (let ((args2 (cdr (nth (second patches) calls-chrono))))
            (ok (equal (format nil "(:import-from #:util-pkg~%~:
                #:add-1)")
                       (gethash "old_text" args2)))
            (ok (equal "(:import-from #:util-pkg #:add-one)"
                       (gethash "new_text" args2)))))))))

(deftest same-file-sibling-fix-survives-retry-restore
  ;; Two targets in ONE file: A (sib-a's :import-from) resolves, then
  ;; B (sib-b's :export) lands a wrong clause and retries. B's retry
  ;; restore must write back the POST-A text — the snapshot must have
  ;; been refreshed when A resolved. Restoring the stale pre-A snapshot
  ;; would roll back A's landed fix (the overwrite-safety contract
  ;; %overload-resolved-p's KNOWN LIMITATION declares).
  (let ((sib-source (format nil "(defpackage #:sib-a~%~:
  (:use #:cl)~%~:
  (:import-from #:util-pkg~%~:
                #:add-1)~%~:
  (:export #:bump))~2%~:
(defpackage #:sib-b~%~:
  (:use #:cl)~%~:
  (:export #:main-b))~2%~:
(in-package #:sib-a)"))
        (b-calls 0))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (if (search "IMPORT-FROM" prompt :test #'char-equal)
                 "(:import-from #:util-pkg #:add-one)"
                 (progn
                   (incf b-calls)
                   (if (= b-calls 1)
                       "(:export #:the-BAD-export)"
                       "(:export #:main-b #:scale-b)")))))
      (with-template-kernel (kernel
                             :targets (list (make-edit-target
                                             :kind :defpackage-clause
                                             :symbol "ADD-ONE"
                                             :file "src/main.lisp"
                                             :form-type "defpackage"
                                             :form-name "sib-a"
                                             :payload (list :clause-key
                                                            :import-from))
                                            (make-edit-target
                                             :kind :defpackage-clause
                                             :symbol "SCALE-B"
                                             :file "src/main.lisp"
                                             :form-type "defpackage"
                                             :form-name "sib-b"
                                             :payload (list :clause-key
                                                            :export)))
                             :class-text ""
                             :symbols '(("sib-a" . "ADD-ONE")
                                        ("sib-b" . "SCALE-B"))
                             :source sib-source
                             :snippet-fn #'snip
                             :transport-var tr)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 80)
          (ok (eq :done status))
          (ok (and (stringp reason) (search "clean" reason))))
        (let* ((calls-chrono (reverse (tt-calls tr)))
               (b-patches (loop for c in calls-chrono for i from 0
                                when (and (equal "lisp-patch-form" (car c))
                                          (equal "sib-b"
                                                 (gethash "form_name" (cdr c))))
                                  collect i))
               (writes (loop for c in calls-chrono for i from 0
                             when (equal "lisp-edit-form" (car c))
                               collect i)))
          (ok (= 2 (length b-patches)))
          (let ((between (remove-if-not (lambda (i)
                                          (< (first b-patches) i
                                             (second b-patches)))
                                        writes)))
            (ok (= 1 (length between))
                "one restore edit between B's two patches")
            (when between
              (let ((args (cdr (nth (first between) calls-chrono))))
                ;; the restore touches B's defpackage only, with its
                ;; original clause, never A's landed fix
                (ok (equal "sib-b" (gethash "form_name" args)))
                (ok (search "(:export #:main-b)" (gethash "content" args)))
                (ok (not (search "the-BAD-export" (gethash "content" args)))))))
          ;; A's fix is still on disk at the end
          (ok (search "#:add-one" (tt-source tr)))
          (ok (not (search "#:add-1" (tt-source tr)))))))))

(deftest refresh-read-failure-degrades-to-no-restore
  ;; When the post-resolve snapshot refresh read fails, the STALE
  ;; snapshot must be dropped, not kept — keeping it would let a later
  ;; same-file target restore pre-A text over A's landed fix. With the
  ;; snapshot gone, B's retries and park skip the restore write
  ;; entirely (the established snapshot-less semantics).
  (let ((sib-source (format nil "(defpackage #:sib-a~%~:
  (:use #:cl)~%~:
  (:import-from #:util-pkg~%~:
                #:add-1)~%~:
  (:export #:bump))~2%~:
(in-package #:sib-a)~2%~:
(defun scale-it (n) n)")))
    (flet ((snip (system prompt)
             (declare (ignore system))
             (if (search "IMPORT-FROM" prompt :test #'char-equal)
                 "(:import-from #:util-pkg #:add-one)"
                 "(progn 'BAD 0)")))
      (with-template-kernel (kernel
                             :targets (list (make-edit-target
                                             :kind :defpackage-clause
                                             :symbol "ADD-ONE"
                                             :file "src/main.lisp"
                                             :form-type "defpackage"
                                             :form-name "sib-a"
                                             :payload (list :clause-key
                                                            :import-from))
                                            (make-fix-target
                                             :symbol "SCALE-B"
                                             :file "src/main.lisp"
                                             :form-type "defun"
                                             :form-name "scale-it"
                                             :head "scale-it (n)"
                                             :contract "scale it"))
                             :class-text ""
                             :symbols '(("sib-a" . "ADD-ONE")
                                        ("scale-it" . "SCALE-B"))
                             :source sib-source
                             :snippet-fn #'snip
                             :transport-var tr)
        ;; the initial snapshot read succeeds; the refresh read fails
        (setf (tt-fail-reads-after tr) 1)
        (multiple-value-bind (status reason) (run-kernel kernel :max-steps 80)
          (ok (eq :given-up status))
          (ok (and (stringp reason) (search "SCALE-B" reason))))
        (let ((names (%tt-call-names tr)))
          ;; no restore write anywhere: B's retries and park must skip
          ;; it once the stale snapshot is dropped
          (ok (not (find "fs-write-file" names :test #'equal)))
          ;; exactly two reads: the initial snapshot + the failed refresh
          (ok (= 2 (count "fs-read-file" names :test #'equal))))))))

(deftest park-before-edit-skips-restore
  ;; A target that never produces a valid candidate (extract always
  ;; fails) parks WITHOUT any restore write — its file was never edited.
  (with-template-kernel (kernel :targets (list (first (%hist-targets)))
                                :class-text *hist-class*
                                :symbols (list (first *hist-symbols*))
                                :snippet-fn (lambda (system prompt)
                                              (declare (ignore system prompt))
                                              "no code here at all")
                                :source "ORIGINAL-SOURCE"
                                :transport-var tr)
    (let ((policy (kernel-policy kernel)))
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 60)
        (ok (eq :given-up status))
        (ok (and (stringp reason) (search "OBSERVE" reason))))
      (let ((names (%tt-call-names tr)))
        (ok (not (find "fs-write-file" names :test #'equal)))
        (ok (not (find "lisp-edit-form" names :test #'equal))))
      (ok (equal '(("OBSERVE" . "could not produce a valid candidate"))
                 (policy-parked policy))))))

(deftest snapshot-read-error-skips-storage-and-restore
  ;; A failed :snapshot read (isError) must store NOTHING — the error
  ;; text must never be written back as source. The edit proceeds
  ;; snapshot-less, retries do not re-issue the read (the file is now
  ;; edited), and the eventual park skips the restore write.
  (with-template-kernel (kernel :targets (list (first (%hist-targets)))
                                :class-text *hist-class*
                                :symbols (list (first *hist-symbols*))
                                :snippet-fn (lambda (system prompt)
                                              (declare (ignore system prompt))
                                              "(progn 'BAD 0)")
                                :source "ORIGINAL-SOURCE"
                                :transport-var tr)
    (setf (tt-read-fail-p tr) t)
    (let ((policy (kernel-policy kernel)))
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 60)
        (ok (eq :given-up status))
        (ok (and (stringp reason) (search "OBSERVE" reason))))
      (ok (zerop (hash-table-count (policy-snapshots policy))))
      (let ((names (%tt-call-names tr)))
        ;; retries must not re-issue the snapshot read on the edited file
        (ok (= 1 (count "fs-read-file" names :test #'equal)))
        (ok (not (find "fs-write-file" names :test #'equal)))))))

(deftest non-body-target-snapshots-before-generation
  ;; A non-:body target must capture its file's pre-edit snapshot BEFORE
  ;; the first snippet call, so the prompt can quote the original
  ;; definition; the 2-arg snippet-fn receives the kind's own system
  ;; prompt and a user prompt carrying the definition and the baseline
  ;; failure summary.
  (let ((source (format nil "(in-package :cl-user)~2%(defun farewel (name)~%  (format nil \"Bye ~~A\" name))"))
        (captured-system nil)
        (captured-prompt nil))
    (with-template-kernel (kernel :targets (list (make-edit-target
                                                  :kind :head
                                                  :symbol "FAREWELL"
                                                  :file "src/main.lisp"
                                                  :form-type "defun"
                                                  :form-name "farewel"))
                                  :class-text ""
                                  :symbols '(("farewel" . "FAREWELL"))
                                  :snippet-fn (lambda (system prompt)
                                                (setf captured-system system
                                                      captured-prompt prompt)
                                                "farewell (name)")
                                  :source source
                                  :transport-var tr)
      (let ((policy (kernel-policy kernel)))
        ;; :init → baseline load; :disc-baseline-test → baseline run-tests
        (kernel-step kernel)
        (kernel-step kernel)
        ;; the head target's FIRST action is the snapshot read — no
        ;; snippet call has happened yet
        (kernel-step kernel)
        (ok (eq :snapshot (policy-state policy)))
        (ok (null captured-prompt))
        (destructuring-bind (tool . args) (first (tt-calls tr))
          (ok (equal "fs-read-file" tool))
          (ok (equal "src/main.lisp" (gethash "path" args))))
        ;; feeding the canned file text back: the prompt quotes the
        ;; original definition and the baseline failure summary
        (kernel-step kernel)
        (ok (stringp captured-prompt))
        (ok (search "(defun farewel (name)" captured-prompt))
        (ok (search "histogram-counts" captured-prompt))
        (ok (and (stringp captured-system)
                 (search "definition-header oracle" captured-system)))
        ;; the emitted edit preserves the body under the corrected header
        (ok (eq :await-edit (policy-state policy)))
        (destructuring-bind (tool . args) (first (tt-calls tr))
          (ok (equal "lisp-edit-form" tool))
          (ok (uiop:string-prefix-p "(defun farewell (name)"
                                    (gethash "content" args)))
          (ok (search "(format nil \"Bye ~A\" name))"
                      (gethash "content" args))))
        ;; and the run still drives to :done through the clean gate
        (ok (eq :done (run-kernel kernel :max-steps 60)))))))

(defclass lost-template () ()
  (:documentation "Test-only template kind whose TEMPLATE-EDIT-DECISION
can never locate its target."))

(defmethod template-system-prompt ((template lost-template))
  "You are the lost-template oracle.")

(defmethod template-prompt ((template lost-template) target
                            &key class-text feedback failed-tests goal)
  (declare (ignore class-text feedback failed-tests goal))
  (format nil "fill the hole for ~A" (target-symbol target)))

(defmethod template-extract ((template lost-template) raw target &key package)
  (declare (ignore target package))
  (values raw nil nil))

(defmethod template-edit-decision ((template lost-template) target candidate
                                   &key file-text)
  (declare (ignore target candidate file-text))
  (values nil "cannot locate"))

(deftest unlocatable-template-kind-parks-with-feedback
  ;; Task-3 uncovered branch: a template kind whose TEMPLATE-EDIT-DECISION
  ;; always returns (values nil feedback) consumes the K attempt budget,
  ;; parks with that feedback, and never emits an edit decision.
  (let ((calls 0))
    (unwind-protect
        (progn
          (register-template :lost (make-instance 'lost-template))
          (let ((targets (list (make-edit-target
                                :kind :lost :symbol "LOST-SYM"
                                :file "src/main.lisp"
                                :form-type "defmethod"
                                :form-name "lost ((x t))"
                                :head "lost ((x t))")))
                (symbols '(("lost ((x t))" . "LOST-SYM"))))
            (with-template-kernel (kernel :targets targets
                                          :class-text ""
                                          :symbols symbols
                                          :snippet-fn (lambda (system prompt)
                                                        (declare
                                                         (ignore system prompt))
                                                        (incf calls)
                                                        "(fill-hole)")
                                          :source "ORIGINAL-SOURCE"
                                          :transport-var tr)
              (let ((policy (kernel-policy kernel)))
                (multiple-value-bind (status reason)
                    (run-kernel kernel :max-steps 60)
                  (ok (eq :given-up status))
                  (ok (and (stringp reason) (search "LOST-SYM" reason))))
                (ok (equal '(("LOST-SYM" . "cannot locate"))
                           (policy-parked policy)))
                ;; one snippet call per edit-decision attempt, K in total
                (ok (= 3 calls))
                (let ((names (%tt-call-names tr)))
                  (ok (not (find "lisp-edit-form" names :test #'equal)))
                  (ok (not (find "lisp-patch-form" names :test #'equal))))))))
      (remhash :lost *templates*))))

(defclass marker-oracle (cl-harness/src/agent/oracle:oracle) ())

(deftest acceptance-oracles-join-the-final-clean-gate
  (let ((policy (make-instance 'template-fix-policy
                               :system "s" :test-system "s/tests"
                               :snippet-fn (constantly "")
                               :acceptance-oracles-fn
                               (lambda (mode)
                                 (declare (ignore mode))
                                 (list (make-instance 'marker-oracle))))))
    (ok (typep (cl-harness/src/agent/template-policy::%clean-oracle policy)
               'cl-harness/src/agent/all-of-oracle:all-of-oracle)))
  (ok (typep (cl-harness/src/agent/template-policy::%clean-oracle
              (make-instance 'template-fix-policy :system "s" :test-system "s/tests"
                                                  :snippet-fn (constantly "")))
             'cl-harness/src/agent/verification-oracle:verification-oracle)))

;;; --- contract targets (cl-spec oracle design §2.4) ---------------------------

(defclass contract-transport (template-transport) ()
  (:documentation "TEMPLATE-TRANSPORT whose cl-spec batch answers are the
real golden responses for the clamp contract: red until an edit to clamp
lands, green after."))

(defmethod transport-send-request ((transport contract-transport) body)
  (let* ((parsed (yason:parse body))
         (params (gethash "params" parsed)))
    (if (and (equal (gethash "method" parsed) "tools/call")
             (equal (gethash "name" params) "spec-check-batch"))
        (progn
          (push (cons "spec-check-batch" (gethash "arguments" params)) (tt-calls transport))
          (%tt-encode (gethash "id" parsed)
                      (gethash "result"
                               (read-golden
                                "e22cf9e" :spec
                                (if (loop for name being the hash-keys of (tt-resolved transport)
                                            using (hash-value resolved)
                                          thereis (and resolved (string-equal name "clamp")))
                                    "batch-green" "batch-red")))))
        (call-next-method))))

(defparameter *clamp-source*
  (format nil "~{~A~%~}"
          (list "(defpackage #:clh-compat-clamp/src/main (:use #:cl) (:export #:clamp))"
                "(in-package #:clh-compat-clamp/src/main)"
                "(defun clamp (x lo hi)"
                "  \"Return X limited to the closed interval [LO, HI].\""
                "  (cond ((< x lo) lo) ((> x hi) lo) (t x)))")))

(defmacro with-contract-kernel ((kernel transport snippet-fn) &body body)
  "Run BODY with KERNEL driving a template-fix-policy over *CLAMP-SOURCE*
through a CONTRACT-TRANSPORT bound to TRANSPORT; the clamp function contract
is the acceptance, its baseline captured first (as run-fixture does)."
  `(uiop:with-temporary-file (:pathname log-path :type "jsonl")
     (uiop:delete-file-if-exists log-path)
     (let* ((,transport (make-instance 'contract-transport :source *clamp-source*))
            (log (open-event-log log-path))
            (environment (make-cl-mcp-environment :client (make-mcp-client ,transport)
                                                  :condition :runtime-native :event-log log))
            (acceptance (contract-acceptance :spec-system "clh-compat-clamp/specs"
                                             :functions '("clh-compat-clamp/src/main::clamp")))
            (,kernel (make-kernel
                      :environment environment :event-log log
                      :policy (make-instance 'template-fix-policy
                                             :system "s" :test-system "s/tests"
                                             :source-files (list "src/main.lisp")
                                             :snippet-fn ,snippet-fn
                                             :acceptance-oracles-fn acceptance))))
       (capture-contract-baseline (first (funcall acceptance :incremental)) environment)
       ,@body)))

(deftest contract-targets-come-from-failing-function-contracts-only
  (flet ((item (&rest plist) (alexandria:plist-hash-table plist :test #'equal)))
    (let* ((source (format nil "~A(defun lower (x) x)~%" *clamp-source*))
           (evidence
             (item "items"
                   (list (item "name" "CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP" "kind" "contract"
                               "status" "failed" "failure_reason" "postcondition"
                               "counterexample" "X=93 LO=0 HI=1" "seed" "42")
                         ;; a property names no production function
                         (item "name" "CLH-COMPAT-CLAMP/SPECS/MAIN::CLAMP-HITS-THE-UPPER-BOUND"
                               "kind" "property" "status" "failed")
                         ;; no defun for it in the sources
                         (item "name" "CLH-COMPAT-CLAMP/SRC/MAIN::GHOST" "kind" "contract"
                               "status" "failed")
                         ;; holds already
                         (item "name" "CLH-COMPAT-CLAMP/SRC/MAIN::LOWER" "kind" "contract"
                               "status" "passed"))))
           (targets (contract-targets evidence (list (cons "src/main.lisp" source))))
           (target (first targets)))
      (ok (= 1 (length targets)) "only the failing contract whose defun exists")
      (ok (equal "CLAMP" (target-symbol target)))
      (ok (equal "src/main.lisp" (target-file target)))
      (ok (equal "defun" (target-form-type target)))
      (ok (equal "clamp (x lo hi)" (target-head target)))
      (ok (search "postcondition" (target-contract target)))
      (ok (search "on X=93 LO=0 HI=1 (seed 42)" (target-contract target)))
      (ok (eql 0 (search "(defun clamp" (target-original-body target))))
      (ng (search "lower" (target-original-body target)) "only clamp's own definition")
      (ok (equal "CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP" (getf (target-payload target) :contract))))))

(deftest a-failing-contract-becomes-the-target-and-its-contract-judges-the-fix
  ;; Tests are green and no stub exists (family F-B): without contracts the
  ;; template dial has nothing to fix. The failing function contract names
  ;; the target, the prompt quotes the current definition and the shrunk
  ;; counterexample, and the target is judged by that contract, not run-tests.
  (let ((prompts '()))
    (with-contract-kernel (kernel transport (lambda (system user)
                                              (declare (ignore system))
                                              (push user prompts)
                                              "(max lo (min hi x))"))
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 60)
        (ok (eq :done status) (format nil "status ~A (~A)" status reason))
        (ok (= 1 (length prompts)) "one generation: the first body satisfied the contract")
        (ok (search "X=93" (first prompts)) "the counterexample reached the prompt")
        (ok (search "((> x hi) lo)" (first prompts)) "the prompt quotes the current definition")
        (let ((calls (%tt-call-names transport))
              (batches (reverse (remove "spec-check-batch" (tt-calls transport)
                                        :key #'car :test-not #'equal))))
          (ok (member "lisp-edit-form" calls :test #'equal))
          (ok (search "\"Return X limited to the closed interval [LO, HI].\""
                      (gethash "content" (cdr (find "lisp-edit-form" (tt-calls transport)
                                                    :key #'car :test #'equal))))
              "the edit keeps the definition's docstring")
          (ok (= 2 (count "run-tests" calls :test #'equal))
              "baseline and clean gate only: the target was judged by its contract")
          ;; mission baseline, discovery, the target's own check, the clean gate
          (ok (= 4 (length batches)))
          (ok (equal '("CLH-COMPAT-CLAMP/SRC/MAIN::CLAMP")
                     ;; the transport sees the request as parsed JSON
                     (coerce (gethash "functions" (cdr (third batches))) 'list))
              "the target's check asks for its contract alone"))))))

(deftest a-contract-that-keeps-failing-parks-its-target-and-gives-up
  (let ((prompts '()))
    (with-contract-kernel (kernel transport (lambda (system user)
                                              (declare (ignore system))
                                              (push user prompts)
                                              ;; BAD keeps the modeled contract red
                                              "(progn \"BAD\" x)"))
      (multiple-value-bind (status reason) (run-kernel kernel :max-steps 80)
        (ok (eq :given-up status) (format nil "status ~A (~A)" status reason))
        (ok (and (stringp reason) (search "CLAMP" reason)) "the parked target is named")
        (ok (= 3 (length prompts)) "K = 3 attempts")
        (ok (search "the contract still fails" (first prompts))
            "the new failure was fed back")
        (ok (equal *clamp-source* (tt-source transport))
            "the wrong edit was rolled back: the file ends as it started")))))
