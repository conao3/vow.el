;;; vow.el --- Promises/A+ and async/await  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Naoya Yamashita

;; Author: Naoya Yamashita <conao3@gmail.com>
;; Version: 0.0.1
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
;; Handlers registered with `vow-then' always run asynchronously, in
;; the order they were registered, from a job queue drained by a timer.
;; A rejection reason is usually an error object (ERROR-SYMBOL . DATA),
;; and an error signaled in a handler rejects the vow it returns.
;;
;;   (vow-then (vow-delay 1 "done")
;;             (lambda (value) (message "%s" value)))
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
;; The async forms are built on generator.el.  `vow-await' must appear
;; directly in the async body, not inside a nested lambda, and the
;; macro expansion signals an error otherwise.  A dynamic binding made
;; around `vow-await' is in effect only while the async code runs, and
;; it is made again when the code resumes.
;;
;; The async forms support Edebug: instrument them with
;; `edebug-defun' and stepping continues after each `vow-await'.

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
The remaining jobs run from the next timer, so that Emacs can
redisplay and read input between drains."
  :type 'natnum)

(defcustom vow-unhandled-rejection-function #'vow-warn-unhandled-rejection
  "Function called with a vow rejected without a rejection handler.
It is called after the jobs queued at the time of the rejection
have run.  nil means to do nothing."
  :type '(choice (const :tag "Do nothing" nil) function))

(define-error 'vow-error "Vow error")
(define-error 'vow-rejected "Vow rejected" 'vow-error)
(define-error 'vow-cycle "Vow resolved with itself" 'vow-error)
(define-error 'vow-aggregate "All vows were rejected" 'vow-error)
(define-error 'vow-timeout "Timed out waiting for a vow" 'vow-error)

(cl-defstruct (vow (:constructor vow--make)
                   (:copier nil))
  "A promise that settles once to a fulfilled value or a rejection reason."
  (state 'pending :documentation "One of `pending', `fulfilled' or `rejected'.")
  (value nil :documentation "The fulfilled value or the rejection reason.")
  (-reactions nil :documentation "Jobs to queue on settlement, newest first.")
  (-handled nil :documentation "Non-nil when a reaction was registered."))


;;; Job queue

(defvar vow--jobs-head nil
  "First cons of the job queue.")

(defvar vow--jobs-tail nil
  "Last cons of the job queue.")

(defvar vow--timer nil
  "Timer that drains the job queue, or nil.")

(defun vow--schedule ()
  "Start the timer that drains the job queue unless it is running."
  (unless vow--timer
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
  (let ((count 0))
    (unwind-protect
        (while (and vow--jobs-head (< count vow-drain-limit))
          (let ((job (car vow--jobs-head)))
            (setq vow--jobs-head (cdr vow--jobs-head))
            (unless vow--jobs-head
              (setq vow--jobs-tail nil))
            (setq count (1+ count))
            (funcall job)))
      (when vow--jobs-head
        (vow--schedule)))))


;;; Settlement

(defun vow-warn-unhandled-rejection (vow)
  "Display a warning about VOW, which was rejected without a handler."
  (display-warning 'vow (format "Unhandled rejection: %S" (vow-value vow))))

(defun vow--settle (vow state value)
  "Settle VOW to STATE with VALUE and queue its reactions."
  (setf (vow-state vow) state
        (vow-value vow) value)
  (let ((reactions (nreverse (vow--reactions vow))))
    (setf (vow--reactions vow) nil)
    (dolist (job reactions)
      (vow--enqueue job)))
  (when (and (eq state 'rejected) (not (vow--handled vow)))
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

(defun vow--resolve (vow value)
  "Resolve VOW with VALUE by the Promises/A+ resolution procedure.
When VALUE is a vow, VOW adopts its state."
  (cond
   ((eq vow value)
    (vow--settle vow 'rejected (list 'vow-cycle)))
   ((vow-p value)
    (vow--subscribe value (lambda (state result)
                            (vow--settle vow state result))))
   (t
    (vow--settle vow 'fulfilled value))))

(defun vow--signal (reason)
  "Signal REASON, the reason of a rejected vow.
An error object is signaled as is, and any other value is signaled
as the data of `vow-rejected'."
  (if (and (consp reason)
           (symbolp (car reason))
           (get (car reason) 'error-conditions))
      (signal (car reason) (cdr reason))
    (signal 'vow-rejected (list reason))))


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
optional reason.  An error signaled in EXECUTOR rejects the vow."
  (pcase-let ((`(,vow ,resolve ,reject) (vow-with-resolvers)))
    (condition-case err
        (funcall executor resolve reject)
      ((debug error) (funcall reject err)))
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

(defun vow-delay (seconds &optional value)
  "Return a vow fulfilled with VALUE after SECONDS."
  (vow-new (lambda (resolve _reject)
             (run-at-time seconds nil resolve value))))


;;; Chaining

(defun vow-then (vow &optional on-fulfilled on-rejected)
  "Return a vow for the result of a handler of VOW.
When VOW is fulfilled, call ON-FULFILLED with its value, and when
it is rejected, call ON-REJECTED with its reason.  The returned vow
is resolved with the value of the handler, or rejected with the
error the handler signals.  A missing handler passes the
settlement of VOW through.  VOW may also be a non-vow value."
  (let ((next (vow--make)))
    (vow--subscribe
     (vow-resolved vow)
     (lambda (state value)
       (let ((handler (if (eq state 'fulfilled) on-fulfilled on-rejected)))
         (if (not handler)
             (vow--settle next state value)
           (condition-case err
               (vow--resolve next (funcall handler value))
             ((debug error) (vow--settle next 'rejected err)))))))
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
  "Return a vow fulfilled with the list of values of VOWS.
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
  "Return a vow fulfilled with the outcomes of VOWS once all settle.
Each outcome is a plist (:status fulfilled :value VALUE) or
\(:status rejected :reason REASON), in the order of VOWS."
  (vow-all
   (mapcar (lambda (vow)
             (vow-then vow
                       (lambda (value) (list :status 'fulfilled :value value))
                       (lambda (reason) (list :status 'rejected :reason reason))))
           vows)))

(defun vow-race (vows)
  "Return a vow that settles like the first of VOWS to settle."
  (vow-new
   (lambda (resolve reject)
     (dolist (vow vows)
       (vow--subscribe (vow-resolved vow)
                       (lambda (state value)
                         (if (eq state 'fulfilled)
                             (funcall resolve value)
                           (funcall reject value))))))))

(defun vow-any (vows)
  "Return a vow fulfilled with the value of the first of VOWS fulfilled.
When all of VOWS are rejected, it is rejected with the error object
\(vow-aggregate REASONS), where REASONS are in the order of VOWS."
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


;;; Blocking wait

(defun vow-wait (vow &optional timeout)
  "Wait for VOW to settle and return its value.
When VOW is rejected, signal its reason.  When TIMEOUT seconds pass
before VOW settles, signal `vow-timeout'.  Timers, process filters
and sentinels keep running while waiting.  Use this at top level and
in tests; inside async code, use `vow-await'."
  (let ((vow (vow-resolved vow))
        (deadline (and timeout (+ (float-time) timeout))))
    (setf (vow--handled vow) t)
    (while (eq (vow-state vow) 'pending)
      (when (and deadline (< deadline (float-time)))
        (signal 'vow-timeout (list timeout)))
      (if vow--jobs-head
          (vow--drain)
        (accept-process-output nil 0.01)))
    (if (eq (vow-state vow) 'fulfilled)
        (vow-value vow)
      (vow--signal (vow-value vow)))))


;;; Async and await

(defun vow--spawn (iterator &optional enter)
  "Run ITERATOR, an iterator of async code, and return a vow for its result.
ITERATOR yields the vows it awaits and receives a function that
returns the awaited value or signals the rejection reason.  ENTER,
when non-nil, is called with a function of no arguments to run each
step; Edebug uses it to enter the instrumented code again."
  (pcase-let ((`(,vow ,resolve ,reject) (vow-with-resolvers)))
    (letrec ((step
              (lambda (resume)
                (condition-case err
                    (let ((awaited
                           (if enter
                               (funcall enter (lambda () (iter-next iterator resume)))
                             (iter-next iterator resume))))
                      (vow--subscribe
                       (vow-resolved awaited)
                       (lambda (state value)
                         (funcall step (if (eq state 'fulfilled)
                                           (lambda () value)
                                         (lambda () (vow--signal value)))))))
                  (iter-end-of-sequence (funcall resolve (cdr err)))
                  ((debug error) (funcall reject err))))))
      (funcall step nil))
    vow))

(defun vow--yield-in-lambda-p (form &optional in-lambda)
  "Return non-nil if FORM calls `iter-yield' inside a nested lambda.
FORM is fully macroexpanded.  IN-LAMBDA is non-nil inside a lambda."
  (pcase form
    (`(quote . ,_) nil)
    (`(function (lambda . ,body))
     (vow--yield-in-lambda-p body t))
    ((pred consp)
     (or (and in-lambda (eq (car form) 'iter-yield))
         (let ((found nil))
           (while (and (consp form) (not found))
             (setq found (vow--yield-in-lambda-p (car form) in-lambda))
             (setq form (cdr form)))
           found)))))

(defun vow--expand (body)
  "Return a form that runs BODY as async code and returns a vow.
When Edebug has instrumented BODY, run each step through
`edebug-enter' so that stepping continues after `vow-await'.
Signal an error when `vow-await' is used inside a nested lambda."
  (let ((enter nil))
    (pcase body
      (`((edebug-enter ',name ,args #'(lambda () . ,forms)))
       (when (eq (car forms) :closure-dont-trim-context)
         (setq forms (cdr forms)))
       (setq body forms)
       (setq enter `(lambda (thunk) (edebug-enter ',name ,args thunk)))))
    (when (vow--yield-in-lambda-p
           (macroexpand-all (macroexp-progn body) macroexpand-all-environment))
      (error "`vow-await' cannot be used inside a nested lambda"))
    `(vow--spawn (funcall (iter-lambda () ,@body)) ,@(and enter (list enter)))))

(defmacro vow-await (form)
  "Wait for the vow FORM returns and return its value.
When the vow is rejected, signal its reason.  FORM may also return
a non-vow value, which is returned after the current job.  Use this
only directly inside `vow-defun', `vow-lambda' or `vow-async', not
inside a nested lambda."
  (declare (debug (form)))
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
with a docstring, a `declare' form and an `interactive' form."
  (declare (doc-string 3) (indent 2)
           (debug (&define name lambda-list lambda-doc
                           [&optional ("declare" def-declarations)]
                           [&optional ("interactive" interactive)]
                           def-body)))
  (pcase-let ((`(,decls . ,body) (macroexp-parse-body body)))
    `(defun ,name ,arglist ,@decls ,(vow--expand body))))

(provide 'vow)

;;; vow.el ends here
