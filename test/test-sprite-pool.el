;;; test-sprite-pool.el --- Tests for ensure, intent, tagging, pool reconciliation, and acquisition -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Isolated unit tests for worker recovery, declared/suspended intent,
;; role tagging, bounded pool reconciliation, and acquisition integration.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'map)
(require 'sprite)
(require 'sprite-daemon)
(require 'sprite-list)
(require 'sprite-pool)

(defmacro sprite-pool-test/with-env (&rest body)
  "Run BODY with isolated temp directory, registry, reservations, and pool state."
  (declare (indent 0) (debug t))
  `(let* ((tmp-home (file-name-as-directory (make-temp-file "sprite-pool-" t)))
          (user-emacs-directory tmp-home)
          (process-environment (copy-sequence process-environment))
          (sprite-instance-id "work")
          (sprite--system-name-cached "testhost")
          (sprite--registry (make-hash-table :test #'equal))
          (sprite--start-reservations (make-hash-table :test #'equal))
          (sprite-state-layout 'directory)
          (sprite--established-instance-root nil)
          (sprite--established-state-layout nil)
          (sprite-pool--timer nil)
          (sprite-pool--reconciling nil)
          (sprite-pool--probe-cursor 0)
          (sprite-pool--last-status nil)
          (sprite-pool--active nil)
          (sprite-pool--global-failures 0)
          (sprite-pool-mode nil)
          (sprite-min-count 0)
          (sprite-max-count 4)
          (sprite-pool-reconcile-interval 10)
          (sprite-pool-probe-limit 4)
          (sprite-pool-retry-base-delay 2)
          (sprite-pool-retry-max-delay 60)
          (sprite-pool-max-retries 3)
          (sprite-pool-startup-timeout 5)
          (sprite-pool-require-tag nil)
          (sprite-active-threshold 30))
     (unwind-protect
         (progn
           (setenv sprite--instance-root-env nil)
           (setenv sprite--state-layout-env nil)
           ,@body)
       (sprite-pool--stop-timers)
       (delete-directory tmp-home t))))

;;;; ensure-worker

(ert-deftest sprite-pool-test/ensure-running-live-stopped-decomm-and-timeout ()
  "`sprite-ensure-running' never kills live daemons, recovers stopped, rejects decomm/timeout."
  (sprite-pool-test/with-env
    (let* ((full "work.0.worker-0")
           (root (sprite-instance-root full))
           (s (sprite--make :name full :idx 0 :parent "work"
                            :unique-name "worker-0" :root-dir root))
           (spawns 0))
      (sprite--registry-put s)
      ;; Already live: returns struct without spawning.
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--spawn) (lambda (_) (cl-incf spawns) s)))
        (should (eq (sprite-ensure-running full) s))
        (should (= spawns 0)))
      ;; Stopped: spawns and waits, preserving identity and root.
      (let ((ready nil))
        (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                  ((symbol-function 'sprite--spawn)
                   (lambda (name) (cl-incf spawns) (setq ready t) (sprite--registry-get name)))
                  ((symbol-function 'sprite--wait-for-server)
                   (lambda (_ &key timeout-secs) (ignore timeout-secs) ready)))
          (let ((res (sprite-ensure-running full)))
            (should (= spawns 1))
            (should (equal (sprite-name res) full))
            (should (equal (sprite-root-dir res) root))
            (should (eq (sprite-running-status res) 'running))
            (should-not (sprite--starting-p full)))))
      ;; Timeout clears reservation and records failure diagnostic.
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                ((symbol-function 'sprite--spawn) (lambda (name) (sprite--registry-get name)))
                ((symbol-function 'sprite--wait-for-server) (lambda (&rest _) nil)))
        (should-error (sprite-ensure-running full :timeout 1) :type 'user-error)
        (should-not (sprite--starting-p full))
        (should (= (sprite-start-attempts s) 1))
        (should (sprite-last-failure s)))
      ;; Decommissioned: refused.
      (sprite--ensure-state-dir full)
      (should (sprite--write-decommissioned-file full))
      (should-error (sprite-ensure-running full) :type 'user-error))))

(ert-deftest sprite-pool-test/ensure-running-shares-in-flight-reservation ()
  "Concurrent or reentrant ensure calls share an in-flight start reservation."
  (sprite-pool-test/with-env
    (let* ((full "work.0.worker-0")
           (s (sprite--make :name full :idx 0 :parent "work" :unique-name "worker-0"))
           (spawns 0))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                ((symbol-function 'sprite--spawn)
                 (lambda (name) (cl-incf spawns) (sprite--registry-get name)))
                ((symbol-function 'run-with-timer) (lambda (&rest _) 'fake-timer))
                ((symbol-function 'cancel-timer) #'ignore))
        ;; First nonblocking start claims reservation and spawns once.
        (let ((r1 (sprite--ensure-running-async full)))
          (should (eq (plist-get r1 :status) 'starting))
          (should (= spawns 1))
          (should (sprite--starting-p full)))
        ;; Second nonblocking call sees existing reservation without duplicate spawn.
        (let ((r2 (sprite--ensure-running-async full)))
          (should (eq (plist-get r2 :status) 'starting))
          (should (= spawns 1)))
        ;; Sync ensure joins existing reservation without spawning again.
        (cl-letf (((symbol-function 'sprite--wait-for-server) (lambda (&rest _) t)))
          (sprite-ensure-running full)
          (should (= spawns 1))
          (should-not (sprite--starting-p full)))))))

;;;; persist-intent

(ert-deftest sprite-pool-test/intent-promotion-suspension-and-savehist-roundtrip ()
  "Promoted dead defs recover unless suspended or decommissioned; old records safe."
  (sprite-pool-test/with-env
    (let ((sprite--registry-saved nil)
          (ensured nil))
      ;; Deserialize an old registry record lacking new keys.
      (setq sprite--registry-saved
            (list (list :name "work.0.legacy" :idx 0 :parent "work"
                        :unique-name "legacy" :startup 'sync)))
      (sprite--registry-deserialize)
      (let ((leg (sprite--registry-get "work.0.legacy")))
        (should leg)
        (should-not (sprite-suspended leg))
        (should-not (sprite-tags leg)))
      ;; Define with tags and promote onto dead real entry -> ensures sync def.
      (sprite-define :unique-name "worker" :startup 'sync :tags '(pool))
      (sprite--registry-put (sprite--make :name "work.1.worker" :idx 1
                                          :parent "work" :unique-name "worker"))
      (sprite--registry-put (sprite--make :name "other.0.w" :idx 0
                                          :parent "other" :unique-name "w" :startup 'sync))
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                ((symbol-function 'sprite--spawn)
                 (lambda (name) (push name ensured) (sprite--registry-get name)))
                ((symbol-function 'sprite--wait-for-server) (lambda (&rest _) t)))
        (sprite-defs-activate)
        (should (member "work.0.legacy" ensured))
        (should (member "work.1.worker" ensured))
        (should-not (member "other.0.w" ensured))
        ;; Savehist round-trip preserves startup, suspended, tags, root-dir.
        (cl-letf (((symbol-function 'sprite--call-and-read) (lambda (&rest _) t)))
          (sprite-stop "work.1.worker"))
        (should (sprite-suspended (sprite--registry-get "work.1.worker")))
        (sprite--registry-serialize)
        (setq sprite--registry (make-hash-table :test #'equal))
        (sprite--registry-deserialize)
        (let ((restored (sprite--registry-get "work.1.worker")))
          (should (eq (sprite-startup restored) 'sync))
          (should (sprite-suspended restored))
          (should (equal (sprite-tags restored) '(pool))))
        ;; Suspended definition is skipped by defs-activate, resumed by ensure.
        (setq ensured nil)
        (sprite-defs-activate)
        (should-not (member "work.1.worker" ensured))
        (sprite-ensure-running "work.1.worker")
        (should (member "work.1.worker" ensured))
        (should-not (sprite-suspended (sprite--registry-get "work.1.worker")))))))

;;;; tag-sprite-roles

(ert-deftest sprite-pool-test/tagging-and-pool-eligibility ()
  "Sprites tag cleanly, persist to disk/savehist, and filter pool eligibility."
  (sprite-pool-test/with-env
    (let ((pool-s (sprite--make :name "work.0.pooler" :idx 0 :parent "work"
                                :unique-name "pooler" :tags '(pool)))
          (ded-s (sprite--make :name "work.1.agent" :idx 1 :parent "work"
                               :unique-name "agent" :tags '(dedicated agentic)))
          (inter-s (sprite--make :name "work.2.ui" :idx 2 :parent "work"
                                 :unique-name "ui" :tags '(interactive)))
          (untagged-s (sprite--make :name "work.3.plain" :idx 3 :parent "work"
                                    :unique-name "plain")))
      (dolist (s (list pool-s ded-s inter-s untagged-s))
        (sprite--registry-put s)
        (sprite--ensure-state-dir (sprite-name s)))
      (sprite-tag "work.0.pooler" 'fleet)
      (should (equal (sprite-tags-of "work.0.pooler") '(pool fleet)))
      (sprite-untag "work.0.pooler" 'fleet)
      (should (equal (sprite-tags-of "work.0.pooler") '(pool)))
      (sprite-set-tags "work.1.agent" '(dedicated agentic))
      ;; Disk TAGS round-trip when rediscovered without savehist.
      (let ((discovered (sprite--make-from-state-dir "work.1.agent")))
        (should (equal (sprite-tags discovered) '(dedicated agentic))))
      ;; Default eligibility: pool + untagged eligible; dedicated/interactive excluded.
      (should (sprite-pool-eligible-p pool-s))
      (should (sprite-pool-eligible-p untagged-s))
      (should-not (sprite-pool-eligible-p ded-s))
      (should-not (sprite-pool-eligible-p inter-s))
      ;; Strict tag mode: only explicit pool/fleet/future tagged sprites eligible.
      (let ((sprite-pool-require-tag t))
        (should (sprite-pool-eligible-p pool-s))
        (should-not (sprite-pool-eligible-p untagged-s))
        (should-not (sprite-pool-eligible-p ded-s)))
      ;; Acquisition skips dedicated/interactive sprites and leaves them untouched.
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t)))
        (let ((sprite-pool-require-tag t))
          (should (eq (sprite-get-next) pool-s))))
      ;; sprite-list displays tags and supports tag filter.
      (let ((buf (get-buffer-create "*sprite-list-tags-test*")))
        (unwind-protect
            (cl-letf (((symbol-function 'sprite-discover-all-instances)
                       (lambda (&optional _) (list pool-s ded-s inter-s untagged-s)))
                      ((symbol-function 'sprite-list--query-buffer-count) (lambda (_) 1)))
              (with-current-buffer buf
                (sprite-list-mode)
                (sprite-list-refresh)
                (should (string-match-p "dedicated,agentic" (buffer-string)))
                (sprite-list-filter-tag 'pool-eligible)
                (should (string-match-p "work\\.0\\.pooler" (buffer-string)))
                (should-not (string-match-p "work\\.1\\.agent" (buffer-string)))
                (sprite-list-filter-tag 'agentic)
                (should (string-match-p "work\\.1\\.agent" (buffer-string)))
                (should-not (string-match-p "work\\.0\\.pooler" (buffer-string)))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

;;;; reconcile-pool

(ert-deftest sprite-pool-test/reconcile-recovers-reuses-and-bounds-spawns ()
  "Reconcile recovers stopped workers first, counts busy, respects max/starting, and skips dedicated."
  (sprite-pool-test/with-env
    (let ((sprite-min-count 2)
          (sprite-max-count 3)
          (spawned nil)
          (live-set (make-hash-table :test #'equal)))
      ;; One busy running pool worker + one stopped pool worker + one dedicated running sprite.
      (sprite--registry-put (sprite--make :name "work.0.worker-0" :idx 0 :parent "work"
                                          :unique-name "worker-0" :tags '(pool)
                                          :last-contact (current-time)))
      (sprite--registry-put (sprite--make :name "work.1.worker-1" :idx 1 :parent "work"
                                          :unique-name "worker-1" :tags '(pool)))
      (sprite--registry-put (sprite--make :name "work.2.agent" :idx 2 :parent "work"
                                          :unique-name "agent" :tags '(dedicated agentic)))
      (setf (map-elt live-set "work.0.worker-0") t
            (map-elt live-set "work.2.agent") t)
      (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore)
                ((symbol-function 'sprite--running-p) (lambda (n) (map-elt live-set n)))
                ((symbol-function 'sprite--spawn)
                 (lambda (n) (push n spawned) (sprite--registry-get n)))
                ((symbol-function 'run-with-timer) (lambda (&rest _) 'fake-timer))
                ((symbol-function 'cancel-timer) #'ignore))
        ;; Pass 1: busy worker-0 counts toward min; recovers stopped worker-1 (not fresh worker-2!).
        (let ((st (sprite-pool-reconcile)))
          (should (eq (plist-get st :status) 'ok))
          (should (= (plist-get st :ready) 1))
          (should (= (plist-get st :busy) 1))
          (should (= (plist-get st :starting) 1))
          (should (equal (plist-get st :spawned) "work.1.worker-1"))
          (should (equal spawned '("work.1.worker-1"))))
        ;; Pass 2 while worker-1 is still starting: deficit is covered by in-flight starting!
        (let ((st2 (sprite-pool-reconcile)))
          (should (= (plist-get st2 :starting) 1))
          (should-not (plist-get st2 :spawned))
          (should (= (length spawned) 1)))
        (sprite-pool--stop-timers)))))

(ert-deftest sprite-pool-test/reconcile-backoff-exhaustion-reset-and-worker-noop ()
  "Failed probes enter exponential backoff, exhaust retries, and workers are no-ops."
  (sprite-pool-test/with-env
    (let ((sprite-min-count 1)
          (sprite-max-count 2)
          (sprite-pool-max-retries 2)
          (sprite-pool-retry-base-delay 5)
          (sprite-pool-retry-max-delay 20)
          (now 1000.0)
          (spawns 0))
      (sprite--registry-put (sprite--make :name "work.0.worker-0" :idx 0 :parent "work"
                                          :unique-name "worker-0" :tags '(pool)))
      (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore)
                ((symbol-function 'sprite--running-p) (lambda (_) nil))
                ((symbol-function 'float-time) (lambda (&rest _) now))
                ((symbol-function 'sprite--spawn)
                 (lambda (_) (cl-incf spawns) (error "spawn failed")))
                ((symbol-function 'run-with-timer) (lambda (&rest _) 'fake-timer))
                ((symbol-function 'cancel-timer) #'ignore))
        ;; Attempt 1 fails -> 5s cooldown.
        (let ((st (sprite-pool-reconcile)))
          (should (= spawns 1))
          (should-not (plist-get st :spawned))
          (should (= (sprite-start-attempts (sprite--registry-get "work.0.worker-0")) 1)))
        ;; During cooldown, allocates fresh worker? No, wait: cooldown worker isn't ready;
        ;; if we mark max-count 1 so no fresh worker can spawn, verify cooldown blocks retry.
        (let ((sprite-max-count 1))
          (setq now 1002.0)
          (sprite-pool-reconcile)
          (should (= spawns 1))
          ;; After cooldown (5s) -> attempt 2 fails and hits max-retries (2 -> exhausted).
          (setq now 1006.0)
          (sprite-pool-reconcile)
          (should (= spawns 2))
          (should (= (sprite-start-attempts (sprite--registry-get "work.0.worker-0")) 2))
          ;; Exhausted worker is not retried even far in the future until manual reset.
          (setq now 2000.0)
          (let ((st-ex (sprite-pool-reconcile)))
            (should (= (plist-get st-ex :exhausted) 1))
            (should (= spawns 2)))
          ;; Manual reset clears retries.
          (sprite-pool-reset-retries "work.0.worker-0")
          (sprite-pool-reconcile)
          (should (= spawns 3)))))
    ;; Invalid settings signal user-error.
    (let ((sprite-min-count -1))
      (should-error (sprite-pool-reconcile) :type 'user-error))
    (let ((sprite-min-count 5) (sprite-max-count 2))
      (should-error (sprite-pool-reconcile) :type 'user-error))
    ;; Worker instance is a strict no-op and never starts timers.
    (let ((sprite-instance-id "work.0.worker-0")
          (sprite-min-count 2)
          (timer-created nil))
      (cl-letf (((symbol-function 'run-with-timer)
                 (lambda (&rest _) (setq timer-created t) 'fake)))
        (sprite-pool-mode 1)
        (should-not timer-created)
        (should (eq (plist-get (sprite-pool-reconcile) :status) 'worker-noop))))))

(ert-deftest sprite-pool-test/mode-enable-disable-and-reentrancy ()
  "Repeated enable/disable manages one timer cleanly without stopping workers."
  (sprite-pool-test/with-env
    (let ((timers nil)
          (stopped nil))
      (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore)
                ((symbol-function 'run-with-timer)
                 (lambda (&rest args)
                   (let ((tok (list 'timer (length timers) args)))
                     (push tok timers)
                     tok)))
                ((symbol-function 'cancel-timer)
                 (lambda (tok) (setq timers (delq tok timers))))
                ((symbol-function 'sprite-stop) (lambda (n) (push n stopped))))
        (sprite-pool-mode 1)
        (sprite-pool-mode 1)
        (should (= (length timers) 1))
        (sprite-pool-mode -1)
        (should (= (length timers) 0))
        (should-not stopped))
      ;; Reentrancy guard skips overlapping reconcile call.
      (let ((sprite-pool--reconciling t))
        (should (eq (plist-get (sprite-pool-reconcile) :status)
                    'reentrant-skipped))))))

;;;; acquire-integrate

(ert-deftest sprite-pool-test/acquisition-reuses-stopped-honors-capacity-and-tags ()
  "Acquisition reuses eligible stopped pool workers, leaves busy alone, and skips dedicated."
  (sprite-pool-test/with-env
    (let ((sprite-max-count 2)
          (live (make-hash-table :test #'equal))
          (ensured nil)
          (created nil))
      (sprite--registry-put (sprite--make :name "work.0.worker-0" :idx 0 :parent "work"
                                          :unique-name "worker-0" :tags '(pool)
                                          :last-contact (current-time)))
      (sprite--registry-put (sprite--make :name "work.1.worker-1" :idx 1 :parent "work"
                                          :unique-name "worker-1" :tags '(pool)))
      (sprite--registry-put (sprite--make :name "work.2.agent" :idx 2 :parent "work"
                                          :unique-name "agent" :tags '(dedicated agentic)))
      (setf (map-elt live "work.0.worker-0") t
            (map-elt live "work.2.agent") t)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (n) (map-elt live n)))
                ((symbol-function 'sprite-ensure-running)
                 (lambda (name &rest _)
                   (push name ensured)
                   (setf (map-elt live name) t)
                   (sprite--registry-get name)))
                ((symbol-function 'sprite-create)
                 (lambda (name &rest args)
                   (push (cons name args) created)
                   (sprite--make :name (format "work.3.%s" name) :idx 3
                                 :parent "work" :unique-name name
                                 :tags (plist-get args :tags)))))
        ;; worker-0 is busy, agent is dedicated, worker-1 is stopped -> recovers worker-1!
        (let ((s (sprite-get-or-create-next)))
          (should (equal (sprite-name s) "work.1.worker-1"))
          (should (equal ensured '("work.1.worker-1")))
          (should-not created))
        ;; Now worker-1 is idle & running, worker-0 is busy -> fleet(2) reuses worker-1
        ;; and hits max-count=2 (does NOT touch dedicated agent).
        (let ((fleet (sprite-get-or-create-fleet 2)))
          (should (= (length fleet) 1))
          (should (equal (sprite-name (car fleet)) "work.1.worker-1")))
        ;; Dedicated agent cannot be grabbed even if max-count allows new worker.
        (let ((sprite-max-count 3))
          (setf (sprite-last-contact (sprite--registry-get "work.1.worker-1")) (current-time))
          (let ((s2 (sprite-get-or-create-next)))
            (should (equal (sprite-name s2) "work.3.worker-2"))
            (should (equal (sprite-tags s2) '(pool)))))))))

(provide 'test-sprite-pool)
;;; test-sprite-pool.el ends here