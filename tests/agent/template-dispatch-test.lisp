;;;; tests/agent/template-dispatch-test.lisp
;;;;
;;;; Tests for src/agent/template-dispatch.lisp: the diagnosis
;;;; dispatcher — LLM reply parsing, fail-closed target validation,
;;;; edit-target construction, and the retry loop. The FSM integration
;;;; tests (dispatch inside template-fix-policy) live in
;;;; template-policy-test.lisp with the canned transport.

(defpackage #:cl-harness/tests/agent/template-dispatch-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/template-dispatch
                #:dispatch-targets
                #:parse-dispatch-reply
                #:validate-dispatch-targets
                #:build-edit-target)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:target-kind
                #:target-symbol
                #:target-file
                #:target-form-type
                #:target-form-name
                #:target-head
                #:target-contract
                #:target-payload))

(in-package #:cl-harness/tests/agent/template-dispatch-test)

(defun %spec (&rest kv)
  (alexandria:plist-hash-table kv :test #'equal))

(deftest parse-dispatch-accepts-array-and-object
  (ok (= 2 (length (parse-dispatch-reply
                    "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"},
                      {\"template\":\"head\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"farewel\",\"symbol\":\"FAREWELL\"}]"))))
  (ok (= 1 (length (parse-dispatch-reply
                    "{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}")))))

(deftest parse-dispatch-rejects-unknown-template
  (multiple-value-bind (targets feedback)
      (parse-dispatch-reply "{\"template\":\"rewrite-everything\",\"file\":\"a\",\"symbol\":\"X\"}")
    (ok (null targets))
    (ok (stringp feedback)))
  ;; prose / non-JSON fails with feedback, not an error
  (multiple-value-bind (targets feedback)
      (parse-dispatch-reply "sorry, I think you should rewrite everything")
    (ok (null targets))
    (ok (stringp feedback)))
  ;; a JSON scalar is not a target list
  (multiple-value-bind (targets feedback)
      (parse-dispatch-reply "\"body\"")
    (ok (null targets))
    (ok (stringp feedback))))

(deftest validate-rejects-missing-form-and-test-files
  (let ((sources '(("src/main.lisp" . "(defun add (x y) 1)")
                   ("tests/main-test.lisp" . "(deftest t1 (ok t))"))))
    ;; body target naming a missing form -> rejected with feedback
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defun" "form_name" "sub" "symbol" "SUB"))
         sources)
      (ok (null valid))
      (ok (search "sub" feedback)))
    ;; test file -> rejected unless :allow-test-targets
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "tests/main-test.lisp"
                      "form_type" "defun" "form_name" "t1" "symbol" "T1"))
         sources)
      (declare (ignore feedback))
      (ok (null valid)))
    ;; a file outside the mission's sources -> rejected
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/other.lisp"
                      "form_type" "defun" "form_name" "add" "symbol" "ADD"))
         sources)
      (ok (null valid))
      (ok (search "src/other.lisp" feedback)))
    ;; insert-definition -> rejected until Task 14 registers the template
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "symbol" "MISSING"))
         sources)
      (ok (null valid))
      (ok (search "not available" feedback)))
    ;; a correct body target passes
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defun" "form_name" "add" "symbol" "ADD"))
         sources)
      (declare (ignore feedback))
      (ok (= 1 (length valid))))))

(deftest validate-enforces-per-kind-requirements
  (let ((sources
          '(("src/main.lisp"
             . "(defpackage #:demo (:use #:cl) (:export #:hi))
(in-package #:demo)
(defun farewel (name) name)"))))
    ;; a valid head spec passes
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "head" "file" "src/main.lisp"
                      "form_type" "defun" "form_name" "farewel"
                      "symbol" "FAREWELL"))
         sources)
      (ok (null feedback))
      (ok (= 1 (length valid)))
      (ok (eq :head (target-kind (first valid)))))
    ;; head/body without form_name -> rejected
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "head" "file" "src/main.lisp"
                      "form_type" "defun" "symbol" "FAREWELL"))
         sources)
      (ok (null valid))
      (ok (search "form_name" feedback)))
    ;; clause spec without clause_key -> rejected
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "defpackage-clause" "file" "src/main.lisp"
                      "form_type" "defpackage" "form_name" "demo"
                      "symbol" "HI"))
         sources)
      (ok (null valid))
      (ok (search "clause_key" feedback)))
    ;; clause spec with an unknown clause_key -> rejected
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "defpackage-clause" "file" "src/main.lisp"
                      "form_type" "defpackage" "form_name" "demo"
                      "clause_key" "frobnicate" "symbol" "HI"))
         sources)
      (ok (null valid))
      (ok (search "clause_key" feedback)))
    ;; a valid clause spec passes even without form_type, and the
    ;; clause_key arrives in the payload as a RAW STRING (no interning)
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "defpackage-clause" "file" "src/main.lisp"
                      "form_name" "demo" "clause_key" "export" "symbol" "HI"))
         sources)
      (ok (null feedback))
      (ok (= 1 (length valid)))
      (let ((tgt (first valid)))
        (ok (eq :defpackage-clause (target-kind tgt)))
        (ok (equal "export" (getf (target-payload tgt) :clause-key)))))))

