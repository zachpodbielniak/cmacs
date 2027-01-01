;;; cmacs-gsurf-tests.el --- ERT tests for cmacs-gsurf  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Batch-safe smoke tests for the gsurf subsystem.  The live web view
;; needs a display + a WebKit process, so the interactive browser path
;; is not exercised here; these tests confirm the subsystem is built,
;; its DEFUNs and Elisp surface are present, and (when GI is available)
;; the Gsurf typelib resolves.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'cmacs-gsurf nil t)

(defvar cmacs-gsurf-lite--buffers)
(defvar cmacs-gsurf-lite--base-url)
(defvar cmacs-gsurf-remember-zoom)
(defvar cmacs-gsurf-site-zoom-file)
(defvar cmacs-gsurf-fill-secret-refusal)
(defvar cmacs-gsurf-ai-max-chars)
(defvar cmacs-gsurf--buffers)
(defvar cmacs-gsurf-rename-buffers)
(defvar cmacs-brigade-current-call)
(defvar cmacs-redact--as-model)
(defvar cmacs-redact--in-tool-call)
(defvar cmacs-journal--in-tool-call)
(declare-function cmacs-gsurf-lite--note-secret "cmacs-gsurf-lite" ())
(declare-function cmacs-gsurf-lite-mcp-extract-text "cmacs-gsurf-lite"
                  (&optional name))

(ert-deftest cmacs-gsurf-built-in ()
  "cmacs-gsurf is compiled into this cmacs."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (should (cmacs-gsurf-supported-p)))

(ert-deftest cmacs-gsurf-defuns-present ()
  "The core gsurf DEFUNs are defined."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (dolist (fn '(cmacs-gsurf-attach
                cmacs-gsurf-detach
                cmacs-gsurf-attached-p
                cmacs-gsurf-place
                cmacs-gsurf-hide
                cmacs-gsurf-load-uri
                cmacs-gsurf-reload
                cmacs-gsurf-back
                cmacs-gsurf-forward
                cmacs-gsurf-get-uri
                cmacs-gsurf-get-title
                cmacs-gsurf-set-zoom
                cmacs-gsurf-run-javascript
                cmacs-gsurf-modules-list))
    (should (fboundp fn))))

