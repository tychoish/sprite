;;; test-sprite-worker.el --- ERT tests for sprite-worker.el -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;;
;; Self-contained ERT tests for `sprite-worker' exercising real isolated
;; `emacs -Q --batch' child processes.
;;

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'sprite-worker)

;;;; Test helpers

(defun sprite-worker-test/wait (job &optional timeout-secs)
  "Pump process events until JOB is settled or TIMEOUT-SECS elapses."
  (let ((deadline (+ (float-time) (or timeout-secs 15.0))))
    (while (and (not (sprite-worker-job-done-p job))
                (< (float-time) deadline))
      (accept-process-output nil 0.05)))
  (should (sprite-worker-job-done-p job)))

(defun sprite-worker-test/snapshot-resources (job)
  "Return a plist recording JOB's buffers, temp files, and processes."
  (list :stdout-buf (sprite-worker-job-stdout-buffer job)
        :stderr-buf (sprite-worker-job-stderr-buffer job)
        :temp-files (copy-sequence (sprite-worker-job-temp-files job))
        :process (sprite-worker-job-process job)
        :stderr-process (sprite-worker-job-stderr-process job)))

(defun sprite-worker-test/assert-cleaned (job snap)
  "Assert all resources recorded in SNAP and owned by JOB are released."
  (should-not (sprite-worker-job-live-p job))
  (should (null (sprite-worker-job-timer job)))
  (should (null (sprite-worker-job-process job)))
  (should (null (sprite-worker-job-stderr-process job)))
  (should (null (sprite-worker-job-stdout-buffer job)))
  (should (null (sprite-worker-job-stderr-buffer job)))
  (should (null (sprite-worker-job-temp-files job)))
  (when-let* ((buf (plist-get snap :stdout-buf)))
    (should-not (buffer-live-p buf)))
  (when-let* ((buf (plist-get snap :stderr-buf)))
    (should-not (buffer-live-p buf)))
  (when-let* ((proc (plist-get snap :process)))
    (should-not (process-live-p proc)))
  (when-let* ((proc (plist-get snap :stderr-process)))
    (should-not (process-live-p proc)))
  (seq-do (lambda (file)
            (should-not (file-exists-p file)))
          (plist-get snap :temp-files)))

(defun sprite-worker-test/run-sync (form &rest args)
  "Run FORM via `sprite-worker-run-async' with ARGS and wait for outcome.
Returns (OUTCOME JOB SNAP)."
  (let* ((calls nil)
         (job (apply #'sprite-worker-run-async
                     form
                     (lambda (res) (push res calls))
                     args))
         (snap (sprite-worker-test/snapshot-resources job)))
    (sprite-worker-test/wait job)
    (should (= 1 (length calls)))
    (sprite-worker-test/assert-cleaned job snap)
    (list (car calls) job snap)))

(defun sprite-worker-test/temp-files-matching (prefix)
  "Return temp files in `temporary-file-directory' starting with PREFIX."
  (directory-files temporary-file-directory t
                   (concat "\\`" (regexp-quote prefix))))

;;;; 1. Isolation: distinct PID and no sprite/sprite-worker loaded

