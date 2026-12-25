;;; test-sprite-lifecycle.el --- Tests for lifecycle classes, directory styles, numbering, and reaping -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Comprehensive isolated tests for `ephemeral', `pool', and `bespoke'
;; lifecycles, `sprite-directory-style' presets, per-name generation
;; numbering, ephemeral persistence suppression, and `sprite-wipe-owned'.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'map)
(require 'sprite)
(require 'sprite-state)
(require 'sprite-daemon)
(require 'sprite-pool)

(defmacro sprite-lc-test/with-env (&rest body)
  "Run BODY in an isolated temp `user-emacs-directory' and registry."
  (declare (indent 0) (debug t))
  `(let* ((tmp-home (file-name-as-directory (make-temp-file "sprite-lc-" t)))
          (user-emacs-directory tmp-home)
          (default-directory tmp-home)
          (sprite-instance-id "work")
          (sprite-cli-instance-id nil)
          (sprite--system-name-cached "testhost")
          (user-login-name "alice")
          (sprite-state-layout 'flat)
          (sprite-directory-style 'state-grouped)
          (sprite--established-instance-root nil)
          (sprite--established-state-layout nil)
          (sprite--established-lifecycle nil)
          (sprite-state--established-state-root nil)
          (sprite--registry (make-hash-table :test #'equal))
          (sprite--start-reservations (make-hash-table :test #'equal))
          (server-auth-dir (file-name-as-directory (expand-file-name "server" tmp-home)))
          (server-socket-dir (file-name-as-directory (expand-file-name "sock" tmp-home)))
          (process-environment (copy-sequence process-environment)))
     (setenv sprite--instance-root-env nil)
     (setenv sprite--state-layout-env nil)
     (setenv sprite--lifecycle-env nil)
     (unwind-protect
         (progn ,@body)
       (sprite-pool--stop-timers)
       (delete-directory tmp-home t))))

;;;; Lifecycle classification, persistence, and conflicts

(ert-deftest sprite-lc/resolve-inference-and-conflicts ()
  "Lifecycle infers from tags/startup and rejects conflicting combinations."
  (should (eq 'ephemeral (sprite--resolve-lifecycle 'ephemeral nil nil)))
  (should (eq 'ephemeral (sprite--resolve-lifecycle nil '(ephemeral) nil)))
  (should (eq 'pool (sprite--resolve-lifecycle nil '(pool) nil)))
  (should (eq 'pool (sprite--resolve-lifecycle nil '(fleet) nil)))
  (should (eq 'pool (sprite--resolve-lifecycle nil '(future) nil)))
  (should (eq 'bespoke (sprite--resolve-lifecycle nil '(dedicated) nil)))
  (should (eq 'bespoke (sprite--resolve-lifecycle nil '(interactive) nil)))
  (should (eq 'bespoke (sprite--resolve-lifecycle nil '(agentic) nil)))
  (should (eq 'bespoke (sprite--resolve-lifecycle nil nil 'sync)))
  (should (null (sprite--resolve-lifecycle nil nil nil)))
  ;; Conflicts signal user-error.
  (should-error (sprite--resolve-lifecycle 'ephemeral '(dedicated) nil) :type 'user-error)
  (should-error (sprite--resolve-lifecycle nil '(ephemeral agentic) nil) :type 'user-error)
  (should-error (sprite--resolve-lifecycle 'ephemeral nil 'idle) :type 'user-error)
  (should-error (sprite--normalize-lifecycle 'bogus) :type 'user-error))

(ert-deftest sprite-lc/persistence-roundtrip-and-pool-exclusion ()
  "Lifecycle round-trips via savehist and LIFECYCLE file; ephemeral excluded from pool."
  (sprite-lc-test/with-env
    (let* ((eph (sprite--make :name "work.0.tmp" :idx 0 :parent "work"
                              :unique-name "tmp" :lifecycle 'ephemeral
                              :root-dir (sprite-instance-root "work.0.tmp" 'ephemeral)))
           (pool (sprite--make :name "work.0.worker" :idx 0 :parent "work"
                               :unique-name "worker" :lifecycle 'pool :tags '(pool)
                               :root-dir (sprite-instance-root "work.0.worker" 'pool)))
           (besp (sprite--make :name "work.0.agent" :idx 0 :parent "work"
                               :unique-name "agent" :lifecycle 'bespoke
                               :tags '(dedicated))))
      (sprite--registry-put eph)
      (sprite--registry-put pool)
      (sprite--registry-put besp)
      (sprite--ensure-state-dir "work.0.tmp")
      (should (sprite-ephemeral-p eph))
      (should-not (sprite-pool-eligible-p eph))
      (should (sprite-pool-eligible-p pool))
      (should-not (sprite-pool-eligible-p besp))
      (should (sprite-bespoke-p besp))
      ;; LIFECYCLE disk file round-trip.
      (let ((discovered (sprite--make-from-state-dir "work.0.tmp")))
        (should (eq 'ephemeral (sprite-effective-lifecycle discovered))))
      ;; Savehist round-trip.
      (sprite--registry-serialize)
      (setq sprite--registry (make-hash-table :test #'equal))
      (sprite--registry-deserialize)
      (should (eq 'ephemeral (sprite-lifecycle (sprite--registry-get "work.0.tmp"))))
      (should (eq 'pool (sprite-lifecycle (sprite--registry-get "work.0.worker"))))
      (should (eq 'bespoke (sprite-lifecycle (sprite--registry-get "work.0.agent"))))
      ;; sprite-define rejects ephemeral.
      (should-error (sprite-define :unique-name "bad" :lifecycle 'ephemeral)
                    :type 'user-error))))

;;;; Directory style presets and cross-style discovery

(ert-deftest sprite-lc/directory-style-presets-and-containment ()
  "All `sprite-directory-style' presets isolate ephemeral/pool under flat layout."
  (sprite-lc-test/with-env
    (let ((cases
           `((state-grouped ephemeral
                            ,(file-name-concat tmp-home "state/testhost-work-sprites-ephemeral/work.0.wt-foo/"))
             (state-grouped pool
                            ,(file-name-concat tmp-home "state/testhost-work-sprites-pool/work.0.wt-foo/"))
             (sprites-flat ephemeral
                           ,(file-name-concat tmp-home "sprites/testhost-work-ephemeral-work.0.wt-foo/"))
             (sprites-flat pool
                           ,(file-name-concat tmp-home "sprites/testhost-work-pool-work.0.wt-foo/"))
             (state-sprites-tree ephemeral
                                 ,(file-name-concat tmp-home "state/sprites/ephemeral/testhost-work/work.0.wt-foo/"))
             (state-sprites-tree pool
                                 ,(file-name-concat tmp-home "state/sprites/pool/testhost-work/work.0.wt-foo/"))
             (instances ephemeral
                        ,(file-name-concat tmp-home "state/instances/testhost/work/workers/work.0.wt-foo/")))))
      (dolist (c cases)
        (pcase-let ((`(,style ,lc ,expected) c))
          (let ((sprite-directory-style style))
            (should (equal (sprite-instance-root "work.0.wt-foo" lc) expected))
            (make-directory (file-name-concat expected "daemon") t)))))
    ;; Cross-style discovery sees the hyphenated worker across all styles.
    (let ((roots (sprite--discover-worker-roots "testhost" "work")))
      (should (>= (length roots) 4))
      (should (seq-some (lambda (r)
                          (and (equal (plist-get r :name) "work.0.wt-foo")
                               (eq (plist-get r :style) 'sprites-flat)
                               (eq (plist-get r :lifecycle) 'ephemeral)))
                        roots)))
    ;; Custom resolver function inside state root works; escaping root is rejected.
    (let ((sprite-directory-style
           (lambda (host parent-seg lc full)
             (file-name-concat (sprite-state-root)
                               (format "custom-%s-%s-%s" host parent-seg lc)
                               full))))
      (should (equal (sprite-instance-root "work.0.x" 'ephemeral)
                     (file-name-concat tmp-home "state/custom-testhost-work-ephemeral/work.0.x/"))))
    (let ((outside (make-temp-file "sprite-escape-" t)))
      (unwind-protect
          (let ((sprite-directory-style
                 (lambda (_host _parent _lc full)
                   (file-name-concat outside full))))
            (should-error (sprite-instance-root "work.0.x" 'ephemeral) :type 'user-error))
        (delete-directory outside t)))))

(ert-deftest sprite-lc/ephemeral-child-suppresses-heavy-persistence ()
  "Inside an ephemeral child, savehist, recentf, and desktop do not start."
  (sprite-lc-test/with-env
    (let ((noninteractive nil)
          (sprite-instance-id "work.0.ephem")
          (sprite-state-desktop-enabled t)
          (sprite-state-recentf-enabled t)
          (sprite-state-recentf-deferred nil)
          (sprite-state-global-mode nil)
          (sprite-state--active nil)
          (sprite-state--owned-modes nil)
          (sprite-state--desktop-timer nil)
          (sprite-state-mappings '((savehist-file . "history.el")
                                   (recentf-save-file . "recentf.el")))
          (sprite-state-locks-enabled nil)
          (sprite-state-auto-save-enabled nil)
          (started nil))
      (setenv sprite--lifecycle-env "ephemeral")
      (setenv sprite--instance-root-env (sprite-instance-root "work.0.ephem" 'ephemeral))
      (unwind-protect
          (cl-letf (((symbol-function 'sprite-state--start-mode)
                     (lambda (_feat mode) (push mode started)))
                    ((symbol-function 'sprite-state-start-desktop)
                     (lambda () (push 'desktop-attempted started))))
            (sprite-state-global-mode 1)
            (should-not (memq 'savehist-mode started))
            (should-not (memq 'recentf-mode started))
            (should-not (file-exists-p (expand-file-name "history.el" tmp-home)))
            (should-not (file-exists-p (expand-file-name "desktop.el" tmp-home))))
        (when sprite-state--active
          (ignore-errors (sprite-state-global-mode -1)))))))

;;;; Per-name generation numbering and clean pool IDs

(ert-deftest sprite-lc/per-name-idx-and-tombstones ()
  "Indices are scoped to (parent, unique-name) across registry and disk tombstones."
  (sprite-lc-test/with-env
    (let ((w0 (sprite--make :name "work.0.alpha" :idx 0 :parent "work"
                            :unique-name "alpha" :lifecycle 'pool
                            :root-dir (sprite-instance-root "work.0.alpha" 'pool)))
          (b0 (sprite--make :name "work.0.beta" :idx 0 :parent "work"
                            :unique-name "beta" :lifecycle 'pool)))
      (sprite--registry-put w0)
      (sprite--registry-put b0)
      (sprite--ensure-state-dir "work.0.alpha")
      ;; Decommissioned tombstone on alpha still reserves idx 0 for alpha!
      (sprite--write-decommissioned-file "work.0.alpha")
      (should (= 1 (sprite--next-idx "work" "alpha")))
      (should (= 1 (sprite--next-idx "work" "beta")))
      ;; Unrelated unique-name starts cleanly at 0.
      (should (= 0 (sprite--next-idx "work" "gamma")))
      ;; 1-arg compatibility still works.
      (should (integerp (sprite--next-idx "work"))))))

(ert-deftest sprite-lc/pool-worker-names-and-legacy-recovery ()
  "Pool allocates clean `work.<idx>.worker' and still recovers legacy `worker-0'."
  (sprite-lc-test/with-env
    (let ((w1 (sprite-pool--allocate-fresh-worker 0))
          (w2 (sprite-pool--allocate-fresh-worker 1)))
      (should (equal (sprite-name w1) "work.0.worker"))
      (should (equal (sprite-name w2) "work.1.worker"))
      (should (eq 'pool (sprite-lifecycle w1)))
      (should (eq 'pool (sprite-lifecycle w2))))
    ;; sprite--next-worker-name checks across all indices of parent.
    (sprite--registry-put (sprite--make :name "work.17.worker-0" :idx 17
                                        :parent "work" :unique-name "worker-0"))
    (should (equal "worker-1" (sprite--next-worker-name "work" 26 0)))))

;;;; sprite-wipe-owned and automatic ephemeral reaping

(ert-deftest sprite-lc/wipe-owned-flat-and-ephemeral-auto-reap ()
  "Flat wipe removes only exact allowlisted suffixes; ephemeral auto-wipes on stop/stale."
  (sprite-lc-test/with-env
    ;; 1. Flat exact-suffix safety.
    (let* ((state-dir (file-name-concat tmp-home "state"))
           (hist (file-name-concat state-dir "testhost-work.5.old-history.el"))
           (locks (file-name-concat state-dir "testhost-work.5.old-locks"))
           (dlock (file-name-concat state-dir "testhost-work.5.old-desktop-1234.lock"))
           (unknown (file-name-concat state-dir "testhost-work.5.old-mystery.dat"))
           (sibling (file-name-concat state-dir "testhost-work.5.old2-history.el")))
      (make-directory state-dir t)
      (make-directory locks t)
      (write-region "x" nil hist)
      (write-region "1234\n" nil dlock)
      (write-region "keep" nil unknown)
      (write-region "sib" nil sibling)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (let ((res (sprite-wipe-owned "work.5.old" :report t :allow-non-decommissioned t)))
          (should (eq 'partial (plist-get res :status)))
          (should-not (file-exists-p hist))
          (should-not (file-exists-p locks))
          (should-not (file-exists-p dlock))
          (should (file-exists-p unknown))
          (should (file-exists-p sibling)))))
    ;; 2. Ephemeral auto-wipe on sprite-stop and cleanup-stale.
    (let* ((full "work.0.ephem")
           (root (sprite-instance-root full 'ephemeral))
           (s (sprite--make :name full :idx 0 :parent "work"
                            :unique-name "ephem" :lifecycle 'ephemeral
                            :root-dir root)))
      (sprite--registry-put s)
      (sprite--ensure-state-dir full)
      (write-region "scratch" nil (file-name-concat root "state/tmp.el"))
      (cl-letf (((symbol-function 'sprite--call-and-read) (lambda (&rest _) nil))
                ((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (sprite-stop full)
        (should-not (file-exists-p root))
        (should-not (sprite--registry-get full))))
    ;; 3. Reap dead ephemeral via sprite-cleanup-stale while keeping pool.
    (let* ((eph "work.1.ephem")
           (eph-root (sprite-instance-root eph 'ephemeral))
           (pool "work.0.worker")
           (pool-root (sprite-instance-root pool 'pool)))
      (sprite--registry-put (sprite--make :name eph :idx 1 :parent "work"
                                          :unique-name "ephem" :lifecycle 'ephemeral
                                          :root-dir eph-root))
      (sprite--registry-put (sprite--make :name pool :idx 0 :parent "work"
                                          :unique-name "worker" :lifecycle 'pool
                                          :root-dir pool-root))
      (sprite--ensure-state-dir eph)
      (sprite--ensure-state-dir pool)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (sprite-cleanup-stale nil)
        (should-not (file-exists-p eph-root))
        (should (file-exists-p pool-root))))))

(provide 'test-sprite-lifecycle)
;;; test-sprite-lifecycle.el ends here
