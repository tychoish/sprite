;;; test-sprite-compile.el --- ERT tests for sprite-compile.el -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Tests for `sprite-offload', `with-sprite-offload', `sprite-compile',
;; `with-sprite-compile', and `sprite-cache-*'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'sprite-compile)

(defun sprite-compile-test--echo (&rest args)
  "Return ARGS list for offload tests."
  args)

;;;; Offload tests

(ert-deftest sprite-compile/offload-dispatches-and-unwraps-ok ()
  "`sprite-offload' wraps call, passes :require/:load-path/:directory, and unwraps :ok."
  (let (dispatched-target dispatched-form got-val)
    (cl-letf (((symbol-function 'sprite-future-eval)
               (lambda (target form &key log)
                 (ignore log)
                 (setq dispatched-target target
                       dispatched-form form)
                 (let ((f (sprite-future--make :target target :state :pending)))
                   (sprite-future--settle f :resolved (list :ok 'done-result))
                   f))))
      (sprite-offload 'sprite-compile-test--echo '(1 2)
                      :sprite "work.0.w"
                      :require 'seq
                      :load-path '("/tmp/extra")
                      :directory "/tmp"
                      :on-done (lambda (v) (setq got-val v)))
      (should (equal dispatched-target "work.0.w"))
      (should (eq got-val 'done-result))
      ;; Evaluating the generated form locally produces (:ok (1 2)).
      (should (equal (eval dispatched-form t) '(:ok (1 2)))))))

(ert-deftest sprite-compile/offload-unwraps-remote-error ()
  "`sprite-offload' routes remote (:err MSG) and transport failures to :on-error."
  (let (got-err)
    (cl-letf (((symbol-function 'sprite-future-eval)
               (lambda (target _form &key log)
                 (ignore log)
                 (let ((f (sprite-future--make :target target :state :pending)))
                   (sprite-future--settle f :resolved (list :err "remote boom"))
                   f))))
      (sprite-offload 'ignore nil :sprite "work.0.w"
                      :on-error (lambda (e) (setq got-err e)))
      (should (equal got-err "remote boom")))
    (setq got-err nil)
    (cl-letf (((symbol-function 'sprite-future-eval)
               (lambda (target _form &key log)
                 (ignore log)
                 (let ((f (sprite-future--make :target target :state :pending)))
                   (sprite-future--settle f :rejected 'dead)
                   f))))
      (sprite-offload 'ignore nil :sprite "work.0.w"
                      :on-error (lambda (e) (setq got-err e)))
      (should (string-match-p "work\\.0\\.w failed" got-err)))))

(ert-deftest sprite-compile/offload-inline-fallback ()
  "`with-sprite-offload' runs locally when :fallback is `inline' and no sprite exists."
  (let (got-val)
    (cl-letf (((symbol-function 'sprite-get-or-create-next)
               (lambda (&rest _) (user-error "No sprites"))))
      (with-sprite-offload (:fallback 'inline :directory "/tmp"
                            :on-done (lambda (v) (setq got-val v)))
        (list default-directory (+ 20 22)))
      (should (equal got-val '("/tmp" 42))))))

;;;; Compile-mode tests

(ert-deftest sprite-compile/compile-streams-output-and-finishes ()
  "`with-sprite-compile' streams output into compile buffer and calls :on-done."
  (let ((buf-name "*sprite-compile-test*")
        (got-val nil)
        (captured-log-file nil))
    (unwind-protect
        (cl-letf (((symbol-function 'sprite-future-eval)
                   (lambda (target form &key log)
                     (ignore log)
                     (let ((f (sprite-future--make :target target :state :pending)))
                       ;; Simulate sprite evaluating the wrapped streaming form.
                       (let ((res (eval form t)))
                         (sprite-future--settle f :resolved res))
                       f))))
          (let* ((pair (with-sprite-compile (:sprite "work.0.c"
                                             :buffer buf-name
                                             :display nil
                                             :on-done (lambda (v) (setq got-val v)))
                         (princ "line one\n")
                         (message "msg %d" 2)
                         'final-value))
                 (buf (car pair)))
            (should (eq buf (get-buffer buf-name)))
            (should (eq got-val 'final-value))
            (with-current-buffer buf
              (should (derived-mode-p 'sprite-compile-mode))
              (setq captured-log-file (plist-get sprite-compile--state :log-file))
              (should-not captured-log-file)
              (should (equal mode-line-process ":exit [0]"))
              (should (string-match-p "line one" (buffer-string)))
              (should (string-match-p "msg 2" (buffer-string)))
              (should (string-match-p "Sprite compile finished" (buffer-string))))))
      (when (get-buffer buf-name)
        (kill-buffer buf-name)))))

(ert-deftest sprite-compile/compile-kill-and-recompile ()
  "`sprite-compile-kill' cancels a pending future; `sprite-compile-recompile' reruns."
  (let ((buf-name "*sprite-compile-kill-test*")
        (eval-count 0)
        (pending-future nil)
        (got-err nil))
    (unwind-protect
        (cl-letf (((symbol-function 'sprite-future-eval)
                   (lambda (target _form &key log)
                     (ignore log)
                     (cl-incf eval-count)
                     (setq pending-future
                           (sprite-future--make :target target :state :pending))
                     pending-future)))
          (let* ((pair (sprite-compile '(+ 1 2)
                                       :sprite "work.0.c"
                                       :buffer buf-name
                                       :display nil
                                       :on-error (lambda (e) (setq got-err e))))
                 (buf (car pair)))
            (should (= eval-count 1))
            (with-current-buffer buf
              (should (equal mode-line-process ":run"))
              (sprite-compile-kill)
              (should (sprite-future-rejected-p pending-future))
              (should (string-match-p "Sprite compile interrupted" (buffer-string)))
              (should (string-match-p ":user-cancel" got-err))
              (sprite-compile-recompile)
              (should (= eval-count 2))
              (should (sprite-future-pending-p pending-future)))))
      (when (get-buffer buf-name)
        (kill-buffer buf-name)))))

;;;; Cache tests

(ert-deftest sprite-compile/cache-hit-miss-and-swr ()
  "`sprite-cache-fetch' supports miss, fresh hit, stale-while-revalidate, and invalidate."
  (let ((sprite-compile--cache (make-hash-table :test #'equal))
        (compute-calls 0)
        (events nil))
    (cl-letf (((symbol-function 'sprite-compile-test--produce)
               (lambda (x)
                 (cl-incf compute-calls)
                 (list 'computed compute-calls x)))
              ((symbol-function 'sprite-future-eval)
               (lambda (target form &key log)
                 (ignore log)
                 (let ((f (sprite-future--make :target target :state :pending)))
                   (sprite-future--settle f :resolved (eval form t))
                   f))))
      ;; 1. Miss -> computes & stores
      (sprite-cache-fetch
       'k1 'sprite-compile-test--produce
       :sprite "work.0.w" :args '(a) :ttl 60
       :on-done (lambda (v) (push (cons :done v) events)))
      (should (= compute-calls 1))
      (should (equal (car events) '(:done computed 1 a)))

      ;; 2. Fresh hit -> returns cached without recomputing
      (setq events nil)
      (sprite-cache-fetch
       'k1 'sprite-compile-test--produce
       :sprite "work.0.w" :args '(a) :ttl 60
       :on-hit (lambda (v) (push (cons :hit v) events))
       :on-done (lambda (v) (push (cons :done v) events)))
      (should (= compute-calls 1))
      (should (equal events '((:hit computed 1 a))))

      ;; 3. Stale hit with max-stale -> immediate on-hit + background refresh on-done
      (setq events nil)
      (setf (plist-get (map-elt sprite-compile--cache 'k1) :timestamp)
            (time-subtract (current-time) 120))
      (sprite-cache-fetch
       'k1 'sprite-compile-test--produce
       :sprite "work.0.w" :args '(a) :ttl 60 :max-stale 300
       :on-hit (lambda (v) (push (cons :stale-hit v) events))
       :on-done (lambda (v) (push (cons :refreshed v) events)))
      (should (= compute-calls 2))
      (should (equal (nreverse events)
                     '((:stale-hit computed 1 a)
                       (:refreshed computed 2 a))))

      ;; 4. Invalidate removes entry
      (sprite-cache-invalidate 'k1 :sprite "work.0.w")
      (should-not (map-elt sprite-compile--cache 'k1)))))

(provide 'test-sprite-compile)
;;; test-sprite-compile.el ends here
