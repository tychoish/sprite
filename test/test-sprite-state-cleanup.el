;;; test-sprite-state-cleanup.el --- State cleanup tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Isolated filesystem tests for state setup and cleanup review.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'sprite-state)
(require 'dired)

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
