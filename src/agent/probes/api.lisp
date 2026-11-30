;;;; src/agent/probes/api.lisp — the worker side of the API snapshot.
;;;;
;;;; Not a component of the cl-harness system. cl-harness/src/agent/api-oracle
;;;; reads this text, replaces @PACKAGES@ and sends it to cl-mcp's repl-eval:
;;;; it runs in the PROJECT's worker and uses only CL and SB-INTROSPECT.
;;;;
;;;; For each package it lists every external symbol and what the symbol names
;;;; there: a function, a generic function, a macro, a setf function, a
;;;; variable, a constant, a class. A function's or macro's signature is its
;;;; arity and its keywords — what a caller depends on — not its parameter
;;;; names: renaming a required parameter does not change the API, dropping a
;;;; keyword does. A package name is found as written, else upper-cased (a spec
;;;; says "my-app" for the package MY-APP). It prints one line of JSON,
;;;; {"api":1,...}, to standard output.

;; cl-harness: api snapshot v1
(let ((package-names '("@PACKAGES@"))
      (*print-pretty* nil))
  (require :sb-introspect)
  (labels ((json (string)
             (with-output-to-string (out)
               (write-char #\" out)
               (loop for char across string
                     do (case char
                          (#\" (write-string "\\\"" out))
                          (#\\ (write-string "\\\\" out))
                          (t (write-char (if (< (char-code char) 32) #\Space char) out))))
               (write-char #\" out)))
           (lambda-list (function)
             (ignore-errors
              (funcall (find-symbol "FUNCTION-LAMBDA-LIST" "SB-INTROSPECT") function)))
           (keyword-name (item)
             ;; x, (x default) and ((:key x) default) in a &key section
             (let ((spec (if (consp item) (first item) item)))
               (concatenate 'string ":"
                            (string-downcase (symbol-name (if (consp spec) (first spec) spec))))))
           (signature (list)
             ;; "2 required, 1 optional, &rest, keys :a :b, &allow-other-keys"
             (let ((required 0) (optional 0) (rest nil) (keys '()) (other nil) (state :required))
               (dolist (item (if (listp list) list '()))
                 (case item
                   (&optional (setf state :optional))
                   ((&rest &body) (setf rest t state :rest))
                   (&key (setf state :key))
                   (&allow-other-keys (setf other t))
                   ((&aux &environment &whole) (setf state :skip))
                   (t (case state
                        (:required (incf required))
                        (:optional (incf optional))
                        (:key (push (keyword-name item) keys))))))
               (format nil "~D required, ~D optional~:[~;, &rest~]~@[, keys ~{~A~^ ~}~]~
~:[~;, &allow-other-keys~]"
                       required optional rest (sort keys #'string<) other)))
           (entries (symbol)
             ;; (kind . signature-or-nil) for everything SYMBOL names
             (let ((entries '()))
               (cond ((special-operator-p symbol))
                     ((macro-function symbol)
                      (push (cons "macro" (signature (lambda-list (macro-function symbol))))
                            entries))
                     ((and (fboundp symbol) (typep (fdefinition symbol) 'generic-function))
                      (push (cons "generic-function"
                                  (signature (lambda-list (fdefinition symbol))))
                            entries))
                     ((fboundp symbol)
                      (push (cons "function" (signature (lambda-list (fdefinition symbol))))
                            entries)))
               (when (fboundp (list 'setf symbol))
                 (push (cons "setf-function"
                             (signature (lambda-list (fdefinition (list 'setf symbol)))))
                       entries))
               (when (boundp symbol)
                 (push (cons (if (constantp symbol) "constant" "variable") nil) entries))
               (when (find-class symbol nil)
                 (push (cons "class" nil) entries))
               (nreverse entries))))
    (write-string
     (with-output-to-string (out)
       (write-string "{\"api\":1,\"packages\":[" out)
       (loop for name in package-names
             for first = t then nil
             for package = (or (find-package name) (find-package (string-upcase name)))
             do (unless first (write-string "," out))
                (write-string "{\"name\":" out) (write-string (json name) out)
                (write-string ",\"found\":" out) (write-string (if package "true" "false") out)
                (write-string ",\"symbols\":[" out)
                (when package
                  (let ((symbols '()))
                    (do-external-symbols (symbol package)
                      (push symbol symbols))
                    (loop for symbol in (sort symbols #'string< :key #'symbol-name)
                          for first-symbol = t then nil
                          do (unless first-symbol (write-string "," out))
                             (write-string "{\"name\":" out)
                             (write-string (json (symbol-name symbol)) out)
                             (write-string ",\"names\":[" out)
                             (loop for (kind . signature) in (entries symbol)
                                   for first-entry = t then nil
                                   do (unless first-entry (write-string "," out))
                                      (write-string "{\"kind\":" out) (write-string (json kind) out)
                                      (when signature
                                        (write-string ",\"signature\":" out)
                                        (write-string (json signature) out))
                                      (write-string "}" out))
                             (write-string "]}" out))))
                (write-string "]}" out))
       (write-string "]}" out))
     *standard-output*)
    (terpri *standard-output*)
    :api-done))
