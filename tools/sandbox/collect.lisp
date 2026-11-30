;;;; tools/sandbox/collect.lisp — the source trees a sandbox image needs.
;;;;
;;;;   CLH_SANDBOX_CONTEXT=/path/to/context CLH_SANDBOX_SYSTEMS="cl-mcp rove ..." \
;;;;     ros run --load tools/sandbox/collect.lisp
;;;;
;;;; tools/sandbox/build.sh runs this in the host's Lisp, with the cl-mcp (and
;;;; cl-spec) to bake first on the source registry. It loads every system of
;;;; CLH_SANDBOX_SYSTEMS (Quicklisp installs what is missing), follows their
;;;; dependencies, and writes into CLH_SANDBOX_CONTEXT:
;;;;
;;;;   trees.tsv                 <host source directory> TAB <its directory under lib/>
;;;;   sbcl.tsv                  <this SBCL's install root> TAB <its version>
;;;;   etc/source-registry.conf  one (:directory ...) per .asd directory, as image paths
;;;;   etc/systems.txt           the systems to compile into the image (bake.lisp)
;;;;
;;;; ASDF, UIOP and SBCL's contribs come with the image's SBCL and are left out.
;;;; Design: docs/superpowers/specs/2026-11-30-sandbox-design.md §2.1.

(require :asdf)

