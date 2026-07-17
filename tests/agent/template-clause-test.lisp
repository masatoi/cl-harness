;;;; tests/agent/template-clause-test.lisp
;;;;
;;;; Unit tests for src/agent/template-clause.lisp: reader-positioned
;;;; clause location inside a defpackage form and the
;;;; :defpackage-clause template's extract / edit-decision protocol
;;;; methods.

(defpackage #:cl-harness/tests/agent/template-clause-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/kernel
                #:decision-tool
                #:decision-arguments
                #:decision-reason)
  (:import-from #:cl-harness/src/agent/template-protocol
                #:make-edit-target
                #:find-template
                #:template-prompt
                #:template-extract
                #:template-edit-decision)
  (:import-from #:cl-harness/src/agent/template-clause
                #:locate-clause))

(in-package #:cl-harness/tests/agent/template-clause-test)

(defun %clause-target ()
  (make-edit-target :kind :defpackage-clause :symbol "ADD-ONE"
                    :file "src/main.lisp" :form-type "defpackage"
                    :form-name "missing-import-src/src/main"
                    :payload (list :clause-key :import-from)))

(defun %014-file-text ()
  "A 014-shaped file: a defpackage whose :import-from clause spans two
lines (second line indented) and names a misspelled symbol, then
in-package and a defun. (~:<Newline> continuations keep the source
lines' leading whitespace, unlike plain ~<Newline>.)"
  (format nil "(defpackage #:missing-import-src/src/main~%~:
  (:use #:cl)~%~:
  (:import-from #:missing-import-src/src/util~%~:
                #:add-1)~%~:
  (:export #:bump-twice))~2%~:
(in-package #:missing-import-src/src/main)~2%~:
(defun bump-twice (n)~%  (add-one (add-one n)))"))

(deftest locate-clause-finds-span
  (let ((text "(defpackage #:foo (:use #:cl) (:import-from #:bar #:baz) (:export #:e))"))
    (multiple-value-bind (clause-text start end)
        (locate-clause text :import-from (find-package :cl-user))
      (ok (equal "(:import-from #:bar #:baz)" clause-text))
      (ok (integerp start))
      (ok (integerp end))
      (ok (equal clause-text (subseq text start end))))))

(deftest locate-clause-handles-multiline-clauses
  ;; The 014 fixture layout: the :import-from clause spans two lines
  ;; with an indented continuation. The located slice must be the
  ;; exact multi-line text — it becomes lisp-patch-form's old_text,
  ;; which is whitespace-sensitive.
  (let ((text (format nil "(defpackage #:foo~%~:
  (:use #:cl)~%~:
  (:import-from #:bar~%~:
                #:baz)~%~:
  (:export #:e))")))
    (multiple-value-bind (clause-text)
        (locate-clause text :import-from (find-package :cl-user))
      (ok (equal (format nil "(:import-from #:bar~%~:
                #:baz)")
                 clause-text)))))

(deftest locate-clause-returns-nil-when-absent
  (ok (null (locate-clause "(defpackage #:foo (:use #:cl))" :import-from
                           (find-package :cl-user)))))

(deftest locate-clause-skips-clause-text-inside-strings
  ;; Clause-shaped text inside a preceding clause's STRING (e.g. a
  ;; :documentation string) must not be returned as the clause: after
  ;; reading a non-matching clause the scan resumes AFTER that whole
  ;; clause (strings included) instead of rescanning inside it.
  (let ((text (format nil "(defpackage #:foo~%~:
  (:documentation \"do not read (:export #:fake) in here\")~%~:
  (:export #:real))")))
    (multiple-value-bind (clause-text)
        (locate-clause text :export (find-package :cl-user))
      (ok (equal "(:export #:real)" clause-text)))))

(deftest clause-extract-accepts-single-clause
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "(:import-from #:bar #:quux)"
                        (%clause-target))
    (declare (ignore reason feedback))
    (ok (equal "(:import-from #:bar #:quux)" candidate))))

(deftest clause-extract-rejects-non-clause
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "(defpackage #:foo)"
                        (%clause-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest clause-extract-rejects-unknown-keyword
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "(:frobnicate #:x)"
                        (%clause-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest clause-extract-rejects-prose
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "you should add the missing export"
                        (%clause-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (stringp feedback))))

(deftest clause-extract-rejects-wrong-clause-kind
  ;; The target says :import-from; an (:export ...) reply — a valid
  ;; clause of the WRONG kind — must be rejected with feedback naming
  ;; the requested kind, never accepted and landed on the wrong clause.
  (multiple-value-bind (candidate reason feedback)
      (template-extract (find-template :defpackage-clause)
                        "(:export #:bump-twice)"
                        (%clause-target))
    (declare (ignore reason))
    (ok (null candidate))
    (ok (and (stringp feedback)
             (search "IMPORT-FROM" feedback :test #'char-equal)))))

(deftest clause-extract-rejects-empty-clause
  ;; A clause with nothing after the keyword — (:export) /
  ;; (:import-from) — can only delete names; reject it.
  (dolist (raw '("(:import-from)" "(:export)"))
    (multiple-value-bind (candidate reason feedback)
        (template-extract (find-template :defpackage-clause) raw
                          (%clause-target))
      (declare (ignore reason))
      (ok (null candidate))
      (ok (stringp feedback)))))

(deftest clause-edit-decision-is-a-patch
  (let ((file-text (%014-file-text))
        (candidate (format nil "(:import-from #:missing-import-src/src/util~%~:
                #:add-one)")))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :defpackage-clause)
                                (%clause-target) candidate
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (decision-arguments decision)))
        (ok (equal "lisp-patch-form" (decision-tool decision)))
        (ok (equal "src/main.lisp" (gethash "file_path" args)))
        (ok (equal "defpackage" (gethash "form_type" args)))
        (ok (equal "missing-import-src/src/main" (gethash "form_name" args)))
        ;; old_text is the exact located clause slice — both lines,
        ;; the continuation line's indentation included.
        (ok (equal (format nil "(:import-from #:missing-import-src/src/util~%~:
                #:add-1)")
                   (gethash "old_text" args)))
        (ok (search "#:add-1" (gethash "old_text" args)))
        (ok (equal candidate (gethash "new_text" args)))
        (ok (equal "template-fix(clause): ADD-ONE"
                   (decision-reason decision)))))))

(deftest clause-edit-decision-fails-closed-without-clause
  ;; The defpackage exists but lacks the requested clause kind.
  (multiple-value-bind (decision feedback)
      (template-edit-decision
       (find-template :defpackage-clause)
       (%clause-target)
       "(:import-from #:x #:y)"
       :file-text "(defpackage #:missing-import-src/src/main (:use #:cl))")
    (ok (null decision))
    (ok (stringp feedback))))

(deftest clause-edit-decision-fails-closed-without-defpackage
  ;; No defpackage with the target's form-name in the file text.
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :defpackage-clause)
                              (%clause-target)
                              "(:import-from #:x #:y)"
                              :file-text "(defpackage #:other (:use #:cl))")
    (ok (null decision))
    (ok (stringp feedback))))

(deftest clause-edit-decision-fails-closed-without-file-text
  ;; No snapshot text at all (the :snapshot read failed) must fail
  ;; closed with feedback, never guess a location.
  (multiple-value-bind (decision feedback)
      (template-edit-decision (find-template :defpackage-clause)
                              (%clause-target)
                              "(:import-from #:x #:y)"
                              :file-text nil)
    (ok (null decision))
    (ok (stringp feedback))))

(deftest clause-target-without-clause-key-fails-fast
  ;; A target whose payload lacks :clause-key must not build a prompt
  ;; saying "Fix the NIL clause." — the prompt omits the sentence, and
  ;; extract / edit-decision fail fast naming the missing payload key.
  (let ((tgt (make-edit-target :kind :defpackage-clause :symbol "ADD-ONE"
                               :file "src/main.lisp" :form-type "defpackage"
                               :form-name "missing-import-src/src/main"
                               :payload nil)))
    (let ((prompt (template-prompt (find-template :defpackage-clause) tgt)))
      (ok (stringp prompt))
      (ok (not (search "NIL clause" prompt))))
    (multiple-value-bind (candidate reason feedback)
        (template-extract (find-template :defpackage-clause)
                          "(:export #:a)" tgt)
      (declare (ignore reason))
      (ok (null candidate))
      (ok (search "no :clause-key" feedback)))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :defpackage-clause) tgt
                                "(:export #:a)"
                                :file-text (%014-file-text))
      (ok (null decision))
      (ok (search "no :clause-key" feedback)))))

(deftest clause-extract-rejects-unknown-clause-key-target
  ;; A payload clause-key that is PRESENT but not a known clause kind
  ;; must be rejected at extract time — otherwise a valid clause reply
  ;; passes extract and burns the K locate budget at edit-decision.
  (let ((tgt (make-edit-target :kind :defpackage-clause :symbol "ADD-ONE"
                               :file "src/main.lisp" :form-type "defpackage"
                               :form-name "missing-import-src/src/main"
                               :payload (list :clause-key "frobnicate"))))
    (multiple-value-bind (candidate reason feedback)
        (template-extract (find-template :defpackage-clause)
                          "(:import-from #:x #:y)" tgt)
      (declare (ignore reason))
      (ok (null candidate))
      (ok (and (stringp feedback)
               (search "unknown clause key" feedback))))))

(deftest clause-edit-decision-matches-string-named-defpackage
  ;; defpackage also takes string designators: (defpackage "MY-PKG" ...).
  ;; The clause template's defpackage lookup must match those too
  ;; (FIND-NAMED-SPAN itself stays symbol-only).
  (let ((tgt (make-edit-target :kind :defpackage-clause :symbol "SCALE"
                               :file "src/main.lisp" :form-type "defpackage"
                               :form-name "my-pkg"
                               :payload (list :clause-key :export)))
        (file-text "(defpackage \"MY-PKG\" (:use \"CL\") (:export \"MAIN-ENTRY\"))"))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :defpackage-clause) tgt
                                "(:export \"MAIN-ENTRY\" \"SCALE\")"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (decision-arguments decision)))
        (ok (equal "(:export \"MAIN-ENTRY\")" (gethash "old_text" args)))
        (ok (equal "(:export \"MAIN-ENTRY\" \"SCALE\")"
                   (gethash "new_text" args)))))))

(deftest clause-alias-and-string-clause-key
  ;; :clause aliases the same instance, and a payload clause-key that
  ;; arrives as a STRING (run-template-bench's parse-target JSON path)
  ;; is normalized by lookup — never interned.
  (ok (eq (find-template :defpackage-clause) (find-template :clause)))
  (let ((tgt (make-edit-target :kind :defpackage-clause :symbol "SCALE"
                               :file "src/main.lisp" :form-type "defpackage"
                               :form-name "missing-export/src/main"
                               :payload (list :clause-key "export")))
        (file-text (format nil "(defpackage #:missing-export/src/main~%~:
  (:use #:cl)~%~:
  (:export #:main-entry))")))
    (multiple-value-bind (decision feedback)
        (template-edit-decision (find-template :clause) tgt
                                "(:export #:main-entry #:scale)"
                                :file-text file-text)
      (ok (null feedback))
      (let ((args (decision-arguments decision)))
        (ok (equal "(:export #:main-entry)" (gethash "old_text" args)))
        (ok (equal "(:export #:main-entry #:scale)"
                   (gethash "new_text" args)))))))
