;;; vow.el --- Promises/A+ and async/await  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Naoya Yamashita

;; Author: Naoya Yamashita <conao3@gmail.com>
;; Version: 0.2.0
;; Keywords: lisp, extensions
;; Package-Requires: ((emacs "31.1"))
;; URL: https://github.com/conao3/vow.el

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; vow provides promises that follow the Promises/A+ specification
;; and async/await built on top of them.
;;
;; A vow is pending, fulfilled or rejected, and settles only once.
;; Vow resolution adopts other `vow' objects (`vow-p').  Handlers
;; registered with `vow-then' always run asynchronously, in the order
;; they were registered, from a job queue drained by a timer.  In
;; batch scripts (`emacs --batch'), call `vow-wait' on the final vow
;; before exiting so queued jobs run.  A rejection reason is usually
;; an error object (ERROR-SYMBOL . DATA), and an error signaled in a
;; handler rejects the vow it returns.
;;
;;   (vow-then (vow-delay 1 "done")
;;             (lambda (value) (message "%s" value)))
;;
;; `vow-wait' waits synchronously while timers and processes run.
;; `vow-wait-while-no-input' also stops on input and signals
;; `vow-interrupted'.
;;
;; `vow-defun', `vow-lambda' and `vow-async' define code that returns a
;; vow, and `vow-await' inside them waits for a vow without blocking
;; Emacs.  A rejected vow signals its reason at `vow-await', so
;; `condition-case' and `unwind-protect' work as usual.
;;
;;   (vow-defun my-fetch-both ()
;;     (let ((a (vow-await (my-fetch "a")))
;;           (b (vow-await (my-fetch "b"))))
;;       (concat a b)))
;;
;; The async forms are built on generator.el.  `vow-await' cannot
;; appear outside an async form, or inside `save-restriction', a nested
;; lambda, or a cleanup form of `unwind-protect'; macro expansion
;; signals an error for them.  The current buffer,
;; `save-current-buffer', `with-current-buffer' and `save-excursion'
;; are kept across `vow-await'.  A dynamic binding made around
;; `vow-await' is in effect only while the async code runs, and it is
;; made again when the code resumes.
;;
;; vow also provides the later additions of ECMAScript: `vow-try'
;; (`Promise.try'), `vow-from-async' (`Array.fromAsync'), `vow-using'
;; and `vow-stack-new' (`await using' and `AsyncDisposableStack'), and
;; `vow-all-keyed' (`Promise.allKeyed', stage 3).
;;
;; `vow-token-create' makes a cancellation token for `vow-delay',
;; `vow-process-run' or any operation that registers a callback with
;; `vow-token-add'.  Cancel it with `vow-token-cancel' or `vow-dispose'.
;;
;; `vow-process' and `vow-process-run' run programs and return vows for
;; their output.  `vow-async-start' calls a function in a child Emacs
;; with the async package and returns a vow for its value.
;;
;; The async forms support Edebug: instrument them with
;; `edebug-defun' and stepping continues after each `vow-await'.
;; After a resume, `edebug-eval-expression' cannot read the local
;; variables of the async body, because generator.el renames them.

;;; Code:

(require 'cl-lib)
(require 'generator)
(require 'seq)

(defgroup vow nil
  "Promises/A+ and async/await."
  :group 'lisp
  :link '(url-link :tag "Github" "https://github.com/conao3/vow.el"))

(defcustom vow-drain-limit 1000
  "Maximum number of jobs that one drain of the job queue runs.
At least one job runs per drain.  The remaining jobs run from the
next timer, so that Emacs can redisplay and read input between drains."
  :type 'natnum)

(defcustom vow-unhandled-rejection-function #'vow-warn-unhandled-rejection
  "Function called with a vow rejected without a rejection handler.
It is called after the jobs queued at the time of the rejection
have run.  nil means to do nothing."
  :type '(choice (const :tag "Do nothing" nil) function))

(define-error 'vow-error "Vow error")
(define-error 'vow-rejected "Vow rejected" 'vow-error)
(define-error 'vow-cycle "Vow resolution cycle" 'vow-error)
(define-error 'vow-aggregate "All vows were rejected" 'vow-error)
(define-error 'vow-timeout "Timed out waiting for a vow" 'vow-error)
(define-error 'vow-interrupted "Interrupted by input" 'vow-error)
(define-error 'vow-cancelled "Vow cancelled" 'vow-error)
(define-error 'vow-buffer-killed "Buffer of async code was killed" 'vow-error)
(define-error 'vow-suppressed "An error was suppressed during disposal" 'vow-error)
(define-error 'vow-disposed "Disposable stack is already disposed" 'vow-error)
(define-error 'vow-child-failed "Child Emacs failed" 'vow-error)
(define-error 'vow-process-failed "Process failed" 'vow-error)

(cl-defstruct (vow (:constructor vow--make)
                   (:copier nil))
  "A promise that settles once to a fulfilled value or a rejection reason.
Read `vow-state' and `vow-value' to inspect settlement; do not mutate
them with `setf'."
  (state 'pending :documentation "One of `pending', `fulfilled' or `rejected'.")
  (value nil :documentation "The fulfilled value or the rejection reason.")
  (-reactions nil :documentation "Jobs to queue on settlement, newest first.")
  (-adopting nil :documentation "Vow whose settlement this pending vow adopts.")
  (-handled nil :documentation "Non-nil when the rejection is handled.")
  (-waiters 0 :documentation "Number of blocking waits for the pending vow."))


;;; Job queue

(defvar vow--jobs-head nil
  "First cons of the job queue.")

(defvar vow--jobs-tail nil
  "Last cons of the job queue.")

(defvar vow--timer nil
  "Timer that drains the job queue, or nil.")

(defvar vow--draining nil
  "Non-nil while the job queue is being drained.")

(defun vow--schedule ()
  "Start the timer that drains the job queue unless it is running."
  (unless (or vow--draining (and vow--timer (memq vow--timer timer-list)))
    (setq vow--timer (run-at-time 0 nil #'vow--drain))))

(defun vow--enqueue (job)
  "Append JOB, a function of no arguments, to the job queue."
  (let ((cell (list job)))
    (if vow--jobs-tail
        (setcdr vow--jobs-tail cell)
      (setq vow--jobs-head cell))
    (setq vow--jobs-tail cell))
  (vow--schedule))

(defun vow--drain ()
  "Run up to `vow-drain-limit' jobs from the job queue."
  (when vow--timer
    (cancel-timer vow--timer)
    (setq vow--timer nil))
  (let ((limit (max 1 vow-drain-limit))
        (count 0))
    (unwind-protect
        (let ((vow--draining t)
              (inhibit-quit (or inhibit-quit throw-on-input)))
          (while (and vow--jobs-head (< count limit))
            (let ((job (car vow--jobs-head)))
              (setq vow--jobs-head (cdr vow--jobs-head))
              (unless vow--jobs-head
                (setq vow--jobs-tail nil))
              (setq count (1+ count))
              (condition-case err
                  (funcall job)
                ((debug error)
                 (condition-case nil
                     (display-warning
                      'vow
                      (format "Error in job queue: %s"
                              (error-message-string err))
                      :error)
                   (error
                    (ignore-errors
                      (message "Error in job queue: %S" err)))))))))
      (when vow--jobs-head
        (vow--schedule)))))


;;; Settlement

