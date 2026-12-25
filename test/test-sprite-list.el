;;; test-sprite-list.el --- Tests for async sprite-list UX and magit-dash parity -*- lexical-binding: t; no-byte-compile: t; -*-

;;; Commentary:
;; Tests covering numeric generation sort, Kind column, non-blocking refresh
;; with cancellation, magit-dash-style mark/tag/filter prefixes, and async
;; DWIM bulk operations.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'map)
(require 'sprite)
(require 'sprite-daemon)
(require 'sprite-list)

(defmacro sprite-list-test/with-buf (instances &rest body)
  "Run BODY inside a fresh `*sprite-list*' test buffer populated with INSTANCES."
  (declare (indent 1) (debug t))
  `(let* ((tmp-home (file-name-as-directory (make-temp-file "sprite-list-" t)))
          (user-emacs-directory tmp-home)
          (sprite-instance-id "work")
          (sprite--registry (make-hash-table :test #'equal))
          (buf (get-buffer-create "*sprite-list-unit-test*")))
     (unwind-protect
         (progn
           (dolist (s ,instances)
             (sprite--registry-put s))
           (cl-letf (((symbol-function 'sprite-discover-all-instances-fast)
                      (lambda (&optional _) ,instances))
                     ((symbol-function 'sprite-list--hydrate-async) #'ignore))
             (with-current-buffer buf
               (sprite-list-mode)
               (sprite-list-refresh)
               ,@body)))
       (when (buffer-live-p buf)
         (kill-buffer buf))
       (delete-directory tmp-home t))))

(ert-deftest sprite-list-test/numeric-idx-sort-kind-and-info ()
  "Index column sorts numerically (0, 2, 10); Kind and info show lifecycle."
  (let ((s0 (sprite--make :name "work.0.w" :idx 0 :parent "work"
                          :unique-name "w" :lifecycle 'ephemeral :running-status 'running))
        (s2 (sprite--make :name "work.2.w" :idx 2 :parent "work"
                          :unique-name "w" :lifecycle 'pool :running-status 'running))
        (s10 (sprite--make :name "work.10.w" :idx 10 :parent "work"
                           :unique-name "w" :lifecycle 'bespoke :running-status 'dead)))
    (sprite-list-test/with-buf (list s10 s2 s0)
      (setq tabulated-list-sort-key '("#" . nil))
      (tabulated-list-print nil)
      (goto-char (point-min))
      (let (order)
        (while (not (eobp))
          (when-let* ((s (sprite-list--entry-at-point)))
            (push (sprite-idx s) order))
          (forward-line 1))
        (should (equal (nreverse order) '(0 2 10))))
      (let ((text (buffer-string)))
        (should (string-match-p "ephemeral" text))
        (should (string-match-p "pool" text))
        (should (string-match-p "bespoke" text)))
      (goto-char (point-min))
      (sprite-list-info)
      (with-current-buffer (format "*Sprite Info: %s*" (sprite-name (sprite-list--entry-at-point)))
        (should (string-match-p "Lifecycle:" (buffer-string)))
        (should (string-match-p "Generation #:" (buffer-string)))
        (kill-buffer (current-buffer))))))

(ert-deftest sprite-list-test/non-blocking-refresh-and-cancel ()
  "Refresh performs zero sync IPC calls and cancels probes on buffer kill."
  (let* ((s (sprite--make :name "work.0.live" :idx 0 :parent "work"
                          :unique-name "live" :lifecycle 'pool))
         (buf (get-buffer-create "*sprite-list-async-test*"))
         (saved-cb nil)
         (canceled nil))
    (unwind-protect
        (cl-letf (((symbol-function 'sprite-discover-all-instances-fast)
                   (lambda (&optional _) (list s)))
                  ((symbol-function 'sprite--call-and-read)
                   (lambda (&rest _) (error "sync IPC forbidden in refresh")))
                  ((symbol-function 'call-process)
                   (lambda (&rest _) (error "sync call-process forbidden in refresh")))
                  ((symbol-function 'sprite--running-p-async)
                   (lambda (_name cb &optional _timeout) (setq saved-cb cb)))
                  ((symbol-function 'sprite-list--query-buffer-count-async)
                   (lambda (_name cb) (funcall cb 7))))
          (with-current-buffer buf
            (sprite-list-mode)
            (sprite-list-refresh)
            (should saved-cb)
            (let ((gen-before sprite-list--refresh-gen)
                  (fake-timer (run-at-time 60 nil #'ignore)))
              (push fake-timer sprite-list--pending-probes)
              (funcall saved-cb t)
              (should (equal 7 (map-elt sprite-list--buffer-count-cache "work.0.live")))
              (should (string-match-p "7" (buffer-string)))
              (sprite-list--cancel-pending-probes)
              (should (> sprite-list--refresh-gen gen-before))
              (setq canceled t))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))
    (should canceled)))

(ert-deftest sprite-list-test/magit-dash-marks-tags-filters-and-dwim ()
  "Keymaps mirror magit-dash marks, tags, filters, and DWIM bulk actions."
  (should (eq #'sprite-list-mark-all (keymap-lookup sprite-list-mode-map "m a")))
  (should (eq #'sprite-list-mark-by-tag (keymap-lookup sprite-list-mode-map "m t")))
  (should (eq #'sprite-list-mark-by-status (keymap-lookup sprite-list-mode-map "m s")))
  (should (eq #'sprite-list-mark-by-lifecycle (keymap-lookup sprite-list-mode-map "m l")))
  (should (eq #'sprite-list-mark-unused (keymap-lookup sprite-list-mode-map "m u")))
  (should (eq #'sprite-list-unmark-all (keymap-lookup sprite-list-mode-map "m c")))
  (should (eq #'sprite-list-unmark-all (keymap-lookup sprite-list-mode-map "*")))
  (should (eq #'sprite-list-tag (keymap-lookup sprite-list-mode-map "t a")))
  (should (eq #'sprite-list-untag (keymap-lookup sprite-list-mode-map "t r")))
  (should (eq #'sprite-list-clear-tags (keymap-lookup sprite-list-mode-map "t d")))
  (should (eq #'sprite-list-filter-marked (keymap-lookup sprite-list-mode-map "t m")))
  (should (eq #'sprite-list-filter-tag (keymap-lookup sprite-list-mode-map "t t")))
  (should (eq #'sprite-list-filter-lifecycle (keymap-lookup sprite-list-mode-map "t l")))
  (should (eq #'sprite-list-clear-filters (keymap-lookup sprite-list-mode-map "t c")))
  (let ((s1 (sprite--make :name "work.0.e" :idx 0 :parent "work"
                          :unique-name "e" :lifecycle 'ephemeral :running-status 'running))
        (s2 (sprite--make :name "work.1.p" :idx 1 :parent "work"
                          :unique-name "p" :lifecycle 'pool :tags '(pool) :running-status 'dead))
        (s3 (sprite--make :name "work.2.b" :idx 2 :parent "work"
                          :unique-name "b" :lifecycle 'bespoke :tags '(dedicated) :running-status 'dead))
        (stopped nil))
    (sprite-list-test/with-buf (list s1 s2 s3)
      ;; Bespoke is excluded from mark-unused by default.
      (should (= 1 (sprite-list-mark-unused)))
      (should (map-elt sprite-list--marked "work.1.p"))
      (should-not (map-elt sprite-list--marked "work.2.b"))
      (sprite-list-unmark-all)
      ;; Mark by lifecycle and filter marked.
      (should (= 1 (sprite-list-mark-by-lifecycle 'ephemeral)))
      (sprite-list-filter-marked)
      (should (string-match-p "work\\.0\\.e" (buffer-string)))
      (should-not (string-match-p "work\\.1\\.p" (buffer-string)))
      (sprite-list-clear-filters)
      ;; Mark by tag and DWIM tag editing.
      (sprite-list-unmark-all)
      (should (= 1 (sprite-list-mark-by-tag 'pool)))
      (sprite-list-tag '(fleet))
      (should (memq 'fleet (sprite-tags s2)))
      ;; DWIM async stop acts on marked sprite.
      (cl-letf (((symbol-function 'sprite-stop-async)
                 (lambda (name cb) (push name stopped) (funcall cb t))))
        (sprite-list-stop)
        (should (equal stopped '("work.1.p")))))))

(provide 'test-sprite-list)
;;; test-sprite-list.el ends here
