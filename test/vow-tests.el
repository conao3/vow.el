;;; vow-tests.el --- Test definitions for vow  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Naoya Yamashita

;; Author: Naoya Yamashita <conao3@gmail.com>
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

;; Test definitions for `vow'.
;;
;; cort evaluates the given forms with dynamic binding, so each case
;; is written as a function in this lexically bound file and the
;; cort form only calls it.


;;; Code:

(require 'bytecomp)
(require 'cort)
(require 'edebug)
(require 'vow)

(defvar vow-tests--dynamic 'global
  "Variable bound dynamically around `vow-await' in the tests.")

(defun vow-tests--outcome (vow)
  "Wait for VOW and return (fulfilled VALUE) or (rejected REASON)."
  (condition-case nil
      (vow-wait vow 5)
    (vow-timeout (when (eq (vow-state vow) 'pending) (error "Timed out")))
    (error nil))
  (list (vow-state vow) (vow-value vow)))

(defmacro vow-tests--quietly (&rest body)
  "Run BODY without reporting unhandled rejections."
  (declare (indent 0))
  `(let ((vow-unhandled-rejection-function nil))
     ,@body))


;;; Promises/A+

(defun vow-tests--settle-once ()
  (vow-tests--quietly
    (list (vow-tests--outcome
           (vow-new (lambda (resolve reject)
                      (funcall resolve 1)
                      (funcall resolve 2)
                      (funcall reject 'no))))
          (vow-tests--outcome
           (vow-new (lambda (resolve reject)
                      (funcall reject 'no)
                      (funcall resolve 1))))
          (vow-tests--outcome
           (vow-new (lambda (resolve _reject)
                      (funcall resolve (vow-delay 0.01 'adopted))
                      (funcall resolve 'ignored)))))))

(defun vow-tests--async-handlers ()
  (let ((log nil)
        (vow (vow-resolved 1)))
    (vow-then vow (lambda (_) (push 'first log)))
    (vow-then vow (lambda (_) (push 'second log)))
    (push 'sync log)
    (vow-wait (vow-then vow (lambda (_) (push 'third log))))
    (nreverse log)))

(defun vow-tests--order-after-settle ()
  (let ((log nil))
    (pcase-let ((`(,vow ,resolve ,_) (vow-with-resolvers)))
      (vow-then vow (lambda (v) (push (list 'a v) log)))
      (vow-then vow (lambda (v) (push (list 'b v) log)))
      (funcall resolve 7)
      (push 'resolved log)
      (vow-wait vow)
      (vow-wait (vow-delay 0))
      (nreverse log))))

(defun vow-tests--chain ()
  (vow-tests--outcome
   (vow-then (vow-then (vow-resolved 1) (lambda (v) (+ v 1)))
             (lambda (v) (vow-delay 0.01 (* v 10))))))

(defun vow-tests--handler-error ()
  (vow-tests--quietly
    (vow-tests--outcome
     (vow-then (vow-resolved 1) (lambda (_) (error "Boom"))))))

(defun vow-tests--pass-through ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-then (vow-resolved 1) nil (lambda (_) 'no)))
          (vow-tests--outcome (vow-then (vow-rejected 'r) (lambda (_) 'no)))
          (vow-tests--outcome (vow-catch (vow-then (vow-rejected 'r) #'identity)
                                         (lambda (reason) (list 'caught reason)))))))

(defun vow-tests--nonfunction-handlers ()
  (vow-tests--quietly
    (mapcar (lambda (handler)
              (list (vow-tests--outcome (vow-then (vow-resolved 42) handler))
                    (vow-tests--outcome (vow-then (vow-rejected 'reason) nil handler))))
            '(t 42))))

(defun vow-tests--cycle ()
  (vow-tests--quietly
    (let (next)
      (setq next (vow-then (vow-resolved 1) (lambda (_) next)))
      (vow-tests--outcome next))))

(defun vow-tests--adoption-cycle ()
  (pcase-let ((`(,a ,resolve-a ,_) (vow-with-resolvers))
              (`(,b ,resolve-b ,_) (vow-with-resolvers))
              (`(,c ,resolve-c ,_) (vow-with-resolvers)))
    (funcall resolve-a b)
    (funcall resolve-b c)
    (let ((all (vow-all-settled (list a b c))))
      (funcall resolve-c a)
      (vow-wait all 0.1))))

(defun vow-tests--executor-error ()
  (vow-tests--quietly
    (vow-tests--outcome (vow-new (lambda (_resolve _reject) (car 1))))))

(defun vow-tests--resolved-identity ()
  (let ((vow (vow-delay 0)))
    (eq vow (vow-resolved vow))))

(defun vow-tests--direct-vow-rejected-signal ()
  (vow-tests--quietly
    (list (vow-tests--outcome
           (vow-try (lambda () (signal 'vow-rejected '(foo)))))
          (vow-tests--outcome
           (vow-then (vow-resolved 1)
                     (lambda (_) (signal 'vow-rejected '(foo)))))
          (vow-tests--outcome
           (vow-async (signal 'vow-rejected '(foo))))
          (condition-case err
              (vow-wait (vow-try (lambda () (signal 'vow-rejected '(foo)))) 1)
            (vow-rejected err)))))

(cort-deftest vow/aplus
  '((:equal (vow-tests--settle-once)
            '((fulfilled 1) (rejected no) (fulfilled adopted)))
    (:equal (vow-tests--async-handlers) '(sync first second third))
    (:equal (vow-tests--order-after-settle) '(resolved (a 7) (b 7)))
    (:equal (vow-tests--chain) '(fulfilled 20))
    (:equal (vow-tests--handler-error) '(rejected (error "Boom")))
    (:equal (vow-tests--pass-through)
            '((fulfilled 1) (rejected r) (fulfilled (caught r))))
    (:equal (vow-tests--nonfunction-handlers)
            '(((fulfilled 42) (rejected reason))
              ((fulfilled 42) (rejected reason))))
    (:equal (vow-tests--cycle) '(rejected (vow-cycle)))
    (:equal (vow-tests--adoption-cycle)
            '((:status rejected :reason (vow-cycle))
              (:status rejected :reason (vow-cycle))
              (:status rejected :reason (vow-cycle))))
    (:equal (vow-tests--executor-error)
            '(rejected (wrong-type-argument listp 1)))
    (:eq (vow-tests--resolved-identity) t)
    (:equal (vow-tests--direct-vow-rejected-signal)
            '((rejected (vow-rejected foo))
              (rejected (vow-rejected foo))
              (rejected (vow-rejected foo))
              (vow-rejected foo)))))


;;; Finally and combinators

(defun vow-tests--finally ()
  (vow-tests--quietly
    (let ((log nil))
      (list (vow-tests--outcome
             (vow-finally (vow-resolved 1) (lambda () (push 'ran log) 'ignored)))
            (vow-tests--outcome
             (vow-finally (vow-rejected 'r) (lambda () (vow-delay 0.01))))
            (vow-tests--outcome
             (vow-finally (vow-resolved 1) (lambda () (error "In finally"))))
            (vow-tests--outcome
             (vow-finally (vow-resolved 'ok)
                          (lambda () (vow-rejected 'cleanup-rejected))))
            (vow-tests--outcome
             (vow-finally (vow-rejected 'orig)
                          (lambda () (vow-rejected 'double-rejected))))
            (vow-tests--outcome
             (vow-finally (vow-rejected 'orig)
                          (lambda () (error "Double boom"))))
            log))))

(defun vow-tests--combinator-vectors-and-nils ()
  (vow-tests--quietly
    (let ((empty-race (vow-race [])))
      (vow-wait (vow-delay 0.01) 1)
      (list (vow-tests--outcome (vow-all (vector 1 nil (vow-resolved 3))))
            (vow-tests--outcome (vow-all []))
            (vow-tests--outcome (vow-all (vector 1 (vow-rejected nil))))
            (vow-tests--outcome
             (vow-all-settled (vector (vow-resolved nil) (vow-rejected nil))))
            (vow-tests--outcome (vow-all-settled []))
            (vow-tests--outcome (vow-race (vector nil 2)))
            (vow-tests--outcome (vow-race (vector (vow-rejected nil) 2)))
            (vow-state empty-race)
            (vow-tests--outcome (vow-any (vector (vow-rejected nil) nil)))
            (vow-tests--outcome
             (vow-any (vector (vow-rejected nil) (vow-rejected 'b))))
            (vow-tests--outcome (vow-any []))))))

(defun vow-tests--all ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-all (list (vow-delay 0.02 1) 2 (vow-resolved 3))))
          (vow-tests--outcome (vow-all nil))
          (vow-tests--outcome (vow-all (list (vow-delay 0.05 1) (vow-rejected 'r)))))))

(defun vow-tests--all-settled ()
  (vow-tests--quietly
    (vow-tests--outcome (vow-all-settled (list 1 (vow-rejected 'r))))))

(defun vow-tests--race ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-race (list (vow-delay 0.05 'slow) (vow-delay 0.01 'fast))))
          (vow-tests--outcome (vow-race (list (vow-delay 0.05 'slow) (vow-rejected 'r))))
          (vow-wait (vow-race [1 2]) 1))))

(defun vow-tests--any ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-any (list (vow-rejected 'r) (vow-delay 0.01 'ok))))
          (vow-tests--outcome (vow-any (list (vow-rejected 'a) (vow-rejected 'b))))
          (vow-tests--outcome (vow-any nil)))))

(defun vow-tests--combinators-reject-malformed ()
  (vow-tests--quietly
    (mapcar (lambda (combinator)
              (condition-case err
                  (vow-tests--outcome (funcall combinator 5))
                (error (list 'signaled err))))
            '(vow-all vow-all-settled vow-race vow-any
                      vow-all-keyed vow-all-settled-keyed))))

(cort-deftest vow/combinators
  '((:equal (vow-tests--combinators-reject-malformed)
            (make-list 6 '(rejected (wrong-type-argument sequencep 5))))
    (:equal (vow-tests--finally)
            '((fulfilled 1) (rejected r) (rejected (error "In finally"))
              (rejected cleanup-rejected) (rejected double-rejected)
              (rejected (error "Double boom")) (ran)))
    (:equal (vow-tests--all)
            '((fulfilled (1 2 3)) (fulfilled nil) (rejected r)))
    (:equal (vow-tests--all-settled)
            '(fulfilled ((:status fulfilled :value 1)
                         (:status rejected :reason r))))
    (:equal (vow-tests--race) '((fulfilled fast) (rejected r) 1))
    (:equal (vow-tests--any)
            '((fulfilled ok) (rejected (vow-aggregate (a b)))
              (rejected (vow-aggregate nil))))
    (:equal (vow-tests--combinator-vectors-and-nils)
            '((fulfilled (1 nil 3))
              (fulfilled nil)
              (rejected nil)
              (fulfilled ((:status fulfilled :value nil)
                          (:status rejected :reason nil)))
              (fulfilled nil)
              (fulfilled nil)
              (rejected nil)
              pending
              (fulfilled nil)
              (rejected (vow-aggregate (nil b)))
              (rejected (vow-aggregate nil))))))


;;; Waiting, the job queue and unhandled rejections

(defun vow-tests--wait-signals ()
  (vow-tests--quietly
    (list (condition-case err (vow-wait (vow-rejected '(arith-error))) (error err))
          (condition-case err (vow-wait (vow-rejected 'plain)) (error err))
          (condition-case err (vow-wait (vow-delay 10) 0.05) (error err)))))

(defun vow-tests--wait-process ()
  (vow-wait
   (vow-new
    (lambda (resolve _reject)
      (let ((output ""))
        (make-process
         :name "vow-tests"
         :command '("echo" "hello")
         :filter (lambda (_proc string) (setq output (concat output string)))
         :sentinel (lambda (_proc _event) (funcall resolve output))))))
   5))

(defun vow-tests--drain-limit ()
  (let ((vow-drain-limit 10)
        (count 0))
    (dotimes (_ 25)
      (vow--enqueue (lambda () (setq count (1+ count)))))
    (vow--drain)
    (let ((first count))
      (vow-wait (vow-delay 0.05))
      (list first count))))

(defun vow-tests--drain-reschedules ()
  (let ((vow-drain-limit 0))
    (list (condition-case nil
              (vow-wait (vow-then nil (lambda (_) 'ran)) 0.05)
            (vow-timeout 'stalled))
          (let ((nested (vow-then nil (lambda (_) (vow-then nil (lambda (_) 'nested))))))
            (vow-wait nested 1))
          (null vow--timer))))

(defun vow-tests--drain-reentry ()
  (let (log)
    (vow-wait
     (vow-then nil
               (lambda (_)
                 (prog1 (vow-then nil (lambda (_) (push 'nested log)))
                   (sleep-for 0.01)
                   (push 'outer log))))
     1)
    (nreverse log)))

(defun vow-tests--unhandled-after-wait ()
  (let* (reported
         (vow-unhandled-rejection-function
          (lambda (vow) (push (vow-value vow) reported))))
    (pcase-let ((`(,timed-out ,_ ,reject-timeout) (vow-with-resolvers))
                (`(,interrupted ,_ ,reject-interrupted) (vow-with-resolvers))
                (`(,handled ,_ ,reject-handled) (vow-with-resolvers)))
      (condition-case nil (vow-wait timed-out 0) (vow-timeout nil))
      (cl-letf (((symbol-function 'accept-process-output)
                 (lambda (&rest _) (signal 'quit nil))))
        (condition-case nil (vow-wait interrupted 1) (quit nil)))
      (funcall reject-timeout 'timeout)
      (funcall reject-interrupted 'quit)
      (vow--enqueue (lambda () (funcall reject-handled 'handled)))
      (condition-case nil (vow-wait handled 1) (vow-rejected nil))
      (vow--drain)
      (nreverse reported))))

(defun vow-tests--wait-handler-keyboard-quit ()
  (let* ((next (vow-then nil (lambda (_) (setq quit-flag t) (accept-process-output nil 0.001) 'done)))
         (result (condition-case err (vow-wait next 1) (quit err))))
    (list result (vow-state next) (vow-value next))))

(defun vow-tests--unhandled ()
  (let* ((reported nil)
         (vow-unhandled-rejection-function
          (lambda (vow) (push (vow-value vow) reported))))
    (vow-rejected 'lost)
    (vow-catch (vow-rejected 'handled) #'ignore)
    (vow-wait (vow-delay 0.01))
    reported))

(defun vow-tests--wait-input (interruptible)
  (let* ((steps nil)
         (next (vow-then (vow-resolved nil)
                         (lambda (_)
                           (push 'started steps)
                           (setq quit-flag throw-on-input)
                           (push 'finished steps)
                           'done)))
         (result (condition-case nil
                     (if interruptible
                         (vow-wait-while-no-input next 1)
                       (while-no-input (vow-wait next 1)))
                   (vow-interrupted 'vow-interrupted))))
    (list result (nreverse steps) (vow-state next) (vow-value next))))

(defun vow-tests--wait-timer-latency ()
  (let ((times (cl-loop repeat 11
                        collect
                        (let ((start (float-time))
                              (vow (vow-resolved nil)))
                          (dotimes (_ 4)
                            (setq vow (vow-then vow (lambda (_) (vow-delay 0)))))
                          (vow-wait vow 1)
                          (- (float-time) start)))))
    (< (nth 5 (sort times #'<)) 0.01)))

(defun vow-tests--wait-while-no-input ()
  (list (vow-wait-while-no-input (vow-resolved t))
        (vow-wait-while-no-input (vow-resolved nil))
        (condition-case err
            (vow-wait-while-no-input (car (vow-with-resolvers)) 0.01)
          (vow-timeout err))))

(defun vow-tests--wait-input-quit ()
  (vow-tests--quietly
    (let ((next (vow-then (vow-resolved nil) (lambda (_) (signal 'quit nil))))
          (inhibit-quit t)
          (quit-flag nil))
      (list (condition-case err
                (vow-wait-while-no-input next 1)
              (quit err))
            (vow-state next) (vow-value next)))))

(defun vow-tests--drain-isolates-job-error ()
  (let ((after-ran nil)
        (warned nil)
        (vow-unhandled-rejection-function
         (lambda (_) (error "Unhandled hook boom"))))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (type message &rest _)
                 (push (list type message) warned))))
      (vow-rejected 'unobserved)
      (vow--enqueue (lambda () (setq after-ran t)))
      (list (vow-wait (vow-delay 0.01 'ok) 1)
            after-ran
            (length warned)
            (caar warned)))))

(defun vow-tests--schedule-after-timer-cancel ()
  (let ((log nil))
    (vow--enqueue (lambda () (push 1 log)))
    (when vow--timer
      (cancel-timer vow--timer))
    (vow--enqueue (lambda () (push 2 log)))
    (accept-process-output nil 0.02)
    (unwind-protect
        (nreverse log)
      (when vow--jobs-head
        (vow--drain)))))

(defun vow-tests--wait-zero-timeout-drains ()
  (vow-wait (vow-then (vow-resolved 1) #'1+) 0))

(cort-deftest vow/wait
  '((:equal (vow-tests--wait-signals)
            '((arith-error) (vow-rejected plain) (vow-timeout 0.05)))
    (:equal (vow-tests--wait-process) "hello\n")
    (:equal (vow-tests--drain-limit) '(10 25))
    (:equal (vow-tests--drain-reschedules) '(ran nested t))
    (:equal (vow-tests--drain-reentry) '(outer nested))
    (:equal (vow-tests--unhandled-after-wait) '(timeout quit))
    (:equal (vow-tests--wait-handler-keyboard-quit) '((quit) rejected (quit)))
    (:equal (vow-tests--unhandled) '(lost))
    (:equal (vow-tests--wait-input nil) '(t (started finished) fulfilled done))
    (:eq (vow-tests--wait-timer-latency) t)
    (:equal (vow-tests--wait-while-no-input) '(t nil (vow-timeout 0.01)))
    (:equal (vow-tests--wait-input t)
            '(vow-interrupted (started finished) fulfilled done))
    (:equal (vow-tests--wait-input-quit) '((quit) rejected (quit)))
    (:equal (vow-tests--drain-isolates-job-error) '(ok t 1 vow))
    (:equal (vow-tests--schedule-after-timer-cancel) '(1 2))
    (:equal (vow-tests--wait-zero-timeout-drains) 2)))


;;; Async and await

(vow-defun vow-tests--add (a b)
  "Add A and B after awaiting them."
  (let ((x (vow-await (vow-delay 0.01 a)))
        (y (vow-await b)))
    (+ x y)))

(vow-defun vow-tests--catch ()
  (condition-case err
      (vow-await (vow-rejected '(arith-error)))
    (arith-error (list 'caught err))))

(vow-defun vow-tests--unwind (log)
  (unwind-protect
      (progn
        (vow-await (vow-delay 0.01))
        (push 'body (car log))
        (vow-await (vow-rejected '(error "Inside"))))
    (push 'cleanup (car log))))

(vow-defun vow-tests--loop (items)
  (let ((sum 0))
    (dolist (item items)
      (setq sum (+ sum (vow-await (vow-delay 0 item)))))
    (while (< sum 100)
      (setq sum (* 2 (vow-await sum))))
    sum))

(vow-defun vow-tests--dynamic ()
  (let ((vow-tests--dynamic 'local))
    (let ((before vow-tests--dynamic))
      (vow-await (vow-delay 0.01))
      (list before vow-tests--dynamic))))

(vow-defun vow-tests--command ()
  "An async command."
  (interactive)
  (vow-await 'done))

(defun vow-tests--unwind-result ()
  (vow-tests--quietly
    (let ((log (list nil)))
      (list (vow-tests--outcome (vow-tests--unwind log)) (car log)))))

(defun vow-tests--dynamic-result ()
  (let ((vow (vow-tests--dynamic)))
    (list vow-tests--dynamic (vow-wait vow) vow-tests--dynamic)))

(defun vow-tests--runs-until-first-await ()
  (let ((log nil))
    (let ((vow (vow-async
                 (push 'start log)
                 (vow-await nil)
                 (push 'resumed log))))
      (push 'returned log)
      (vow-wait vow)
      (nreverse log))))

(defun vow-tests--lambda ()
  (let ((fn (vow-lambda (x) (* 3 (vow-await (vow-delay 0 x))))))
    (vow-wait (funcall fn 5))))

(defun vow-tests--body-error ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-async (vow-await nil) (car 1)))
          (vow-tests--outcome (vow-async (vow-await (vow-rejected 'plain)))))))

(defun vow-tests--wrapped-rejection-reason ()
  (let* ((reason (list 'vow-rejected 'nested))
         (inner (vow-async (vow-await (vow-rejected reason))))
         (outer (vow-async (vow-await inner))))
    (eq (vow-wait (vow-catch outer #'identity) 5) reason)))

(defun vow-tests--iterator-end-rejection ()
  (let ((reason '(iter-end-of-sequence sentinel)))
    (vow-wait
     (vow-all-settled
      (list (vow-async (vow-await (vow-rejected reason)))
            (vow-async (signal (car reason) (cdr reason)))
            (vow-async (vow-await nil) reason)
            (vow-async
              (condition-case err
                  (vow-await (vow-rejected reason))
                (iter-end-of-sequence err)))))
     5)))

(defun vow-tests--misplaced-await ()
  (mapcar (lambda (form)
            (condition-case err
                (progn (macroexpand-all form) 'expanded)
              (error (cadr err))))
          '((vow-async (mapcar (lambda (x) (vow-await x)) '(1)))
            (vow-async (unwind-protect nil (vow-await 1)))
            (vow-async (unwind-protect nil (mapcar (lambda (x) (vow-await x)) '(1))))
            (vow-async (save-restriction (vow-await 1)))
            (vow-await 1)
            (vow-using ((x 1)) x)
            (vow-async (vow-await 1) (lambda () 'no-await))
            (vow-async (save-restriction (+ 1 2)) (vow-await 1)))))

(defun vow-tests--condition-case-nil ()
  (list (vow-wait
         (vow-async
           (condition-case nil
               (vow-await (vow-rejected '(arith-error)))
             (arith-error
              (save-excursion
                (vow-await (vow-resolved 42))))))
         1)
        (vow-wait
         (vow-async
           (condition-case nil
               (vow-await (vow-rejected '(arith-error)))
             (arith-error
              (vow-await (vow-resolved 'ignored))
              nil)))
         1)
        (vow-wait
         (vow-async
           (condition-case nil
               (vow-await (vow-rejected '(arith-error)))
             (arith-error nil)))
         1)))

(defun vow-tests--condition-case-success ()
  (list (vow-wait
         (vow-async
           (condition-case err
               (vow-await (vow-resolved 10))
             (error err)
             (:success (1+ err))))
         1)
        (vow-wait
         (vow-async
           (condition-case err
               (vow-await (vow-resolved 10))
             (error err)
             (:success (+ err (vow-await (vow-delay 0 5))))))
         1)
        (vow-wait
         (vow-async
           (condition-case err
               (vow-await (vow-rejected '(arith-error)))
             (arith-error (list 'caught (car err)))
             (:success 'unexpected)))
         1)
        (vow-wait
         (vow-async
           (condition-case nil
               (vow-await (vow-resolved 10))
             (error 'err)
             (:success (vow-await (vow-resolved 'ok)))))
         1)))

(defun vow-tests--walker-special-names ()
  (let (save-current-buffer)
    (list (vow-wait
           (vow-async
             (let ((save-excursion (vow-await 1)))
               save-excursion))
           1)
          (vow-wait
           (vow-async
             (save-excursion
               (let ((quote (vow-await 1)))
                 quote)))
           1)
          (vow-wait
           (vow-async
             (let* ((unwind-protect (vow-await 2))
                    (iter-yield (+ unwind-protect 3)))
               (setq save-current-buffer (vow-await iter-yield))
               save-current-buffer))
           1)
          (vow-wait
           (vow-async
             (cl-locally
               (declare (speed 1))
               (+ 10 (vow-await 5))))
           1)
          (vow-wait
           (vow-async
             (cond
              ((save-excursion (vow-await nil)) 'no)
              ((save-excursion (vow-await t)) 'yes)))
           1))))

(defun vow-tests--compiled ()
  (let ((fn (byte-compile
             '(lambda (x)
                (vow-async
                  (condition-case nil
                      (vow-await (vow-rejected '(arith-error)))
                    (arith-error (+ x (vow-await (vow-delay 0 1))))))))))
    (list (compiled-function-p fn) (vow-wait (funcall fn 41)))))

(defun vow-tests--nested-async ()
  (vow-wait
   (vow-async
     (let ((inner (vow-async (* 2 (vow-await (vow-delay 0 3))))))
       (+ 1 (vow-await inner))))))

(defun vow-tests--many-sync-awaits ()
  (let ((vow-drain-limit 500)
        (max-lisp-eval-depth 400))
    (vow-wait
     (vow-async
       (let ((i 0))
         (while (< i 6000)
           (setq i (1+ (vow-await i))))
         i))
     10)))

(cort-deftest vow/async
  '((:equal (vow-wait (vow-tests--add 1 2)) 3)
    (:equal (vow-wait (vow-tests--catch)) '(caught (arith-error)))
    (:equal (vow-tests--unwind-result)
            '((rejected (error "Inside")) (cleanup body)))
    (:equal (vow-wait (vow-tests--loop '(1 2 3))) 192)
    (:equal (vow-tests--dynamic-result) '(global (local local) global))
    (:equal (vow-tests--runs-until-first-await) '(start returned resumed))
    (:equal (vow-tests--lambda) 15)
    (:equal (vow-tests--body-error)
            '((rejected (wrong-type-argument listp 1))
              (rejected plain)))
    (:eq (vow-tests--wrapped-rejection-reason) t)
    (:equal (vow-tests--iterator-end-rejection)
            '((:status rejected :reason (iter-end-of-sequence sentinel))
              (:status rejected :reason (iter-end-of-sequence sentinel))
              (:status fulfilled :value (iter-end-of-sequence sentinel))
              (:status fulfilled :value (iter-end-of-sequence sentinel))))
    (:equal (vow-tests--misplaced-await)
            (list (format-message
                   "`vow-await' cannot be used inside a nested lambda; use `dolist' or `while'")
                  (format-message
                   "`vow-await' cannot be used in a cleanup form of `unwind-protect'; use `vow-using'")
                  (format-message
                   "`vow-await' cannot be used inside a nested lambda; use `dolist' or `while'")
                  (format-message
                   "`vow-await' cannot be used inside `save-restriction'; narrow before or after awaiting")
                  (format-message
                   "`vow-await' can only be used inside `vow-async', `vow-lambda' or `vow-defun'")
                  (format-message
                   "`vow-using' can only be used inside `vow-async', `vow-lambda' or `vow-defun'")
                  'expanded
                  'expanded))
    (:equal (vow-tests--condition-case-nil) '(42 nil nil))
    (:equal (vow-tests--condition-case-success) '(11 15 (caught arith-error) ok))
    (:equal (vow-tests--walker-special-names) '(1 1 5 15 yes))
    (:equal (vow-tests--compiled) '(t 42))
    (:equal (vow-tests--nested-async) 7)
    (:equal (vow-tests--many-sync-awaits) 6000)
    (:equal (documentation 'vow-tests--add) "Add A and B after awaiting them.")
    (:eq (commandp 'vow-tests--command) t)))


;;; Buffers, quits and byte-compiled files

(defun vow-tests--buffers ()
  (let ((a (get-buffer-create " vow-tests-a"))
        (b (get-buffer-create " vow-tests-b"))
        (log nil))
    (unwind-protect
        (with-current-buffer b
          (let ((vow (with-current-buffer a
                       (vow-async
                         (push (buffer-name) log)
                         (vow-await (vow-delay 0.01))
                         (push (buffer-name) log)
                         (with-temp-buffer
                           (insert "temp")
                           (vow-await nil)
                           (push (buffer-string) log))
                         (save-excursion
                           (set-buffer b)
                           (vow-await nil)
                           (push (buffer-name) log))
                         (buffer-name)))))
            (push (list 'caller (buffer-name)) log)
            (let ((result (vow-wait vow 5)))
              (push (list 'caller (buffer-name)) log)
              (push result log))
            (nreverse log)))
      (kill-buffer a)
      (kill-buffer b))))

(defun vow-tests--killed-buffer ()
  (vow-tests--quietly
    (let* ((buffer (get-buffer-create " vow-tests-killed"))
           (vow (with-current-buffer buffer
                  (vow-async (vow-await (vow-delay 0.01)) 'resumed))))
      (kill-buffer buffer)
      (car (cadr (vow-tests--outcome vow))))))

(defun vow-tests--recover-killed-buffer (switch)
  (let ((origin (generate-new-buffer " vow-tests-origin"))
        (recovery (generate-new-buffer " vow-tests-recovery")))
    (unwind-protect
        (with-temp-buffer
          (insert "unrelated")
          (let* (temporary
                 (vow (with-current-buffer origin
                        (vow-async
                          (condition-case nil
                              (vow-await nil)
                            (vow-buffer-killed
                             (setq temporary (current-buffer))
                             (insert "handled")))
                          (when switch (set-buffer recovery))
                          (condition-case nil
                              (progn (vow-await nil) (eq (current-buffer) recovery))
                            (vow-buffer-killed 'still-killed))))))
            (kill-buffer origin)
            (let ((result (vow-wait vow 1)))
              (list result (buffer-string) (buffer-live-p temporary)))))
      (kill-buffer origin)
      (kill-buffer recovery))))

(defun vow-tests--quit ()
  (vow-tests--quietly
    (let* ((next (vow-then (vow-resolved 1) (lambda (_) (signal 'quit nil))))
           (async (vow-async (vow-await nil) (signal 'quit nil)))
           (caught nil))
      (vow-catch next #'ignore)
      (vow-catch async #'ignore)
      (while (and (or (eq (vow-state next) 'pending)
                      (eq (vow-state async) 'pending))
                  (< (length caught) 5))
        (condition-case nil
            (vow-wait (vow-delay 0.01))
          (quit (push 'quit caught))))
      (list (vow-state next) (vow-value next)
            (vow-state async) (vow-value async)
            (length caught)))))

(defconst vow-tests--file-source
  ";;; -*- lexical-binding: t; -*-
(require 'vow)
(defvar vow-tests-file--disposed nil)
(defmacro vow-tests-file--await-twice (form)
  `(+ (vow-await ,form) (vow-await ,form)))
(vow-defun vow-tests-file--run (x)
  (setq vow-tests-file--disposed nil)
  (let ((helper (vow-lambda (n)
                  (condition-case val
                      (vow-await (vow-delay 0 n))
                    (error 0)
                    (:success (+ val (vow-await (vow-resolved 1))))))))
    (vow-using ((buf (generate-new-buffer \" vow-tests-compiled\"))
                (_tag 'custom (lambda (v) (push v vow-tests-file--disposed))))
      (let (after-point orig-buf)
        (save-current-buffer
          (set-buffer buf)
          (insert \"abc\")
          (goto-char 2)
          (save-excursion
            (goto-char (point-max))
            (vow-await (vow-delay 0))
            (insert \"Z\"))
          (setq after-point (point)))
        (setq orig-buf (current-buffer))
        (let ((recovered
               (condition-case nil
                   (vow-await (vow-rejected '(arith-error)))
                 (arith-error
                  (save-excursion
                    (vow-await (funcall helper x)))))))
          (list (+ (vow-tests-file--await-twice (vow-delay 0 x)) recovered)
                after-point
                (not (eq orig-buf buf))
                (with-current-buffer buf (buffer-string))))))))
"
  "Source of the file byte-compiled in the tests.")

(defun vow-tests--compiled-file ()
  (let* ((dir (make-temp-file "vow-tests" t))
         (file (expand-file-name "vow-tests-file.el" dir))
         (byte-compile-log-buffer " vow-tests-compile-log")
         (byte-compile-error-on-warn t))
    (unwind-protect
        (progn
          (with-temp-file file (insert vow-tests--file-source))
          (let ((compiled (byte-compile-file file)))
            (load (byte-compile-dest-file file) nil t)
            (list compiled
                  (compiled-function-p (symbol-function 'vow-tests-file--run))
                  (vow-wait (funcall 'vow-tests-file--run 10) 5)
                  (symbol-value 'vow-tests-file--disposed))))
      (when (get-buffer byte-compile-log-buffer)
        (kill-buffer byte-compile-log-buffer))
      (delete-directory dir t))))

(defun vow-tests--save-excursion-marker ()
  (with-temp-buffer
    (insert "abcdef")
    (goto-char 4)
    (let ((orig-point-marker (symbol-function 'point-marker))
          captured)
      (pcase-let ((`(,gate ,open ,_) (vow-with-resolvers)))
        (let ((vow (cl-letf (((symbol-function 'point-marker)
                              (lambda (&rest args)
                                (let ((m (apply orig-point-marker args)))
                                  (setq captured m)
                                  m))))
                     (vow-async
                       (save-excursion
                         (goto-char (point-max))
                         (vow-await gate)
                         (insert "!"))
                       (list (point)
                             (buffer-substring (point) (+ (point) 3))
                             (buffer-string))))))
          (save-excursion
            (goto-char (point-min))
            (insert "PREFIX-"))
          (funcall open t)
          (append (vow-wait vow 5)
                  (list (and (markerp captured)
                             (null (marker-buffer captured))))))))))

(cort-deftest vow/environment
  '((:equal (vow-tests--buffers)
            '(" vow-tests-a" (caller " vow-tests-b") " vow-tests-a" "temp"
              " vow-tests-b" (caller " vow-tests-b") " vow-tests-a"))
    (:eq (vow-tests--killed-buffer) 'vow-buffer-killed)
    (:equal (vow-tests--quit) '(rejected (quit) rejected (quit) 2))
    (:equal (vow-tests--compiled-file) '(t t (31 2 t "abcZ") (custom)))
    (:equal (vow-tests--recover-killed-buffer nil) '(still-killed "unrelated" nil))
    (:equal (vow-tests--recover-killed-buffer t) '(t "unrelated" nil))
    (:equal (vow-tests--save-excursion-marker)
            '(11 "def" "PREFIX-abcdef!" t))))


;;; Recent ECMAScript additions

(defun vow-tests--try ()
  (vow-tests--quietly
    (let ((log nil))
      (let ((vow (vow-try (lambda (a b) (push 'called log) (+ a b)) 1 2)))
        (push 'returned log)
        (list (vow-tests--outcome vow)
              (vow-tests--outcome (vow-try (lambda () (vow-delay 0 'adopted))))
              (vow-tests--outcome (vow-try (lambda () (error "Boom"))))
              (nreverse log))))))

(defun vow-tests--keyed ()
  (vow-tests--quietly
    (list (vow-tests--outcome
           (vow-all-keyed `((shape . ,(vow-delay 0.02 'circle))
                            (color . red)
                            (mass . ,(vow-resolved 3)))))
          (vow-tests--outcome (vow-all-keyed `((a . 1) (b . ,(vow-rejected 'r)))))
          (vow-tests--outcome (vow-all-keyed nil))
          (vow-tests--outcome
           (vow-all-settled-keyed `((a . 1) (b . ,(vow-rejected 'r))))))))

(iter-defun vow-tests--numbers (log)
  (dotimes (i 3)
    (push i (car log))
    (iter-yield (vow-delay 0 i))))

(defun vow-tests--from-async ()
  (vow-tests--quietly
    (let* ((log (list nil))
           (lazy (vow-from-async (vow-tests--numbers log)))
           (read-before-wait (copy-sequence (car log))))
      (list (vow-tests--outcome (vow-from-async (list (vow-delay 0.02 1) 2 (vow-resolved 3))))
            (vow-tests--outcome (vow-from-async [1 2] (lambda (x) (vow-delay 0 (* 10 x)))))
            (vow-tests--outcome (vow-from-async (list 1 (vow-rejected 'r) 3)))
            read-before-wait
            (vow-tests--outcome lazy)
            (car log)))))

(defun vow-tests--from-async-sequential ()
  (let ((log nil))
    (vow-wait
     (vow-from-async '(2 1)
                     (lambda (x)
                       (push (list 'start x) log)
                       (vow-then (vow-delay (* 0.01 x))
                                 (lambda (_) (push (list 'end x) log) x)))))
    (nreverse log)))

(cl-defstruct (vow-tests--resource (:constructor vow-tests--resource-new (name log)))
  name log)

(cl-defmethod vow-dispose ((resource vow-tests--resource))
  (let ((log (vow-tests--resource-log resource))
        (name (vow-tests--resource-name resource)))
    (vow-then (vow-delay 0.01)
              (lambda (_)
                (push name (car log))
                (when (eq name 'bad)
                  (error "Dispose %s" name))))))

(vow-defun vow-tests--using (log fail)
  (vow-using ((a (vow-tests--resource-new 'a log))
              (none nil)
              (b (vow-tests--resource-new (if (eq fail 'dispose) 'bad 'b) log))
              (c 'c-value (lambda (v) (push v (car log)))))
    (push 'body (car log))
    (vow-await (vow-delay 0.01))
    (when (eq fail 'body)
      (error "Body"))
    (list a none c)))

(defun vow-tests--using-results ()
  (vow-tests--quietly
    (mapcar (lambda (fail)
              (let* ((log (list nil))
                     (outcome (vow-tests--outcome (vow-tests--using log fail))))
                (list (car outcome)
                      (if (eq (car outcome) 'fulfilled)
                          (length (cadr outcome))
                        (cadr outcome))
                      (reverse (car log)))))
            '(nil body dispose))))

(defun vow-tests--using-nil-resource ()
  (let (calls)
    (list (vow-wait (vow-async
                      (vow-using ((empty (progn (push 'init calls) nil)
                                         (progn (push 'disposer calls) #'ignore))
                                  (value 'present
                                         (lambda (resource) (push resource calls))))
                        (list empty value)))
                    5)
          (nreverse calls))))

(defun vow-tests--using-buffer ()
  (let (buffer)
    (list
     (vow-wait
      (vow-async
        (vow-using ((b (generate-new-buffer " vow-tests-using")))
          (setq buffer b)
          (vow-await nil)
          (buffer-live-p b))))
     (buffer-live-p buffer))))

(defun vow-tests--stack ()
  (vow-tests--quietly
    (let* ((log (list nil))
           (stack (vow-stack-new)))
      (vow-stack-use stack (vow-tests--resource-new 'used log))
      (vow-stack-adopt stack 'adopted (lambda (v) (push v (car log))))
      (vow-stack-defer stack (lambda () (push 'deferred (car log))))
      (let* ((moved (vow-stack-move stack))
             (moved-outcome (vow-tests--outcome (vow-stack-dispose moved))))
        (list moved-outcome
              (reverse (car log))
              (vow-stack-disposed stack)
              (condition-case err (vow-stack-defer stack #'ignore) (error (car err)))
              (vow-tests--outcome (vow-stack-dispose moved))
              (let ((failing (vow-stack-new)))
                (vow-stack-defer failing (lambda () (error "First")))
                (vow-stack-defer failing (lambda () (vow-rejected '(error "Second"))))
                (vow-tests--outcome (vow-stack-dispose failing))))))))

(defun vow-tests--stack-quit ()
  (let ((stack (vow-stack-new))
        disposed)
    (vow-stack-defer stack
                     (lambda ()
                       (vow-async
                         (vow-await (vow-delay 0))
                         (setq disposed t))))
    (vow-stack-defer stack (lambda () (signal 'quit nil)))
    (list (condition-case err
              (vow-wait (vow-stack-dispose stack) 1)
            (quit err))
          disposed)))

(defun vow-tests--stack-nil-rejection ()
  (let ((stack (vow-stack-new)))
    (vow-stack-defer stack (lambda () (vow-rejected nil)))
    (vow-tests--outcome (vow-stack-dispose stack))))

(defun vow-tests--using-nil-rejection ()
  (let ((reject (lambda (_) (vow-rejected nil))))
    (list (vow-tests--outcome
           (vow-async (vow-using ((_resource t reject)) 'body)))
          (vow-tests--outcome
           (vow-async (vow-using () (vow-await (vow-rejected nil)))))
          (vow-tests--outcome
           (vow-async
             (vow-using ((_resource t (lambda (_) (error "Dispose"))))
               (vow-await (vow-rejected nil)))))
          (vow-tests--outcome
           (vow-async
             (vow-using ((_resource t reject))
               (error "Body")))))))

(defun vow-tests--using-throw ()
  (pcase-let ((`(,disposed ,finish ,_) (vow-with-resolvers))
              (log nil))
    (let ((result (vow-wait
                   (vow-async
                     (catch 'done
                       (vow-using ((a 'a (lambda (value) (push value log) (funcall finish)))
                                   (_b 'b (lambda (value)
                                            (vow-then (vow-delay 0)
                                                      (lambda (_) (push value log))))))
                         (vow-await nil)
                         (throw 'done a))))
                   1)))
      (vow-wait disposed 1)
      (vow-wait (vow-delay 0) 1)
      (list result (nreverse log)))))

(defun vow-tests--from-async-lambda-list ()
  (vow-wait (vow-from-async '(lambda 1 2)) 1))

(defun vow-tests--stack-constructor-and-validation ()
  (let ((dead-proc (make-process :name "vow-tests-dead" :command '("true"))))
    (while (process-live-p dead-proc)
      (accept-process-output dead-proc 0.05))
    (list (help-function-arglist 'vow-stack-new)
          (condition-case err
              (eval '(vow-stack-new :disposed t) t)
            (wrong-number-of-arguments (car err)))
          (condition-case err
              (vow-stack-use (vow-stack-new) 42)
            (wrong-type-argument (car err)))
          (condition-case err
              (vow-stack-adopt (vow-stack-new) 'x nil)
            (wrong-type-argument (car err)))
          (progn (vow-dispose dead-proc) 'ok))))

(defun vow-tests--stack-use-nil-disposed ()
  (let ((stack (vow-stack-new)))
    (vow-stack-dispose stack)
    (condition-case err
        (vow-stack-use stack nil)
      (vow-disposed (eq (cadr err) stack)))))

(defun vow-tests--using-validation ()
  (vow-tests--quietly
    (let (buf1 buf2)
      (list (condition-case nil
                (progn
                  (macroexpand-all '(vow-async (vow-using ((x 1 #'ignore 'extra)) x)))
                  'expanded)
              (error 'macro-error))
            (condition-case nil
                (progn
                  (macroexpand-all '(vow-async (vow-using ((x)) x)))
                  'expanded)
              (error 'macro-error))
            (car (cadr (vow-tests--outcome
                        (vow-async
                          (vow-using ((b (setq buf1 (generate-new-buffer " vow-tests-leak1"))
                                         nil))
                            b)))))
            (buffer-live-p buf1)
            (cadr (vow-tests--outcome
                   (vow-async
                     (vow-using ((b (setq buf2 (generate-new-buffer " vow-tests-leak2"))
                                    (error "Bad disposer")))
                       b))))
            (buffer-live-p buf2)))))

(iter-defun vow-tests--closable-numbers (log fail-item)
  (unwind-protect
      (progn
        (push 'step-1 (car log))
        (iter-yield (vow-resolved 1))
        (push 'step-2 (car log))
        (iter-yield (if fail-item (vow-rejected 'iter-item-failed) (vow-resolved 2)))
        (push 'unreachable (car log)))
    (push 'iter-closed (car log))))

(defun vow-tests--from-async-iter-close ()
  (vow-tests--quietly
    (let ((log1 (list nil))
          (log2 (list nil)))
      (list (vow-tests--outcome
             (vow-from-async (vow-tests--closable-numbers log1 t)))
            (nreverse (car log1))
            (vow-tests--outcome
             (vow-from-async (vow-tests--closable-numbers log2 nil)
                             (lambda (x)
                               (if (= x 2)
                                   (vow-rejected 'mapper-failed)
                                 x))))
            (nreverse (car log2))))))

(defun vow-tests--using-partial-init-failure ()
  (vow-tests--quietly
    (let ((log (list nil)))
      (list (vow-tests--outcome
             (vow-async
               (vow-using ((_r1 (vow-tests--resource-new 'first log))
                           (_r2 (vow-tests--resource-new 'second log))
                           (_r3 (error "Third init failed"))
                           (_r4 (progn (push 'fourth (car log)) nil)))
                 (push 'body (car log)))))
            (nreverse (car log))))))

(defun vow-tests--keyed-empty-and-nil ()
  (vow-tests--quietly
    (list (vow-tests--outcome (vow-all-keyed `((a . nil) (b . ,(vow-resolved nil)))))
          (vow-tests--outcome (vow-all-settled-keyed nil))
          (vow-tests--outcome
           (vow-all-settled-keyed `((a . nil) (b . ,(vow-rejected nil))))))))

(cort-deftest vow/recent
  '((:eq (vow-tests--stack-use-nil-disposed) t)
    (:equal (vow-tests--try)
            '((fulfilled 3) (fulfilled adopted) (rejected (error "Boom"))
              (called returned)))
    (:equal (vow-tests--keyed)
            '((fulfilled ((shape . circle) (color . red) (mass . 3)))
              (rejected r)
              (fulfilled nil)
              (fulfilled ((a :status fulfilled :value 1)
                          (b :status rejected :reason r)))))
    (:equal (vow-tests--from-async)
            '((fulfilled (1 2 3)) (fulfilled (10 20)) (rejected r)
              (0) (fulfilled (0 1 2)) (2 1 0)))
    (:equal (vow-tests--from-async-sequential)
            '((start 2) (end 2) (start 1) (end 1)))
    (:equal (vow-tests--using-results)
            '((fulfilled 3 (body c-value b a))
              (rejected (error "Body") (body c-value b a))
              (rejected (error "Dispose bad") (body c-value bad a))))
    (:equal (vow-tests--using-nil-resource) '((nil present) (init present)))
    (:equal (vow-tests--using-buffer) '(t nil))
    (:equal (vow-tests--stack)
            '((fulfilled nil) (deferred adopted used) t vow-disposed (fulfilled nil)
              (rejected (vow-suppressed (error "First") (error "Second")))))
    (:equal (vow-tests--stack-quit) '((quit) t))
    (:equal (vow-tests--stack-nil-rejection) '(rejected nil))
    (:equal (vow-tests--using-nil-rejection)
            '((rejected nil) (rejected nil)
              (rejected (vow-suppressed (error "Dispose") nil))
              (rejected (vow-suppressed nil (error "Body")))))
    (:equal (vow-tests--using-throw) '(a (b a)))
    (:equal (vow-tests--from-async-lambda-list) '(lambda 1 2))
    (:equal (vow-tests--stack-constructor-and-validation)
            '(nil wrong-number-of-arguments wrong-type-argument wrong-type-argument ok))
    (:equal (vow-tests--using-validation)
            '(macro-error macro-error wrong-type-argument nil (error "Bad disposer") nil))
    (:equal (vow-tests--from-async-iter-close)
            '((rejected iter-item-failed) (step-1 step-2 iter-closed)
              (rejected mapper-failed) (step-1 step-2 iter-closed)))
    (:equal (vow-tests--using-partial-init-failure)
            '((rejected (error "Third init failed")) (second first)))
    (:equal (vow-tests--keyed-empty-and-nil)
            '((fulfilled ((a . nil) (b . nil)))
              (fulfilled nil)
              (fulfilled ((a :status fulfilled :value nil)
                          (b :status rejected :reason nil)))))))


;;; Cancellation

(defun vow-tests--token ()
  (let* ((token (vow-token-create))
         (removed (lambda () (error "Removed callback ran")))
         (reason '(vow-cancelled stopped))
         (initial (list (vow-token-p token) (vow-token-cancelled token)
                        (vow-token-reason token)))
         calls)
    (vow-token-add token (lambda () (push 'first calls)))
    (vow-token-add token removed)
    (vow-token-add token (lambda () (push (vow-token-reason token) calls)))
    (vow-token-remove token removed)
    (vow-token-cancel token reason)
    (vow-token-cancel token 'ignored)
    (vow-token-add token (lambda () (push 'late calls)))
    (vow-token-cancel nil)
    (vow-token-remove nil removed)
    (list initial (vow-token-cancelled token) (vow-token-reason token)
          (nreverse calls) (eq (vow-token-add nil removed) removed))))

(defun vow-tests--token-callback-error ()
  (let ((token (vow-token-create))
        called)
    (vow-token-add token (lambda () (setq called t)))
    (vow-token-add token (lambda () (error "Callback failed")))
    (list (condition-case err (vow-token-cancel token) (error err))
          called (vow-token-reason token) (vow-token--callbacks token))))

(defun vow-tests--token-any ()
  (let* ((a (vow-token-create))
         (b (vow-token-create))
         (reason (list 'stopped))
         (combined (vow-token-any (vector a nil b b)))
         (delay (vow-delay 30 'late combined))
         (registrations (length (vow-token--callbacks b))))
    (vow-token-cancel b reason)
    (list registrations (vow-tests--outcome delay)
          (eq (vow-token-reason combined) reason)
          (vow-token-cancelled a)
          (vow-token--callbacks a) (vow-token--callbacks b))))

(defun vow-tests--token-any-pre-cancelled ()
  (let ((a (vow-token-create))
        (b (vow-token-create))
        (live (vow-token-create)))
    (vow-token-cancel b 'b)
    (vow-token-cancel a 'a)
    (list (vow-token-reason (vow-token-any (list live a b)))
          (vow-token--callbacks live)
          (vow-token-cancelled (vow-token-any nil)))))

(defun vow-tests--token-any-manual ()
  (let* ((input (vow-token-create))
         (combined (vow-token-any (list input)))
         (delay (vow-delay 30 'late combined)))
    (vow-dispose combined)
    (prog1 (list (vow-tests--outcome delay)
                 (vow-token-cancelled input) (vow-token--callbacks input))
      (vow-token-cancel input 'ignored))))

(defun vow-tests--token-timeout ()
  (let* ((token (vow-token-timeout 0))
         (initial (vow-token-cancelled token))
         (operation (vow-delay 30 'late token))
         (custom (vow-token-timeout 0 'expired)))
    (list initial
          (vow-tests--outcome operation)
          (vow-token--callbacks token)
          (vow-tests--outcome (vow-delay 30 'late custom)))))

(defun vow-tests--token-timeout-manual ()
  (let ((run-at-time (symbol-function 'run-at-time))
        scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time repeat function &rest args)
                 (let ((timer (apply run-at-time time repeat function args)))
                   (when (equal time 30)
                     (setq scheduled timer))
                   timer))))
      (let ((token (vow-token-timeout 30)))
        (vow-token-cancel token 'early)
        (list (and scheduled (not (memq scheduled timer-list)))
              (vow-token-reason token))))))

(defun vow-tests--token-remove-during-cancel ()
  (let ((token (vow-token-create))
        log cb2)
    (setq cb2 (lambda () (push 'cb2 log)))
    (vow-token-add token cb2)
    (vow-token-add token (lambda ()
                           (push 'cb1 log)
                           (vow-token-remove token cb2)))
    (vow-token-cancel token)
    (list (nreverse log) (vow-token--callbacks token))))

(defun vow-tests--token-timeout-callback-error ()
  (let ((log nil)
        (warned nil))
    (cl-letf (((symbol-function 'display-warning)
               (lambda (type message &rest _)
                 (push (list type message) warned))))
      (let ((token (vow-token-timeout 0)))
        (vow-token-add token (lambda () (push 'older log)))
        (vow-token-add token (lambda ()
                               (push 'newer log)
                               (error "Timeout callback boom")))
        (vow-wait (vow-delay 0.02) 1)
        (list (nreverse log) (length warned) (caar warned))))))

(defun vow-tests--token-using ()
  (let ((token (vow-token-create)))
    (list (vow-wait (vow-async
                     (vow-using ((resource token))
                       (vow-await (vow-delay 0))
                       (vow-token-cancelled resource)))
                    5)
          (vow-token-cancelled token) (vow-token-reason token))))

(defun vow-tests--delay-cancel ()
  (let ((token (vow-token-create))
        (run-at-time (symbol-function 'run-at-time))
        scheduled)
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time repeat function &rest args)
                 (let ((timer (apply run-at-time time repeat function args)))
                   (when (equal time 30)
                     (push timer scheduled))
                   timer))))
      (let ((delay (vow-delay 30 'late token)))
        (vow-token-cancel token)
        (list (vow-tests--outcome delay)
              (and (car scheduled) (not (memq (car scheduled) timer-list)))
              (vow-tests--outcome (vow-delay 30 'late token))
              (length scheduled))))))

(defun vow-tests--delay-complete ()
  (let* ((token (vow-token-create))
         (delay (vow-delay 0 'value token)))
    (vow-wait delay 5)
    (prog1 (list (vow-tests--outcome delay) (vow-token--callbacks token))
      (vow-token-cancel token))))

(defun vow-tests--token-any-many-dispose ()
  (let ((source (vow-token-create)))
    (dotimes (_ 1000)
      (let ((combined (vow-token-any (list source (vow-token-create)))))
        (vow-dispose combined)))
    (list (vow-token-cancelled source)
          (vow-token--callbacks source))))

(defun vow-tests--await-cancelled-caught ()
  (let ((token (vow-token-create)))
    (let ((vow (vow-async
                 (condition-case err
                     (vow-await (vow-delay 30 'never token))
                   (vow-cancelled (list 'caught err))))))
      (vow-token-cancel token '(vow-cancelled aborted))
      (vow-wait vow 5))))

(defun vow-tests--token-add-non-function ()
  (let ((token (vow-token-create)))
    (list (condition-case err (vow-token-add token 5) (error err))
          (vow-token-cancel token))))

(cort-deftest vow/cancellation
  '((:equal (vow-tests--token-add-non-function)
            '((wrong-type-argument functionp 5) nil))
    (:equal (vow-tests--token)
            '((t nil nil) t (vow-cancelled stopped) ((vow-cancelled stopped) first late) t))
    (:equal (vow-tests--token-callback-error)
            '((error "Callback failed") t (vow-cancelled) nil))
    (:equal (vow-tests--token-any) '(1 (rejected (stopped)) t nil nil nil))
    (:equal (vow-tests--token-any-pre-cancelled) '(a nil nil))
    (:equal (vow-tests--token-any-manual) '((rejected (vow-cancelled)) nil nil))
    (:equal (vow-tests--token-timeout) '(nil (rejected (vow-timeout 0)) nil (rejected expired)))
    (:equal (vow-tests--token-timeout-manual) '(t early))
    (:equal (vow-tests--token-using) '(nil t (vow-cancelled)))
    (:equal (vow-tests--delay-cancel) '((rejected (vow-cancelled)) t (rejected (vow-cancelled)) 1))
    (:equal (vow-tests--delay-complete) '((fulfilled value) nil))
    (:equal (vow-tests--token-remove-during-cancel) '((cb1) nil))
    (:equal (vow-tests--token-timeout-callback-error) '((newer older) 1 vow))
    (:equal (vow-tests--token-any-many-dispose) '(nil nil))
    (:equal (vow-tests--await-cancelled-caught) '(caught (vow-cancelled aborted)))))


;;; Processes

(defun vow-tests--process-output ()
  (vow-wait (vow-process "sh" "-c" "printf 'out'; printf 'err' >&2") 10))

(defun vow-tests--process-failure ()
  (vow-tests--quietly
    (vow-tests--outcome (vow-process "sh" "-c" "printf 'out'; printf 'bad' >&2; exit 2"))))

(defun vow-tests--process-missing ()
  (let ((before (length (buffer-list))))
    (vow-tests--quietly
      (list (car (cadr (vow-tests--outcome (vow-process "vow-no-such-program"))))
            (= before (length (buffer-list)))))))

(vow-defun vow-tests--process-await ()
  (let ((a (vow-await (vow-process "echo" "a")))
        (b (vow-await (vow-process "echo" "b"))))
    (concat a b)))

(defun vow-tests--process-buffers ()
  (let ((before (length (buffer-list))))
    (vow-wait (vow-all-settled (list (vow-process "true") (vow-process "false")))
              10)
    (= before (length (buffer-list)))))

(defun vow-tests--process-grandchild-stderr ()
  (let ((before-buffers (length (buffer-list)))
        (before-timers (length timer-list)))
    (let ((output (vow-wait (vow-process "sh" "-c" "sleep 5 & echo hi") 2)))
      (list output
            (= before-buffers (length (buffer-list)))
            (= before-timers (length timer-list))))))

(cort-deftest vow/process
  '((:equal (vow-tests--process-output) "out")
    (:equal (vow-tests--process-failure)
            '(rejected (vow-process-failed ("sh" "-c" "printf 'out'; printf 'bad' >&2; exit 2")
                                           exit 2 "bad")))
    (:equal (vow-tests--process-missing) '(file-missing t))
    (:equal (vow-wait (vow-tests--process-await) 10) "a\nb\n")
    (:equal (vow-tests--process-buffers) t)
    (:equal (vow-tests--process-grandchild-stderr) '("hi\n" t t))))

(defun vow-tests--process-run-input ()
  (let ((coding-system-for-write 'iso-latin-1-unix)
        (coding-system-for-read 'utf-8-unix))
    (list (vow-tests--outcome (vow-process-run '("cat") :input "雪\n"))
          (vow-tests--outcome (vow-process-run '("cat") :input "")))))

(defun vow-tests--process-run-no-eof ()
  (cl-letf (((symbol-function 'process-send-eof)
             (lambda (&rest _) (error "Unexpected EOF"))))
    (vow-tests--outcome
     (vow-process-run '("sh" "-c" "IFS= read -r line; IFS= read -r end; test -z \"$end\" && printf '%s' \"$line\"")
                      :input "雪\n\n" :eof nil :stderr nil
                      :coding 'no-conversion :decode 'utf-8-unix))))

(defun vow-tests--process-run-early-exit ()
  (vow-tests--outcome
   (vow-process-run '("sh" "-c" "printf fail >&2; exit 7")
                    :input (make-string 1000000 ?x))))

(defun vow-tests--process-run-coding ()
  (list (vow-tests--outcome
         (vow-process-run '("cat") :input "café\n" :coding 'iso-latin-1-unix))
        (vow-tests--outcome
         (vow-process-run '("sh" "-c" "printf '\\351' >&2; exit 3")
                          :coding 'no-conversion :decode 'iso-latin-1-unix))))

(defun vow-tests--process-run-binary ()
  (let* ((bytes (unibyte-string 0 128 233 255))
         (output (vow-wait (vow-process-run '("cat") :input bytes
                                            :coding 'no-conversion)
                           5))
         (stderr (condition-case err
                     (vow-wait (vow-process-run '("sh" "-c" "cat >&2; exit 2")
                                                :input bytes :coding '(binary . binary))
                               5)
                   (vow-process-failed (nth 4 err)))))
    (list (equal output bytes) (multibyte-string-p output)
          (equal stderr bytes) (multibyte-string-p stderr))))

(defun vow-tests--process-run-merged ()
  (list (vow-tests--outcome
         (vow-process-run '("sh" "-c" "printf out; printf err >&2") :stderr nil))
        (vow-tests--outcome
         (vow-process-run '("sh" "-c" "printf out; printf err >&2; exit 3") :stderr nil))))

(defun vow-tests--process-run-custom ()
  (let ((token (vow-token-create))
        used-file-handler)
    (list (vow-tests--outcome
           (vow-process-run
            '("sh" "-c" "printf out; printf err >&2; exit 3") :token token :file-handler t
            :make-process (lambda (&rest args)
                            (setq used-file-handler (plist-get args :file-handler))
                            (let ((process (apply #'make-process args)))
                              (while (accept-process-output process 0.1))
                              process))))
          used-file-handler (vow-token--callbacks token))))

(defun vow-tests--process-run-cancel (&optional during-start)
  (let ((token (vow-token-create))
        process stdout errors stderr)
    (unwind-protect
        (let ((vow (vow-process-run
                    '("sleep" "30") :token token
                    :make-process (lambda (&rest args)
                                    (setq stdout (plist-get args :buffer)
                                          errors (plist-get args :stderr)
                                          stderr (process-buffer errors)
                                          process (apply #'make-process args))
                                    (when during-start
                                      (vow-token-cancel token 'stopped))
                                    process))))
          (vow-token-cancel token)
          (list (vow-tests--outcome vow)
                (and process (not (process-live-p process)))
                (and errors (not (process-live-p errors)))
                (buffer-live-p stdout) (buffer-live-p stderr)))
      (when (process-live-p process)
        (delete-process process)))))

(defun vow-tests--process-run-pre-cancel ()
  (let ((token (vow-token-create))
        (before (buffer-list)))
    (vow-token-cancel token '(vow-cancelled stopped))
    (list (vow-tests--outcome
           (vow-process-run '("sleep" "30") :token token
                            :make-process (lambda (&rest _) (error "Unexpected startup"))))
          (equal before (buffer-list)))))

(defun vow-tests--process-run-startup-error ()
  (let (process stderr stdout error-buffer)
    (unwind-protect
        (list (vow-tests--outcome
               (vow-process-run '("sleep" "30")
                                :make-process
                                (lambda (&rest args)
                                  (setq process (apply #'make-process args)
                                        stdout (process-buffer process)
                                        stderr (plist-get args :stderr)
                                        error-buffer (process-buffer stderr))
                                  (error "Startup failed"))))
              (and process (not (process-live-p process)))
              (and stderr (not (process-live-p stderr)))
              (buffer-live-p stdout) (buffer-live-p error-buffer))
      (when (process-live-p process)
        (delete-process process)))))

(defun vow-tests--process-run-coding-isolation ()
  (let ((utf8-bytes (encode-coding-string "雪\n" 'utf-8-unix)))
    (list (let ((coding-system-for-read 'no-conversion))
            (vow-wait (vow-process-run '("cat") :input "雪\n") 5))
          (let ((coding-system-for-write 'iso-latin-1-unix))
            (vow-wait (vow-process-run '("cat") :input "雪\n"
                                       :coding '(utf-8-unix . nil))
                      5))
          (let ((raw (vow-wait (vow-process-run '("cat") :input "雪\n"
                                                :coding '(no-conversion . nil))
                               5)))
            (list (equal raw utf8-bytes) (multibyte-string-p raw))))))

(defun vow-tests--process-run-invalid-command ()
  (vow-tests--quietly
    (let ((before (length (buffer-list))))
      (list (vow-tests--outcome (vow-process-run nil))
            (vow-tests--outcome (vow-process-run '(123)))
            (= before (length (buffer-list)))))))

(defun vow-tests--process-run-signal-and-large-io ()
  (vow-tests--quietly
    (let* ((before (length (buffer-list)))
           (payload (concat (make-string 100000 ?a) "雪\n"))
           (echoed (vow-wait (vow-process-run '("cat") :input payload) 10))
           (killed (vow-tests--outcome (vow-process "sh" "-c" "kill -9 $$"))))
      (list (equal echoed payload)
            (pcase killed
              (`(rejected (vow-process-failed ,_ ,status ,code ,_))
               (list status code)))
            (= before (length (buffer-list)))))))

(defun vow-tests--process-run-file-handler ()
  (vow-tests--quietly
    (let* ((dir (file-name-as-directory (make-temp-file "vow-fh" t)))
           (before (length (buffer-list)))
           (called 0)
           (handler (lambda (operation &rest args)
                      (let ((file-name-handler-alist nil))
                        (if (eq operation 'make-process)
                            (progn
                              (setq called (1+ called))
                              (apply #'make-process args))
                          (let ((inhibit-file-name-handlers
                                 (cons handler
                                       (and (eq inhibit-file-name-operation operation)
                                            inhibit-file-name-handlers)))
                                (inhibit-file-name-operation operation))
                            (apply operation args)))))))
      (unwind-protect
          (let ((default-directory dir)
                (file-name-handler-alist
                 (cons (cons (concat "\\`" (regexp-quote dir)) handler)
                       file-name-handler-alist)))
            (list (vow-wait
                   (vow-process-run '("sh" "-c" "printf out; printf err >&2")
                                    :file-handler t)
                   5)
                  (vow-tests--outcome
                   (vow-process-run '("sh" "-c" "printf out; printf fh-err >&2; exit 4")
                                    :file-handler t))
                  called
                  (= before (length (buffer-list)))))
        (delete-directory dir t)))))

(defun vow-tests--process-run-send-quit ()
  (vow-tests--quietly
    (let (process stderr stdout error-buffer caught)
      (unwind-protect
          (progn
            (cl-letf (((symbol-function 'process-send-string)
                       (lambda (&rest _) (signal 'quit nil))))
              (condition-case err
                  (vow-process-run
                   '("sleep" "30") :input "abc"
                   :make-process
                   (lambda (&rest args)
                     (setq process (apply #'make-process args)
                           stdout (process-buffer process)
                           stderr (plist-get args :stderr)
                           error-buffer (process-buffer stderr))
                     process))
                (quit (setq caught (car err)))))
            (vow--drain)
            (list caught
                  (and process (not (process-live-p process)))
                  (and stderr (not (process-live-p stderr)))
                  (buffer-live-p stdout)
                  (buffer-live-p error-buffer)))
        (when (process-live-p process)
          (delete-process process))))))

(cort-deftest vow/process-run
  '((:equal (vow-tests--process-run-input) '((fulfilled "雪\n") (fulfilled "")))
    (:equal (vow-tests--process-run-no-eof) '(fulfilled "雪"))
    (:equal (vow-tests--process-run-early-exit)
            '(rejected (vow-process-failed ("sh" "-c" "printf fail >&2; exit 7") exit 7 "fail")))
    (:equal (vow-tests--process-run-coding)
            '((fulfilled "café\n")
              (rejected (vow-process-failed ("sh" "-c" "printf '\\351' >&2; exit 3") exit 3 "é"))))
    (:equal (vow-tests--process-run-binary) '(t nil t nil))
    (:equal (vow-tests--process-run-merged)
            '((fulfilled "outerr")
              (rejected (vow-process-failed ("sh" "-c" "printf out; printf err >&2; exit 3")
                                            exit 3 "outerr"))))
    (:equal (vow-tests--process-run-custom)
            '((rejected (vow-process-failed ("sh" "-c" "printf out; printf err >&2; exit 3")
                                            exit 3 "err")) t nil))
    (:equal (vow-tests--process-run-cancel) '((rejected (vow-cancelled)) t t nil nil))
    (:equal (vow-tests--process-run-cancel t) '((rejected stopped) t t nil nil))
    (:equal (vow-tests--process-run-pre-cancel) '((rejected (vow-cancelled stopped)) t))
    (:equal (vow-tests--process-run-startup-error)
            '((rejected (error "Startup failed")) t t nil nil))
    (:equal (vow-tests--process-run-coding-isolation)
            '("雪\n" "雪\n" (t nil)))
    (:equal (vow-tests--process-run-invalid-command)
            '((rejected (wrong-type-argument (cons string list) nil))
              (rejected (wrong-type-argument (cons string list) (123)))
              t))
    (:equal (vow-tests--process-run-signal-and-large-io)
            '(t (signal 9) t))
    (:equal (vow-tests--process-run-file-handler)
            '("out"
              (rejected (vow-process-failed
                         ("sh" "-c" "printf out; printf fh-err >&2; exit 4")
                         exit 4 "fh-err"))
              2 t))
    (:equal (vow-tests--process-run-send-quit)
            '(quit t t nil nil))))


;;; Child Emacs

(defun vow-tests--child-value ()
  (let ((pid (emacs-pid)))
    (vow-wait (vow-then (vow-async-start (lambda () (list (emacs-pid) (+ 1 2))))
                        (lambda (result)
                          (list (/= (car result) pid) (cadr result))))
              30)))

(defun vow-tests--child-error ()
  (vow-tests--quietly
    (vow-tests--outcome (vow-async-start (lambda () (car 1))))))

(defun vow-tests--child-exit ()
  (vow-tests--quietly
    (vow-tests--outcome (vow-async-start (lambda () (kill-emacs 3))))))

(defun vow-tests--child-messages ()
  (let (messages)
    (list (vow-wait (vow-async-start
                     (lambda ()
                       (async-send :step 1)
                       (async-send :step 2)
                       'done)
                     (lambda (message)
                       (push (plist-get message :step) messages)))
                    30)
          (nreverse messages))))

(defun vow-tests--child-message-shaped-result ()
  (let (messages)
    (let* ((vow (vow-async-start
                 (lambda ()
                   (async-send :step 1)
                   '(:async-message t :value 42))
                 (lambda (message) (push (plist-get message :step) messages))))
           (result (condition-case nil (vow-wait vow 5) (vow-timeout 'timeout))))
      (list result messages))))

(defun vow-tests--child-no-result ()
  (let* ((before (buffer-list))
         (vow (vow-async-start (lambda () (kill-emacs 0))))
         (result (vow-tests--outcome vow)))
    (vow-wait (vow-delay 0.01) 5)
    (list result
          (seq-filter (lambda (buffer)
                        (string-prefix-p "*emacs" (buffer-name buffer)))
                      (seq-difference (buffer-list) before #'eq)))))

(defun vow-tests--child-message-error ()
  (vow-tests--quietly
    (let ((before-procs (process-list))
          (before-buffers (buffer-list))
          messages)
      (unwind-protect
          (let ((result
                 (vow-tests--outcome
                  (vow-async-start
                   (lambda ()
                     (async-send :step 1)
                     (send-string-to-terminal "\n")
                     (sleep-for 30)
                     (async-send :step 2)
                     'done)
                   (lambda (message)
                     (push (plist-get message :step) messages)
                     (error "Callback failed"))))))
            (vow-wait (vow-delay 0.05) 5)
            (list result
                  messages
                  (seq-filter #'process-live-p
                              (seq-difference (process-list) before-procs #'eq))
                  (seq-filter (lambda (buffer)
                                (string-prefix-p "*emacs" (buffer-name buffer)))
                              (seq-difference (buffer-list) before-buffers #'eq))))
        (dolist (proc (seq-difference (process-list) before-procs #'eq))
          (when (process-live-p proc)
            (delete-process proc)))))))

(vow-defun vow-tests--child-await ()
  (let ((a (vow-await (vow-async-start (lambda () 20))))
        (b (vow-await (vow-async-start (lambda () 22)))))
    (+ a b)))

(cort-deftest vow/child
  '((:equal (vow-tests--child-value) '(t 3))
    (:equal (vow-tests--child-error) '(rejected (wrong-type-argument listp 1)))
    (:equal (vow-tests--child-exit) '(rejected (vow-child-failed exit 3)))
    (:equal (vow-tests--child-message-shaped-result) '((:async-message t :value 42) (1)))
    (:equal (vow-tests--child-no-result) '((rejected (vow-child-failed exit 0)) nil))
    (:equal (vow-tests--child-message-error)
            '((rejected (error "Callback failed")) (1) nil nil))
    (:equal (vow-tests--child-messages) '(done (1 2)))
    (:equal (vow-wait (vow-tests--child-await) 30) 42)))


;;; Edebug

(defconst vow-tests--edebug-source
  "(vow-defun vow-tests--edebugged (a)
  (let ((x (vow-await (vow-delay 0.01 a))))
    (condition-case nil
        (vow-await (vow-rejected '(arith-error)))
      (arith-error (setq x (1+ x))))
    (* x 10)))
(defun vow-tests--edebugged-block ()
  (vow-async (+ 1 (vow-await (vow-delay 0.01 2)))))
(defun vow-tests--edebugged-lambda-using (base)
  (let ((fn (vow-lambda (delta)
              (vow-using ((buf (generate-new-buffer \" vow-tests-edebug\")))
                (with-current-buffer buf
                  (insert (number-to-string
                           (vow-await (vow-delay 0.01 (+ base delta)))))
                  (buffer-string))))))
    (funcall fn 3)))
"
  "Source of the functions instrumented in the Edebug tests.")

(defun vow-tests--edebug ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (setq-local lexical-binding t)
    (insert vow-tests--edebug-source)
    (let ((edebug-all-defs t)
          (edebug-initial-mode 'Go-nonstop)
          (inhibit-message t)
          (orig-enter (symbol-function 'vow--edebug-enter))
          names)
      (cl-letf (((symbol-function 'vow--edebug-enter)
                 (lambda (name args)
                   (push name names)
                   (funcall orig-enter name args))))
        (goto-char (point-min))
        (dotimes (_ 3)
          (forward-sexp 1)
          (eval-defun nil))
        (let* ((result (vow-wait (vow-tests--edebugged 4) 5))
               (block (vow-wait (vow-tests--edebugged-block) 5))
               (lambda-using (vow-wait (vow-tests--edebugged-lambda-using 7) 5))
               (ordered-names (nreverse names))
               (tail-counts
                (mapcar (lambda (sym)
                          (let ((counts (get sym 'edebug-freq-count)))
                            (and (> (length counts) 0)
                                 (aref counts (1- (length counts))))))
                        ordered-names)))
          (list result block lambda-using
                (and (get 'vow-tests--edebugged 'edebug) t)
                ;; Each instrumented async form ran through its final expression once.
                tail-counts
                (null (get-buffer " vow-tests-edebug"))))))))

(defun vow-tests--edebug-mode-carryover ()
  (let ((edebug-execution-mode 'step)
        (edebug-next-execution-mode 'initial)
        (seen nil)
        (enter (vow--edebug-enter 'vow-tests--fake (lambda () '(1)))))
    (cl-letf (((symbol-function 'edebug-enter)
               (lambda (name args body)
                 (push (list name args edebug-next-execution-mode) seen)
                 (funcall body))))
      (funcall enter (lambda () (setq edebug-execution-mode 'continue) 'step-1))
      (setq edebug-next-execution-mode 'overwritten)
      (funcall enter (lambda () (setq edebug-execution-mode 'Go-nonstop) 'step-2))
      (setq edebug-next-execution-mode 'overwritten)
      (funcall enter (lambda () 'step-3))
      (nreverse seen))))

(cort-deftest vow/edebug
  '((:equal (vow-tests--edebug) '(50 3 "10" t (1 1 1) t))
    (:equal (vow-tests--edebug-mode-carryover)
            '((vow-tests--fake (1) initial)
              (vow-tests--fake (1) continue)
              (vow-tests--fake (1) Go-nonstop)))))


;;; Documentation parity

(defun vow-tests--doc-path (file)
  (expand-file-name
   file
   (file-name-directory (or (locate-library "vow.el") default-directory))))

(defun vow-tests--doc-paths ()
  (mapcar #'vow-tests--doc-path '("README.org" "docs/guide.org")))

(defun vow-tests--doc-contains-p (regexp)
  (catch 'found
    (dolist (path (vow-tests--doc-paths))
      (with-temp-buffer
        (emacs-lisp-mode)
        (insert-file-contents path)
        (goto-char (point-min))
        (when (re-search-forward regexp nil t)
          (throw 'found t))))
    nil))

(defun vow-tests--public-symbol-defined-p (sym)
  (and sym
       (or (fboundp sym)
           (boundp sym)
           (and (get sym 'error-conditions) t)
           (and (fboundp 'cl-find-class) (cl-find-class sym) t))))

(defun vow-tests--docs-cover-public-symbols ()
  (let (missing)
    (mapatoms
     (lambda (sym)
       (let ((name (symbol-name sym)))
         (when (and (string-prefix-p "vow-" name)
                    (not (string-prefix-p "vow-tests-" name))
                    (not (string-search "--" name))
                    (vow-tests--public-symbol-defined-p sym)
                    (not (vow-tests--doc-contains-p
                          (concat "\\(?:\\`\\|[^[:alnum:]-]\\)" (regexp-quote name) "\\(?:\\'\\|[^[:alnum:]-]\\)"))))
           (push name missing)))))
    (sort missing #'string<)))

(defun vow-tests--docs-table-symbols-defined ()
  (let (unknown)
    (dolist (path (vow-tests--doc-paths))
      (with-temp-buffer
        (emacs-lisp-mode)
        (insert-file-contents path)
        (goto-char (point-min))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (when (and (string-match-p "\\`[ \t]*|" line)
                       (not (string-match-p "\\`[ \t]*|-" line)))
              (let ((start 0))
                (while (string-match "\\(?:\\`\\|[^[:alnum:]-]\\)\\(vow-[[:alnum:]-]+\\)" line start)
                  (let* ((name (match-string 1 line))
                         (sym (intern-soft name)))
                    (setq start (match-end 0))
                    (unless (vow-tests--public-symbol-defined-p sym)
                      (push name unknown)))))))
          (forward-line 1))))
    (sort (seq-uniq unknown) #'string<)))

(defun vow-tests--readme-nav-anchors ()
  (with-temp-buffer
    (insert-file-contents (vow-tests--doc-path "README.org"))
    (let (headings broken)
      (goto-char (point-min))
      (while (re-search-forward "^\\*+ +\\(.+\\)$" nil t)
        (let* ((title (downcase (string-trim (match-string 1))))
               (slug (replace-regexp-in-string
                      "[^a-z0-9-]+" ""
                      (replace-regexp-in-string "[ \t]+" "-" title))))
          (push slug headings)))
      (goto-char (point-min))
      (while (re-search-forward "href=\"#\\([^\"]+\\)\"" nil t)
        (let ((anchor (match-string 1)))
          (unless (member anchor headings)
            (push anchor broken))))
      (nreverse broken))))

(cort-deftest vow/docs
  '((:equal (vow-tests--docs-cover-public-symbols) nil)
    (:equal (vow-tests--docs-table-symbols-defined) nil)
    (:equal (vow-tests--readme-nav-anchors) nil)))

;;; vow-tests.el ends here
