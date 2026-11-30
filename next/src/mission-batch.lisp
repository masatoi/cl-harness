;;;; next/src/mission-batch.lisp
;;;;
;;;; A batch of missions, several at a time (roadmap Phase 6, parallel runs):
;;;; each job a mission spec or a plan, run by RUN-MISSION-SPEC or
;;;; RUN-MISSION-PLAN in a thread of its own, at most CONCURRENCY at once; the
;;;; model calls stay within each endpoint's limit (CALL-MODEL,
;;;; src/agent/endpoint-limit.lisp). batch.md and batch.json list each job's
;;;; outcome. Design: docs/superpowers/specs/2026-11-30-batch-design.md §1.2.

(defpackage #:cl-harness-next/src/mission-batch
  (:use #:cl)
  ;; no symbols: dependencies this file names by package
  (:import-from #:alexandria)
  (:import-from #:local-time)
  (:import-from #:yason)
  (:import-from #:bordeaux-threads
                #:make-thread
                #:join-thread
                #:make-lock
                #:with-lock-held)
  (:import-from #:cl-harness/src/agent/mission-spec
                #:mission-spec-id
                #:mission-spec-error)
  (:import-from #:cl-harness/src/agent/mission-plan
                #:mission-plan
                #:mission-plan-id)
  (:import-from #:cl-harness-next/src/mission-run
                #:run-mission-spec
                #:run-mission-plan)
  (:export #:run-missions))

(in-package #:cl-harness-next/src/mission-batch)

(defun %mission-id (mission)
  (if (typep mission 'mission-plan) (mission-plan-id mission) (mission-spec-id mission)))

(defun %hash (&rest plist)
  (alexandria:plist-hash-table plist :test #'equal))

(defun %stamp ()
  (local-time:format-timestring nil (local-time:now)
                                :format '((:year 4) (:month 2) (:day 2) #\- (:hour 2) (:min 2)
                                          (:sec 2))))

(defun %run-job (mission arguments state-root log-path)
  "Run the job MISSION (a spec or a plan) with ARGUMENTS (RUN-MISSION-SPEC's or
RUN-MISSION-PLAN's keywords), its output in the file LOG-PATH; return its row,
an EQUAL table. A job that cannot start or run to its end (a spec or setup
error, an unreadable log) is a row with the status \"error\" and the reason, not
an error of the batch: an error left to a job's thread would end the process."
  (let ((started (get-internal-real-time))
        (plan-p (typep mission 'mission-plan)))
    (flet ((row (status &key report branch reason)
             (%hash "id" (%mission-id mission)
                    "kind" (if plan-p "plan" "mission")
                    "status" status
                    "reason" reason
                    "report" (and report (uiop:native-namestring report))
                    "branch" branch
                    "log" (uiop:native-namestring log-path)
                    "seconds" (round (- (get-internal-real-time) started)
                                     internal-time-units-per-second))))
      (handler-case
          (with-open-file (log log-path :direction :output :if-exists :supersede
                                        :if-does-not-exist :create)
            (handler-case
                (multiple-value-bind (status report branch)
                    (apply (if plan-p #'run-mission-plan #'run-mission-spec)
                           mission :state-root state-root :stream log arguments)
                  (row (string-downcase (symbol-name status)) :report report :branch branch))
              (error (condition)
                (format log "~&error: ~A~%" condition)
                (row "error" :reason (princ-to-string condition)))))
        (error (condition)
          (row "error" :reason (princ-to-string condition)))))))

(defun %table-cell (text)
  (substitute #\/ #\| (substitute #\Space #\Newline (or text ""))))

(defun %write-batch (rows directory)
  "Write ROWS as batch.json and batch.md in DIRECTORY; return the latter's path."
  (let ((done (count "done" rows :key (lambda (row) (gethash "status" row)) :test #'equal))
        (path (merge-pathnames "batch.md" directory)))
    (with-open-file (out (merge-pathnames "batch.json" directory) :direction :output
                                                                  :if-exists :supersede)
      (yason:encode (%hash "done" done "jobs" rows) out))
    (with-open-file (out path :direction :output :if-exists :supersede)
      (format out "# Batch ~A: ~D of ~D done~%~%| mission | kind | result | branch | report | log |~%~
|---|---|---|---|---|---|~%"
              (car (last (pathname-directory directory))) done (length rows))
      (dolist (row rows)
        (format out "| ~A | ~A | ~A~@[ — ~A~] | ~A | ~A | ~A |~%"
                (gethash "id" row) (gethash "kind" row) (gethash "status" row)
                (and (gethash "reason" row) (%table-cell (gethash "reason" row)))
                (or (gethash "branch" row) "") (or (gethash "report" row) "")
                (gethash "log" row))))
    path))

(defun run-missions (jobs &key (concurrency 1) state-root (stream *standard-output*))
  "Run JOBS, at most CONCURRENCY at once, each in a thread of its own, and return
(values ALL-DONE-P ROWS BATCH-PATH) (2026-11-30-batch-design.md §1.2). A job is
a list (MISSION . ARGUMENTS): MISSION a MISSION-SPEC or a MISSION-PLAN, ARGUMENTS
the keywords RUN-MISSION-SPEC or RUN-MISSION-PLAN takes for it (:provider,
:escalate-to, :isolation, and in tests :step-fn and :environment-factory). Two
jobs of one mission id are refused before anything starts: their branches would
collide.

Each job's output goes to <id>.log in the batch's directory, STATE-ROOT's
batch-<stamp>/ (default ~/.local/share/cl-harness/missions/), next to batch.md
and batch.json: a row per job, in JOBS' order, with its status (done, parked,
failed, or error for a job that could not start), report, branch and log.
STREAM gets a line as each job ends. ALL-DONE-P is true when every job is done.
The model calls of all the jobs share their endpoints' limits (CALL-MODEL)."
  (let ((ids (mapcar (lambda (job) (%mission-id (first job))) jobs)))
    (when (null jobs)
      (error 'mission-spec-error :message "the batch has no missions"))
    (let ((twice (find-if (lambda (id) (> (count id ids :test #'string=) 1)) ids)))
      (when twice
        (error 'mission-spec-error
               :message (format nil "mission ~A appears twice in the batch: its branches ~
would collide" twice))))
    (let* ((root (uiop:ensure-directory-pathname
                  (or state-root
                      (merge-pathnames ".local/share/cl-harness/missions/"
                                       (user-homedir-pathname)))))
           (directory (ensure-directories-exist
                       (merge-pathnames (format nil "batch-~A/" (%stamp)) root)))
           (queue (loop for job in jobs for index from 0 collect (cons index job)))
           (rows (make-array (length jobs) :initial-element nil))
           (finished 0)
           (lock (make-lock "mission batch"))
           (threads
             (loop repeat (max 1 (min concurrency (length jobs)))
                   collect (make-thread
                            (lambda ()
                              (loop for item = (with-lock-held (lock) (pop queue))
                                    while item
                                    do (destructuring-bind (index mission &rest arguments) item
                                         (let ((row (%run-job mission arguments root
                                                              (merge-pathnames
                                                               (format nil "~A.log"
                                                                       (%mission-id mission))
                                                               directory))))
                                           (with-lock-held (lock)
                                             (setf (aref rows index) row)
                                             (format stream "~&;; [~D/~D] ~A: ~A~@[ — ~A~]~%"
                                                     (incf finished) (length jobs)
                                                     (gethash "id" row) (gethash "status" row)
                                                     (gethash "reason" row))
                                             (force-output stream))))))
                            :name "mission-batch"))))
      (mapc #'join-thread threads)
      (let* ((rows (coerce rows 'list))
             (path (%write-batch rows directory)))
        (format stream "~&;; batch report: ~A~%" (uiop:native-namestring path))
        (values (every (lambda (row) (equal "done" (gethash "status" row))) rows)
                rows path)))))
