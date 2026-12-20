;;; test-sprite-state-ownership.el --- Tests for state layout, root propagation, and owned cleanup -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Isolated tests for directory layout resolution, spawn root propagation,
;; routed persistence paths, and owned-artifact cleanup.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'desktop)
(require 'sprite)
(require 'sprite-state)
(require 'sprite-daemon)

(defmacro sprite-ownership-test/with-env (&rest body)
  "Run BODY in an isolated temporary `user-emacs-directory' and registry."
  (declare (indent 0) (debug t))
  `(let* ((noninteractive nil)
          (tmp-home (file-name-as-directory (make-temp-file "sprite-own-" t)))
          (user-emacs-directory tmp-home)
          (default-directory tmp-home)
          (sprite-instance-id "work")
          (sprite-cli-instance-id nil)
          (sprite--system-name-cached "testhost")
          (user-login-name "alice")
          (sprite-state-layout 'directory)
          (sprite--established-instance-root nil)
          (sprite--established-state-layout nil)
          (sprite-state--established-state-root nil)
          (sprite--registry (make-hash-table :test #'equal))
          (sprite-state-mappings '((hitl-plan-directory . "hitl/")
                                   (projectile-known-projects-file . "projectile-bookmarks.eld")
                                   (projectile-frecency-file . "projectile-frecency.eld")
                                   (recentf-save-file . "recentf.el")
                                   (savehist-file . "history.el")))
          (sprite-state-locks-enabled t)
          (sprite-state-auto-save-enabled t)
          (sprite-state-desktop-enabled nil)
          (sprite-state-desktop-deferred nil)
          (sprite-state-recentf-enabled nil)
          (sprite-state-global-mode nil)
          (sprite-state--active nil)
          (sprite-state--desktop-timer nil)
          (sprite-state--last-save-time nil)
          (sprite-state--restored-file nil)
          (sprite-state--desktop-directory nil)
          (process-environment (copy-sequence process-environment)))
     (setenv sprite--instance-root-env nil)
     (setenv sprite--state-layout-env nil)
     (unwind-protect
         (progn ,@body)
       (when sprite-state--active
         (ignore-errors (sprite-state-global-mode -1)))
       (delete-directory tmp-home t))))

;;;; resolve-layout

(ert-deftest sprite-ownership/resolve-layout-flat-preserved-byte-for-byte ()
  "Flat layout returns exact legacy host-instance prefixed paths."
  (sprite-ownership-test/with-env
    (let ((sprite-state-layout 'flat))
      (should (equal (sprite-state-path "history.el")
                     (file-name-concat tmp-home "state" "testhost-work-history.el")))
      (should (equal (sprite-state-path "locks/")
                     (file-name-concat tmp-home "state" "testhost-work-locks/")))
      (should (equal (sprite-state-directory)
                     (file-name-concat tmp-home "state" "testhost-work-sprite/")))
      (should (equal (sprite-state-directory :full-name "work.0.a")
                     (file-name-concat tmp-home "state" "testhost-work-sprite" "work.0.a")))
      (should (equal (sprite-conf-state-path "DECOMMISSIONED" :full-name "work.0.a")
                     (file-name-concat tmp-home "state" "testhost-work-sprite" "work.0.a" "DECOMMISSIONED"))))))

(ert-deftest sprite-ownership/resolve-layout-host-instance-user-and-symlink-home ()
  "Directory layout separates host, controller, user suffix, and symlinked home."
  (sprite-ownership-test/with-env
    (should (equal (sprite-instance-root)
                   (file-name-concat tmp-home "state/instances/testhost/work/")))
    (should (equal (sprite-state-path "locks/")
                   (file-name-concat tmp-home "state/instances/testhost/work/state/locks/")))
    (should (equal (sprite-state-path "nested/data.eld")
                   (file-name-concat tmp-home "state/instances/testhost/work/state/nested/data.eld")))
    (let ((user-login-name "root"))
      (should (equal (sprite-instance-root)
                     (file-name-concat tmp-home "state/instances/testhost/work-root/"))))
    (let* ((real-dir (make-temp-file "sprite-real-home-" t))
           (sym-dir (file-name-as-directory
                     (make-temp-name (expand-file-name "sym-home-" temporary-file-directory)))))
      (unwind-protect
          (progn
            (make-symbolic-link real-dir (directory-file-name sym-dir))
            (let ((user-emacs-directory sym-dir))
              (should (equal (sprite-instance-root)
                             (file-name-concat sym-dir "state/instances/testhost/work-alice/")))))
        (when (file-symlink-p (directory-file-name sym-dir))
          (delete-file (directory-file-name sym-dir)))
        (delete-directory real-dir t)))))

(ert-deftest sprite-ownership/resolve-layout-rejects-invalid-names-and-traversal ()
  "Invalid instance names, relative paths, and traversals are rejected."
  (sprite-ownership-test/with-env
    (dolist (bad '("" "." ".." "../escape" "a/./b" "a/../b" "/abs/path" "/ssh:h:/tmp/x"))
      (should-error (sprite-state-path bad) :type 'user-error)
      (should-error (sprite-conf-state-path bad :full-name "work.0.a") :type 'user-error))
    (dolist (bad '("" "." ".." "a/b"))
      (should-error (sprite-state-directory :full-name bad) :type 'user-error))
    (let ((sprite-state-layout 'bogus))
      (should-error (sprite-state-path "ok.el") :type 'user-error))))

;;;; propagate-root

(ert-deftest sprite-ownership/parent-and-child-agree-and-spawn-propagates-env ()
  "Parent and child resolve identical roots; spawn restores parent environment."
  (sprite-ownership-test/with-env
    (let* ((full "work.0.worker-0")
           (expected-root (sprite-instance-root full))
           seen-env)
      (cl-letf (((symbol-function 'start-process)
                 (lambda (_name _buf _prog &rest _args)
                   (setq seen-env (list (getenv sprite--instance-root-env)
                                        (getenv sprite--state-layout-env)))
                   'fake-proc))
                ((symbol-function 'process-id) (lambda (_) 4242)))
        (let ((s (sprite--spawn full)))
          (should (equal (sprite-root-dir s) expected-root))
          (should (equal seen-env (list expected-root "directory")))
          (should-not (getenv sprite--instance-root-env))
          (should-not (getenv sprite--state-layout-env))
          (should (file-directory-p (file-name-concat expected-root "state")))
          (should (file-directory-p (file-name-concat expected-root "daemon")))
          (should (file-directory-p (file-name-concat expected-root "config"))))))
    ;; Child initialized with propagated env resolves the exact same paths.
    (let ((parent-state (let ((sprite-instance-id "work.0.worker-0"))
                          (sprite-state-path "history.el")))
          (sprite-instance-id "work.0.worker-0")
          (sprite-state-layout 'flat)) ; even before user config flips layout!
      (setenv sprite--instance-root-env (sprite-instance-root "work.0.worker-0"))
      (setenv sprite--state-layout-env "directory")
      (should (equal (sprite-state-initialize-root)
                     (list :layout 'directory
                           :root (sprite-instance-root "work.0.worker-0"))))
      ;; Idempotent repeat succeeds.
      (should (equal (sprite-state-initialize-root)
                     (list :layout 'directory
                           :root (sprite-instance-root "work.0.worker-0"))))
      ;; Changing root in-process fails.
      (should-error (sprite-state-initialize-root
                     :root (sprite-instance-root "work.1.other"))
                    :type 'user-error)
      (should (equal (sprite-state-path "history.el") parent-state)))))

(ert-deftest sprite-ownership/restart-preserves-recorded-root-and-restores-env-on-error ()
  "Restarted worker keeps its recorded root; spawn failure restores env."
  (sprite-ownership-test/with-env
    (let* ((full "work.0.custom")
           (recorded (sprite-instance-root full))
           (s (sprite--make :name full :idx 0 :parent "work"
                            :unique-name "custom" :root-dir recorded))
           seen-env)
      (sprite--registry-put s)
      ;; Even if layout flips later, recorded root is preserved on spawn.
      (let ((sprite-state-layout 'flat))
        (cl-letf (((symbol-function 'start-process)
                   (lambda (&rest _)
                     (setq seen-env (getenv sprite--instance-root-env))
                     (error "spawn failed"))))
          (should-error (sprite--spawn full))
          (should (equal seen-env recorded))
          (should-not (getenv sprite--instance-root-env)))))))

(ert-deftest sprite-ownership/child-cannot-escape-owned-config-or-root ()
  "Reject escaping SPRITE_INSTANCE_DIRECTORY and symlinked/escaping configs."
  (sprite-ownership-test/with-env
    (let ((outside (make-temp-file "sprite-outside-" t)))
      (unwind-protect
          (progn
            (should-error (sprite-state-initialize-root :root outside) :type 'user-error)
            (should-error (sprite-state-initialize-root :root "/tmp/../etc") :type 'user-error)
            (sprite-state-initialize-root)
            (let ((cfg-dir (sprite-instance-config-directory))
                  (ext-el (expand-file-name "ext.el" outside)))
              (make-directory cfg-dir t)
              (write-region "(setq sprite-ownership--escaped t)" nil ext-el)
              (make-symbolic-link ext-el (expand-file-name "link.el" cfg-dir))
              (should-error (sprite-state-load-owned-config "link.el") :type 'user-error)
              (should-error (sprite-state-load-owned-config "../state/evil.el") :type 'user-error)
              (write-region "(provide 'ok-owned)" nil (expand-file-name "ok.el" cfg-dir))
              (should (sprite-state-load-owned-config "ok.el"))
              (should (featurep 'ok-owned))
              (unload-feature 'ok-owned t)))
        (delete-directory outside t)))))

;;;; route-state

(ert-deftest sprite-ownership/route-state-maps-all-consumers-and-desktop ()
  "Mappings, custom-file, locks, backups, and desktop route under owned state/."
  (sprite-ownership-test/with-env
    (let ((sprite-instance-id "work.0.worker-0")
          (sprite-state-desktop-enabled t)
          (sprite-state-desktop-restore-style 'eager)
          (lock-file-name-transforms nil)
          (auto-save-file-name-transforms nil)
          (backup-directory-alist nil)
          (custom-file nil)
          (desktop-base-file-name nil)
          (desktop-base-lock-name nil)
          (desktop-path nil)
          (expected-state (sprite-instance-state-directory "work.0.worker-0"))
          hitl-plan-directory
          projectile-known-projects-file
          projectile-frecency-file
          recentf-save-file
          savehist-file)
      (sprite-state-initialize-root)
      (sprite-state-configure)
      (sprite-state-set-up-custom-file)
      (dolist (var '(hitl-plan-directory projectile-known-projects-file
                     projectile-frecency-file recentf-save-file savehist-file
                     custom-file))
        (let* ((val (default-value var))
               (base (file-name-nondirectory (directory-file-name val))))
          (should (string-prefix-p expected-state (expand-file-name val)))
          (should-not (file-exists-p (expand-file-name base tmp-home)))))
      (should (= #o700 (file-modes (sprite-state-path "locks/"))))
      (should (= #o700 (file-modes (sprite-state-path "backup/"))))
      (should-not (featurep 'projectile))
      (should-not (featurep 'hitl))
      ;; Desktop uses resolved basenames and does not fall back to user-emacs-directory.
      (let ((fallback (expand-file-name "desktop.el" tmp-home)))
        (write-region "(error \"fallback desktop read\")" nil fallback)
        (let ((sprite-state-global-mode t))
          (cl-letf (((symbol-function 'run-with-idle-timer) (lambda (&rest _) 'fake-timer))
                    ((symbol-function 'cancel-timer) #'ignore))
            (sprite-state-start-desktop)
            (should (equal desktop-base-file-name "desktop.el"))
            (should (equal desktop-base-lock-name (format "desktop-%d.lock" (emacs-pid))))
            (should (equal desktop-path (list expected-state)))
            (when (timerp sprite-state--desktop-timer)
              (cancel-timer sprite-state--desktop-timer))
            (setq sprite-state--desktop-timer nil))))
      ;; Stale PID lock inside directory-mode state/ is flagged by cleanup review.
      (let ((stale-lock (expand-file-name "desktop-999991.lock" expected-state)))
        (write-region "999991\n" nil stale-lock)
        (cl-letf (((symbol-function 'process-attributes) (lambda (_) nil)))
          (should (equal (sprite-state-cleanup-candidates tmp-home)
                         (list stale-lock))))))))

;;;; review-owned-cleanup

(ert-deftest sprite-ownership/wipe-preview-siblings-dry-run-and-stale-check ()
  "Wipe respects same-prefix siblings, dry-run nonmutation, and stale previews."
  (sprite-ownership-test/with-env
    (let* ((target "work.0.worker")
           (sib1 "work.1.worker-1")
           (sib2 "work.2.worker-10"))
      (dolist (full (list target sib1 sib2))
        (sprite--registry-put (sprite--make :name full :idx 0 :parent "work"
                                            :unique-name full
                                            :root-dir (sprite-instance-root full)))
        (sprite--ensure-state-dir full)
        (let ((sprite-instance-id full)
              (sprite--established-instance-root nil)
              (sprite--established-state-layout nil)
              (sprite-state--established-state-root nil))
          (sprite-state-configure)
          (sprite-state-set-up-custom-file)
          (write-region "data" nil (sprite-state-path "history.el"))
          (write-region "(setq x 1)" nil (sprite-instance-config-file "gen.el"))))
      (sprite--write-decommissioned-file target)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (let ((preview (sprite-wipe target :dry-run t)))
          (should (plist-get preview :eligible-p))
          (should (member (expand-file-name "history.el" (sprite-instance-state-directory target))
                          (plist-get preview :state-paths)))
          (should (member (expand-file-name "gen.el" (sprite-instance-config-directory target))
                          (plist-get preview :config-paths)))
          ;; Dry-run did not mutate anything.
          (should (file-exists-p (sprite-instance-root target)))
          ;; Stale preview check rejects if an unknown file appears before execution.
          (write-region "stray" nil (file-name-concat (sprite-instance-root target) "extra"))
          (should-error (sprite-wipe target :preview preview) :type 'user-error)
          (delete-file (file-name-concat (sprite-instance-root target) "extra"))
          ;; Valid execution removes target state+config+daemon and keeps siblings intact.
          (let ((res (sprite-wipe target :report t)))
            (should (eq (plist-get res :status) 'ok))
            (should-not (file-exists-p (sprite-instance-root target)))
            (should (file-exists-p (sprite-instance-root sib1)))
            (should (file-exists-p (sprite-instance-root sib2)))))))))

(ert-deftest sprite-ownership/wipe-preserves-symlinks-unknowns-and-handles-partial-failure ()
  "Symlinks, unknown artifacts, changed manifests, and partial delete errors are safe."
  (sprite-ownership-test/with-env
    (let* ((full "work.0.edge")
           (external (make-temp-file "sprite-ext-" t))
           (ext-file (expand-file-name "keep.txt" external))
           (shared-init (expand-file-name "init.el" tmp-home)))
      (unwind-protect
          (progn
            (write-region "shared" nil shared-init)
            (write-region "keep" nil ext-file)
            (sprite--registry-put (sprite--make :name full :idx 0 :parent "work"
                                                :unique-name "edge"
                                                :root-dir (sprite-instance-root full)))
            (sprite--ensure-state-dir full)
            (let ((sprite-instance-id full)
                  (sprite--established-instance-root nil)
                  (sprite--established-state-layout nil)
                  (sprite-state--established-state-root nil))
              (sprite-state-configure)
              (write-region "old" nil (sprite-state-path "history.el")))
            ;; Changed mapping manifest later removes history.el; still tracked in manifest!
            (let ((sprite-state-mappings '((recentf-save-file . "recentf.el"))))
              (let ((sprite-instance-id full)
                    (sprite--established-instance-root nil)
                    (sprite--established-state-layout nil)
                    (sprite-state--established-state-root nil))
                (sprite-state-configure)))
            ;; Add directory symlink inside state/ and unknown top-level artifact in root.
            (make-symbolic-link external (file-name-concat (sprite-instance-state-directory full) "ext-link"))
            (write-region "keep-unknown" nil (file-name-concat (sprite-instance-root full) "user-notes.org"))
            (sprite--write-decommissioned-file full)
            (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil)))
              (let ((res (sprite-wipe full :report t)))
                (should (eq (plist-get res :status) 'partial))
                (should (plist-get res :symlinks))
                (should (plist-get res :unknown))
                (should (plist-get res :registry-retained))
                (should (file-exists-p ext-file))
                (should (file-exists-p (file-name-concat (sprite-instance-root full) "user-notes.org")))
                (should (file-exists-p shared-init))
                (should (sprite--decommissioned-p full))))
            ;; Clean symlink/unknown and test interrupted deletion failure.
            (delete-file (file-name-concat (sprite-instance-state-directory full) "ext-link"))
            (delete-file (file-name-concat (sprite-instance-root full) "user-notes.org"))
            (write-region "failme" nil (file-name-concat (sprite-instance-state-directory full) "fail.el"))
            (let ((orig-delete (symbol-function 'delete-file)))
              (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                        ((symbol-function 'delete-file)
                         (lambda (f &rest args)
                           (if (string-suffix-p "fail.el" f)
                               (error "Simulated I/O failure")
                             (apply orig-delete f args)))))
                (let ((res (sprite-wipe full :report t)))
                  (should (eq (plist-get res :status) 'partial))
                  (should (plist-get res :failed))
                  (should (sprite--decommissioned-p full))
                  (should (sprite--registry-get full))))))
        (delete-directory external t)))))

(provide 'test-sprite-state-ownership)
;;; test-sprite-state-ownership.el ends here
