;;; cmacs-lattice-prefs.el --- Preferences and plugins of lattice -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; This file is part of CMacs.

;; CMacs is free software: you can redistribute it and/or modify it
;; under the terms of the GNU Affero General Public License as published
;; by the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; CMacs is distributed in the hope that it will be useful, but WITHOUT
;; ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
;; FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
;; License for more details.

;; You should have received a copy of the GNU Affero General Public
;; License along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The options of lattice by its own schema, with their documentation,
;; and its plugins: what each asks to be allowed, its settings, and the
;; picker one can open (a search for GIFs).  Everything here is lattice's
;; and holds for its other windows too; what is only this client's are
;; ordinary user options, M-x customize-group RET cmacs-lattice.

;;; Code:

(require 'cmacs-lattice-page)
(require 'cmacs-lattice-chat)

(defun cmacs-lattice-prefs--ask (method plist &optional text)
  "Ask the daemon METHOD with PLIST; say TEXT when done.
What the user has to agree to is asked, and sent again after a yes."
  (let ((buffer (current-buffer)))
    (cmacs-lattice-request
     method plist
     (lambda (result error)
       (if (eql (plist-get error :code) cmacs-lattice--needs-confirmation)
           (cmacs-lattice--soon
            (lambda ()
              (when (yes-or-no-p
                     (concat (cmacs-lattice--one-line
                              (plist-get error :message))
                             "  Go on? "))
                (with-current-buffer (if (buffer-live-p buffer) buffer
                                       (current-buffer))
                  ;; some ask more than once, each about something else
                  (cmacs-lattice-prefs--ask
                   method
                   (plist-put (plist-put (copy-sequence plist) :confirmed t)
                              :agreed (1+ (or (plist-get plist :agreed) 0)))
                   text)))))
         (funcall (cmacs-lattice--done text) result error)
         (when (and (null error) (buffer-live-p buffer)
                    (with-current-buffer buffer
                      (derived-mode-p 'cmacs-lattice-page-mode)))
           (with-current-buffer buffer (cmacs-lattice-page--reopen))))))))

;;;; Options

(defun cmacs-lattice-prefs--change (option)
  "Ask for a value of OPTION and set it."
  (let* ((key (cmacs-lattice--get 'key option))
         (value (cmacs-lattice--get 'value option))
         (prompt (format "%s: " key))
         (choices (cmacs-lattice--get 'choices option)))
    (message "%s" (cmacs-lattice--one-line (cmacs-lattice--get 'doc option)))
    (cmacs-lattice-prefs--ask
     "config.set"
     (append
      (list :key key)
      (pcase (cmacs-lattice--get 'type option)
        ("boolean" (list :value (if value "false" "true")))
        ("int" (list :value
                     (number-to-string
                      (read-number (format "%s (%s to %s): " key
                                           (or (cmacs-lattice--get 'min option)
                                               0)
                                           (cmacs-lattice--get 'max option))
                                   value))))
        ("enum" (list :value (completing-read prompt choices nil t nil nil
                                              value)))
        ("string-list"
         (list :values
               (let ((lines (cmacs-lattice-prefs--read-lines key value)))
                 (vconcat lines))))
        (_ (list :value (if choices
                            (completing-read prompt choices nil nil value)
                          (read-string prompt value))))))
     (format "%s is set%s" key
             (if (member "restart" (cmacs-lattice--get 'flags option))
                 "; it counts after lattice is restarted" "")))))

(defun cmacs-lattice-prefs--read-lines (key value)
  "Ask for the list KEY, which is VALUE: change one, delete one, add one."
  (let ((list (copy-sequence value)) (done nil))
    (while (not done)
      (let ((choice (completing-read
                     (format "%s (%d; RET when done): " key (length list))
                     (append (list "done" "+ add") list) nil t nil nil
                     "done")))
        (cond ((equal choice "done") (setq done t))
              ((equal choice "+ add")
               (setq list (append list (list (read-string "Add: ")))))
              (t (let ((new (read-string "Change to (empty: delete): "
                                         choice)))
                   (setq list (if (string-empty-p new) (delete choice list)
                                (cl-substitute new choice list
                                               :test #'equal))))))))
    list))

(defun cmacs-lattice-prefs--draw ()
  "Draw the options."
  (let* ((config (cmacs-lattice-page-get :config))
         (words (cmacs-lattice-page-get :words)))
    (cmacs-lattice-page-heading "Preferences of lattice")
    (when-let* ((path (cmacs-lattice--get 'path config)))
      (cmacs-lattice-page-note (format "Kept in %s, for every lattice window."
                                       (abbreviate-file-name path))))
    (cmacs-lattice-page-button
     (if words (format "Only what has \"%s\" (change)" words)
       "Find an option")
     (let ((buffer (current-buffer)))
       (lambda ()
         (let ((new (read-string "Options with (empty: all): " words)))
           (cmacs-lattice-page-put buffer :words
                                   (unless (string-blank-p new) new))))))
    (dolist (option (cmacs-lattice--get 'options config))
      (let ((key (cmacs-lattice--get 'key option))
            (doc (cmacs-lattice--one-line (cmacs-lattice--get 'doc option)))
            (value (cmacs-lattice--get 'value option))
            (flags (cmacs-lattice--get 'flags option))
            ;; "section" is the first type, so it is left out
            (type (or (cmacs-lattice--get 'type option) "section")))
        (when (or (null words)
                  (string-search (downcase words)
                                 (downcase (concat key " " doc))))
          (if (equal type "section")
              (progn (cmacs-lattice-page-heading
                      (concat (cmacs-lattice--get 'title option) "  (" key
                              ")"))
                     (cmacs-lattice-page-note doc))
            (cmacs-lattice-page-item
             (concat
              (string-pad (cmacs-lattice--get 'title option) 34)
              (propertize
               (truncate-string-to-width
                (cmacs-lattice--one-line
                 (pcase type
                   ("boolean" (if value "yes" "no"))
                   ("string-list" (if value (string-join value ", ") "none"))
                   (_ (if (member value '(nil "")) "none"
                        (format "%s" value)))))
                40 nil nil "…")
               'face (if (cmacs-lattice--get 'set option) 'bold 'default))
              (if (member "security" flags)
                  (propertize "  protects you" 'face 'cmacs-lattice-dim) "")
              (if (member "restart" flags)
                  (propertize "  after a restart" 'face 'cmacs-lattice-dim)
                ""))
             (lambda () (cmacs-lattice-prefs--change option))
             (concat key ": " doc))))))))

(defun cmacs-lattice-preferences (&optional words)
  "Show and change the options of lattice, only those with WORDS if given."
  (interactive)
  (cmacs-lattice-page
   "preferences" #'cmacs-lattice-prefs--draw
   :data (list :words words)
   :open (lambda () (cmacs-lattice-page-ask :config "config.list"))))

;;;; Plugins

(defun cmacs-lattice-prefs--setting (id setting)
  "Ask for a value of SETTING of the plugin ID."
  (let* ((key (cmacs-lattice--get 'key setting))
         (label (cmacs-lattice--one-line (cmacs-lattice--get 'label setting)))
         (now (cmacs-lattice--get 'value setting)))
    (cmacs-lattice-prefs--ask
     "plugins.set"
     (list :id id :key key
           :value (pcase (cmacs-lattice--get 'type setting)
                    ("secret" (or (cmacs-lattice-read-secret
                                   (format "%s (empty: forget it): " label))
                                  ""))
                    ("toggle" (if (equal now "true") "false" "true"))
                    ("choice" (completing-read
                               (format "%s: " label)
                               (cmacs-lattice--get 'choices setting) nil t
                               nil nil now))
                    (_ (read-string (format "%s: " label) now))))
     "Set")))

(defun cmacs-lattice-prefs--plugin (plugin)
  "Insert PLUGIN."
  (let ((id (cmacs-lattice--get 'id plugin))
        (on (cmacs-lattice--get 'enabled plugin))
        (state (cmacs-lattice--get 'state plugin)))
    (cmacs-lattice-page-heading
     (format "%s %s" (cmacs-lattice--one-line (cmacs-lattice--get 'name plugin))
             (cmacs-lattice--one-line (cmacs-lattice--get 'version plugin))))
    (cmacs-lattice-page-note
     (cmacs-lattice--one-line (cmacs-lattice--get 'description plugin)))
    (cmacs-lattice-page-field
     "Turned on" (if on (concat "yes" (if state (format " (%s)" state) ""))
                   "no")
     (lambda () (cmacs-lattice-prefs--ask
                 "plugins.enable" (list :id id :on (if on :false t)))))
    (when-let* ((why (cmacs-lattice--get 'reason plugin)))
      (insert "  " (propertize (cmacs-lattice--one-line why)
                               'face 'cmacs-lattice-warning)
              "\n"))
    (when (cmacs-lattice--get 'unapproved plugin)
      (cmacs-lattice-page-button
       (format "Allow all it asks for: %s"
               (string-join (cmacs-lattice--get 'unapproved plugin) ", "))
       (lambda () (cmacs-lattice-prefs--ask "plugins.approve"
                                            (list :id id)))))
    (dolist (capability (cmacs-lattice--get 'capabilities plugin))
      (let ((name (cmacs-lattice--get 'name capability))
            (granted (cmacs-lattice--get 'granted capability)))
        (cmacs-lattice-page-item
         (format "%s %-16s %s" (if granted "[x]" "[ ]") name
                 (propertize
                  (cmacs-lattice--one-line
                   (concat (cmacs-lattice--get 'description capability)
                           (when-let* ((scope (cmacs-lattice--get
                                               'scope capability)))
                             (format " (%s)" (string-join scope ", ")))))
                  'face 'cmacs-lattice-dim))
         (lambda ()
           (cmacs-lattice-prefs--ask
            "plugins.grant" (list :id id :capability name
                                  :on (if granted :false t)))))))
    (dolist (setting (cmacs-lattice--get 'settings plugin))
      (cmacs-lattice-page-field
       (cmacs-lattice--one-line (cmacs-lattice--get 'label setting))
       (if (equal (cmacs-lattice--get 'type setting) "secret")
           "a secret, never shown"
         (cmacs-lattice--one-line (cmacs-lattice--get 'value setting)))
       (lambda () (cmacs-lattice-prefs--setting id setting))))
    (when-let* ((commands (cmacs-lattice--get 'commands plugin)))
      (cmacs-lattice-page-note
       (concat "Commands: " (mapconcat (lambda (name) (concat "/" name))
                                       commands " "))))))

(defun cmacs-lattice-plugins ()
  "Show the plugins of lattice, what they may do and their settings."
  (interactive)
  (cmacs-lattice-page
   "plugins"
   (lambda ()
     (let ((known (cmacs-lattice-page-get :plugins)))
       (cmacs-lattice-page-heading "Plugins")
       (cmacs-lattice-page-note
        "They run in lattice, and may do only what you allow here.")
       (cmacs-lattice-page-button
        "Load them again" (lambda () (cmacs-lattice-page-do
                                      "plugins.reload" "Loaded")))
       (dolist (warning (cmacs-lattice--get 'warnings known))
         (insert "  " (propertize (cmacs-lattice--one-line warning)
                                  'face 'cmacs-lattice-warning)
                 "\n"))
       (mapc #'cmacs-lattice-prefs--plugin
             (cmacs-lattice--get 'plugins known))))
   :events (list (cons "plugins.changed"
                       (lambda (params)
                         (setq cmacs-lattice-page--data
                               (plist-put cmacs-lattice-page--data :plugins
                                          params)))))
   :open (lambda () (cmacs-lattice-page-ask :plugins "plugins.open"))))

;;;; What plugins open

(defvar cmacs-lattice-prefs--commands nil
  "The commands of the plugins: an alist of name to description.")

(defun cmacs-lattice-prefs--take-plugins (result &rest _)
  "Keep the commands in RESULT."
  (setq cmacs-lattice-prefs--commands
        (mapcar (lambda (command)
                  (cons (cmacs-lattice--get 'name command)
                        (cmacs-lattice--get 'description command)))
                (cmacs-lattice--get 'commands result))))

(defun cmacs-lattice-prefs--preview (picker group position)
  "Return the picture at POSITION in GROUP of PICKER, or nil; ask for it."
  (let* ((buffer (current-buffer)) (key (cons group position))
         (images (cmacs-lattice-page-get :images))
         (image (gethash key images)))
    (cond
     ((consp image) image)
     (image nil)
     ((display-graphic-p)
      (puthash key 'asked images)
      (cmacs-lattice-request
       "picker.preview" (list :id picker :group group :position position)
       (lambda (result _error)
         (when-let* ((kind (cdr (assoc (cmacs-lattice--get 'mimetype result)
                                       cmacs-lattice-chat--image-types)))
                     ((image-type-available-p kind))
                     (data (cmacs-lattice--get 'data result))
                     ((buffer-live-p buffer)))
           (let ((picture (create-image (base64-decode-string data) kind t
                                        :max-width 160 :max-height 120)))
             (puthash key picture images)
             (when (image-multi-frame-p picture)
               (image-animate picture nil t))
             (cmacs-lattice-page--later buffer)))))
      nil))))

(defun cmacs-lattice-prefs--draw-card (picker group item position)
  "Draw ITEM at POSITION in GROUP of PICKER: something to act on.
A film to ask for, say.  Nothing of it is sent to the room."
  (let ((image (and (cmacs-lattice--get 'preview item)
                    (cmacs-lattice-prefs--preview picker group position)))
        (note (if (cmacs-lattice--get 'busy item) "Asking…"
                (cmacs-lattice--get 'note item)))
        (detail (cmacs-lattice--get 'detail item)))
    (cmacs-lattice-page-heading
     (concat (if image (concat (propertize "x" 'display image) " ") "")
             (cmacs-lattice--one-line (cmacs-lattice--get 'title item))))
    (when (and note (not (equal note "")))
      (cmacs-lattice-page-note (cmacs-lattice--one-line note)))
    (when (and detail (not (equal detail "")))
      (cmacs-lattice-page-note (cmacs-lattice--one-line detail)))
    (unless (cmacs-lattice--get 'busy item)
      (dolist (name (cmacs-lattice--get 'actions item))
        (cmacs-lattice-page-button
         (cmacs-lattice--one-line name)
         (lambda ()
           ;; By its name: the card may have changed since it was drawn.
           (cmacs-lattice-request
            "picker.act"
            (list :id picker :group group :position position :name name)
            (lambda (_result error)
              (when error
                (message "lattice: %s" (plist-get error :message)))))))))))

(defun cmacs-lattice-prefs--draw-picker ()
  "Draw the picker of this page."
  (let* ((picker (cmacs-lattice-page-get :picker))
         (id (cmacs-lattice--get 'id picker)))
    (cmacs-lattice-page-heading (cmacs-lattice--one-line
                                 (cmacs-lattice--get 'title picker)))
    (unless (seq-some (lambda (group)
                        (seq-some (lambda (item) (cmacs-lattice--get 'card item))
                                  (cmacs-lattice--get 'items group)))
                      (cmacs-lattice--get 'groups picker))
      (cmacs-lattice-page-note "RET sends one to the room."))
    (dolist (group (cmacs-lattice--get 'groups picker))
      (let ((name (cmacs-lattice--get 'name group)))
        (cmacs-lattice-page-heading (cmacs-lattice--one-line name))
        (when-let* ((status (cmacs-lattice--get 'status group)))
          (cmacs-lattice-page-note (cmacs-lattice--one-line status)))
        (seq-do-indexed
         (lambda (item position)
           (if (cmacs-lattice--get 'card item)
               (cmacs-lattice-prefs--draw-card id name item position)
             (let ((image (cmacs-lattice-prefs--preview id name position)))
               (cmacs-lattice-page-item
                (concat (if image (concat (propertize "x" 'display image) " ")
                          "")
                        (cmacs-lattice--one-line
                         (cmacs-lattice--get 'title item)))
                (lambda ()
                  (let ((buffer (current-buffer)))
                    (cmacs-lattice-request
                     "picker.choose"
                     (list :id id :group name :position position)
                     (lambda (_result error)
                       (if error (message "lattice: %s"
                                          (plist-get error :message))
                         (when (buffer-live-p buffer)
                           (kill-buffer buffer)))))))))))
         (cmacs-lattice--get 'items group))
        (cond ((cmacs-lattice--get 'loading group)
               (cmacs-lattice-page-note "Loading…"))
              ((cmacs-lattice--get 'more group)
               (cmacs-lattice-page-button
                "More" (lambda ()
                         (cmacs-lattice-request
                          "picker.more" (list :id id :group name))))))))))

(defun cmacs-lattice-prefs--open-picker (picker)
  "Show PICKER, which a plugin's command opened."
  (let ((id (cmacs-lattice--get 'id picker)))
    (with-current-buffer
        (cmacs-lattice-page
         "picker" #'cmacs-lattice-prefs--draw-picker
         :data (list :picker picker
                     :images (make-hash-table :test #'equal))
         :show #'pop-to-buffer)
      (add-hook 'kill-buffer-hook
                (lambda ()
                  (when (cmacs-lattice-connected-p)
                    (cmacs-lattice-request "picker.close" (list :id id)
                                           #'ignore)))
                nil t))))

(defun cmacs-lattice-prefs--on-event (method params)
  "Take METHOD, something a plugin did, with PARAMS."
  (pcase method
    ("plugins.changed" (cmacs-lattice-prefs--take-plugins params))
    ("plugins.show"
     (cmacs-lattice--soon
      (lambda ()
        (cmacs-lattice-page
         "plugin"
         (lambda ()
           (cmacs-lattice-page-heading
            (cmacs-lattice--one-line (cmacs-lattice--get 'title params)))
           (insert (cmacs-lattice-chat--clean
                    (cmacs-lattice--get 'text params))
                   "\n"))
         :show #'pop-to-buffer))))
    ("picker.changed"
     (let* ((picker (cmacs-lattice--get 'picker params))
            (buffer (get-buffer "*lattice picker*"))
            (shown (and buffer (plist-get (buffer-local-value
                                           'cmacs-lattice-page--data buffer)
                                          :picker))))
       (cond
        ((equal (cmacs-lattice--get 'id shown) (cmacs-lattice--get 'id picker))
         (if (cmacs-lattice--get 'closed picker) (kill-buffer buffer)
           (cmacs-lattice-page-put buffer :picker picker)))
        ((not (cmacs-lattice--get 'closed picker))
         (cmacs-lattice--soon #'cmacs-lattice-prefs--open-picker
                              picker)))))))

(defun cmacs-lattice-prefs--on-change (what)
  "Ask for the plugins' commands when WHAT is a new connection."
  (when (and (eq what 'connection) (cmacs-lattice-connected-p))
    (cmacs-lattice-request "plugins.open" nil
                           #'cmacs-lattice-prefs--take-plugins)))

(add-hook 'cmacs-lattice-event-functions #'cmacs-lattice-prefs--on-event)
(add-hook 'cmacs-lattice-changed-functions #'cmacs-lattice-prefs--on-change)

(provide 'cmacs-lattice-prefs)
;;; cmacs-lattice-prefs.el ends here
