;;; test-sprite-hitl.el --- Tests for metadata audit and optional sprite-hitl -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Tests covering `sprite-metadata-audit', `sprite-metadata-audit-async',
;; `sprite-hitl-clean-plan' fallback when `hitl-plan' is absent, mocked
;; `hitl-plan' registration/execution, and optional live `hitl-plan'
;; integration when installed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'sprite)
(require 'sprite-state)
(require 'sprite-daemon)
(require 'sprite-hitl)

(defmacro sprite-hitl-test/with-fixture (&rest body)
  "Run BODY against a fixture state directory containing flat and dir metadata."
  (declare (indent 0) (debug t))
  `(let* ((tmp-home (file-name-as-directory (make-temp-file "sprite-hitl-" t)))
          (user-emacs-directory tmp-home)
          (sprite-instance-id "work")
          (sprite--system-name-cached "testhost")
          (user-login-name "alice")
          (sprite-state-layout 'flat)
          (sprite-directory-style 'state-grouped)
          (sprite--established-instance-root nil)
          (sprite--established-state-layout nil)
          (sprite--established-lifecycle nil)
          (sprite--registry (make-hash-table :test #'equal))
          (server-auth-dir (file-name-as-directory (expand-file-name "server" tmp-home)))
          (state-dir (file-name-concat tmp-home "state")))
     (make-directory state-dir t)
     (make-directory server-auth-dir t)
     (unwind-protect
         (progn ,@body)
       (delete-directory tmp-home t))))

(ert-deftest sprite-hitl-test/metadata-audit-groups-protects-and-isolates-unknowns ()
  "Audit groups flat allowlisted files, protects live/bespoke, isolates unknowns/symlinks."
  (sprite-hitl-test/with-fixture
    (let* ((old-hist (file-name-concat state-dir "testhost-work.2.old-history.el"))
           (old-unk (file-name-concat state-dir "testhost-work.2.old-customfoo.bar"))
           (sib-hist (file-name-concat state-dir "testhost-work.2.old2-history.el"))
           (besp-hist (file-name-concat state-dir "testhost-work.3.agent-history.el"))
           (live-hist (file-name-concat state-dir "testhost-work.4.live-history.el"))
           (link-target (make-temp-file "sprite-sym-target-"))
           (old-link (file-name-concat state-dir "testhost-work.2.old-recentf.el"))
           (marker-dir (file-name-concat state-dir "testhost-work-sprite/work.2.old")))
      (unwind-protect
          (progn
            (write-region "h" nil old-hist)
            (write-region "u" nil old-unk)
            (write-region "s" nil sib-hist)
            (write-region "b" nil besp-hist)
            (write-region "l" nil live-hist)
            (make-symbolic-link link-target old-link)
            (make-directory marker-dir t)
            (sprite--registry-put (sprite--make :name "work.3.agent" :idx 3
                                                :parent "work" :unique-name "agent"
                                                :lifecycle 'bespoke :tags '(dedicated)))
            (cl-letf (((symbol-function 'sprite--running-p)
                       (lambda (n) (equal n "work.4.live"))))
              (let* ((items (sprite-metadata-audit tmp-home :server-dir server-auth-dir))
                     (old-grp (seq-find (lambda (it)
                                          (equal (plist-get it :id) "flat-group:work.2.old"))
                                        items))
                     (sib-grp (seq-find (lambda (it)
                                          (equal (plist-get it :id) "flat-group:work.2.old2"))
                                        items))
                     (besp-grp (seq-find (lambda (it)
                                           (equal (plist-get it :id) "flat-group:work.3.agent"))
                                         items))
                     (live-grp (seq-find (lambda (it)
                                           (equal (plist-get it :id) "flat-group:work.4.live"))
                                         items))
                     (legacy-dir (seq-find (lambda (it)
                                             (equal (plist-get it :kind) 'legacy-marker-dir))
                                           items)))
                (should old-grp)
                (should-not (plist-get old-grp :protected))
                (should (equal (plist-get old-grp :paths) (list old-hist)))
                (should (equal (plist-get old-grp :unknown) (list old-unk)))
                (should (equal (plist-get old-grp :symlinks) (list old-link)))
                ;; Sibling prefix is grouped separately.
                (should sib-grp)
                (should (equal (plist-get sib-grp :paths) (list sib-hist)))
                ;; Bespoke and live are protected.
                (should (plist-get besp-grp :protected))
                (should (plist-get live-grp :protected))
                ;; Legacy marker dir discovered separately.
                (should legacy-dir))))
        (delete-file link-target)))))

(ert-deftest sprite-hitl-test/metadata-audit-async-finds-refused-server-file ()
  "Async audit detects refused TCP server files without blocking."
  (sprite-hitl-test/with-fixture
    (let* ((dead-srv (make-network-process :name "sprite-audit-dead" :server t
                                           :host 'local :service t :noquery t :family 'ipv4))
           (dead-port (process-contact dead-srv :service))
           (stale-file (expand-file-name "work.9.gone" server-auth-dir))
           (done nil)
           (result nil))
      (delete-process dead-srv)
      (write-region (format "127.0.0.1:%d 1\nkey" dead-port) nil stale-file)
      (cl-letf (((symbol-function 'sprite--running-p-async)
                 (lambda (_ cb &optional _t) (funcall cb nil))))
        (sprite-metadata-audit-async
         (lambda (items) (setq result items done t))
         tmp-home :server-dir server-auth-dir)
        (let ((deadline (+ (float-time) 3)))
          (while (and (not done) (< (float-time) deadline))
            (accept-process-output nil 0.01)))
        (should done)
        (should (seq-some (lambda (it)
                            (and (eq (plist-get it :kind) 'server-file)
                                 (equal (plist-get it :paths) (list stale-file))))
                          result))))))

(ert-deftest sprite-hitl-test/fallback-when-hitl-unavailable ()
  "Falls back to `sprite-state-cleanup-review' when `hitl-plan' is absent."
  (sprite-hitl-test/with-fixture
    (let ((fallback-called nil))
      (cl-letf (((symbol-function 'sprite-hitl-register-domain) (lambda () nil))
                ((symbol-function 'sprite-state-cleanup-review)
                 (lambda (_dir) (setq fallback-called t) 'fake-dired)))
        (should (eq 'fake-dired (sprite-hitl-clean-plan tmp-home)))
        (should fallback-called)))))

(ert-deftest sprite-hitl-test/mocked-domain-and-apply-clean ()
  "Register domain, collect steps with decide for unknowns, and execute safely."
  (sprite-hitl-test/with-fixture
    (let* ((stale-file (file-name-concat state-dir "testhost-work.2.old-history.el"))
           (unk-file (file-name-concat state-dir "testhost-work.2.old-stray.xyz"))
           (registered-domain nil)
           (registered-op nil)
           (reviewed nil))
      (write-region "h" nil stale-file)
      (write-region "u" nil unk-file)
      (cl-letf (((symbol-function 'sprite-hitl--load-optional-hitl) (lambda () t))
                ((symbol-function 'hitl-plan-get-domain) (lambda (_) nil))
                ((symbol-function 'hitl-plan-register-domain)
                 (lambda (name &rest _) (setq registered-domain name)))
                ((symbol-function 'hitl-plan-register-op)
                 (lambda (dom op &rest _) (setq registered-op (list dom op))))
                ((symbol-function 'hitl-plan-create)
                 (lambda (&rest args) (cons 'fake-plan args)))
                ((symbol-function 'hitl-plan-review)
                 (lambda (plan &optional _) (setq reviewed plan)))
                ((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (should (sprite-hitl-register-domain))
        (should (eq registered-domain 'sprite-clean))
        (should (equal registered-op '(sprite-clean clean)))
        ;; Collector wraps unknown-bearing group with a `decide' step first.
        (let* ((collected (sprite-hitl-clean-collect tmp-home))
               (steps (plist-get collected :steps)))
          (should (seq-some (lambda (st) (eq (plist-get st :op) 'decide)) steps))
          (should (seq-some (lambda (st) (eq (plist-get st :op) 'clean)) steps)))
        ;; Apply deletes clean flat-group without unknown files.
        (delete-file unk-file)
        (dlet ((hitl-plan-current-target
                (list :id "flat-group:work.2.old"
                      :kind 'flat-group
                      :name "work.2.old"
                      :paths (list stale-file)
                      :unknown nil
                      :protected nil)))
          (sprite-hitl--apply-clean)
          (should-not (file-exists-p stale-file)))
        (ignore reviewed)))))

(ert-deftest sprite-hitl-test/optional-live-hitl-plan-integration ()
  "Integration test when `hitl-plan' is installed on `load-path'."
  (skip-unless (locate-library "hitl-plan"))
  (sprite-hitl-test/with-fixture
    (let ((stale-file (file-name-concat state-dir "testhost-work.8.stale-history.el")))
      (write-region "h" nil stale-file)
      (should (sprite-hitl-register-domain))
      (should (hitl-plan-get-domain 'sprite-clean)))))

(provide 'test-sprite-hitl)
;;; test-sprite-hitl.el ends here
