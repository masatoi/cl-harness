;;;; tests/agent/template-protocol-test.lisp
;;;;
;;;; Unit tests for src/agent/template-protocol.lisp: target struct
;;;; defaults, registry, and the shared resolved-p predicate.

(defpackage #:cl-harness/tests/agent/template-protocol-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:target-kind
                #:register-template
                #:find-template
                #:*templates*
                #:default-symbol-resolved-p
                #:read-spans
                #:find-named-span
                #:definition-head-text
                #:degenerate-body-p
                #:undo-edit-arguments))

(in-package #:cl-harness/tests/agent/template-protocol-test)

(defun %result (&key failed failed-tests)
  (let ((h (make-hash-table :test 'equal)))
    (when failed (setf (gethash "failed" h) failed))
    (when failed-tests
      (setf (gethash "failed_tests" h)
            (map 'vector
                 (lambda (name)
                   (let ((e (make-hash-table :test 'equal)))
                     (setf (gethash "test_name" e) name)
                     e))
                 failed-tests)))
    h))

(deftest target-defaults-to-body-kind
  (ok (eq :body (target-kind (make-edit-target :symbol "ADD")))))

(deftest registry-round-trips-and-errors-on-unknown
  (unwind-protect
      (progn
        (register-template :test-dummy :dummy-instance)
        (ok (eq :dummy-instance (find-template :test-dummy)))
        ;; re-registering the same kind replaces the instance (last wins)
        (register-template :test-dummy :second-instance)
        (ok (eq :second-instance (find-template :test-dummy)))
        (ok (signals (find-template :no-such-kind))))
    (remhash :test-dummy *templates*)))

(deftest resolved-p-needs-positive-evidence
  (let ((tgt (make-edit-target :symbol "ADD")))
    ;; suite green
    (ok (default-symbol-resolved-p tgt (%result :failed 0)))
    ;; failures present, symbol absent
    (ok (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("other-test"))))
    ;; failures present, symbol mentioned
    (ng (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("add-returns-sum"))))
    ;; detail-less non-green is NOT resolved
    (ng (default-symbol-resolved-p tgt (%result :failed 3)))
    ;; non-hash (tool error) is NOT resolved
    (ng (default-symbol-resolved-p tgt nil))))

(deftest resolved-p-treats-system-load-sentinel-as-never-resolved
  ;; A SYSTEM-LOAD failed_tests entry means the whole test system failed
  ;; to load — no entry can carry per-symbol evidence, so this must never
  ;; read as resolved even though "SYSTEM-LOAD" never mentions the
  ;; target's symbol name (unlike a genuine test failure, which usually
  ;; does mention it somewhere in test_name/description/form/reason).
  (let ((tgt (make-edit-target :symbol "ADD")))
    (ng (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("SYSTEM-LOAD"))))
    ;; still not resolved even alongside an entry that would otherwise
    ;; clear the symbol — the system-wide failure taints the whole result
    (ng (default-symbol-resolved-p
         tgt (%result :failed 1 :failed-tests '("SYSTEM-LOAD" "other-test"))))))

(deftest mentions-ignore-package-qualifiers
  ;; cl-mcp >= 3.3 prints failure descriptions package-qualified; the
  ;; package part (often named after the very file/operator) is not a
  ;; mention of the symbol.
  (let ((strip #'cl-harness/src/agent/template-protocol::%strip-package-prefixes))
    (ok (equal "(= 5 (ADD 2 3))" (funcall strip "(= 5 (SMOKE/SRC/ADD:ADD 2 3))")))
    (ok (equal "(X)" (funcall strip "(PKG::X)")))
    (ok (equal "(:key 1)" (funcall strip "(:key 1)")))
    (ok (equal "plain text" (funcall strip "plain text"))))
  (let ((entry (alexandria:plist-hash-table
                (list "test_name" "SUB-WORKS"
                      "description" "Expect (= 1 (CALC/SRC/ADD:SUB 3 2)) to be true.")
                :test #'equal)))
    (ng (cl-harness/src/agent/template-protocol:entry-mentions-p entry "ADD"))
    (ok (cl-harness/src/agent/template-protocol:entry-mentions-p entry "SUB"))))

(deftest reader-helpers-are-reachable
  (ok (= 2 (length (read-spans "(defun a ()) (defun b ())"
                               (find-package :cl-user)))))
  (ok (degenerate-body-p '(nil))))

(deftest read-spans-flags-unbalanced-text
  (multiple-value-bind (spans error-p msg)
      (read-spans "(defun a () (" (find-package :cl-user))
    (declare (ignore spans))
    ;; error path: (values partial-spans t message)
    (ok error-p)
    (ok (stringp msg))))

(deftest find-named-span-skips-non-definition-forms
  ;; A same-named non-definition form — (defvar farewel 42),
  ;; (in-package :x) — must never satisfy the lookup: only a true
  ;; definition form (DEFINITION-FORM-P) may match, else a wrong
  ;; original-form-text reaches the prompt and burns the K budget.
  (let* ((text (format nil "(in-package :x)~2%(defvar farewel 42)~2%~
(defun farewel (name) name)"))
         (span (find-named-span text "farewel" (find-package :cl-user))))
    (ok span)
    (ok (string= "DEFUN" (symbol-name (first (first span)))))
    ;; a name that only a non-definition form carries finds nothing
    (ok (null (find-named-span "(defvar lonely 1)" "lonely"
                               (find-package :cl-user))))))

(deftest find-named-span-honors-form-type
  ;; The 013 fixture layout: the same-named defgeneric PRECEDES the
  ;; buggy defmethod. With form-type "defmethod" the lookup must return
  ;; the defmethod span, not the first same-named definition; without
  ;; form-type the first definition still wins.
  (let ((text (format nil "(defgeneric speak (animal)~%  ~
(:documentation \"Say something.\"))~2%~
(defmethod speak ((a cat))~%  (purr a))")))
    (let ((span (find-named-span text "speak" (find-package :cl-user)
                                 "defmethod")))
      (ok span)
      (ok (string= "DEFMETHOD" (symbol-name (first (first span))))))
    (ok (string= "DEFGENERIC"
                 (symbol-name
                  (first (first (find-named-span text "speak"
                                                 (find-package :cl-user)))))))
    ;; a form-type nothing carries finds nothing
    (ok (null (find-named-span text "speak" (find-package :cl-user)
                               "defun")))))

(deftest find-named-span-matches-defpackage-with-form-type
  ;; A defpackage is not DEFINITION-FORM-P, but when the caller names
  ;; the operator explicitly the form-type IS the safety filter: the
  ;; clause template needs the defpackage span for its prompt quote
  ;; and patch anchor. Without form-type the definitions-only
  ;; behavior is kept, so a defpackage still never matches by name.
  (let ((text (format nil "(in-package :x)~2%~
(defpackage #:missing-import-src/src/main~%  (:use #:cl))~2%~
(defun bump-twice (n) n)")))
    (let ((span (find-named-span text "missing-import-src/src/main"
                                 (find-package :cl-user) "defpackage")))
      (ok span)
      (ok (string= "DEFPACKAGE" (symbol-name (first (first span))))))
    (ok (null (find-named-span text "missing-import-src/src/main"
                               (find-package :cl-user))))))

(deftest definition-head-text-renders-name-and-lambda-list
  ;; the shared head renderer: `name (lambda-list)` downcased, the
  ;; shape lisp-edit-form form_name matchers and the body template's
  ;; re-wrap head both use
  (let ((package (find-package :cl-user)))
    (flet ((head-of (text)
             (definition-head-text
              (first (first (read-spans text package))) package)))
      ;; defun: the real lambda-list rides along
      (ok (equal "add (x y)" (head-of "(defun add (x y) (+ x y))")))
      ;; zero-arg defun (same rendering the stub discovery always used)
      (ok (equal "ping nil" (head-of "(defun ping () :pong)")))
      ;; defmethod: specializers included
      (ok (equal "speak ((animal cat))"
                 (head-of "(defmethod speak ((animal cat)) \"meow\")")))
      ;; defmethod with a qualifier: form_name-compatible, qualifier kept
      (ok (equal "speak :around ((animal cat))"
                 (head-of "(defmethod speak :around ((animal cat)) 1)")))
      ;; a form with no lambda-list has no head
      (ok (null (head-of "(defvar *x* 1)"))))))

(defparameter *undo-source*
  (format nil "~{~A~%~}"
          (list "(defpackage #:demo (:use #:cl) (:export #:area))"
                "(in-package #:demo)"
                "(defmethod area ((s square)) 0)"
                "(defmethod area ((c circle)) (* pi (radius c) (radius c)))"
                "(defun helper (x) x)")))

(defun %args (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(deftest undo-of-a-replace-puts-the-original-form-back
  ;; cl-mcp refuses fs-write-file over an existing .lisp file, so a
  ;; template's restore is the structural inverse of its own edit
  (let ((undo (undo-edit-arguments
               "lisp-edit-form"
               (%args "file_path" "src/main.lisp" "form_type" "defmethod"
                      "form_name" "area ((s square))" "operation" "replace"
                      "content" "(defmethod area ((s square)) (* (side s) (side s)))")
               *undo-source*)))
    (ok undo)
    (ok (equal "replace" (gethash "operation" undo)))
    (ok (equal "src/main.lisp" (gethash "file_path" undo)))
    (ok (equal "defmethod" (gethash "form_type" undo)))
    ;; the overload that was edited, not its sibling
    (ok (equal "area ((s square))" (gethash "form_name" undo)))
    (ok (equal "(defmethod area ((s square)) 0)" (gethash "content" undo)))))

(deftest undo-of-a-head-edit-finds-the-form-by-its-new-head
  (let ((undo (undo-edit-arguments
               "lisp-edit-form"
               (%args "file_path" "src/main.lisp" "form_type" "defun"
                      "form_name" "helper" "operation" "replace"
                      "content" "(defun helper (x &optional y) (list x y))")
               *undo-source*)))
    (ok (equal "helper" (gethash "form_name" undo)))
    (ok (equal "(defun helper (x) x)" (gethash "content" undo))))
  (let ((undo (undo-edit-arguments
               "lisp-edit-form"
               (%args "file_path" "src/main.lisp" "form_type" "defmethod"
                      "form_name" "area ((s square))" "operation" "replace"
                      "content" "(defmethod area ((s rectangle)) 1)")
               *undo-source*)))
    (ok (equal "area ((s rectangle))" (gethash "form_name" undo)))
    (ok (equal "(defmethod area ((s square)) 0)" (gethash "content" undo)))))

(deftest undo-of-an-insert-deletes-the-inserted-form
  (let ((undo (undo-edit-arguments
               "lisp-edit-form"
               (%args "file_path" "src/main.lisp" "form_type" "defun"
                      "form_name" "helper" "operation" "insert_after"
                      "content" "(defun scale (x k) (* x k))")
               *undo-source*)))
    (ok (equal "delete" (gethash "operation" undo)))
    (ok (equal "defun" (gethash "form_type" undo)))
    (ok (equal "scale" (gethash "form_name" undo)))))

(deftest undo-of-a-patch-replaces-the-form-with-its-original
  (let ((undo (undo-edit-arguments
               "lisp-patch-form"
               (%args "file_path" "src/main.lisp" "form_type" "defpackage"
                      "form_name" "demo" "old_text" "(:export #:area)"
                      "new_text" "(:export #:area #:perimeter)")
               *undo-source*)))
    (ok (equal "replace" (gethash "operation" undo)))
    (ok (equal "defpackage" (gethash "form_type" undo)))
    (ok (equal "demo" (gethash "form_name" undo)))
    (ok (equal "(defpackage #:demo (:use #:cl) (:export #:area))" (gethash "content" undo)))))

(deftest undo-is-nil-when-the-original-form-is-not-in-the-snapshot
  (ok (null (undo-edit-arguments
             "lisp-edit-form"
             (%args "file_path" "src/main.lisp" "form_type" "defun" "form_name" "ghost"
                    "operation" "replace" "content" "(defun ghost () 1)")
             *undo-source*)))
  (ok (null (undo-edit-arguments "fs-write-file" (%args "path" "src/main.lisp") *undo-source*))))