(ert-deftest sprite-worker/isolated-pid-and-features ()
  (pcase-let ((`(,res ,job ,_snap)
               (sprite-worker-test/run-sync
                '(list :pid (emacs-pid)
                       :sprite (featurep 'sprite)
                       :sprite-worker (featurep 'sprite-worker))
                :name "sw-iso")))
    (should (eq 'completed (sprite-worker-job-state job)))
    (should (eq 'ok (plist-get res :status)))
    (should (= 0 (plist-get res :exit-code)))
    (let ((val (plist-get res :value)))
      (should-not (= (emacs-pid) (plist-get val :pid)))
      (should-not (plist-get val :sprite))
      (should-not (plist-get val :sprite-worker)))))

;;;; 2. Rich values: Unicode, nil, nested structures, circular lists, input

(ert-deftest sprite-worker/unicode-nil-nested-and-circular ()
  (let* ((circ (list 1 2))
         (_ (setcdr (cdr circ) circ))
         (payload (list :text "héllo 🌍 日本語\nline2"
                        :alist '((a . 1) (b . "two"))
                        :vec [10 "twenty" (x . y)]
                        :empty nil)))
    (pcase-let ((`(,res ,_job ,_snap)
                 (sprite-worker-test/run-sync
                  '(list :in input :circ (let ((c (list 'a 'b)))
                                           (setcdr (cdr c) c)
                                           c))
                  :name "sw-data"
                  :input payload)))
      (should (eq 'ok (plist-get res :status)))
      (let* ((val (plist-get res :value))
             (got-in (plist-get val :in))
             (got-circ (plist-get val :circ)))
        (should (equal (plist-get got-in :text) "héllo 🌍 日本語\nline2"))
        (should (equal (plist-get got-in :alist) '((a . 1) (b . "two"))))
        (should (equal (plist-get got-in :vec) [10 "twenty" (x . y)]))
        (should (plist-member got-in :empty))
        (should (null (plist-get got-in :empty)))
        (should (eq 'a (car got-circ)))
        (should (eq 'b (cadr got-circ)))
        (should (eq got-circ (cddr got-circ)))))
    ;; Return value nil is distinguishable from error.
    (pcase-let ((`(,res ,_job ,_snap)
                 (sprite-worker-test/run-sync
                  'input
                  :name "sw-nil"
                  :input nil)))
      (should (eq 'ok (plist-get res :status)))
      (should (plist-member res :value))
      (should (null (plist-get res :value)))
      (should (= 0 (plist-get res :exit-code))))
    ;; Circular input round-trips via input file.
    (pcase-let ((`(,res ,_job ,_snap)
                 (sprite-worker-test/run-sync
                  '(list (car input) (cadr input) (eq input (cddr input)))
                  :name "sw-circ-in"
                  :input circ)))
      (should (eq 'ok (plist-get res :status)))
      (should (equal '(1 2 t) (plist-get res :value))))))

;;;; 3. Environment options: load-path, replace-load-path, require, bindings, dir, local vars

(ert-deftest sprite-worker/environment-options ()
  (let ((tmpdir (file-name-as-directory (make-temp-file "sw-env-" t))))
    (unwind-protect
        (progn
          (with-temp-file (file-name-concat tmpdir "sw-test-mod.el")
            (insert ";;; sw-test-mod.el --- test -*- lexical-binding: t; -*-\n"
                    "(defvar sw-test-mod-val nil)\n"
                    "(defun sw-test-mod-get () sw-test-mod-val)\n"
                    "(provide 'sw-test-mod)\n"))
          (with-temp-file (file-name-concat tmpdir ".dir-locals.el")
            (insert "((nil . ((sw-dir-local-leak . t))))\n"))
          ;; :load-path + :require + :bindings + :directory + :inhibit-local-variables
          (pcase-let ((`(,res ,_job ,_snap)
                       (sprite-worker-test/run-sync
                        '(list :val (sw-test-mod-get)
                               :dir default-directory
                               :local-vars enable-local-variables
                               :dir-local-vars enable-dir-local-variables
                               :leaked (boundp 'sw-dir-local-leak))
                        :name "sw-env"
                        :directory tmpdir
                        :load-path (list tmpdir)
                        :require '(sw-test-mod)
                        :bindings '((sw-test-mod-val . "from-binding"))
                        :inhibit-local-variables t)))
            (should (eq 'ok (plist-get res :status)))
            (let ((val (plist-get res :value)))
              (should (equal "from-binding" (plist-get val :val)))
              (should (equal (file-truename tmpdir)
                             (file-truename (plist-get val :dir))))
              (should (null (plist-get val :local-vars)))
              (should (null (plist-get val :dir-local-vars)))
              (should-not (plist-get val :leaked))))
          ;; :replace-load-path replaces load-path exactly.
          (pcase-let ((`(,res ,_job ,_snap)
                       (sprite-worker-test/run-sync
                        'load-path
                        :name "sw-replace-lp"
                        :load-path (list tmpdir)
                        :replace-load-path t)))
            (should (eq 'ok (plist-get res :status)))
            (should (equal (list (expand-file-name tmpdir))
                           (plist-get res :value)))))
      (delete-directory tmpdir t))))

;;;; 4. Missing dependency

(ert-deftest sprite-worker/missing-require-is-child-error ()
  (pcase-let ((`(,res ,job ,_snap)
               (sprite-worker-test/run-sync
                't
                :name "sw-missing-req"
                :require '(nonexistent-feature-xyz))))
    (should (eq 'failed (sprite-worker-job-state job)))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'child-error (plist-get res :kind)))
    (should (= 0 (plist-get res :exit-code)))
    (should (string-match-p "nonexistent-feature-xyz" (plist-get res :error)))))

;;;; 5. Error handling: catch-errors t vs nil and ERT failure interception

(ert-deftest sprite-worker/catch-errors-true-vs-false-and-ert ()
  ;; :catch-errors t reports child-error with exit code 0.
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(error "caught boom")
                :name "sw-catch-t"
                :catch-errors t)))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'child-error (plist-get res :kind)))
    (should (= 0 (plist-get res :exit-code)))
    (should (equal "caught boom" (plist-get res :error))))
  ;; :catch-errors nil lets error escape to batch exit.
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(error "uncaught boom")
                :name "sw-catch-nil"
                :catch-errors nil)))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'process-exit (plist-get res :kind)))
    (should-not (= 0 (plist-get res :exit-code)))
    (should (string-match-p "uncaught boom" (plist-get res :stderr))))
  ;; :catch-errors nil allows debug-on-error debugger hook to fire.
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(let ((debug-on-error t)
                       (hit nil))
                   (let ((debugger (lambda (&rest _args)
                                     (setq hit t)
                                     (throw 'sw-debug-done 'intercepted))))
                     (catch 'sw-debug-done
                       (error "debug-hook-boom")))
                   hit)
                :name "sw-debug-hook"
                :catch-errors nil)))
    (should (eq 'ok (plist-get res :status)))
    (should (eq t (plist-get res :value))))
  ;; Real ERT batch failure exits nonzero under :catch-errors nil.
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(progn
                   (require 'ert)
                   (ert-deftest sw-child-fail () (should (= 1 2)))
                   (ert-run-tests-batch-and-exit "^sw-child-fail$"))
                :name "sw-ert-fail"
                :catch-errors nil)))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'process-exit (plist-get res :kind)))
    (should (= 1 (plist-get res :exit-code)))
    (should (string-match-p "sw-child-fail" (plist-get res :stderr)))))

;;;; 6. Corrupt / empty output file -> decode-error

(ert-deftest sprite-worker/decode-errors ()
  ;; Empty output file (delete output file via a trick or truncate via form?
  ;; Use a mock/direct corrupt write by calling finish-exit or writing in child).
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(progn (kill-emacs 0))
                :name "sw-empty-out")))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'decode-error (plist-get res :kind)))
    (should (= 0 (plist-get res :exit-code))))
  ;; Corrupt syntax inside output file.
  (let* ((tmp (make-temp-file "sw-corrupt-" nil ".sexp"))
         (buf-out (generate-new-buffer " *sw-corrupt-out*"))
         (buf-err (generate-new-buffer " *sw-corrupt-err*"))
         (calls nil)
         (job (sprite-worker-job--make
               :name "sw-corrupt"
               :state 'running
               :stdout-buffer buf-out
               :stderr-buffer buf-err
               :temp-files (list tmp))))
    (with-temp-file tmp
      (insert "(unclosed-sexp"))
    (cl-letf (((symbol-function 'process-status) (lambda (_p) 'exit))
              ((symbol-function 'process-exit-status) (lambda (_p) 0)))
      (sprite-worker--finish-exit
       job 'fake-proc "finished\n" (lambda (r) (push r calls)) tmp))
    (should (= 1 (length calls)))
    (should (eq 'error (plist-get (car calls) :status)))
    (should (eq 'decode-error (plist-get (car calls) :kind)))
    (should-not (file-exists-p tmp))
    (should-not (buffer-live-p buf-out))
    (should-not (buffer-live-p buf-err))))

;;;; 7. Nonzero exit and killed signal

(ert-deftest sprite-worker/nonzero-exit-and-signal ()
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(progn
                   (message "bye stderr")
                   (kill-emacs 7))
                :name "sw-exit7")))
    (should (eq 'error (plist-get res :status)))
    (should (eq 'process-exit (plist-get res :kind)))
    (should (= 7 (plist-get res :exit-code)))
    (should (string-match-p "bye stderr" (plist-get res :stderr))))
  ;; Killed by signal.
  (let* ((calls nil)
         (job (sprite-worker-run-async
               '(sleep-for 30)
               (lambda (r) (push r calls))
               :name "sw-sigkill"))
         (snap (sprite-worker-test/snapshot-resources job)))
    (signal-process (sprite-worker-job-process job) 'KILL)
    (sprite-worker-test/wait job)
    (should (= 1 (length calls)))
    (should (eq 'failed (sprite-worker-job-state job)))
    (should (eq 'error (plist-get (car calls) :status)))
    (should (eq 'process-exit (plist-get (car calls) :kind)))
    (should-not (= 0 (plist-get (car calls) :exit-code)))
    (sprite-worker-test/assert-cleaned job snap)))

;;;; 8. Bounded output truncation (stdout & stderr)

(ert-deftest sprite-worker/bounded-output-truncation ()
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(progn
                   (princ (make-string 1024 ?o))
                   (message "%s" (make-string 1024 ?e))
                   'done)
                :name "sw-trunc"
                :max-output-bytes 128)))
    (should (eq 'ok (plist-get res :status)))
    (should (eq 'done (plist-get res :value)))
    (let ((stdout (plist-get res :stdout))
          (stderr (plist-get res :stderr))
          (marker "\n...[truncated]"))
      (should (string-suffix-p marker stdout))
      (should (string-suffix-p marker stderr))
      (should (= 128 (- (string-bytes stdout) (string-bytes marker))))
      (should (= 128 (- (string-bytes stderr) (string-bytes marker))))
      (should (= 1 (length (split-string stdout (regexp-quote marker) t))))
      (should (= 1 (length (split-string stderr (regexp-quote marker) t))))))
  ;; Multibyte UTF-8 truncation respects byte cap without splitting codepoints.
  (let ((buf (generate-new-buffer " *sw-utf8-trunc*")))
    (unwind-protect
        (let ((flt (sprite-worker--make-bounded-filter buf 5)))
          (funcall flt nil "ééé")
          (funcall flt nil "extra")
          (with-current-buffer buf
            (let* ((text (buffer-string))
                   (marker "\n...[truncated]")
                   (prefix (string-remove-suffix marker text)))
              (should (string-suffix-p marker text))
              (should (equal prefix "éé"))
              (should (<= (string-bytes (encode-coding-string prefix 'utf-8-unix))
                          5)))))
      (when (buffer-live-p buf) (kill-buffer buf)))))

;;;; 9. Timeout

(ert-deftest sprite-worker/timeout ()
  (pcase-let ((`(,res ,job ,_snap)
               (sprite-worker-test/run-sync
                '(sleep-for 30)
                :name "sw-timeout"
                :timeout 0.25)))
    (should (eq 'timed-out (sprite-worker-job-state job)))
    (should (eq 'timeout (plist-get res :status)))
    (should (eq 'timeout (plist-get res :kind)))
    (should (null (plist-get res :exit-code)))))

;;;; 10. Cancellation

(ert-deftest sprite-worker/cancel-idempotent ()
  (let* ((main-calls 0)
         (cancel-calls 0)
         (job (sprite-worker-run-async
               '(sleep-for 30)
               (lambda (_r) (cl-incf main-calls))
               :name "sw-cancel"
               :timeout 10
               :on-cancel (lambda () (cl-incf cancel-calls))))
         (snap (sprite-worker-test/snapshot-resources job)))
    (should (sprite-worker-job-live-p job))
    (should (eq t (sprite-worker-cancel job)))
    (should (eq 'cancelled (sprite-worker-job-state job)))
    (should (null (sprite-worker-cancel job)))
    (sleep-for 0.1)
    (accept-process-output nil 0.05)
    (should (= 0 main-calls))
    (should (= 1 cancel-calls))
    (sprite-worker-test/assert-cleaned job snap)))

;;;; 11. Spawn failure

(ert-deftest sprite-worker/spawn-failure ()
  (let* ((sprite-worker-emacs-program "/nonexistent/emacs-binary-xyz")
         (calls nil)
         (job (sprite-worker-run-async
               '(+ 1 1)
               (lambda (r) (push r calls))
               :name "sw-spawn-fail")))
    (should (sprite-worker-job-done-p job))
    (should (eq 'failed (sprite-worker-job-state job)))
    (should-not (sprite-worker-job-live-p job))
    (should (= 1 (length calls)))
    (should (eq 'error (plist-get (car calls) :status)))
    (should (eq 'spawn-error (plist-get (car calls) :kind)))
    (sprite-worker-test/assert-cleaned
     job (sprite-worker-test/snapshot-resources job))))

;;;; 12. Unserializable rejection and quoted lambda acceptance

(ert-deftest sprite-worker/unserializable-rejected-no-leaks ()
  (let* ((prefix "sw-badobj-")
         (before (sprite-worker-test/temp-files-matching prefix))
         (dead-buf (generate-new-buffer " *sw-dead*"))
         (live-buf (generate-new-buffer " *sw-live*"))
         (marker (with-current-buffer live-buf (point-marker)))
         (proc (make-pipe-process :name "sw-dummy-pipe" :buffer nil :noquery t))
         (closure (let ((n 1)) (lambda (x) (+ x n))))
         (bad-struct (sprite-worker-job--make :name "s" :process proc))
         (circ-bad (list live-buf)))
    (kill-buffer dead-buf)
    (setcdr circ-bad circ-bad)
    (unwind-protect
        (progn
          (seq-do
           (lambda (bad)
             (should-error
              (sprite-worker-run-async
               'input #'ignore :name "sw-badobj" :input bad)
              :type 'user-error))
           (list live-buf
                 dead-buf
                 proc
                 marker
                 (byte-compile (lambda (x) x))
                 (symbol-function 'car)
                 closure
                 '(closure nil (x) x)
                 circ-bad
                 bad-struct))
          ;; Invalid options also signal user-error before creating temp files.
          (should-error
           (sprite-worker-run-async
            't #'ignore :name "sw-badobj" :directory "/nonexistent/dir-xyz")
           :type 'user-error)
          (should-error
           (sprite-worker-run-async 't #'ignore :name "sw-badobj" :timeout 0)
           :type 'user-error)
          (should-error
           (sprite-worker-run-async 't #'ignore :name "sw-badobj" :bindings '(123))
           :type 'user-error)
          (should-error
           (sprite-worker-run-async 't #'ignore :name "sw-badobj" :require '("foo"))
           :type 'user-error)
          (should-error
           (sprite-worker-run-async 't #'ignore :name "sw-badobj" :load-path '(42))
           :type 'user-error)
          (should-error
           (sprite-worker-run-async
            't #'ignore :name "sw-badobj" :max-output-bytes -1)
           :type 'user-error)
          (should (equal before
                         (sprite-worker-test/temp-files-matching prefix))))
      (when (process-live-p proc) (delete-process proc))
      (when (buffer-live-p live-buf) (kill-buffer live-buf))))
  ;; Quoted lambda form IS accepted in :form and :input.
  (pcase-let ((`(,res ,_job ,_snap)
               (sprite-worker-test/run-sync
                '(funcall '(lambda (x) (* x 2)) 21)
                :name "sw-quoted-lambda"
                :input '(lambda (y) (1+ y)))))
    (should (eq 'ok (plist-get res :status)))
    (should (= 42 (plist-get res :value)))))

;;;; 13. Callback exception propagates without double delivery

(ert-deftest sprite-worker/callback-exception-propagates-once ()
  ;; Async exit path: error escapes out of sentinel to command-error-function.
  ;; Bind `debug-on-error' nil because Emacs 29's ERT (prior to `handler-bind')
  ;; runs tests with it non-nil, which bypasses sentinel error routing and
  ;; signals straight out of `accept-process-output'.
  (let* ((count 0)
         (caught nil)
         (command-error-function (lambda (data _ctx _sig) (setq caught data)))
         (job (sprite-worker-run-async
               '42
               (lambda (_r)
                 (cl-incf count)
                 (error "consumer boom"))
               :name "sw-cb-err"))
         (snap (sprite-worker-test/snapshot-resources job)))
    (let ((debug-on-error nil))
      (sprite-worker-test/wait job))
    (should caught)
    (should (equal caught '(error "consumer boom")))
    (sleep-for 0.05)
    (let ((debug-on-error nil))
      (accept-process-output nil 0.05))
    (should (= 1 count))
    (sprite-worker-test/assert-cleaned job snap))
  ;; Spawn-error path: callback runs outside spawn condition-case.
  (let ((sprite-worker-emacs-program "/nonexistent/emacs-binary-xyz")
        (count 0))
    (should-error
     (sprite-worker-run-async
      '42
      (lambda (_r)
        (cl-incf count)
        (error "spawn consumer boom"))
      :name "sw-cb-spawn-err")
     :type 'error)
    (should (= 1 count))))

;;;; 14. Explicit resource cleanup check across paths (no stray buffers)

(ert-deftest sprite-worker/no-stray-worker-buffers ()
  (let ((before (seq-filter (lambda (b)
                              (string-prefix-p " *sprite-worker-" (buffer-name b)))
                            (buffer-list))))
    (sprite-worker-test/run-sync '1 :name "sw-clean-ok")
    (sprite-worker-test/run-sync '(error "x") :name "sw-clean-err")
    (sprite-worker-test/run-sync '(kill-emacs 2) :name "sw-clean-exit")
    (sprite-worker-test/run-sync '(sleep-for 30) :name "sw-clean-to" :timeout 0.2)
    (let ((after (seq-filter (lambda (b)
                               (string-prefix-p " *sprite-worker-" (buffer-name b)))
                             (buffer-list))))
      (should (equal before after)))))

(provide 'test-sprite-worker)
;;; test-sprite-worker.el ends here
