;;; cmacs-clawtilla-routine-builder.el --- Building a routine that runs when something is true  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; A conditional routine is a tree of checks -- a command that succeeds, a
;; file that changed, a page that answers -- and what to wake an agent for
;; when the tree holds.  This is the builder: a form over a tree, or the
;; same thing as YAML.
;;
;; The tree is clawtilla's: which checks exist, which fields each has, what
;; a value means and whether the whole is sound are asked of its condition
;; model.  This buffer holds the `when' as JSON text and hands it back with
;; each change, so nothing has to be released when the buffer is killed.
;;
;; The model writes every field of a routine each time, the ones a
;; conditional routine does not use included, and an empty one clears what
;; was there.  So everything the daemon sent is kept in the form, shown or
;; not, and goes back as it came.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(declare-function cmacs-clawtilla-section--draw "cmacs-clawtilla-section")
(declare-function cmacs-clawtilla-section--load "cmacs-clawtilla-section")
(defvar cmacs-clawtilla-section--reply)
(defvar cmacs-clawtilla-section--rows)
(defvar cmacs-clawtilla-section--page)
(defvar cmacs-clawtilla-section--agent)

(require 'transient)

(declare-function yaml-ts-mode "yaml-ts-mode")
(declare-function treesit-ready-p "treesit")

(defvar-local cmacs-clawtilla-routine-builder--creating nil)
(defvar-local cmacs-clawtilla-routine-builder--form nil
  "The routine's own fields, an alist of symbol to value.")
(defvar-local cmacs-clawtilla-routine-builder--when nil
  "The condition, as the JSON text the model last wrote.")
(defvar-local cmacs-clawtilla-routine-builder--rows nil)
(defvar-local cmacs-clawtilla-routine-builder--error nil)
(defvar-local cmacs-clawtilla-routine-builder--test nil)
(defvar-local cmacs-clawtilla-routine-builder--history nil)
(defvar-local cmacs-clawtilla-routine-builder--busy nil
  "Non-nil while a test is out: one leaf can take as long as its timeout.")

(defconst cmacs-clawtilla-routine-builder-fields
  '((id . text) (agent . agent) (description . text) (instructions . text)
    (every . text) (fire . fire) (cooldown . text) (expires . text)
    (model . text) (directory . text)
    (max_runs . int) (max_failures . int) (error_limit . int)
    (enabled . bool) (once . bool) (read_only . bool) (proactive . bool)
    (locked . bool) (catch_up . bool) (worktree . bool))
  "The routine's fields the form offers, and how each is read.")

(defconst cmacs-clawtilla-routine-builder--carried
  '(schedule at weekday cron jitter)
  "The form's fields that are not shown, and go back as they came.")

(defconst cmacs-clawtilla-routine-builder--wire
  '((max_runs . max_runs_per_day) (max_failures . max_start_failures)
    (jitter . jitter_seconds))
  "The form fields the daemon calls something else.")


;;;; The tree.

(defun cmacs-clawtilla-routine-builder--ask (&rest args)
  "Ask the model about the tree with ARGS, and adopt what it answers."
  (let* ((text (apply #'cmacs-clawtilla-ask "condition"
                      :when (if cmacs-clawtilla-routine-builder--when
                                (cons :json cmacs-clawtilla-routine-builder--when)
                              nil)
                      :message cmacs-clawtilla-routine-builder--error
                      args))
         (data (cmacs-clawtilla--parse text)))
    (setq cmacs-clawtilla-routine-builder--when
          (cmacs-clawtilla-member-json text 'when))
    (setq cmacs-clawtilla-routine-builder--rows (alist-get 'rows data))
    (when (alist-get 'refused data)
      (message "clawtilla: %s" (alist-get 'refused data)))
    data))

(defun cmacs-clawtilla-routine-builder--row ()
  "Return the check at point, or signal."
  (let ((section (cmacs-clawtilla-section-at-point)))
    (pcase (plist-get section :type)
      ('cond-row (plist-get section :value))
      ('cond-field (car (plist-get section :value)))
      (_ (user-error "No check at point")))))

(defun cmacs-clawtilla-routine-builder--change (op &rest args)
  "Apply OP to the check at point with ARGS, and redraw."
  (let ((row (cmacs-clawtilla-routine-builder--row)))
    (setq cmacs-clawtilla-routine-builder--error nil)
    (apply #'cmacs-clawtilla-routine-builder--ask
           :op op :path (alist-get 'path row) args)
    (cmacs-clawtilla-routine-builder--draw)))

(defun cmacs-clawtilla-routine-builder-add ()
  "Add a check inside the group at point, or beside the check at point."
  (interactive)
  (let ((row (cmacs-clawtilla-routine-builder--row)))
    (cond ((eq t (alist-get 'group row))
           (cmacs-clawtilla-routine-builder--change "add"))
          ;; A lone check becomes the first of several.
          ((string-empty-p (alist-get 'path row))
           (cmacs-clawtilla-routine-builder--change "alongside"))
          (t (cmacs-clawtilla-routine-builder--add-beside row)))))

(defun cmacs-clawtilla-routine-builder--add-beside (row)
  "Add a check to the group that holds ROW."
  (setq cmacs-clawtilla-routine-builder--error nil)
  (cmacs-clawtilla-routine-builder--ask
   :op "add"
   :path (string-join (butlast (split-string (alist-get 'path row) "\\."))
                      "."))
  (cmacs-clawtilla-routine-builder--draw))

(defun cmacs-clawtilla-routine-builder-remove ()
  "Remove the check at point."
  (interactive)
  (cmacs-clawtilla-routine-builder--change "remove"))

(defun cmacs-clawtilla-routine-builder-not ()
  "Turn the check at point over: true when it was false, and back."
  (interactive)
  (cmacs-clawtilla-routine-builder--change "not"))

(defun cmacs-clawtilla-routine-builder-shape ()
  "Change what kind of check the one at point is."
  (interactive)
  (let* ((choices (mapcar (lambda (shape)
                            (cons (alist-get 'label shape)
                                  (alist-get 'nick shape)))
                          (cmacs-clawtilla-ask-parsed "condition-shapes")))
         (pick (completing-read "Check: " choices nil t)))
    (cmacs-clawtilla-routine-builder--change
     "shape" :shape (cdr (assoc pick choices)))))

(defun cmacs-clawtilla-routine-builder-for (n)
  "Ask that the check at point hold N times running."
  (interactive (list (read-number "Hold for how many checks? " 1)))
  (cmacs-clawtilla-routine-builder--change "for" :for (truncate n)))

(defun cmacs-clawtilla-routine-builder--read-field (field)
  "Read a value for FIELD of a check."
  (let ((prompt (format "%s%s: " (alist-get 'label field)
                        (let ((hint (alist-get 'hint field)))
                          (if (or (null hint) (string-empty-p hint)) ""
                            (format " (%s)" hint)))))
        (now (or (alist-get 'text field) "")))
    (pcase (alist-get 'kind field)
      ("choice" (completing-read
                 prompt (split-string (or (alist-get 'choices field) "")
                                      "[,|]" t "[ \t]+")
                 nil nil now))
      ("tristate" (completing-read prompt '("" "true" "false") nil t now))
      ("lines" (cmacs-clawtilla-routine-builder--read-lines prompt now))
      (_ (read-string prompt now)))))

(defun cmacs-clawtilla-routine-builder--read-lines (prompt now)
  "Read several lines with PROMPT, starting from NOW.
Separated by a `;' while typed, because a minibuffer is one line."
  (string-join (split-string (read-string (concat prompt "(; between) ")
                                          (string-replace "\n" "; " now))
                             ";" t "[ \t\n]+")
               "\n"))