(ert-deftest cmacs-gsurf-elisp-surface ()
  "The Elisp layer (mode + entry points + MCP helpers) is loaded."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (fboundp 'cmacs-gsurf))
  (should (fboundp 'cmacs-gsurf-mode))
  (should (fboundp 'cmacs-gsurf-browse-url))
  (should (fboundp 'cmacs-gsurf-mcp-open)))

(ert-deftest cmacs-gsurf-url-normalization ()
  "URL heuristics pass URLs through and search bare words."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (equal (cmacs-gsurf--normalize-url "https://gnu.org")
                 "https://gnu.org"))
  (should (equal (cmacs-gsurf--normalize-url "example.com")
                 "https://example.com"))
  (should (string-prefix-p "https://duckduckgo.com/"
                           (cmacs-gsurf--normalize-url "hello world"))))

(ert-deftest cmacs-gsurf-gi-typelib ()
  "The bundled Gsurf-0.7 typelib resolves via GObject Introspection."
  (skip-unless (and (fboundp 'cmacs-gsurf-supported-p)
                    (fboundp 'gi-require)))
  (should (gi-require "Gsurf" "0.7")))

(ert-deftest cmacs-gsurf-config-synthesis ()
  "`cmacs-gsurf-modules' is synthesised into a gsurf modules: YAML doc."
  (skip-unless (featurep 'cmacs-gsurf))
  ;; nil -> empty (so nothing is loaded by default-unset)
  (let ((cmacs-gsurf-modules nil))
    (should (equal (cmacs-gsurf--config-to-yaml) "")))
  ;; enabled flag + an option, with proper YAML scalars
  (let ((cmacs-gsurf-modules
         '(("modal" :enabled t :scroll_step 120 :hint_chars "asdfjkl")
           ("tabs"  :enabled nil))))
    (let ((y (cmacs-gsurf--config-to-yaml)))
      (should (string-prefix-p "modules:\n" y))
      (should (string-match-p "^  modal:$" y))
      (should (string-match-p "^    enabled: true$" y))
      (should (string-match-p "^    scroll_step: 120$" y))
      (should (string-match-p "^    hint_chars: \"asdfjkl\"$" y))
      (should (string-match-p "^  tabs:$" y))
      (should (string-match-p "^    enabled: false$" y)))))

(ert-deftest cmacs-gsurf-browser-and-sites-yaml ()
  "The browser options and `cmacs-gsurf-sites' reach gsurf's configuration."
  (skip-unless (fboundp 'cmacs-gsurf--config-to-yaml))
  (let ((cmacs-gsurf-modules nil)
        (cmacs-gsurf-sandbox nil)
        (cmacs-gsurf-spell-check nil)
        (cmacs-gsurf-spell-languages '("en_US"))
        (cmacs-gsurf-sites '(("*.example.org" :javascript off :images t)
                             ("a.test" :autoplay "deny" :dark_mode t))))
    (should (equal (cmacs-gsurf--config-to-yaml)
                   (concat "browser:\n  sandbox: false\n  spell_check: false\n"
                           "  spell_languages: [\"en_US\"]\n"
                           "sites:\n  \"*.example.org\":\n"
                           "    javascript: false\n    images: true\n"
                           "  \"a.test\":\n    autoplay: \"deny\"\n"
                           "    dark_mode: true\n")))))

(defun cmacs-gsurf-tests--sandboxed-with-bus (address)
  "Return what `cmacs-gsurf-sandboxed-p' says in an Emacs with bus ADDRESS.
It is tried once per process, so in a child."
  (with-temp-buffer
    (let ((process-environment
           (cons (concat "DBUS_SESSION_BUS_ADDRESS" (and address "=") address)
                 process-environment)))
      (call-process (expand-file-name invocation-name invocation-directory)
                    nil '(t nil) nil "-Q" "--batch" "--eval"
                    "(princ (list (cmacs-gsurf-sandboxed-p)))")
      (car (read (buffer-string))))))

(ert-deftest cmacs-gsurf-sandbox-only-where-it-starts ()
  "The sandbox stays off where it cannot start, and only there.
WebKit ends the process it is in when its sandbox fails to start.  It
mounts the directory of the session bus's socket: the root directory
there, or a missing one, is the end of it.  A read-only root is not."
  (skip-unless (fboundp 'cmacs-gsurf-sandboxed-p))
  (should-not (cmacs-gsurf-tests--sandboxed-with-bus "unix:path=/nonexistent"))
  (unwind-protect
      (progn
        (cmacs-gsurf-load-config-data "browser:\n  sandbox: false\n")
        (should-not (cmacs-gsurf-sandboxed-p)))
    (cmacs-gsurf-load-config-data "browser:\n  sandbox: true\n"))
  (when (and (executable-find "xdg-dbus-proxy")
             (executable-find "bwrap")
             (not (file-exists-p "/.flatpak-info"))
             (eq 0 (call-process "bwrap" null-device nil nil
                                 "--ro-bind" "/" "/" "--dev" "/dev"
                                 "--proc" "/proc" "--unshare-pid"
                                 "--unshare-net" "true")))
    (let ((dir (make-temp-file "gsurf-bus" t)))
      (unwind-protect
          (progn
            (should (cmacs-gsurf-tests--sandboxed-with-bus nil))
            (should (cmacs-gsurf-tests--sandboxed-with-bus
                     (format "unix:path=%s/bus" dir)))
            (should-not (cmacs-gsurf-tests--sandboxed-with-bus
                         (format "unix:path=%s/gone/bus" dir))))
        (delete-directory dir t)))))

(ert-deftest cmacs-gsurf-site-settings-layers ()
  "A site's settings come from the configuration, and a choice wins.
Without the store that cmacs makes, gsurf would ignore both."
  (skip-unless (fboundp 'cmacs-gsurf--site-settings-open))
  (let* ((dir (make-temp-file "gsurf-sites" t))
         (file (expand-file-name "s.yaml" dir))
         (get (lambda (host key)
                (let ((row (seq-find (lambda (r) (equal (plist-get r :key) key))
                                     (cmacs-gsurf-site-settings host))))
                  (list (plist-get row :value) (plist-get row :source))))))
    (unwind-protect
        (progn
          (cmacs-gsurf-load-config-data
           "sites:\n  \"*.layers.test\":\n    javascript: false\n")
          (cmacs-gsurf--site-settings-open file)
          (should (equal (funcall get "www.layers.test" "javascript")
                         '("false" "config")))
          (should (equal (funcall get "badlayers.test" "javascript")
                         '("true" "default")))
          (should (= 0 (cmacs-gsurf-site-set "www.layers.test"
                                             "javascript" "true")))
          (should (equal (funcall get "www.layers.test" "javascript")
                         '("true" "site")))
          ;; Kept, for the owner only, and read again.
          (should (= #o600 (logand #o777 (file-modes file))))
          (cmacs-gsurf--site-settings-open file)
          (should (equal (funcall get "www.layers.test" "javascript")
                         '("true" "site")))
          (cmacs-gsurf-site-set "www.layers.test" "javascript" nil)
          (should (equal (funcall get "www.layers.test" "javascript")
                         '("false" "config")))
          (should-error (cmacs-gsurf-site-set "http://x/" "javascript" "true")
                        :type 'cmacs-gsurf-error)
          (should-error (cmacs-gsurf-site-set "x.test" "zoom" "1.5")
                        :type 'cmacs-gsurf-error)
          (should-error (cmacs-gsurf-site-set "x.test" "no-such" "true")
                        :type 'cmacs-gsurf-error)
          (should-error (cmacs-gsurf-site-set "x.test" "javascript" "maybe")
                        :type 'cmacs-gsurf-error))
      (cmacs-gsurf--site-settings-open nil)
      (delete-directory dir t))))

(defvar html-mode-hook)

(ert-deftest cmacs-gsurf-view-source-shows-text ()
  "The source is decoded by its charset and shown without running hooks."
  (skip-unless (fboundp 'cmacs-gsurf-page--show-source))
  (require 'sgml-mode)
  (let ((html-mode-hook (list (lambda () (error "A hook ran"))))
        (name "source.test"))
    (save-window-excursion
      (unwind-protect
          (progn
            (cmacs-gsurf-page--show-source
             name "http://source.test/a%20b"
             (list :source (encode-coding-string "<p>gr\u00fc\u00dfe</p>" 'latin-1)
                   :mime "text/html; charset=iso-8859-1"))
            (with-current-buffer "*gsurf source: source.test*"
              (should (equal (buffer-string) "<p>gr\u00fc\u00dfe</p>"))
              (should (derived-mode-p 'html-mode))
              (should buffer-read-only)
              ;; Doubled, or the header line would take %20 for a construct.
              (should (equal header-line-format
                             "http://source.test/a%%20b"))))
        (when (get-buffer "*gsurf source: source.test*")
          (kill-buffer "*gsurf source: source.test*"))))))

(defun cmacs-gsurf-tests--wait (pred)
  "Wait up to ten seconds for PRED to return non-nil, and return that."
  (let ((end (+ (float-time) 10)) value)
    (while (and (not (setq value (funcall pred))) (< (float-time) end))
      (accept-process-output nil 0.05))
    value))

(ert-deftest cmacs-gsurf-page-features-live ()
  "On a live page: its source, its sound, a site without JavaScript.
The server is this Emacs, on the loopback.  Needs a display."
  (skip-unless (and (fboundp 'cmacs-gsurf-get-source)
                    (not noninteractive) (display-graphic-p)))
  (let* ((body (concat "<title>off</title><p>the original</p>"
                       "<script>document.title='on'</script>"))
         (server (make-network-process
                  :name "gsurf-test-http" :server t :host 'local
                  :service t :family 'ipv4 :coding 'binary
                  :filter (lambda (proc _)
                            (process-send-string
                             proc (format "HTTP/1.0 200 OK\r\nContent-Type: \
text/html\r\nContent-Length: %d\r\n\r\n%s" (length body) body))
                            (process-send-eof proc))))
         (url (format "http://127.0.0.1:%d/" (process-contact server :service)))
         (buf (generate-new-buffer " *gsurf-live-test*")))
    (unwind-protect
        (progn
          (cmacs-gsurf--apply-config)
          (skip-unless (ignore-errors (cmacs-gsurf-attach buf t)))
          (cmacs-gsurf-load-uri buf url)
          (should (cmacs-gsurf-tests--wait
                   (lambda () (equal (cmacs-gsurf-get-title buf) "on"))))
          (let (got)
            (cmacs-gsurf-get-source buf (lambda (r) (setq got r)))
            (should (cmacs-gsurf-tests--wait (lambda () got)))
            (should (equal (plist-get got :source) body)))
          (should-not (cmacs-gsurf-muted-p buf))
          (should (cmacs-gsurf-set-muted buf t))
          (should (cmacs-gsurf-muted-p buf))
          (cmacs-gsurf-set-muted buf nil)
          ;; In memory, so that no choice of the user's is touched.
          (cmacs-gsurf--site-settings-open nil)
          (should (= 1 (cmacs-gsurf-site-set "127.0.0.1" "javascript" "false")))
          (should (cmacs-gsurf-tests--wait
                   (lambda () (equal (cmacs-gsurf-get-title buf) "off"))))
          (cmacs-gsurf-set-secret-hold buf)
          (should-error (cmacs-gsurf-get-source buf #'ignore)
                        :type 'cmacs-gsurf-secret-hold))
      (ignore-errors (cmacs-gsurf--open-site-settings))
      (ignore-errors (cmacs-gsurf-detach buf))
      (kill-buffer buf)
      (delete-process server))))

(ert-deftest cmacs-gsurf-config-defuns-present ()
  "The Emacs-driven config DEFUNs + commands exist."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (dolist (fn '(cmacs-gsurf-load-config-data
                cmacs-gsurf-load-config-file
                cmacs-gsurf-load-config-c-file
                cmacs-gsurf-reconfigure-modules))
    (should (fboundp fn)))
  (should (commandp 'cmacs-gsurf-reload-config))
  ;; By default we do NOT read gsurf's own user config files.
  (should-not (and (boundp 'cmacs-gsurf-load-user-config)
                   cmacs-gsurf-load-user-config)))

(ert-deftest cmacs-gsurf-config-data-roundtrip ()
  "`cmacs-gsurf-load-config-data' parses valid YAML and rejects bad."
  (skip-unless (fboundp 'cmacs-gsurf-load-config-data))
  ;; config_ensure is display-free, so this works in batch.
  (should (eq t (cmacs-gsurf-load-config-data
                 "modules:\n  modal:\n    enabled: true\n")))
  (should-error (cmacs-gsurf-load-config-data ":\n  : : :bad")
                :type 'cmacs-gsurf-error))

;;;; Caret mode + result channel + offscreen --------------------------

(ert-deftest cmacs-gsurf-caret-primitives-present ()
  "Result-return, user-script and offscreen DEFUNs should be present."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (should (fboundp 'cmacs-gsurf-run-javascript-async))
  (should (fboundp 'cmacs-gsurf-add-user-script))
  (should (fboundp 'cmacs-gsurf-offscreen-p))
  ;; `cmacs-gsurf-attach' must accept the optional OFFSCREEN argument.
  (should (>= (cdr (func-arity 'cmacs-gsurf-attach)) 2)))

(ert-deftest cmacs-gsurf-caret-mode-defined ()
  "The caret minor mode + its defcustoms should exist."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (fboundp 'cmacs-gsurf-caret-mode))
  (should (boundp 'cmacs-gsurf-caret-mode-default))
  (should (boundp 'cmacs-gsurf-caret-color)))

(ert-deftest cmacs-gsurf-caret-motion-commands ()
  "All caret motion / action commands should be defined."
  (skip-unless (featurep 'cmacs-gsurf))
  (dolist (cmd '(cmacs-gsurf-caret-left cmacs-gsurf-caret-right
                 cmacs-gsurf-caret-up cmacs-gsurf-caret-down
                 cmacs-gsurf-caret-word-forward cmacs-gsurf-caret-word-backward
                 cmacs-gsurf-caret-word-end
                 cmacs-gsurf-caret-line-start cmacs-gsurf-caret-line-end
                 cmacs-gsurf-caret-top cmacs-gsurf-caret-bottom
                 cmacs-gsurf-caret-start-highlight cmacs-gsurf-caret-copy
                 cmacs-gsurf-caret-activate))
    (should (commandp cmd))))

(ert-deftest cmacs-gsurf-caret-search-commands ()
  "Caret search (/ n N) and vim line-scroll (C-e/C-y) commands exist."
  (skip-unless (featurep 'cmacs-gsurf))
  (dolist (cmd '(cmacs-gsurf-caret-search cmacs-gsurf-caret-search-next
                 cmacs-gsurf-caret-search-prev
                 cmacs-gsurf-scroll-line-down cmacs-gsurf-scroll-line-up))
    (should (commandp cmd))))

(ert-deftest cmacs-gsurf-caret-keymaps ()
  "Caret map shadows hjkl + binds / n N; base map binds C-e/C-y; SPC free."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (eq (lookup-key cmacs-gsurf-caret-mode-map (kbd "j"))
              'cmacs-gsurf-caret-down))
  (should (eq (lookup-key cmacs-gsurf-caret-mode-map (kbd "/"))
              'cmacs-gsurf-caret-search))
  (should (eq (lookup-key cmacs-gsurf-caret-mode-map (kbd "n"))
              'cmacs-gsurf-caret-search-next))
  (should (eq (lookup-key cmacs-gsurf-caret-mode-map (kbd "N"))
              'cmacs-gsurf-caret-search-prev))
  (should (eq (lookup-key cmacs-gsurf-mode-map (kbd "C-e"))
              'cmacs-gsurf-scroll-line-down))
  (should (eq (lookup-key cmacs-gsurf-mode-map (kbd "C-y"))
              'cmacs-gsurf-scroll-line-up))
  ;; SPC stays free for the leader; C-e/C-y are NOT in the caret map.
  (should-not (lookup-key cmacs-gsurf-caret-mode-map (kbd "SPC")))
  (should-not (lookup-key cmacs-gsurf-caret-mode-map (kbd "C-e"))))

(ert-deftest cmacs-gsurf-caret-engine-shape ()
  "The injected caret engine references the key DOM APIs incl. search."
  (skip-unless (featurep 'cmacs-gsurf))
  (let ((js cmacs-gsurf--caret-engine-js))
    (should (string-match-p "__cmacsCaret" js))
    (should (string-match-p "getSelection" js))
    (should (string-match-p "modify" js))
    (should (string-match-p "C.search" js))
    (should (string-match-p "window.find" js))))

(ert-deftest cmacs-gsurf-caret-color-wiring ()
  "The caret colour defcustom is hot pink, the engine reads it from
`window.__cmacsCaretColor', and draws a glow + white halo so it stands
out.  The boot JS carries the configured colour."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (equal cmacs-gsurf-caret-color "#ff69b4"))
  (let ((js cmacs-gsurf--caret-engine-js))
    ;; The wiring bug fix: the engine must SET C.caretColor from the
    ;; injected window.__cmacsCaretColor (it was previously undefined).
    (should (string-match-p "C.caretColor = window.__cmacsCaretColor" js))
    (should (string-match-p "width:3px" js))
    (should (string-match-p "box-shadow" js)))
  ;; The boot wrapper substitutes the configured colour.
  (let ((cmacs-gsurf-caret-color "#123456"))
    (should (string-match-p "#123456" (cmacs-gsurf--caret-boot-js)))))

(ert-deftest cmacs-gsurf-js-string-escaping ()
  "`cmacs-gsurf--js-string' produces a safe JS string literal."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (equal (cmacs-gsurf--js-string "ab") "\"ab\""))
  (should (equal (cmacs-gsurf--js-string "a\"b") "\"a\\\"b\""))
  (should (equal (cmacs-gsurf--js-string "a\\b") "\"a\\\\b\""))
  (should (equal (cmacs-gsurf--js-string "a\nb") "\"a\\nb\"")))

;;;; Phase 1: dropped view signals, downloads, permissions ------------

(ert-deftest cmacs-gsurf-phase1-defuns-present ()
  "The Phase-1 C DEFUNs are defined."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (dolist (fn '(cmacs-gsurf-download-cancel
                cmacs-gsurf-set-permission-policy
                cmacs-gsurf-clear-permission-policies))
    (should (fboundp fn))))

(ert-deftest cmacs-gsurf-phase1-hooks-defined ()
  "The previously-dropped signals are exposed as abnormal hooks."
  (skip-unless (featurep 'cmacs-gsurf))
  (dolist (h '(cmacs-gsurf-hovered-uri-changed-functions
               cmacs-gsurf-progress-changed-functions
               cmacs-gsurf-crashed-functions
               cmacs-gsurf-favicon-changed-functions
               cmacs-gsurf-download-changed-functions
               cmacs-gsurf-permission-request-functions))
    (should (boundp h))))

(ert-deftest cmacs-gsurf-phase1-defcustoms ()
  "Phase-1 defcustoms exist with sane defaults."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (boundp 'cmacs-gsurf-show-hovered-uri))
  (should (boundp 'cmacs-gsurf-rename-buffers))
  (should (boundp 'cmacs-gsurf-auto-reload-on-crash))
  (should (boundp 'cmacs-gsurf-popup-display-function))
  (should (boundp 'cmacs-gsurf-download-directory))
  (should (boundp 'cmacs-gsurf-permission-policy)))

(ert-deftest cmacs-gsurf-uri-origin ()
  "`cmacs-gsurf--uri-origin' extracts scheme://host[:port]."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (equal (cmacs-gsurf--uri-origin "https://example.com/foo?x=1")
                 "https://example.com"))
  (should (equal (cmacs-gsurf--uri-origin "http://h:8080/a")
                 "http://h:8080"))
  (should (null (cmacs-gsurf--uri-origin "not a url"))))

(ert-deftest cmacs-gsurf-permission-commands ()
  "Permission policy helpers and commands are present."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (fboundp 'cmacs-gsurf-allow-origin))
  (should (fboundp 'cmacs-gsurf-deny-origin))
  (should (fboundp 'cmacs-gsurf--apply-permission-policy))
  ;; Applying an empty policy must not error even before a view exists.
  (let ((cmacs-gsurf-permission-policy nil))
    (should (progn (cmacs-gsurf--apply-permission-policy) t))))

(ert-deftest cmacs-gsurf-downloads-loaded ()
  "The download manager is loaded with the subsystem."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (featurep 'cmacs-gsurf-downloads))
  (should (fboundp 'cmacs-gsurf-downloads))
  (should (fboundp 'cmacs-gsurf-downloads-mode)))

(ert-deftest cmacs-gsurf-download-record ()
  "`cmacs-gsurf--download-record' accumulates and updates entries."
  (skip-unless (featurep 'cmacs-gsurf-downloads))
  (let ((cmacs-gsurf--downloads nil))
    (cmacs-gsurf--download-record 1 "http://x/f" "/tmp/f" 0 100 'started)
    (cmacs-gsurf--download-record 1 "http://x/f" "/tmp/f" 50 100 'progress)
    (should (= 1 (length cmacs-gsurf--downloads)))
    (let ((pl (cdr (assq 1 cmacs-gsurf--downloads))))
      (should (eq (plist-get pl :state) 'progress))
      (should (= (plist-get pl :received) 50)))
    (cmacs-gsurf--download-record 2 "http://x/g" "/tmp/g" 0 0 'started)
    (should (= 2 (length cmacs-gsurf--downloads)))))

(ert-deftest cmacs-gsurf-download-format-helpers ()
  "Download size/percent formatting behaves."
  (skip-unless (featurep 'cmacs-gsurf-downloads))
  (should (equal (cmacs-gsurf-downloads--human-size 512) "512B"))
  (should (equal (cmacs-gsurf-downloads--human-size 0) "—"))
  (should (equal (cmacs-gsurf-downloads--percent '(:received 25 :total 100))
                 "25%"))
  (should (equal (cmacs-gsurf-downloads--percent '(:state finished)) "100%")))

;;;; Phase 2: snapshot, print, pipe/play, AI, MCP --------------------

(ert-deftest cmacs-gsurf-phase2-defuns-present ()
  "Snapshot / print C DEFUNs are defined."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (should (fboundp 'cmacs-gsurf-snapshot))
  (should (fboundp 'cmacs-gsurf-print-to-pdf)))

(ert-deftest cmacs-gsurf-phase2-pipe-play ()
  "Page-text helpers and pipe/play commands are present."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (fboundp 'cmacs-gsurf--page-text))
  (should (fboundp 'cmacs-gsurf--page-html))
  (should (fboundp 'cmacs-gsurf-pipe))
  (should (fboundp 'cmacs-gsurf-play-external))
  (should (boundp 'cmacs-gsurf-external-player)))

(ert-deftest cmacs-gsurf-phase2-mcp-helpers ()
  "MCP helper functions for the new tools exist."
  (skip-unless (featurep 'cmacs-gsurf))
  (dolist (fn '(cmacs-gsurf-mcp-snapshot
                cmacs-gsurf-mcp-print-pdf
                cmacs-gsurf-mcp-download-cancel
                cmacs-gsurf-mcp-permission-policy))
    (should (fboundp fn)))
  (require 'cmacs-gsurf-downloads)
  (should (fboundp 'cmacs-gsurf-mcp-download-list))
  ;; download-list returns valid JSON for an empty set.
  (let ((cmacs-gsurf--downloads nil))
    (should (equal (cmacs-gsurf-mcp-download-list) "[]"))))

(ert-deftest cmacs-gsurf-phase2-ai ()
  "The AI page commands load and are present."
  (skip-unless (featurep 'cmacs-gsurf))
  (require 'cmacs-gsurf-ai)
  (should (fboundp 'cmacs-gsurf-summarize))
  (should (fboundp 'cmacs-gsurf-ask))
  (should (boundp 'cmacs-gsurf-ai-max-chars)))

;;;; Phase 3: JS bridge, inspector, bookmarks ------------------------

(ert-deftest cmacs-gsurf-js-message-dispatch ()
  "`cmacs-gsurf--js-message' parses JSON and runs the channel hook."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (boundp 'cmacs-gsurf-js-message-functions))
  (let* ((got nil)
         (fn (lambda (_buf ch pl) (setq got (list ch pl)))))
    (add-hook 'cmacs-gsurf-js-message-functions fn)
    (unwind-protect
        (with-temp-buffer
          (cmacs-gsurf--js-message
           (current-buffer)
           "{\"channel\":\"console\",\"payload\":{\"level\":\"log\",\"text\":\"hi\"}}")
          (should (equal (car got) "console"))
          (should (equal (alist-get 'text (cadr got)) "hi")))
      (remove-hook 'cmacs-gsurf-js-message-functions fn))))

(ert-deftest cmacs-gsurf-js-message-bad-input ()
  "A malformed JS message does not error out."
  (skip-unless (featurep 'cmacs-gsurf))
  (with-temp-buffer
    (should (progn (cmacs-gsurf--js-message (current-buffer) "not json") t))))

(ert-deftest cmacs-gsurf-inspector-loaded ()
  "The inspector commands and DOM-walk JS are present."
  (skip-unless (featurep 'cmacs-gsurf))
  (require 'cmacs-gsurf-inspector)
  (should (fboundp 'cmacs-gsurf-inspect))
  (should (fboundp 'cmacs-gsurf-console))
  (should (fboundp 'cmacs-gsurf-dom-mode))
  ;; The DOM walk stamps the node-id attribute used to address nodes.
  (let ((js (cmacs-gsurf-inspector--walk-js 4)))
    (should (string-match-p "data-cmacs-node-id" js))
    (should (string-match-p "JSON.stringify" js))))

(ert-deftest cmacs-gsurf-bookmarks-roundtrip ()
  "Adding a bookmark persists and reloads from disk."
  (skip-unless (featurep 'cmacs-gsurf))
  (require 'cmacs-gsurf-bookmarks)
  (let* ((tmp (make-temp-file "gsurf-bm" nil ".el"))
         (cmacs-gsurf-bookmarks-file tmp)
         (cmacs-gsurf--bookmarks 'unset))
    (unwind-protect
        (progn
          (cmacs-gsurf-bookmark-add "https://e.com" "Example" '("work"))
          (should (assoc "https://e.com" cmacs-gsurf--bookmarks))
          (should (member "work" (cmacs-gsurf-bookmarks--all-tags)))
          ;; Reload from disk and confirm it persisted.
          (setq cmacs-gsurf--bookmarks 'unset)
          (cmacs-gsurf-bookmarks--ensure)
          (should (assoc "https://e.com" cmacs-gsurf--bookmarks)))
      (delete-file tmp))))

;;;; libregnum (--lrg) backend ----------------------------------------

(ert-deftest cmacs-gsurf-lrg-predicate-present ()
  "The `cmacs-gsurf-lrg-supported-p' build predicate is defined and
returns a boolean."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (should (fboundp 'cmacs-gsurf-lrg-supported-p))
  (should (memq (cmacs-gsurf-lrg-supported-p) '(nil t))))

(ert-deftest cmacs-gsurf-lrg-backend-agnostic-commands ()
  "The gsurf commands are backend-agnostic: they exist regardless of
whether the run is pgtk or --lrg (the backend is chosen by frame type
inside the C layer, with no separate Elisp surface)."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  ;; These drive whichever backend the frame uses.
  (dolist (fn '(cmacs-gsurf-attach cmacs-gsurf-load-uri
                cmacs-gsurf-focus-page cmacs-gsurf-release-focus))
    (should (fboundp fn))))

(ert-deftest cmacs-gsurf-lrg-edge-batch-safe ()
  "In --batch (no graphical frame) gsurf entry points must not crash;
attaching simply fails gracefully without a display/backend."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  ;; supported-p is a pure build check -- always t when built.
  (should (cmacs-gsurf-supported-p))
  ;; Placing/hiding a buffer with no attached view is a no-op, not a crash.
  (with-temp-buffer
    (should (progn (ignore-errors (cmacs-gsurf-hide)) t))))

;;;; gsurf 0.5 control surface (cmacs-gsurf-control.{c,el}) ----------

(ert-deftest cmacs-gsurf-control-defuns-present ()
  "The toolkit-neutral control DEFUNs are defined."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (dolist (fn '(cmacs-gsurf-keyval cmacs-gsurf-modifier-mask
                cmacs-gsurf-send-key cmacs-gsurf-click cmacs-gsurf-type
                cmacs-gsurf-locate-script cmacs-gsurf-click-element
                cmacs-gsurf-add-cookie cmacs-gsurf-set-cookie-policy
                cmacs-gsurf-set-proxy cmacs-gsurf-containers
                cmacs-gsurf-containers-enabled-p cmacs-gsurf-container-define
                cmacs-gsurf-container-new-temporary
                cmacs-gsurf-container-set-network
                cmacs-gsurf-attach-in-container cmacs-gsurf-container-id
                cmacs-gsurf-view-id cmacs-gsurf-opener-id
                cmacs-gsurf-buffer-for-view-id cmacs-gsurf-actions
                cmacs-gsurf-dispatch-action cmacs-gsurf-input-modes
                cmacs-gsurf-input-mode cmacs-gsurf-set-input-mode
                cmacs-gsurf-editing-p cmacs-gsurf-typing-p
                cmacs-gsurf-blur-editable cmacs-gsurf-keybinds))
    (should (fboundp fn))))

(ert-deftest cmacs-gsurf-control-keyval ()
  "Key names resolve the way gsurf_view_keyval_from_name does."
  (skip-unless (fboundp 'cmacs-gsurf-keyval))
  (should (eql (cmacs-gsurf-keyval "Enter") #xff0d))
  (should (eql (cmacs-gsurf-keyval "Return") #xff0d))
  (should (eql (cmacs-gsurf-keyval "tab") #xff09))
  (should (eql (cmacs-gsurf-keyval 'Escape) #xff1b))
  (should (eql (cmacs-gsurf-keyval "a") ?a))
  (should-not (cmacs-gsurf-keyval "NoSuchKeyName"))
  (should-not (cmacs-gsurf-keyval nil)))

(ert-deftest cmacs-gsurf-control-modifier-mask ()
  "Modifier lists fold into GsurfKeyMod flags; unknown ones signal."
  (skip-unless (fboundp 'cmacs-gsurf-modifier-mask))
  (should (eql (cmacs-gsurf-modifier-mask nil) 0))
  (should (eql (cmacs-gsurf-modifier-mask '(shift)) 1))
  (should (eql (cmacs-gsurf-modifier-mask '(control shift)) 3))
  (should (eql (cmacs-gsurf-modifier-mask '("ctrl" meta)) 6))
  (should (eql (cmacs-gsurf-modifier-mask 'super) 8))
  (should-error (cmacs-gsurf-modifier-mask '(hyper)) :type 'cmacs-gsurf-error))

(ert-deftest cmacs-gsurf-control-arg-validation ()
  "Control DEFUNs reject a non-buffer and a buffer with no view."
  (skip-unless (fboundp 'cmacs-gsurf-send-key))
  (should-error (cmacs-gsurf-send-key 42 "Enter") :type 'wrong-type-argument)
  (with-temp-buffer
    (let ((b (current-buffer)))
      (should-error (cmacs-gsurf-send-key b "Enter") :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-click b 10 10) :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-type b "x") :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-click-element b "a") :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-add-cookie b '(:name "n" :value "v"
                                               :domain "example.com"))
                    :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-view-id b) :type 'cmacs-gsurf-error)
      (should-error (cmacs-gsurf-dispatch-action b "reload")
                    :type 'cmacs-gsurf-error)))
  (should-not (cmacs-gsurf-buffer-for-view-id 987654321))
  (should-not (cmacs-gsurf-buffer-for-view-id "not-an-id")))

(ert-deftest cmacs-gsurf-control-locate-and-parse ()
  "The locate script is gsurf's, and its [x, y] result parses."
  (skip-unless (fboundp 'cmacs-gsurf-locate-script))
  (let ((js (cmacs-gsurf-locate-script "#q")))
    (should (stringp js))
    (should (string-match-p "querySelector" js))
    (should (string-match-p "getBoundingClientRect" js)))
  (should (equal (cmacs-gsurf--parse-point "[12,30]") '(12.0 . 30.0)))
  (should (equal (cmacs-gsurf--parse-point " [ 1.5 , -2 ] ") '(1.5 . -2.0)))
  (should-not (cmacs-gsurf--parse-point "null"))
  (should-not (cmacs-gsurf--parse-point "[1]"))
  (should-not (cmacs-gsurf--parse-point "[1,2,3]"))
  (should-not (cmacs-gsurf--parse-point "")))

(ert-deftest cmacs-gsurf-control-actions-shape ()
  "`cmacs-gsurf-actions' is an alist of (NAME . DESCRIPTION) strings."
  (skip-unless (fboundp 'cmacs-gsurf-actions))
  (let ((acts (cmacs-gsurf-actions)))
    (should (> (length acts) 40))
    (dolist (a acts)
      (should (stringp (car a)))
      (should (stringp (cdr a))))
    (should-not (assoc "none" acts))
    (dolist (n '("reload" "back" "dark-mode-toggle" "dark-mode-toggle-site"
                 "form-autofill" "container-new-temp"))
      (should (assoc n acts)))))

(ert-deftest cmacs-gsurf-control-core-action-map ()
  "Every core action cmacs maps is a real gsurf action and a command."
  (skip-unless (and (fboundp 'cmacs-gsurf-actions)
                    (boundp 'cmacs-gsurf--core-action-commands)))
  (let ((acts (cmacs-gsurf-actions)))
    (dolist (entry cmacs-gsurf--core-action-commands)
      (should (assoc (car entry) acts))
      (should (commandp (cdr entry))))))

(ert-deftest cmacs-gsurf-control-input-modes ()
  "Input modes are the five GsurfModePolicy labels, lower-cased."
  (skip-unless (fboundp 'cmacs-gsurf-input-modes))
  (should (equal (cmacs-gsurf-input-modes)
                 '(normal insert follow find passthrough)))
  (should (memq (cmacs-gsurf-input-mode) (cmacs-gsurf-input-modes))))

(ert-deftest cmacs-gsurf-control-containers-display-free ()
  "The container registry answers in batch; a bad id is refused."
  (skip-unless (fboundp 'cmacs-gsurf-containers))
  (should (listp (cmacs-gsurf-containers)))
  (should (memq (cmacs-gsurf-containers-enabled-p) '(nil t)))
  (should-error (cmacs-gsurf-container-define "bad id!")
                :type 'cmacs-gsurf-error)
  (should-error (cmacs-gsurf-container-define "temporary")
                :type 'cmacs-gsurf-error))

(ert-deftest cmacs-gsurf-control-keybinds-shape ()
  "Keybinding help rows are plists with the documented keys."
  (skip-unless (fboundp 'cmacs-gsurf-keybinds))
  (let ((rows (cmacs-gsurf-keybinds)))
    (should (listp rows))
    (dolist (r rows)
      (should (plist-member r :key))
      (should (plist-member r :source))
      (should (plist-member r :description)))))

(ert-deftest cmacs-gsurf-control-elisp-surface ()
  "Commands, hooks and key bindings of cmacs-gsurf-control.el exist."
  (skip-unless (featurep 'cmacs-gsurf-control))
  (dolist (cmd '(cmacs-gsurf-press-key cmacs-gsurf-type-text
                 cmacs-gsurf-click-at cmacs-gsurf-click-selector
                 cmacs-gsurf-focus-first-input cmacs-gsurf-cookie-add
                 cmacs-gsurf-proxy cmacs-gsurf-open-in-container
                 cmacs-gsurf-open-in-temporary-container
                 cmacs-gsurf-reopen-in-container cmacs-gsurf-tree
                 cmacs-gsurf-run-action cmacs-gsurf-dark-mode-toggle
                 cmacs-gsurf-dark-mode-toggle-site cmacs-gsurf-form-autofill
                 cmacs-gsurf-keybinds-help))
    (should (commandp cmd)))
  (should (boundp 'cmacs-gsurf-input-mode-changed-functions))
  (should (boundp 'cmacs-gsurf-editing-changed-functions))
  (should (eq (lookup-key cmacs-gsurf-mode-map "?") #'cmacs-gsurf-keybinds-help))
  (should (eq (lookup-key cmacs-gsurf-mode-map "T") #'cmacs-gsurf-tree))
  (should (eq (lookup-key cmacs-gsurf-mode-map (kbd "C-c C-x"))
              #'cmacs-gsurf-run-action))
  (should (eq (lookup-key cmacs-gsurf-mode-map (kbd "C-M-d"))
              #'cmacs-gsurf-dark-mode-toggle))
  ;; The C bridges call these by name.
  (should (fboundp 'cmacs-gsurf--open-child))
  (should (>= (cdr (func-arity 'cmacs-gsurf--open-popup)) 2)))

(ert-deftest cmacs-gsurf-control-tree-order ()
  "Buffers are ordered depth-first under their openers."
  (skip-unless (fboundp 'cmacs-gsurf--tree-order))
  (should (equal (cmacs-gsurf--tree-order
                  '((a 1 nil) (b 2 1) (c 3 2) (d 4 1) (e 5 99)))
                 '((a . 0) (b . 1) (c . 2) (d . 1) (e . 0))))
  ;; A cycle (impossible in gsurf) is still listed, once each.
  (should (equal (length (cmacs-gsurf--tree-order '((x 1 2) (y 2 1)))) 2))
  (should-not (cmacs-gsurf--tree-order nil)))

(ert-deftest cmacs-gsurf-control-event-to-key ()
  "Emacs events translate to gsurf key names and modifiers."
  (skip-unless (fboundp 'cmacs-gsurf--event-to-key))
  (should (equal (cmacs-gsurf--event-to-key ?a) '("a")))
  (should (equal (cmacs-gsurf--event-to-key ?A) '("A")))
  (should (equal (cmacs-gsurf--event-to-key ?\C-a) '("a" control)))
  (should (equal (cmacs-gsurf--event-to-key 'M-return) '("Return" meta)))
  (should (equal (cmacs-gsurf--event-to-key 'f5) '("F5")))
  (should (equal (cmacs-gsurf--event-to-key ?\s) '("space")))
  (should (equal (cmacs-gsurf--event-to-key 'prior) '("Page_Up"))))

(ert-deftest cmacs-gsurf-control-modifier-strings ()
  "MCP/D-Bus modifier strings parse into modifier symbols."
  (skip-unless (fboundp 'cmacs-gsurf--modifiers-from-string))
  (should-not (cmacs-gsurf--modifiers-from-string nil))
  (should-not (cmacs-gsurf--modifiers-from-string ""))
  (should (equal (cmacs-gsurf--modifiers-from-string "ctrl+shift")
                 '(control shift)))
  (should (equal (cmacs-gsurf--modifiers-from-string "C-M-s")
                 '(control meta super)))
  (should (equal (cmacs-gsurf--modifiers-from-string "S") '(shift))))

(ert-deftest cmacs-gsurf-control-mode-line-text ()
  "The input-mode indicator shows only while the page has the keys."
  (skip-unless (fboundp 'cmacs-gsurf--input-mode-text))
  (should (equal (cmacs-gsurf--input-mode-text 'normal nil nil) ""))
  (should (equal (cmacs-gsurf--input-mode-text 'insert t nil) ""))
  (should (equal (cmacs-gsurf--input-mode-text 'normal nil t) "-- NORMAL --  "))
  (should (equal (cmacs-gsurf--input-mode-text 'normal t t) "-- INSERT --  "))
  (should (equal (cmacs-gsurf--input-mode-text 'follow t t) "-- FOLLOW --  "))
  ;; In a buffer with no view the mode-line snippet is empty.
  (with-temp-buffer
    (should (equal (cmacs-gsurf--mode-line-input-mode) ""))))

(ert-deftest cmacs-gsurf-control-module-knobs-yaml ()
  "Module knobs merge into `cmacs-gsurf-modules' and render as YAML."
  (skip-unless (fboundp 'cmacs-gsurf--effective-modules))
  ;; All knobs at default: modules pass through untouched.
  (let ((cmacs-gsurf-modules '(("modal" :enabled t))))
    (should (equal (cmacs-gsurf--effective-modules) '(("modal" :enabled t)))))
  (let ((cmacs-gsurf-modules '(("modal" :enabled t)
                               ("dark_mode" :enabled nil :brightness 90)))
        (cmacs-gsurf-dark-mode t)
        (cmacs-gsurf-dark-mode-style 'native)
        (cmacs-gsurf-dark-mode-sites '((:match "github" :mode native)))
        (cmacs-gsurf-adblock t)
        (cmacs-gsurf-adblock-filter-lists
         '("~/a.txt" (:path "~/b.txt" :trusted t)))
        (cmacs-gsurf-hardening 'off)
        (cmacs-gsurf-languages '("en-US" "de")))
    (let ((mods (cmacs-gsurf--effective-modules)))
      ;; knob overrides the explicit entry's :enabled, keeps its options
      (should (equal (plist-get (cdr (assoc "dark_mode" mods)) :enabled) t))
      (should (equal (plist-get (cdr (assoc "dark_mode" mods)) :brightness) 90))
      (should (eq (plist-get (cdr (assoc "hardening" mods)) :enabled) nil))
      ;; the defcustom value itself is not mutated
      (should (equal (cdr (assoc "dark_mode" cmacs-gsurf-modules))
                     '(:enabled nil :brightness 90))))
    (let ((y (cmacs-gsurf--config-to-yaml)))
      (should (string-match-p "^browser:\n  languages: \\[\"en-US\", \"de\"\\]$" y))
      (should (string-match-p "^    mode: \"native\"$" y))
      (should (string-match-p "^    sites: \\[{match: \"github\", mode: \"native\"}\\]$" y))
      (should (string-match-p
               "^    filter_lists: \\[\"~/a.txt\", {path: \"~/b.txt\", trusted: true}\\]$"
               y))
      (should (string-match-p "^  hardening:\n    enabled: false$" y)))))

(ert-deftest cmacs-gsurf-control-yaml-values ()
  "YAML rendering of lists, vectors and plists."
  (skip-unless (fboundp 'cmacs-gsurf--yaml-scalar))
  (should (equal (cmacs-gsurf--yaml-scalar []) "[]"))
  (should (equal (cmacs-gsurf--yaml-scalar '("a" 1 t)) "[\"a\", 1, true]"))
  (should (equal (cmacs-gsurf--yaml-scalar '(:k "v" :n 2)) "{k: \"v\", n: 2}"))
  (should (equal (cmacs-gsurf--yaml-scalar 'filter) "\"filter\"")))

(ert-deftest cmacs-gsurf-control-mcp-helpers ()
  "MCP/D-Bus helpers exist and the list helpers return JSON arrays."
  (skip-unless (featurep 'cmacs-gsurf-control))
  (dolist (fn '(cmacs-gsurf-mcp-click cmacs-gsurf-mcp-type-text
                cmacs-gsurf-mcp-press-key cmacs-gsurf-mcp-click-element
                cmacs-gsurf-mcp-set-cookie cmacs-gsurf-mcp-toggle-module
                cmacs-gsurf-mcp-run-action cmacs-gsurf-mcp-list-actions
                cmacs-gsurf-mcp-list-containers))
    (should (fboundp fn)))
  (when (fboundp 'cmacs-gsurf-actions)
    (let ((arr (json-parse-string (cmacs-gsurf-mcp-list-actions)
                                  :object-type 'alist)))
      (should (vectorp arr))
      (should (> (length arr) 40))
      (let ((reload (seq-find (lambda (o) (equal (alist-get 'name o) "reload"))
                              arr))
            (dark (seq-find (lambda (o) (equal (alist-get 'name o)
                                               "dark-mode-toggle"))
                            arr)))
        (should (equal (alist-get 'handler reload) "cmacs"))
        (should (equal (alist-get 'handler dark) "module")))))
  (when (fboundp 'cmacs-gsurf-containers)
    (should (vectorp (json-parse-string (cmacs-gsurf-mcp-list-containers)))))
  ;; No gsurf buffer: the buffer-targeting helpers refuse cleanly.
  (when (fboundp 'cmacs-gsurf-type)
    (let ((cmacs-gsurf--buffers nil))
      (should-error (cmacs-gsurf-mcp-type-text "x") :type 'user-error))))

;;;; gsurf 0.7: secret hold, fill, frames, export, site zoom

(defconst cmacs-gsurf-tests--hold-message
  "Refused: this gsurf page is under a secret hold until it navigates away"
  "CMACS_GSURF_SECRET_HOLD_MESSAGE, the one words of a refused read.")

(defun cmacs-gsurf-tests--source (relative)
  "Return the text of RELATIVE under the source tree, or nil."
  (let ((root (locate-dominating-file
               (or load-file-name buffer-file-name default-directory)
               "cmacs/gsurf/cmacs-gsurf-control.c")))
    (and root
         (with-temp-buffer
           (insert-file-contents (expand-file-name relative root))
           (buffer-string)))))

(defun cmacs-gsurf-tests--defun-body (text name)
  "Return the C body of the DEFUN called NAME in TEXT, or nil."
  (let ((start (string-search (format "DEFUN (\"%s\"," name) text)))
    (when start
      (let* ((open (string-search "\n{\n" text start))
             (close (string-search "\n}\n" text open)))
        (substring text open close)))))

(ert-deftest cmacs-gsurf-07-defuns-present ()
  "The gsurf 0.7 primitives are defined."
  (skip-unless (fboundp 'cmacs-gsurf-supported-p))
  (dolist (fn '(cmacs-gsurf-secret-hold-p cmacs-gsurf-set-secret-hold
                cmacs-gsurf--fill-secret cmacs-gsurf-frames
                cmacs-gsurf-run-javascript-in-frame
                cmacs-gsurf-click-in-frame cmacs-gsurf-type-in-frame
                cmacs-gsurf-export-page cmacs-gsurf-site-zoom-lookup
                cmacs-gsurf-site-zoom-remember cmacs-gsurf-site-for-uri))
    (should (fboundp fn))))

(ert-deftest cmacs-gsurf-07-commands-present ()
  "The gsurf 0.7 commands and options are defined."
  (skip-unless (featurep 'cmacs-gsurf-page))
  (dolist (cmd '(cmacs-gsurf-fill-secret cmacs-gsurf-list-frames
                 cmacs-gsurf-eval-in-frame cmacs-gsurf-export))
    (should (commandp cmd)))
  (should (boundp 'cmacs-gsurf-remember-zoom))
  (should-not (default-value 'cmacs-gsurf-remember-zoom))
  (should (stringp cmacs-gsurf-site-zoom-file)))

(ert-deftest cmacs-gsurf-secret-hold-error-is-a-gsurf-error ()
  "A refused read is `cmacs-gsurf-secret-hold', a `cmacs-gsurf-error'."
  (skip-unless (fboundp 'cmacs-gsurf-secret-hold-p))
  (should (equal (get 'cmacs-gsurf-secret-hold 'error-conditions)
                 '(cmacs-gsurf-secret-hold cmacs-gsurf-error error))))

(ert-deftest cmacs-gsurf-secret-hold-gate-on-every-read ()
  "Every primitive that reads a page asks the secret-hold gate first.
A source guard: the gate itself needs a live view, which batch has not,
so this is what keeps a new or edited read primitive from skipping it."
  (let ((defuns (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf-defuns.c"))
        (control (cmacs-gsurf-tests--source
                  "cmacs/gsurf/cmacs-gsurf-control.c")))
    (skip-unless (and defuns control))
    (pcase-dolist (`(,text . ,names)
                   `((,defuns "cmacs-gsurf-get-uri"
                              "cmacs-gsurf-get-title"
                              "cmacs-gsurf-run-javascript"
                              "cmacs-gsurf-run-javascript-async"
                              "cmacs-gsurf-snapshot"
                              "cmacs-gsurf-print-to-pdf")
                     (,control "cmacs-gsurf-frames"
                               "cmacs-gsurf-run-javascript-in-frame"
                               "cmacs-gsurf-export-page"
                               "cmacs-gsurf-get-source"
                               "cmacs-gsurf-execute-command"
                               "cmacs-gsurf-dispatch-action")))
      (dolist (name names)
        (ert-info (name :prefix "DEFUN: ")
          (let ((body (cmacs-gsurf-tests--defun-body text name)))
            (should body)
            (should (string-search "cmacs_gsurf_require_no_secret" body))))))
    ;; A value that comes back after a hold went on is dropped too.
    (should (string-search "c->gated && cmacs_gsurf_view_secret_held" control))
    (let ((view (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf-view.c")))
      (should (string-search "cmacs_gsurf_view_secret_held (\n    cmacs_gsurf_view_from_gsurf (c->view))"
                             view))
      ;; Nor does C push what the page says about itself: a title event
      ;; renames the buffer, and goes out on D-Bus.
      (dolist (fn '("on_uri_changed" "on_title_changed"))
        (ert-info (fn :prefix "handler: ")
          (should (string-match-p
                   (concat "^" fn " ([^)]*)\n{\\(?:.\\|\n\\)\\{0,300\\}?"
                           "page_text_held (v)) return;")
                   view))))
      (should (string-match-p
               (concat "^cmacs_gsurf_js_message ([^)]*)\n{"
                       "\\(?:.\\|\n\\)\\{0,700\\}?"
                       "cmacs_gsurf_view_secret_held (v))\n    return;")
               view)))
    ;; A picture of an --lrg frame has the page in it.
    (dolist (file '("cmacs/lrgterm/cmacs-lrgterm.c"
                    "cmacs/lrgterm/cmacs-lrgvr.c"))
      (let ((text (cmacs-gsurf-tests--source file)))
        (when text
          (dolist (name '("lrg-capture-screen" "cmacs-lrg-vr-screenshot"))
            (let ((body (cmacs-gsurf-tests--defun-body text name)))
              (when body
                (should (string-search "cmacs_gsurf_lrg_require_capture"
                                       body))))))))
    ;; The words are fixed and say nothing about the page.
    (should (string-search
             (format "\"%s\"" cmacs-gsurf-tests--hold-message)
             (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf.h")))))

(ert-deftest cmacs-gsurf-secret-hold-gate-live ()
  "On a live view, a held page refuses scripts, snapshots and exports.
Needs a display and a WebKit process; skipped in batch."
  (skip-unless (and (fboundp 'cmacs-gsurf-set-secret-hold)
                    (not noninteractive) (display-graphic-p)))
  (let ((buf (generate-new-buffer " *gsurf-hold-test*")))
    (unwind-protect
        (progn
          (skip-unless (ignore-errors (cmacs-gsurf-attach buf t)))
          (should-not (cmacs-gsurf-secret-hold-p buf))
          (cmacs-gsurf-set-secret-hold buf)
          (should (cmacs-gsurf-secret-hold-p buf))
          (dolist (form `((cmacs-gsurf-run-javascript ,buf "1")
                          (cmacs-gsurf-run-javascript-async ,buf "1" #'ignore)
                          (cmacs-gsurf-get-uri ,buf)
                          (cmacs-gsurf-get-title ,buf)
                          (cmacs-gsurf-snapshot ,buf "/tmp/x.png")
                          (cmacs-gsurf-print-to-pdf ,buf "/tmp/x.pdf")
                          (cmacs-gsurf-frames ,buf #'ignore)
                          (cmacs-gsurf-run-javascript-in-frame
                           ,buf nil "1" #'ignore)
                          (cmacs-gsurf-export-page ,buf 'mhtml "/tmp/x.mht")
                          (cmacs-gsurf-get-source ,buf #'ignore)
                          (cmacs-gsurf-execute-command ,buf "reader-toggle")
                          (cmacs-gsurf-dispatch-action ,buf "print")))
            (ert-info ((symbol-name (car form)) :prefix "refused: ")
              (let ((err (should-error (eval form t)
                                       :type 'cmacs-gsurf-secret-hold)))
                (should (equal (cdr err)
                               (list cmacs-gsurf-tests--hold-message)))))))
      (ignore-errors (cmacs-gsurf-detach buf))
      (kill-buffer buf))))

(ert-deftest cmacs-gsurf-secret-hold-keys-cannot-copy ()
  "On a live view, a held page takes typing and no key that can copy it.
Select all and copy, and the clipboard has what no read would give.
Needs a display and a WebKit process; skipped in batch."
  (skip-unless (and (fboundp 'cmacs-gsurf-set-secret-hold)
                    (not noninteractive) (display-graphic-p)))
  (let ((buf (generate-new-buffer " *gsurf-hold-test*")))
    (unwind-protect
        (progn
          (skip-unless (ignore-errors (cmacs-gsurf-attach buf t)))
          (cmacs-gsurf-set-secret-hold buf)
          (pcase-dolist (`(,key . ,mods)
                         '(("a" control) ("c" control) ("x" control)
                           (#xff63 control) ("c" super) ; Insert
                           ("c" meta)
                           ("Right" shift) ("End" shift) ("Delete" shift)
                           (#x1008ff57))) ; XF86Copy
            (ert-info ((format "%S %S" key mods) :prefix "key: ")
              (should-error (cmacs-gsurf-send-key buf key mods)
                            :type 'cmacs-gsurf-secret-hold)))
          (dolist (args '(("a") ("A" shift) ("Tab") ("Tab" shift) ("Enter")))
            (ert-info ((format "%S" args) :prefix "key: ")
              (condition-case nil
                  (cmacs-gsurf-send-key buf (car args) (cdr args))
                (cmacs-gsurf-secret-hold (ert-fail "refused"))
                (cmacs-gsurf-error nil)))))
      (ignore-errors (cmacs-gsurf-detach buf))
      (kill-buffer buf))))

(ert-deftest cmacs-gsurf-secret-hold-guards-chords ()
  "`cmacs-gsurf-send-key' asks the gate before a key that can copy.
A source guard, for the reason `cmacs-gsurf-secret-hold-gate-on-every-read'
gives."
  (let ((control (cmacs-gsurf-tests--source
                  "cmacs/gsurf/cmacs-gsurf-control.c")))
    (skip-unless control)
    (let* ((body (cmacs-gsurf-tests--defun-body control "cmacs-gsurf-send-key"))
           (gate (string-search "if (key_takes_text (keyval, mask))\n    cmacs_gsurf_require_no_secret" body)))
      (should gate)
      (should (< gate (string-search "cmacs_gsurf_view_send_input" body))))))

(ert-deftest cmacs-gsurf-destroy-disconnects-whatever-the-backend ()
  "A view's handlers go before the view does, with or without a widget.
Under --lrg there is no widget, and the disconnect was in the branch for
one: a signal after the buffer was killed reached freed memory.  A source
guard, a view needing a display."
  (let ((view (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf-view.c")))
    (skip-unless view)
    (let* ((start (string-search "\ncmacs_gsurf_view_destroy (CmacsGsurfView *v)\n{"
                                 view))
           (body (substring view start (string-search "\n}\n" view start))))
      (should (string-match
               "if (v->view != NULL)\n +g_signal_handlers_disconnect_by_data (v->view, v);"
               body))
      (should (< (match-beginning 0)
                 (string-search "if (v->widget != NULL)" body))))))

(ert-deftest cmacs-gsurf-module-org-capture-passes-the-text ()
  "The text of an `org-capture:' link reaches `org-capture'.
The variable was bound lexically, since org-capture was not loaded when
the file was compiled, and the capture came up empty.  Only compiled code
does that, so a child compiles the file without org-capture and runs it."
  (let ((source (locate-library "cmacs-gsurf.el"))
        (dir (make-temp-file "cmacs-gsurf-compile-" t)))
    (skip-unless source)
    (unwind-protect
        (with-temp-buffer
          (copy-file source (file-name-as-directory dir))
          (let ((status
                 (call-process
                  (expand-file-name invocation-name invocation-directory)
                  nil t nil "--batch" "-Q" "-L" (file-name-directory source)
                  "--eval"
                  (prin1-to-string
                   `(let ((file ,(expand-file-name "cmacs-gsurf.el" dir)))
                      (require 'bytecomp)
                      (byte-compile-file file)
                      (when (featurep 'org-capture)
                        (error "org-capture was loaded"))
                      (load (concat file "c") nil t t)
                      (require 'org-capture)
                      (fset 'org-capture
                            (lambda (&rest _)
                              (princ (format "got %S" org-capture-initial))))
                      (cmacs-gsurf--module-org-capture "from the page"))))))
            (ert-info ((buffer-string) :prefix "child output: ")
              (should (eql status 0))
              (should (string-search "got \"from the page\""
                                     (buffer-string))))))
      (delete-directory dir t))))

(ert-deftest cmacs-gsurf-fill-secret-primitive-refuses-rpc ()
  "The C fill refuses under `inhibit-interaction' before anything else.
No view, no auth-source and no page is reached: the RPC dispatch binds
`inhibit-interaction', and an RPC never fills a secret."
  (skip-unless (fboundp 'cmacs-gsurf--fill-secret))
  (with-temp-buffer
    (let* ((inhibit-interaction t)
           (err (should-error
                 (cmacs-gsurf--fill-secret (current-buffer) "example.com"
                                           nil "hunter2")
                 :type 'cmacs-gsurf-error)))
      (should (equal (cdr err)
                     '("filling a secret is for the user only"))))))

(ert-deftest cmacs-gsurf-fill-secret-rpc-cannot-rebind-its-way-in ()
  "Filling a secret over D-Bus is refused whatever the form binds.
The form is the client's own, so `inhibit-interaction' was its to rebind.
What it leaves behind, a timer or a thread, gets no further.  Both halves
are asked, the Lisp one before auth-source is.  In a child, on a private
bus that can activate nothing; with no page, being let through is another
error than the refusal."
  (skip-unless (fboundp 'cmacs-gsurf--asked-from-aside-p))
  (skip-unless (fboundp 'cmacs-dbus-start))
  (skip-unless (and (executable-find "gdbus") (executable-find "timeout")
                    (executable-find "dbus-run-session")))
  (let* ((dir (make-temp-file "cmacs-gsurf-rpc-" t))
         (conf (expand-file-name "bus.conf" dir))
         (process-environment
          (append (list "DISPLAY" "WAYLAND_DISPLAY" (concat "HOME=" dir)
                        (concat "XDG_RUNTIME_DIR=" dir)
                        (concat "XDG_CONFIG_HOME=" dir)
                        (concat "XDG_CACHE_HOME=" dir)
                        (concat "XDG_DATA_HOME=" dir)
                        (concat "XDG_STATE_HOME=" dir))
                  process-environment))
         (forms
          '(progn
             (require 'cmacs-gsurf)
             (require 'auth-source)
             (defvar late nil)
             (defvar asked nil)
             (advice-add 'auth-source-search :override
                         (lambda (&rest _) (setq asked t) nil))
             (defun try ()
               (let ((inhibit-interaction nil))
                 (mapcar (lambda (f)
                           (condition-case err (funcall f)
                             (error (error-message-string err))))
                         (list #'cmacs-gsurf-fill-secret
                               (lambda ()
                                 (cmacs-gsurf--fill-secret
                                  (current-buffer) "example.com" nil "x"))))))
             (defun refused (result)
               (and (= 2 (length result))
                    (seq-every-p (lambda (r)
                                   (string-match-p "secret is for the user" r))
                                 result)))
             (defun let-through (result)
               (not (seq-some (lambda (r)
                                (string-match-p "secret is for the user" r))
                              result)))
             (defun rpc (form)
               (let ((p (make-process
                         :name "gdbus" :noquery t :sentinel #'ignore
                         :command
                         (list "gdbus" "call" "--session" "--timeout" "20"
                               "--dest" (cmacs-dbus-name)
                               "--object-path" "/org/cmacs/Editor"
                               "--method" "org.cmacs.Editor1.Eval"
                               (prin1-to-string form))))
                     (end (+ (float-time) 30)))
                 (while (and (process-live-p p) (< (float-time) end))
                   (accept-process-output nil 0.05))
                 (unless (eql 0 (process-exit-status p)) (error "No RPC"))))
             (defun check (what ok)
               (unless ok (error "%s: %S" what late)))
             (cmacs-dbus-start)
             (check "The user's own" (let-through (setq late (try))))
             (setq late nil)
             (rpc '(progn (setq late (try)) 1))
             (check "Direct" (refused late))
             (setq late nil)
             (rpc '(progn (run-at-time 0 nil (lambda () (setq late (try)))) 1))
             (sleep-for 0.3)
             (check "Timer" (refused late))
             (setq late nil)
             (rpc '(with-current-buffer "*scratch*"
                     (make-thread (lambda () (sleep-for 0.1)
                                    (setq late (try))))
                     1))
             (dotimes (_ 10) (sleep-for 0.05))
             (check "Thread" (refused late))
             (check "auth-source was asked" (not asked))
             (check "The user's own afterwards"
                    (let-through (setq late (try))))
             (princ "child: ok"))))
    (unwind-protect
        (progn
          (with-temp-file conf
            (insert "<busconfig><type>session</type><listen>unix:dir=" dir
                    "</listen><policy context=\"default\">"
                    "<allow send_destination=\"*\"/><allow own=\"*\"/>"
                    "<allow receive_sender=\"*\"/></policy></busconfig>"))
          (with-temp-buffer
            (let ((status
                   (call-process
                    "timeout" nil t nil "100" "dbus-run-session"
                    (concat "--config-file=" conf) "--"
                    (expand-file-name invocation-name invocation-directory)
                    "--batch" "-Q" "-L"
                    (file-name-directory (locate-library "cmacs-gsurf"))
                    "--eval" (prin1-to-string forms))))
              (ert-info ((buffer-string) :prefix "child output: ")
                (should (eql status 0))
                (should (string-search "child: ok" (buffer-string)))))))
      (delete-directory dir t))))

(ert-deftest cmacs-gsurf-fill-secret-refuses-agent-contexts ()
  "`cmacs-gsurf-fill-secret' refuses every agent and RPC context.
The refusal comes first: no buffer is looked at and auth-source is
never asked."
  (skip-unless (featurep 'cmacs-gsurf-page))
  (require 'auth-source)
  (cl-letf (((symbol-function 'auth-source-search)
             (lambda (&rest _) (error "auth-source must not be asked")))
            ((symbol-function 'cmacs-gsurf--target-buffer)
             (lambda () (error "no buffer must be looked at"))))
    (dolist (binding '((inhibit-interaction . t)
                       (cmacs-brigade-current-call . (:tool "x"))
                       (cmacs-redact--as-model . t)
                       (cmacs-redact--in-tool-call . t)
                       (cmacs-journal--in-tool-call . t)))
      (ert-info ((symbol-name (car binding)) :prefix "bound: ")
        (let ((err (should-error
                    (cl-progv (list (car binding)) (list (cdr binding))
                      (cmacs-gsurf-fill-secret))
                    :type 'user-error)))
          (should (equal (cdr err)
                         (list cmacs-gsurf-fill-secret-refusal))))))))

(ert-deftest cmacs-gsurf-fill-secret-has-no-agent-surface ()
  "Filling a secret is human-only: no tool, D-Bus method or verb.
The user's decision; a source guard so no surface grows one."
  (let ((tools (cmacs-gsurf-tests--source "lisp/cmacs/cmacs-gsurf-tools.el"))
        (dbus (cmacs-gsurf-tests--source "cmacs/dbus/cmacs-dbus-iface-gsurf.c"))
        (alias (cmacs-gsurf-tests--source "cmacs/emacsctl/ctl-cmd-alias.c"))
        (fwd (cmacs-gsurf-tests--source
              "cmacs/dbus/cmacs-dbus-forward-table.h")))
    (skip-unless (and tools dbus alias fwd))
    (should-not (string-match-p
                 "deftool[ \t]+gsurf-[a-z-]*\\(?:fill\\|secret\\)" tools))
    (should-not (string-match-p "(cmacs-gsurf--fill-secret\\|(cmacs-gsurf-fill-secret"
                                tools))
    (let ((case-fold-search nil))
      (should-not (string-match-p
                   "<method name='[A-Za-z]*\\(?:Fill\\|Secret\\)" dbus)))
    (dolist (text (list alias fwd))
      (should-not (string-match-p "\"gsurf_[a-z_]*\\(?:fill\\|secret\\)"
                                  text))))
  (when (fboundp 'cmacs-capability-describe)
    (dolist (entry (cmacs-capability-describe))
      (should-not (string-match-p "fill\\|secret"
                                  (plist-get entry :name))))))

(ert-deftest cmacs-gsurf-frame-argument-is-never-a-uri ()
  "A frame is an id or a site; URI text is refused before any view."
  (skip-unless (fboundp 'cmacs-gsurf-run-javascript-in-frame))
  (with-temp-buffer
    (dolist (frame '("https://ads.example/frame" "example.com/path"
                     "example.com?x=1"))
      (ert-info (frame :prefix "frame: ")
        (let ((err (should-error
                    (cmacs-gsurf-run-javascript-in-frame
                     (current-buffer) frame "1" #'ignore)
                    :type 'cmacs-gsurf-error)))
          (should (string-match-p "not a URI" (cadr err))))
        (should-error (cmacs-gsurf-click-in-frame (current-buffer) frame 1 2)
                      :type 'cmacs-gsurf-error)
        (should-error (cmacs-gsurf-type-in-frame (current-buffer) frame
                                                 "input" "x")
                      :type 'cmacs-gsurf-error)))
    ;; An id or a site gets as far as the missing view.
    (dolist (frame '(3 "3" "example.com" "*.example.com" "example.com:8443"))
      (let ((err (should-error
                  (cmacs-gsurf-run-javascript-in-frame
                   (current-buffer) frame "1" #'ignore)
                  :type 'cmacs-gsurf-error)))
        (should (equal (cadr err) "no gsurf view attached to buffer"))))))

(ert-deftest cmacs-gsurf-site-zoom-roundtrip ()
  "Per-site zoom is kept per host, in an owner-only YAML file."
  (skip-unless (fboundp 'cmacs-gsurf-site-zoom-remember))
  (let* ((dir (make-temp-file "cmacs-gsurf-zoom" t))
         (file (expand-file-name "site-zoom.yaml" dir)))
    (unwind-protect
        (progn
          (should (equal (cmacs-gsurf-site-for-uri "https://WWW.Ex.org:8/a")
                         "www.ex.org"))
          (should-not (cmacs-gsurf-site-for-uri "about:blank"))
          (should-not (cmacs-gsurf-site-zoom-lookup file "https://a.example/"))
          (cmacs-gsurf-site-zoom-remember file "https://a.example/x" 1.5 1.0)
          (should (= (cmacs-gsurf-site-zoom-lookup file "https://a.example/y")
                     1.5))
          (should-not (cmacs-gsurf-site-zoom-lookup file "https://b.example/"))
          (should (= (logand (file-modes file) #o077) 0))
          ;; The default level forgets the site.
          (cmacs-gsurf-site-zoom-remember file "https://a.example/" 1.0 1.0)
          (should-not (cmacs-gsurf-site-zoom-lookup file "https://a.example/")))
      (delete-directory dir t))))

(ert-deftest cmacs-gsurf-site-zoom-hooks-respect-the-option ()
  "Nothing is remembered or applied while `cmacs-gsurf-remember-zoom' is nil."
  (skip-unless (featurep 'cmacs-gsurf-page))
  (let ((cmacs-gsurf-remember-zoom nil)
        (called nil))
    (cl-letf (((symbol-function 'cmacs-gsurf-site-zoom-remember)
               (lambda (&rest _) (setq called t)))
              ((symbol-function 'cmacs-gsurf-site-zoom-lookup)
               (lambda (&rest _) (setq called t))))
      (with-temp-buffer
        (cmacs-gsurf-page--remember-site-zoom (current-buffer) 1.5)
        (cmacs-gsurf-page--apply-site-zoom (current-buffer) 'committed)))
    (should-not called)))

(ert-deftest cmacs-gsurf-lite-extract-text-masks-and-holds ()
  "gsurf_extract_text never returns a password typed into gsurf-lite.
Password fields read as bullets, and while the page a password was typed
into is still shown the read is refused with the secret-hold words."
  (require 'cmacs-gsurf-lite nil t)
  (skip-unless (featurep 'cmacs-gsurf-lite))
  (let ((buf (generate-new-buffer " *gsurf-lite-test*"))
        (cmacs-gsurf-lite--buffers nil))
    (unwind-protect
        (progn
          (with-current-buffer buf
            (setq cmacs-gsurf-lite--base-url "https://login.example/")
            (insert "User: ")
            (insert (propertize "zach" 'cmacs-gsurf-lite-field
                                '(:type "text")))
            (insert " Password: ")
            (insert (propertize "hunter 2" 'cmacs-gsurf-lite-field
                                '(:type "password")))
            (insert " end"))
          (push buf cmacs-gsurf-lite--buffers)
          (let ((text (cmacs-gsurf-lite-mcp-extract-text (buffer-name buf))))
            (should (string-search "zach" text))
            (should-not (string-search "hunter" text))
            (should (string-search "••••••••" text)))
          ;; Typed into this page: refused while it is still shown.
          (with-current-buffer buf (cmacs-gsurf-lite--note-secret))
          (let ((err (should-error
                      (cmacs-gsurf-lite-mcp-extract-text (buffer-name buf))
                      :type 'cmacs-gsurf-secret-hold)))
            (should (equal (cdr err)
                           (list cmacs-gsurf-tests--hold-message))))
          ;; The page navigated: readable again.
          (with-current-buffer buf
            (setq cmacs-gsurf-lite--base-url "https://login.example/home"))
          (should (stringp (cmacs-gsurf-lite-mcp-extract-text
                            (buffer-name buf)))))
      (kill-buffer buf))))

;;;; Held pages, frames, names, prompts -------------------------------

(ert-deftest cmacs-gsurf-held-page-shows-what-was-pushed-before ()
  "Under a hold the mode line keeps the URI from before it.
The primitives refuse, and the line must not fall back to nothing."
  (skip-unless (featurep 'cmacs-gsurf))
  (with-temp-buffer
    (let ((held nil))
      (cl-letf (((symbol-function 'cmacs-gsurf-attached-p) #'always)
                ((symbol-function 'cmacs-gsurf-secret-hold-p)
                 (lambda (_) held))
                ((symbol-function 'cmacs-gsurf-get-uri)
                 (lambda (_)
                   (if held
                       (signal 'cmacs-gsurf-secret-hold '("no"))
                     "https://login.example/"))))
        (cmacs-gsurf--on-uri (current-buffer) "https://login.example/")
        (should (equal (cmacs-gsurf--mode-line-url) "https://login.example/"))
        (setq held t)
        (should (equal (cmacs-gsurf--mode-line-url)
                       "https://login.example/"))
        (should (equal (cmacs-gsurf-known-uri (current-buffer))
                       "https://login.example/"))))))

(ert-deftest cmacs-gsurf-reposition-looks-after-every-frame ()
  "A page shown in another frame is placed there, not hidden.
The hooks run for one frame; its windows alone say nothing about the
views of the others."
  (skip-unless (featurep 'cmacs-gsurf))
  (let* ((buf (generate-new-buffer " *gsurf-frame-test*"))
         (gone (generate-new-buffer " *gsurf-frame-test-2*"))
         (win (selected-window))
         (cmacs-gsurf--buffers (list buf gone))
         placed hidden)
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-gsurf--placeable-frames)
                   (lambda () '(frame-a frame-b)))
                  ((symbol-function 'window-list)
                   (lambda (frame &rest _) (and (eq frame 'frame-b) (list win))))
                  ((symbol-function 'window-frame) (lambda (_) 'frame-b))
                  ((symbol-function 'window-buffer) (lambda (&rest _) buf))
                  ((symbol-function 'window-edges) (lambda (&rest _) '(1 2 11 22)))
                  ((symbol-function 'cmacs-gsurf-attached-p) #'always)
                  ((symbol-function 'cmacs-gsurf-offscreen-p) #'ignore)
                  ((symbol-function 'cmacs-gsurf-place)
                   (lambda (&rest args) (push args placed)))
                  ((symbol-function 'cmacs-gsurf-hide)
                   (lambda (b) (push b hidden)))
                  ((symbol-function 'cmacs-gsurf--update-focus) #'ignore))
          (cmacs-gsurf--reposition)
          (should (equal placed (list (list buf 'frame-b 1 2 10 20))))
          (should (equal hidden (list gone))))
      (kill-buffer buf)
      (kill-buffer gone))))

(ert-deftest cmacs-gsurf-frame-deletion-keeps-the-pages ()
  "The widgets leave a frame before GTK destroys them with it.
The C half is a source guard, a widget needing a display."
  (skip-unless (featurep 'cmacs-gsurf))
  (should (memq 'cmacs-gsurf--on-delete-frame
                (default-value 'delete-frame-functions)))
  (let (went)
    (cl-letf (((symbol-function 'cmacs-gsurf--frame-going)
               (lambda (f) (push f went))))
      (cmacs-gsurf--on-delete-frame 'a-frame))
    (should (equal went '(a-frame))))
  (let ((view (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf-view.c")))
    (skip-unless view)
    (let* ((start (string-search "\ncmacs_gsurf_frame_going (Lisp_Object frame)\n{"
                                 view))
           (body (and start
                      (substring view start (string-search "\n}\n" view start)))))
      (should body)
      (should (string-search "gtk_container_remove" body))
      ;; A gsurf-lite page is parked in a frame, and needs another one.
      (should (string-search "park_offscreen" body)))))

(ert-deftest cmacs-gsurf-name-given-out-keeps-working ()
  "The name `gsurf_open' answered with works after the title renamed it.
And the same title again does not flip the name to NAME<2> and back."
  (skip-unless (featurep 'cmacs-gsurf))
  (let* ((buf (generate-new-buffer "*gsurf*"))
         (given (buffer-name buf))
         (cmacs-gsurf--buffers (list buf))
         (cmacs-gsurf-rename-buffers t))
    (unwind-protect
        (progn
          (cmacs-gsurf--on-title buf "One")
          (let ((named (buffer-name buf)))
            (should (string-prefix-p "*gsurf: One*" named))
            (cmacs-gsurf--on-title buf "One")
            (should (equal (buffer-name buf) named))
            (cmacs-gsurf--on-title buf "One (1)")
            (should (string-prefix-p "*gsurf: One (1)*" (buffer-name buf)))
            (should (eq (cmacs-gsurf-buffer-named given) buf))
            (should (eq (cmacs-gsurf-buffer-named named) buf))
            (should (eq (cmacs-gsurf--mcp-target given) buf)))
          ;; Something else that has the name now is what is meant by it.
          (let ((other (get-buffer-create given)))
            (unwind-protect
                (should-not (cmacs-gsurf-buffer-named given))
              (kill-buffer other)))
          (should-not (cmacs-gsurf-buffer-named "*no such view*"))
          ;; gsurf-lite keeps its own list, and is renamed the same way.
          (let ((cmacs-gsurf--buffers nil))
            (should-not (cmacs-gsurf-buffer-named given))
            (should (eq (cmacs-gsurf-buffer-named given (list buf)) buf))))
      (kill-buffer buf))))

(ert-deftest cmacs-gsurf-scroll-is-no-script-of-the-callers ()
  "The scroll commands go through `cmacs-gsurf-scroll'.
`cmacs-gsurf-run-javascript' is refused under a secret hold, and then a
user who filled a password could not get to the button."
  (skip-unless (and (featurep 'cmacs-gsurf) (fboundp 'cmacs-gsurf-scroll)))
  (let (calls)
    (cl-letf (((symbol-function 'cmacs-gsurf-attached-p) #'always)
              ((symbol-function 'cmacs-gsurf-run-javascript)
               (lambda (&rest _) (signal 'cmacs-gsurf-secret-hold '("no"))))
              ((symbol-function 'cmacs-gsurf-scroll)
               (lambda (_buf dx dy &optional unit)
                 (push (list dx dy unit) calls))))
      (dolist (cmd '(cmacs-gsurf-scroll-down cmacs-gsurf-scroll-up
                     cmacs-gsurf-scroll-left cmacs-gsurf-scroll-right
                     cmacs-gsurf-scroll-half-down cmacs-gsurf-scroll-half-up
                     cmacs-gsurf-scroll-screen-down
                     cmacs-gsurf-scroll-screen-up
                     cmacs-gsurf-scroll-top cmacs-gsurf-scroll-bottom
                     cmacs-gsurf-scroll-line-down cmacs-gsurf-scroll-line-up))
        (call-interactively cmd))
      (should (equal (nreverse calls)
                     `((0 ,cmacs-gsurf-scroll-step nil)
                       (0 ,(- cmacs-gsurf-scroll-step) nil)
                       (,(- cmacs-gsurf-scroll-step) 0 nil)
                       (,cmacs-gsurf-scroll-step 0 nil)
                       (0 0.5 screen) (0 -0.5 screen)
                       (0 0.9 screen) (0 -0.9 screen)
                       (0 -1 edge) (0 1 edge)
                       (0 ,cmacs-gsurf-scroll-line-step nil)
                       (0 ,(- cmacs-gsurf-scroll-line-step) nil))))))
  (let ((defuns (cmacs-gsurf-tests--source
                 "cmacs/gsurf/cmacs-gsurf-defuns.c")))
    (skip-unless defuns)
    ;; It takes numbers and gives nothing back, so it needs no gate.
    (let ((body (cmacs-gsurf-tests--defun-body defuns "cmacs-gsurf-scroll")))
      (should body)
      (should-not (string-search "CHECK_STRING" body))
      (should-not (string-search "SSDATA" body)))))

(ert-deftest cmacs-gsurf-typed-address-goes-past-the-modules ()
  "What the user types at a prompt is offered to the gsurf modules.
A keyword gives the address; `elisp:' is done and opens no page; what no
module wants is what was typed."
  (skip-unless (featurep 'cmacs-gsurf))
  (let ((answer nil) (aside nil) asked)
    (cl-letf (((symbol-function 'cmacs-gsurf--apply-config) #'ignore)
              ((symbol-function 'cmacs-gsurf--asked-from-aside-p)
               (lambda () aside))
              ((symbol-function 'cmacs-gsurf--rewrite-typed-uri)
               (lambda (s) (push s asked) answer)))
      (should (equal (cmacs-gsurf--typed-url "gnu.org") "gnu.org"))
      (setq answer "https://wiki.example/?q=emacs")
      (should (equal (cmacs-gsurf--typed-url "w emacs") answer))
      (setq answer "about:blank")
      (should-error (cmacs-gsurf--typed-url "elisp:(ignore)")
                    :type 'user-error)
      ;; Not the user: never offered.
      (setq aside t asked nil)
      (should (equal (cmacs-gsurf--typed-url "elisp:(ignore)")
                     "elisp:(ignore)"))
      (should-not asked))))

(ert-deftest cmacs-gsurf-rewriter-is-for-the-prompt-only ()
  "Nothing that is handed an address offers it to the gsurf modules.
`elisp:FORM' runs FORM: from `gsurf_navigate' or a link that would be a
way to evaluate Lisp."
  (skip-unless (featurep 'cmacs-gsurf))
  (cl-letf (((symbol-function 'cmacs-gsurf--rewrite-typed-uri)
             (lambda (_) (ert-fail "offered to the modules")))
            ((symbol-function 'cmacs-gsurf-supported-p) #'always)
            ((symbol-function 'cmacs-gsurf-load-uri) #'ignore)
            ((symbol-function 'cmacs-gsurf-mode) #'ignore)
            ((symbol-function 'switch-to-buffer) #'ignore)
            ((symbol-function 'cmacs-gsurf--mcp-target)
             (lambda (&rest _) (current-buffer))))
    (with-temp-buffer
      (cmacs-gsurf-mcp-navigate "elisp:(ignore)")
      (cmacs-gsurf-open-url "elisp:(ignore)")
      (dolist (fn '(cmacs-gsurf cmacs-gsurf-browse-url cmacs-gsurf-mcp-open))
        (let ((b (funcall fn "elisp:(ignore)")))
          (kill-buffer b)))))
  (let ((dir (expand-file-name "cmacs/gsurf"
                               (locate-dominating-file
                                (or (locate-library "cmacs-gsurf") "/")
                                "AGENTS.md"))))
    (skip-unless (file-directory-p dir))
    (let (callers)
      (dolist (file (directory-files dir t "\\.c\\'"))
        (with-temp-buffer
          (insert-file-contents file)
          (while (search-forward "dispatch_rewrite_uri" nil t)
            (push (file-name-nondirectory file) callers))))
      (should (equal callers '("cmacs-gsurf-control.c")))
      (let ((body (cmacs-gsurf-tests--defun-body
                   (cmacs-gsurf-tests--source
                    "cmacs/gsurf/cmacs-gsurf-control.c")
                   "cmacs-gsurf--rewrite-typed-uri")))
        (should (< (string-search "cmacs_dispatch_asked_from_aside_p ()" body)
                   (string-search "dispatch_rewrite_uri" body)))))))

(ert-deftest cmacs-gsurf-ai-sends-the-page-through-the-rules ()
  "Summarize and ask stream, and send the page as the rules rewrote it."
  (skip-unless (featurep 'cmacs-gsurf))
  (require 'cmacs-gsurf-ai)
  (require 'cmacs-ai-textops nil t)
  (skip-unless (featurep 'cmacs-ai-textops))
  (require 'cmacs-redact)
  (let ((cmacs-gsurf-ai-max-chars 24)
        sent excluded)
    (cl-letf (((symbol-function 'cmacs-gsurf-attached-p) #'always)
              ((symbol-function 'cmacs-gsurf-get-uri)
               (lambda (_) "https://a.example/?token=s3cret"))
              ((symbol-function 'cmacs-gsurf-get-title)
               (lambda (_) "about s3cret"))
              ((symbol-function 'cmacs-gsurf--page-text)
               (lambda (_ callback)
                 (funcall callback "the word is s3cret and then more text")))
              ((symbol-function 'cmacs-redact-buffer-p)
               (lambda (_) (and cmacs-redact--as-model excluded)))
              ((symbol-function 'cmacs-redact-url)
               (lambda (u) (if cmacs-redact--as-model
                               (string-replace "s3cret" "X" u) u)))
              ((symbol-function 'cmacs-redact-text)
               (lambda (s) (if cmacs-redact--as-model
                               (string-replace "s3cret" "X" s) s)))
              ;; The one that waited for the whole answer.
              ((symbol-function 'cmacs-ai-prompt-sync)
               (lambda (&rest _) (ert-fail "blocked on the model")))
              ((symbol-function 'cmacs-ai-textops-stream)
               (lambda (_title _sub _system prompt &rest _)
                 (push prompt sent))))
      (with-temp-buffer
        (cmacs-gsurf-summarize)
        (cmacs-gsurf-ask "what is it?")
        (should (= (length sent) 2))
        (dolist (prompt sent)
          (should-not (string-search "s3cret" prompt))
          (should (string-search "https://a.example/?token=X" prompt))
          ;; Cut after the rules, not before: no half of a match goes out.
          (should (string-search "the word is X and then m" prompt))
          (should-not (string-search "more text" prompt)))
        (should (string-search "Question: what is it?" (car sent)))
        (setq excluded t sent nil)
        (should-error (cmacs-gsurf-summarize) :type 'user-error)
        (should-error (cmacs-gsurf-ask "?") :type 'user-error)
        (should-not sent)))))

(ert-deftest cmacs-gsurf-lrg-offscreen-pages-are-not-drawn ()
  "Under --lrg a gsurf-lite page is neither drawn nor clicked.
Its window shows the buffer's text.  And a page is drawn, and clicks are
mapped, in the text area: the mode line and the header line are the
user's.  A source guard, needing a display."
  (let ((lrg (cmacs-gsurf-tests--source "cmacs/gsurf/cmacs-gsurf-lrg.c"))
        (term (cmacs-gsurf-tests--source "cmacs/lrgterm/cmacs-lrgterm.c")))
    (skip-unless (and lrg term))
    ;; Every lookup is the one that leaves offscreen views out.
    (should (= 1 (with-temp-buffer
                   (insert lrg)
                   (count-matches "cmacs_gsurf_view_for_buffer (" (point-min)
                                  (point-max)))))
    (let ((shown (substring lrg (string-search "\nlrg_shown_view (" lrg))))
      (should (< (string-search "!cmacs_gsurf_view_offscreen_p (v)" shown)
                 (string-search "\n}\n" shown))))
    (should-not (string-search "WINDOW_PIXEL_HEIGHT" lrg))
    (let* ((call (string-search "cmacs_gsurf_lrg_page_for_window (contents"
                                term))
           (before (substring term (- call 700) call)))
      (should (string-search "window_box (win, TEXT_AREA" before))
      (should-not (string-search "WINDOW_PIXEL_HEIGHT" before)))))

(provide 'cmacs-gsurf-tests)
;;; cmacs-gsurf-tests.el ends here
