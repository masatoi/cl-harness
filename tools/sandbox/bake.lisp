;;;; tools/sandbox/bake.lisp — compile the sandbox image's systems at build time.
;;;;
;;;; The Dockerfile runs this with bare SBCL: each system of
;;;; /opt/clh/etc/systems.txt is loaded, so its FASLs (and its dependencies') land
;;;; in /opt/clh/fasl/ (ASDF_OUTPUT_TRANSLATIONS), which a running sandbox reads
;;;; but cannot write. A second plan must find nothing left to compile; the
;;;; build fails otherwise.

(require :asdf)
(require :sb-posix)

(defpackage #:clh-sandbox-bake
  (:use #:cl))

(in-package #:clh-sandbox-bake)

(defun %systems ()
  "The systems of /opt/clh/etc/systems.txt (tools/sandbox/collect.lisp)."
  (with-open-file (in "/opt/clh/etc/systems.txt")
    (loop for line = (read-line in nil)
          while line
          for name = (string-trim '(#\Space #\Tab #\Return) line)
          unless (string= name "")
            collect name)))

(defun %left-to-compile (name)
  "What a fresh image would still compile to load the system NAME: the actions
of its load plan that produce files (cl-mcp's worker bootstrap asks the same)."
  (asdf/session:with-asdf-session ()
    (loop for (operation . component)
            in (asdf/plan:plan-actions
                (asdf:make-plan nil 'asdf:load-op (asdf:find-system name)))
          when (asdf:output-files operation component)
            collect (format nil "~A" component))))

(defun main ()
  (let ((systems (%systems)))
    (if (equal "1" (uiop:getenv "CLH_BAKE_CHECK"))
        (let ((left (remove-duplicates (loop for name in systems
                                             append (%left-to-compile name))
                                       :test #'string=)))
          (when left
            (format *error-output* "~&bake: a fresh image would still compile ~D file~:P: ~
~{~A~^, ~}~%" (length left) left)
            (uiop:quit 1))
          (format *error-output* "~&;; bake check: nothing left to compile for ~D system~:P~%"
                  (length systems)))
        (dolist (name systems)
          (format *error-output* "~&;; baking ~A~%" name)
          (asdf:load-system name)))))

(handler-case (progn (main) (uiop:quit 0))
  (error (condition)
    (format *error-output* "~&bake: ~A~%" condition)
    (uiop:quit 1)))
