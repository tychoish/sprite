;;; test-sprite.el --- ERT tests for sprite.el -*- lexical-binding: t; no-byte-compile: t; -*-

;; Run inside a live Emacs session:
;;   (ert "^sprite/")
;;
;; Batch run:
;;   emacs --batch -L ~/.emacs.d/external/sprite \
;;     -L ~/.emacs.d/elpa/annotated-completing-read \
;;     -l ~/.emacs.d/external/sprite/test/test-sprite.el \
;;     --eval '(ert-run-tests-batch-and-exit "sprite/")'

;;; Commentary:
;;
;; Unit tests for sprite.el.  All tests that touch the registry or
;; filesystem use let-bindings or temp dirs so they are fully isolated.
;;

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'map)
(require 'savehist)

;; Declare server-use-tcp/server-auth-dir as special so let-bindings in
;; tests create dynamic bindings, read dynamically by sprite--direct-target.
(defvar server-use-tcp)
(defvar server-auth-dir)
(defvar argi)
(defvar command-line-args-left)

(require 'sprite)
(require 'sprite-daemon)
(require 'sprite-list)

;; In batch/test mode there is no running daemon and no CLI override, so
;; sprite-resolve-instance-id would fall through to "solo".  Pin it to "work"
;; so tests that check parent/instance logic get a predictable value.
(setq sprite-instance-id "work")

;;;; Helpers

(defmacro sprite-test/with-registry (&rest body)
  "Run BODY with a fresh, isolated sprite registry."
  `(let ((sprite--registry (make-hash-table :test #'equal)))
     ,@body))

(defmacro sprite-test/with-temp-state-dir (&rest body)
  "Run BODY with `user-emacs-directory' and `sprite-state-directory' isolated."
  `(let* ((tmpdir (file-name-as-directory (make-temp-file "sprite-test-" t)))
          (user-emacs-directory tmpdir)
          (sprite--established-instance-root nil)
          (sprite--established-state-layout nil)
          (sprite--established-lifecycle nil))
     (unwind-protect
         (cl-letf (((symbol-function 'sprite-state-directory)
                    (cl-function
                     (lambda (&key full-name lifecycle)
                       (ignore lifecycle)
                       (if full-name
                           (file-name-concat tmpdir full-name)
                         (file-name-as-directory tmpdir))))))
           ,@body)
       (delete-directory tmpdir t))))

;;;; Identity: sprite-instance-name

(ert-deftest sprite/instance-name-returns-instance-id ()
  "`sprite-instance-name' returns `sprite-instance-id' when already set."
  (let ((sprite-instance-id "test-inst"))
    (should (equal "test-inst" (sprite-instance-name)))))

(ert-deftest sprite/instance-name-initializes-when-nil ()
  "`sprite-instance-name' initialises `sprite-instance-id' and returns a string."
  (let ((sprite-instance-id nil)
        (sprite-cli-instance-id nil))
    (should (stringp (sprite-instance-name)))
    (should (stringp sprite-instance-id))))

(ert-deftest sprite/instance-name-caches-result ()
  "`sprite-instance-name' returns the cached value on subsequent calls."
  (let ((sprite-instance-id "cached"))
    (should (equal "cached" (sprite-instance-name)))
    (should (equal "cached" (sprite-instance-name)))))

;;;; Identity: sprite--live-p

(ert-deftest sprite/live-p-true-when-not-decommissioned ()
  (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
      (should (sprite--live-p s)))))

(ert-deftest sprite/live-p-false-when-decommissioned ()
  (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) t)))
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
      (should-not (sprite--live-p s)))))

;;;; Identity: sprite--format-full-name

(ert-deftest sprite/format-full-name-basic ()
  (should (equal "work.0.render" (sprite--format-full-name "work" 0 "render"))))

(ert-deftest sprite/format-full-name-idx-increments ()
  (should (equal "work.3.render" (sprite--format-full-name "work" 3 "render"))))

(ert-deftest sprite/format-full-name-parent-variety ()
  (should (equal "solo.1.analysis" (sprite--format-full-name "solo" 1 "analysis"))))

;;;; Identity: sprite--parse-full-name

