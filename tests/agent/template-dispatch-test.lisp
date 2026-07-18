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

(deftest parse-dispatch-accepts-fenced-json
  ;; models love markdown fences; the parse path strips one
  (let ((specs (parse-dispatch-reply
                (format nil "```json~%~
[{\"template\":\"body\",\"file\":\"src/main.lisp\",~
\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}]~%```"))))
    (ok (= 1 (length specs)))
    (ok (equal "body" (gethash "template" (first specs))))))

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

(deftest validate-enforces-insert-definition-requires-undefined-symbol
  ;; insert-definition's whole point is a symbol that exists NOWHERE in
  ;; source yet — the harness anchors the new definition itself, so the
  ;; only fail-closed check is "does this name already have a
  ;; definition anywhere in the mission's sources."
  (let ((sources '(("src/main.lisp" . "(defun total (numbers) (reduce #'+ numbers)) ~
")
                   ("src/other.lisp" . "(defclass widget () ())"))))
    ;; a genuinely undefined symbol validates
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "form_type" "defun" "symbol" "AVERAGE"))
         sources)
      (ok (null feedback))
      (ok (= 1 (length valid)))
      (ok (eq :insert-definition (target-kind (first valid))))
      (ok (equal "AVERAGE" (target-symbol (first valid)))))
    ;; a symbol already defined in the SAME file is rejected
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "form_type" "defun" "symbol" "TOTAL"))
         sources)
      (ok (null valid))
      (ok (search "already" feedback))
      (ok (search "total" (string-downcase feedback))))
    ;; a symbol already defined in a DIFFERENT mission source file is
    ;; rejected too — insert-definition checks ALL sources, not just
    ;; the target's own file
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "form_type" "defclass" "symbol" "WIDGET"))
         sources)
      (ok (null valid))
      (ok (search "already" feedback)))))

(deftest validate-insert-definition-allows-a-new-method-on-an-existing-generic
  ;; the 017 shape: AREA already has a DEFGENERIC and a sibling DEFMETHOD
  ;; (circle) — inserting a NEW method (rect) for the SAME generic name
  ;; is exactly what insert-definition is for and must NOT be rejected
  ;; as "already defined." Methods legitimately share a generic's name;
  ;; only non-method kinds (defun/defclass/defmacro) are true duplicates.
  (let ((sources
          '(("src/main.lisp"
             . "(defclass circle () ())
(defclass rect () ())
(defgeneric area (shape))
(defmethod area ((shape circle)) 1)"))))
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "form_type" "defmethod" "symbol" "area"))
         sources)
      (ok (null feedback))
      (ok (= 1 (length valid)))
      (ok (eq :insert-definition (target-kind (first valid))))
      (ok (equal "AREA" (target-symbol (first valid)))))
    ;; a non-method kind sharing the name is still a true duplicate and
    ;; is rejected — inserting a SECOND defun named area, say, makes no
    ;; sense even if some other AREA exists
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "insert-definition" "file" "src/main.lisp"
                      "form_type" "defun" "symbol" "area"))
         sources)
      (ok (null valid))
      (ok (search "already" feedback)))))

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

(deftest validate-accepts-defpackage-nicknames-and-normalizes
  ;; A clause spec may name the package by a :nicknames entry (models
  ;; copy the nickname from (in-package ...) or test files); it must
  ;; validate and the built target's form-name must be the PRIMARY name
  ;; so the clause template's defpackage locator finds it.
  (let ((sources
          '(("src/main.lisp"
             . "(defpackage #:missing-import-src/src/main
  (:nicknames #:missing-import-src)
  (:use #:cl)
  (:export #:bump-twice))
(in-package #:missing-import-src/src/main)
(defun bump-twice (n) n)"))))
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "defpackage-clause" "file" "src/main.lisp"
                      "form_name" "missing-import-src"
                      "clause_key" "export" "symbol" "BUMP-TWICE"))
         sources)
      (ok (null feedback))
      (ok (equal "missing-import-src/src/main"
                 (target-form-name (first valid)))))
    ;; a name that is neither primary nor nickname is rejected, and the
    ;; feedback names the file's actual defpackages
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "defpackage-clause" "file" "src/main.lisp"
                      "form_name" "no-such-package"
                      "clause_key" "export" "symbol" "BUMP-TWICE"))
         sources)
      (ok (null valid))
      (ok (search "missing-import-src/src/main" feedback)))))

(deftest validate-verifies-specializer-form-names-against-heads
  ;; the classic dispatch mistake: form_name written as the WISHED
  ;; post-fix header instead of the existing one — bare-name matching
  ;; alone would accept it and lisp-edit-form would then miss on every
  ;; attempt, burning K silently
  (let ((sources
          '(("src/main.lisp"
             . "(defclass animal () ()) (defclass dog (animal) ())
(defmethod bark ((a animal)) :generic)
(defmethod bark ((a dog)) :woof)"))))
    ;; (a) no such specializer -> rejected, existing heads listed
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defmethod"
                      "form_name" "bark ((d cat))" "symbol" "BARK"))
         sources)
      (ok (null valid))
      (ok (search "bark ((a animal))" feedback))
      (ok (search "bark ((a dog))" feedback))
      (ok (search "EXISTING" feedback)))
    ;; (b) among same-named methods the matching specializer resolves to
    ;; THAT span — head and matcher agree and are canonically printed
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defmethod"
                      "form_name" "bark ((A DOG))" "symbol" "BARK"))
         sources)
      (ok (null feedback))
      (let ((tgt (first valid)))
        (ok (equal "bark ((a dog))" (target-head tgt)))
        (ok (equal "bark ((a dog))" (target-form-name tgt)))))
    ;; the first-listed method resolves to its own head too
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "defmethod"
                      "form_name" "bark ((a animal))" "symbol" "BARK"))
         sources)
      (ok (null feedback))
      (ok (equal "bark ((a animal))" (target-head (first valid)))))))

(deftest validate-guides-wrong-form-type-vocabulary
  ;; a form_type outside the lisp vocabulary ("function") must not read
  ;; as "the name does not exist" — the form is there; the feedback
  ;; must steer the model to the real operator
  (let ((sources '(("src/main.lisp" . "(defun add (x y) (+ x y))"))))
    (multiple-value-bind (valid feedback)
        (validate-dispatch-targets
         (list (%spec "template" "body" "file" "src/main.lisp"
                      "form_type" "function" "form_name" "add"
                      "symbol" "ADD"))
         sources)
      (ok (null valid))
      (ok (search "form_type" feedback))
      (ok (search "\"defun\"" feedback)))))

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

(deftest dispatch-targets-feeds-back-model-call-errors
  ;; a judge-fn error is converted to corrective feedback and retried,
  ;; never propagated
  (let* ((calls 0)
         (prompts '())
         (judge (lambda (prompt)
                  (push prompt prompts)
                  (incf calls)
                  (if (= calls 1)
                      (error "connection reset")
                      "[{\"template\":\"body\",\"file\":\"src/main.lisp\",\"form_type\":\"defun\",\"form_name\":\"add\",\"symbol\":\"ADD\"}]"))))
    (multiple-value-bind (targets reason)
        (dispatch-targets judge "goal" ""
                          '(("src/main.lisp" . "(defun add (x y) 1)"))
                          :k 3)
      (declare (ignore reason))
      (ok (= 1 (length targets)))
      (ok (= 2 calls))
      ;; the retry prompt carried the model-call-error feedback
      (ok (search "model call error" (first prompts)))
      (ok (search "connection reset" (first prompts))))))