(defvar vow--wrapped-tag (make-symbol "vow-wrapped")
  "Marker recorded for `vow-rejected' wrappers created by `vow--signal'.")

(defvar vow--signal-table (make-hash-table :test 'eq :weakness 'key)
  "Weak table mapping error data lists signaled by `vow--signal' to origins.")

(defun vow--wrapped-reason-p (reason)
  "Return non-nil if REASON was wrapped in `vow-rejected' by `vow--signal'."
  (and (eq (car-safe reason) 'vow-rejected)
       (consp (cdr reason))
       (null (cddr reason))
       (eq (gethash (cdr reason) vow--signal-table) vow--wrapped-tag)))

(defun vow--reason (err)
  "Return the rejection reason for the error object ERR.
The reason that `vow--signal' wrapped in `vow-rejected' is unwrapped,
so that a reason passes through `vow-await' unchanged."
  (cond
   ((vow--wrapped-reason-p err)
    (cadr err))
   ((consp (cdr-safe err))
    (let ((origin (gethash (cdr err) vow--signal-table)))
      (if (and (consp origin)
               (not (eq origin vow--wrapped-tag))
               (eq (car origin) (car err))
               (eq (cadr origin) (cadr err))
               (eq (cddr origin) (cddr err)))
          origin
        err)))
   (t err)))

(defmacro vow--rejecting (reject &rest body)
  "Run BODY and call REJECT with the error object of a signal in it.
An error is caught with `debug' so that `debug-on-error' still enters
the debugger.  A quit is signaled again after calling REJECT, so that
it still interrupts the command that runs BODY."
  (declare (indent 1) (debug (form body)))
  (let ((err (make-symbol "err")))
    `(condition-case ,err
         (progn ,@body)
       ((debug error) (funcall ,reject (vow--reason ,err)))
       (quit (funcall ,reject ,err)
             (signal (car ,err) (cdr ,err))))))

(defun vow-warn-unhandled-rejection (vow)
  "Display a warning about VOW, which was rejected without a handler."
  (display-warning 'vow (format "Unhandled rejection: %S" (vow-value vow))))

(defun vow--settle (vow state value)
  "Settle VOW to STATE with VALUE and queue its reactions."
  (setf (vow-state vow) state
        (vow-value vow) value
        (vow--adopting vow) nil)
  (let ((reactions (nreverse (vow--reactions vow))))
    (setf (vow--reactions vow) nil)
    (dolist (job reactions)
      (vow--enqueue job)))
  (when (eq state 'rejected)
    (vow--queue-rejection-warning vow)))

(defun vow--queue-rejection-warning (vow)
  "Schedule the warning for rejected VOW when it has no observer."
  (when (and (zerop (vow--waiters vow)) (not (vow--handled vow)))
    (vow--enqueue
     (lambda ()
       (when (and vow-unhandled-rejection-function
                  (not (vow--handled vow)))
         (funcall vow-unhandled-rejection-function vow))))))

(defun vow--subscribe (vow function)
  "Call FUNCTION with the state and value of VOW once it settles.
FUNCTION always runs from the job queue."
  (setf (vow--handled vow) t)
  (let ((job (lambda () (funcall function (vow-state vow) (vow-value vow)))))
    (if (eq (vow-state vow) 'pending)
        (push job (vow--reactions vow))
      (vow--enqueue job))))

(defun vow--adoption-cycle-p (vow target)
  "Return non-nil if adopting TARGET would create a cycle for VOW."
  (while (and target (not (eq vow target)))
    (setq target (vow--adopting target)))
  (eq vow target))

(defun vow--resolve (vow value)
  "Resolve VOW with VALUE by the Promises/A+ resolution procedure.
When VALUE is a vow, VOW adopts its state unless that creates a cycle."
  (cond
   ((not (vow-p value))
    (vow--settle vow 'fulfilled value))
   ((vow--adoption-cycle-p vow value)
    (vow--settle vow 'rejected (list 'vow-cycle)))
   (t
    (setf (vow--adopting vow) value)
    (vow--subscribe value (lambda (state result)
                            (vow--settle vow state result))))))

(defun vow--signal (reason)
  "Signal REASON, the reason of a rejected vow.
An error object is signaled as is, and any other value is wrapped as
the data of `vow-rejected'."
  (if (and (consp reason)
           (symbolp (car reason))
           (get (car reason) 'error-conditions))
      (let ((data (if (consp (cdr reason))
                      (let ((copy (cons (cadr reason) (cddr reason))))
                        (puthash copy reason vow--signal-table)
                        copy)
                    (cdr reason))))
        (signal (car reason) data))
    (let ((data (list reason)))
      (puthash data vow--wrapped-tag vow--signal-table)
      (signal 'vow-rejected data))))


;;; Construction

(defun vow-with-resolvers ()
  "Return a list (VOW RESOLVE REJECT) of a new pending vow.
RESOLVE takes an optional value and REJECT an optional reason.
Only the first call of either of them has an effect."
  (let* ((vow (vow--make))
         (done nil)
         (resolve (lambda (&optional value)
                    (unless done
                      (setq done t)
                      (vow--resolve vow value))))
         (reject (lambda (&optional reason)
                   (unless done
                     (setq done t)
                     (vow--settle vow 'rejected reason)))))
    (list vow resolve reject)))

(defun vow-new (executor)
  "Return a new vow and call EXECUTOR with its resolve and reject functions.
EXECUTOR is called at once with two functions: the first resolves
the vow with an optional value, and the second rejects it with an
optional reason.  An error or a quit signaled in EXECUTOR rejects
the vow, and the quit is signaled again."
  (pcase-let ((`(,vow ,resolve ,reject) (vow-with-resolvers)))
    (vow--rejecting reject
                    (funcall executor resolve reject))
    vow))

(defun vow-resolved (&optional value)
  "Return a vow resolved with VALUE.
When VALUE is a vow, return it as is."
  (if (vow-p value)
      value
    (let ((vow (vow--make)))
      (vow--settle vow 'fulfilled value)
      vow)))

(defun vow-rejected (&optional reason)
  "Return a vow rejected with REASON."
  (let ((vow (vow--make)))
    (vow--settle vow 'rejected reason)
    vow))

(defun vow-try (function &rest args)
  "Call FUNCTION with ARGS at once and return a vow for its value.
When FUNCTION returns a vow, the returned vow adopts it, and when it
signals an error, the returned vow is rejected with it.  This is
`Promise.try' of ECMAScript 2025."
  (vow-new (lambda (resolve _reject)
             (funcall resolve (apply function args)))))

;;; Cancellation

(cl-defstruct (vow-token (:constructor vow-token-create ())
                         (:copier nil))
  "A token that cancels the operations it is given to."
  (cancelled nil :documentation "Non-nil once the token is cancelled.")
  (reason nil :documentation "The cancellation reason, or nil before cancellation.")
  (-callbacks nil :documentation "Functions called on cancellation, newest first."))

(defun vow-token-cancel (token &optional reason)
  "Cancel TOKEN with REASON, which defaults to (vow-cancelled).
Do nothing when TOKEN is nil or already cancelled.  Call each
registered function with no arguments, newest first.  If any of
them signal an error or quit, signal the first such condition
after calling all of them."
  (when (and token (not (vow-token-cancelled token)))
    (let (failure)
      (setf (vow-token-cancelled token) t
            (vow-token-reason token) (or reason (list 'vow-cancelled)))
      (while (vow-token--callbacks token)
        (let ((callback (pop (vow-token--callbacks token))))
          (condition-case err
              (funcall callback)
            ((error quit) (unless failure (setq failure err))))))
      (when failure
        (signal (car failure) (cdr failure))))))

(defun vow-token-add (token function)
  "Register FUNCTION to run with no arguments when TOKEN is cancelled.
Call FUNCTION immediately if TOKEN is already cancelled.  A nil
TOKEN is ignored.  Signal `wrong-type-argument' if FUNCTION is not a
function.  Return FUNCTION."
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (when token
    (if (vow-token-cancelled token)
        (funcall function)
      (push function (vow-token--callbacks token))))
  function)

(defun vow-token-remove (token function)
  "Remove all registrations of FUNCTION from TOKEN.
A nil TOKEN is ignored."
  (when token
    (setf (vow-token--callbacks token)
          (delq function (vow-token--callbacks token)))))

(defun vow--cancellation-reason (token)
  "Return TOKEN's reason, falling back to `vow-cancelled'."
  (or (vow-token-reason token) (list 'vow-cancelled)))

(defun vow-token-any (tokens)
  "Return a token cancelled when any of TOKENS is cancelled.
TOKENS is a sequence of tokens; nil entries are ignored.  If some
are already cancelled, use the reason of the first such token in
sequence order.  Otherwise use the reason of the first to cancel.
Cancelling or disposing the result removes its callbacks from TOKENS
and does not cancel any of them.  Always dispose or cancel the
returned token (for example with `vow-using' or `vow-dispose') when
the operation finishes so callbacks do not accumulate on long-lived
source tokens."
  (let* ((sources (seq-uniq (delq nil (append tokens nil)) #'eq))
         (combined (vow-token-create))
         (cancelled (seq-find #'vow-token-cancelled sources)))
    (cond
     (cancelled
      (vow-token-cancel combined (vow--cancellation-reason cancelled)))
     (sources
      (let (subscriptions)
        (vow-token-add
         combined
         (lambda ()
           (pcase-dolist (`(,token . ,callback) subscriptions)
             (vow-token-remove token callback))
           (setq subscriptions nil)))
        (dolist (source sources)
          (let* ((token source)
                 (callback (lambda ()
                             (vow-token-cancel combined (vow--cancellation-reason token)))))
            (push (cons token callback) subscriptions)
            (vow-token-add token callback))))))
    combined))

(defun vow--cancel-on-timeout (token reason)
  "Cancel TOKEN with REASON from a timer, reporting callback errors."
  (condition-case err
      (vow-token-cancel token reason)
    (error
     (display-warning
      'vow
      (format "Error in timeout cancellation: %s"
              (error-message-string err))
      :error))))

(defun vow-token-timeout (seconds &optional reason)
  "Return a token that is cancelled after SECONDS.
REASON defaults to (vow-timeout SECONDS).  Cancelling or disposing
the token before then removes its timer.  An error signaled by a
cancellation callback when the timer fires is reported with
`display-warning'."
  (let* ((token (vow-token-create))
         (timer (run-at-time seconds nil #'vow--cancel-on-timeout token
                             (or reason (list 'vow-timeout seconds)))))
    (vow-token-add token (lambda () (cancel-timer timer)))
    token))

(defun vow-delay (seconds &optional value token)
  "Return a vow fulfilled with VALUE after SECONDS.
If TOKEN is cancelled before the timer fires, cancel the timer
and reject the vow with the token's reason."
  (vow-new
   (lambda (resolve reject)
     (if (and token (vow-token-cancelled token))
         (funcall reject (vow--cancellation-reason token))
       (let* (timer
              (cancel (lambda ()
                        (cancel-timer timer)
                        (funcall reject (vow--cancellation-reason token)))))
         (setq timer
               (run-at-time seconds nil
                            (lambda ()
                              (vow-token-remove token cancel)
                              (funcall resolve value))))
         (vow-token-add token cancel))))))


;;; Chaining

(defun vow-then (vow &optional on-fulfilled on-rejected)
  "Return a vow for the result of a handler of VOW.
When VOW is fulfilled, call ON-FULFILLED with its value, and when
it is rejected, call ON-REJECTED with its reason.  The settlement of
VOW passes through if the corresponding handler is not a function.
The returned vow is resolved with the value of the handler, or rejected
with the error or the quit the handler signals.  VOW may also be a
non-vow value."
  (let ((next (vow--make)))
    (vow--subscribe
     (vow-resolved vow)
     (lambda (state value)
       (let ((handler (if (eq state 'fulfilled) on-fulfilled on-rejected)))
         (if (functionp handler)
             (vow--rejecting (lambda (err) (vow--settle next 'rejected err))
                             (vow--resolve next (funcall handler value)))
           (vow--settle next state value)))))
    next))

(defun vow-catch (vow on-rejected)
  "Return a vow for VOW whose rejection is handled by ON-REJECTED."
  (vow-then vow nil on-rejected))

(defun vow-finally (vow function)
  "Return a vow that settles like VOW after calling FUNCTION.
FUNCTION is called with no arguments when VOW settles.  When it
returns a vow, wait for it.  When it signals an error or its vow is
rejected, the returned vow is rejected with that reason instead."
  (vow-then vow
            (lambda (value)
              (vow-then (funcall function) (lambda (_) value)))
            (lambda (reason)
              (vow-then (funcall function) (lambda (_) (vow-rejected reason))))))


;;; Combinators

(defun vow-all (vows)
  "Return a vow fulfilled with the list of values of sequence VOWS.
It is rejected with the reason of the first vow in VOWS that is
rejected.  VOWS may contain non-vow values."
  (vow-new
   (lambda (resolve reject)
     (let* ((vows (mapcar #'vow-resolved vows))
            (results (make-vector (length vows) nil))
            (remaining (length vows)))
       (if (zerop remaining)
           (funcall resolve nil)
         (seq-do-indexed
          (lambda (vow index)
            (vow--subscribe
             vow
             (lambda (state value)
               (if (eq state 'rejected)
                   (funcall reject value)
                 (aset results index value)
                 (when (zerop (setq remaining (1- remaining)))
                   (funcall resolve (append results nil)))))))
          vows))))))

(defun vow-all-settled (vows)
  "Return a vow fulfilled with the outcomes of sequence VOWS once all settle.
Each outcome is a plist (:status fulfilled :value VALUE) or
\(:status rejected :reason REASON), in the order of VOWS.
VOWS may contain non-vow values."
  (vow-try
   (lambda ()
     (vow-all
      (mapcar (lambda (vow)
                (vow-then vow
                          (lambda (value) (list :status 'fulfilled :value value))
                          (lambda (reason) (list :status 'rejected :reason reason))))
              vows)))))

(defun vow-race (vows)
  "Return a vow that settles like the first element of sequence VOWS to settle.
VOWS may contain non-vow values."
  (vow-new
   (lambda (resolve reject)
     (seq-doseq (vow vows)
       (vow--subscribe (vow-resolved vow)
                       (lambda (state value)
                         (if (eq state 'fulfilled)
                             (funcall resolve value)
                           (funcall reject value))))))))

(defun vow-any (vows)
  "Return a vow fulfilled with the first fulfilled value of sequence VOWS.
When all of VOWS are rejected, it is rejected with the error object
\(vow-aggregate REASONS), where REASONS are in the order of VOWS.
VOWS may contain non-vow values."
  (vow-new
   (lambda (resolve reject)
     (let* ((vows (mapcar #'vow-resolved vows))
            (reasons (make-vector (length vows) nil))
            (remaining (length vows)))
       (if (zerop remaining)
           (funcall reject (list 'vow-aggregate nil))
         (seq-do-indexed
          (lambda (vow index)
            (vow--subscribe
             vow
             (lambda (state value)
               (if (eq state 'fulfilled)
                   (funcall resolve value)
                 (aset reasons index value)
                 (when (zerop (setq remaining (1- remaining)))
                   (funcall reject (list 'vow-aggregate
                                         (append reasons nil))))))))
          vows))))))


(defun vow-all-keyed (alist)
  "Return a vow fulfilled with ALIST whose values are awaited.
ALIST maps keys to vows or values.  The returned vow is fulfilled
with an alist of the same keys in the same order, and rejected with
the first rejection.  This is `Promise.allKeyed' of the Await
Dictionary proposal (stage 3)."
  (vow-then (vow-try (lambda () (vow-all (mapcar #'cdr alist))))
            (lambda (values) (cl-mapcar #'cons (mapcar #'car alist) values))))

(defun vow-all-settled-keyed (alist)
  "Return a vow fulfilled with the outcomes of the values of ALIST.
ALIST maps keys to vows or values.  The returned vow is fulfilled
with an alist of the same keys whose values are outcomes as in
`vow-all-settled'.  This is `Promise.allSettledKeyed' of the Await
Dictionary proposal (stage 3)."
  (vow-then (vow-try (lambda () (vow-all-settled (mapcar #'cdr alist))))
            (lambda (values) (cl-mapcar #'cons (mapcar #'car alist) values))))

;;; Processes

(defconst vow--process-stderr-grace 0.1
  "Seconds to wait for standard error EOF after the main process exits.")

(defun vow-process (program &rest args)
  "Run PROGRAM with ARGS and return a vow for its standard output.
PROGRAM runs asynchronously in `default-directory'.  The vow is
fulfilled with the output when PROGRAM exits with code 0, and
rejected with (vow-process-failed COMMAND STATUS CODE STDERR)
otherwise, where COMMAND is PROGRAM and ARGS and STDERR is the
standard error output."
  (vow-process-run (cons program args)))

(cl-defun vow-process-run (command &key input (eof t) coding decode file-handler
                                   (make-process #'make-process) (stderr t) token)
  "Run COMMAND asynchronously in `default-directory' and capture its output.
COMMAND is a non-empty list of the program and its arguments.  Send
the string INPUT when non-nil, followed by EOF unless EOF is nil.
When INPUT is nil, standard input stays open; use an empty string to
send only EOF to a program that reads it.
CODING is a coding system or a pair as in `make-process'.
Multibyte INPUT uses `utf-8-unix' when the write coding of CODING
is nil.  When DECODE is non-nil, decode the captured output with
that coding system.  A read coding of `no-conversion' captures raw
bytes in a unibyte string before optional decoding.

FILE-HANDLER enables file name handlers in `make-process'.
MAKE-PROCESS is the function used to start COMMAND and accepts
the same keywords as `make-process'.  STDERR defaults to t for
a separate standard error stream.  When nil, combine standard
error with standard output.

Return a vow fulfilled with the output on exit code 0, or
rejected with (vow-process-failed COMMAND STATUS CODE STDERR),
where STDERR holds the error output or the combined output.
When TOKEN is cancelled, stop the process and reject with the
token's reason.  An already cancelled TOKEN prevents startup."
  (vow-new
   (lambda (resolve reject)
     (unless (and (consp command) (stringp (car command)))
       (signal 'wrong-type-argument (list '(cons string list) command)))
     (if (and token (vow-token-cancelled token))
         (funcall reject (vow--cancellation-reason token))
       (let* ((read-coding (if (consp coding) (car coding) coding))
              (write-coding (or (if (consp coding) (cdr coding) coding)
                                (and (multibyte-string-p input) 'utf-8-unix)))
              (process-coding (if (or (consp coding)
                                      (not (eq read-coding write-coding)))
                                  (cons read-coding write-coding)
                                read-coding))
              (binary (and read-coding
                           (eq (coding-system-base read-coding) 'no-conversion)))
              (stdout (generate-new-buffer " *vow-process*"))
              error-buffer errors stderr-timer process ready exited done)
         (cl-labels
             ((cleanup ()
                (unless done
                  (setq done t)
                  (when stderr-timer
                    (cancel-timer stderr-timer)
                    (setq stderr-timer nil))
                  (vow-token-remove token #'cancel)
                  (dolist (proc (list (or process (get-buffer-process stdout))
                                      (or errors (and error-buffer
                                                      (get-buffer-process error-buffer)))))
                    (when (process-live-p proc)
                      (delete-process proc)))
                  (kill-buffer stdout)
                  (when error-buffer
                    (kill-buffer error-buffer))))
              (cancel ()
                (unwind-protect (cleanup)
                  (funcall reject (vow--cancellation-reason token))))
              (output (buffer)
                (let ((string (with-current-buffer buffer (buffer-string))))
                  (if decode (decode-coding-string string decode) string)))
              (finish ()
                (when (and ready exited (not done))
                  (if (process-live-p errors)
                      (unless stderr-timer
                        (setq stderr-timer
                              (run-at-time
                               vow--process-stderr-grace nil
                               (lambda ()
                                 (setq stderr-timer nil)
                                 (when (and (not done) (process-live-p errors))
                                   (delete-process errors))
                                 (finish)))))
                    (vow--rejecting reject
                      (let* ((status (process-status process))
                             (code (process-exit-status process))
                             (success (and (eq status 'exit) (zerop code)))
                             (text (unwind-protect
                                       (output (if success stdout (or error-buffer stdout)))
                                     (cleanup))))
                        (if success
                            (funcall resolve text)
                          (funcall reject (list 'vow-process-failed command status code text))))))))
              (sentinel (_proc _event)
                (finish))
              (main-sentinel (proc _event)
                (unless (process-live-p proc)
                  (setq exited t)
                  (finish))))
           (unwind-protect
               (progn
                 (when binary
                   (with-current-buffer stdout (set-buffer-multibyte nil)))
                 (when stderr
                   (setq error-buffer (generate-new-buffer " *vow-process-stderr*"))
                   (when binary
                     (with-current-buffer error-buffer (set-buffer-multibyte nil)))
                   (unless (and file-handler
                                (find-file-name-handler default-directory 'make-process))
                     (setq errors (make-pipe-process :name (concat (car command) " stderr")
                                                     :buffer error-buffer
                                                     :coding process-coding
                                                     :sentinel #'sentinel))))
                 (let ((coding-system-for-read
                        (if (and error-buffer (not errors))
                            (or read-coding
                                (and (not process-coding) coding-system-for-read))
                          coding-system-for-read)))
                   (setq process
                         (apply make-process :name (car command)
                                :buffer stdout :stderr (or errors error-buffer)
                                :command command :connection-type 'pipe
                                :coding process-coding :sentinel #'main-sentinel
                                (when file-handler (list :file-handler file-handler)))))
                 (cl-check-type process process)
                 (when (and error-buffer (not errors))
                   (setq errors (get-buffer-process error-buffer))
                   (when errors
                     (set-process-sentinel errors #'sentinel)))
                 (vow-token-add token #'cancel)
                 (when (and input (not done) (process-live-p process))
                   (condition-case err
                       (progn
                         (process-send-string process input)
                         (when (and eof (process-live-p process))
                           (process-send-eof process)))
                     (error
                      (when (process-live-p process)
                        (signal (car err) (cdr err))))))
                 (setq ready t)
                 (finish))
             (unless ready
               (cleanup)))))))))

;;; Child Emacs

(declare-function async-start "async" (start-func &optional finish-func))
(declare-function async-when-done "async" (proc &optional change))
(declare-function async-message-p "async" (value))
(defvar async-debug)

(defun vow-async-start (function &optional on-message)
  "Call FUNCTION in a child Emacs and return a vow for its value.
The child Emacs is started by `async-start' of the async package,
so FUNCTION and its value must be printable and readable.  The vow
is rejected with the error FUNCTION signals in the child, or with
`vow-child-failed' when the child exits without a result.  ON-MESSAGE,
when non-nil, is called with each message the child sends with
`async-send'.  An error or quit in ON-MESSAGE rejects the vow and
stops the child Emacs."
  (require 'async)
  (vow-new
   (lambda (resolve reject)
     (let (proc stopping reading-result reply)
       (setq proc
             (async-start
              `(lambda ()
                 (condition-case-unless-debug err
                     (list 'vow-child-result 'fulfilled (funcall ',function))
                   (error (list 'vow-child-result 'rejected err))))
              (lambda (result)
                (if reading-result
                    (setq reply result)
                  (when (and on-message (async-message-p result))
                    (vow--rejecting
                        (lambda (reason)
                          (setq on-message nil
                                stopping t)
                          (let ((buffer (and proc (process-buffer proc))))
                            (when (process-live-p proc)
                              (set-process-filter proc nil)
                              (delete-process proc))
                            (when (and (buffer-live-p buffer) (not async-debug))
                              (vow--enqueue
                               (lambda ()
                                 (when (buffer-live-p buffer)
                                   (kill-buffer buffer))))))
                          (funcall reject reason))
                      (funcall on-message result)))))))
       (set-process-sentinel
        proc
        (lambda (process event)
          (unless (or stopping (process-live-p process))
            (let ((buffer (process-buffer process))
                  (status (process-status process))
                  (code (process-exit-status process)))
              (unwind-protect
                  (vow--rejecting reject
                    (when (and (eq status 'exit) (zerop code))
                      (setq reading-result t)
                      (condition-case nil
                          (async-when-done process event)
                        ((end-of-file invalid-read-syntax scan-error) nil)))
                    (pcase reply
                      (`(vow-child-result fulfilled ,value) (funcall resolve value))
                      (`(vow-child-result rejected ,reason) (funcall reject reason))
                      (_ (funcall reject (list 'vow-child-failed status code)))))
                (when (and (buffer-live-p buffer) (not async-debug))
                  (kill-buffer buffer)))))))))))

;;; Blocking wait

(defun vow-wait (vow &optional timeout)
  "Wait synchronously for VOW to settle and return its value.
When VOW is rejected, signal its reason (wrapping a non-error reason
as (vow-rejected REASON)).  When TIMEOUT seconds pass before VOW
settles, signal (vow-timeout TIMEOUT).  Timers, process filters and
sentinels keep running while waiting.  \\[keyboard-quit] while idle
between jobs interrupts `vow-wait' and leaves VOW pending in the
background (pass a `vow-token' to cancel the operation itself), while
\\[keyboard-quit] inside a running job rejects that job's vow with
\(quit) and signals `quit' again.  Use this at top level, at the end
of batch scripts, and in tests; inside async code, use `vow-await'."
  (let ((vow (vow-resolved vow))
        (deadline (and timeout (+ (float-time) timeout))))
    (when (eq (vow-state vow) 'pending)
      (cl-incf (vow--waiters vow))
      (unwind-protect
          (condition-case err
              (progn
                (when vow--jobs-head
                  (vow--drain))
                (while (eq (vow-state vow) 'pending)
                  (let ((remaining (and deadline (- deadline (float-time)))))
                    (when (and remaining (<= remaining 0))
                      (signal 'vow-timeout (list timeout)))
                    (if vow--jobs-head
                        (vow--drain)
                      ;; Run due timers before committing to a timed wait.
                      (accept-process-output nil 0)
                      (when (and (eq (vow-state vow) 'pending) (not vow--jobs-head))
                        (accept-process-output nil (if remaining (min 0.001 remaining) 0.001))))))
                (setf (vow--handled vow) t))
            (quit
             (when (and (eq (vow-state vow) 'rejected) (equal (vow-value vow) err))
               (setf (vow--handled vow) t))
             (signal (car err) (cdr err))))
        (cl-decf (vow--waiters vow))
        (when (eq (vow-state vow) 'rejected)
          (vow--queue-rejection-warning vow))))
    (if (eq (vow-state vow) 'fulfilled)
        (vow-value vow)
      (setf (vow--handled vow) t)
      (vow--signal (vow-value vow)))))

(defun vow-wait-while-no-input (vow &optional timeout)
  "Wait for VOW to settle while there is no input and return its value.
TIMEOUT and rejection handling are as in `vow-wait'.  Signal
`vow-interrupted' when input arrives, or `quit' on \\[keyboard-quit]."
  (let ((result (while-no-input (cons 'vow-ok (vow-wait vow timeout)))))
    (cond
     ((eq result t) (signal 'vow-interrupted nil))
     ((null result)
      (setq quit-flag nil)
      (signal 'quit nil))
     (t (cdr result)))))


;;; Async and await

(defun vow--spawn (iterator &optional enter completion)
  "Run ITERATOR, an iterator of async code, and return a vow for its result.
ITERATOR yields the vows it awaits and receives a function that
returns the awaited value or signals the rejection reason.  Each step
runs in the buffer that was current when the previous step stopped.
If that buffer was killed, run in a temporary buffer and signal
`vow-buffer-killed' at the await.  Restore the caller's current buffer
after each step.  When ENTER is non-nil, call it with a function of no
arguments to run each step.  Edebug uses it to reenter instrumented code.
When COMPLETION is non-nil, ITERATOR prefixes its return value with that
marker so a user-signaled `iter-end-of-sequence' can be rejected."
  (pcase-let ((`(,vow ,resolve ,reject) (vow-with-resolvers))
              (buffer (current-buffer)))
    (letrec ((run
              (lambda (resume)
                (if (buffer-live-p buffer)
                    (with-current-buffer buffer
                      (prog1 (iter-next iterator resume)
                        (setq buffer (current-buffer))))
                  (with-temp-buffer
                    (let ((temporary-buffer (current-buffer))
                          (killed buffer))
                      (prog1 (iter-next iterator
                                        (lambda () (signal 'vow-buffer-killed (list killed))))
                        (unless (eq temporary-buffer (current-buffer))
                          (setq buffer (current-buffer)))))))))
             (step
              (lambda (resume)
                (condition-case err
                    (let ((awaited (if enter
                                       (funcall enter (lambda () (funcall run resume)))
                                     (funcall run resume))))
                      (vow--subscribe
                       (vow-resolved awaited)
                       (lambda (state value)
                         (funcall step (if (eq state 'fulfilled)
                                           (lambda () value)
                                         (lambda () (vow--signal value)))))))
                  (iter-end-of-sequence
                   (cond
                    ((null completion) (funcall resolve (cdr err)))
                    ((eq (car-safe (cdr err)) completion) (funcall resolve (cddr err)))
                    (t (funcall reject err))))
                  ((debug error) (funcall reject (vow--reason err)))
                  (quit (funcall reject err)
                        (signal (car err) (cdr err)))))))
      (funcall step nil))
    vow))

(eval-and-compile
  (defun vow--yield-p-forms (forms)
    "Return non-nil if any expression in list FORMS calls `iter-yield'."
    (let ((found nil))
      (while (and (consp forms) (not found))
        (setq found (vow--yield-p (car forms))
              forms (cdr forms)))
      found))

  (defun vow--yield-p (form)
    "Return non-nil if the macroexpanded FORM calls `iter-yield'."
    (pcase form
      (`(iter-yield . ,_) t)
      (`(quote . ,_) nil)
      (`(function . ,_) nil)
      (`(,(or 'let 'let*) ,bindings . ,body)
       (or (let ((rest bindings)
                 (found nil))
             (while (and (consp rest) (not found))
               (let ((binding (car rest)))
                 (when (and (consp binding) (consp (cdr binding)))
                   (setq found (vow--yield-p (cadr binding)))))
               (setq rest (cdr rest)))
             found)
           (vow--yield-p-forms body)))
      (`(setq . ,pairs)
       (let ((found nil))
         (while (and (consp pairs) (not found))
           (setq pairs (cdr pairs))
           (when (consp pairs)
             (setq found (vow--yield-p (car pairs))
                   pairs (cdr pairs))))
         found))
      (`(cond . ,clauses)
       (let ((found nil))
         (while (and (consp clauses) (not found))
           (setq found (vow--yield-p-forms (car clauses))
                 clauses (cdr clauses)))
         found))
      (`(condition-case ,_var ,bodyform . ,handlers)
       (or (vow--yield-p bodyform)
           (let ((found nil))
             (while (and (consp handlers) (not found))
               (setq found (vow--yield-p-forms (cdr-safe (car handlers)))
                     handlers (cdr handlers)))
             found)))
      (`(,(or 'defvar 'defconst) ,_sym . ,rest)
       (and (consp rest) (vow--yield-p (car rest))))
      (`(,head . ,args)
       (or (and (consp head) (vow--yield-p head))
           (vow--yield-p-forms args))))))

(eval-and-compile
  (defun vow--rewrite-forms (forms)
    "Rewrite each expression in list FORMS with `vow--rewrite'."
    (let ((result nil))
      (while (consp forms)
        (push (vow--rewrite (car forms)) result)
        (setq forms (cdr forms)))
      (nconc (nreverse result) forms)))

  (defun vow--rewrite (form)
    "Return the macroexpanded FORM rewritten for generator.el.
`save-current-buffer', `save-excursion', `cl-locally' and
`condition-case' (`nil' variable or `:success' handler) around
`vow-await' are rewritten into forms that generator.el supports.
Signal an error when `vow-await' is inside `save-restriction', a
nested lambda, or a cleanup form of `unwind-protect'."
    (pcase form
      (`(quote . ,_) form)
      (`(function (lambda ,_args . ,body))
       (when (vow--yield-p-forms body)
         (error "`vow-await' cannot be used inside a nested lambda; use `dolist' or `while'"))
       form)
      (`(function . ,_) form)
      (`(,(and (or 'let 'let*) op) ,bindings . ,body)
       `(,op ,(mapcar (lambda (binding)
                        (if (and (consp binding) (consp (cdr binding)))
                            `(,(car binding) ,(vow--rewrite (cadr binding))
                              ,@(cddr binding))
                          binding))
                      bindings)
             ,@(vow--rewrite-forms body)))
      (`(setq . ,pairs)
       (let ((result nil))
         (while (consp pairs)
           (push (car pairs) result)
           (setq pairs (cdr pairs))
           (when (consp pairs)
             (push (vow--rewrite (car pairs)) result)
             (setq pairs (cdr pairs))))
         `(setq ,@(nconc (nreverse result) pairs))))
      (`(cond . ,clauses)
       `(cond ,@(mapcar #'vow--rewrite-forms clauses)))
      (`(condition-case ,var ,bodyform . ,handlers)
       (let ((success (assq :success handlers))
             (handler-yields
              (seq-some (lambda (handler)
                          (vow--yield-p-forms (cdr-safe handler)))
                        handlers)))
         (if (and success (or (vow--yield-p bodyform) handler-yields))
             (let ((err-var (or var (make-symbol "_err")))
                   (succeeded (make-symbol "succeeded"))
                   (result (make-symbol "result"))
                   (error-handlers
                    (seq-remove (lambda (handler)
                                  (eq (car-safe handler) :success))
                                handlers)))
               `(let ((,succeeded nil)
                      (,result nil))
                  (setq ,result
                        (condition-case ,err-var
                            (prog1 ,(vow--rewrite bodyform)
                              (setq ,succeeded t))
                          ,@(mapcar (lambda (handler)
                                      `(,(car handler)
                                        ,@(vow--rewrite-forms (cdr handler))))
                                    error-handlers)))
                  (if ,succeeded
                      ,(if var
                           `(let ((,var ,result))
                              ,@(vow--rewrite-forms (cdr success)))
                         `(progn ,@(vow--rewrite-forms (cdr success))))
                    ,result)))
           `(condition-case ,(if (and (null var)
                                      (or (vow--yield-p bodyform) handler-yields))
                                 (make-symbol "_err")
                               var)
                ,(vow--rewrite bodyform)
              ,@(mapcar (lambda (handler)
                          `(,(car handler)
                            ,@(vow--rewrite-forms (cdr handler))))
                        handlers)))))
      (`(unwind-protect ,bodyform . ,unwindforms)
       (when (vow--yield-p-forms unwindforms)
         (error "`vow-await' cannot be used in a cleanup form of `unwind-protect'; use `vow-using'"))
       `(unwind-protect ,(vow--rewrite bodyform)
          ,@(vow--rewrite-forms unwindforms)))
      (`(save-current-buffer . ,body)
       (if (vow--yield-p-forms body)
           (let ((buffer (make-symbol "buffer")))
             `(let ((,buffer (current-buffer)))
                (unwind-protect
                    (progn ,@(vow--rewrite-forms body))
                  (when (buffer-live-p ,buffer)
                    (set-buffer ,buffer)))))
         `(save-current-buffer ,@(vow--rewrite-forms body))))
      (`(save-excursion . ,body)
       (if (vow--yield-p-forms body)
           (let ((marker (make-symbol "marker")))
             `(let ((,marker (point-marker)))
                (unwind-protect
                    (progn ,@(vow--rewrite-forms body))
                  (when (buffer-live-p (marker-buffer ,marker))
                    (set-buffer (marker-buffer ,marker))
                    (goto-char ,marker))
                  (set-marker ,marker nil))))
         `(save-excursion ,@(vow--rewrite-forms body))))
      (`(save-restriction . ,body)
       (when (vow--yield-p-forms body)
         (error "`vow-await' cannot be used inside `save-restriction'; narrow before or after awaiting"))
       `(save-restriction ,@(vow--rewrite-forms body)))
      (`(cl-locally . ,body)
       (if (vow--yield-p-forms body)
           (let ((rest (if (eq (car-safe (car-safe body)) 'declare)
                           (cdr body)
                         body)))
             `(progn ,@(vow--rewrite-forms rest)))
         `(cl-locally ,@(vow--rewrite-forms body))))
      (`(,(and (or 'defvar 'defconst) op) ,sym . ,rest)
       (if (not (consp rest))
           form
         (when (vow--yield-p (car rest))
           (error "`vow-await' cannot be used inside `%s'; compute the value before defining" op))
         `(,op ,sym ,(vow--rewrite (car rest)) ,@(cdr rest))))
      (`(interactive . ,args)
       (when (vow--yield-p-forms args)
         (error "`vow-await' cannot be used inside `interactive'"))
       `(interactive ,@(vow--rewrite-forms args)))
      (`(,head . ,args)
       `(,(if (consp head) (vow--rewrite head) head)
         ,@(vow--rewrite-forms args)))
      (_ form))))

(defvar edebug-execution-mode)
(defvar edebug-next-execution-mode)
(declare-function edebug-enter "edebug" (func args body))

(defun vow--edebug-enter (name args)
  "Return a function that runs a step of async code NAME under Edebug.
ARGS is a function that returns the arguments to show.  The
returned function takes a function of no arguments that runs the
step, and enters Edebug again with the execution mode that the
previous step ended in, so that `g' and `c' go on after
`vow-await'."
  (let ((mode nil))
    (lambda (thunk)
      (when mode
        (setq edebug-next-execution-mode mode))
      (unwind-protect
          (edebug-enter name (funcall args) thunk)
        (setq mode edebug-execution-mode)))))

(eval-and-compile
  (defun vow--expand (body)
    "Return a form that runs BODY as async code and returns a vow.
When Edebug has instrumented BODY, run each step through
`edebug-enter' so that stepping continues after `vow-await'."
    (let ((enter nil)
          (completion (make-symbol "completion")))
      (pcase body
        (`((edebug-enter ',name ,args #'(lambda () . ,forms)))
         (when (eq (car forms) :closure-dont-trim-context)
           (setq forms (cdr forms)))
         (setq body forms)
         (setq enter `(vow--edebug-enter ',name (lambda () ,args)))))
      `(let ((,completion (make-symbol "vow-completion")))
         (vow--spawn
          (funcall
           (iter-lambda ()
             (cons ,completion
                   ,(vow--rewrite
                     (macroexpand-all
                      (macroexp-progn body)
                      (cons (cons 'vow--in-async #'ignore)
                            macroexpand-all-environment))))))
          ,enter ,completion)))))

(defmacro vow-await (form)
  "Wait for the vow FORM returns and return its value.
When the vow is rejected, signal its reason.  FORM may also return
a non-vow value, which is returned after the current job.  Use this
inside `vow-defun', `vow-lambda' or `vow-async', but not inside
`save-restriction', a nested lambda or a cleanup form of
`unwind-protect'.  The current buffer is kept across the wait."
  (declare (debug (form)))
  (unless (assq 'vow--in-async macroexpand-all-environment)
    (error "`vow-await' can only be used inside `vow-async', `vow-lambda' or `vow-defun'"))
  `(funcall (iter-yield ,form)))

(defmacro vow-async (&rest body)
  "Run BODY as async code and return a vow for its value.
BODY runs at once until the first `vow-await'."
  (declare (indent 0) (debug (&define def-body)))
  (vow--expand body))

(defmacro vow-lambda (arglist &rest body)
  "Return a function of ARGLIST that runs BODY as async code.
The function returns a vow for the value of BODY.  BODY may start
with a docstring and an `interactive' form."
  (declare (doc-string 2) (indent defun)
           (debug (&define lambda-list lambda-doc
                           [&optional ("interactive" interactive)]
                           def-body)))
  (pcase-let ((`(,decls . ,body) (macroexp-parse-body body)))
    `(lambda ,arglist ,@decls ,(vow--expand body))))

(defmacro vow-defun (name arglist &rest body)
  "Define NAME as a function of ARGLIST that runs BODY as async code.
The function returns a vow for the value of BODY.  BODY may start
with a docstring, a `declare' form and an `interactive' form.  To
autoload an interactive command defined with `vow-defun', write an
explicit autoload form such as:
  ;;;###autoload (autoload \\='NAME \"FILE\" \"DOC\" t)"
  (declare (doc-string 3) (indent 2)
           (debug (&define name lambda-list lambda-doc
                           [&optional ("declare" def-declarations)]
                           [&optional ("interactive" interactive)]
                           def-body)))
  (pcase-let ((`(,decls . ,body) (macroexp-parse-body body)))
    `(defun ,name ,arglist ,@decls ,(vow--expand body))))

;;; Async sequences

(defun vow-from-async (items &optional function)
  "Return a vow for the list of the awaited elements of ITEMS.
ITEMS is a sequence or a generator.el iterator, which is read lazily.
Each element is awaited before the next one is read.  When FUNCTION
is non-nil, it is called with each awaited element, and its value is
awaited and collected instead.  An iterator is closed when the vow
settles.  This is `Array.fromAsync' of ECMAScript 2026; use
`vow-all' to await the elements concurrently."
  (vow-async
   (let* ((iterator-p (and (functionp items)
                           (not (listp items))
                           (not (symbolp items))))
          (iterator (and iterator-p items))
          (rest (and (not iterator-p) (append items nil)))
          (result nil)
          (done nil))
     (unwind-protect
         (while (not done)
           (let ((item (cond
                        (iterator
                         (condition-case nil
                             (iter-next iterator)
                           (iter-end-of-sequence (setq done t) nil)))
                        (rest (pop rest))
                        (t (setq done t) nil))))
             (unless done
               (let ((value (vow-await item)))
                 (push (if function (vow-await (funcall function value)) value)
                       result)))))
       (when iterator
         (iter-close iterator)))
     (nreverse result))))


;;; Resource management

(defvar vow--probing-dispose nil
  "Non-nil while probing whether `vow-dispose' applies to a resource.")

(cl-defgeneric vow-dispose (resource)
  "Release RESOURCE, and return a vow or a value to await.
`vow-using' and `vow-stack-use' call this.  Define a method for your
own resource types.  Methods are defined for buffers, processes,
timers, markers, overlays, `vow-token' and `vow-stack'.")

(cl-defmethod vow-dispose :around (_resource)
  "Return t without disposing when `vow--probing-dispose' is non-nil."
  (if vow--probing-dispose
      t
    (cl-call-next-method)))

(defun vow--disposable-p (resource)
  "Return non-nil if `vow-dispose' has an applicable method for RESOURCE."
  (condition-case nil
      (let ((vow--probing-dispose t))
        (vow-dispose resource))
    (cl-no-method nil)))

(cl-defmethod vow-dispose ((buffer buffer))
  "Kill BUFFER when it is live."
  (when (buffer-live-p buffer)
    (kill-buffer buffer)))

(cl-defmethod vow-dispose ((process process))
  "Delete PROCESS when it is live."
  (when (process-live-p process)
    (delete-process process)))

(cl-defmethod vow-dispose ((timer timer))
  "Cancel TIMER."
  (cancel-timer timer))

(cl-defmethod vow-dispose ((marker marker))
  "Make MARKER point nowhere."
  (set-marker marker nil))

(cl-defmethod vow-dispose ((overlay overlay))
  "Delete OVERLAY."
  (delete-overlay overlay))

(cl-defmethod vow-dispose ((token vow-token))
  "Cancel TOKEN."
  (vow-token-cancel token))

(cl-defstruct (vow-stack (:constructor vow-stack-new ())
                         (:copier nil))
  "A stack of resources disposed together, like `AsyncDisposableStack'."
  (-disposers nil :documentation "Functions that dispose resources, newest first.")
  (disposed nil :documentation "Non-nil after the stack was disposed or moved."))

(defun vow--stack-push (stack disposer)
  "Push DISPOSER, a function of no arguments, onto STACK."
  (when (vow-stack-disposed stack)
    (signal 'vow-disposed (list stack)))
  (push disposer (vow-stack--disposers stack)))

(defun vow-stack-use (stack resource)
  "Register RESOURCE on STACK to be disposed by `vow-dispose'.
A nil RESOURCE is not registered.  Signal `vow-disposed' if STACK is
disposed, or `wrong-type-argument' if no `vow-dispose' method applies
to RESOURCE.  Return RESOURCE."
  (when (vow-stack-disposed stack)
    (signal 'vow-disposed (list stack)))
  (when resource
    (unless (vow--disposable-p resource)
      (signal 'wrong-type-argument (list 'vow-dispose resource)))
    (vow--stack-push stack (lambda () (vow-dispose resource))))
  resource)

(defun vow-stack-adopt (stack value function)
  "Register VALUE on STACK to be disposed by calling FUNCTION with it.
Return VALUE."
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (vow--stack-push stack (lambda () (funcall function value)))
  value)

(defun vow-stack-defer (stack function)
  "Register FUNCTION on STACK to be called with no arguments on disposal."
  (unless (functionp function)
    (signal 'wrong-type-argument (list 'functionp function)))
  (vow--stack-push stack function)
  nil)

(defun vow-stack-move (stack)
  "Return a new stack with the resources of STACK, and mark STACK disposed."
  (when (vow-stack-disposed stack)
    (signal 'vow-disposed (list stack)))
  (let ((new (vow-stack-new)))
    (setf (vow-stack--disposers new) (vow-stack--disposers stack)
          (vow-stack--disposers stack) nil
          (vow-stack-disposed stack) t)
    new))

(defun vow--stack-close (stack failure)
  "Dispose the resources of STACK, newest first, awaiting each one.
FAILURE and the fulfilled value of the returned vow are each a list
of one rejection reason on failure, or nil on success.  A disposal
failure replaces the previous reason, keeping it in the error object
\(vow-suppressed NEW-ERROR PREVIOUS-ERROR)."
  (let ((disposers (vow-stack--disposers stack)))
    (setf (vow-stack--disposers stack) nil
          (vow-stack-disposed stack) t)
    (named-let next ((disposers disposers) (failure failure))
      (if (null disposers)
          (vow-resolved failure)
        (vow-then (condition-case err
                      (funcall (car disposers))
                    ((debug error) (vow-rejected (vow--reason err)))
                    (quit (vow-rejected err)))
                  (lambda (_) (next (cdr disposers) failure))
                  (lambda (reason)
                    (next (cdr disposers)
                          (list (if failure
                                    (list 'vow-suppressed reason (car failure))
                                  reason)))))))))

(defun vow-stack-dispose (stack)
  "Dispose the resources of STACK, newest first, and return a vow.
Each disposal is awaited before the next one.  The vow is rejected
when a disposal fails; see `vow-suppressed'.  Disposing a disposed
stack does nothing."
  (if (vow-stack-disposed stack)
      (vow-resolved nil)
    (vow-then (vow--stack-close stack nil)
              (lambda (failure) (when failure (vow-rejected (car failure)))))))

(cl-defmethod vow-dispose ((stack vow-stack))
  "Dispose the resources of STACK."
  (vow-stack-dispose stack))

(defun vow--using-finish (value failure)
  "Return VALUE, or signal the rejection reason boxed in FAILURE."
  (if failure
      (vow--signal (car failure))
    value))

(defmacro vow-using (bindings &rest body)
  "Bind resources by BINDINGS, run BODY, and dispose the resources.
Each binding is (VAR INIT) or (VAR INIT DISPOSER).  The resources
are bound in order like `let*' and disposed in reverse order.
Await each disposal when BODY returns or signals an error or quit.
A nonlocal throw starts disposal and continues immediately.
A resource is disposed by `vow-dispose', or by calling
DISPOSER with it; a nil resource is skipped.  An error in a disposal
replaces the error of BODY, which is kept in `vow-suppressed'.  Use
this inside async code; it is `await using' of ECMAScript 2027."
  (declare (indent 1)
           (debug ((&rest (symbolp form &optional form)) body)))
  (unless (assq 'vow--in-async macroexpand-all-environment)
    (error "`vow-using' can only be used inside `vow-async', `vow-lambda' or `vow-defun'"))
  (unless (proper-list-p bindings)
    (error "Invalid `vow-using' bindings: %S" bindings))
  (let ((stack (make-symbol "stack"))
        (value (make-symbol "value"))
        (failure (make-symbol "failure"))
        (normal-or-caught (make-symbol "normal-or-caught"))
        (resource (make-symbol "resource"))
        (adopted (make-symbol "adopted"))
        (err (make-symbol "err"))
        (parsed-bindings
         (mapcar
          (lambda (binding)
            (pcase binding
              (`(,(and (pred symbolp) var
                       (guard (not (memq var '(nil t))))
                       (guard (not (keywordp var))))
                 ,init)
               (list var :use init))
              (`(,(and (pred symbolp) var
                       (guard (not (memq var '(nil t))))
                       (guard (not (keywordp var))))
                 ,init ,disposer)
               (list var :adopt init disposer))
              (_
               (error "Invalid `vow-using' binding: %S" binding))))
          bindings)))
    `(let ((,stack (vow-stack-new))
           (,value nil)
           (,failure nil)
           (,normal-or-caught nil))
       (unwind-protect
           (progn
             (condition-case ,err
                 (setq ,value
                       (let* ,(mapcar
                               (pcase-lambda (`(,var ,kind ,init . ,rest))
                                 `(,var
                                   ,(if (eq kind :adopt)
                                        `(let ((,resource ,init))
                                           (when ,resource
                                             (let ((,adopted nil))
                                               (unwind-protect
                                                   (prog1 (vow-stack-adopt
                                                           ,stack ,resource ,(car rest))
                                                     (setq ,adopted t))
                                                 (unless ,adopted
                                                   (when (vow--disposable-p ,resource)
                                                     (vow-stack-use ,stack ,resource)))))))
                                      `(vow-stack-use ,stack ,init))))
                               parsed-bindings)
                         ,@body))
               ((debug error) (setq ,failure (list (vow--reason ,err))))
               (quit (setq ,failure (list ,err))))
             (setq ,normal-or-caught t))
         (unless ,normal-or-caught (vow-stack-dispose ,stack)))
       (vow--using-finish ,value (vow-await (vow--stack-close ,stack ,failure))))))

(provide 'vow)

;;; vow.el ends here
