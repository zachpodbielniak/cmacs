;;; cmacs-gsurf.el --- gsurf embedded web browser buffers  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Major mode + entry points for cmacs-gsurf, the gsurf-backed
;; embedded web browser.  Each `cmacs-gsurf-mode' buffer owns a live
;; WebKitGTK view (a GsurfView) parented into the buffer's frame and
;; clipped to the window showing it (xwidget-style live embed via the C
;; bridge in cmacs/gsurf/).  The buffer text is a hidden placeholder;
;; the web view paints over the window body.
;;
;; gsurf's own modules (search engines, ad-block, vim modal navigation,
;; history, dark mode, ...) run in-process and apply to these views;
;; control is also available from Elisp, cmacsgi (GObject
;; Introspection: (gi-require "Gsurf" "0.7")), MCP, and cmacs-ai.

;;; Code:

(require 'subr-x)
(require 'cl-lib)
(require 'cmacs-evil)                   ;Evil/Doom keymap precedence
(require 'seq)
(require 'json)
(require 'format-spec)
(require 'url-util)

(defgroup cmacs-gsurf nil
  "gsurf embedded web browser subsystem for cmacs."
  :group 'cmacs
  :prefix "cmacs-gsurf-")

(defcustom cmacs-gsurf-home-url "about:blank"
  "Default URL opened by `cmacs-gsurf' when none is supplied."
  :type 'string
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-default-zoom 1.0
  "Default zoom level (1.0 = 100%) for new gsurf views."
  :type 'number
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-search-url
  "https://duckduckgo.com/?q=%s"
  "URL template used by `cmacs-gsurf' for non-URL input.
The first %s is replaced with the URL-encoded query."
  :type 'string
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-scroll-step 80
  "Pixels scrolled by the `h'/`j'/`k'/`l' keys in a gsurf buffer.
These Emacs-side scroll commands run while Emacs holds focus (you do
not need to focus the page first).  When the page itself has focus, the
gsurf `modal' module does the scrolling instead."
  :type 'integer
  :group 'cmacs-gsurf)

(defvar cmacs-gsurf-load-changed-functions nil
  "Abnormal hook run when a gsurf view's load state changes.
Each function is called with (BUFFER EVENT), EVENT being one of the
symbols `started', `committed', `finished' or `failed'.")