(defpackage #:clh-sandbox-collect
  (:use #:cl))

(in-package #:clh-sandbox-collect)

(defparameter *image-lib* "/opt/clh/lib/"
  "Where the image keeps the source trees (the Dockerfile's COPY lib/).")

(defun %variable (name)
  (let ((value (uiop:getenv name)))
    (and value (plusp (length value)) value)))

(defun %load (name)
  "Load the system NAME into this image, through Quicklisp when it is here (so a
missing dependency is installed)."
  (if (find-package "QL")
      (uiop:symbol-call "QL" "QUICKLOAD" name :silent t)
      (asdf:load-system name)))

(defun %dependency-name (dependency)
  "The system a defsystem DEPENDENCY names; NIL for an implementation module
(:require) or a feature this image does not have."
  (cond ((stringp dependency) dependency)
        ((symbolp dependency) (string-downcase (symbol-name dependency)))
        ((and (consp dependency) (eq (first dependency) :version))
         (%dependency-name (second dependency)))
        ((and (consp dependency) (eq (first dependency) :feature))
         (and (uiop:featurep (second dependency)) (%dependency-name (third dependency))))
        (t nil)))

(defun %primary (system)
  (asdf:find-system (asdf:primary-system-name system)))

(defun %sbcl-root ()
  "This SBCL's install root: its core is <root>/lib/sbcl/sbcl.core."
  (uiop:pathname-parent-directory-pathname
   (uiop:pathname-parent-directory-pathname
    (uiop:pathname-directory-pathname sb-ext:*core-pathname*))))

(defun %bundled-p (system)
  "True for a system the image's SBCL brings along: ASDF, UIOP, SBCL's contribs,
and anything without a source directory or under SBCL's own."
  (let ((name (asdf:primary-system-name system))
        (directory (asdf:system-source-directory (%primary system))))
    (or (member name '("asdf" "uiop" "asdf-package-system") :test #'string=)
        (uiop:string-prefix-p "sb-" name)
        (null directory)
        (uiop:subpathp directory (%sbcl-root)))))

(defun %closure (names)
  "The systems NAMES are and depend on, transitively, each once."
  (let ((seen (make-hash-table :test #'equal))
        (systems '()))
    (labels ((visit (name)
               (let ((system (asdf:find-system name nil)))
                 (when (and system (not (gethash (asdf:component-name system) seen)))
                   (setf (gethash (asdf:component-name system) seen) t)
                   (push system systems)
                   (dolist (dependency (append (asdf:system-defsystem-depends-on system)
                                               (asdf:system-depends-on system)))
                     (let ((dependency-name (%dependency-name dependency)))
                       (when dependency-name
                         (visit dependency-name))))))))
      (mapc #'visit names))
    (nreverse systems)))

(defun %trees (systems)
  "The source directories of SYSTEMS' primary systems, without those inside
another of them, each with its directory name under lib/ (NN-<name>: two
releases of a library may share a name)."
  (let* ((directories (remove-duplicates
                       (mapcar (lambda (system)
                                 (asdf:system-source-directory (%primary system)))
                               systems)
                       :test #'uiop:pathname-equal))
         (outermost (remove-if (lambda (directory)
                                 (some (lambda (other)
                                         (and (not (uiop:pathname-equal directory other))
                                              (uiop:subpathp directory other)))
                                       directories))
                               directories)))
    (loop for directory in (sort outermost #'string< :key #'namestring)
          for index from 1
          collect (cons directory
                        (format nil "~2,'0D-~A" index
                                (car (last (pathname-directory directory))))))))

(defun %image-directory (directory trees)
  "DIRECTORY (on this host) as the image sees it, through the tree holding it."
  (let ((tree (find-if (lambda (tree) (uiop:subpathp directory (car tree))) trees)))
    (unless tree
      (error "~A is in none of the collected trees" directory))
    (concatenate 'string *image-lib* (cdr tree) "/"
                 (uiop:native-namestring (uiop:enough-pathname directory (car tree))))))

(defun %write-lines (path lines)
  (with-open-file (out (ensure-directories-exist path) :direction :output :if-exists :supersede)
    (dolist (line lines)
      (write-line line out))))

(defun %without-slash (pathname)
  (string-right-trim "/" (uiop:native-namestring pathname)))

(defun %requested (text)
  "The systems TEXT names, space-separated. A name ending in ? is optional: it is
kept only when ASDF finds it (cl-mcp/ext/clhs exists from cl-mcp #497 on)."
  (loop for name in (uiop:split-string text :separator '(#\Space #\Tab #\Newline))
        for optional-p = (uiop:string-suffix-p name "?")
        for bare = (if optional-p (subseq name 0 (1- (length name))) name)
        unless (or (string= bare "")
                   (and optional-p
                        (null (handler-case (asdf:find-system bare nil)
                                (error () nil)))
                        (progn (format *error-output* "~&;; ~A is not here; left out~%" bare)
                               t)))
          collect bare))

(defun main ()
  (let ((context (%variable "CLH_SANDBOX_CONTEXT"))
        (names (%requested (or (%variable "CLH_SANDBOX_SYSTEMS") ""))))
    (unless (and context names)
      (format *error-output* "usage: CLH_SANDBOX_CONTEXT=dir CLH_SANDBOX_SYSTEMS=\"...\" ~
ros run --load tools/sandbox/collect.lisp~%")
      (uiop:quit 2))
    (let ((context (uiop:ensure-directory-pathname context)))
      (dolist (name names)
        (format *error-output* "~&;; loading ~A~%" name)
        (%load name))
      (let* ((systems (remove-if #'%bundled-p (%closure names)))
             (trees (%trees systems))
             (asd-directories
               (remove-duplicates
                (mapcar (lambda (system)
                          (uiop:pathname-directory-pathname
                           (asdf:system-source-file (%primary system))))
                        systems)
                :test #'uiop:pathname-equal)))
        (%write-lines (merge-pathnames "trees.tsv" context)
                      (mapcar (lambda (tree)
                                (format nil "~A~C~A" (%without-slash (car tree)) #\Tab (cdr tree)))
                              trees))
        (%write-lines (merge-pathnames "sbcl.tsv" context)
                      (list (format nil "~A~C~A" (%without-slash (%sbcl-root)) #\Tab
                                    (lisp-implementation-version))))
        (%write-lines (merge-pathnames "etc/source-registry.conf" context)
                      (append (list ";;;; written by tools/sandbox/collect.lisp" "(:source-registry")
                              (mapcar (lambda (directory)
                                        (format nil "  (:directory ~S)"
                                                (%image-directory directory trees)))
                                      (sort asd-directories #'string< :key #'namestring))
                              (list "  :inherit-configuration)")))
        (%write-lines (merge-pathnames "etc/systems.txt" context) names)
        (format *error-output* "~&;; ~D systems from ~D source trees, ~D .asd directories~%"
                (length systems) (length trees) (length asd-directories))))))

(handler-case (progn (main) (uiop:quit 0))
  (error (condition)
    (format *error-output* "~&collect: ~A~%" condition)
    (uiop:quit 1)))
