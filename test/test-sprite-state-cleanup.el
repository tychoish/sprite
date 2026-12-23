;;; test-sprite-state-cleanup.el --- State cleanup tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Isolated filesystem tests for state setup and cleanup review.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'sprite-state)
(require 'sprite-daemon)
(require 'server)
(require 'dired)

(ert-deftest sprite-daemon-server-file-refused-p-async ()
  "Non-blocking TCP probe distinguishes live, refused, and malformed files."
  (let* ((dir (make-temp-file "sprite-tcp-probe-" t))
         (srv (make-network-process :name "sprite-probe-test-srv" :server t
                                    :host 'local :service t :noquery t :family 'ipv4))
         (live-port (process-contact srv :service))
         (dead-srv (make-network-process :name "sprite-probe-dead-srv" :server t
                                         :host 'local :service t :noquery t :family 'ipv4))
         (dead-port (process-contact dead-srv :service))
         (live-file (expand-file-name "live" dir))
         (dead-file (expand-file-name "dead" dir))
         (bad-file (expand-file-name "bad" dir)))
    (delete-process dead-srv)
    (unwind-protect
        (progn
          (write-region (format "127.0.0.1:%d 1\nkey" live-port) nil live-file)
          (write-region (format "127.0.0.1:%d 1\nkey" dead-port) nil dead-file)
          (write-region "not-a-tcp-file\n" nil bad-file)
          (cl-flet ((probe (file)
                      (let ((done nil) (val nil) (deadline (+ (float-time) 3)))
                        (sprite--server-file-refused-p-async
                         file (lambda (r) (setq val r done t)) 2)
                        (while (and (not done) (< (float-time) deadline))
                          (accept-process-output nil 0.01))
                        (should done)
                        val)))
            (should-not (probe live-file))
            (should (eq t (probe dead-file)))
            (should-not (probe bad-file))))
      (when (process-live-p srv) (delete-process srv))
      (delete-directory dir t))))

(ert-deftest sprite-daemon-cleanup-stale-async-respects-dry-run-and-running ()
  "Async stale cleanup reports/deletes only non-running stale dirs and files."
  (let* ((root (file-name-as-directory (make-temp-file "sprite-async-clean-" t)))
         (user-emacs-directory root)
         (server-auth-dir (file-name-as-directory (expand-file-name "auth" root)))
         (sprite-instance-id "work")
         (sprite--registry (make-hash-table :test #'equal))
         (stale-marker (sprite-state-directory :full-name "work.1.old"))
         (stale-empty (sprite-state-directory :full-name "work.2.empty"))
         (live-dir (sprite-state-directory :full-name "work.3.live"))
         (dead-srv (make-network-process :name "sprite-clean-dead" :server t
                                         :host 'local :service t :noquery t :family 'ipv4))
         (dead-port (process-contact dead-srv :service))
         (stale-file (expand-file-name "work.1.old" server-auth-dir)))
    (delete-process dead-srv)
    (unwind-protect
        (progn
          (make-directory stale-marker t)
          (write-region "" nil (expand-file-name "DECOMMISSIONED" stale-marker))
          (make-directory stale-empty t)
          (make-directory live-dir t)
          (make-directory server-auth-dir t)
          (write-region (format "127.0.0.1:%d 1\nkey" dead-port) nil stale-file)
          (cl-letf (((symbol-function 'sprite--running-p-async)
                     (lambda (name cb &optional _timeout)
                       (funcall cb (equal name "work.3.live")))))
            (cl-flet ((run (dry)
                        (let ((done nil) (res nil) (deadline (+ (float-time) 3)))
                          (sprite-cleanup-stale-async
                           dry (lambda (r) (setq res r done t)))
                          (while (and (not done) (< (float-time) deadline))
                            (accept-process-output nil 0.01))
                          (should done)
                          res)))
              (let ((dry-res (run t)))
                (should (eq t (plist-get dry-res :dry-run)))
                (should (= 2 (length (plist-get dry-res :found))))
                (should (= 0 (length (plist-get dry-res :removed))))
                (should (equal (list stale-file) (plist-get dry-res :stale-server-files)))
                (should (file-directory-p stale-marker))
                (should (file-exists-p stale-file)))
              (let ((del-res (run nil)))
                (should-not (plist-get del-res :dry-run))
                (should (= 2 (length (plist-get del-res :removed))))
                (should-not (file-exists-p stale-marker))
                (should-not (file-exists-p stale-empty))
                (should-not (file-exists-p stale-file))
                (should (file-directory-p live-dir))))))
      (delete-directory root t))))

(ert-deftest sprite-daemon-cleanup-stale-async-continues-after-server-file-errors ()
  (let* ((dir (make-temp-file "sprite-clean-partial-" t))
         (blocked (expand-file-name "blocked" dir))
         (missing (expand-file-name "missing" dir))
         (remaining (expand-file-name "remaining" dir))
         (delete-file-original (symbol-function 'delete-file))
         callback results)
    (unwind-protect
        (progn
          (seq-do (lambda (file) (write-region "" nil file))
                  (list blocked missing remaining))
          (cl-letf (((symbol-function 'sprite--discover-state-dirs) #'ignore)
                    ((symbol-function 'sprite--stale-server-files-async)
                     (lambda (cb) (setq callback cb)))
                    ((symbol-function 'delete-file)
                     (lambda (file &optional trash)
                       (cond
                        ((equal file blocked)
                         (signal 'file-error '("Permission denied")))
                        ((and (equal file missing) (not (file-exists-p file)))
                         (signal 'file-missing '("File disappeared")))
                        (t (funcall delete-file-original file trash))))))
            (sprite-cleanup-stale-async nil (lambda (result) (push result results)))
            (should-not results)
            (delete-file missing)
            (funcall callback (list blocked missing remaining))
            (should (= (length results) 1))
            (should (file-exists-p blocked))
            (should-not (file-exists-p remaining))
            (let ((errors (plist-get (car results) :server-file-errors)))
              (should (= (length errors) 1))
              (should (equal (plist-get (car errors) :file) blocked))
              (should (string-match-p "Permission denied"
                                      (plist-get (car errors) :error))))))
      (delete-directory dir t))))

(ert-deftest sprite-state-cleanup-checks-desktop-lock-owner-and-user-suffix ()
  (let* ((directory (make-temp-file "sprite-cleanup-" t))
         (state (expand-file-name "state" directory))
         (host (car (sprite-conf-host-and-instance)))
         (owned (expand-file-name
                 (format "%s-work-desktop-12345.lock-%s" host (user-login-name))
                 state))
         (foreign (expand-file-name (concat host "-work-desktop-23456.lock") state))
         (attributes-function (symbol-function 'file-attributes)))
    (unwind-protect
        (progn
          (make-directory state t)
          (write-region "12345\n" nil owned)
          (write-region "23456" nil foreign)
          (cl-letf (((symbol-function 'process-attributes) (lambda (_) nil))
                    ((symbol-function 'file-attributes)
                     (lambda (file &optional id-format)
                       (let ((attributes (funcall attributes-function file id-format)))
                         (when (equal file foreign)
                           (setf (nth 2 attributes) (1+ (user-uid))))
                         attributes))))
            (should (equal (sprite-state-cleanup-candidates directory) (list owned)))))
      (delete-directory directory t))))

(ert-deftest sprite-state-cleanup-includes-stale-desktop-locks ()
  (let* ((directory (make-temp-file "sprite-cleanup-" t))
         (state (expand-file-name "state/nested" directory))
         (host (car (sprite-conf-host-and-instance)))
         (dead (expand-file-name (concat host "-work-desktop-12345.lock") state)))
    (unwind-protect
        (progn
          (make-directory state t)
          (dolist (entry `((,dead . "12345")
                           (,(concat host "-work-desktop-54321.lock") . "54321")
                           ("foreign-host-work-desktop-12345.lock" . "12345")
                           (,(concat host "-work-desktop-23456.lock") . "12345")
                           (,(concat host "-work-desktop-34567.lock") . "malformed")
                           (,(concat host "-work-desktop-0.lock") . "0")
                           (,(concat host "-work-desktop.el") . "desktop data")))
            (write-region (cdr entry) nil (expand-file-name (car entry) state)))
          (make-symbolic-link dead
                              (expand-file-name
                               (concat host "-work-desktop-45678.lock") state))
          (cl-letf (((symbol-function 'process-attributes)
                     (lambda (pid) (and (= pid 54321) '((comm . "emacs"))))))
            (should (equal (sprite-state-cleanup-candidates directory) (list dead)))
            (let ((buffer (sprite-state-cleanup-review directory)))
              (unwind-protect
                  (with-current-buffer buffer
                    (let ((dired-marker-char ?D))
                      (should (equal (dired-get-marked-files) (list dead)))))
                (when buffer (kill-buffer buffer)))))
          (should (file-exists-p dead)))
      (delete-directory directory t))))

(ert-deftest sprite-state-cleanup-preserves-live-foreign-and-unknown-locks ()
  (let* ((directory (make-temp-file "sprite-cleanup-" t))
         (state (expand-file-name "state/nested" directory))
         (external (make-temp-file "sprite-external-" t))
         (owner (concat (user-login-name) "@" (system-name))))
    (unwind-protect
        (progn
          (make-directory state t)
          (make-symbolic-link (concat owner ".12345")
                              (expand-file-name ".#dead" directory))
          (make-symbolic-link (concat owner ".12345:123")
                              (expand-file-name ".#dead" state))
          (make-symbolic-link (concat owner ".54321")
                              (expand-file-name ".#live" state))
          (make-symbolic-link "another-user@another-host.12345"
                              (expand-file-name ".#foreign" state))
          (make-symbolic-link "unknown"
                              (expand-file-name ".#unknown" state))
          (make-symbolic-link (concat owner ".0")
                              (expand-file-name ".#zero" state))
          (make-symbolic-link (concat owner ".invalid")
                              (expand-file-name ".#malformed" state))
          (write-region "lock" nil (expand-file-name ".#regular" state))
          (make-symbolic-link (concat owner ".12345")
                              (expand-file-name ".#external" external))
          (make-symbolic-link external (expand-file-name "linked" state))
          (write-region "data" nil (expand-file-name "history" directory))
          (cl-letf (((symbol-function 'process-attributes)
                     (lambda (pid) (and (= pid 54321) '((comm . "emacs"))))))
            (let* ((files (sprite-state-cleanup-candidates directory))
                   (buffer (sprite-state-cleanup-review directory)))
              (unwind-protect
                  (progn
                    (should (equal files
                                   (list (expand-file-name ".#dead" directory)
                                         (expand-file-name ".#dead" state))))
                    (with-current-buffer buffer
                      (let ((dired-marker-char ?D))
                        (should (equal (dired-get-marked-files) files))))
                    (dolist (file files) (should (file-symlink-p file)))
                    (should (file-exists-p (expand-file-name "history" directory))))
                (when buffer (kill-buffer buffer))))))
      (delete-directory directory t)
      (delete-directory external t))))

(ert-deftest sprite-state-cleanup-rejects-remote-directories ()
  (require 'tramp)
  (cl-letf (((symbol-function 'directory-files)
             (lambda (&rest _) (ert-fail "Unexpected directory access"))))
    (should-error (sprite-state-cleanup-candidates "/ssh:host:/tmp/")
                  :type 'user-error)))

(ert-deftest sprite-state-cleanup-skips-linked-state-directory ()
  (let ((directory (make-temp-file "sprite-cleanup-" t))
        (external (make-temp-file "sprite-external-" t)))
    (unwind-protect
        (progn
          (make-symbolic-link external (expand-file-name "state" directory))
          (make-symbolic-link (format "%s@%s.12345"
                                     (user-login-name) (system-name))
                              (expand-file-name ".#external" external))
          (cl-letf (((symbol-function 'process-attributes)
                     (lambda (&rest _) (ert-fail "Unexpected PID check"))))
            (should-not (sprite-state-cleanup-candidates directory))))
      (delete-directory directory t)
      (delete-directory external t))))

(ert-deftest sprite-state-cleanup-empty-review ()
  (let ((user-emacs-directory (make-temp-file "sprite-cleanup-" t)))
    (unwind-protect
        (progn
          (should-not (sprite-state-cleanup-candidates))
          (should-not (sprite-state-cleanup-review)))
      (delete-directory user-emacs-directory t))))

(ert-deftest sprite-state-configure-creates-mapped-parents ()
  (let ((user-emacs-directory (make-temp-file "sprite-paths-" t))
        (sprite-instance-id "test")
        (sprite-state-mappings '((sprite-state-test-path . "nested/data.eld")))
        (sprite-state-locks-enabled nil)
        (sprite-state-auto-save-enabled nil))
    (unwind-protect
        (progn
          (sprite-state-configure)
          (should (file-directory-p
                   (file-name-directory (default-value 'sprite-state-test-path)))))
      (makunbound 'sprite-state-test-path)
      (delete-directory user-emacs-directory t))))

(provide 'test-sprite-state-cleanup)
;;; test-sprite-state-cleanup.el ends here