(defvar cmacs-gsurf-uri-changed-functions nil
  "Abnormal hook run when a gsurf view's URI changes.
Each function is called with (BUFFER URI).")

(defvar cmacs-gsurf-title-changed-functions nil
  "Abnormal hook run when a gsurf view's title changes.
Each function is called with (BUFFER TITLE).")

(defvar cmacs-gsurf-module-event-functions nil
  "Abnormal hook run by the cmacs `emacs_bridge' gsurf module.
Each function is called with (EVENT URI), EVENT being a symbol such as
`navigated', `load-started', `load-committed' or `load-finished'.  This
fires for every gsurf view in the process (including module-initiated
navigations), so it is the place to hook process-wide browser
automation.")

(defvar cmacs-gsurf-hovered-uri-changed-functions nil
  "Abnormal hook run when the link under the pointer changes.
Each function is called with (BUFFER URI); URI is the empty string when
the pointer leaves a link.")

(defvar cmacs-gsurf-progress-changed-functions nil
  "Abnormal hook run as a gsurf view's load progresses.
Each function is called with (BUFFER FRACTION), FRACTION a float in
0.0-1.0.")

(defvar cmacs-gsurf-zoom-changed-functions nil
  "Abnormal hook run when the user changes a gsurf view's zoom.
Each function is called with (BUFFER LEVEL).  Run by
`cmacs-gsurf-zoom-in', `cmacs-gsurf-zoom-out' and
`cmacs-gsurf-zoom-reset' only -- never for zoom an agent or a load set
-- which is what per-site zoom memory (`cmacs-gsurf-remember-zoom')
records.")

(defvar cmacs-gsurf-crashed-functions nil
  "Abnormal hook run when a gsurf view's web process is terminated.
Each function is called with (BUFFER).")

(defvar cmacs-gsurf-favicon-changed-functions nil
  "Abnormal hook run when a gsurf view's favicon changes.
Each function is called with (BUFFER).")

(defvar cmacs-gsurf-download-changed-functions nil
  "Abnormal hook run on every gsurf download lifecycle change.
Each function is called with (ID URI DEST RECEIVED TOTAL STATE): ID is an
integer download id, URI the source, DEST the local destination path,
RECEIVED/TOTAL byte counts, and STATE one of the symbols `started',
`progress', `finished', `failed' or `cancelled'.  This is process-wide
\(not per-buffer); see `cmacs-gsurf-downloads'.")

(defcustom cmacs-gsurf-org-capture-template nil
  "Org-capture template key used by the `open_in_emacs' gsurf module
for `org-capture:' bar input.  Nil prompts for a template."
  :type '(choice (const :tag "Prompt" nil) string)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-show-hovered-uri t
  "When non-nil, show the link under the pointer in the echo area.
This mirrors `eww' / classic-browser hover behaviour and is driven by
`cmacs-gsurf-hovered-uri-changed-functions'."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-rename-buffers t
  "When non-nil, rename a gsurf buffer to reflect the page title.
The buffer is renamed to \"*gsurf: TITLE*\" (uniquified) as the title
changes, driven by `cmacs-gsurf-title-changed-functions'."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-auto-reload-on-crash nil
  "When non-nil, automatically reload a gsurf view whose web process died.
Otherwise the buffer shows an \"Aw, Snap\" notice and you reload with
\\<cmacs-gsurf-mode-map>\\[cmacs-gsurf-reload-buffer]."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-popup-display-function #'display-buffer
  "Function used to display a gsurf popup buffer (target=_blank etc.).
Called with the new gsurf buffer.  Set to `switch-to-buffer' to focus
popups, or nil to open them in the background without displaying."
  :type '(choice (const :tag "Background (do not display)" nil)
                 (function-item display-buffer)
                 (function-item switch-to-buffer)
                 function)
  :group 'cmacs-gsurf)

;;;; Configuration (Emacs-driven by default) --------------------------
;; cmacs-gsurf configures gsurf from Emacs and does NOT read gsurf's own
;; ~/.config/gsurf/config.yaml (or config.c) unless you opt in via
;; `cmacs-gsurf-load-user-config'.  `cmacs-gsurf-modules' is the primary
;; knob: it is synthesised into a gsurf `modules:' YAML document and
;; applied before the modules load, so it controls which modules are
;; enabled (modal gives vim hjkl + `f' link hints; search engines;
;; history; ...) and their options.

(defcustom cmacs-gsurf-modules
  '(("modal"          :enabled t)
    ("search_engines" :enabled t)
    ("history"        :enabled t))
  "Gsurf modules to configure, from Emacs Lisp.
An alist of (MODULE-NAME . PLIST).  Recognised PLIST keys:
  :enabled BOOL      -- enable or disable the module
  any other :KEY VAL -- a module-specific option (string, number or
                        boolean), passed through to the module's config.

This is synthesised into a gsurf `modules:' YAML document and applied
before the modules load, so it is the Emacs-side replacement for
~/.config/gsurf/config.yaml.  Modules that draw their own chrome
windows (chromebar, tabs, omnibar, find_bar, status_bar) are best left
disabled in the embedded browser; the defaults enable the windowless
ones: vim-style `modal' (hjkl scroll, `f' link hints, `i' insert),
`search_engines', and `history'.

Example:
  ((\"modal\"   :enabled t :scroll_step 100 :hint_chars \"asdfjkl\")
   (\"adblock\" :enabled t)
   (\"dark_mode\" :enabled t))

After changing this in a running session, call
`cmacs-gsurf-reload-config'."
  :type '(alist :key-type string :value-type plist)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-load-user-config nil
  "When non-nil, also load gsurf's own user config from ~/.config/gsurf/.
By default cmacs-gsurf ignores ~/.config/gsurf/config.yaml and
config.c and is configured entirely from Emacs (see
`cmacs-gsurf-modules').  Set this to t to additionally read the
standard gsurf user config files if they exist (Emacs config is
applied first, the gsurf files override it)."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-config-file nil
  "Path to an extra gsurf YAML config file to load, or nil for none.
Loaded after `cmacs-gsurf-modules' (so it overrides it).  This is the
explicit opt-in for a YAML file of your choosing; nil means no YAML
file is read."
  :type '(choice (const :tag "None" nil) file)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-config-c-file nil
  "Path to a gsurf C config (compiled via crispy) to load, or nil.
For example \"~/.config/cmacs/init.c\".  Its gsurf_config_init() runs
against the gsurf config and can configure anything programmatically.
Loaded last, so it overrides the YAML layers.  Nil means no C config."
  :type '(choice (const :tag "None" nil) file)
  :group 'cmacs-gsurf)

;;;; Module knobs (gsurf 0.5) -----------------------------------------
;; Convenience defcustoms for the toolkit-neutral modules gsurf 0.5 grew.
;; Each is merged into `cmacs-gsurf-modules' by
;; `cmacs-gsurf--effective-modules' before the YAML is synthesised, so
;; they ride the same path (and an explicit entry in
;; `cmacs-gsurf-modules' still works).  nil always means "leave it to
;; `cmacs-gsurf-modules' / the module's own default"; the knobs override
;; the same keys there.

(defconst cmacs-gsurf--module-switch-type
  '(choice (const :tag "Leave to `cmacs-gsurf-modules'" nil)
           (const :tag "Enable" t)
           (const :tag "Disable" off))
  "Customize type shared by the module on/off knobs.")

(defcustom cmacs-gsurf-languages nil
  "Languages pages see, most preferred first, as BCP 47 tags.
For example (\"en-US\" \"de\").  Sets gsurf's `browser.languages':
navigator.language(s) and the Accept-Language header.  Nil leaves the
locale's languages (LANGUAGE / LC_ALL / LC_MESSAGES / LANG)."
  :type '(repeat string)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-containers nil
  "Enable the gsurf `containers' module (isolated browsing identities).
A container is a separate cookie jar, storage and cache, like Firefox
containers.  The module decides which container a new view opens in
\(host rules, the opener's container, the new-tab policy).  Views can
also be put in a container explicitly with
`cmacs-gsurf-open-in-container'."
  :type cmacs-gsurf--module-switch-type
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-containers-new-tab nil
  "Container a fresh gsurf buffer opens in when `containers' is on.
\"temporary\" (the module's default: a throw-away container per
buffer), \"default\" (the engine's own session), or a container id.
Nil leaves the module's default."
  :type '(choice (const :tag "Module default" nil)
                 (const "temporary") (const "default") string)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-container-definitions nil
  "Persistent containers for the `containers' module.
A list of plists, each with :name and optionally :id, :color, :hosts (a
list of host regexps that open in it), :proxy, :proxy_ignore and
:user_agent -- the keys of the module's `containers:' list.  Example:
  ((:name \"Media\" :color \"#f9e2af\"
    :hosts (\"(^|\\\\.)youtube\\\\.com$\")))"
  :type '(repeat plist)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-hardening nil
  "Enable the gsurf `hardening' module (LibreWolf-style privacy).
HTTPS-only upgrades, tracking-parameter stripping, cross-origin referer
trimming, Global Privacy Control, no prefetch, third-party cookie
blocking and WebKit tracking prevention.  Fine-tune it through
`cmacs-gsurf-hardening-options'."
  :type cmacs-gsurf--module-switch-type
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-hardening-options nil
  "Extra options for the `hardening' module, as a plist.
Keys are the module's: :https_only, :https_only_local, :strip_params,
:referer, :gpc, :dnt, :no_prefetch, :third_party_cookies, :itp,
:webrtc, :exempt.  Example: (:https_only_local t :webrtc t)."
  :type 'plist
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-form-autofill nil
  "Enable the gsurf `form_autofill' module.
Fills address/contact forms from profiles in
~/.config/gsurf/autofill.yaml (mode 0600) or
`cmacs-gsurf-form-autofill-options'.  Run it with
\\[cmacs-gsurf-form-autofill] in a gsurf buffer.  Card data is only read
from the private file and only filled on https pages."
  :type cmacs-gsurf--module-switch-type
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-form-autofill-options nil
  "Extra options for the `form_autofill' module, as a plist.
Keys: :file, :suggest_on_focus, :exclude, :profiles (a list of plists
with :label, :given_name, :family_name, :email, :tel, :street, :city,
:region, :postal_code, :country)."
  :type 'plist
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-dark-mode nil
  "Enable the gsurf `dark_mode' module.
Toggle it per page with \\[cmacs-gsurf-dark-mode-toggle] and per site
\(remembered) with \\[cmacs-gsurf-dark-mode-toggle-site]."
  :type cmacs-gsurf--module-switch-type
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-dark-mode-style nil
  "How the `dark_mode' module darkens pages.
`native' asks for the site's own dark theme (prefers-color-scheme),
`filter' inverts with a CSS filter, `dynamic' re-colours like Dark
Reader, `off' disables it.  Nil leaves the module default (filter)."
  :type '(choice (const :tag "Module default" nil)
                 (const off) (const native) (const filter) (const dynamic))
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-dark-mode-sites nil
  "Per-site `dark_mode' rules: a list of plists, first match wins.
Each has :match (a host regexp) and any of :mode, :brightness,
:contrast, :sepia, :grayscale.  Sites toggled with
`cmacs-gsurf-dark-mode-toggle-site' are saved by the module itself in
$XDG_DATA_HOME/gsurf/dark_mode/sites.yaml."
  :type '(repeat plist)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-adblock nil
  "Enable the gsurf `adblock' module (uBlock Origin / ABP lists).
Lists are parsed natively: network rules, element hiding, procedural
cosmetics, scriptlets, $redirect and $removeparam.  Set the lists in
`cmacs-gsurf-adblock-filter-lists'."
  :type cmacs-gsurf--module-switch-type
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-adblock-filter-lists nil
  "Filter lists for the `adblock' module.
Each element is a file name, or a plist (:path FILE :trusted t) for a
list allowed to use trusted-* scriptlets (uBlock's own lists).  Fetch
EasyList and uBlock's lists with `make adblock-lists' in deps/gsurf
\(they land in ~/.config/gsurf/adblock/).  Nil leaves the module's
default list set."
  :type '(repeat (choice file plist))
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-adblock-host-files nil
  "Hosts-format block lists for the `adblock' module.
One host per line (or \"0.0.0.0 host\"): domain-level blocking that
also stops top-level navigations.  Nil leaves the module default."
  :type '(repeat file)
  :group 'cmacs-gsurf)

(declare-function cmacs-gsurf-supported-p "cmacs-gsurf-defuns.c" ())
(declare-function cmacs-gsurf-attach "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-detach "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-attached-p "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-place "cmacs-gsurf-defuns.c"
                  (buffer frame x y width height))
(declare-function cmacs-gsurf-hide "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-load-uri "cmacs-gsurf-defuns.c" (buffer uri))
(declare-function cmacs-gsurf-reload "cmacs-gsurf-defuns.c" (buffer &optional nocache))
(declare-function cmacs-gsurf-stop "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-back "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-forward "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-get-uri "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-get-title "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-scroll "cmacs-gsurf-defuns.c"
                  (buffer dx dy &optional unit))
(declare-function cmacs-gsurf--frame-going "cmacs-gsurf-defuns.c" (frame))
(declare-function cmacs-gsurf-secret-hold-p "cmacs-gsurf-control.c" (buffer))
(declare-function cmacs-gsurf--asked-from-aside-p "cmacs-gsurf-control.c" ())
(declare-function cmacs-gsurf--rewrite-typed-uri "cmacs-gsurf-control.c"
                  (input))
(declare-function cmacs-gsurf-get-progress "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-set-zoom "cmacs-gsurf-defuns.c" (buffer level))
(declare-function cmacs-gsurf-get-zoom "cmacs-gsurf-defuns.c" (buffer))
(declare-function cmacs-gsurf-run-javascript "cmacs-gsurf-defuns.c" (buffer script))
(declare-function cmacs-gsurf-run-javascript-async "cmacs-gsurf-defuns.c" (buffer script callback))
(declare-function cmacs-gsurf-add-user-script "cmacs-gsurf-defuns.c" (buffer script &optional at-end))
(declare-function cmacs-gsurf-find "cmacs-gsurf-defuns.c" (buffer text &optional backward))
(declare-function cmacs-gsurf-find-next "cmacs-gsurf-defuns.c" (buffer &optional backward))
(declare-function cmacs-gsurf-modules-list "cmacs-gsurf-defuns.c" ())
(declare-function cmacs-gsurf-download-cancel "cmacs-gsurf-defuns.c" (id))
(declare-function cmacs-gsurf-module-set-enabled "cmacs-gsurf-defuns.c" (name enabled))
(declare-function cmacs-gsurf-focus-page "cmacs-gsurf-defuns.c" (&optional buffer))
(declare-function cmacs-gsurf-release-focus "cmacs-gsurf-defuns.c" ())
(declare-function cmacs-gsurf-page-focused-p "cmacs-gsurf-defuns.c" (&optional buffer))
(declare-function cmacs-gsurf-follow "cmacs-gsurf-defuns.c" (&optional buffer))
(declare-function cmacs-gsurf-load-config-data "cmacs-gsurf-defuns.c" (data))
(declare-function cmacs-gsurf-load-config-file "cmacs-gsurf-defuns.c" (file))
(declare-function cmacs-gsurf-load-config-c-file "cmacs-gsurf-defuns.c" (file))
(declare-function cmacs-gsurf-reconfigure-modules "cmacs-gsurf-defuns.c" ())
(declare-function cmacs-gsurf-attach-in-container "cmacs-gsurf-control.c"
                  (buffer container &optional opener uri))
(declare-function cmacs-gsurf-buffer-for-view-id "cmacs-gsurf-control.c" (id))
(declare-function cmacs-gsurf--mode-line-input-mode "cmacs-gsurf-control" ())

;;;; Browser options and per-site settings (gsurf 0.9 - 0.11) --------

(defcustom cmacs-gsurf-sandbox t
  "Whether page processes run in WebKit's sandbox (bubblewrap).
A page that breaks out of the browser engine then still cannot read your
files.  Read when a browser session is made, so a change needs a restart
of Emacs.

Where bubblewrap cannot start the sandbox, pages run without it and a
message on stderr says so: WebKit would end Emacs otherwise.  That is so
on an ostree system such as Silverblue, whose root is read-only, and in
many containers.  `cmacs-gsurf-sandboxed-p' tells."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-spell-check t
  "Whether what is typed into a page's fields is checked for spelling."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-spell-languages nil
  "Dictionaries for `cmacs-gsurf-spell-check', such as (\"en_US\" \"de_DE\").
Nil takes them from `cmacs-gsurf-languages', else from the locale."
  :type '(repeat string)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-sites nil
  "Settings of single sites: a list of (PATTERN . PLIST).
PATTERN is a host, or \"*.example.org\" for that domain and everything
under it.  The keys are gsurf's: :javascript, :images, :webgl,
:user_agent, :dark_mode, :autoplay, :muted, :reader, ...; `off' and nil
both mean false.  Example:
  ((\"*.example.org\" :javascript nil)
   (\"news.example.com\" :autoplay \"deny\" :dark_mode t))
`cmacs-gsurf-site-settings-edit' lists them all for the page at hand,
and what is chosen there wins over this.  For zoom use
`cmacs-gsurf-remember-zoom'."
  :type '(alist :key-type string :value-type plist)
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-site-settings-file
  (expand-file-name "cmacs/gsurf/site-settings.yaml"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where the choices of `cmacs-gsurf-site-settings-edit' are kept.
Nil keeps them only until Emacs ends."
  :type '(choice file (const :tag "Do not keep" nil))
  :group 'cmacs-gsurf)

(declare-function cmacs-gsurf--site-settings-open "cmacs-gsurf-control.c"
                  (file))

(defun cmacs-gsurf--browser-yaml ()
  "Render the browser options that differ from gsurf's own, as YAML."
  (let ((lines
         (delq nil
               (list
                (and cmacs-gsurf-languages
                     (format "  languages: %s\n"
                             (cmacs-gsurf--yaml-scalar
                              (vconcat cmacs-gsurf-languages))))
                (and (not cmacs-gsurf-sandbox) "  sandbox: false\n")
                (and (not cmacs-gsurf-spell-check) "  spell_check: false\n")
                (and cmacs-gsurf-spell-languages
                     (format "  spell_languages: %s\n"
                             (cmacs-gsurf--yaml-scalar
                              (vconcat cmacs-gsurf-spell-languages))))))))
    (if lines (concat "browser:\n" (apply #'concat lines)) "")))

(defun cmacs-gsurf--sites-yaml ()
  "Render `cmacs-gsurf-sites' as a `sites:' YAML section."
  (if (null cmacs-gsurf-sites)
      ""
    (concat
     "sites:\n"
     (mapconcat
      (lambda (site)
        (concat (format "  %S:\n" (car site))
                (cl-loop for (key value) on (cdr site) by #'cddr
                         concat (format "    %s: %s\n"
                                        (cmacs-gsurf--yaml-key key)
                                        (cmacs-gsurf--yaml-scalar
                                         (if (eq value 'off) nil value))))))
      cmacs-gsurf-sites ""))))

(defun cmacs-gsurf--open-site-settings ()
  "Make gsurf's store of per-site settings.
Without one, `cmacs-gsurf-sites' and the modules that ask it see nothing."
  (when (fboundp 'cmacs-gsurf--site-settings-open)
    (let ((file (and cmacs-gsurf-site-settings-file
                     (expand-file-name cmacs-gsurf-site-settings-file))))
      (when file
        (with-file-modes #o700
          (make-directory (file-name-directory file) t)))
      (cmacs-gsurf--site-settings-open file))))

;;;; Config synthesis + application -----------------------------------

(defvar cmacs-gsurf--config-applied nil
  "Non-nil once `cmacs-gsurf--apply-config' has run (config is process-global).")

(defun cmacs-gsurf--plist-p (v)
  "Non-nil when V is a non-empty plist whose keys are keywords."
  (and (consp v) (keywordp (car v)) (zerop (% (length v) 2))))

(defun cmacs-gsurf--yaml-key (k)
  "Render plist key K (a keyword or symbol) as a YAML mapping key."
  (if (keywordp k) (substring (symbol-name k) 1) (format "%s" k)))

(defun cmacs-gsurf--yaml-scalar (v)
  "Render Lisp value V as a YAML value (flow style, one line).
Scalars become YAML scalars; a plist becomes a flow mapping
{key: value, ...}; any other list or a vector becomes a flow sequence
[a, b, ...] (use a vector for an empty sequence, since nil is false)."
  (cond ((eq v t)        "true")
        ((eq v nil)      "false")
        ((integerp v)    (number-to-string v))
        ((numberp v)     (number-to-string v))
        ((stringp v)     (format "%S" v))   ; double-quoted, escaped
        ((symbolp v)     (format "%S" (symbol-name v)))
        ((cmacs-gsurf--plist-p v)
         (let (parts)
           (while v
             (push (format "%s: %s" (cmacs-gsurf--yaml-key (car v))
                           (cmacs-gsurf--yaml-scalar (cadr v)))
                   parts)
             (setq v (cddr v)))
           (concat "{" (string-join (nreverse parts) ", ") "}")))
        ((or (consp v) (vectorp v))
         (concat "[" (mapconcat #'cmacs-gsurf--yaml-scalar v ", ") "]"))
        (t               (format "%S" v))))

(defun cmacs-gsurf--knob-entries ()
  "Return (MODULE . PLIST) overrides derived from the module knobs.
Only knobs that are non-nil contribute, so with every knob at its
default this is nil and `cmacs-gsurf-modules' is used verbatim."
  (let (out)
    (cl-flet ((switch (knob) (cond ((eq knob 'off) (list :enabled nil))
                                   (knob (list :enabled t)))))
      (let ((pl (append (switch cmacs-gsurf-containers)
                        (and cmacs-gsurf-containers-new-tab
                             (list :new_tab cmacs-gsurf-containers-new-tab))
                        (and cmacs-gsurf-container-definitions
                             (list :containers
                                   cmacs-gsurf-container-definitions)))))
        (when pl (push (cons "containers" pl) out)))
      (let ((pl (append (switch cmacs-gsurf-hardening)
                        cmacs-gsurf-hardening-options)))
        (when pl (push (cons "hardening" pl) out)))
      (let ((pl (append (switch cmacs-gsurf-form-autofill)
                        cmacs-gsurf-form-autofill-options)))
        (when pl (push (cons "form_autofill" pl) out)))
      (let ((pl (append (switch cmacs-gsurf-dark-mode)
                        (and cmacs-gsurf-dark-mode-style
                             (list :mode cmacs-gsurf-dark-mode-style))
                        (and cmacs-gsurf-dark-mode-sites
                             (list :sites cmacs-gsurf-dark-mode-sites)))))
        (when pl (push (cons "dark_mode" pl) out)))
      (let ((pl (append (switch cmacs-gsurf-adblock)
                        (and cmacs-gsurf-adblock-filter-lists
                             (list :filter_lists
                                   cmacs-gsurf-adblock-filter-lists))
                        (and cmacs-gsurf-adblock-host-files
                             (list :host_files
                                   cmacs-gsurf-adblock-host-files)))))
        (when pl (push (cons "adblock" pl) out))))
    (nreverse out)))

(defun cmacs-gsurf--effective-modules ()
  "Return `cmacs-gsurf-modules' with the module knobs merged in.
A knob's keys override the same keys of an existing entry for that
module; a module with no entry gets one appended."
  (let ((mods (mapcar (lambda (e) (cons (car e) (copy-sequence (cdr e))))
                      cmacs-gsurf-modules)))
    (dolist (over (cmacs-gsurf--knob-entries))
      (let ((cell (assoc (car over) mods)))
        (if (null cell)
            (setq mods (append mods (list (cons (car over)
                                                (copy-sequence (cdr over))))))
          (let ((pl (cdr over)))
            (while pl
              (setcdr cell (plist-put (cdr cell) (car pl) (cadr pl)))
              (setq pl (cddr pl)))))))
    mods))

(defun cmacs-gsurf--config-to-yaml ()
  "Build a gsurf YAML document from the Emacs-side configuration.
The `modules:' section comes from `cmacs-gsurf-modules' merged with
the module knobs (`cmacs-gsurf--effective-modules'), `browser:' from the
browser options and `sites:' from `cmacs-gsurf-sites'.  Returns the
empty string when there is nothing to configure."
  (concat (cmacs-gsurf--browser-yaml)
          (cmacs-gsurf--sites-yaml)
          (cmacs-gsurf--modules-yaml (cmacs-gsurf--effective-modules))))

(defun cmacs-gsurf--modules-yaml (mods)
  "Render MODS, an alist of (MODULE . PLIST), as a `modules:' YAML section.
Returns the empty string for nil."
  (if (null mods)
      ""
    (let ((out "modules:\n"))
      (dolist (entry mods)
        (let ((name (car entry))
              (pl (cdr entry)))
          (setq out (concat out (format "  %s:\n" name)))
          (while pl
            (let* ((k (car pl))
                   (v (cadr pl))
                   (key (if (keywordp k)
                            (substring (symbol-name k) 1)
                          (format "%s" k))))
              (setq out (concat out (format "    %s: %s\n"
                                            key (cmacs-gsurf--yaml-scalar v)))))
            (setq pl (cddr pl)))))
      out)))

(defun cmacs-gsurf--user-config-path (name)
  "Return ~/.config/gsurf/NAME (honouring XDG_CONFIG_HOME)."
  (expand-file-name (concat "gsurf/" name)
                    (or (getenv "XDG_CONFIG_HOME")
                        (expand-file-name "~/.config"))))

(defun cmacs-gsurf--apply-config (&optional force)
  "Apply the Emacs-side gsurf configuration once (idempotent).
With FORCE non-nil, apply again (e.g. after editing the defcustoms).
Configuration is Lisp-driven: `cmacs-gsurf-modules' is synthesised into a
gsurf `modules:' YAML document and loaded via `gsurf_config_load_from_
data'; gsurf's own ~/.config/gsurf/config.yaml is NOT read unless you opt
in.  Layers, last wins: `cmacs-gsurf-modules' -> optional user
config.yaml -> `cmacs-gsurf-config-file' -> C config."
  (when (or force (not cmacs-gsurf--config-applied))
    (setq cmacs-gsurf--config-applied t)
    ;; 1. Emacs-defined module config (synthesised YAML; the default path).
    (let ((yaml (cmacs-gsurf--config-to-yaml)))
      (when (> (length yaml) 0)
        (ignore-errors (cmacs-gsurf-load-config-data yaml))))
    ;; 2. gsurf's own ~/.config/gsurf/config.yaml -- opt-in only.
    (when cmacs-gsurf-load-user-config
      (let ((y (cmacs-gsurf--user-config-path "config.yaml")))
        (when (file-readable-p y)
          (ignore-errors (cmacs-gsurf-load-config-file y)))))
    ;; 3. An explicit YAML file of the user's choosing.
    (when cmacs-gsurf-config-file
      (let ((f (expand-file-name cmacs-gsurf-config-file)))
        (when (file-readable-p f)
          (ignore-errors (cmacs-gsurf-load-config-file f)))))
    ;; 4. A C config (compiled via crispy): explicit file, else the
    ;;    gsurf user config.c when user-config loading is enabled.
    (let ((c (cond (cmacs-gsurf-config-c-file
                    (expand-file-name cmacs-gsurf-config-c-file))
                   (cmacs-gsurf-load-user-config
                    (cmacs-gsurf--user-config-path "config.c")))))
      (when (and c (file-readable-p c))
        (ignore-errors (cmacs-gsurf-load-config-c-file c))))
    ;; 5. The per-site settings, over the `sites:' just read.
    (with-demoted-errors "gsurf site settings: %S"
      (cmacs-gsurf--open-site-settings))))

(defun cmacs-gsurf-reload-config ()
  "Re-apply the Emacs-side gsurf configuration to a running session.
Reloads `cmacs-gsurf-modules' (and any config files).  The programmatic
setters apply live to already-loaded modules, and loaded modules are
reconfigured to pick up option changes."
  (interactive)
  (cmacs-gsurf--apply-config t)
  (when (fboundp 'cmacs-gsurf-reconfigure-modules)
    (ignore-errors (cmacs-gsurf-reconfigure-modules)))
  (message "cmacs-gsurf: configuration reloaded"))

;;;; Internal book-keeping ---------------------------------------------

;; How a new buffer's view is created.  `cmacs-gsurf-mode' kills local
;; variables, so the opener / container for the view it attaches are
;; passed in through these dynamically bound globals (see
;; `cmacs-gsurf--open'), and the opener is then recorded buffer-locally.

(defvar cmacs-gsurf--next-container nil
  "Container id for the view the next `cmacs-gsurf-mode' attaches, or nil.
Bound dynamically by `cmacs-gsurf--open'; never set it globally.")

(defvar cmacs-gsurf--next-opener nil
  "Opener gsurf buffer for the view the next `cmacs-gsurf-mode' attaches.
Bound dynamically by `cmacs-gsurf--open'; never set it globally.")

(defvar cmacs-gsurf--next-uri nil
  "First URI of the view the next `cmacs-gsurf-mode' attaches (a hint).
Lets the containers module's host rules place the view.  Bound
dynamically by `cmacs-gsurf--open'.")

(defvar-local cmacs-gsurf--opener nil
  "The gsurf buffer this one was opened from, or nil.
The view's opener id (`cmacs-gsurf-opener-id') is the durable record;
this is a convenience for Lisp.")

(defvar cmacs-gsurf--buffers nil
  "List of live `cmacs-gsurf-mode' buffers (for widget repositioning).")

(defun cmacs-gsurf--register (buffer)
  (cl-pushnew buffer cmacs-gsurf--buffers)
  (cmacs-gsurf--install-hooks))

(defun cmacs-gsurf--unregister (buffer)
  (setq cmacs-gsurf--buffers (delq buffer cmacs-gsurf--buffers)))

(defun cmacs-gsurf--live-buffers ()
  "Prune dead buffers and return the live gsurf buffers."
  (setq cmacs-gsurf--buffers
        (seq-filter #'buffer-live-p cmacs-gsurf--buffers)))

;;;; Widget positioning -----------------------------------------------

;; The live web widget is a real GTK child of the frame; Emacs does not
;; know its geometry.  Whenever the window layout changes we walk the
;; windows, place the widget over the body of any window showing a
;; gsurf buffer, and hide the widgets of gsurf buffers not on screen.

(defun cmacs-gsurf--placeable-frames ()
  "The frames a page can be seen in, the selected one first.
A hook here runs for one frame, but the views of every frame are looked
after: one shown in another frame is not to be hidden."
  (cons (selected-frame)
        (seq-filter (lambda (f)
                      (and (not (eq f (selected-frame)))
                           (frame-visible-p f)
                           (display-graphic-p f)))
                    (frame-list))))

(defun cmacs-gsurf--reposition (&rest _)
  (when cmacs-gsurf--buffers
    (let ((shown (make-hash-table :test 'eq)))
      ;; BUFFER -> the window its page goes in.  A page is in one place at
      ;; a time, so a window of the selected frame has it before another's.
      (dolist (frame (cmacs-gsurf--placeable-frames))
        (dolist (win (window-list frame 'no-minibuffer))
          (let* ((buf (window-buffer win))
                 (had (gethash buf shown)))
            (when (and (buffer-live-p buf)
                       (or (null had) (eq (window-frame had) frame))
                       (cmacs-gsurf-attached-p buf)
                       ;; Offscreen (gsurf-lite) views are headless --
                       ;; never place their live widget over the text.
                       (not (cmacs-gsurf-offscreen-p buf)))
              (puthash buf win shown)))))
      (maphash
       (lambda (buf win)
         (pcase-let ((`(,l ,top ,r ,bot) (window-edges win t nil t)))
           (cmacs-gsurf-place buf (window-frame win) l top
                              (max 1 (- r l)) (max 1 (- bot top)))))
       shown)
      (dolist (buf (cmacs-gsurf--live-buffers))
        (when (and (cmacs-gsurf-attached-p buf)
                   (not (cmacs-gsurf-offscreen-p buf))
                   (not (gethash buf shown)))
          (cmacs-gsurf-hide buf)))
      (cmacs-gsurf--update-focus))))

;;;; Focus handoff ----------------------------------------------------

;; The live web widget is a real GTK child; if it could take GTK
;; keyboard focus, a page that autofocuses an element (DuckDuckGo's
;; search box, etc.) would steal keys and Emacs/evil would stop seeing
;; them.  The C side therefore creates the widget NON-focusable
;; (gtk_widget_set_can_focus FALSE), so by default keyboard focus stays
;; with Emacs and every keybind (SPC leader, C-w, M-x) works.  The page
;; gets the keyboard only on an explicit `cmacs-gsurf-focus-page' (i/RET)
;; or `cmacs-gsurf-follow' (f); clicks navigate but do NOT grab the
;; keyboard (press i/RET to type into a field).  Escape inside the page
;; (handled in C) returns focus to Emacs and calls `cmacs-gsurf--on-escape'.
;; Whenever the selected window is not a gsurf page we also release, so
;; switching windows always restores normal Emacs/evil keybindings.

(defun cmacs-gsurf--update-focus (&rest _)
  "Ensure Emacs holds keyboard focus unless a gsurf page is selected.
Offscreen (gsurf-lite) buffers never hold page focus, so they count as
non-gsurf for this purpose."
  (when cmacs-gsurf--buffers
    (let ((buf (window-buffer (selected-window))))
      (unless (and (buffer-live-p buf)
                   (cmacs-gsurf-attached-p buf)
                   (not (cmacs-gsurf-offscreen-p buf)))
        (cmacs-gsurf-release-focus)))))

(defun cmacs-gsurf--on-escape ()
  "Called from C when Escape is pressed in a gsurf page.
Focus has already returned to Emacs; drop evil to normal state."
  (when (and (bound-and-true-p evil-mode)
             (fboundp 'evil-force-normal-state))
    (ignore-errors (evil-force-normal-state)))
  (force-mode-line-update))

(defun cmacs-gsurf--on-delete-frame (frame)
  "Take the pages out of FRAME before it goes, so they outlive it."
  (when (fboundp 'cmacs-gsurf--frame-going)
    (ignore-errors (cmacs-gsurf--frame-going frame))))

;; Not with the hooks below: gsurf-lite parks its pages in a frame too, and
;; does not install those.
(add-hook 'delete-frame-functions #'cmacs-gsurf--on-delete-frame)

(defvar cmacs-gsurf--hooks-installed nil)

(defun cmacs-gsurf--install-hooks ()
  (unless cmacs-gsurf--hooks-installed
    (setq cmacs-gsurf--hooks-installed t)
    (add-hook 'window-configuration-change-hook #'cmacs-gsurf--reposition)
    (add-hook 'window-size-change-functions #'cmacs-gsurf--reposition)
    (add-hook 'window-buffer-change-functions #'cmacs-gsurf--reposition)
    ;; A page that was in the deleted frame may be shown in another.
    (add-hook 'after-delete-frame-functions #'cmacs-gsurf--reposition)
    ;; Selecting another window (e.g. clicking it) must release page focus.
    (add-hook 'window-selection-change-functions #'cmacs-gsurf--update-focus)))

;;;; URL helpers ------------------------------------------------------

(defun cmacs-gsurf--looks-like-url-p (s)
  (or (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*://" s)
      (string-match-p "\\`\\(about\\|file\\|data\\|view-source\\):" s)
      (and (not (string-match-p "[[:space:]]" s))
           (string-match-p "\\." s))))

(defun cmacs-gsurf--normalize-url (input)
  "Turn user INPUT into a URL: pass URLs through, search otherwise."
  (let ((s (string-trim input)))
    (cond
     ((string-empty-p s) cmacs-gsurf-home-url)
     ((cmacs-gsurf--looks-like-url-p s)
      (if (string-match-p "\\`[a-zA-Z][a-zA-Z0-9+.-]*:" s)
          s
        (concat "https://" s)))
     (t (format-spec cmacs-gsurf-search-url
                     `((?s . ,(url-hexify-string s))))))))

;; What the user types at an address prompt goes past the gsurf modules
;; first, as in gsurf's own address bar: `search_engines' keywords,
;; `elisp:FORM', `emacs:FILE', `org-capture:TEXT'.  That happens in the
;; `interactive' form of a command and nowhere else.  Some of these run
;; Lisp or open files, so an address that comes any other way -- a link,
;; `browse-url', a tool, D-Bus -- is only ever an address.

(defun cmacs-gsurf--typed-url (input)
  "The address to open for INPUT, typed at a prompt by the user.
Quits when a module did what INPUT asked for and there is no page to
open."
  (let ((out (and (fboundp 'cmacs-gsurf--rewrite-typed-uri)
                  (not (cmacs-gsurf--asked-from-aside-p))
                  (progn (cmacs-gsurf--apply-config)
                         (cmacs-gsurf--rewrite-typed-uri input)))))
    (cond ((null out) input)
          ;; gsurf shows a blank page after `elisp:' and the like; here
          ;; the page stays, and what was asked for happens from an idle.
          ((and (equal out "about:blank")
                (not (equal (string-trim input) "about:blank")))
           (user-error "Handled by a gsurf module"))
          (t out))))

(defun cmacs-gsurf--read-url (prompt &optional default)
  "Read an address or a search with PROMPT; DEFAULT is for empty input."
  (cmacs-gsurf--typed-url (read-string prompt nil nil default)))

;;;; Scrolling --------------------------------------------------------

;; These run while Emacs holds focus (no need to focus the page first):
;; the buffer text is a hidden 1-line placeholder, so rebinding h/j/k/l
;; from evil motions to page scrolling is pure win and matches what you
;; expect in a browser.  When the page itself has focus, the gsurf
;; `modal' module does the scrolling instead (same keys).

;; `cmacs-gsurf-scroll' and not a script of ours: that one is refused
;; while a page holds a secret, and the user must still get to the button.

(defun cmacs-gsurf--scroll (dx dy &optional unit)
  "Scroll the current gsurf buffer's page (no-op if not attached).
DX, DY and UNIT are as for `cmacs-gsurf-scroll'."
  (when (cmacs-gsurf-attached-p (current-buffer))
    (cmacs-gsurf-scroll (current-buffer) dx dy unit)))

(defun cmacs-gsurf-scroll-down ()
  "Scroll the page down by `cmacs-gsurf-scroll-step' pixels."
  (interactive)
  (cmacs-gsurf--scroll 0 cmacs-gsurf-scroll-step))

(defun cmacs-gsurf-scroll-up ()
  "Scroll the page up by `cmacs-gsurf-scroll-step' pixels."
  (interactive)
  (cmacs-gsurf--scroll 0 (- cmacs-gsurf-scroll-step)))

(defun cmacs-gsurf-scroll-left ()
  "Scroll the page left by `cmacs-gsurf-scroll-step' pixels."
  (interactive)
  (cmacs-gsurf--scroll (- cmacs-gsurf-scroll-step) 0))

(defun cmacs-gsurf-scroll-right ()
  "Scroll the page right by `cmacs-gsurf-scroll-step' pixels."
  (interactive)
  (cmacs-gsurf--scroll cmacs-gsurf-scroll-step 0))

(defun cmacs-gsurf-scroll-half-down ()
  "Scroll the page down half a screen."
  (interactive)
  (cmacs-gsurf--scroll 0 0.5 'screen))

(defun cmacs-gsurf-scroll-half-up ()
  "Scroll the page up half a screen."
  (interactive)
  (cmacs-gsurf--scroll 0 -0.5 'screen))

(defun cmacs-gsurf-scroll-screen-down ()
  "Scroll the page down nearly a full screen."
  (interactive)
  (cmacs-gsurf--scroll 0 0.9 'screen))

(defun cmacs-gsurf-scroll-screen-up ()
  "Scroll the page up nearly a full screen."
  (interactive)
  (cmacs-gsurf--scroll 0 -0.9 'screen))

(defun cmacs-gsurf-scroll-top ()
  "Scroll to the top of the page."
  (interactive)
  (cmacs-gsurf--scroll 0 -1 'edge))

(defun cmacs-gsurf-scroll-bottom ()
  "Scroll to the bottom of the page."
  (interactive)
  (cmacs-gsurf--scroll 0 1 'edge))

(defcustom cmacs-gsurf-scroll-line-step 40
  "Pixels scrolled by the line-scroll keys (`C-e' / `C-y') in a gsurf buffer.
This mirrors vim/evil `C-e'/`C-y' (scroll the view one line) -- the page
moves a small fixed amount while Emacs keeps focus."
  :type 'integer
  :group 'cmacs-gsurf)

(defun cmacs-gsurf-scroll-line-down ()
  "Scroll the page down one line (vim/evil `C-e')."
  (interactive)
  (cmacs-gsurf--scroll 0 cmacs-gsurf-scroll-line-step))

(defun cmacs-gsurf-scroll-line-up ()
  "Scroll the page up one line (vim/evil `C-y')."
  (interactive)
  (cmacs-gsurf--scroll 0 (- cmacs-gsurf-scroll-line-step)))

(defun cmacs-gsurf-reload-nocache ()
  "Reload the current gsurf buffer, bypassing the cache."
  (interactive)
  (cmacs-gsurf-reload (current-buffer) t))

;;;; Mode -------------------------------------------------------------

(defvar cmacs-gsurf-mode-map
  (let ((m (make-sparse-keymap)))
    ;; Focus / page interaction
    (define-key m (kbd "RET")     #'cmacs-gsurf-focus-page)
    (define-key m (kbd "i")       #'cmacs-gsurf-focus-page)
    (define-key m (kbd "f")       #'cmacs-gsurf-follow)
    (define-key m (kbd "C-c C-f") #'cmacs-gsurf-focus-page)
    (define-key m (kbd "C-c C-g") #'cmacs-gsurf-release-focus)
    ;; Scrolling (no page focus needed)
    (define-key m (kbd "j")       #'cmacs-gsurf-scroll-down)
    (define-key m (kbd "k")       #'cmacs-gsurf-scroll-up)
    (define-key m (kbd "h")       #'cmacs-gsurf-scroll-left)
    (define-key m (kbd "l")       #'cmacs-gsurf-scroll-right)
    (define-key m (kbd "C-d")     #'cmacs-gsurf-scroll-half-down)
    (define-key m (kbd "C-u")     #'cmacs-gsurf-scroll-half-up)
    ;; Full-page scroll on C-f/C-b (vim convention).  Deliberately NOT
    ;; SPC -- SPC is the evil/Doom leader and must pass through.
    (define-key m (kbd "C-f")     #'cmacs-gsurf-scroll-screen-down)
    (define-key m (kbd "C-b")     #'cmacs-gsurf-scroll-screen-up)
    ;; vim/evil line scroll
    (define-key m (kbd "C-e")     #'cmacs-gsurf-scroll-line-down)
    (define-key m (kbd "C-y")     #'cmacs-gsurf-scroll-line-up)
    (define-key m (kbd "<")       #'cmacs-gsurf-scroll-top)
    (define-key m (kbd ">")       #'cmacs-gsurf-scroll-bottom)
    (define-key m (kbd "g g")     #'cmacs-gsurf-scroll-top)
    (define-key m (kbd "G")       #'cmacs-gsurf-scroll-bottom)
    ;; History
    (define-key m (kbd "H")       #'cmacs-gsurf-back-buffer)
    (define-key m (kbd "L")       #'cmacs-gsurf-forward-buffer)
    (define-key m (kbd "B")       #'cmacs-gsurf-back-buffer)
    (define-key m (kbd "F")       #'cmacs-gsurf-forward-buffer)
    ;; Open / reload / zoom / find / quit
    (define-key m (kbd "o")       #'cmacs-gsurf-open-url)
    (define-key m (kbd "C-c C-o") #'cmacs-gsurf-open-url)
    (define-key m (kbd "r")       #'cmacs-gsurf-reload-buffer)
    (define-key m (kbd "R")       #'cmacs-gsurf-reload-nocache)
    (define-key m (kbd "C-c C-r") #'cmacs-gsurf-reload-buffer)
    (define-key m (kbd "+")       #'cmacs-gsurf-zoom-in)
    (define-key m (kbd "=")       #'cmacs-gsurf-zoom-in)
    (define-key m (kbd "-")       #'cmacs-gsurf-zoom-out)
    (define-key m (kbd "0")       #'cmacs-gsurf-zoom-reset)
    (define-key m (kbd "/")       #'cmacs-gsurf-find-in-page)
    (define-key m (kbd "s")       #'cmacs-gsurf-find-in-page)
    ;; AI / pipe / external player / downloads / inspector
    (define-key m (kbd "C-c C-s") #'cmacs-gsurf-summarize)
    (define-key m (kbd "C-c C-a") #'cmacs-gsurf-ask)
    (define-key m (kbd "|")       #'cmacs-gsurf-pipe)
    (define-key m (kbd "&")       #'cmacs-gsurf-play-external)
    (define-key m (kbd "C-c C-d") #'cmacs-gsurf-downloads)
    (define-key m (kbd "C-c C-i") #'cmacs-gsurf-inspect)
    (define-key m (kbd "C-c C-l") #'cmacs-gsurf-console)
    (define-key m (kbd "C-c C-b") #'cmacs-gsurf-bookmarks)
    (define-key m (kbd "m")       #'cmacs-gsurf-bookmark-add)
    (define-key m (kbd "q")       #'quit-window)
    ;; gsurf 0.5 control surface (cmacs-gsurf-control.el): help, buffer
    ;; tree, actions, containers, page input, module toggles.  The C-M-
    ;; keys are the ones gsurf binds while a page holds the keyboard.
    (define-key m (kbd "?")       #'cmacs-gsurf-keybinds-help)
    (define-key m (kbd "T")       #'cmacs-gsurf-tree)
    (define-key m (kbd "C-c C-x") #'cmacs-gsurf-run-action)
    (define-key m (kbd "C-c C-n") #'cmacs-gsurf-open-in-container)
    (define-key m (kbd "C-c C-t") #'cmacs-gsurf-open-in-temporary-container)
    (define-key m (kbd "C-c .")   #'cmacs-gsurf-click-selector)
    (define-key m (kbd "C-c C-k") #'cmacs-gsurf-press-key)
    (define-key m (kbd "C-c C-y") #'cmacs-gsurf-type-text)
    (define-key m (kbd "C-M-d")   #'cmacs-gsurf-dark-mode-toggle)
    (define-key m (kbd "C-M-S-d") #'cmacs-gsurf-dark-mode-toggle-site)
    (define-key m (kbd "C-M-f")   #'cmacs-gsurf-form-autofill)
    ;; cmacs-gsurf-page.el
    (define-key m (kbd "C-c C-v") #'cmacs-gsurf-view-source)
    (define-key m (kbd "C-c C-m") #'cmacs-gsurf-toggle-mute)
    (define-key m (kbd "C-c C-e") #'cmacs-gsurf-reader)
    (define-key m (kbd "C-c ,")   #'cmacs-gsurf-site-settings-edit)
    m)
  "Keymap for `cmacs-gsurf-mode'.
A gsurf buffer starts under Emacs/evil control: the web widget is
non-focusable, so all normal Emacs and evil keys (the \\`SPC' leader,
window commands like \\`C-w v', motions, \\[execute-extended-command]) work by default.
\\`h'/\\`j'/\\`k'/\\`l' scroll the page (no need to focus it);
\\[cmacs-gsurf-follow] pops vimium-style link hints; \\[cmacs-gsurf-focus-page] gives the page
keyboard focus so you can type into it; Escape hands control back to
Emacs (evil returns to normal state).")

(defun cmacs-gsurf--on-kill ()
  (when (cmacs-gsurf-attached-p (current-buffer))
    (cmacs-gsurf-detach (current-buffer)))
  (cmacs-gsurf--unregister (current-buffer)))

;;;###autoload
(define-derived-mode cmacs-gsurf-mode special-mode "gsurf"
  "Major mode for cmacs-gsurf embedded web browser buffers.

The window body IS the browser: a live WebKitGTK widget is parented
into the frame and clipped to the window showing this buffer.

The buffer starts under Emacs/evil control (the page is shown but does
not capture keys), so window management and motions work normally.
\\[cmacs-gsurf-focus-page] or a click gives the page keyboard focus;
Escape returns control to Emacs.

\\{cmacs-gsurf-mode-map}"
  (unless (cmacs-gsurf-supported-p)
    (user-error "cmacs-gsurf not built; reconfigure with --with-cmacs-gsurf"))
  (buffer-disable-undo)
  (setq-local truncate-lines t)
  ;; The window body shows the live page, so the Emacs text cursor over it is
  ;; just noise.  `cursor-type' nil alone is not enough: evil's per-state cursor
  ;; overrides it (a hot-pink box flashed over the page), so also nil every evil
  ;; state cursor buffer-locally.  Honour `cmacs-gsurf-lrg-hide-cursor' (the C
  ;; toggle, default t; absent in a non-lrg build, where we still hide it).
  (when (or (not (boundp 'cmacs-gsurf-lrg-hide-cursor))
            (symbol-value 'cmacs-gsurf-lrg-hide-cursor))
    (setq-local cursor-type nil)
    (dolist (sym '(evil-normal-state-cursor evil-insert-state-cursor
                   evil-visual-state-cursor evil-motion-state-cursor
                   evil-emacs-state-cursor evil-operator-state-cursor
                   evil-replace-state-cursor))
      (when (boundp sym) (set (make-local-variable sym) nil)))
    (when (fboundp 'evil-refresh-cursor) (evil-refresh-cursor)))
  (setq-local mode-line-format
              '("%e" mode-line-front-space
                mode-line-buffer-identification
                "  " (:eval (cmacs-gsurf--mode-line-input-mode))
                (:eval (cmacs-gsurf--mode-line-progress))
                (:eval (cmacs-gsurf--mode-line-url)) "  gsurf"))
  (setq-local header-line-format
              '((:eval (cmacs-gsurf--header-line))))
  (add-hook 'kill-buffer-hook #'cmacs-gsurf--on-kill nil t)
  ;; Apply the Emacs-side gsurf configuration (modules etc.) BEFORE the
  ;; first attach, which is what triggers module loading -- module
  ;; `enabled' flags are read from this config at load time.  Idempotent.
  (cmacs-gsurf--apply-config)
  ;; A buffer opened from another one (a link "in new tab", a popup) or
  ;; into a specific container gets its view through gsurf_view_new_full,
  ;; which records the opener and requests the container; WebKit fixes a
  ;; view's session at creation, so this is the only chance.
  (setq-local cmacs-gsurf--opener
              (and (buffer-live-p cmacs-gsurf--next-opener)
                   cmacs-gsurf--next-opener))
  (if (or cmacs-gsurf--next-container cmacs-gsurf--opener)
      (cmacs-gsurf-attach-in-container (current-buffer)
                                       cmacs-gsurf--next-container
                                       cmacs-gsurf--opener
                                       cmacs-gsurf--next-uri)
    (cmacs-gsurf-attach (current-buffer)))
  ;; Push any saved permission policy into the C table (global, idempotent).
  (cmacs-gsurf--apply-permission-policy)
  (when (/= cmacs-gsurf-default-zoom 1.0)
    (cmacs-gsurf-set-zoom (current-buffer) cmacs-gsurf-default-zoom))
  (cmacs-gsurf--register (current-buffer))
  (cmacs-gsurf--reposition)
  ;; Make sure Emacs keeps keyboard focus when the buffer first appears
  ;; (the C side also grabs focus back on the widget's first show).
  (cmacs-gsurf-release-focus))

;; Under a secret hold C refuses the title and the URI, to everybody, and
;; pushes no new ones here: a script of the page may have put the secret in
;; them.  What was pushed before the hold is still ours to show.

(defvar-local cmacs-gsurf--page-uri nil
  "The last URI C pushed for this gsurf buffer, or nil.")

(defun cmacs-gsurf--on-uri (buffer uri)
  "Default handler: remember URI, for BUFFER's lines under a secret hold."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-gsurf--page-uri (and uri (not (string-empty-p uri)) uri))
      (force-mode-line-update))))

(add-hook 'cmacs-gsurf-uri-changed-functions #'cmacs-gsurf--on-uri)

(defun cmacs-gsurf-known-uri (buffer)
  "The URI of gsurf BUFFER's page, or nil.
Under a secret hold it is the one from before the hold: enough to say
whose page it is, and nothing the page could have written since."
  (if (and (fboundp 'cmacs-gsurf-secret-hold-p)
           (ignore-errors (cmacs-gsurf-secret-hold-p buffer)))
      (buffer-local-value 'cmacs-gsurf--page-uri buffer)
    (ignore-errors (cmacs-gsurf-get-uri buffer))))

(defun cmacs-gsurf--mode-line-url ()
  (when (cmacs-gsurf-attached-p (current-buffer))
    (let ((u (cmacs-gsurf-known-uri (current-buffer))))
      (if (and u (> (length u) 60)) (concat (substring u 0 57) "...") (or u "")))))

;;;; Page-event default handlers --------------------------------------
;; Surface the previously-dropped GsurfView signals (hovered URI, load
;; progress, web-process crash, favicon, popups) as Emacs behaviour.  The
;; C bridge fires the abnormal hooks declared above; these are the default
;; listeners.  Per-buffer state drives the header/mode line.

(defvar-local cmacs-gsurf--load-progress nil
  "Most recent load progress (float 0.0-1.0) for this gsurf buffer, or nil.")
(defvar-local cmacs-gsurf--page-title nil
  "Most recent page title for this gsurf buffer, or nil.")
(defvar-local cmacs-gsurf--crashed nil
  "Non-nil when this gsurf view's web process has terminated.")

(defun cmacs-gsurf--mode-line-progress ()
  "Mode-line snippet showing load progress while a page is loading."
  (let ((p cmacs-gsurf--load-progress))
    (if (and p (< p 1.0)) (format "[%d%%]  " (floor (* p 100))) "")))

(defun cmacs-gsurf--header-line ()
  "Header-line string: title (and a crash notice) for this gsurf buffer."
  (cond
   (cmacs-gsurf--crashed
    (propertize " ⚠ web process terminated — press r to reload "
                'face 'error))
   (t (concat " " (or cmacs-gsurf--page-title
                      (and (cmacs-gsurf-attached-p (current-buffer))
                           (ignore-errors (cmacs-gsurf-get-title
                                           (current-buffer))))
                      "")))))

(defun cmacs-gsurf--buffer-window-selected-p (buffer)
  "Return non-nil when BUFFER is shown in the selected window."
  (eq (window-buffer (selected-window)) buffer))

(defun cmacs-gsurf--echo-hovered (buffer uri)
  "Default handler: show the hovered URI in the echo area for BUFFER."
  (when (and cmacs-gsurf-show-hovered-uri
             (buffer-live-p buffer)
             (cmacs-gsurf--buffer-window-selected-p buffer)
             (not (minibuffer-window-active-p (selected-window))))
    (let ((message-log-max nil))
      (if (and uri (not (string-empty-p uri)))
          (message "%s" uri)
        (message nil)))))

(defun cmacs-gsurf--on-progress (buffer fraction)
  "Default handler: record load FRACTION for BUFFER and refresh its line."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-gsurf--load-progress fraction)
      (when (>= fraction 1.0)
        ;; Clear shortly after completion so the indicator disappears.
        (run-at-time 0.4 nil
                     (lambda (b)
                       (when (buffer-live-p b)
                         (with-current-buffer b
                           (setq cmacs-gsurf--load-progress nil)
                           (force-mode-line-update))))
                     buffer))
      (force-mode-line-update))))

(defvar-local cmacs-gsurf--given-names nil
  "The names this gsurf buffer has had, newest first; not the present one.
A tool that was told one of them may go on using it.")

(defconst cmacs-gsurf--given-names-max 32
  "How many earlier names of a gsurf buffer are kept.")

(defun cmacs-gsurf--rename-for-title (buffer title)
  "Name gsurf BUFFER after TITLE, unless it already is.
A page may set the same title again and again."
  (with-current-buffer buffer
    (let ((base (format "*gsurf: %s*"
                        (truncate-string-to-width title 40 nil nil "…")))
          (old (buffer-name)))
      (unless (string-match-p (concat "\\`" (regexp-quote base)
                                      "\\(?:<[0-9]+>\\)?\\'")
                              old)
        (ignore-errors (rename-buffer base t))
        (unless (equal old (buffer-name))
          (setq cmacs-gsurf--given-names
                (take cmacs-gsurf--given-names-max
                      (cons old (delete old cmacs-gsurf--given-names)))))))))

(defun cmacs-gsurf-buffer-named (name &optional buffers)
  "The live gsurf buffer called NAME, or that was called so, or nil.
BUFFERS are the ones to look among, newest first; without it, the gsurf
buffers (gsurf-lite's are its own list, and are renamed likewise).
A page's title renames its buffer, so the name `gsurf_open' answered with
is soon not its name any more.  A present name comes before an earlier
one, and of two buffers that had NAME the newest has it."
  (let ((live (or buffers (cmacs-gsurf--live-buffers)))
        (now (get-buffer name)))
    (cond ((memq now live) now)
          ;; Something else is called that now: it is not meant.
          (now nil)
          (t (seq-find (lambda (b)
                         (member name (buffer-local-value
                                       'cmacs-gsurf--given-names b)))
                       live)))))

(defun cmacs-gsurf--on-title (buffer title)
  "Default handler: track TITLE and (optionally) rename BUFFER."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-gsurf--page-title (and title (not (string-empty-p title))
                                         title))
      (when (and cmacs-gsurf-rename-buffers cmacs-gsurf--page-title)
        (cmacs-gsurf--rename-for-title buffer cmacs-gsurf--page-title))
      (force-mode-line-update))))

(declare-function cmacs-podomation-emit-event "cmacs-podomation.c"
                  (event-name data))

(defun cmacs-gsurf--emit-pod (event data)
  "Emit a podomation EVENT with DATA (alist of string values) if available."
  (when (fboundp 'cmacs-podomation-emit-event)
    (ignore-errors (cmacs-podomation-emit-event event data))))

(defun cmacs-gsurf--on-load (buffer event)
  "Default handler: clear the crashed flag and emit navigation events."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (when (and (memq event '(started committed)) cmacs-gsurf--crashed)
        (setq cmacs-gsurf--crashed nil)
        (force-mode-line-update))
      (when (eq event 'finished)
        (cmacs-gsurf--emit-pod
         "on_gsurf_navigate"
         `(("uri" . ,(or (ignore-errors (cmacs-gsurf-get-uri buffer)) ""))
           ("title" . ,(or cmacs-gsurf--page-title ""))
           ("buffer" . ,(buffer-name buffer))))))))

(defun cmacs-gsurf--on-crash (buffer)
  "Default handler: note BUFFER's web-process crash; reload if configured."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (setq cmacs-gsurf--crashed t)
      (force-mode-line-update)
      (cmacs-gsurf--emit-pod
       "on_gsurf_crash"
       `(("uri" . ,(or (ignore-errors (cmacs-gsurf-get-uri buffer)) ""))
         ("buffer" . ,(buffer-name buffer))))
      (if cmacs-gsurf-auto-reload-on-crash
          (ignore-errors (cmacs-gsurf-reload buffer))
        (message "gsurf: web process terminated in %s (press r to reload)"
                 (buffer-name buffer))))))

(defun cmacs-gsurf--on-favicon (buffer)
  "Default handler: refresh BUFFER's header line on favicon change."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (force-mode-line-update))))

(defun cmacs-gsurf--open-popup (url &optional opener-id)
  "Open URL (a popup / new-window request) in a new gsurf buffer.
Called from the C `create-view' bridge.  OPENER-ID is the gsurf view id
of the page that asked; when its buffer is still live the new view
records it as opener (buffer tree, container inheritance).  Displayed
per `cmacs-gsurf-popup-display-function'."
  (when (and url (not (string-empty-p url)))
    (let* ((opener (and opener-id
                        (fboundp 'cmacs-gsurf-buffer-for-view-id)
                        (cmacs-gsurf-buffer-for-view-id opener-id)))
           (buf (cmacs-gsurf--open url nil opener)))
      (when (functionp cmacs-gsurf-popup-display-function)
        (funcall cmacs-gsurf-popup-display-function buf))
      buf)))

(add-hook 'cmacs-gsurf-hovered-uri-changed-functions #'cmacs-gsurf--echo-hovered)
(add-hook 'cmacs-gsurf-progress-changed-functions #'cmacs-gsurf--on-progress)
(add-hook 'cmacs-gsurf-title-changed-functions #'cmacs-gsurf--on-title)
(add-hook 'cmacs-gsurf-load-changed-functions #'cmacs-gsurf--on-load)
(add-hook 'cmacs-gsurf-crashed-functions #'cmacs-gsurf--on-crash)
(add-hook 'cmacs-gsurf-favicon-changed-functions #'cmacs-gsurf--on-favicon)

;;;; Permissions ------------------------------------------------------
;; WebKit asks for geolocation / notification / camera-mic / ... decisions
;; synchronously; the C side (cmacs-gsurf-permissions.c) answers from a
;; per-origin policy table without blocking, denying unknown origins and
;; firing `cmacs-gsurf-permission-request-functions' so the user can save a
;; policy and retry.  `cmacs-gsurf-permission-policy' is the Emacs-side
;; source of truth, pushed into the C table.

(defvar cmacs-gsurf-permission-request-functions nil
  "Abnormal hook run when a page requests a permission with no saved policy.
Each function is called with (BUFFER ORIGIN TYPE).  The request has
already been denied; use `cmacs-gsurf-allow-origin' to permit it next
time.  ORIGIN is \"scheme://host:port\"; TYPE a symbol such as
`geolocation', `notification', `media', `clipboard', `device-info' or
`pointer-lock'.")

(defconst cmacs-gsurf-permission-types
  '("geolocation" "notification" "media" "clipboard" "device-info"
    "pointer-lock")
  "Known gsurf permission TYPE strings (for completion).")

(declare-function cmacs-gsurf-set-permission-policy "cmacs-gsurf-defuns.c"
                  (origin type verdict))
(declare-function cmacs-gsurf-clear-permission-policies "cmacs-gsurf-defuns.c" ())

(defun cmacs-gsurf--apply-permission-policy ()
  "Push `cmacs-gsurf-permission-policy' into the C policy table."
  (when (fboundp 'cmacs-gsurf-clear-permission-policies)
    (cmacs-gsurf-clear-permission-policies)
    (dolist (e cmacs-gsurf-permission-policy)
      (cmacs-gsurf-set-permission-policy (nth 0 e) (nth 1 e) (nth 2 e)))))

(defcustom cmacs-gsurf-permission-policy nil
  "Saved gsurf permission decisions, pushed into the C policy table.
Each entry is (ORIGIN TYPE VERDICT): ORIGIN \"scheme://host:port\", TYPE a
string from `cmacs-gsurf-permission-types', and VERDICT the symbol `allow'
or `deny'.  Applied on first use and whenever customized.  Set via
\\[cmacs-gsurf-allow-origin] / \\[cmacs-gsurf-deny-origin] (session) or
customize (persistent)."
  :type '(repeat (list (string :tag "Origin")
                       (string :tag "Type")
                       (choice (const allow) (const deny))))
  :set (lambda (sym val)
         (set-default sym val)
         (cmacs-gsurf--apply-permission-policy))
  :group 'cmacs-gsurf)

(defun cmacs-gsurf--uri-origin (uri)
  "Return \"scheme://host[:port]\" for URI, or nil."
  (when (and uri (string-match "\\`\\([a-z][a-z0-9+.-]*\\)://\\([^/?#]+\\)" uri))
    (concat (match-string 1 uri) "://" (match-string 2 uri))))

(defun cmacs-gsurf--current-origin ()
  "Origin of the current gsurf buffer's page, or nil."
  (and (cmacs-gsurf-attached-p (current-buffer))
       (cmacs-gsurf--uri-origin
        (cmacs-gsurf-known-uri (current-buffer)))))

(defun cmacs-gsurf--permission-notify (buffer origin type)
  "Default handler: report a denied unknown-origin permission request."
  (when (buffer-live-p buffer)
    (cmacs-gsurf--emit-pod
     "on_gsurf_permission"
     `(("origin" . ,(or origin "")) ("type" . ,(format "%s" type))
       ("buffer" . ,(buffer-name buffer))))
    (message
     "gsurf: denied %s from %s (M-x cmacs-gsurf-allow-origin to permit)"
     type origin)))

(add-hook 'cmacs-gsurf-permission-request-functions
          #'cmacs-gsurf--permission-notify)

(defun cmacs-gsurf--set-policy (origin type verdict)
  "Record ORIGIN/TYPE -> VERDICT in memory and the C table."
  (setq cmacs-gsurf-permission-policy
        (cons (list origin type verdict)
              (cl-remove-if (lambda (e) (and (equal (nth 0 e) origin)
                                             (equal (nth 1 e) type)))
                            cmacs-gsurf-permission-policy)))
  (cmacs-gsurf-set-permission-policy origin type verdict))

(defun cmacs-gsurf--read-origin-type (action)
  "Prompt for an origin + permission type for ACTION (a string)."
  (list (read-string (format "%s origin: " action)
                     (cmacs-gsurf--current-origin))
        (completing-read (format "%s type: " action)
                         cmacs-gsurf-permission-types nil nil
                         (car cmacs-gsurf-permission-types))))

(defun cmacs-gsurf-allow-origin (origin type)
  "Allow permission TYPE from ORIGIN for this session (and going forward).
Customize `cmacs-gsurf-permission-policy' to persist across restarts."
  (interactive (cmacs-gsurf--read-origin-type "Allow"))
  (cmacs-gsurf--set-policy origin type 'allow)
  (message "gsurf: will allow %s from %s" type origin))

(defun cmacs-gsurf-deny-origin (origin type)
  "Deny permission TYPE from ORIGIN (records an explicit deny)."
  (interactive (cmacs-gsurf--read-origin-type "Deny"))
  (cmacs-gsurf--set-policy origin type 'deny)
  (message "gsurf: will deny %s from %s" type origin))

;;;; Page text, external pipe / player -------------------------------

(defcustom cmacs-gsurf-external-player "mpv"
  "Program used by `cmacs-gsurf-play-external' to open a media URL."
  :type 'string
  :group 'cmacs-gsurf)

(defun cmacs-gsurf--page-text (buffer callback)
  "Asynchronously extract BUFFER's visible page text; call CALLBACK with it."
  (cmacs-gsurf-run-javascript-async
   buffer
   "(document.body?document.body.innerText:document.documentElement.innerText)||''"
   (lambda (txt) (funcall callback (or txt "")))))

(defun cmacs-gsurf--page-html (buffer callback)
  "Asynchronously extract BUFFER's post-JS HTML; call CALLBACK with it."
  (cmacs-gsurf-run-javascript-async
   buffer "document.documentElement.outerHTML||''"
   (lambda (html) (funcall callback (or html "")))))

(defun cmacs-gsurf-pipe (command &optional html)
  "Pipe the current page's text through shell COMMAND, show output.
With a prefix argument, pipe the page HTML instead of the rendered text."
  (interactive (list (read-shell-command "Pipe page through: ")
                     current-prefix-arg))
  (let ((buf (current-buffer)))
    (funcall (if html #'cmacs-gsurf--page-html #'cmacs-gsurf--page-text) buf
             (lambda (text)
               (let ((out (get-buffer-create "*gsurf-pipe*")))
                 (with-current-buffer out
                   (let ((inhibit-read-only t))
                     (erase-buffer)
                     (insert text))
                   (shell-command-on-region (point-min) (point-max)
                                            command (current-buffer) t))
                 (display-buffer out))))))

(defun cmacs-gsurf-play-external (&optional url)
  "Open URL (default: the current page URL) in `cmacs-gsurf-external-player'."
  (interactive)
  (let ((u (or url
               (and (cmacs-gsurf-attached-p (current-buffer))
                    (ignore-errors (cmacs-gsurf-get-uri (current-buffer)))))))
    (if (and u (not (string-empty-p u)))
        (progn
          (start-process "gsurf-play" nil cmacs-gsurf-external-player u)
          (message "gsurf: playing %s in %s" u cmacs-gsurf-external-player))
      (user-error "No URL to play"))))

;; AI commands live in cmacs-gsurf-ai.el (loaded on demand so the AI stack
;; is optional); the mode-map binds them via these autoloads.
(autoload 'cmacs-gsurf-summarize "cmacs-gsurf-ai" nil t)
(autoload 'cmacs-gsurf-ask "cmacs-gsurf-ai" nil t)
;; Inspector (DOM tree / computed style / console) lives in
;; cmacs-gsurf-inspector.el, loaded on demand.
(autoload 'cmacs-gsurf-inspect "cmacs-gsurf-inspector" nil t)
(autoload 'cmacs-gsurf-console "cmacs-gsurf-inspector" nil t)
;; Tagged bookmarks live in cmacs-gsurf-bookmarks.el, loaded on demand.
(autoload 'cmacs-gsurf-bookmarks "cmacs-gsurf-bookmarks" nil t)
(autoload 'cmacs-gsurf-bookmark-add "cmacs-gsurf-bookmarks" nil t)

;; Evil (Doom) integration.  Keep gsurf buffers in *normal* state so the
;; user's evil keys -- window management (`C-w v', `C-w h/j/k/l'),
;; motions, Escape -- all behave exactly as in any other buffer.  The
;; browsing commands are bound in normal+motion state so evil's
;; single-letter motions don't shadow them; `C-w' is deliberately left
;; to evil's window map.  To interact with the page, RET/i focuses it;
;; Escape (handled in C) returns to normal state.
(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'cmacs-gsurf-mode 'normal))
  (when (fboundp 'evil-define-key*)
    (evil-define-key* '(normal motion) cmacs-gsurf-mode-map
      (kbd "RET") #'cmacs-gsurf-focus-page
      "i"  #'cmacs-gsurf-focus-page
      "f"  #'cmacs-gsurf-follow
      ;; scrolling -- override evil motions in gsurf buffers
      "j"  #'cmacs-gsurf-scroll-down
      "k"  #'cmacs-gsurf-scroll-up
      "h"  #'cmacs-gsurf-scroll-left
      "l"  #'cmacs-gsurf-scroll-right
      (kbd "C-d") #'cmacs-gsurf-scroll-half-down
      (kbd "C-u") #'cmacs-gsurf-scroll-half-up
      ;; Full-page scroll on C-f/C-b; SPC is left to the evil/Doom leader.
      (kbd "C-f") #'cmacs-gsurf-scroll-screen-down
      (kbd "C-b") #'cmacs-gsurf-scroll-screen-up
      ;; vim line scroll (override evil's own C-e/C-y on the placeholder)
      (kbd "C-e") #'cmacs-gsurf-scroll-line-down
      (kbd "C-y") #'cmacs-gsurf-scroll-line-up
      "gg" #'cmacs-gsurf-scroll-top
      "G"  #'cmacs-gsurf-scroll-bottom
      ;; history
      "H"  #'cmacs-gsurf-back-buffer
      "L"  #'cmacs-gsurf-forward-buffer
      "B"  #'cmacs-gsurf-back-buffer
      "F"  #'cmacs-gsurf-forward-buffer
      ;; open / reload / zoom / find
      "o"  #'cmacs-gsurf-open-url
      "r"  #'cmacs-gsurf-reload-buffer
      "R"  #'cmacs-gsurf-reload-nocache
      "+"  #'cmacs-gsurf-zoom-in
      "="  #'cmacs-gsurf-zoom-in
      "-"  #'cmacs-gsurf-zoom-out
      "0"  #'cmacs-gsurf-zoom-reset
      "/"  #'cmacs-gsurf-find-in-page
      "q"  #'quit-window
      ;; gsurf 0.5 control surface (cmacs-gsurf-control.el)
      "?"  #'cmacs-gsurf-keybinds-help
      "T"  #'cmacs-gsurf-tree
      "ga" #'cmacs-gsurf-run-action
      "gc" #'cmacs-gsurf-open-in-container
      "gC" #'cmacs-gsurf-open-in-temporary-container
      "gi" #'cmacs-gsurf-focus-first-input
      "gd" #'cmacs-gsurf-dark-mode-toggle
      "gD" #'cmacs-gsurf-dark-mode-toggle-site
      "gF" #'cmacs-gsurf-form-autofill))
  ;; The aux map above is still shadowed by evil's OWN global bindings for some
  ;; keys (notably C-e/C-y = `evil-scroll-line-down'/`-up' in Doom), so the
  ;; line-scroll keys silently stop working.  Mark cmacs-gsurf-mode-map as an
  ;; evil *overriding* map: its bindings (incl. the C-e/C-y/C-d/C-u/C-f/C-b set
  ;; in the keymap above) then reliably win over evil's state maps at
  ;; mode-entry, with no dependence on caret-mode or keymap-refresh timing.
  (when (fboundp 'evil-make-overriding-map)
    (evil-make-overriding-map cmacs-gsurf-mode-map 'normal)
    (evil-make-overriding-map cmacs-gsurf-mode-map 'motion)))

;; An overriding map is still below evil's *minor-mode* maps, so evil-snipe
;; (default-on in Doom) owns `f'/`F' in motion state -- link-following and
;; forward-buffer died there.  Promote the aux maps installed above to
;; intercept precedence; the bindings themselves stay exactly as written.
(cmacs-evil-intercept-mode-map cmacs-gsurf-mode-map 'cmacs-gsurf-mode)

;;;; Interactive commands ---------------------------------------------

(defun cmacs-gsurf-open-url (url)
  "Prompt for URL (or search query) and load it in the current view."
  (interactive (list (cmacs-gsurf--read-url "Open URL or search: ")))
  (cmacs-gsurf-load-uri (current-buffer) (cmacs-gsurf--normalize-url url)))

(defun cmacs-gsurf-reload-buffer (&optional nocache)
  "Reload the current gsurf buffer.  With prefix arg, bypass the cache."
  (interactive "P")
  (cmacs-gsurf-reload (current-buffer) nocache))

(defun cmacs-gsurf-back-buffer ()
  "Go back in the current gsurf buffer's history."
  (interactive)
  (cmacs-gsurf-back (current-buffer)))

(defun cmacs-gsurf-forward-buffer ()
  "Go forward in the current gsurf buffer's history."
  (interactive)
  (cmacs-gsurf-forward (current-buffer)))

(defun cmacs-gsurf--user-zoom (level)
  "Set the current gsurf buffer's zoom to LEVEL as the user's choice.
Runs `cmacs-gsurf-zoom-changed-functions' (per-site zoom memory)."
  (cmacs-gsurf-set-zoom (current-buffer) level)
  (run-hook-with-args 'cmacs-gsurf-zoom-changed-functions
                      (current-buffer) (cmacs-gsurf-get-zoom (current-buffer))))

(defun cmacs-gsurf-zoom-in ()
  "Increase zoom in the current gsurf buffer."
  (interactive)
  (cmacs-gsurf--user-zoom (+ (cmacs-gsurf-get-zoom (current-buffer)) 0.1)))

(defun cmacs-gsurf-zoom-out ()
  "Decrease zoom in the current gsurf buffer."
  (interactive)
  (cmacs-gsurf--user-zoom
   (max 0.2 (- (cmacs-gsurf-get-zoom (current-buffer)) 0.1))))

(defun cmacs-gsurf-zoom-reset ()
  "Reset zoom to 100% in the current gsurf buffer."
  (interactive)
  (cmacs-gsurf--user-zoom 1.0))

(defun cmacs-gsurf-find-in-page (text)
  "Find TEXT in the current gsurf buffer's page."
  (interactive "sFind in page: ")
  (cmacs-gsurf-find (current-buffer) text))

;;;; Entry points -----------------------------------------------------

;;;###autoload
(defun cmacs-gsurf (&optional url)
  "Open a cmacs-gsurf web browser buffer at URL (prompted if nil)."
  (interactive
   (list (cmacs-gsurf--read-url "URL or search: " cmacs-gsurf-home-url)))
  (unless (cmacs-gsurf-supported-p)
    (user-error "cmacs-gsurf not built; reconfigure with --with-cmacs-gsurf"))
  (let ((buf (cmacs-gsurf--open url)))
    (switch-to-buffer buf)
    buf))

(defun cmacs-gsurf--open (url &optional container opener)
  "Create a gsurf buffer loading URL and return it, without displaying it.
CONTAINER (nil, a container id, \"temporary\" or \"default\") is
requested for the new view; OPENER (a gsurf buffer, or nil) is
recorded as the view it was opened from."
  (unless (cmacs-gsurf-supported-p)
    (user-error "cmacs-gsurf not built; reconfigure with --with-cmacs-gsurf"))
  (let* ((target (cmacs-gsurf--normalize-url (or url cmacs-gsurf-home-url)))
         (buf (generate-new-buffer "*gsurf*")))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (insert "cmacs-gsurf: the window body shows the live web view.\n"))
      (let ((cmacs-gsurf--next-container container)
            (cmacs-gsurf--next-opener opener)
            (cmacs-gsurf--next-uri target))
        (cmacs-gsurf-mode))
      (cmacs-gsurf-load-uri buf target))
    buf))

;;;###autoload
(defun cmacs-gsurf-browse-url (url &rest _args)
  "Open URL in a cmacs-gsurf buffer.
Suitable as `browse-url-browser-function'."
  (cmacs-gsurf url))

;;;; MCP / agent helpers ----------------------------------------------
;; Thin string-returning wrappers used by the cmacs-mcp gsurf tools (and
;; therefore reachable from cmacs-ai).  They resolve a target buffer
;; (named, or the most-recently-opened gsurf buffer) and return plain
;; strings / JSON so the MCP layer can stay a trivial eval bridge.

(declare-function cmacs-redact-capture-guard "cmacs-redact"
                  (what &optional target))

(defun cmacs-gsurf--mcp-target (&optional name)
  "Return the target gsurf buffer for an MCP call.
NAME, when non-empty, selects a buffer by name; otherwise the most
recently opened gsurf buffer is used."
  (or (and name (not (string-empty-p name))
           (or (cmacs-gsurf-buffer-named name) (get-buffer name)))
      (car (cmacs-gsurf--live-buffers))
      (user-error "No gsurf buffer is open")))

(defun cmacs-gsurf-mcp-open (url)
  "Open URL in a new gsurf buffer; return the buffer name."
  (buffer-name (cmacs-gsurf (or url cmacs-gsurf-home-url))))

(defun cmacs-gsurf-mcp-navigate (url &optional buffer)
  "Load URL in BUFFER (or the current gsurf buffer); return the URL."
  (let ((buf (cmacs-gsurf--mcp-target buffer)))
    (cmacs-gsurf-load-uri buf (cmacs-gsurf--normalize-url url))
    (cmacs-gsurf--normalize-url url)))

(defun cmacs-gsurf-mcp-back (&optional buffer)
  (cmacs-gsurf-back (cmacs-gsurf--mcp-target buffer)) "ok")
(defun cmacs-gsurf-mcp-forward (&optional buffer)
  (cmacs-gsurf-forward (cmacs-gsurf--mcp-target buffer)) "ok")
(defun cmacs-gsurf-mcp-reload (&optional buffer)
  (cmacs-gsurf-reload (cmacs-gsurf--mcp-target buffer)) "ok")
(defun cmacs-gsurf-mcp-stop (&optional buffer)
  (cmacs-gsurf-stop (cmacs-gsurf--mcp-target buffer)) "ok")

(defun cmacs-gsurf-mcp-eval-js (script &optional buffer)
  (cmacs-gsurf-run-javascript (cmacs-gsurf--mcp-target buffer) script) "ok")

(defun cmacs-gsurf-mcp-set-zoom (level &optional buffer)
  (cmacs-gsurf-set-zoom (cmacs-gsurf--mcp-target buffer) level)
  (format "%s" level))

(defun cmacs-gsurf-mcp-get-uri (&optional buffer)
  (or (cmacs-gsurf-get-uri (cmacs-gsurf--mcp-target buffer)) ""))
(defun cmacs-gsurf-mcp-get-title (&optional buffer)
  (or (cmacs-gsurf-get-title (cmacs-gsurf--mcp-target buffer)) ""))

(defun cmacs-gsurf-mcp-current ()
  "Return JSON describing the current gsurf buffer."
  (let ((buf (cmacs-gsurf--mcp-target nil)))
    (json-encode
     (list :buffer (buffer-name buf)
           :uri (or (ignore-errors (cmacs-gsurf-get-uri buf)) "")
           :title (or (ignore-errors (cmacs-gsurf-get-title buf)) "")
           :progress (cmacs-gsurf-get-progress buf)))))

(defun cmacs-gsurf-mcp-list ()
  "Return a JSON array describing all open gsurf buffers."
  (require 'json)
  (json-encode
   (vconcat
    (mapcar (lambda (buf)
              (list :buffer (buffer-name buf)
                    :uri (or (ignore-errors (cmacs-gsurf-get-uri buf)) "")
                    :title (or (ignore-errors (cmacs-gsurf-get-title buf)) "")))
            (cmacs-gsurf--live-buffers)))))

(declare-function cmacs-gsurf-snapshot "cmacs-gsurf-defuns.c"
                  (buffer file &optional callback full-page))
(declare-function cmacs-gsurf-print-to-pdf "cmacs-gsurf-defuns.c"
                  (buffer file &optional callback))

(defun cmacs-gsurf-mcp-snapshot (file &optional full buffer)
  "Snapshot the target gsurf buffer to FILE (async); return the path.
Refused, with an error that does not say why, for a page the user's
privacy rules exclude (see `cmacs-redact-capture-guard'): a picture
cannot be redacted, so there is none.  The check is here rather than in
any one caller because the C MCP handler and the Lisp tool both end up
in this function."
  (require 'cmacs-redact)
  (cmacs-redact-capture-guard 'gsurf buffer)
  (let ((buf (cmacs-gsurf--mcp-target buffer))
        (path (expand-file-name file)))
    (cmacs-gsurf-snapshot buf path nil full)
    path))

(defun cmacs-gsurf-mcp-print-pdf (file &optional buffer)
  "Print the target gsurf buffer to PDF at FILE (async); return the path.
Refused for a page the user's privacy rules exclude, exactly as
`cmacs-gsurf-mcp-snapshot' is."
  (require 'cmacs-redact)
  (cmacs-redact-capture-guard 'gsurf buffer)
  (let ((buf (cmacs-gsurf--mcp-target buffer))
        (path (expand-file-name file)))
    (cmacs-gsurf-print-to-pdf buf path nil)
    path))

(defun cmacs-gsurf-mcp-download-cancel (id)
  "Cancel download ID; return \"ok\"."
  (cmacs-gsurf-download-cancel id) "ok")

(defun cmacs-gsurf-mcp-permission-policy (origin type verdict)
  "Set permission policy ORIGIN/TYPE -> VERDICT (\"allow\"/\"deny\"); return \"ok\"."
  (cmacs-gsurf--set-policy origin type (intern verdict)) "ok")

;;;; Module bridge callbacks ------------------------------------------
;; Called from the cmacs gsurf modules (gsurf-emacs-bridge,
;; gsurf-open-in-emacs, gsurf-elisp) via the C host bridge
;; `cmacs_gsurf_emacs_eval_async'.  `cmacs-gsurf--module-eval' is the
;; single entry point: it reads + evaluates a form string inside a
;; condition-case so a bad form from the page side can never escape.

(defun cmacs-gsurf--module-eval (form-string)
  "Evaluate FORM-STRING (Elisp source) safely; for gsurf module callbacks."
  (condition-case err
      (eval (car (read-from-string form-string)) t)
    (error (message "cmacs-gsurf module eval error: %S" err))))

(defun cmacs-gsurf--module-find-file (path)
  "Open PATH (from the gsurf `emacs:' pseudo-scheme)."
  (find-file (expand-file-name path)))

(defun cmacs-gsurf--module-eww (url)
  "Open URL in eww (from the gsurf `eww:' pseudo-scheme)."
  (require 'eww)
  (eww url))

(defvar org-capture-initial)              ; org-capture.el; bound below

(defun cmacs-gsurf--module-org-capture (text)
  "Capture TEXT via org-capture (from the gsurf `org-capture:' scheme)."
  (require 'org-capture)
  (let ((org-capture-initial text))
    (org-capture nil cmacs-gsurf-org-capture-template)))

;;;; JS -> Emacs message channel -------------------------------------
;; The `js_bridge' gsurf module (cmacs/gsurf/modules/) registers a
;; window.cmacs.send(channel, payload) JS API and forwards each posted
;; message to the C host bridge, which calls `cmacs-gsurf--js-message'
;; below with the originating buffer.  The payload is DATA only -- parsed
;; as JSON and routed by channel; it is never evaluated as code.

(defvar cmacs-gsurf-js-message-functions nil
  "Abnormal hook for `window.cmacs.send' messages from a gsurf page.
Each function is called with (BUFFER CHANNEL PAYLOAD): CHANNEL is a string,
PAYLOAD is the decoded JSON value (any Lisp object).  PAYLOAD is data and
is never evaluated.  The native inspector uses this for its `console'
channel; user scripts can define their own channels.")

(defun cmacs-gsurf--js-message (buffer message)
  "Dispatch a JS-bridge MESSAGE for BUFFER (called from the C host bridge).
MESSAGE is the raw JSON string {\"channel\":...,\"payload\":...} posted by
`window.cmacs.send'."
  (when (buffer-live-p buffer)
    (condition-case err
        (let* ((obj (json-parse-string
                     message :object-type 'alist :array-type 'list
                     :null-object nil :false-object nil))
               (channel (alist-get 'channel obj))
               (payload (alist-get 'payload obj)))
          (when (stringp channel)
            (run-hook-with-args 'cmacs-gsurf-js-message-functions
                                buffer channel payload)))
      (error (message "cmacs-gsurf: bad JS bridge message: %s"
                      (error-message-string err))))))

;;;; Caret mode -- in-page text cursor driven from Emacs
;;
;; A default-on minor mode that gives a (visible, live) gsurf buffer an
;; in-page text caret you move with Emacs/evil motions, highlight with
;; `v', copy with `y'/`M-w', and follow links under the caret with RET --
;; all WITHOUT focusing the page, so the SPC leader, `C-w', and `M-x'
;; keep working.  It is driven entirely from Emacs by injecting
;; JavaScript (`getSelection().modify' moves the DOM selection and a
;; fixed-position overlay draws the insertion caret); the page never
;; receives the keystrokes.  This deliberately is NOT a gsurf
;; `GsurfInputHandler' module -- those only fire when the page holds GTK
;; keyboard focus, which the focus model forbids.

(defcustom cmacs-gsurf-caret-mode-default nil
  "When non-nil, enable `cmacs-gsurf-caret-mode' in new gsurf buffers.
Off by default: the caret draws a hot-pink in-page overlay (see
`cmacs-gsurf-caret-color') that many find distracting.  Enable it per
buffer with \\[cmacs-gsurf-caret-mode], or set this to t to get it
automatically in every gsurf buffer."
  :type 'boolean
  :group 'cmacs-gsurf)

(defcustom cmacs-gsurf-caret-color "#ff69b4"
  "Color of the in-page caret overlay drawn by `cmacs-gsurf-caret-mode'.
The default is hot pink, which stands out on most pages; the caret is
also drawn with a glow and a white halo so it is easy to spot."
  :type 'string
  :group 'cmacs-gsurf)

(defvar cmacs-gsurf-caret-functions nil
  "Abnormal hook run after a caret motion.
Each function is called with (BUFFER MOTION), MOTION a symbol naming
the motion (e.g. `left', `word-forward', `copy').")

(defconst cmacs-gsurf--caret-engine-js
  "(function(){
  if (window.__cmacsCaret) { window.__cmacsCaret.show(); return; }
  var C = window.__cmacsCaret = { extend:false };
  C.caretColor = window.__cmacsCaretColor || '#ff69b4';
  var sel = function(){ return window.getSelection(); };
  C.firstText = function(){
    var root = document.body || document.documentElement;
    var w = document.createTreeWalker(root, NodeFilter.SHOW_TEXT, {
      acceptNode:function(n){
        if(!n.nodeValue || !/\\S/.test(n.nodeValue)) return NodeFilter.FILTER_REJECT;
        var p=n.parentElement; if(!p) return NodeFilter.FILTER_REJECT;
        var cs=getComputedStyle(p);
        if(cs.visibility==='hidden'||cs.display==='none') return NodeFilter.FILTER_REJECT;
        var r=p.getBoundingClientRect(); if(r.height===0) return NodeFilter.FILTER_REJECT;
        return NodeFilter.FILTER_ACCEPT;}});
    return w.nextNode();
  };
  C.ensure = function(){
    var s=sel();
    if(s.rangeCount>0 && s.anchorNode) return;
    var n=C.firstText()||document.body, r=document.createRange();
    try{ r.setStart(n,0); r.collapse(true); }
    catch(e){ r.selectNodeContents(document.body||document.documentElement); r.collapse(true); }
    s.removeAllRanges(); s.addRange(r);
  };
  C.move = function(dir,gran){
    C.ensure();
    try{ sel().modify(C.extend?'extend':'move', dir, gran); }catch(e){}
    C.follow(); C.paint();
  };
  C.toTop = function(){
    C.ensure();
    var n=C.firstText()||document.body, s=sel();
    if(C.extend && s.rangeCount){ try{ s.extend(n,0); }catch(e){} }
    else { var r=document.createRange(); r.setStart(n,0); r.collapse(true);
           s.removeAllRanges(); s.addRange(r); }
    window.scrollTo(0,0); C.paint();
  };
  C.toBottom = function(){
    C.ensure();
    try{ sel().modify(C.extend?'extend':'move','forward','documentboundary'); }catch(e){}
    var root=document.body||document.documentElement;
    window.scrollTo(0, root.scrollHeight); C.paint();
  };
  C.caretRect = function(){
    var s=sel(); if(!s.rangeCount) return null;
    var r=s.getRangeAt(0).cloneRange(); var rect=r.getBoundingClientRect();
    if(!rect || (rect.width===0 && rect.height===0)){
      var sp=document.createElement('span'); sp.textContent='\\u200b';
      try{ r.insertNode(sp); rect=sp.getBoundingClientRect();
           var p=sp.parentNode; if(p) p.removeChild(sp);
           s.removeAllRanges(); s.addRange(r); }catch(e){}
    }
    return rect;
  };
  C.follow = function(){
    var rect=C.caretRect(); if(!rect) return;
    var vh=window.innerHeight, m=40;
    if(rect.top<m) window.scrollBy(0, rect.top-m);
    else if(rect.bottom>vh-m) window.scrollBy(0, rect.bottom-vh+m);
  };
  C.paint = function(){
    var rect=C.caretRect();
    var el=document.getElementById('__cmacsCaretEl');
    if(!rect){ if(el) el.style.display='none'; return; }
    if(!el){ el=document.createElement('div'); el.id='__cmacsCaretEl';
      (document.body||document.documentElement).appendChild(el); }
    /* (Re)apply the style every paint so a colour change takes effect and
       the glow/white halo are always present -- makes the caret pop. */
    var col=C.caretColor||window.__cmacsCaretColor||'#ff69b4';
    el.style.cssText='position:fixed;width:3px;z-index:2147483647;'+
      'pointer-events:none;opacity:1;border-radius:1px;background:'+col+';'+
      'box-shadow:0 0 5px 1px '+col+',0 0 0 1px rgba(255,255,255,0.9);';
    el.style.left=rect.left+'px'; el.style.top=rect.top+'px';
    el.style.height=(rect.height||16)+'px'; el.style.display='block';
  };
  C.show = function(){ C.ensure(); C.paint(); };
  C.hide = function(){ var el=document.getElementById('__cmacsCaretEl'); if(el) el.style.display='none'; };
  C.startHighlight = function(){ C.ensure(); C.extend=true; };
  C.clearHighlight = function(){
    C.extend=false; var s=sel();
    if(s.rangeCount){ var r=s.getRangeAt(0); r.collapse(true);
      s.removeAllRanges(); s.addRange(r); } C.paint();
  };
  C.copyText = function(){ return sel().toString(); };
  C.search = function(q, backward){
    if(!q) return false;
    /* window.find moves the selection to the match and scrolls it into
       view -- works without the page holding keyboard focus. */
    var ok=false;
    try{ ok=window.find(q,false,!!backward,true,false,false,false); }catch(e){}
    if(ok){ C.follow(); C.paint(); }
    return ok;
  };
  C.activate = function(){
    var s=sel(); if(!s.focusNode) return false;
    var n=s.focusNode.nodeType===3 ? s.focusNode.parentElement : s.focusNode;
    while(n && n!==document.body){
      var t=n.tagName;
      if(t==='A' && n.href){ n.click(); return true; }
      if(t==='BUTTON' || n.getAttribute('role')==='button' ||
         n.getAttribute('role')==='link' || n.onclick){ n.click(); return true; }
      n=n.parentElement;
    }
    return false;
  };
  C.show();
})();"
  "JavaScript caret engine injected into a gsurf page by caret mode.
Idempotent: re-running it only repaints.  Reads `window.__cmacsCaretColor'
for the overlay color.")

(defvar-local cmacs-gsurf--caret-script-added nil
  "Non-nil once the caret engine user-script is installed for this view.")

(defun cmacs-gsurf--caret-boot-js ()
  "Return the caret engine JS prefixed with the configured color."
  (concat "window.__cmacsCaretColor="
          (prin1-to-string cmacs-gsurf-caret-color) ";"
          cmacs-gsurf--caret-engine-js))

(defun cmacs-gsurf--caret-install ()
  "Ensure the caret engine is present and painting in the current page.
Installs a persistent user-script once (so it survives navigation /
SPA route changes), and injects into the already-loaded page now."
  (when (cmacs-gsurf-attached-p (current-buffer))
    (let ((boot (cmacs-gsurf--caret-boot-js)))
      (unless cmacs-gsurf--caret-script-added
        (setq cmacs-gsurf--caret-script-added t)
        (cmacs-gsurf-add-user-script (current-buffer) boot nil))
      (cmacs-gsurf-run-javascript (current-buffer) boot))))

(defun cmacs-gsurf--caret-run (js &optional motion)
  "Inject caret JS in the current gsurf buffer (no-op if not attached)."
  (when (cmacs-gsurf-attached-p (current-buffer))
    (cmacs-gsurf-run-javascript (current-buffer) js)
    (when motion
      (run-hook-with-args 'cmacs-gsurf-caret-functions
                          (current-buffer) motion))))

(defmacro cmacs-gsurf--define-caret-motion (name motion js)
  "Define caret motion command NAME injecting JS, reporting MOTION."
  `(defun ,name ()
     ,(format "Move the gsurf caret (%s)." motion)
     (interactive)
     (cmacs-gsurf--caret-run
      ,(concat "window.__cmacsCaret&&window.__cmacsCaret." js) ',motion)))

(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-left
  left "move('left','character')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-right
  right "move('right','character')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-down
  down "move('forward','line')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-up
  up "move('backward','line')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-word-forward
  word-forward "move('forward','word')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-word-backward
  word-backward "move('backward','word')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-word-end
  word-end "move('forward','word')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-line-start
  line-start "move('left','lineboundary')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-line-end
  line-end "move('right','lineboundary')")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-top
  top "toTop()")
(cmacs-gsurf--define-caret-motion cmacs-gsurf-caret-bottom
  bottom "toBottom()")

(defun cmacs-gsurf-caret-start-highlight ()
  "Begin a selection; subsequent caret motions extend the highlight."
  (interactive)
  (cmacs-gsurf--caret-run
   "window.__cmacsCaret&&window.__cmacsCaret.startHighlight()" 'highlight)
  (message "gsurf: highlighting (motions extend; y/M-w copy)"))

(defun cmacs-gsurf-caret-activate ()
  "Click the link or button under the gsurf caret."
  (interactive)
  (cmacs-gsurf--caret-run
   "window.__cmacsCaret&&window.__cmacsCaret.activate()" 'activate))

(defun cmacs-gsurf-caret-copy ()
  "Copy the in-page selection to the kill-ring, then clear the highlight.
The system clipboard follows via `select-enable-clipboard'."
  (interactive)
  (when (cmacs-gsurf-attached-p (current-buffer))
    (let ((buf (current-buffer)))
      (cmacs-gsurf-run-javascript-async
       buf "(window.__cmacsCaret?window.__cmacsCaret.copyText():'')"
       (lambda (text)
         (when (and (stringp text) (> (length text) 0))
           (kill-new text)
           (message "gsurf: copied %d chars" (length text)))
         (when (buffer-live-p buf)
           (with-current-buffer buf
             (cmacs-gsurf-run-javascript
              buf "window.__cmacsCaret&&window.__cmacsCaret.clearHighlight()")
             (run-hook-with-args 'cmacs-gsurf-caret-functions buf 'copy))))))))

(defun cmacs-gsurf--js-string (s)
  "Return Lisp string S as a quoted JavaScript string literal."
  (concat "\""
          (mapconcat
           (lambda (c)
             (cond ((eq c ?\\) "\\\\")
                   ((eq c ?\") "\\\"")
                   ((eq c ?\n) "\\n")
                   ((eq c ?\r) "\\r")
                   ((eq c ?\t) "\\t")
                   ((< c 32) (format "\\u%04x" c))
                   (t (char-to-string c))))
           s "")
          "\""))

(defvar-local cmacs-gsurf--caret-last-search nil
  "Last query used by `cmacs-gsurf-caret-search' in this buffer.")

(defun cmacs-gsurf--caret-search-1 (query backward motion)
  "Search the page for QUERY (BACKWARD if non-nil) and move the caret there."
  (when (and (stringp query) (> (length query) 0))
    (setq cmacs-gsurf--caret-last-search query)
    (cmacs-gsurf--caret-run
     (format "window.__cmacsCaret&&window.__cmacsCaret.search(%s,%s)"
             (cmacs-gsurf--js-string query) (if backward "true" "false"))
     motion)))

(defun cmacs-gsurf-caret-search (query)
  "Search the page for QUERY and jump the caret to the first match.
Like `/' in a vim buffer.  Repeat with \\[cmacs-gsurf-caret-search-next] /\
 \\[cmacs-gsurf-caret-search-prev]."
  (interactive
   (list (read-string "gsurf search: " nil nil cmacs-gsurf--caret-last-search)))
  (cmacs-gsurf--caret-search-1 query nil 'search))

(defun cmacs-gsurf-caret-search-next ()
  "Jump the caret to the next match of the last caret search (vim `n')."
  (interactive)
  (if cmacs-gsurf--caret-last-search
      (cmacs-gsurf--caret-search-1 cmacs-gsurf--caret-last-search nil 'search-next)
    (call-interactively #'cmacs-gsurf-caret-search)))

(defun cmacs-gsurf-caret-search-prev ()
  "Jump the caret to the previous match of the last caret search (vim `N')."
  (interactive)
  (if cmacs-gsurf--caret-last-search
      (cmacs-gsurf--caret-search-1 cmacs-gsurf--caret-last-search t 'search-prev)
    (call-interactively #'cmacs-gsurf-caret-search)))

(defvar cmacs-gsurf-caret-mode-map
  (let ((m (make-sparse-keymap)))
    (define-key m (kbd "h")   #'cmacs-gsurf-caret-left)
    (define-key m (kbd "l")   #'cmacs-gsurf-caret-right)
    (define-key m (kbd "j")   #'cmacs-gsurf-caret-down)
    (define-key m (kbd "k")   #'cmacs-gsurf-caret-up)
    (define-key m (kbd "w")   #'cmacs-gsurf-caret-word-forward)
    (define-key m (kbd "b")   #'cmacs-gsurf-caret-word-backward)
    (define-key m (kbd "e")   #'cmacs-gsurf-caret-word-end)
    (define-key m (kbd "0")   #'cmacs-gsurf-caret-line-start)
    (define-key m (kbd "$")   #'cmacs-gsurf-caret-line-end)
    (define-key m (kbd "g g") #'cmacs-gsurf-caret-top)
    (define-key m (kbd "G")   #'cmacs-gsurf-caret-bottom)
    (define-key m (kbd "v")   #'cmacs-gsurf-caret-start-highlight)
    (define-key m (kbd "y")   #'cmacs-gsurf-caret-copy)
    (define-key m (kbd "M-w") #'cmacs-gsurf-caret-copy)
    (define-key m (kbd "RET") #'cmacs-gsurf-caret-activate)
    (define-key m (kbd "/")   #'cmacs-gsurf-caret-search)
    (define-key m (kbd "n")   #'cmacs-gsurf-caret-search-next)
    (define-key m (kbd "N")   #'cmacs-gsurf-caret-search-prev)
    m)
  "Keymap for `cmacs-gsurf-caret-mode' (non-evil fallback).
Deliberately leaves C-d/C-u/C-f/C-b (scroll), f (link hints), i
(focus page) and SPC (leader) to the major mode.")

(define-minor-mode cmacs-gsurf-caret-mode
  "In-page caret navigation for a gsurf buffer, driven by injected JS.
With caret mode on, `h'/`j'/`k'/`l' move the caret (the page
auto-scrolls to follow), `w'/`b'/`e' move by word, `0'/`$' to line
ends, `gg'/`G' to the document ends.  `v' starts a highlight that
subsequent motions extend; `y'/`M-w' copy it; RET clicks the link
under the caret.  `C-d'/`C-u'/`C-f'/`C-b' keep scrolling and SPC stays
free for the leader.

Note: while caret mode is on, `0' and `$' move the caret (zoom reset
remains on `=' / `+' / `-')."
  :init-value nil
  :lighter " Caret"
  :keymap cmacs-gsurf-caret-mode-map
  (when cmacs-gsurf-caret-mode
    (cmacs-gsurf--caret-install)))

(defun cmacs-gsurf--caret-on-load (buffer event)
  "Reinstall/repaint the caret when BUFFER finishes a load (EVENT)."
  (when (and (eq event 'finished)
             (buffer-live-p buffer)
             (buffer-local-value 'cmacs-gsurf-caret-mode buffer))
    (with-current-buffer buffer
      (cmacs-gsurf--caret-install))))

(add-hook 'cmacs-gsurf-load-changed-functions #'cmacs-gsurf--caret-on-load)

(defun cmacs-gsurf--maybe-enable-caret ()
  "Enable `cmacs-gsurf-caret-mode' in a new gsurf buffer if configured."
  (when cmacs-gsurf-caret-mode-default
    (cmacs-gsurf-caret-mode 1)))

(add-hook 'cmacs-gsurf-mode-hook #'cmacs-gsurf--maybe-enable-caret)

(with-eval-after-load 'evil
  (when (fboundp 'evil-define-minor-mode-key)
    (dolist (state '(normal motion))
      (evil-define-minor-mode-key state 'cmacs-gsurf-caret-mode
        "h"  #'cmacs-gsurf-caret-left
        "l"  #'cmacs-gsurf-caret-right
        "j"  #'cmacs-gsurf-caret-down
        "k"  #'cmacs-gsurf-caret-up
        "w"  #'cmacs-gsurf-caret-word-forward
        "b"  #'cmacs-gsurf-caret-word-backward
        "e"  #'cmacs-gsurf-caret-word-end
        "0"  #'cmacs-gsurf-caret-line-start
        "$"  #'cmacs-gsurf-caret-line-end
        "gg" #'cmacs-gsurf-caret-top
        "G"  #'cmacs-gsurf-caret-bottom
        "v"  #'cmacs-gsurf-caret-start-highlight
        "y"  #'cmacs-gsurf-caret-copy
        (kbd "M-w") #'cmacs-gsurf-caret-copy
        (kbd "RET") #'cmacs-gsurf-caret-activate
        "/"  #'cmacs-gsurf-caret-search
        "n"  #'cmacs-gsurf-caret-search-next
        "N"  #'cmacs-gsurf-caret-search-prev))))

;; Download manager: load eagerly so the C-driven
;; `cmacs-gsurf-download-changed-functions' recorder is always active (the
;; *gsurf-downloads* buffer can then show history opened at any time).
(require 'cmacs-gsurf-downloads)

;; gsurf 0.5 control surface: page input, cookies/proxy, containers, the
;; buffer tree, actions, input-mode indicator and keybinding help.  Loaded
;; eagerly: the mode line and the C new-view / mode-changed bridges call
;; into it.
(require 'cmacs-gsurf-control)

;; gsurf 0.7: the secret hold and `cmacs-gsurf-fill-secret', frames,
;; export and per-site zoom memory (its load hook is added here).
(require 'cmacs-gsurf-page)

(provide 'cmacs-gsurf)
;;; cmacs-gsurf.el ends here