(deftest validate-derives-body-heads-from-the-located-span
  ;; A dispatched body spec names only the defun (form_name "add"), but
  ;; the body template re-wraps the reply under target-head — so the
  ;; built target's head must carry the REAL lambda-list from the span
  ;; the validation located, or the edit lands a headless defun.
  (let ((sources '(("src/main.lisp" . "(defun add (x y) (- x y))"))))
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defun" "form_name" "add" "symbol" "ADD"))
         sources)
      (ok (null feedback))
      (let ((tgt (first valid)))
        (ok (equal "add (x y)" (target-head tgt)))
        ;; the matcher stays the spec's form_name
        (ok (equal "add" (target-form-name tgt))))))
  ;; defmethod: the specializer-carrying head comes from the span too
  (let ((sources
          '(("src/main.lisp"
             . "(defclass cat () ()) (defmethod speak ((animal cat)) \"woof\")"))))
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defmethod"
                      "form_name" "speak ((animal cat))" "symbol" "SPEAK"))
         sources)
      (ok (null feedback))
      (ok (equal "speak ((animal cat))" (target-head (first valid)))))))

(deftest build-edit-target-maps-kinds-and-payload
  ;; "clause" alias -> :defpackage-clause; clause_key stays a raw string
  (let ((tgt (build-edit-target
              (%spec "template" "clause" "file" "src/pkg.lisp"
                     "form_name" "demo" "symbol" "hi"
                     "clause_key" "export" "contract" "export hi"))))
    (ok (eq :defpackage-clause (target-kind tgt)))
    (ok (equal "HI" (target-symbol tgt)))
    (ok (equal "src/pkg.lisp" (target-file tgt)))
    (ok (equal "demo" (target-form-name tgt)))
    (ok (equal "defpackage" (target-form-type tgt)))
    (ok (equal "export hi" (target-contract tgt)))
    (ok (stringp (getf (target-payload tgt) :clause-key)))
    (ok (equal "export" (getf (target-payload tgt) :clause-key))))
  ;; head keeps the existing (misspelled) name as form-name/head and
  ;; upcases the test-visible symbol
  (let ((tgt (build-edit-target
              (%spec "template" "head" "file" "src/main.lisp"
                     "form_type" "defun" "form_name" "farewel"
                     "symbol" "farewell"))))
    (ok (eq :head (target-kind tgt)))
    (ok (equal "farewel" (target-form-name tgt)))
    (ok (equal "farewel" (target-head tgt)))
    (ok (equal "FAREWELL" (target-symbol tgt))))
  ;; body defaults form_type to defun; no payload without clause_key
  (let ((tgt (build-edit-target
              (%spec "template" "body" "file" "src/main.lisp"
                     "form_name" "add" "symbol" "ADD"))))
    (ok (eq :body (target-kind tgt)))
    (ok (equal "defun" (target-form-type tgt)))
    (ok (null (target-payload tgt)))))

(deftest dispatch-targets-retries-then-fails-closed
  (let* ((calls 0)
         (flaky (lambda (prompt)
                  (declare (ignore prompt))
                  (incf calls)
                  (if (< calls 3)
                      "sorry, I think you should..."
                      "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}]"))))
    (multiple-value-bind (targets reason)
        (dispatch-targets flaky "fix add" "- add-test: failed"
                          '(("src/main.lisp" . "(defun add (x y) 1)"))
                          :k 3)
      (declare (ignore reason))
      (ok (= 3 calls))
      (ok (= 1 (length targets)))
      (ok (eq :body (target-kind (first targets))))))
  (multiple-value-bind (targets reason)
      (dispatch-targets (lambda (p) (declare (ignore p)) "garbage")
                        "goal" "" '(("src/main.lisp" . "(defun add () 1)"))
                        :k 2)
    (ok (null targets))
    (ok (stringp reason))))