(ert-deftest sprite/parse-full-name-valid ()
  (should (equal '("work" 0 "render") (sprite--parse-full-name "work.0.render"))))

(ert-deftest sprite/parse-full-name-idx-preserved ()
  (should (equal '("work" 3 "analysis") (sprite--parse-full-name "work.3.analysis"))))

(ert-deftest sprite/parse-full-name-no-dots-returns-nil ()
  (should (null (sprite--parse-full-name "notaname"))))

(ert-deftest sprite/parse-full-name-only-one-dot-returns-nil ()
  (should (null (sprite--parse-full-name "work.render"))))

(ert-deftest sprite/parse-full-name-nonnumeric-idx-returns-nil ()
  (should (null (sprite--parse-full-name "work.abc.render"))))

(ert-deftest sprite/parse-full-name-too-many-parts-returns-nil ()
  "Names with more than three dot-separated segments return nil."
  (should (null (sprite--parse-full-name "a.1.b.c.d"))))

;;;; Identity: sprite--full-name-p

(ert-deftest sprite/full-name-p-true-for-valid ()
  (should (sprite--full-name-p "work.0.render"))
  (should (sprite--full-name-p "solo.12.analysis")))

(ert-deftest sprite/full-name-p-false-for-top-level ()
  (should-not (sprite--full-name-p "work"))
  (should-not (sprite--full-name-p "solo")))

(ert-deftest sprite/full-name-p-false-for-partial ()
  (should-not (sprite--full-name-p "work.render"))
  (should-not (sprite--full-name-p "work.abc.render")))

(ert-deftest sprite/full-name-p-false-for-empty ()
  (should-not (sprite--full-name-p ""))
  (should-not (sprite--full-name-p nil)))

;;;; Identity: sprite--parent-letter

(ert-deftest sprite/parent-letter-returns-first-char ()
  (should (equal "w" (sprite--parent-letter "work")))
  (should (equal "s" (sprite--parent-letter "solo")))
  (should (equal "p" (sprite--parent-letter "primary"))))

;;;; Identity: sprite--mode-line-id

(ert-deftest sprite/mode-line-id-sprite-abbreviates-parent ()
  (should (equal "w.0.render" (sprite--mode-line-id "work.0.render"))))

(ert-deftest sprite/mode-line-id-top-level-unchanged ()
  (should (equal "work" (sprite--mode-line-id "work")))
  (should (equal "solo" (sprite--mode-line-id "solo"))))

(ert-deftest sprite/mode-line-id-higher-idx ()
  (should (equal "s.5.analysis" (sprite--mode-line-id "solo.5.analysis"))))

;;;; Identity: sprite--mode-line-string

(ert-deftest sprite/mode-line-string-returns-id-for-top-level ()
  "`sprite--mode-line-string' returns the instance id for non-sprite instances."
  (let ((sprite-instance-id "work"))
    (should (equal "work" (sprite--mode-line-string)))))

(ert-deftest sprite/mode-line-string-abbreviated-for-sprite ()
  (let ((sprite-instance-id "work.0.render"))
    (should (equal "w.0.render" (sprite--mode-line-string)))))

;;;; Registry

(ert-deftest sprite/registry-put-and-get ()
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.test" :idx 0 :parent "work")))
      (sprite--registry-put s)
      (should (equal s (sprite--registry-get "work.0.test"))))))

(ert-deftest sprite/registry-get-missing-returns-nil ()
  (sprite-test/with-registry
    (should (null (sprite--registry-get "nonexistent")))))

(ert-deftest sprite/registry-all-returns-list ()
  (sprite-test/with-registry
    (should (null (sprite--registry-all)))
    (sprite--registry-put (sprite--make :name "work.0.a" :idx 0 :parent "work"))
    (should (= 1 (length (sprite--registry-all))))))

(ert-deftest sprite/registry-remove ()
  (sprite-test/with-registry
    (sprite--registry-put (sprite--make :name "work.0.test" :idx 0 :parent "work"))
    (sprite--registry-remove "work.0.test")
    (should (null (sprite--registry-get "work.0.test")))))

(ert-deftest sprite/registry-multiple-entries ()
  (sprite-test/with-registry
    (sprite--registry-put (sprite--make :name "work.0.a" :idx 0 :parent "work"))
    (sprite--registry-put (sprite--make :name "work.1.b" :idx 1 :parent "work"))
    (should (= 2 (length (sprite--registry-all))))))

;;;; Serialization

(ert-deftest sprite/serialize-deserialize-roundtrip ()
  "Serializing and deserializing preserves all registry entries."
  (sprite-test/with-registry
    (let ((s1 (sprite--make :name "work.0.a" :idx 0 :parent "work" :unique-name "a"))
          (s2 (sprite--make :name "work.1.b" :idx 1 :parent "work" :unique-name "b"))
          (sprite--registry-saved nil))
      (sprite--registry-put s1)
      (sprite--registry-put s2)
      (sprite--registry-serialize)
      (should (= 2 (length sprite--registry-saved)))
      ;; Restore into a fresh registry
      (clrhash sprite--registry)
      (sprite--registry-deserialize)
      (let ((restored (sprite--registry-get "work.0.a")))
        (should (sprite-p restored))
        (should (equal "work.0.a" (sprite-name restored)))
        (should (= 0 (sprite-idx restored))))
      (should (sprite--registry-get "work.1.b")))))

(ert-deftest sprite/serialize-empty-registry ()
  (sprite-test/with-registry
    (let ((sprite--registry-saved nil))
      (sprite--registry-serialize)
      (should (null sprite--registry-saved)))))

;;;; State discovery

(ert-deftest sprite/discover-state-dirs-returns-valid-names ()
  (sprite-test/with-temp-state-dir
    (make-directory (file-name-concat (sprite-state-directory) "work.0.render"))
    (make-directory (file-name-concat (sprite-state-directory) "work.1.analysis"))
    (make-directory (file-name-concat (sprite-state-directory) "not-a-sprite-name"))
    (let ((found (sprite--discover-state-dirs)))
      (should (member "work.0.render" found))
      (should (member "work.1.analysis" found))
      (should-not (member "not-a-sprite-name" found)))))
(ert-deftest sprite/discover-state-dirs-empty-when-no-dir ()
  (sprite-test/with-temp-state-dir
    (cl-letf (((symbol-function 'sprite-state-directory)
               (cl-function (lambda (&key full-name lifecycle)
                              (ignore full-name lifecycle)
                              "/nonexistent-sprite-state-dir/"))))
      (should (null (sprite--discover-state-dirs))))))
(ert-deftest sprite/decommissioned-p-no-file ()
  (sprite-test/with-temp-state-dir
    (make-directory (file-name-concat (sprite-state-directory) "work.0.render"))
    (should-not (sprite--decommissioned-p "work.0.render"))))

(ert-deftest sprite/decommissioned-p-file-present ()
  (sprite-test/with-temp-state-dir
    (let ((dir (file-name-concat (sprite-state-directory) "work.0.render")))
      (make-directory dir)
      (write-region "" nil (file-name-concat dir "DECOMMISSIONED"))
      (should (sprite--decommissioned-p "work.0.render")))))

(ert-deftest sprite/write-decommissioned-file-creates-marker ()
  (sprite-test/with-temp-state-dir
    (make-directory (file-name-concat (sprite-state-directory) "work.0.render"))
    (should (sprite--write-decommissioned-file "work.0.render"))
    (should (sprite--decommissioned-p "work.0.render"))))

;;;; Index allocation

(ert-deftest sprite/next-idx-empty-parent ()
  (cl-letf (((symbol-function 'sprite--allocated-indices) (lambda (_) nil)))
    (should (= 0 (sprite--next-idx "work")))))

(ert-deftest sprite/next-idx-fills-gap ()
  (cl-letf (((symbol-function 'sprite--allocated-indices) (lambda (_) '(0 2))))
    (should (= 1 (sprite--next-idx "work")))))

(ert-deftest sprite/next-idx-sequential ()
  (cl-letf (((symbol-function 'sprite--allocated-indices) (lambda (_) '(0 1 2))))
    (should (= 3 (sprite--next-idx "work")))))

(ert-deftest sprite/allocated-indices-excludes-decommissioned ()
  "Indices from decommissioned sprite are not returned."
  (sprite-test/with-temp-state-dir
    (let ((active-dir (file-name-concat (sprite-state-directory) "work.0.active"))
          (decomm-dir (file-name-concat (sprite-state-directory) "work.1.gone")))
      (make-directory active-dir)
      (make-directory decomm-dir)
      (write-region "" nil (file-name-concat decomm-dir "DECOMMISSIONED"))
      (let ((indices (sprite--allocated-indices "work")))
        (should (member 0 indices))
        (should-not (member 1 indices))))))

;;;; Resolve name

(ert-deftest sprite/resolve-name-full-name-passthrough ()
  (sprite-test/with-registry
    (sprite--registry-put (sprite--make :name "work.0.foo" :idx 0
                                        :parent "work" :unique-name "foo"))
    (should (equal "work.0.foo" (sprite--resolve-name "work.0.foo")))))

(ert-deftest sprite/resolve-name-unique-name-lookup ()
  (sprite-test/with-registry
    (sprite--registry-put (sprite--make :name "work.0.foo" :idx 0
                                        :parent "work" :unique-name "foo"))
    (should (equal "work.0.foo" (sprite--resolve-name "foo")))))

(ert-deftest sprite/resolve-name-prefers-live-unique-name ()
  (sprite-test/with-registry
    (sprite--registry-put (sprite--make :name "work.69.foo" :idx 69
                                        :parent "work" :unique-name "foo"))
    (sprite--registry-put (sprite--make :name "work.70.foo" :idx 70
                                        :parent "work" :unique-name "foo"))
    (cl-letf (((symbol-function 'sprite--running-p)
               (lambda (full-name) (equal full-name "work.70.foo"))))
      (should (equal "work.70.foo" (sprite--resolve-name "foo"))))))

(ert-deftest sprite/resolve-name-error-on-unknown ()
  (sprite-test/with-registry
    (should-error (sprite--resolve-name "unknown") :type 'user-error)))

;;;; Optional annotated-completing-read dependency

(ert-deftest sprite/annotated-or-plain-read-uses-annotated-when-available ()
  "Uses `annotated-completing-read', passing CANDIDATES through, when fboundp."
  (let (captured-candidates)
    (cl-letf (((symbol-function 'annotated-completing-read)
               (lambda (candidates &rest _keys) (setq captured-candidates candidates) "picked")))
      (should (equal "picked"
                     (sprite--annotated-or-plain-read "prompt: " '(("a" . "ann-a")))))
      (should (equal '(("a" . "ann-a")) captured-candidates)))))

(ert-deftest sprite/annotated-or-plain-read-falls-back-when-unavailable ()
  "Falls back to plain `completing-read' over candidate names when
`annotated-completing-read' is not fboundp -- simulating the optional
dependency not being installed, by temporarily unbinding it rather than
mocking `fboundp' itself (which would be called by unrelated code during
the dynamic extent of the test)."
  (let* ((was-bound (fboundp 'annotated-completing-read))
         (saved (and was-bound (symbol-function 'annotated-completing-read))))
    (unwind-protect
        (progn
          (fmakunbound 'annotated-completing-read)
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt collection &rest _rest) (car collection))))
            (should (equal "a" (sprite--annotated-or-plain-read
                                "prompt: " '(("a" . "ann-a") ("b" . "ann-b")))))))
      (when was-bound (fset 'annotated-completing-read saved)))))

;;;; Communication

(ert-deftest sprite/log-buffer-name-format ()
  (should (equal "*sprite:work.0.render*"
                 (sprite--log-buffer-name "work.0.render"))))

(ert-deftest sprite/log-creates-buffer ()
  (let ((buf-name (sprite--log-buffer-name "work.0.test-log-creates")))
    (when (get-buffer buf-name)
      (kill-buffer buf-name))
    (unwind-protect
        (progn
          (sprite--log "work.0.test-log-creates" 'sent "hello")
          (should (get-buffer buf-name)))
      (when (get-buffer buf-name)
        (kill-buffer buf-name)))))

(ert-deftest sprite/log-records-direction-and-content ()
  (let ((buf-name (sprite--log-buffer-name "work.0.test-log-content")))
    (when (get-buffer buf-name)
      (kill-buffer buf-name))
    (unwind-protect
        (progn
          (sprite--log "work.0.test-log-content" 'sent "my-form")
          (let ((text (with-current-buffer buf-name (buffer-string))))
            (should (string-match-p "sent" text))
            (should (string-match-p "my-form" text))))
      (when (get-buffer buf-name)
        (kill-buffer buf-name)))))

(ert-deftest sprite/sprite-call-invokes-emacsclient ()
  "`sprite--call' passes --socket-name and --eval to call-process."
  (let (captured-args)
    (cl-letf (((symbol-function 'call-process)
               (lambda (prog _in buf _disp &rest args)
                 (setq captured-args (cons prog args))
                 0)))
      (sprite--call "work.0.render" '(+ 1 2))
      (should (equal "emacsclient" (car captured-args)))
      (should (member "--socket-name" captured-args))
      (should (member "work.0.render" captured-args))
      (should (member "--eval" captured-args))
      (should (member "(+ 1 2)" captured-args)))))

(ert-deftest sprite/call-and-read-returns-result-on-success ()
  "`sprite--call-and-read' reads the result when sprite--call succeeds."
  (cl-letf (((symbol-function 'sprite--call)
             (cl-function
              (lambda (_name _form &key buffer)
                (when buffer (with-current-buffer buffer (insert "42")))
                0))))
    (should (= 42 (sprite--call-and-read "work.0.render" '(+ 1 41))))))

(ert-deftest sprite/call-and-read-returns-nil-on-failure ()
  "`sprite--call-and-read' returns nil when sprite--call returns non-zero."
  (cl-letf (((symbol-function 'sprite--call) (lambda (&rest _) 1)))
    (should (null (sprite--call-and-read "work.0.render" 't)))))

;;;; Communication: direct-backend target resolution

(ert-deftest sprite/direct-target-unix-passthrough ()
  "`sprite--direct-target' returns FULL-NAME unchanged when not using TCP."
  (let ((server-use-tcp nil))
    (should (equal "work.0.render" (sprite--direct-target "work.0.render")))))

(ert-deftest sprite/direct-target-tcp-reads-server-file ()
  "`sprite--direct-target' reads the TCP server file when `server-use-tcp' is set."
  (let ((server-use-tcp t)
        (server-auth-dir "/tmp/sprite-test-auth/"))
    (cl-letf (((symbol-function 'sprite-direct-read-tcp-server-file)
               (lambda (path)
                 (should (equal "/tmp/sprite-test-auth/work.0.render" path))
                 "127.0.0.1:1234:key")))
      (should (equal "127.0.0.1:1234:key"
                     (sprite--direct-target "work.0.render"))))))

(ert-deftest sprite/direct-target-tcp-falls-back-when-no-server-file ()
  "`sprite--direct-target' falls back to FULL-NAME when no TCP server file exists."
  (let ((server-use-tcp t)
        (server-auth-dir "/tmp/sprite-test-auth/"))
    (cl-letf (((symbol-function 'sprite-direct-read-tcp-server-file) (lambda (_) nil)))
      (should (equal "work.0.render" (sprite--direct-target "work.0.render"))))))

;;;; Communication: backend dispatch

(ert-deftest sprite/call-and-read-dispatches-to-emacsclient-by-default ()
  "`sprite--call-and-read' uses the emacsclient backend when unconfigured."
  (let ((sprite-communication-backend 'emacsclient)
        called)
    (cl-letf (((symbol-function 'sprite--call-and-read-emacsclient)
               (lambda (&rest _) (setq called t) 'ec-result))
              ((symbol-function 'sprite--call-and-read-direct)
               (lambda (&rest _) (error "should not be called"))))
      (should (eq 'ec-result (sprite--call-and-read "work.0.render" '(+ 1 2))))
      (should called))))

(ert-deftest sprite/call-and-read-dispatches-to-direct-backend ()
  "`sprite--call-and-read' uses the direct backend when so configured."
  (let ((sprite-communication-backend 'direct)
        called)
    (cl-letf (((symbol-function 'sprite--call-and-read-direct)
               (lambda (&rest _) (setq called t) 'direct-result))
              ((symbol-function 'sprite--call-and-read-emacsclient)
               (lambda (&rest _) (error "should not be called"))))
      (should (eq 'direct-result (sprite--call-and-read "work.0.render" '(+ 1 2))))
      (should called))))

(ert-deftest sprite/call-and-read-direct-no-fallback-by-default ()
  "`sprite--call-and-read' does not retry via emacsclient when fallback is disabled."
  (let ((sprite-communication-backend 'direct)
        (sprite-communication-fallback nil)
        ec-called)
    (cl-letf (((symbol-function 'sprite--call-and-read-direct) (lambda (&rest _) nil))
              ((symbol-function 'sprite--call-and-read-emacsclient)
               (lambda (&rest _) (setq ec-called t) 'ec-result)))
      (should (null (sprite--call-and-read "work.0.render" '(+ 1 2))))
      (should-not ec-called))))

(ert-deftest sprite/call-and-read-direct-falls-back-when-enabled ()
  "`sprite--call-and-read' retries via emacsclient when the direct call fails
and `sprite-communication-fallback' is non-nil."
  (let ((sprite-communication-backend 'direct)
        (sprite-communication-fallback t))
    (cl-letf (((symbol-function 'sprite--call-and-read-direct) (lambda (&rest _) nil))
              ((symbol-function 'sprite--call-and-read-emacsclient)
               (lambda (&rest _) 'ec-result)))
      (should (eq 'ec-result (sprite--call-and-read "work.0.render" '(+ 1 2)))))))

(ert-deftest sprite/call-and-read-direct-no-fallback-when-direct-succeeds ()
  "`sprite--call-and-read' does not fall back when the direct call already succeeded."
  (let ((sprite-communication-backend 'direct)
        (sprite-communication-fallback t)
        ec-called)
    (cl-letf (((symbol-function 'sprite--call-and-read-direct) (lambda (&rest _) 'direct-result))
              ((symbol-function 'sprite--call-and-read-emacsclient)
               (lambda (&rest _) (setq ec-called t) 'ec-result)))
      (should (eq 'direct-result (sprite--call-and-read "work.0.render" '(+ 1 2))))
      (should-not ec-called))))

(ert-deftest sprite/with-sprite-logs-and-returns-result ()
  "`with-sprite' (logged) logs sent/received and returns the result."
  (let (logged)
    (cl-letf (((symbol-function 'sprite--log)
               (lambda (_n dir _c) (push dir logged)))
              ((symbol-function 'sprite--call-and-read)
               (lambda (_n _f) 'the-result))
              ((symbol-function 'sprite--registry-get) (lambda (_) nil)))
      (should (eq 'the-result (with-sprite "work.0.render" (foo) :log t)))
      (should (member 'sent logged))
      (should (member 'received logged)))))

(ert-deftest sprite/with-sprite-logging-is-opt-in ()
  (let (logged)
    (cl-letf (((symbol-function 'sprite--log)
               (lambda (&rest args) (push args logged)))
              ((symbol-function 'sprite--call-and-read) (lambda (&rest _) 42))
              ((symbol-function 'sprite--registry-get) (lambda (_) nil)))
      (should (= 42 (with-sprite "test" (+ 1 2))))
      (should-not logged))))

(ert-deftest sprite/with-sprite-returns-nil-on-failure ()
  "`with-sprite' returns nil when `sprite--call' returns non-zero."
  (cl-letf (((symbol-function 'sprite--call) (lambda (&rest _) 1)))
    (should (null (with-sprite "work.0.render" t)))))

(ert-deftest sprite/with-sprite-reads-result ()
  "`with-sprite' reads and returns the emacsclient output."
  (cl-letf (((symbol-function 'sprite--call)
             (cl-function
              (lambda (_name _form &key buffer)
                (when buffer (with-current-buffer buffer (insert "t")))
                0))))
    (should (eq t (with-sprite "work.0.render" t)))))

;;;; Overview buffer

(ert-deftest sprite/format-uptime-nil ()
  (should (equal "?" (sprite--format-uptime nil))))

(ert-deftest sprite/format-uptime-seconds ()
  (should (equal "30s" (sprite--format-uptime 30.0))))

(ert-deftest sprite/format-uptime-minutes ()
  (should (equal "5m" (sprite--format-uptime 300.0))))

(ert-deftest sprite/format-uptime-hours ()
  (should (equal "2h" (sprite--format-uptime 7200.0))))

(ert-deftest sprite/format-uptime-days ()
  (should (equal "3d" (sprite--format-uptime (* 3 86400.0)))))

(ert-deftest sprite/format-uptime-boundary-59s ()
  (should (equal "59s" (sprite--format-uptime 59.0))))

(ert-deftest sprite/format-uptime-boundary-60s ()
  (should (equal "1m" (sprite--format-uptime 60.0))))

(ert-deftest sprite/list-mode-derived-from-tabulated-list ()
  (should (get 'sprite-list-mode 'derived-mode-parent)))

(ert-deftest sprite/list-info-shows-configured-backend ()
  "`sprite-list-info' reports `sprite-communication-backend' in its detail buffer."
  (let ((s (sprite--make :name "work.0.render" :idx 0
                         :parent "work" :unique-name "render"))
        (sprite-communication-backend 'direct))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (sprite-list-info)
      (let ((buf (get-buffer "*Sprite Info: work.0.render*")))
        (unwind-protect
            (should (string-match-p "Backend:\\s-+direct"
                                    (with-current-buffer buf (buffer-string))))
          (when (buffer-live-p buf) (kill-buffer buf)))))))

(ert-deftest sprite/build-list-entry-structure ()
  "build-list-entry returns (STRUCT VECTOR) with 8 columns."
  (cl-letf (((symbol-function 'sprite-list--query-buffer-count) (lambda (_) nil))
            ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
    (let ((s (sprite--make :name "work.0.render" :idx 0
                           :parent "work" :unique-name "render"
                           :tags '(pool) :spawned-by "scratch")))
      (let* ((entry (sprite-list--build-list-entry s))
             (id (car entry))
             (vec (cadr entry)))
        (should (sprite-p id))
        (should (= 8 (length vec)))
        (should (equal "0" (aref vec 0)))
        (should (equal "work.0.render" (aref vec 2)))
        (should (equal "pool" (aref vec 6)))
        (should (equal "scratch" (aref vec 7)))))))

(ert-deftest sprite/build-list-entry-uptime-nil-when-no-start ()
  (cl-letf (((symbol-function 'sprite-list--query-buffer-count) (lambda (_) nil)))
    (let ((s (sprite--make :name "work.0.render" :idx 0
                           :parent "work" :unique-name "render")))
      (let ((vec (cadr (sprite-list--build-list-entry s))))
        (should (equal "?" (aref vec 3)))))))

(ert-deftest sprite/build-list-entry-buffers-unknown ()
  (cl-letf (((symbol-function 'sprite-list--query-buffer-count) (lambda (_) nil)))
    (let ((s (sprite--make :name "work.0.render" :idx 0
                           :parent "work" :unique-name "render")))
      (let ((vec (cadr (sprite-list--build-list-entry s))))
        (should (equal "?" (aref vec 3)))))))

;;;; Running status

(ert-deftest sprite/known-dead-p-nil-when-unchecked ()
  "`sprite-list--known-dead-p' returns nil when running-status is nil."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should-not (sprite-list--known-dead-p)))))

(ert-deftest sprite/known-dead-p-nil-when-running ()
  "`sprite-list--known-dead-p' returns nil when sprite is known running."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :running-status 'running)))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should-not (sprite-list--known-dead-p)))))

(ert-deftest sprite/known-dead-p-true-when-dead ()
  "`sprite-list--known-dead-p' returns t when sprite is known dead."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :running-status 'dead)))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should (sprite-list--known-dead-p)))))

(ert-deftest sprite/list-check-sets-running-status ()
  "`sprite-list-check' sets running-status to 'running when ping succeeds."
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                           :unique-name "render")))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s))
                ((symbol-function 'sprite--running-p-async)
                 (lambda (_ cb &optional _t) (funcall cb t)))
                ((symbol-function 'sprite-list-refresh) #'ignore)
                ((symbol-function 'sprite-list--update-row-struct) #'ignore))
        (sprite-list-check)
        (should (eq 'running (sprite-running-status s)))))))

(ert-deftest sprite/list-check-sets-dead-status ()
  "`sprite-list-check' sets running-status to 'dead when ping fails."
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                           :unique-name "render")))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s))
                ((symbol-function 'sprite--running-p-async)
                 (lambda (_ cb &optional _t) (funcall cb nil)))
                ((symbol-function 'sprite-list-refresh) #'ignore)
                ((symbol-function 'sprite-list--update-row-struct) #'ignore))
        (sprite-list-check)
        (should (eq 'dead (sprite-running-status s)))))))

(ert-deftest sprite/can-open-frame-p-false-when-dead ()
  "`sprite-list--can-open-frame-p' returns nil for a known-dead sprite."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :running-status 'dead)))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should-not (sprite-list--can-open-frame-p)))))

(ert-deftest sprite/can-open-frame-p-true-when-unchecked ()
  "`sprite-list--can-open-frame-p' returns t when running status is unknown."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should (sprite-list--can-open-frame-p)))))

(ert-deftest sprite/can-open-frame-p-true-when-running ()
  "`sprite-list--can-open-frame-p' returns t when sprite is known running."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :running-status 'running)))
    (cl-letf (((symbol-function 'sprite-list--entry-at-point) (lambda () s)))
      (should (sprite-list--can-open-frame-p)))))

;;;; Transient key validation

(ert-deftest sprite/transient-no-duplicate-keys ()
  (require 'test-helper nil t)
  (when (fboundp 'transient-test/collect-keys)
    (let ((keys (transient-test/collect-keys 'sprite-list-menu)))
      (should (null (transient-test/duplicate-keys keys))))))

(ert-deftest sprite/transient-no-prefix-conflicts ()
  (require 'test-helper nil t)
  (when (fboundp 'transient-test/collect-keys)
    (let ((keys (transient-test/collect-keys 'sprite-list-menu)))
      (should (null (transient-test/key-prefix-conflicts keys))))))

;;;; CLI instance-id resolution

(ert-deftest sprite/resolve-instance-id-respects-cli-instance-id ()
  "`sprite-resolve-instance-id' returns `sprite-cli-instance-id' when set."
  (let ((sprite-instance-id nil)
        (sprite-cli-instance-id "worker"))
    (cl-letf (((symbol-function 'daemonp) (lambda () nil)))
      (should (equal "worker" (sprite-resolve-instance-id))))))

;;;; Fleet API

(ert-deftest sprite/controller-p-true-when-has-children ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
      (sprite--registry-put (sprite--make :name "work.0.render"
                                          :idx 0 :parent "work"))
      (should (sprite-controller-p)))))

(ert-deftest sprite/controller-p-false-when-empty ()
  (sprite-test/with-registry
    (should-not (sprite-controller-p))))

(ert-deftest sprite/controller-p-false-when-all-decommissioned ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) t)))
      (sprite--registry-put (sprite--make :name "work.0.render"
                                          :idx 0 :parent "work"))
      (should-not (sprite-controller-p)))))

(ert-deftest sprite/worker-p-true-for-sprite-name ()
  (let ((sprite-instance-id "work.0.render"))
    (should (sprite-worker-p))))

(ert-deftest sprite/worker-p-false-for-top-level ()
  (let ((sprite-instance-id "work"))
    (should-not (sprite-worker-p))))

(ert-deftest sprite/available-p-false-when-no-sprite ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
      (should-not (sprite-available-p)))))

(ert-deftest sprite/available-p-true-when-has-sprite ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
      (sprite--registry-put (sprite--make :name "work.0.render"
                                          :idx 0 :parent "work"))
      (should (sprite-available-p)))))

(ert-deftest sprite/get-next-returns-available-sprite ()
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
        (let ((result (sprite-get-next)))
          (should (sprite-p result))
          (should (equal "work.0.render" (sprite-name result))))))))

(ert-deftest sprite/get-next-nil-when-all-busy ()
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                           :last-contact (current-time))))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil))
                (sprite-active-threshold 3600))
        (should (null (sprite-get-next)))))))

(ert-deftest sprite/get-next-skips-non-running ()
  (sprite-test/with-registry
    (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
      (sprite--registry-put s)
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
        (should (null (sprite-get-next)))))))

(ert-deftest sprite/available-p-true-when-no-contact ()
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work")))
    (should (sprite--available-p s))))

(ert-deftest sprite/available-p-false-when-recent-contact ()
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :last-contact (current-time))))
    (let ((sprite-active-threshold 3600))
      (should-not (sprite--available-p s)))))

(ert-deftest sprite/available-p-true-when-old-contact ()
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :last-contact (time-subtract (current-time) 120))))
    (let ((sprite-active-threshold 30))
      (should (sprite--available-p s)))))

(ert-deftest sprite/running-p-ping-does-not-mark-sprite-busy ()
  "A successful liveness ping leaves `last-contact' untouched."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let ((s (sprite--make :name "work.0.worker-0" :idx 0 :parent "work")))
        (sprite--registry-put s)
        (cl-letf (((symbol-function 'sprite--call-and-read) (lambda (&rest _) t)))
          (should (sprite--running-p "work.0.worker-0"))
          (should (null (sprite-last-contact s)))
          (should (sprite--usable-p s)))))))

(ert-deftest sprite/usable-p-ignores-contact-from-its-own-liveness-ping ()
  "A liveness ping stamps `last-contact'; it must not make the sprite unusable."
  (sprite-test/with-temp-state-dir
    (let ((s (sprite--make :name "work.0.worker-0" :idx 0 :parent "work"))
          (sprite-active-threshold 30))
      (cl-letf (((symbol-function 'sprite--running-p)
                 (lambda (_)
                   (setf (sprite-last-contact s) (current-time))
                   t)))
        (should (sprite--usable-p s))
        (should-not (sprite--usable-p s))))))

(ert-deftest sprite/get-or-create-errors-at-max ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
              ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil))
              (sprite-active-threshold 3600))
      (let ((sprite-max-count 2))
        (sprite--registry-put (sprite--make :name "work.0.a" :idx 0 :parent "work"
                                            :last-contact (current-time)))
        (sprite--registry-put (sprite--make :name "work.1.b" :idx 1 :parent "work"
                                            :last-contact (current-time)))
        (should-error (sprite-get-or-create-next) :type 'user-error)))))

(ert-deftest sprite/get-or-create-fleet-returns-sprites ()
  (sprite-test/with-registry
    (let ((sprite-max-count 4))
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil))
                ((symbol-function 'sprite-create)
                 (lambda (name &rest _)
                   (let ((s (sprite--make :name (format "solo.0.%s" name) :idx 0 :parent "solo")))
                     (sprite--registry-put s)
                     s))))
        (let ((fleet (sprite-get-or-create-fleet 2)))
          (should (= 2 (length fleet))))))))

(ert-deftest sprite/get-or-create-fleet-skips-decommissioned-worker-names ()
  "Growing a fleet skips historic decommissioned worker names."
  (sprite-test/with-registry
    (let ((sprite-max-count 4)
          (sprite-active-threshold 3600)
          (created-names nil))
      (sprite--registry-put (sprite--make :name "work.0.pkg" :idx 0
                                          :parent "work" :unique-name "pkg"))
      (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                ((symbol-function 'sprite--next-idx) (lambda (&rest _) 1))
                ((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p)
                 (lambda (full) (equal full "work.1.worker-1")))
                ((symbol-function 'sprite-create)
                 (lambda (name &rest _)
                   (push name created-names)
                   (let ((s (sprite--make :name (format "work.1.%s" name)
                                          :idx 1 :parent "work" :unique-name name)))
                     (sprite--registry-put s)
                     s))))
        (let ((fleet (sprite-get-or-create-fleet 2)))
          (should (= 2 (length fleet)))
          (should (equal created-names '("worker"))))))))

(ert-deftest sprite/resolve-list-includes-children-for-controller ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
      (sprite--registry-put (sprite--make :name "work.0.render" :idx 0
                                          :parent "work"))
      (let ((list (sprite-resolve-list)))
        (should (= 1 (length list)))
        (should (equal "work.0.render" (sprite-name (car list))))))))

(ert-deftest sprite/resolve-list-includes-siblings-for-worker ()
  "A sprite (worker) sees sibling sprite from the same parent."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work.0.render"))
      (cl-letf (((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
        (sprite--registry-put (sprite--make :name "work.0.render" :idx 0
                                            :parent "work"))
        (sprite--registry-put (sprite--make :name "work.1.analysis" :idx 1
                                            :parent "work"))
        (let ((list (sprite-resolve-list)))
          (should (= 2 (length list))))))))

(ert-deftest sprite/resolve-list-excludes-decommissioned ()
  (sprite-test/with-registry
    (cl-letf (((symbol-function 'sprite--decommissioned-p)
               (lambda (name) (string= name "work.0.gone"))))
      (sprite--registry-put (sprite--make :name "work.0.gone" :idx 0
                                          :parent "work"))
      (sprite--registry-put (sprite--make :name "work.1.active" :idx 1
                                          :parent "work"))
      (let ((list (sprite-resolve-list)))
        (should (= 1 (length list)))
        (should (equal "work.1.active" (sprite-name (car list))))))))

;;;; State paths: sprite-conf-host-and-instance, sprite-state-file-prefix

(ert-deftest sprite/conf-host-and-instance-returns-two-element-list ()
  "`sprite-conf-host-and-instance' returns a list of exactly (HOSTNAME INSTANCE-ID)."
  (let ((sprite-instance-id "myinst"))
    (let ((result (sprite-conf-host-and-instance)))
      (should (listp result))
      (should (= 2 (length result)))
      (should (stringp (car result)))
      (should (equal "myinst" (cadr result))))))

(ert-deftest sprite/conf-host-and-instance-truncates-on-darwin ()
  "`sprite-conf-host-and-instance' uses only the first hostname component on Darwin."
  (let ((system-type 'darwin)
        (sprite-instance-id "myinst"))
    (cl-letf (((symbol-function 'sprite-system-name)
               (lambda () "host.local.example")))
      (should (equal "host" (car (sprite-conf-host-and-instance)))))))

(ert-deftest sprite/conf-host-and-instance-full-hostname-on-linux ()
  "`sprite-conf-host-and-instance' uses the full system-name on Linux."
  (let ((system-type 'gnu/linux)
        (sprite-instance-id "myinst"))
    (cl-letf (((symbol-function 'sprite-system-name)
               (lambda () "host.local.example")))
      (should (equal "host.local.example" (car (sprite-conf-host-and-instance)))))))

(ert-deftest sprite/state-file-prefix-basic-components ()
  "`sprite-state-file-prefix' produces HOSTNAME-INSTANCE-NAME for a normal user."
  (cl-letf (((symbol-function 'sprite-conf-host-and-instance)
             (lambda () (list "myhost" "myinst")))
            ((symbol-function 'file-symlink-p) (lambda (_) nil))
            (user-login-name "alice"))
    (should (equal "myhost-myinst-myfile"
                   (sprite-state-file-prefix "myfile")))))

(ert-deftest sprite/state-file-prefix-appends-username-for-root ()
  "`sprite-state-file-prefix' appends the username when running as root."
  (cl-letf (((symbol-function 'sprite-conf-host-and-instance)
             (lambda () (list "myhost" "myinst")))
            ((symbol-function 'file-symlink-p) (lambda (_) nil))
            (user-login-name "root"))
    (should (equal "myhost-myinst-myfile-root"
                   (sprite-state-file-prefix "myfile")))))

(ert-deftest sprite/state-file-prefix-appends-username-for-symlinked-dir ()
  "`sprite-state-file-prefix' appends username when `user-emacs-directory' is a symlink."
  (cl-letf (((symbol-function 'sprite-conf-host-and-instance)
             (lambda () (list "myhost" "myinst")))
            ((symbol-function 'file-symlink-p) (lambda (_) t))
            (user-login-name "alice"))
    (should (equal "myhost-myinst-myfile-alice"
                   (sprite-state-file-prefix "myfile")))))

;;;; sprite-mode — savehist wiring

(ert-deftest sprite/mode-enable-is-idempotent ()
  "Repeated enablement must not deserialize or scan the registry again."
  (let ((sprite-mode nil)
        (sprite-mode--active nil)
        (enable-count 0)
        (disable-count 0))
    (cl-letf (((symbol-function 'sprite-mode--enable)
               (lambda () (setq enable-count (1+ enable-count))))
              ((symbol-function 'sprite-mode--disable)
               (lambda () (setq disable-count (1+ disable-count)))))
      (sprite-mode 1)
      (sprite-mode 1)
      (should (= enable-count 1))
      (sprite-mode -1)
      (sprite-mode -1)
      (should (= disable-count 1))
      (sprite-mode 1)
      (should (= enable-count 2)))))

(ert-deftest sprite/mode-failed-enable-rolls-back ()
  "A failed activation removes partial registry integration."
  (let ((sprite-mode nil)
        (sprite-mode--active nil)
        cleaned)
    (cl-letf (((symbol-function 'sprite-mode--enable)
               (lambda () (error "Activation failed")))
              ((symbol-function 'sprite-mode--disable)
               (lambda () (setq cleaned t))))
      (should-error (sprite-mode 1))
      (should cleaned)
      (should-not sprite-mode)
      (should-not sprite-mode--active))))

(ert-deftest sprite/mode-reconciles-before-activating-definitions ()
  "Filesystem discovery must precede activation in both startup orders."
  (let ((savehist-mode t)
        (savehist-mode-hook nil)
        (savehist-save-hook nil)
        (savehist-additional-variables nil)
        (sprite-mode-map-prefix nil)
        calls)
    (cl-letf (((symbol-function 'sprite--registry-deserialize)
               (lambda () (push 'deserialize calls)))
              ((symbol-function 'sprite--discover-and-sync-registry)
               (lambda () (push 'discover calls)))
              ((symbol-function 'sprite-defs-activate)
               (lambda () (push 'activate calls))))
      (sprite-mode--enable)
      (should (equal (reverse calls) '(deserialize discover activate)))
      (setq calls nil)
      (run-hooks 'savehist-mode-hook)
      (should (equal (reverse calls) '(deserialize discover activate))))))

(defmacro sprite-test/with-isolated-mode-hooks (&rest body)
  "Run BODY with fresh, isolated savehist hook/variable state for `sprite-mode'."
  `(let (savehist-additional-variables savehist-save-hook savehist-mode-hook)
     ,@body))

(ert-deftest sprite/mode-enable-registers-savehist-variable ()
  "sprite-mode--enable adds sprite--registry-saved to savehist-additional-variables."
  (sprite-test/with-isolated-mode-hooks
   (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore))
     (sprite-mode--enable)
     (should (member 'sprite--registry-saved savehist-additional-variables)))))

(ert-deftest sprite/mode-disable-removes-savehist-variable ()
  "sprite-mode--disable removes sprite--registry-saved from savehist-additional-variables."
  (sprite-test/with-isolated-mode-hooks
   (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore))
     (sprite-mode--enable)
     (sprite-mode--disable)
     (should-not (member 'sprite--registry-saved savehist-additional-variables)))))

(ert-deftest sprite/mode-enable-registers-savehist-hooks ()
  "sprite-mode--enable hooks serialize/deserialize/activate/discovery onto savehist."
  (sprite-test/with-isolated-mode-hooks
   (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore))
     (sprite-mode--enable)
     (should (memq 'sprite--registry-serialize savehist-save-hook))
     (should (memq 'sprite--registry-deserialize savehist-mode-hook))
     (should (memq 'sprite-defs-activate savehist-mode-hook))
     (should (memq 'sprite--discover-and-sync-registry savehist-mode-hook)))))

(ert-deftest sprite/mode-disable-removes-savehist-hooks ()
  "sprite-mode--disable removes all hooks added by sprite-mode--enable."
  (sprite-test/with-isolated-mode-hooks
   (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore))
     (sprite-mode--enable)
     (sprite-mode--disable)
     (should-not (memq 'sprite--registry-serialize savehist-save-hook))
     (should-not (memq 'sprite--registry-deserialize savehist-mode-hook))
     (should-not (memq 'sprite-defs-activate savehist-mode-hook))
     (should-not (memq 'sprite--discover-and-sync-registry savehist-mode-hook)))))

(ert-deftest sprite/mode-enable-scans-for-active-sprites ()
  "sprite-mode--enable calls sprite--discover-and-sync-registry to populate the cache."
  (sprite-test/with-isolated-mode-hooks
   (let (called)
     (cl-letf (((symbol-function 'sprite--discover-and-sync-registry)
                (lambda () (setq called t))))
       (sprite-mode--enable)
       (should called)))))

(ert-deftest sprite/mode-enable-reconciles-immediately-when-savehist-already-active ()
  "sprite-mode--enable runs deserialize/activate immediately if savehist-mode is already on."
  (sprite-test/with-isolated-mode-hooks
   (let ((savehist-mode t) deserialize-called activate-called)
     (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore)
               ((symbol-function 'sprite--registry-deserialize)
                (lambda () (setq deserialize-called t)))
               ((symbol-function 'sprite-defs-activate)
                (lambda () (setq activate-called t))))
       (sprite-mode--enable)
       (should deserialize-called)
       (should activate-called)))))

(ert-deftest sprite/mode-enable-skips-immediate-reconcile-when-savehist-inactive ()
  "sprite-mode--enable does not call deserialize/activate directly when savehist-mode is off."
  (sprite-test/with-isolated-mode-hooks
   (let ((savehist-mode nil) deserialize-called)
     (cl-letf (((symbol-function 'sprite--discover-and-sync-registry) #'ignore)
               ((symbol-function 'sprite--registry-deserialize)
                (lambda () (setq deserialize-called t))))
       (sprite-mode--enable)
       (should-not deserialize-called)))))

(ert-deftest sprite/mode-map-binds-core-commands ()
  "sprite-mode-map binds the primary entry points to single keys."
  (should (eq #'sprite-create (keymap-lookup sprite-mode-command-map "c")))
  (should (eq #'sprite-list (keymap-lookup sprite-mode-command-map "l")))
  (should (eq #'sprite-open-frame (keymap-lookup sprite-mode-command-map "o")))
  (should (eq #'sprite-get-or-create-next (keymap-lookup sprite-mode-command-map "n"))))

;;;; sprite--provisional-p

(ert-deftest sprite/provisional-p-true-when-startup-and-no-idx ()
  "A struct with :startup set and no :idx is provisional."
  (let ((s (sprite--make :name "work.render" :parent "work"
                         :unique-name "render" :startup 'idle)))
    (should (sprite--provisional-p s))))

(ert-deftest sprite/provisional-p-false-when-idx-present ()
  "A struct with a numeric :idx is not provisional even if :startup is set."
  (let ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                         :unique-name "render" :startup 'idle)))
    (should-not (sprite--provisional-p s))))

(ert-deftest sprite/provisional-p-false-when-no-startup ()
  "A struct with no :startup is not provisional even without an :idx."
  (let ((s (sprite--make :name "work.render" :parent "work" :unique-name "render")))
    (should-not (sprite--provisional-p s))))

;;;; sprite-define

(ert-deftest sprite/define-creates-provisional-entry ()
  "`sprite-define' adds a provisional entry to the registry."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "worker")
      (should (= 1 (hash-table-count sprite--registry))))))

(ert-deftest sprite/define-uses-parent-dot-name-key ()
  "`sprite-define' keys the entry as PARENT.UNIQUE-NAME."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "worker")
      (should (sprite--registry-get "work.worker")))))

(ert-deftest sprite/define-stores-startup-mode ()
  "The :startup value is stored on the provisional struct."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "w" :startup 'sync)
      (let ((s (sprite--registry-get "work.w")))
        (should (eq 'sync (sprite-startup s)))))))

(ert-deftest sprite/define-defaults-startup-to-idle ()
  "`sprite-define' uses `idle' when :startup is omitted."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "w")
      (should (eq 'idle (sprite-startup (sprite--registry-get "work.w")))))))

(ert-deftest sprite/define-uses-explicit-parent ()
  ":parent overrides the current instance name."
  (sprite-test/with-registry
    (sprite-define :unique-name "w" :parent "other")
    (should (sprite--registry-get "other.w"))))

(ert-deftest sprite/define-idempotent-updates-startup ()
  "Calling `sprite-define' again with the same name updates :startup."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "w" :startup 'idle)
      (sprite-define :unique-name "w" :startup 'sync)
      (should (= 1 (hash-table-count sprite--registry)))
      (should (eq 'sync (sprite-startup (sprite--registry-get "work.w")))))))

(ert-deftest sprite/define-requires-unique-name ()
  "`sprite-define' signals `user-error' when :unique-name is omitted."
  (sprite-test/with-registry
    (should-error (sprite-define) :type 'user-error)))

;;;; sprite-defs-activate — promote case

(ert-deftest sprite/defs-activate-promotes-matching-real-sprite ()
  "When a real sprite with matching parent+unique-name exists, definitions promote it."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      ;; Provisional definition
      (sprite-define :unique-name "render" :startup 'sync)
      ;; Real sprite already in registry (simulate discovered/live)
      (sprite--registry-put (sprite--make :name "work.0.render" :idx 0
                                          :parent "work" :unique-name "render"))
      (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
        (sprite-defs-activate))
      ;; Provisional entry removed
      (should (null (sprite--registry-get "work.render")))
      ;; Real entry promoted: startup copied
      (let ((real (sprite--registry-get "work.0.render")))
        (should real)
        (should (eq 'sync (sprite-startup real)))))))

(ert-deftest sprite/defs-activate-leaves-other-instance-definitions-alone ()
  "Definitions for a different parent are not activated."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite-define :unique-name "w" :parent "other" :startup 'sync)
      (sprite-defs-activate)
      ;; Still in registry — parent mismatch, not our business
      (should (sprite--registry-get "other.w")))))

(ert-deftest sprite/defs-activate-no-op-when-no-definitions ()
  "`sprite-defs-activate' is silent on an empty or definition-free registry."
  (sprite-test/with-registry
    (let ((sprite-instance-id "work"))
      (sprite--registry-put (sprite--make :name "work.0.render" :idx 0
                                          :parent "work" :unique-name "render"))
      (sprite-defs-activate)
      (should (sprite--registry-get "work.0.render")))))

;;;; startup slot serialization

(ert-deftest sprite/startup-slot-survives-serialization ()
  "The :startup slot is preserved through serialize → deserialize."
  (sprite-test/with-registry
    (let* ((s (sprite--make :name "work.render" :parent "work"
                            :unique-name "render" :startup 'idle))
           (plist (sprite--struct-to-plist s))
           (restored (sprite--plist-to-struct plist)))
      (should (eq 'idle (sprite-startup restored))))))

(ert-deftest sprite/startup-slot-nil-survives-serialization ()
  "A nil :startup slot is preserved as nil through serialize → deserialize."
  (sprite-test/with-registry
    (let* ((s (sprite--make :name "work.0.render" :idx 0 :parent "work"
                            :unique-name "render"))
           (restored (sprite--plist-to-struct (sprite--struct-to-plist s))))
      (should (null (sprite-startup restored))))))


(ert-deftest sprite/execute-startup-operation-arity ()
  "Call zero-arg functions with no args and optional-arg functions with 1."
  (let ((calls nil))
    (sprite--execute-startup-operation (lambda () (push 'zero calls)))
    (sprite--execute-startup-operation (lambda (&optional arg) (push arg calls)))
    (should (equal (reverse calls) '(zero 1)))))

(ert-deftest sprite/execute-startup-operation-catches-error ()
  "Do not propagate errors raised by operations."
  (should (condition-case nil
              (progn
                (sprite--execute-startup-operation (lambda () (error "fail")))
                t)
            (error nil))))

(ert-deftest sprite/run-startup-operations-batch-sync ()
  "Non-interactive execution runs operations synchronously in order."
  (let ((order nil)
        (done nil)
        (noninteractive t))
    (sprite-run-startup-operations
     (list (lambda () (push 1 order))
           (lambda () (push 2 order)))
     :on-done (lambda () (setq done t)))
    (should (equal (reverse order) '(1 2)))
    (should (eq done t))))

(ert-deftest sprite/batch-startup-defaults-to-custom ()
  "Default to `sprite-startup-operations' when no list is passed."
  (let* ((order nil)
         (noninteractive t)
         (sprite-startup-operations (list (lambda () (push 'op order)))))
    (sprite-batch-startup)
    (should (equal order '(op)))))

(ert-deftest sprite/run-startup-operations-defaults-to-custom ()
  "Default to `sprite-startup-operations' when no list is passed via alias."
  (let* ((order nil)
         (noninteractive t)
         (sprite-startup-operations (list (lambda () (push 'op order)))))
    (sprite-run-startup-operations)
    (should (equal order '(op)))))

(ert-deftest sprite/run-startup-operations-with-run-after ()
  "sprite-run-startup-operations forwards :run-after to sprite-run-batch."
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
      (let ((cancel-fn (sprite-run-startup-operations :run-after 3.5 :delay 0.2)))
        (should (= (caar timers) 3.5))
        (funcall cancel-fn)
        (should (null timers))))))

(ert-deftest sprite/execute-startup-operation-timing-logged ()
  "Emit `logx' timing telemetry when `sprite' category level is `debug'."
  (let ((received nil)
        (logx-category-levels '((sprite . debug))))
    (logx-register-subscriber 'sprite-test-sub (lambda (ev) (push ev received)))
    (unwind-protect
        (progn
          (sprite--execute-startup-operation (lambda () 'done))
          (should (= 1 (length received)))
          (should (eq (plist-get (car received) :cat) 'sprite))
          (should (string-prefix-p "[startup] " (plist-get (car received) :msg))))
      (logx-unregister-subscriber 'sprite-test-sub))))

(ert-deftest sprite/execute-startup-operation-timing-skipped-when-disabled ()
  "Do not emit `logx' timing events when `sprite' level is below threshold."
  (let ((received nil)
        (logx-default-level 'info)
        (logx-category-levels '((sprite . info))))
    (logx-register-subscriber 'sprite-test-sub (lambda (ev) (push ev received)))
    (unwind-protect
        (progn
          (sprite--execute-startup-operation (lambda () 'done))
          (should (null received)))
      (logx-unregister-subscriber 'sprite-test-sub))))

;;;; Fleet restart-all and start-sprites commands

(ert-deftest sprite/restart-all-restarts-only-running-sprites ()
  "Restart only running sprites and return their full names."
  (sprite-test/with-registry
    (let ((restarted nil))
      (sprite--registry-put (sprite--make :name "work.0.a" :idx 0 :parent "work" :unique-name "a"))
      (sprite--registry-put (sprite--make :name "work.1.b" :idx 1 :parent "work" :unique-name "b"))
      (sprite--registry-put (sprite--make :name "work.2.c" :idx 2 :parent "work" :unique-name "c"))
      (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil))
                ((symbol-function 'sprite--running-p)
                 (lambda (name) (member name '("work.0.a" "work.1.b"))))
                ((symbol-function 'sprite-restart)
                 (lambda (name) (push name restarted))))
        (let ((res (sprite-restart-all)))
          (should (= (length res) 2))
          (should (member "work.0.a" res))
          (should (member "work.1.b" res))
          (should-not (member "work.2.c" res))
          (should (equal (sort (copy-sequence restarted) #'string<)
                         '("work.0.a" "work.1.b"))))))))

(ert-deftest sprite/restart-all-empty-returns-nil ()
  "Return nil without invoking `sprite-restart' when no sprites are running."
  (sprite-test/with-registry
    (let ((called nil))
      (cl-letf (((symbol-function 'sprite--running-list) (lambda () nil))
                ((symbol-function 'sprite-restart) (lambda (_) (setq called t))))
        (should-not (sprite-restart-all))
        (should-not called)))))

(ert-deftest sprite/restart-all-continues-on-error ()
  "Continue restarting remaining sprites when one restart fails."
  (sprite-test/with-registry
    (let ((s1 (sprite--make :name "work.0.a" :idx 0 :parent "work" :unique-name "a"))
          (s2 (sprite--make :name "work.1.b" :idx 1 :parent "work" :unique-name "b")))
      (cl-letf (((symbol-function 'sprite--running-list) (lambda () (list s1 s2)))
                ((symbol-function 'sprite-restart)
                 (lambda (name)
                   (when (equal name "work.0.a")
                     (error "boom")))))
        (should (equal (sprite-restart-all) '("work.1.b")))))))

(ert-deftest sprite/start-sprites-starts-requested-count ()
  "Start N worker sprites, skipping historic decommissioned worker names."
  (sprite-test/with-registry
    (let ((sprite-max-count 4)
          (next-idx 1)
          (created-names nil))
      (sprite--registry-put (sprite--make :name "work.0.pkg" :idx 0 :parent "work" :unique-name "pkg"))
      (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                ((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p)
                 (lambda (full) (equal full "work.1.worker-1")))
                ((symbol-function 'sprite--next-idx) (lambda (_) next-idx))
                ((symbol-function 'sprite-create)
                 (lambda (name &rest _)
                   (push name created-names)
                   (let* ((idx next-idx)
                          (s (sprite--make :name (format "work.%d.%s" idx name)
                                           :idx idx :parent "work" :unique-name name)))
                     (setq next-idx (1+ idx))
                     (sprite--registry-put s)
                     s))))
        (let ((res (sprite-start-sprites 2)))
          (should (= (length res) 2))
          (should (equal (nreverse created-names) '("worker" "worker")))
          (should (equal (mapcar #'sprite-name res)
                         '("work.1.worker" "work.2.worker"))))))))

(ert-deftest sprite/start-sprites-caps-at-max-count-and-validates ()
  "Validate count and enforce `sprite-max-count' capacity."
  (should-error (sprite-start-sprites 0) :type 'user-error)
  (should-error (sprite-start-sprites -2) :type 'user-error)
  (should-error (sprite-start-sprites "2") :type 'user-error)
  (sprite-test/with-registry
    (let ((sprite-max-count 2)
          (created-names nil)
          (next-idx 1))
      (sprite--registry-put (sprite--make :name "work.0.pkg" :idx 0 :parent "work" :unique-name "pkg"))
      (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                ((symbol-function 'sprite--running-p) (lambda (_) t))
                ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil))
                ((symbol-function 'sprite--next-idx) (lambda (_) next-idx))
                ((symbol-function 'sprite-create)
                 (lambda (name &rest _)
                   (push name created-names)
                   (let* ((idx next-idx)
                          (s (sprite--make :name (format "work.%d.%s" idx name)
                                           :idx idx :parent "work" :unique-name name)))
                     (setq next-idx (1+ idx))
                     (sprite--registry-put s)
                     s))))
        ;; Requesting 3 with capacity 1 starts 1
        (let ((res (sprite-start-sprites 3)))
          (should (= (length res) 1))
          (should (equal created-names '("worker"))))
        ;; Now at max-count (2): signals user-error
        (should-error (sprite-start-sprites 1) :type 'user-error)))))

(ert-deftest sprite/mode-map-and-list-map-bind-fleet-commands ()
  "Both `sprite-mode-command-map' and `sprite-list-mode-map' bind R and S."
  (should (eq #'sprite-restart-all (keymap-lookup sprite-mode-command-map "R")))
  (should (eq #'sprite-start-sprites (keymap-lookup sprite-mode-command-map "S")))
  (should (eq #'sprite-reset (keymap-lookup sprite-mode-command-map "u")))
  (should (eq #'sprite-wipe (keymap-lookup sprite-mode-command-map "w")))
  (should (eq #'sprite-wipe-decommissioned (keymap-lookup sprite-mode-command-map "W")))
  (should (eq #'sprite-list-restart-all (keymap-lookup sprite-list-mode-map "R")))
  (should (eq #'sprite-list-start-sprites (keymap-lookup sprite-list-mode-map "S")))
  (should-not (keymap-lookup sprite-list-mode-map "D"))
  (should-not (keymap-lookup sprite-list-mode-map "W"))
  (should (eq #'sprite-list-toggle-decommissioned (keymap-lookup sprite-list-mode-map "l d")))
  (should (eq #'sprite-list-reset (keymap-lookup sprite-list-mode-map "u")))
  (should (eq #'sprite-list-wipe (keymap-lookup sprite-list-mode-map "w")))
  (should (eq #'sprite-list-wipe-decommissioned (keymap-lookup sprite-list-mode-map "l w")))
  (require 'test-helper nil t)
  (when (fboundp 'transient-test/collect-keys)
    (let ((keys (transient-test/collect-keys 'sprite-list-menu)))
      (should (member "ld" keys))
      (should (member "lw" keys))
      (should-not (member "D" keys))
      (should-not (member "W" keys)))))

;;;; Decommissioned sprite reset and wipe

(ert-deftest sprite/decommissioned-list-filters-by-parent ()
  "Return sorted decommissioned sprite names, optionally filtered by parent."
  (sprite-test/with-temp-state-dir
    (let ((d1 (file-name-concat (sprite-state-directory) "work.1.b"))
          (d2 (file-name-concat (sprite-state-directory) "work.0.a"))
          (d3 (file-name-concat (sprite-state-directory) "other.0.c"))
          (d4 (file-name-concat (sprite-state-directory) "work.2.live")))
      (dolist (d (list d1 d2 d3 d4))
        (make-directory d))
      (dolist (d (list d1 d2 d3))
        (write-region "" nil (file-name-concat d "DECOMMISSIONED")))
      (should (equal (sprite--decommissioned-list)
                     '("other.0.c" "work.0.a" "work.1.b")))
      (should (equal (sprite--decommissioned-list "work")
                     '("work.0.a" "work.1.b"))))))

(ert-deftest sprite/reset-removes-marker-and-clears-runtime-fields ()
  "`sprite-reset' deletes the DECOMMISSIONED marker and allows reuse."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((full "work.0.render")
             (s (sprite--make :name full :idx 0 :parent "work" :unique-name "render"
                              :pid 12345 :running-status 'dead)))
        (sprite--registry-put s)
        (sprite--ensure-state-dir full)
        (should (sprite--write-decommissioned-file full))
        (should (sprite--decommissioned-p full))
        (should (equal (sprite-reset "render") full))
        (should-not (sprite--decommissioned-p full))
        (should (file-directory-p (sprite-state-directory :full-name full)))
        (should-not (sprite-pid s))
        (should-not (sprite-running-status s))
        (cl-letf (((symbol-function 'sprite-stop) #'ignore)
                  ((symbol-function 'sprite--spawn) (lambda (name) (sprite--registry-get name))))
          (sprite-restart "render")
          (should (sprite-start-time s)))
        (should-error (sprite-reset "render") :type 'user-error)))))

(ert-deftest sprite/wipe-deletes-dir-registry-and-dead-log-buffer ()
  "`sprite-wipe' deletes state directory, registry entry, and log buffer."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((full "work.0.gone")
             (dir (sprite-state-directory :full-name full))
             (log-buf (get-buffer-create (sprite--log-buffer-name full))))
        (unwind-protect
            (progn
              (sprite--registry-put (sprite--make :name full :idx 0 :parent "work"
                                                  :unique-name "gone" :state-dir dir))
              (sprite--ensure-state-dir full)
              (write-region "stale" nil (file-name-concat dir "extra.txt"))
              (should (sprite--write-decommissioned-file full))
              (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) nil)))
                (should (equal (sprite-wipe full) full)))
              (should-not (file-exists-p dir))
              (should-not (sprite--registry-get full))
              (should-not (buffer-live-p log-buf)))
          (when (buffer-live-p log-buf)
            (kill-buffer log-buf)))))))

(ert-deftest sprite/wipe-refuses-running-or-live-sprite ()
  "`sprite-wipe' refuses non-decommissioned or still-running sprites."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let ((live "work.0.live")
            (running-decomm "work.1.running"))
        (sprite--ensure-state-dir live)
        (should-error (sprite-wipe live) :type 'user-error)
        (sprite--ensure-state-dir running-decomm)
        (sprite--write-decommissioned-file running-decomm)
        (cl-letf (((symbol-function 'sprite--running-p) (lambda (_) t)))
          (should-error (sprite-wipe running-decomm) :type 'user-error))))))

(ert-deftest sprite/wipe-decommissioned-scopes-by-parent-and-all-parents ()
  "`sprite-wipe-decommissioned' wipes current parent by default, all with arg."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (dolist (full '("work.0.a" "work.1.b" "other.0.c" "work.2.live"))
        (sprite--ensure-state-dir full))
      (dolist (full '("work.0.a" "work.1.b" "other.0.c"))
        (sprite--write-decommissioned-file full))
      (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                ((symbol-function 'sprite--running-p) (lambda (_) nil)))
        (should (equal (sprite-wipe-decommissioned) '("work.0.a" "work.1.b")))
        (should-not (file-exists-p (sprite-state-directory :full-name "work.0.a")))
        (should-not (file-exists-p (sprite-state-directory :full-name "work.1.b")))
        (should (file-exists-p (sprite-state-directory :full-name "other.0.c")))
        (should (file-exists-p (sprite-state-directory :full-name "work.2.live")))
        (should (equal (sprite-wipe-decommissioned t) '("other.0.c")))
        (should-not (file-exists-p (sprite-state-directory :full-name "other.0.c")))))))

(ert-deftest sprite/list-toggle-and-actions-for-decommissioned ()
  "Overview buffer can show, reset, and wipe decommissioned sprites."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((full "work.0.old")
             (s (sprite--make :name full :idx 0 :parent "work" :unique-name "old"))
             (buf (get-buffer-create "*sprite-list-decomm-test*")))
        (unwind-protect
            (progn
              (sprite--registry-put s)
              (sprite--ensure-state-dir full)
              (sprite--write-decommissioned-file full)
              (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                        ((symbol-function 'sprite-list--hydrate-async) #'ignore)
                        ((symbol-function 'sprite--running-p) (lambda (_) nil))
                        ((symbol-function 'sprite--running-p-async)
                         (lambda (_ cb &optional _t) (funcall cb nil)))
                        ((symbol-function 'sprite--eval-emacsclient-async)
                         (lambda (_ _ _ cb) (funcall cb 0 "")))
                        ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                (with-current-buffer buf
                  (sprite-list-mode)
                  (sprite-list-refresh)
                  (should-not (string-match-p "work\\.0\\.old" (buffer-string)))
                  (sprite-list-toggle-decommissioned)
                  (should (string-match-p "work\\.0\\.old" (buffer-string)))
                  (should (string-match-p "(decommissioned)" (buffer-string)))
                  (goto-char (point-min))
                  (should (search-forward "work.0.old" nil t))
                  (beginning-of-line)
                  (sprite-list-reset)
                  (should-not (sprite--decommissioned-p full))
                  (sprite--write-decommissioned-file full)
                  (sprite-list-refresh)
                  (goto-char (point-min))
                  (should (search-forward "work.0.old" nil t))
                  (beginning-of-line)
                  (sprite-list-wipe)
                  (should-not (file-exists-p (sprite-state-directory :full-name full)))
                  (sprite--ensure-state-dir full)
                  (sprite--write-decommissioned-file full)
                  (sprite-list-refresh)
                  (should (string-match-p "work\\.0\\.old" (buffer-string)))
                  (sprite-list-wipe-decommissioned)
                  (should-not (file-exists-p (sprite-state-directory :full-name full)))
                  (should-not (string-match-p "work\\.0\\.old" (buffer-string))))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest sprite/cleanup-stale-dry-run-and-cleanup ()
  "`sprite-cleanup-stale' cleans empty/marker dirs and refused server files."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((server-auth-dir (file-name-as-directory (make-temp-file "sprite-srv-" t)))
             (sprite-instance-id "work.6.wt-self")
             (empty-dir (sprite-state-directory :full-name "work.1.empty"))
             (marker-dir (sprite-state-directory :full-name "work.2.marker"))
             (real-dir (sprite-state-directory :full-name "work.3.real"))
             (live-dir (sprite-state-directory :full-name "work.4.live"))
             (prot-dir (sprite-state-directory :full-name "work.6.wt-self"))
             (sym-target (make-temp-file "sprite-sym-tgt-" t))
             (sym-dir (directory-file-name (sprite-state-directory :full-name "work.5.sym")))
             (srv (make-network-process :name "sprite-test-srv" :server t :host 'local
                                        :service t :noquery t :family 'ipv4))
             (live-port (process-contact srv :service))
             (dead-srv (make-network-process :name "sprite-test-dead" :server t :host 'local
                                             :service t :noquery t :family 'ipv4))
             (dead-port (process-contact dead-srv :service))
             (stale-file (expand-file-name "work.1.empty" server-auth-dir))
             (live-file (expand-file-name "work.4.live" server-auth-dir))
             (prot-file (expand-file-name "work" server-auth-dir)))
        (delete-process dead-srv)
        (unwind-protect
            (progn
              (make-directory empty-dir t)
              (make-directory marker-dir t)
              (write-region "" nil (expand-file-name "DECOMMISSIONED" marker-dir))
              (make-directory real-dir t)
              (write-region "keep" nil (expand-file-name "data.el" real-dir))
              (make-directory live-dir t)
              (make-directory prot-dir t)
              (make-symbolic-link sym-target sym-dir)
              (sprite--registry-put (sprite--make :name "work.1.empty" :idx 1 :parent "work"))
              (sprite--registry-put (sprite--make :name "work.2.marker" :idx 2 :parent "work"))
              (write-region (format "127.0.0.1:%s 1\nk" dead-port) nil stale-file)
              (write-region (format "127.0.0.1:%s 1\nk" live-port) nil live-file)
              (write-region (format "127.0.0.1:%s 1\nk" dead-port) nil prot-file)
              (cl-letf (((symbol-function 'sprite--running-p)
                         (lambda (full) (equal full "work.4.live"))))
                ;; Dry-run reports without deleting.
                (let ((dry (sprite-cleanup-stale t)))
                  (should (eq t (plist-get dry :dry-run)))
                  (should (= 2 (length (plist-get dry :found))))
                  (should (= 0 (length (plist-get dry :removed))))
                  (should (equal (list stale-file) (plist-get dry :stale-server-files)))
                  (should (file-directory-p empty-dir))
                  (should (file-directory-p marker-dir))
                  (should (file-exists-p stale-file))
                  (should (sprite--registry-get "work.1.empty")))
                ;; Actual cleanup removes empty/marker dirs, registry entries, and stale file.
                (let ((res (sprite-cleanup-stale nil)))
                  (should-not (plist-get res :dry-run))
                  (should (= 2 (length (plist-get res :removed))))
                  (should-not (file-exists-p empty-dir))
                  (should-not (file-exists-p marker-dir))
                  (should-not (file-exists-p stale-file))
                  (should-not (sprite--registry-get "work.1.empty"))
                  (should-not (sprite--registry-get "work.2.marker"))
                  (should (file-directory-p real-dir))
                  (should (file-directory-p live-dir))
                  (should (file-directory-p prot-dir))
                  (should (file-symlink-p sym-dir))
                  (should (file-directory-p sym-target))
                  (should (file-exists-p live-file))
                  (should (file-exists-p prot-file)))))
          (delete-process srv)
          (delete-directory server-auth-dir t)
          (delete-directory sym-target t))))))

;;;; Terminal frame support

(ert-deftest sprite/resolve-terminal-command-expands-presets ()
  "Terminal presets expand placeholders and splice emacsclient address args."
  (let ((server-use-tcp nil)
        (sprite-terminal-default-config "ghostty")
        (sprite-terminal-title-format "emacs.%s"))
    (let ((res (sprite--resolve-terminal-command "work.0.edit")))
      (should (equal (plist-get res :command)
                     '("ghostty" "+new-window" "--title=emacs.work.0.edit"
                       "-e" "emacsclient" "--tty" "--socket-name" "work.0.edit")))))
  (let ((server-use-tcp t)
        (sprite-terminal-title-format "term:%s"))
    (let ((res (sprite--resolve-terminal-command "work.0.edit" "alacritty")))
      (should (equal (plist-get res :command)
                     '("alacritty" "msg" "create-window" "--title" "term:work.0.edit"
                       "--command" "emacsclient" "--tty" "--server-file" "work.0.edit")))))
  (let* ((sprite-terminal-configs
          `(("custom" . ,(lambda (name title addr)
                           (append (list "my-term" title name) addr))))))
    (let ((server-use-tcp nil))
      (should (equal (plist-get (sprite--resolve-terminal-command "w" "custom") :command)
                     '("my-term" "emacs.w" "w" "--socket-name" "w")))))
  (should-error (sprite--resolve-terminal-command "work.0.edit" "nonexistent")
                :type 'user-error))

(ert-deftest sprite/open-terminal-frame-launches-and-validates ()
  "`sprite-open-terminal-frame' checks executable and invokes start-process."
  (let ((server-use-tcp nil)
        (sprite-terminal-default-config "ghostty")
        (started nil)
        (s (sprite--make :name "work.0.term" :idx 0 :parent "work")))
    (cl-letf (((symbol-function 'executable-find) (lambda (_) nil)))
      (should-error (sprite-open-terminal-frame s) :type 'user-error))
    (cl-letf (((symbol-function 'executable-find) (lambda (exe) (concat "/usr/bin/" exe)))
              ((symbol-function 'start-process)
               (lambda (name buf prog &rest args)
                 (setq started (list name (buffer-name buf) prog args))
                 nil)))
      (unwind-protect
          (progn
            (sprite-open-terminal-frame s)
            (should (equal (nth 0 started) "sprite-tty-frame-work.0.term"))
            (should (equal (nth 1 started) "*sprite:work.0.term*"))
            (should (equal (nth 2 started) "ghostty"))
            (should (equal (nth 3 started)
                           '("+new-window" "--title=emacs.work.0.term"
                             "-e" "emacsclient" "--tty" "--socket-name" "work.0.term"))))
        (when-let* ((buf (get-buffer "*sprite:work.0.term*")))
          (kill-buffer buf))))))

(ert-deftest sprite/list-terminal-frame-commands-and-bindings ()
  "Keymaps and list commands support opening terminal frames."
  (should (eq #'sprite-open-terminal-frame (keymap-lookup sprite-mode-command-map "t")))
  (should (eq #'sprite-list-open-terminal-frame (keymap-lookup sprite-list-mode-map "T")))
  (should (eq #'sprite-list-open-terminal-frame-choose (keymap-lookup sprite-list-mode-map "F")))
  (let ((s (sprite--make :name "work.0.term" :idx 0 :parent "work"))
        (calls nil)
        (sprite-terminal-default-config "ghostty"))
    (cl-letf (((symbol-function 'sprite-list--frame-target-at-point) (lambda () s))
              ((symbol-function 'sprite--read-terminal-config) (lambda () "kitty"))
              ((symbol-function 'sprite-open-terminal-frame)
               (lambda (target &optional cfg _addr)
                 (push (list (sprite-name target) cfg) calls))))
      (sprite-list-open-terminal-frame)
      (sprite-list-open-terminal-frame-choose)
      (should (equal (nreverse calls)
                     '(("work.0.term" "ghostty")
                       ("work.0.term" "kitty")))))))

;;;; Unified all-Emacses discovery and filtering

(ert-deftest sprite/parse-emacs-args-variants ()
  "Parse daemon names, instance IDs, and batch flags from argv strings."
  (should (equal (sprite--parse-emacs-args "emacs --daemon=tychoish --chdir /tmp")
                 '(:daemon-name "tychoish" :daemon-p t :instance-id nil :batch-p nil)))
  (should (equal (sprite--parse-emacs-args "/usr/bin/emacs --bg-daemon=solo.6.worker-0")
                 '(:daemon-name "solo.6.worker-0" :daemon-p t :instance-id nil :batch-p nil)))
  (should (equal (sprite--parse-emacs-args "emacs --daemon")
                 '(:daemon-name "server" :daemon-p t :instance-id nil :batch-p nil)))
  (should (equal (sprite--parse-emacs-args "emacs --id=custom --debug-init")
                 '(:daemon-name nil :daemon-p nil :instance-id "custom" :batch-p nil)))
  (should (equal (sprite--parse-emacs-args "emacs --batch -Q --eval nil")
                 '(:daemon-name nil :daemon-p nil :instance-id nil :batch-p t))))

(ert-deftest sprite/discover-all-instances-merges-without-polluting-registry ()
  "System-wide discovery finds managed, other-daemon, and external Emacses."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((managed (sprite--make :name "work.0.worker" :idx 0
                                    :parent "work" :unique-name "worker"))
             (other-dirs (list (list :name "solo.0.helper" :parent "solo" :idx 0
                                     :unique-name "helper" :state-dir "/tmp/solo.0.helper"
                                     :decommissioned nil)))
             (procs (list (list :pid 101 :name "work.0.worker" :daemon-p t
                                :args "emacs --daemon=work.0.worker" :start-time '(0 0 0 0))
                          (list :pid 202 :name "tychoish" :daemon-p t
                                :args "emacs --daemon=tychoish" :start-time '(0 0 0 0))
                          (list :pid 303 :name "solo.0.helper" :daemon-p t
                                :args "emacs --daemon=solo.0.helper" :start-time '(0 0 0 0))
                          (list :pid 404 :name nil :daemon-p nil
                                :args "emacs --debug-init" :start-time '(0 0 0 0))))
             (endpoints (list (list :name "hud" :server-type 'tcp
                                    :server-file "/tmp/server/hud" :live t))))
        (sprite--registry-put managed)
        (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                  ((symbol-function 'sprite--discover-state-dirs) (lambda () nil))
                  ((symbol-function 'sprite--list-emacs-processes) (lambda () procs))
                  ((symbol-function 'sprite--discover-server-endpoints) (lambda () endpoints))
                  ((symbol-function 'sprite--discover-other-state-dirs) (lambda () other-dirs)))
          (let* ((all (sprite-discover-all-instances))
                 (by-name (mapcar (lambda (s) (cons (sprite-name s) s)) all)))
            ;; Registry stays scoped to our managed sprite only.
            (should (= 1 (length (sprite--registry-all))))
            (should (eq 'self (sprite-origin (cdr (assoc "work" by-name)))))
            (should (null (sprite-origin (cdr (assoc "work.0.worker" by-name)))))
            (should (= 101 (sprite-pid (cdr (assoc "work.0.worker" by-name)))))
            (should (eq 'other-sprite (sprite-origin (cdr (assoc "solo.0.helper" by-name)))))
            (should (eq 'external-daemon (sprite-origin (cdr (assoc "tychoish" by-name)))))
            (should (eq 'external-daemon (sprite-origin (cdr (assoc "hud" by-name)))))
            (should (eq 'tcp (sprite-server-type (cdr (assoc "hud" by-name)))))
            (should (eq 'external-process
                        (sprite-origin (cdr (assoc "emacs[pid:404]" by-name)))))))))))

(ert-deftest sprite/list-displays-external-and-filters ()
  "`sprite-list' distinguishes external instances and supports role/daemon/status filters."
  (let* ((self (sprite--make :name "work" :unique-name "work" :pid 100
                             :running-status 'running :origin 'self))
         (managed (sprite--make :name "work.0.w" :idx 0 :parent "work"
                                :unique-name "w" :pid 101 :running-status 'running))
         (other (sprite--make :name "solo.0.h" :idx 0 :parent "solo"
                              :unique-name "h" :pid 202 :running-status 'running
                              :origin 'other-sprite))
         (ext-daemon (sprite--make :name "hud" :unique-name "hud" :pid 303
                                   :running-status 'running :origin 'external-daemon
                                   :server-type 'tcp :server-file "/tmp/hud"))
         (ext-dead (sprite--make :name "old-daemon" :unique-name "old-daemon"
                                 :running-status 'dead :origin 'external-daemon))
         (ext-proc (sprite--make :name "emacs[pid:404]" :unique-name "emacs[pid:404]"
                                 :pid 404 :running-status 'running
                                 :origin 'external-process))
         (instances (list self managed other ext-daemon ext-dead ext-proc))
         (buf (get-buffer-create "*sprite-list-filter-test*")))
    (unwind-protect
        (cl-letf (((symbol-function 'sprite-discover-all-instances-fast) (lambda (&optional _) instances))
                  ((symbol-function 'sprite-list--hydrate-async) #'ignore)
                  ((symbol-function 'sprite--decommissioned-p) (lambda (_) nil)))
          (with-current-buffer buf
            (sprite-list-mode)
            (sprite-list-refresh)
            (let ((text (buffer-string)))
              (should (string-match-p "work\\.0\\.w" text))
              (should (string-match-p "solo\\.0\\.h" text))
              (should (string-match-p "hud" text))
              (should (string-match-p "emacs\\[pid:404\\]" text))
              (should (string-match-p "(external)" text))
              (should (string-match-p "daemon:solo" text)))
            ;; External daemon allows frame, refuses managed lifecycle actions.
            (goto-char (point-min))
            (should (search-forward "hud" nil t))
            (beginning-of-line)
            (should-not (sprite-list--sprite-at-point-p))
            (should (sprite-list--can-open-frame-p))
            (should-error (sprite-list--sprite-at-point) :type 'user-error)
            ;; Standalone process cannot open frame.
            (goto-char (point-min))
            (should (search-forward "emacs[pid:404]" nil t))
            (beginning-of-line)
            (should-not (sprite-list--can-open-frame-p))
            ;; Role filter: managed
            (sprite-list-filter-role 'managed)
            (should (string-match-p "work\\.0\\.w" (buffer-string)))
            (should-not (string-match-p "hud" (buffer-string)))
            (should-not (string-match-p "solo\\.0\\.h" (buffer-string)))
            ;; Role filter: external
            (sprite-list-filter-role 'external)
            (should-not (string-match-p "work\\.0\\.w" (buffer-string)))
            (should (string-match-p "hud" (buffer-string)))
            (should (string-match-p "solo\\.0\\.h" (buffer-string)))
            ;; Daemon filter: solo
            (sprite-list-clear-filters)
            (sprite-list-filter-daemon "solo")
            (should (string-match-p "solo\\.0\\.h" (buffer-string)))
            (should-not (string-match-p "work\\.0\\.w" (buffer-string)))
            (should-not (string-match-p "hud" (buffer-string)))
            ;; Status filter: stopped
            (sprite-list-clear-filters)
            (sprite-list-filter-status 'stopped)
            (should (string-match-p "old-daemon" (buffer-string)))
            (should-not (string-match-p "work\\.0\\.w" (buffer-string)))
            ;; Clear filters restores all
            (sprite-list-clear-filters)
            (should (string-match-p "work\\.0\\.w" (buffer-string)))
            (should (string-match-p "hud" (buffer-string)))))
      (when (buffer-live-p buf)
        (kill-buffer buf)))))

(ert-deftest sprite/clix-id-flag ()
  "The `--id' clix flag sets `sprite-cli-instance-id' and autoloads cleanly."
  (should (fboundp 'cli/sprite-id))
  (should (memq 'cli/sprite-id command-line-functions))
  (let ((sprite-cli-instance-id nil))
    (dlet ((argi "--id=my-instance"))
      (should (cli/sprite-id))
      (should (equal sprite-cli-instance-id "my-instance"))))
  (let ((sprite-cli-instance-id nil))
    (dlet ((argi "--id")
           (command-line-args-left '("other-instance")))
      (should (cli/sprite-id))
      (should (equal sprite-cli-instance-id "other-instance"))
      (should (null command-line-args-left)))))

(ert-deftest sprite/list-decommission-preserves-cursor-and-view ()
  "Decommissioning a sprite keeps point on next/previous item without re-snapping."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((s1 (sprite--make :name "work.0.alpha" :idx 0 :parent "work"
                               :unique-name "alpha" :running-status 'dead))
             (s2 (sprite--make :name "work.1.beta" :idx 1 :parent "work"
                               :unique-name "beta" :running-status 'dead))
             (s3 (sprite--make :name "work.2.gamma" :idx 2 :parent "work"
                               :unique-name "gamma" :running-status 'dead))
             (buf (get-buffer-create "*sprite-list-pos-test*")))
        (unwind-protect
            (progn
              (dolist (s (list s1 s2 s3))
                (sprite--registry-put s)
                (sprite--ensure-state-dir (sprite-name s)))
              (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                        ((symbol-function 'sprite-list--hydrate-async) #'ignore)
                        ((symbol-function 'sprite--running-p) (lambda (_) nil))
                        ((symbol-function 'sprite--running-p-async)
                         (lambda (_ cb &optional _t) (funcall cb nil)))
                        ((symbol-function 'sprite--eval-emacsclient-async)
                         (lambda (_ _ _ cb) (funcall cb 0 "")))
                        ((symbol-function 'sprite--list-emacs-processes) (lambda () nil))
                        ((symbol-function 'sprite--discover-endpoints-fast) (lambda () nil))
                        ((symbol-function 'sprite--discover-other-state-dirs) (lambda () nil))
                        ((symbol-function 'sprite-stop) #'ignore)
                        ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                (with-current-buffer buf
                  (sprite-list-mode)
                  (sprite-list-refresh)
                  (goto-char (point-min))
                  (should (search-forward "work.1.beta" nil t))
                  (beginning-of-line)
                  ;; Decommission middle entry -> point lands on next entry (gamma).
                  (sprite-list-decommission)
                  (should (equal "work.2.gamma"
                                 (sprite-name (sprite-list--entry-at-point))))
                  ;; Decommission last entry -> point lands on previous entry (alpha).
                  (sprite-list-decommission)
                  (should (equal "work.0.alpha"
                                 (sprite-name (sprite-list--entry-at-point)))))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest sprite/list-mark-unused-and-cleanup ()
  "Sprite list supports marking, bulk decommissioning, and cleanup of unused sprites."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((live (sprite--make :name "work.0.live" :idx 0 :parent "work"
                                 :unique-name "live" :running-status 'running))
             (dead1 (sprite--make :name "work.1.dead1" :idx 1 :parent "work"
                                  :unique-name "dead1" :running-status 'dead))
             (dead2 (sprite--make :name "work.2.dead2" :idx 2 :parent "work"
                                  :unique-name "dead2" :running-status 'failed))
             (ded (sprite--make :name "work.3.ded" :idx 3 :parent "work"
                                :unique-name "ded" :running-status 'dead
                                :tags '(dedicated)))
             (buf (get-buffer-create "*sprite-list-cleanup-test*")))
        (unwind-protect
            (progn
              (dolist (s (list live dead1 dead2 ded))
                (sprite--registry-put s)
                (sprite--ensure-state-dir (sprite-name s)))
              (cl-letf (((symbol-function 'sprite-instance-name) (lambda () "work"))
                        ((symbol-function 'sprite-list--hydrate-async) #'ignore)
                        ((symbol-function 'sprite--running-p)
                         (lambda (full) (equal full "work.0.live")))
                        ((symbol-function 'sprite--running-p-async)
                         (lambda (full cb &optional _t)
                           (funcall cb (equal full "work.0.live"))))
                        ((symbol-function 'sprite--eval-emacsclient-async)
                         (lambda (_ _ _ cb) (funcall cb 0 "")))
                        ((symbol-function 'sprite--list-emacs-processes) (lambda () nil))
                        ((symbol-function 'sprite--discover-endpoints-fast) (lambda () nil))
                        ((symbol-function 'sprite--discover-other-state-dirs) (lambda () nil))
                        ((symbol-function 'sprite-stop) #'ignore)
                        ((symbol-function 'yes-or-no-p) (lambda (&rest _) t)))
                (with-current-buffer buf
                  (sprite-list-mode)
                  (sprite-list-refresh)
                  ;; Mark unused marks dead1 and dead2, skipping live and dedicated.
                  (should (= 2 (sprite-list-mark-unused)))
                  (should (map-elt sprite-list--marked "work.1.dead1"))
                  (should (map-elt sprite-list--marked "work.2.dead2"))
                  (should-not (map-elt sprite-list--marked "work.0.live"))
                  (should-not (map-elt sprite-list--marked "work.3.ded"))
                  ;; Decommission marked -> removes dead1 and dead2, leaves live and ded.
                  (should (= 2 (sprite-list-decommission-marked)))
                  (should (sprite--decommissioned-p "work.1.dead1"))
                  (should (sprite--decommissioned-p "work.2.dead2"))
                  (should-not (sprite--decommissioned-p "work.0.live"))
                  (should-not (sprite--decommissioned-p "work.3.ded"))
                  ;; Cleanup wipes decommissioned sprites cleanly.
                  (sprite-list-cleanup-unused 'wipe-decommissioned)
                  (should-not (file-exists-p (sprite-state-directory :full-name "work.1.dead1")))
                  (should-not (file-exists-p (sprite-state-directory :full-name "work.2.dead2")))
                  ;; Prefix arg marks stopped dedicated sprite too.
                  (should (= 1 (sprite-list-mark-unused t)))
                  (should (= 1 (sprite-list-decommission-unused t)))
                  (should (sprite--decommissioned-p "work.3.ded")))))
          (when (buffer-live-p buf)
            (kill-buffer buf)))))))

(ert-deftest sprite/characterize-fan-out-async ()
  "Characterize empty, ordered out-of-order, and duplicate fan-out callbacks."
  (let (empty-res)
    (sprite--fan-out-async nil (lambda (_item cb) (funcall cb 'bad))
                           (lambda (res) (setq empty-res (cons t res))))
    (should (equal empty-res '(t))))
  (let (pending done-calls)
    (sprite--fan-out-async
     '(a b c)
     (lambda (item cb) (push (cons item cb) pending))
     (lambda (res) (push res done-calls)))
    (should-not done-calls)
    (let ((cb-a (cdr (assq 'a pending)))
          (cb-b (cdr (assq 'b pending)))
          (cb-c (cdr (assq 'c pending))))
      (funcall cb-c 'third)
      (funcall cb-c 'dup-third)
      (funcall cb-a 'first)
      (funcall cb-a 'dup-first)
      (should-not done-calls)
      (funcall cb-b 'second)
      (funcall cb-b 'dup-second))
    (should (equal done-calls '((first second third))))))

(ert-deftest sprite/characterize-running-p-async ()
  "Characterize PID fast path and timeout in `sprite--running-p-async'."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((full "work.0.fast")
             (log-buf (get-buffer-create (sprite--log-buffer-name full)))
             (proc (make-process :name "sprite-fast-test"
                                 :buffer log-buf
                                 :command '("sleep" "5")
                                 :noquery t))
             (spawned nil)
             (got nil))
        (unwind-protect
            (progn
              (sprite--registry-put (sprite--make :name full :idx 0 :parent "work"
                                                  :pid (process-id proc)))
              (cl-letf (((symbol-function 'make-process)
                         (lambda (&rest _) (setq spawned t) (error "unexpected spawn"))))
                (sprite--running-p-async full (lambda (v) (setq got (cons t v))) 1))
              (should-not spawned)
              (should (equal got '(t . t))))
          (when (process-live-p proc) (delete-process proc))
          (when (buffer-live-p log-buf) (kill-buffer log-buf))))))
  (let ((calls nil)
        (deadline (+ (float-time) 2))
        (orig (symbol-function 'make-process)))
    (cl-letf (((symbol-function 'sprite--emacsclient-address-args)
               (lambda (_name) nil))
              ((symbol-function 'make-process)
               (lambda (&rest plist)
                 (apply orig (plist-put (copy-sequence plist)
                                        :command '("sleep" "5"))))))
      (sprite--running-p-async "work.9.hang" (lambda (v) (push v calls)) 0.05)
      (should-not calls)
      (while (and (null calls) (< (float-time) deadline))
        (accept-process-output nil 0.01))
      (accept-process-output nil 0.05)
      (should (equal calls '(nil))))))

(ert-deftest sprite/characterize-cleanup-stale-async-server-file-errors ()
  "Characterize per-file server-file deletion errors in async stale cleanup."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let* ((server-auth-dir (file-name-as-directory (make-temp-file "sprite-srv-err-" t)))
             (sprite-instance-id "work.6.wt-self")
             (stale-file (expand-file-name "work.1.stale" server-auth-dir))
             (prot-file (expand-file-name "work" server-auth-dir))
             (orig-delete (symbol-function 'delete-file))
             (result nil)
             (deadline (+ (float-time) 2)))
        (unwind-protect
            (progn
              (write-region "127.0.0.1:1 1\nk" nil stale-file)
              (write-region "127.0.0.1:1 1\nk" nil prot-file)
              (cl-letf (((symbol-function 'sprite--running-p-async)
                         (lambda (_name cb &optional _timeout) (funcall cb nil)))
                        ((symbol-function 'sprite--server-file-refused-p-async)
                         (lambda (f cb &optional _timeout)
                           (funcall cb (equal f stale-file))))
                        ((symbol-function 'delete-file)
                         (lambda (f &optional trash)
                           (if (equal f stale-file)
                               (signal 'file-error '("Permission denied"))
                             (funcall orig-delete f trash)))))
                (sprite-cleanup-stale-async nil (lambda (res) (setq result res)))
                (while (and (null result) (< (float-time) deadline))
                  (accept-process-output nil 0.01))
                (should result)
                (should (equal (plist-get result :stale-server-files) (list stale-file)))
                (should (= 1 (length (plist-get result :server-file-errors))))
                (should (equal (plist-get (car (plist-get result :server-file-errors)) :file)
                               stale-file))
                (should (file-exists-p prot-file))))
          (delete-directory server-auth-dir t))))))

(ert-deftest sprite/fan-out-async-edge-cases ()
  "Test empty, ordered, duplicate, sync-error, and done-error fan-out."
  (let (empty-res)
    (sprite-fan-out-async nil (lambda (_item cb) (funcall cb 'bad))
                          (lambda (res) (setq empty-res (cons t res))))
    (should (equal empty-res '(t))))
  (let (done-calls)
    (sprite-fan-out-async
     '(a b c)
     (lambda (item cb)
       (if (eq item 'b)
           (error "sync boom")
         (funcall cb item)))
     (lambda (res) (push res done-calls))
     :on-error (lambda (item err) (list :err item (error-message-string err))))
    (should (equal done-calls '((a (:err b "sync boom") c)))))
  (let (done-calls)
    (should-error
     (sprite-fan-out-async
      '(x)
      (lambda (item cb) (funcall cb item))
      (lambda (res)
        (push res done-calls)
        (error "done boom"))))
    (should (equal done-calls '((x)))))
  ;; Verify duplicate item callback does not finish early.
  (let (pending done-calls)
    (sprite-fan-out-async
     '(1 2)
     (lambda (item cb) (push (cons item cb) pending))
     (lambda (res) (push res done-calls)))
    (funcall (cdr (assq 1 pending)) 'one)
    (funcall (cdr (assq 1 pending)) 'one-dup)
    (should-not done-calls)
    (funcall (cdr (assq 2 pending)) 'two)
    (should (equal done-calls '((one two))))))

(ert-deftest sprite/running-p-async-custom-probe ()
  "`sprite-running-p-async' delegates to custom probe and fires once."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let ((calls nil))
        (sprite-running-p-async
         "work.0.custom"
         (lambda (alive) (push alive calls))
         3
         (lambda (name timeout cb)
           (should (equal name "work.0.custom"))
           (should (= timeout 3))
           (funcall cb 'yes)
           (funcall cb nil)))
        (should (equal calls '(t))))
      (let ((calls nil))
        (sprite-running-p-async
         "work.0.err"
         (lambda (alive) (push alive calls))
         2
         (lambda (_name _timeout _cb) (error "probe boom")))
        (should (equal calls '(nil)))))))

(ert-deftest sprite/create-stop-restart-async-lifecycle ()
  "Test `sprite-create-async', `sprite-stop-async', and `sprite-restart-spawn'."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let ((sprite-instance-id "work")
            (ready-cb nil)
            (created nil)
            (stopped nil)
            (kill-args nil)
            (spawned 0))
        (cl-letf (((symbol-function 'sprite--spawn)
                   (lambda (full)
                     (cl-incf spawned)
                     (let ((s (sprite--make :name full :idx 0 :parent "work"
                                            :unique-name "demo" :pid 42)))
                       (sprite--registry-put s)
                       s))))
          ;; Cancel before readiness clears reservation and suppresses callback.
          (let ((cancel (sprite-create-async
                         "demo"
                         (lambda (res) (push res created))
                         :timeout 5
                         :wait-ready (lambda (_full _t cb)
                                       (setq ready-cb cb)
                                       #'ignore))))
            (should (sprite--starting-p "work.0.demo"))
            (funcall cancel)
            (should-not (sprite--starting-p "work.0.demo"))
            (funcall ready-cb t)
            (should-not created))
          ;; Normal creation succeeds and sets tags (disk tombstone from
          ;; canceled work.0.demo pushes fresh allocation to work.1.demo).
          (sprite-create-async
           "demo"
           (lambda (res) (push res created))
           :timeout 5 :tags '(pool)
           :wait-ready (lambda (_full _t cb) (funcall cb t) #'ignore))
          (should (= 1 (length created)))
          (should (eq :ok (car (car created))))
          (should (equal (sprite-name (cadr (car created))) "work.1.demo"))
          (should (equal (sprite-tags (cadr (car created))) '(pool)))
          (should-not (sprite--starting-p "work.1.demo"))
          ;; Stop marks suspended and delegates kill transport.
          (sprite-stop-async
           "work.1.demo"
           (lambda (ok) (setq stopped ok))
           :send-kill (lambda (full form _timeout cb)
                        (setq kill-args (list full form))
                        (funcall cb t)
                        (funcall cb nil)))
          (should (eq t stopped))
          (should (equal kill-args '("work.1.demo" (kill-emacs))))
          (should (sprite-suspended (sprite--registry-get "work.1.demo")))
          ;; Restart spawn succeeds and updates start time.
          (let ((fresh (sprite-restart-spawn "work.1.demo")))
            (should (sprite-p fresh))
            (should (sprite-start-time fresh))
            (should (= spawned 3))))
        ;; Failed spawn clears reservation and reports error.
        (let (fail-res)
          (cl-letf (((symbol-function 'sprite--spawn)
                     (lambda (_full) (error "spawn failed"))))
            (sprite-create-async
             "bad" (lambda (res) (setq fail-res res)) :timeout 5))
          (should (eq :error (car fail-res)))
          (should (string-match-p "spawn failed" (cadr fail-res)))
          (should-not (sprite--starting-p "work.0.bad")))))))

(ert-deftest sprite/create-async-persists-lifecycle ()
  "Test `sprite-create-async' sets lifecycle slot and persists LIFECYCLE file."
  (sprite-test/with-temp-state-dir
    (sprite-test/with-registry
      (let ((sprite-instance-id "work")
            (results nil)
            (written nil))
        (cl-letf (((symbol-function 'sprite--spawn)
                   (lambda (full)
                     (let* ((existing (sprite--registry-get full))
                            (s (sprite--make :name full :idx 0 :parent "work"
                                             :unique-name (and existing (sprite-unique-name existing))
                                             :root-dir (and existing (sprite-root-dir existing))
                                             :state-dir (sprite--ensure-state-dir full)
                                             :pid 99)))
                       (sprite--registry-put s)
                       s)))
                  ((symbol-function 'sprite--write-lifecycle-file)
                   (let ((orig (symbol-function 'sprite--write-lifecycle-file)))
                     (lambda (full-name lifecycle &optional state-dir)
                       (push (list full-name lifecycle state-dir) written)
                       (funcall orig full-name lifecycle state-dir)))))
          ;; Default (no :lifecycle): slot is nil and no LIFECYCLE file exists.
          (sprite-create-async
           "lc-default"
           (lambda (res) (push res results))
           :timeout 5
           :wait-ready (lambda (_full _t cb) (funcall cb t) #'ignore))
          (let ((default-s (cadr (car results))))
            (should (eq :ok (car (car results))))
            (should (null (sprite-lifecycle default-s)))
            (should (equal (list (sprite-name default-s) nil (sprite-state-dir default-s))
                           (car written)))
            (should-not (sprite--read-lifecycle-file
                         (sprite-name default-s) (sprite-state-dir default-s))))
          ;; Explicit 'ephemeral: slot is set and LIFECYCLE file is written.
          (sprite-create-async
           "lc-ephem"
           (lambda (res) (push res results))
           :timeout 5
           :lifecycle 'ephemeral
           :wait-ready (lambda (_full _t cb) (funcall cb t) #'ignore))
          (let ((ephem-s (cadr (car results))))
            (should (eq :ok (car (car results))))
            (should (eq 'ephemeral (sprite-lifecycle ephem-s)))
            (should (equal (list (sprite-name ephem-s) 'ephemeral (sprite-state-dir ephem-s))
                           (car written)))
            (should (eq 'ephemeral
                        (sprite--read-lifecycle-file
                         (sprite-name ephem-s) (sprite-state-dir ephem-s))))))))))

(provide 'test-sprite)
;;; test-sprite.el ends here
