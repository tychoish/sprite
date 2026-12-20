;;; test-sprite-batch.el --- ERT tests for sprite-batch.el -*- lexical-binding: t; no-byte-compile: t; -*-

;; Run inside a live Emacs session:
;;   (ert "^sprite-batch/")

;;; Commentary:
;; Tests for sprite-batch.el execution engine, context macros, buffer/frame isolation,
;; and startup-operations forwarding.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'generator)
(require 'sprite-batch)

(defvar argi)

(ert-deftest sprite-batch/timing-includes-autoload ()
  "A slow autoload is included in the `logx' operation timing."
  (let ((file (make-temp-file "sprite-test-autoload-" nil ".el"))
        (logx-category-levels '((sprite . debug)))
        (received nil))
    (logx-register-subscriber 'sprite-batch-test-sub (lambda (ev) (push ev received)))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "(sleep-for 0.2)\n(defun sprite-test--timed-autoload () nil)\n"))
          (autoload 'sprite-test--timed-autoload file)
          (sprite-batch--execute-operation 'sprite-test--timed-autoload)
          (should (= 1 (length received)))
          (let* ((ev (car received))
                 (data (plist-get ev :data)))
            (should (string-match-p "sprite-test--timed-autoload in "
                                    (plist-get ev :msg)))
            (should (>= (plist-get data :duration_s) 0.15))
            (should (eq (plist-get data :kind) 'fn))
            (should (eq (plist-get data :target) 'sprite-test--timed-autoload))
            (should (eq (plist-get data :autoload) t))
            (should-not (plist-get data :skipped))
            (should-not (plist-get data :cause))))
      (logx-unregister-subscriber 'sprite-batch-test-sub)
      (fmakunbound 'sprite-test--timed-autoload)
      (delete-file file))))

(ert-deftest sprite-batch/timing-includes-batch-cause-metadata ()
  "`sprite-run-batch' attaches batch name, step index, kind, and prefix to `logx-time'."
  (let ((logx-category-levels '((sprite . debug)))
        (noninteractive t)
        (received nil))
    (logx-register-subscriber 'sprite-batch-cause-sub (lambda (ev) (push ev received)))
    (unwind-protect
        (progn
          (sprite-run-batch
           :name "boot-phase"
           :log-prefix "[startup]"
           :operations '((:op ignore :name "noop-step")))
          (should (= 1 (length received)))
          (let ((data (plist-get (car received) :data)))
            (should (equal (plist-get data :batch) "boot-phase"))
            (should (equal (plist-get data :step) 0))
            (should (equal (plist-get data :total) 1))
            (should (eq (plist-get data :kind) 'op))
            (should (eq (plist-get data :target) 'ignore))
            (should-not (plist-get data :cause))
            (should (equal (plist-get data :prefix) "[startup]"))))
      (logx-unregister-subscriber 'sprite-batch-cause-sub))))

(ert-deftest sprite-batch/run-args-batch-sync ()
  "sprite-run-batch executes operations with :args in batch mode."
  (let ((results nil)
        (done nil)
        (noninteractive t))
    (sprite-run-batch
     :operations (list (lambda () (push 'zero results))
                       (lambda (x y) (push (+ x y) results)))
     :args '(10 20)
     :log-prefix "[test-batch]"
     :on-done (lambda () (setq done t)))
    (should (equal (reverse results) '(zero 30)))
    (should (eq done t))))

(ert-deftest sprite-batch/run-ops-alias ()
  "sprite-run-batch accepts :ops as an alias for :operations."
  (let ((results nil)
        (noninteractive t))
    (sprite-run-batch :ops (list (lambda () (push 'ok results))))
    (should (equal results '(ok)))))

(defvar sprite-test--fake-batch-hook nil)

(ert-deftest sprite-batch/run-hook-symbol ()
  "sprite-run-batch can take a symbol whose value is a list of functions."
  (let* ((order nil)
         (noninteractive t)
         (sprite-test--fake-batch-hook (list (lambda (arg) (push (cons 1 arg) order))
                                             (lambda (arg) (push (cons 2 arg) order)))))
    (sprite-run-batch :operations 'sprite-test--fake-batch-hook :args 'active)
    (should (equal (reverse order) '((1 . active) (2 . active))))))

(ert-deftest sprite-batch/run-initial-delay-and-cancellation ()
  "sprite-run-batch schedules with :run-after and cancellation stops execution."
  (let ((noninteractive nil)
        (executed nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (let ((cancel-fn (sprite-run-batch :operations (list (lambda () (setq executed t)))
                                         :run-after 2.5
                                         :delay 0.5)))
        (should (= (caar timers) 2.5))
        (funcall cancel-fn)
        (should (null timers))))))

(ert-deftest sprite-batch/run-temp-buffer-context ()
  "sprite-run-batch with :buffer 'temp executes each step in a temp buffer."
  (let ((buffer-names nil)
        (noninteractive t))
    (sprite-run-batch
     :operations (list (lambda () (push (buffer-name) buffer-names))
                       (lambda () (push (buffer-name) buffer-names)))
     :buffer 'temp)
    (should (equal (length buffer-names) 2))
    (should (seq-every-p (lambda (name) (string-prefix-p " *temp*" name))
                         buffer-names))))

(ert-deftest sprite-batch/run-named-buffer-context ()
  "sprite-run-batch with string :buffer executes in that named buffer."
  (let ((buf-name " *sprite-batch-test*")
        (executed-in nil)
        (noninteractive t))
    (unwind-protect
        (progn
          (sprite-run-batch
           :operations (list (lambda () (push (buffer-name) executed-in)))
           :buffer buf-name)
          (should (equal executed-in (list buf-name))))
      (when (get-buffer buf-name)
        (kill-buffer buf-name)))))

(ert-deftest sprite-batch/run-buffer-object-context ()
  "sprite-run-batch with live buffer object executes in that buffer."
  (let* ((buf (generate-new-buffer " *sprite-batch-obj*"))
         (executed-in nil)
         (noninteractive t))
    (unwind-protect
        (progn
          (sprite-run-batch
           :operations (list (lambda () (push (current-buffer) executed-in)))
           :buffer buf)
          (should (equal executed-in (list buf))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest sprite-batch/run-dead-buffer-skips-safely ()
  "sprite-run-batch with a dead buffer skips execution safely without error."
  (let* ((buf (generate-new-buffer " *sprite-batch-dead*"))
         (executed nil)
         (noninteractive t))
    (kill-buffer buf)
    (sprite-run-batch
     :operations (list (lambda () (setq executed t)))
     :buffer buf)
    (should (null executed))))

(ert-deftest sprite-batch/aliases ()
  "sprite-batch-run and sprite-run are aliases for sprite-run-batch."
  (let ((r1 nil)
        (r2 nil)
        (noninteractive t))
    (sprite-batch-run :operations (list (lambda () (push 1 r1))))
    (sprite-run :operations (list (lambda () (push 2 r2))))
    (should (equal r1 '(1)))
    (should (equal r2 '(2)))))

(ert-deftest sprite-batch/startup-forwarding ()
  "sprite-batch-startup forwards kwargs to sprite-run-batch."
  (let ((sprite-startup-operations (list (lambda () t)))
        (noninteractive nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (let ((cancel-fn (sprite-batch-startup :run-after 4.0 :delay 0.3)))
        (should (= (caar timers) 4.0))
        (funcall cancel-fn)
        (should (null timers))))))

(ert-deftest sprite-batch/generator-iterator ()
  "sprite-run-batch supports generator.el iterators via iter-make."
  (let ((results nil)
        (noninteractive t))
    (let ((gen (iter-make (iter-yield (lambda () (push 'first results)))
                          (iter-yield (lambda () (push 'second results))))))
      (sprite-run-batch :operations gen)
      (should (equal (reverse results) '(first second))))))

(ert-deftest sprite-batch/vector-source ()
  "sprite-run-batch supports vector collections."
  (let ((results nil)
        (noninteractive t))
    (sprite-run-batch :operations (vector (lambda () (push 1 results))
                                          (lambda () (push 2 results))))
    (should (equal (reverse results) '(1 2)))))

(ert-deftest sprite-batch/single-function ()
  "sprite-run-batch supports a single function as :operations."
  (let ((results nil)
        (noninteractive t))
    (sprite-run-batch :operations (lambda () (push 'single results)))
    (should (equal results '(single)))))

(ert-deftest sprite-batch/active-handles-tracking-and-stepping ()
  "sprite-batch tracks active handles and advances current count during stepping."
  (let ((noninteractive nil)
        (timers nil)
        (results nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (let* ((cancel-fn (sprite-run-batch
                         :operations (list (lambda () (push 'a results))
                                           (lambda () (push 'b results)))
                         :name "test-step"
                         :delay 0.2))
             (handles (sprite-batch-active-handles)))
        (should (= (length handles) 1))
        (let ((handle (car handles)))
          (should (string= (sprite-batch-handle-name handle) "test-step"))
          (should (eq (sprite-batch-handle-state handle) 'running))
          (should (= (sprite-batch-handle-total handle) 2))
          (should (= (sprite-batch-handle-current handle) 0))
          ;; Step first operation
          (funcall (cadr (pop timers)))
          (should (equal results '(a)))
          (should (= (sprite-batch-handle-current handle) 1))
          ;; Step second operation
          (funcall (cadr (pop timers)))
          (should (equal (reverse results) '(a b)))
          (should (= (sprite-batch-handle-current handle) 2))
          ;; Step terminal
          (funcall (cadr (pop timers)))
          (should (eq (sprite-batch-handle-state handle) 'done))
          (should (null (sprite-batch-active-handles))))))))

(ert-deftest sprite-batch/cancel-by-handle ()
  "sprite-batch-cancel cancels a specific handle."
  (let ((noninteractive nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (sprite-run-batch :operations (list (lambda () t)) :name "batch-1")
      (let* ((h1 (car (sprite-batch-active-handles)))
             (cancelled (sprite-batch-cancel h1)))
        (should (equal cancelled (list h1)))
        (should (eq (sprite-batch-handle-state h1) 'cancelled))
        (should (null (sprite-batch-active-handles)))))))

(ert-deftest sprite-batch/cancel-by-id ()
  "sprite-batch-cancel cancels by integer id."
  (let ((noninteractive nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (sprite-run-batch :operations (list (lambda () t)) :name "batch-id-test")
      (let* ((h (car (sprite-batch-active-handles)))
             (id (sprite-batch-handle-id h)))
        (should (equal (sprite-batch-cancel id) (list h)))
        (should (null (sprite-batch-active-handles)))))))

(ert-deftest sprite-batch/cancel-all ()
  "sprite-batch-cancel with :all cancels all active batches."
  (let ((noninteractive nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs repeat fn &rest args)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (sprite-run-batch :operations (list (lambda () t)) :name "b1")
      (sprite-run-batch :operations (list (lambda () t)) :name "b2")
      (should (= (length (sprite-batch-active-handles)) 2))
      (let ((cancelled (sprite-batch-cancel :all)))
        (should (= (length cancelled) 2))
        (should (null (sprite-batch-active-handles)))))))

(ert-deftest sprite-batch/cancel-or-quit-behavior ()
  "Menu only when batches run and nothing forces a plain quit."
  (let ((quit 0) (menu 0)
        (running (list (sprite-batch-handle--make :id 99 :state 'running))))
    (cl-letf (((symbol-function 'keyboard-quit) (lambda () (cl-incf quit)))
              ((symbol-function 'sprite-batch-cancel-menu) (lambda (&optional _) (cl-incf menu))))
      (let ((sprite-batch--active-handles nil))       ; none -> quit
        (sprite-batch-cancel-or-quit)
        (should (equal (list quit menu) '(1 0))))
      (let ((sprite-batch--active-handles running))   ; active -> menu
        (sprite-batch-cancel-or-quit)
        (should (equal (list quit menu) '(1 1)))
        (sprite-batch-cancel-or-quit '(4))            ; C-u -> quit
        (should (equal (list quit menu) '(2 1)))
        (cl-letf (((symbol-function 'use-region-p) (lambda () t)))
          (sprite-batch-cancel-or-quit)
          (should (equal (list quit menu) '(3 1))))
        (cl-letf (((symbol-function 'minibufferp) (lambda () t)))
          (sprite-batch-cancel-or-quit)
          (should (equal (list quit menu) '(4 1))))))))

(ert-deftest sprite-batch/menu-do-nothing ()
  "Choosing \"Do nothing\" neither quits nor cancels."
  (sprite-batch-test--with-fake-timers
    (sprite-run-batch :operations (list #'ignore) :name "a")
    (let ((quit nil))
      (cl-letf (((symbol-function 'completing-read) (lambda (&rest _) "Do nothing"))
                ((symbol-function 'keyboard-quit) (lambda () (setq quit t))))
        (sprite-batch-cancel-menu t)
        (should-not quit)
        (should (= (length sprite-batch--active-handles) 1))))
    ;; "Do nothing" is offered even with a single batch.
    (let (table)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p tbl &rest _) (setq table tbl) "Do nothing")))
        (sprite-batch-cancel-menu t)
        (should (member "Do nothing" (all-completions "" table)))
        (should (member "Quit current operation" (all-completions "" table)))
        (should-not (member "Cancel ALL active batches" (all-completions "" table)))))))

(ert-deftest sprite-batch/cancel-menu-selection ()
  "sprite-batch-cancel-menu displays candidates and dispatches choice."
  (let* ((cancelled nil)
         (h1 (sprite-batch-handle--make
              :id 1 :name "job-one" :state 'running :current 1 :total 3
              :cancel-fn (lambda () (setq cancelled t))))
         (sprite-batch--active-handles (list h1)))
    ;; 1. User picks Quit -> keyboard-quit called
    (let ((quit-called nil))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (prompt table &rest _) "Quit current operation"))
                ((symbol-function 'annotated-completing-read)
                 (lambda (table &rest _) "Quit current operation"))
                ((symbol-function 'keyboard-quit)
                 (lambda () (setq quit-called t))))
        (sprite-batch-cancel-menu)
        (should (eq quit-called t))))
    ;; 2. User picks specific batch -> cancelled
    (cl-letf (((symbol-function 'completing-read)
               (lambda (prompt table &rest _) "#1: job-one"))
              ((symbol-function 'annotated-completing-read)
               (lambda (table &rest _) "#1: job-one")))
      (sprite-batch-cancel-menu)
      (should (eq cancelled t)))))

;; --- review follow-up tests ---
(defvar sprite-batch-test--timers nil)
(defvar sprite-batch-test-hook nil)

(defmacro sprite-batch-test--with-fake-timers (&rest body)
  "Run BODY with idle timers captured in `sprite-batch-test--timers'."
  (declare (indent 0))
  `(let ((noninteractive nil) (sprite-batch-test--timers nil) (sprite-batch--active-handles nil))
     (cl-letf (((symbol-function 'run-with-idle-timer)
                (lambda (secs _repeat fn &rest _)
                  (let ((rec (list secs fn))) (push rec sprite-batch-test--timers) rec)))
               ((symbol-function 'cancel-timer)
                (lambda (timer) (setq sprite-batch-test--timers (delete timer sprite-batch-test--timers)))))
       ,@body)))

(defun sprite-batch-test--drain ()
  "Fire captured timers until none remain ."
    (let ((n 0))
    (while (and sprite-batch-test--timers (< n 50))
      (funcall (cadr (pop sprite-batch-test--timers)))
      (cl-incf n))))

(ert-deftest sprite-batch/default-name ()
  "Unnamed batches get a batch-N name rather than the log prefix."
  (sprite-batch-test--with-fake-timers
    (sprite-run-batch :operations (list #'ignore))
    (should (string-match-p "\\`batch-[0-9]+\\'"
                            (sprite-batch-handle-name (car sprite-batch--active-handles))))))

(ert-deftest sprite-batch/error-isolated-and-on-done ()
  "A failing operation does not stop later ones; on-done runs once."
  (sprite-batch-test--with-fake-timers
    (let ((results nil) (done 0))
      (sprite-run-batch :operations (list (lambda () (error "boom"))
                                          (lambda () (push 'ok results)))
                        :on-done (lambda () (cl-incf done)))
      (sprite-batch-test--drain)
      (should (equal results '(ok)))
      (should (= done 1))
      (should (null sprite-batch--active-handles)))))

(ert-deftest sprite-batch/on-done-error-contained ()
  "An error in on-done is reported, and the handle is still finished."
  (sprite-batch-test--with-fake-timers
    (sprite-run-batch :operations (list #'ignore)
                      :on-done (lambda () (error "bad done")))
    (sprite-batch-test--drain)
    (should (null sprite-batch--active-handles))))

(ert-deftest sprite-batch/quit-in-operation-cancels ()
  "C-g (quit) inside an operation cancels the batch and unregisters it."
  (sprite-batch-test--with-fake-timers
    (let ((ran nil))
      (sprite-run-batch :operations (list (lambda () (signal 'quit nil))
                                          (lambda () (setq ran t))))
      (sprite-batch-test--drain)
      (should-not ran)
      (should (null sprite-batch--active-handles))
      (should (null sprite-batch-test--timers)))))

(ert-deftest sprite-batch/cancel-during-operation ()
  "An operation may cancel its own batch; no further step is scheduled."
  (sprite-batch-test--with-fake-timers
    (let ((ran nil))
      (sprite-run-batch :operations (list (lambda () (sprite-batch-cancel :all))
                                          (lambda () (setq ran t))))
      (sprite-batch-test--drain)
      (should-not ran)
      (should (null sprite-batch--active-handles)))))

(ert-deftest sprite-batch/cancel-returns-only-cancelled ()
  "Cancelling twice, by fn or unknown id, returns nil the second time."
  (sprite-batch-test--with-fake-timers
    (let* ((fn (sprite-run-batch :operations (list #'ignore)))
           (h (car sprite-batch--active-handles)))
      (should (equal (sprite-batch-cancel fn) (list h)))
      (should-not (sprite-batch-cancel fn))
      (should-not (sprite-batch-cancel h))
      (should-not (sprite-batch-cancel 99999))
      (should-error (sprite-batch-cancel "nope") :type 'user-error))))

(ert-deftest sprite-batch/empty-source-runs-on-done ()
  "An empty operation list runs on-done synchronously and registers nothing."
  (sprite-batch-test--with-fake-timers
    (let ((done nil))
      (sprite-run-batch :operations nil :on-done (lambda () (setq done t)))
      (should done)
      (should (null sprite-batch--active-handles)))))

(ert-deftest sprite-batch/hook-symbol-ignores-t ()
  "The global-value marker `t' in a hook is not run as an operation."
  (let ((noninteractive t) (results nil)
        (sprite-batch-test-hook nil))
    (setq sprite-batch-test-hook (list (lambda () (push 1 results)) t))
    (sprite-run-batch :operations 'sprite-batch-test-hook)
    (should (equal results '(1)))))

(ert-deftest sprite-batch/menu-all-stale-and-empty ()
  "Menu handles cancel-all, stale selections, and no active batches."
  (sprite-batch-test--with-fake-timers
    (should-not (sprite-batch-cancel-menu))
    (sprite-run-batch :operations (list #'ignore) :name "a")
    (sprite-run-batch :operations (list #'ignore) :name "b")
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "Cancel ALL active batches")))
      (sprite-batch-cancel-menu)
      (should (null sprite-batch--active-handles)))
    (sprite-run-batch :operations (list #'ignore) :name "c")
    (let ((cand (sprite-batch--candidate (car sprite-batch--active-handles))))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _) (sprite-batch-cancel :all) cand)))
        (sprite-batch-cancel-menu)))))

(ert-deftest sprite-batch/mode-keymaps-and-opt-in ()
  "Modes are opt-in, buffer-local, and never touch the global keymap."
  (should-not (command-remapping 'keyboard-quit))
  (with-temp-buffer
    (sprite-batch-mode 1)
    (should (eq (lookup-key sprite-batch-mode-map [remap keyboard-quit])
                #'sprite-batch-cancel-or-quit))
    (should (eq (lookup-key sprite-batch-mode-map (kbd "C-x C-g"))
                #'sprite-batch-cancel))
    (should (eq (command-remapping 'keyboard-quit) #'sprite-batch-cancel-or-quit))
    (sprite-batch-mode -1)
    (should-not (command-remapping 'keyboard-quit)))
  (should-not (command-remapping 'keyboard-quit)))

(ert-deftest sprite-batch/global-mode-enables-in-buffers ()
  "`global-sprite-batch-mode' enables the local mode in new buffers."
  (unwind-protect
      (progn
        (global-sprite-batch-mode 1)
        (with-temp-buffer
          (fundamental-mode)
          (should sprite-batch-mode)))
    (global-sprite-batch-mode -1)))

(ert-deftest sprite-batch/cancel-logs-progress ()
  "Cancelling logs the batch id, name and how far it got."
  (sprite-batch-test--with-fake-timers
    (let (msgs)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest a) (push (apply #'format fmt a) msgs))))
        (sprite-run-batch :operations (list #'ignore #'ignore #'ignore) :name "job")
        (funcall (cadr (pop sprite-batch-test--timers)))
        (sprite-batch-cancel :all)
        (should (cl-some (lambda (m) (string-match-p "cancelled #[0-9]+ job at 1/3 ops completed" m))
                         msgs))
        ;; quit during an op reports the reason
        (setq msgs nil)
        (sprite-run-batch :operations (list (lambda () (signal 'quit nil))) :name "q")
        (sprite-batch-test--drain)
        (should (cl-some (lambda (m) (string-match-p "cancelled #[0-9]+ q at 0/1.*interrupted by quit" m))
                         msgs))))))

(ert-deftest sprite-batch/menu-without-quit-entry ()
  "The explicit cancel command's menu has no quit entry."
  (sprite-batch-test--with-fake-timers
    (sprite-run-batch :operations (list #'ignore) :name "a")
    (let (table)
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (_p tbl &rest _) (setq table tbl) "Do nothing")))
        (sprite-batch-cancel-menu)
        (should-not (member "Quit current operation" (all-completions "" table)))))))

(ert-deftest sprite-batch/iterator-safe-when-gen-not-loaded ()
  "sprite--make-iterator and sprite-run-batch do not fail when gen is unrequired."
  (cl-letf (((symbol-function 'featurep)
             (lambda (feat &rest _)
               (if (eq feat 'gen) nil (cl-call-next-method)))))
    (let* ((items '(identity ignore))
           (iter (sprite--make-iterator items)))
      (should (equal (car iter) 2))
      (should (equal (funcall (cdr iter)) '(0 . identity))))))

(defvar sprite-test--entry-calls nil)

(defun sprite-test--entry-nilary () (push 'nilary sprite-test--entry-calls))
(defun sprite-test--entry-args (&rest args) (push (cons 'args args) sprite-test--entry-calls))

(ert-deftest sprite-batch/op-entry-ignores-batch-args ()
  "`:op' calls with no arguments by default, even when the batch passes some."
  (let ((sprite-test--entry-calls nil)
        (noninteractive t))
    (sprite-run-batch :ops '((:op sprite-test--entry-args)) :args '(1))
    (should (equal sprite-test--entry-calls '((args))))))

(ert-deftest sprite-batch/op-entry-passes-own-args ()
  (let ((sprite-test--entry-calls nil)
        (noninteractive t))
    (sprite-run-batch :ops '((:op sprite-test--entry-args :args (a b))) :args '(1))
    (should (equal sprite-test--entry-calls '((args a b))))))

(ert-deftest sprite-batch/op-entry-survives-advice ()
  "A nilary function whose advice makes it look variadic still runs via `:op'."
  (let ((sprite-test--entry-calls nil)
        (noninteractive t))
    (advice-add 'sprite-test--entry-nilary :after #'ignore)
    (unwind-protect
        (sprite-run-batch :ops '((:op sprite-test--entry-nilary)) :args '(1))
      (advice-remove 'sprite-test--entry-nilary #'ignore))
    (should (equal sprite-test--entry-calls '(nilary)))))

(ert-deftest sprite-batch/form-entry-evaluates-lexically ()
  (let ((sprite-test--entry-calls nil)
        (noninteractive t))
    (sprite-run-batch :ops '((:form (push 'form sprite-test--entry-calls) :name "push form")))
    (should (equal sprite-test--entry-calls '(form)))))

(ert-deftest sprite-batch/form-entry-requires-name ()
  (should-error (sprite-batch--resolve-entry '(:form (ignore)) nil) :type 'user-error)
  (should-error (sprite-batch--resolve-entry '(:form (ignore) :name "") nil)
                :type 'user-error)
  (should (consp (sprite-batch--resolve-entry '(:form (ignore) :name "ok") nil))))

(ert-deftest sprite-batch/malformed-entries-signal-user-error ()
  (dolist (entry '((:op) (:op ignore :bogus 1) (:op ignore :args)
                   (:name "only-name")
                   (:op ignore :form (ignore) :name "both")
                   (:form (ignore) :name "x" :args (1))))
    (should-error (sprite-batch--resolve-entry entry nil) :type 'user-error)))

(ert-deftest sprite-batch/entry-label-prefers-name ()
  (should (equal (car (sprite-batch--resolve-entry '(:op ignore :name "quiet") nil))
                 "quiet"))
  (should (equal (car (sprite-batch--resolve-entry '(:name "named-first" :op ignore) nil))
                 "named-first"))
  (should (eq (car (sprite-batch--resolve-entry '(:op ignore) nil)) 'ignore)))

(ert-deftest sprite-batch/op-entry-name-first-runs-and-logs-only-name ()
  "`:name' before `:op' runs `:op' and error/timing logs omit `:args'."
  (let ((sprite-test--entry-calls nil)
        (messages nil)
        (noninteractive t))
    (sprite-run-batch
     :ops '((:name "with-args" :op sprite-test--entry-args :args (secret-arg))))
    (should (equal sprite-test--entry-calls '((args secret-arg))))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
      (sprite-run-batch
       :ops '((:name "bad-op" :op sprite-test--missing-fn :args (secret-arg))
              (:op sprite-test--missing-fn :args (secret-arg) :bogus 1))))
    (should (seq-some (lambda (m) (string-match-p
                                   "sprite-run-batch operation \"bad-op\" failed" m))
                      messages))
    (should (seq-some (lambda (m) (string-match-p
                                   "sprite-run-batch operation sprite-test--missing-fn failed" m))
                      messages))
    (should-not (seq-some (lambda (m) (string-match-p "secret-arg" m)) messages))))

(ert-deftest sprite-batch/failure-message-names-source-op-and-error ()
  "A failing operation reports sprite-run-batch, what failed, and the error."
  (let ((messages nil)
        (noninteractive t))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
      (sprite-run-batch :ops '((:form (error "kaboom") :name "explode")
                               (:op sprite-test--missing-fn)
                               (:form (push 'still-runs sprite-test--entry-calls)
                                      :name "after failures"))))
    (should (seq-some (lambda (m) (string-match-p
                                   "sprite-run-batch operation \\\"explode\\\" failed: kaboom" m))
                      messages))
    (should (seq-some (lambda (m) (string-match-p
                                   "sprite-run-batch operation sprite-test--missing-fn failed" m))
                      messages))))

;;;; Startup lifecycle

(ert-deftest sprite-batch/startup-mark-complete-records-once ()
  "The first call records the time; later calls keep it."
  (let ((sprite-startup-complete-time nil))
    (sprite-startup-mark-complete)
    (let ((first sprite-startup-complete-time))
      (should first)
      (sprite-startup-mark-complete)
      (should (eq first sprite-startup-complete-time)))))

(ert-deftest sprite-batch/startup-run-forwards-args-and-reports ()
  "`sprite-startup-run' passes :delay 0 and chains report then caller :on-done."
  (let ((order nil)
        received)
    (cl-letf (((symbol-function 'sprite-batch-startup)
               (lambda (&rest args)
                 (setq received args)
                 (funcall (plist-get args :on-done))))
              ((symbol-function 'sprite-startup-report-timing)
               (lambda () (push 'report order))))
      (sprite-startup-run :name "boot" :on-done (lambda () (push 'caller order)))
      (should (equal (plist-get received :delay) 0))
      (should (equal (plist-get received :name) "boot"))
      (should (equal (seq-filter (lambda (x) (eq x :on-done)) received) '(:on-done)))
      (should (equal (nreverse order) '(report caller))))))

(ert-deftest sprite-batch/startup-run-suspends-and-restores-gc ()
  "GC is suspended for interactive startup and restored by the report."
  (let ((noninteractive nil)
        (gc-cons-threshold 800000)
        (gc-cons-percentage 0.1)
        (sprite-startup-gc-suppress t)
        (sprite-batch--saved-gc nil)
        (sprite-batch--gc-timer nil)
        (sprite-startup-complete-time nil)
        (sprite-startup-end-to-end-time nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs _repeat fn &rest _) (push (cons secs fn) timers) 'timer))
              ((symbol-function 'timerp) (lambda (x) (eq x 'timer)))
              ((symbol-function 'cancel-timer) #'ignore)
              ((symbol-function 'sprite-batch-startup)
               (lambda (&rest _)
                 (should (= gc-cons-threshold most-positive-fixnum))
                 (should (= gc-cons-percentage 1.0)))))
      (sprite-startup-run)
      (should (equal sprite-batch--saved-gc '(800000 . 0.1)))
      (should (assq sprite-startup-gc-restore-timeout timers))
      (let ((inhibit-message t))
        (sprite-startup-report-timing))
      (should (= gc-cons-threshold 800000))
      (should (= gc-cons-percentage 0.1))
      (should-not sprite-batch--saved-gc)
      ;; The restore timeout firing later is a no-op.
      (funcall (cdr (assq sprite-startup-gc-restore-timeout timers)))
      (should (= gc-cons-threshold 800000)))))

(ert-deftest sprite-batch/startup-run-leaves-gc-in-batch-sessions ()
  "Noninteractive startup never touches GC settings."
  (let ((noninteractive t)
        (gc-cons-threshold 800000)
        (sprite-batch--saved-gc nil))
    (cl-letf (((symbol-function 'sprite-batch-startup) #'ignore))
      (sprite-startup-run)
      (should (= gc-cons-threshold 800000))
      (should-not sprite-batch--saved-gc))))

(ert-deftest sprite-batch/startup-report-timing-messages ()
  "The report emits a `logx' notice event with instance and startup durations."
  (let ((received nil)
        (before-init-time (current-time))
        (after-init-time (time-add (current-time) 1))
        (sprite-startup-complete-time (time-add (current-time) 2))
        (sprite-startup-end-to-end-time nil)
        (sprite-batch--saved-gc nil)
        (sprite-instance-id "test-daemon")
        (logx-default-level 'info))
    (logx-register-subscriber 'sprite-report-sub (lambda (ev) (push ev received)))
    (unwind-protect
        (progn
          (sprite-startup-report-timing)
          (should (= (length received) 1))
          (let* ((ev (car received))
                 (data (plist-get ev :data)))
            (should (eq (plist-get ev :cat) 'sprite))
            (should (eq (plist-get ev :lvl) 'notice))
            (should (string-match-p "<test-daemon> startup init=" (plist-get ev :msg)))
            (should (equal (plist-get data :instance) "test-daemon"))
            (should (eq (plist-get data :cause) 'startup-complete))
            (should (numberp (plist-get data :init_s)))
            (should (numberp (plist-get data :user_s)))
            (should (numberp (plist-get data :wall_s)))
            (should sprite-startup-end-to-end-time)))
      (logx-unregister-subscriber 'sprite-report-sub))))

(ert-deftest sprite-batch/run-interactive-only-skips-when-noninteractive ()
  "`sprite-run-batch' with `:interactive-only' skips batch sessions and runs interactively."
  (let ((ran nil)
        (done nil)
        (noninteractive t))
    (should (eq (sprite-run-batch
                 :operations (list (lambda () (setq ran t)))
                 :on-done (lambda () (setq done t))
                 :interactive-only t)
                #'ignore))
    (should-not ran)
    (should-not done))
  (let ((noninteractive nil)
        (timers nil))
    (cl-letf (((symbol-function 'run-with-idle-timer)
               (lambda (secs _repeat fn &rest _)
                 (let ((rec (list secs fn)))
                   (push rec timers)
                   rec)))
              ((symbol-function 'cancel-timer)
               (lambda (timer)
                 (setq timers (delete timer timers)))))
      (let ((cancel-fn (sprite-run-batch
                        :operations (list #'ignore)
                        :run-after 10
                        :interactive-only t)))
        (should (= (length timers) 1))
        (funcall cancel-fn)
        (should (null timers))))))

(ert-deftest sprite-batch/entry-interactive-only-skips-when-noninteractive ()
  "`:op' and `:form' entries with `:interactive-only' are no-ops when noninteractive."
  (let ((noninteractive t)
        (sprite-test--entry-calls nil))
    (should (eq (cdr (sprite-batch--resolve-entry
                      '(:op sprite-test--entry-nilary :interactive-only t) nil))
                #'ignore))
    (should (eq (cdr (sprite-batch--resolve-entry
                      '(:form (push 'skipped sprite-test--entry-calls)
                        :name "skip-form" :interactive-only t)
                      nil))
                #'ignore))
    (sprite-run-batch
     :ops '((:op sprite-test--entry-nilary :interactive-only t)
            (:form (push 'form-skipped sprite-test--entry-calls)
             :name "skip-form" :interactive-only t)
            (:form (push 'ran sprite-test--entry-calls)
             :name "run-form")))
    (should (equal sprite-test--entry-calls '(ran))))
  (let ((noninteractive nil)
        (sprite-test--entry-calls nil))
    (let ((op-entry (sprite-batch--resolve-entry
                     '(:op sprite-test--entry-nilary :interactive-only t) nil))
          (form-entry (sprite-batch--resolve-entry
                       '(:form (push 'form-ran sprite-test--entry-calls)
                         :name "run-form" :interactive-only t)
                       nil)))
      (funcall (cdr op-entry))
      (funcall (cdr form-entry))
      (should (equal sprite-test--entry-calls '(form-ran nilary))))))

(defvar sprite-test--cond-var nil)
(defvar sprite-test--cond-flag nil)

(ert-deftest sprite-batch/entry-when-and-unless ()
  "`:when' and `:unless' filter `:op', `:form', and `:mode' entries per item."
  (let ((noninteractive t)
        (sprite-test--cond-flag nil)
        (sprite-test--entry-calls nil)
        (flag nil))
    (cl-letf (((symbol-function 'sprite-test--cond-op)
               (lambda () (push 'op sprite-test--entry-calls)))
              ((symbol-function 'sprite-test--cond-mode)
               (lambda (_) (push 'mode sprite-test--entry-calls)))
              ((symbol-function 'sprite-test--enable-flag)
               (lambda () (setq flag t sprite-test--cond-flag t)
                 (push 'enable sprite-test--entry-calls))))
      (sprite-run-batch
       :args '(1)
       :ops `((:op sprite-test--cond-op :when ,(lambda () nil))
              (:op sprite-test--cond-op :unless ,(lambda () t))
              (:op sprite-test--enable-flag)
              ;; Evaluated at item execution time, after previous item ran:
              (:form (push 'form-ran sprite-test--entry-calls)
               :name "after-enable" :when ,(lambda () flag))
              (:mode sprite-test--cond-mode :when ,(lambda () flag))
              (:mode sprite-test--cond-mode :unless ,(lambda () flag))
              (:form (push 'form-nil sprite-test--entry-calls)
               :name "explicit-nil" :when nil)
              (:form (push 'form-unless-nil sprite-test--entry-calls)
               :name "unless-nil" :unless nil)))
      (should (equal (nreverse sprite-test--entry-calls)
                     '(enable form-ran mode form-unless-nil))))))

(ert-deftest sprite-batch/entry-conditional-with-form-and-symbol-pred ()
  "`:when' and `:unless' accept Lisp forms as well as predicate functions."
  (let ((noninteractive t)
        (sprite-test--cond-var t)
        (sprite-test--entry-calls nil))
    (cl-letf (((symbol-function 'sprite-test--always-false) (lambda () nil)))
      (sprite-run-batch
       :ops '((:form (push 'form-expr sprite-test--entry-calls) :name "expr"
               :when (and sprite-test--cond-var (not (sprite-test--always-false))))
              (:form (push 'var-sym sprite-test--entry-calls) :name "sym"
               :when sprite-test--cond-var)
              (:form (push 'skipped-fn sprite-test--entry-calls) :name "fn"
               :when sprite-test--always-false)
              (:form (push 'unless-expr sprite-test--entry-calls) :name "unless-expr"
               :unless (not sprite-test--cond-var))))
      (should (equal (nreverse sprite-test--entry-calls)
                     '(form-expr var-sym unless-expr))))))

(ert-deftest sprite-batch/entry-conditional-errors-are-isolated ()
  "An error in `:when' or `:unless' is logged and does not abort the batch."
  (let ((noninteractive t)
        (sprite-test--entry-calls nil)
        (messages nil))
    (cl-letf (((symbol-function 'message)
               (lambda (fmt &rest args) (push (apply #'format fmt args) messages))))
      (sprite-run-batch
       :ops `((:form (push 'never sprite-test--entry-calls) :name "bad-cond"
               :when ,(lambda () (error "cond boom")))
              (:form (push 'after sprite-test--entry-calls) :name "survivor")))
      (should (equal sprite-test--entry-calls '(after)))
      (should (seq-some (lambda (m) (string-match-p "bad-cond.*cond boom" m)) messages)))))

(ert-deftest sprite-batch/run-batch-level-when-and-unless ()
  "Batch-level `:when' and `:unless' skip the entire batch and `:on-done'."
  (let ((noninteractive t)
        (ran nil)
        (done nil))
    (should (eq (sprite-run-batch
                 :ops (list (lambda () (setq ran t)))
                 :on-done (lambda () (setq done t))
                 :when nil)
                #'ignore))
    (should-not ran)
    (should-not done)
    (should (eq (sprite-run-batch
                 :ops (list (lambda () (setq ran t)))
                 :on-done (lambda () (setq done t))
                 :unless (lambda () t))
                #'ignore))
    (should-not ran)
    (should-not done)
    (sprite-run-batch
     :ops (list (lambda () (setq ran t)))
     :on-done (lambda () (setq done t))
     :when (lambda () t)
     :unless nil)
    (should ran)
    (should done)))

(ert-deftest sprite-batch/clix-init-timing-flag ()
  "The `--with-init-timing' clix flag enables `sprite' and `init' debug levels."
  (should (fboundp 'cli/init-timing))
  (should (memq 'cli/init-timing command-line-functions))
  (let ((logx-category-levels nil))
    (dlet ((argi "--with-init-timing"))
      (should (cli/init-timing)))
    (should (eq (alist-get 'sprite logx-category-levels) 'debug))
    (should (eq (alist-get 'init logx-category-levels) 'debug))))

(provide 'test-sprite-batch)
;;; test-sprite-batch.el ends here