;;;; The routine's own fields.

(defun cmacs-clawtilla-routine-builder--get (field)
  "Return FIELD of the form."
  (alist-get field cmacs-clawtilla-routine-builder--form))

(defun cmacs-clawtilla-routine-builder--read (field kind)
  "Read FIELD, of KIND."
  (let ((now (cmacs-clawtilla-routine-builder--get field)))
    (pcase kind
      ('bool (if (y-or-n-p (format "%s? " field)) t :false))
      ('int (let ((text (read-string (format "%s (empty for none): " field)
                                     (and (numberp now) (> now -1)
                                          (number-to-string now)))))
              (if (string-empty-p text) -1 (string-to-number text))))
      ('agent (cmacs-clawtilla-read-agent "Agent: " cmacs-clawtilla-connection))
      ('fire (completing-read "Wake it: " '("on_change" "while_true") nil t))
      (_ (read-string (format "%s: " field) (and (stringp now) now))))))

(defun cmacs-clawtilla-routine-builder-edit ()
  "Change the field or the check at point."
  (interactive)
  (let ((section (cmacs-clawtilla-section-at-point)))
    (pcase (plist-get section :type)
      ('form-field
       (let ((field (plist-get section :value)))
         (when (and (eq field 'id)
                    (not cmacs-clawtilla-routine-builder--creating))
           (user-error "A routine's id is what everything refers to it by"))
         (setf (alist-get field cmacs-clawtilla-routine-builder--form)
               (cmacs-clawtilla-routine-builder--read
                field (alist-get field
                                 cmacs-clawtilla-routine-builder-fields)))
         (cmacs-clawtilla-routine-builder--draw)))
      ('cond-field
       (let ((field (cdr (plist-get section :value))))
         (cmacs-clawtilla-routine-builder--change
          "field" :field (alist-get 'name field)
          :text (cmacs-clawtilla-routine-builder--read-field field))))
      ('cond-row (cmacs-clawtilla-routine-builder-shape))
      (_ (user-error "Nothing to change here")))))

(defun cmacs-clawtilla-routine-builder--form-json ()
  "Return the form as the JSON object text the model takes."
  (json-serialize
   (cons (cons 'creating (if cmacs-clawtilla-routine-builder--creating
                             t :false))
         (mapcar (lambda (pair)
                   (cons (car pair)
                         (pcase (cdr pair)
                           ('nil "")
                           ;; The one number the model takes as text.
                           ((and (pred numberp) n (guard (eq (car pair) 'jitter)))
                            (number-to-string n))
                           (value value))))
                 (seq-filter (lambda (pair)
                               (or (assq (car pair)
                                         cmacs-clawtilla-routine-builder-fields)
                                   (memq (car pair)
                                         cmacs-clawtilla-routine-builder--carried)))
                             cmacs-clawtilla-routine-builder--form)))))

(defun cmacs-clawtilla-routine-builder--payload ()
  "Return (PAYLOAD-TEXT ERROR YAML) for the routine as it stands."
  (let* ((text (cmacs-clawtilla-ask
                "condition-payload"
                :form (cons :json (cmacs-clawtilla-routine-builder--form-json))
                :when (cons :json cmacs-clawtilla-routine-builder--when)))
         (data (cmacs-clawtilla--parse text)))
    (list (cmacs-clawtilla-member-json text 'payload)
          (alist-get 'error data) (alist-get 'yaml data))))


;;;; Drawing.

(defun cmacs-clawtilla-routine-builder--show-value (field)
  "Return what the form shows for FIELD."
  (pcase (cmacs-clawtilla-routine-builder--get field)
    ('t "yes") (:false "no") ('nil "") (-1 "")
    ((and (pred numberp) n) (number-to-string n))
    (value (string-replace "\n" " ⏎ " (format "%s" value)))))

(defun cmacs-clawtilla-routine-builder--draw ()
  "Redraw the builder."
  (cmacs-clawtilla-ui-preserving
    (insert (propertize (if cmacs-clawtilla-routine-builder--creating
                            "A routine that runs when something is true"
                          (format "Routine %s"
                                  (cmacs-clawtilla-routine-builder--get 'id)))
                        'face 'cmacs-clawtilla-heading)
            (if cmacs-clawtilla-routine-builder--busy
                (concat "  " (propertize "testing…" 'face 'cmacs-clawtilla-busy))
              "")
            "\n")
    (when cmacs-clawtilla-routine-builder--error
      (insert "  " (propertize cmacs-clawtilla-routine-builder--error
                               'face 'cmacs-clawtilla-error)
              "\n"))
    (insert "\n")
    (dolist (field cmacs-clawtilla-routine-builder-fields)
      (cmacs-clawtilla-insert-section
       :type 'form-field :value (car field) :level 1 :foldable nil
       :heading (concat (cmacs-clawtilla-dim (format "%-14s" (car field)))
                        " " (cmacs-clawtilla-routine-builder--show-value
                             (car field)))))
    (insert "\n  " (propertize "Wake it when" 'face 'cmacs-clawtilla-team)
            "  " (cmacs-clawtilla-dim "RET changes · a adds · x removes · m not")
            "\n")
    (dolist (row cmacs-clawtilla-routine-builder--rows)
      (cmacs-clawtilla-routine-builder--draw-row row))
    (when cmacs-clawtilla-routine-builder--test
      (insert "\n  " (propertize "Tested just now" 'face 'cmacs-clawtilla-team)
              "\n")
      (dolist (line (split-string cmacs-clawtilla-routine-builder--test "\n" t))
        (insert "    " line "\n")))
    (when cmacs-clawtilla-routine-builder--history
      (insert "\n  " (propertize "Checks so far" 'face 'cmacs-clawtilla-team)
              "\n")
      (dolist (line (split-string cmacs-clawtilla-routine-builder--history
                                  "\n" t))
        (insert "    " (cmacs-clawtilla-dim line) "\n")))
    (insert "\n  " (cmacs-clawtilla-dim
                    "s saves · r tests it now, waking nobody · y as YAML · ? more")
            "\n")))

(defun cmacs-clawtilla-routine-builder--draw-row (row)
  "Draw the check ROW and its fields."
  (let ((indent (make-string (* 2 (or (alist-get 'depth row) 0)) ?\s)))
    (cmacs-clawtilla-insert-section
     :type 'cond-row :value row :level 2 :foldable nil
     :heading (concat indent
                      (propertize (or (alist-get 'label row) "?")
                                  'face 'cmacs-clawtilla-agent)
                      (if (> (or (alist-get 'for row) 1) 1)
                          (cmacs-clawtilla-dim
                           (format "  for %d checks" (alist-get 'for row)))
                        "")
                      (if (alist-get 'error row)
                          (concat "  " (propertize (alist-get 'error row) 'face
                                                   'cmacs-clawtilla-error))
                        "")))
    (dolist (field (alist-get 'fields row))
      (cmacs-clawtilla-insert-section
       :type 'cond-field :value (cons row field) :level 3 :foldable nil
       :heading (concat indent
                        (cmacs-clawtilla-dim
                         (format "%-12s" (alist-get 'label field)))
                        " " (string-replace "\n" " ⏎ "
                                            (or (alist-get 'text field) "")))))))


;;;; Saving, testing, history.

(defun cmacs-clawtilla-routine-builder--request (kind json callback)
  "Send KIND with the payload text JSON and call CALLBACK with (DATA TEXT ERR)."
  (cmacs-clawtilla-request-both
   cmacs-clawtilla-connection kind
   ;; The model's own payload goes back as it was written: faithful in,
   ;; faithful out, so false and null stay what they are.
   (cmacs-clawtilla-routine-builder--faithful-payload json)
   callback))

(defun cmacs-clawtilla-routine-builder--faithful-payload (json)
  "Return JSON parsed so `cmacs-clawtilla-request' encodes it unchanged."
  (json-parse-string json :object-type 'alist :array-type 'array
                     :null-object :null :false-object :false))

(defun cmacs-clawtilla-routine-builder-save ()
  "Save the routine.  A refusal is shown on the row it names."
  (interactive)
  (pcase-let ((`(,payload ,error ,_) (cmacs-clawtilla-routine-builder--payload))
              (buffer (current-buffer)))
    (if (or error (null payload))
        (cmacs-clawtilla-routine-builder--refuse (or error "Not ready"))
      (cmacs-clawtilla-routine-builder--request
       (if cmacs-clawtilla-routine-builder--creating
           "routine.add" "routine.update")
       payload
       (lambda (_data _text err)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (if err
                 (cmacs-clawtilla-routine-builder--refuse err)
               (setq cmacs-clawtilla-routine-builder--creating nil)
               (setq cmacs-clawtilla-routine-builder--error nil)
               (message "clawtilla: saved %s"
                        (cmacs-clawtilla-routine-builder--get 'id))
               (cmacs-clawtilla-routine-builder--load)))))))))

(defun cmacs-clawtilla-routine-builder--refuse (message)
  "Show MESSAGE, on the row it names if it names one."
  (setq cmacs-clawtilla-routine-builder--error message)
  (cmacs-clawtilla-routine-builder--ask)
  (cmacs-clawtilla-routine-builder--draw)
  (message "clawtilla: %s" message))

(defun cmacs-clawtilla-routine-builder-test ()
  "Evaluate the condition once, now.  Nobody is woken.
A check that runs a command runs it, on the agent's own computer."
  (interactive)
  (when cmacs-clawtilla-routine-builder--busy
    (user-error "A test is already out"))
  (let ((buffer (current-buffer))
        (agent (or (cmacs-clawtilla-routine-builder--get 'agent)
                   (user-error "Say which agent's routine it is first"))))
    (setq cmacs-clawtilla-routine-builder--busy t)
    (cmacs-clawtilla-routine-builder--draw)
    (cmacs-clawtilla-request-both
     cmacs-clawtilla-connection "routine.test"
     (append (list (cons 'agent agent)
                   (cons 'when (cmacs-clawtilla-routine-builder--faithful-payload
                                cmacs-clawtilla-routine-builder--when)))
             (unless cmacs-clawtilla-routine-builder--creating
               (list (cons 'id (cmacs-clawtilla-routine-builder--get 'id)))))
     (lambda (_data text err)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (setq cmacs-clawtilla-routine-builder--busy nil)
           (if err
               (cmacs-clawtilla-routine-builder--refuse err)
             (setq cmacs-clawtilla-routine-builder--test
                   (cmacs-clawtilla-ask "condition-test"
                                        :reply (cons :json text)))
             (cmacs-clawtilla-routine-builder--draw))))))))

(defun cmacs-clawtilla-routine-builder--adopt (document)
  "Take DOCUMENT, the JSON text of a routine, into the form and the tree."
  (let ((data (json-parse-string document :object-type 'alist
                                 :null-object nil :false-object :false)))
    (dolist (name (append (mapcar #'car cmacs-clawtilla-routine-builder-fields)
                          cmacs-clawtilla-routine-builder--carried))
      (let* ((wire (alist-get name cmacs-clawtilla-routine-builder--wire name))
             (cell (or (assq name data) (assq wire data))))
        (when cell
          (setf (alist-get name cmacs-clawtilla-routine-builder--form)
                (cdr cell)))))
    (setq cmacs-clawtilla-routine-builder--when
          (cmacs-clawtilla-member-json document 'when))
    (cmacs-clawtilla-routine-builder--ask)))

(defun cmacs-clawtilla-routine-builder--load ()
  "Fetch the routine this buffer edits, and its checks."
  (let ((buffer (current-buffer))
        (id (cmacs-clawtilla-routine-builder--get 'id)))
    (cmacs-clawtilla-request-both
     cmacs-clawtilla-connection "routine.list" nil
     (lambda (data text err)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (let ((index (and (not err)
                             (seq-position
                              (cmacs-clawtilla-get data 'routines) id
                              (lambda (row id)
                                (equal (alist-get 'id row) id))))))
             (if (null index)
                 (message "clawtilla: %s" (or err "there is no such routine"))
               (cmacs-clawtilla-routine-builder--adopt
                (cmacs-clawtilla-faithful-text
                 (cmacs-clawtilla-faithful-get
                  (cmacs-clawtilla-faithful text) 'routines index)))
               (cmacs-clawtilla-routine-builder--draw)))))))
    (cmacs-clawtilla-request-raw
     cmacs-clawtilla-connection "routine.history"
     (list (cons 'id id) (cons 'limit 20))
     (lambda (text err)
       (when (and (null err) (buffer-live-p buffer))
         (with-current-buffer buffer
           (setq cmacs-clawtilla-routine-builder--history
                 (alist-get 'lines
                            (cmacs-clawtilla-ask-parsed
                             "condition-history" :reply (cons :json text)
                             :routine id)))
           (cmacs-clawtilla-routine-builder--draw)))))))


;;;; As YAML.

(defvar-local cmacs-clawtilla-routine-builder--origin nil)

(defvar cmacs-clawtilla-routine-yaml-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'cmacs-clawtilla-routine-builder-from-yaml)
    (define-key map (kbd "C-c C-k") #'quit-window)
    map)
  "Keymap for `cmacs-clawtilla-routine-yaml-mode'.")

(define-minor-mode cmacs-clawtilla-routine-yaml-mode
  "Edit a routine as YAML.
\\{cmacs-clawtilla-routine-yaml-mode-map}"
  :group 'cmacs-clawtilla
  (setq header-line-format
        "C-c C-c takes this back into the builder, C-c C-k gives up."))

(defun cmacs-clawtilla-routine-builder-yaml ()
  "Edit the routine as YAML, and take it back with \\`C-c C-c'."
  (interactive)
  (pcase-let ((`(,_ ,error ,yaml) (cmacs-clawtilla-routine-builder--payload))
              (origin (current-buffer)))
    (if (null yaml)
        (cmacs-clawtilla-routine-builder--refuse
         (or error "That routine is not ready to write as YAML"))
      (with-current-buffer (get-buffer-create "*clawtilla routine YAML*")
        (erase-buffer)
        (insert yaml)
        (goto-char (point-min))
        (if (and (fboundp 'yaml-ts-mode) (treesit-ready-p 'yaml t))
            (yaml-ts-mode)
          (text-mode))
        (cmacs-clawtilla-routine-yaml-mode 1)
        (setq cmacs-clawtilla-routine-builder--origin origin)
        (pop-to-buffer (current-buffer))))))

(defun cmacs-clawtilla-routine-builder-from-yaml ()
  "Take this YAML back into the builder it came from."
  (interactive)
  (let* ((text (cmacs-clawtilla-ask
                "condition-from-yaml"
                :yaml (buffer-substring-no-properties (point-min) (point-max))))
         (data (cmacs-clawtilla--parse text))
         (document (cmacs-clawtilla-member-json text 'document))
         (origin cmacs-clawtilla-routine-builder--origin))
    (cond
     ((alist-get 'error data) (user-error "%s" (alist-get 'error data)))
     ((not (buffer-live-p origin)) (user-error "Its builder is gone"))
     (t (with-current-buffer origin
          (cmacs-clawtilla-routine-builder--adopt document)
          (cmacs-clawtilla-routine-builder--draw))
        (quit-window t)
        (pop-to-buffer origin)))))


;;;; The mode.

(transient-define-prefix cmacs-clawtilla-routine-builder-menu ()
  "What the routine builder can do."
  ["Check at point"
   [("RET" "change it" cmacs-clawtilla-routine-builder-edit)
    ("c" "what kind" cmacs-clawtilla-routine-builder-shape)
    ("a" "add one" cmacs-clawtilla-routine-builder-add)]
   [("m" "not" cmacs-clawtilla-routine-builder-not)
    ("z" "hold for several checks" cmacs-clawtilla-routine-builder-for)
    ("x" "remove it" cmacs-clawtilla-routine-builder-remove)]]
  ["Routine"
   [("s" "save" cmacs-clawtilla-routine-builder-save)
    ("r" "test it now" cmacs-clawtilla-routine-builder-test)
    ("y" "as YAML" cmacs-clawtilla-routine-builder-yaml)
    ("q" "quit" quit-window)]])

(defvar cmacs-clawtilla-routine-builder-mode-map
  (let ((map (make-sparse-keymap)))
    (cmacs-clawtilla-define-common-keys map)
    (define-key map (kbd "RET") #'cmacs-clawtilla-routine-builder-edit)
    (define-key map (kbd "a") #'cmacs-clawtilla-routine-builder-add)
    (define-key map (kbd "c") #'cmacs-clawtilla-routine-builder-shape)
    (define-key map (kbd "m") #'cmacs-clawtilla-routine-builder-not)
    (define-key map (kbd "z") #'cmacs-clawtilla-routine-builder-for)
    (define-key map (kbd "x") #'cmacs-clawtilla-routine-builder-remove)
    (define-key map (kbd "s") #'cmacs-clawtilla-routine-builder-save)
    (define-key map (kbd "r") #'cmacs-clawtilla-routine-builder-test)
    (define-key map (kbd "y") #'cmacs-clawtilla-routine-builder-yaml)
    (define-key map (kbd "?") #'cmacs-clawtilla-routine-builder-menu)
    map)
  "Keymap for `cmacs-clawtilla-routine-builder-mode'.")

(define-derived-mode cmacs-clawtilla-routine-builder-mode special-mode
  "Clawtilla-Routine"
  "Major mode for building a conditional routine."
  :group 'cmacs-clawtilla
  (setq-local cmacs-clawtilla-refresh-function
              (lambda ()
                (unless cmacs-clawtilla-routine-builder--creating
                  (cmacs-clawtilla-routine-builder--load))))
  (setq-local truncate-lines t))

;;;###autoload
(defun cmacs-clawtilla-routine-builder (id &optional conn)
  "Build the conditional routine ID on CONN; with ID nil, a new one."
  (interactive (list nil))
  (let* ((conn (or conn (cmacs-clawtilla-current)))
         (buffer (get-buffer-create
                  (format "*clawtilla routine: %s*" (or id "new")))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'cmacs-clawtilla-routine-builder-mode)
        (cmacs-clawtilla-routine-builder-mode))
      (setq-local cmacs-clawtilla-connection conn)
      (setq cmacs-clawtilla-routine-builder--creating (null id)
            cmacs-clawtilla-routine-builder--error nil
            cmacs-clawtilla-routine-builder--test nil
            cmacs-clawtilla-routine-builder--form
            (list (cons 'id id) (cons 'enabled t) (cons 'every "10m")
                  (cons 'fire "on_change") (cons 'max_failures 3))
            cmacs-clawtilla-routine-builder--when nil)
      (cmacs-clawtilla-routine-builder--ask)
      (cmacs-clawtilla-routine-builder--draw)
      (when id (cmacs-clawtilla-routine-builder--load)))
    (cmacs-clawtilla-display buffer)))

;; Mandatory for any single-key cmacs mode.
(cmacs-clawtilla-setup-evil cmacs-clawtilla-routine-builder-mode-map
                            'cmacs-clawtilla-routine-builder-mode)

(provide 'cmacs-clawtilla-routine-builder)

;;; cmacs-clawtilla-routine-builder.el ends here
