;;;; tests/agent/all-of-oracle-test.lisp
;;;;
;;;; The conjunction oracle that turns "tests green" into "tests green AND
;;;; the acceptance contracts verified" at a dial's gates.

(defpackage #:cl-harness/tests/agent/all-of-oracle-test
  (:use #:cl #:rove)
  (:import-from #:cl-harness/src/agent/oracle
                #:oracle
                #:oracle-name
                #:evaluate
                #:make-verdict
                #:verdict-pass-p
                #:verdict-reason
                #:verdict-oracle
                #:verdict-evidence)
  (:import-from #:cl-harness/src/agent/all-of-oracle
                #:all-of-oracle))

(in-package #:cl-harness/tests/agent/all-of-oracle-test)

(defclass scripted-oracle (oracle)
  ((name :initarg :name :reader %name)
   (pass :initarg :pass :reader %pass)
   (calls :initform 0 :accessor %calls)))

(defmethod oracle-name ((oracle scripted-oracle)) (%name oracle))

(defmethod evaluate ((oracle scripted-oracle) subject)
  (declare (ignore subject))
  (incf (%calls oracle))
  (make-verdict :oracle (%name oracle) :pass-p (%pass oracle)
                :reason (format nil "~(~A~) ~:[failed~;ok~]" (%name oracle) (%pass oracle))))

(defun %oracle (name pass)
  (make-instance 'scripted-oracle :name name :pass pass))

(deftest all-of-passes-only-when-every-child-passes
  (let* ((tests (%oracle :clean-verification t))
         (contracts (%oracle :contracts t))
         (verdict (evaluate (make-instance 'all-of-oracle :children (list tests contracts))
                            :env)))
    (ok (verdict-pass-p verdict))
    ;; the gate keeps its established name (I3 audits, event consumers)
    (ok (eq :clean-verification (verdict-oracle verdict)))
    (ok (search "clean-verification ok" (verdict-reason verdict)))
    (ok (search "contracts ok" (verdict-reason verdict)))
    (ok (= 2 (length (gethash "children" (verdict-evidence verdict)))))))

(deftest all-of-stops-at-the-first-failure
  (let* ((tests (%oracle :clean-verification nil))
         (contracts (%oracle :contracts t))
         (verdict (evaluate (make-instance 'all-of-oracle :children (list tests contracts))
                            :env)))
    (ng (verdict-pass-p verdict))
    (ok (zerop (%calls contracts)) "a red suite does not spend a contract run")
    (ok (search "clean-verification failed" (verdict-reason verdict)))))

(deftest all-of-names-the-failing-child
  (let ((verdict (evaluate (make-instance 'all-of-oracle
                                          :children (list (%oracle :clean-verification t)
                                                          (%oracle :contracts nil)))
                           :env)))
    (ng (verdict-pass-p verdict))
    (ok (search "contracts" (verdict-reason verdict)))))

(deftest all-of-refuses-an-empty-conjunction
  ;; an empty AND would pass vacuously — fail closed at construction
  (ok (handler-case (progn (make-instance 'all-of-oracle :children '()) nil)
        (error () t))))
