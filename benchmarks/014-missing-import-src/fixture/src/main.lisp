(defpackage #:missing-import-src/src/main
  (:nicknames #:missing-import-src)
  (:use #:cl)
  ;; BUG: the imported symbol name is misspelled (add-1 does not exist
  ;; in the util package), so loading this system fails.
  (:import-from #:missing-import-src/src/util
                #:add-1)
  (:export #:bump-twice))

(in-package #:missing-import-src/src/main)

(defun bump-twice (n)
  "Return N bumped twice."
  (add-one (add-one n)))
