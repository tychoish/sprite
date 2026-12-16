;;; test-sprite-state-site-conf.el --- Site configuration tests -*- lexical-binding: t; -*-

;;; Commentary:
;; Isolated tests for directory and named site configuration loading.

;;; Code:

(require 'ert)
(require 'seq)
(require 'sprite-state)

(defvar sprite-state-site-conf-test-loaded nil)

(defmacro sprite-state-site-conf-test--with-directory (&rest body)
  "Run BODY with temporary configuration files and isolated features."
  (declare (indent 0) (debug t))
  `(let* ((user-emacs-directory (make-temp-file "sprite-site-conf-" t))
          (default-directory user-emacs-directory)
          (load-path (copy-sequence load-path))
          (sprite-state-site-conf-test-loaded nil))
     (unwind-protect
         (progn
           (make-directory "user")
           (seq-do
            (lambda (name)
              (with-temp-file (expand-file-name (format "%s.el" name) "user")
                (insert (format
                         "(push '%s sprite-state-site-conf-test-loaded)\n(provide '%s)\n"
                         name name))))
            '(sprite-site-alpha sprite-site-beta))
           ,@body)
       (seq-do (lambda (feature)
                 (when (featurep feature)
                   (unload-feature feature t)))
               '(site sprite-site-alpha sprite-site-beta))
       (delete-directory user-emacs-directory t))))

(ert-deftest sprite-state/site-conf-directory-default-and-require-once ()
  (sprite-state-site-conf-test--with-directory
    (with-temp-file "user/ignored.txt" (insert "not Lisp"))
    (sprite-state-load-site-conf-from-directory)
    (should (equal sprite-state-site-conf-test-loaded
                   '(sprite-site-beta sprite-site-alpha)))
    (should (member (expand-file-name "user") load-path))
    (sprite-state-load-site-conf-from-directory)
    (should (= (length sprite-state-site-conf-test-loaded) 2))))

(ert-deftest sprite-state/site-conf-directory-explicit ()
  (sprite-state-site-conf-test--with-directory
    (rename-file "user" "site")
    (make-directory "working")
    (let ((default-directory (expand-file-name "working/")))
      (sprite-state-load-site-conf-from-directory "../site"))
    (should (equal sprite-state-site-conf-test-loaded
                   '(sprite-site-beta sprite-site-alpha)))))

(ert-deftest sprite-state/site-conf-named-default-and-require-once ()
  (sprite-state-site-conf-test--with-directory
    (should (eq (sprite-state-load-site-conf :name "sprite-site-beta")
                'sprite-site-beta))
    (sprite-state-load-site-conf :name "sprite-site-beta")
    (should (equal sprite-state-site-conf-test-loaded '(sprite-site-beta)))))

(ert-deftest sprite-state/site-conf-named-explicit-directory ()
  (sprite-state-site-conf-test--with-directory
    (rename-file "user" "site")
    (sprite-state-load-site-conf :name "sprite-site-alpha" :directory "site")
    (should (equal sprite-state-site-conf-test-loaded '(sprite-site-alpha)))
    (should (member (expand-file-name "site") load-path))))

(ert-deftest sprite-state/site-conf-root-site-precedence ()
  (sprite-state-site-conf-test--with-directory
    (with-temp-file "site.el"
      (insert "(push 'root-site sprite-state-site-conf-test-loaded)\n(provide 'site)\n"))
    (with-temp-file "user/site.el"
      (insert "(push 'user-site sprite-state-site-conf-test-loaded)\n(provide 'site)\n"))
    (should (eq (sprite-state-load-site-conf-from-directory) 'site))
    (should (equal sprite-state-site-conf-test-loaded '(root-site)))
    (should-not (member (expand-file-name "user") load-path))
    (should-not (member (expand-file-name user-emacs-directory) load-path))))

(ert-deftest sprite-state/site-conf-user-site-precedence ()
  (sprite-state-site-conf-test--with-directory
    (with-temp-file "user/site.el"
      (insert "(push 'user-site sprite-state-site-conf-test-loaded)\n(provide 'site)\n"))
    (should (eq (sprite-state-load-site-conf-from-directory) 'site))
    (should (equal sprite-state-site-conf-test-loaded '(user-site)))
    (should (member (expand-file-name "user") load-path))
    ;; Calling again does not re-load `site' once provided.
    (sprite-state-load-site-conf-from-directory)
    (should (equal sprite-state-site-conf-test-loaded '(user-site)))))

(ert-deftest sprite-state/site-conf-missing-default-user-dir-is-noop ()
  (sprite-state-site-conf-test--with-directory
    (delete-directory "user" t)
    (should-not (sprite-state-load-site-conf-from-directory))
    (should-not sprite-state-site-conf-test-loaded)))

(ert-deftest sprite-state/site-conf-errors-are-visible ()
  (sprite-state-site-conf-test--with-directory
    (should-error (sprite-state-load-site-conf :name "missing")
                  :type 'file-missing)
    (should-error (sprite-state-load-site-conf-from-directory "missing")
                  :type 'file-missing)
    (with-temp-file "user/sprite-site-broken.el" (insert "nil"))
    (should-error (sprite-state-load-site-conf :name "sprite-site-broken"))
    (should-error (sprite-state-load-site-conf) :type 'user-error)))

(provide 'test-sprite-state-site-conf)
;;; test-sprite-state-site-conf.el ends here
