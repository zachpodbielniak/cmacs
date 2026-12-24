;;; cmacs-clawtilla-federation.el --- Fleets linked with this one  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;; This file is part of CMacs.

;;; Commentary:

;; A fleet can be linked with another -- yours on another machine, or a
;; colleague's -- and then their agents can be written to from here, as far
;; as the grant their owner gave allows.  This file is the settings page
;; that makes and unmakes those links, and the part of the fleet buffer
;; that lists them.
;;
;; What a tier means, how a link's health is worded, which filters are
;; worth offering: all of it is asked of libclawt (clawt-fed-view.h).
;;
;; An invite is a one-use secret.  It is copied to the kill ring because
;; you asked for it, shown in a buffer that is never saved, and not logged.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-clawtilla)
(require 'cmacs-clawtilla-ui)
(require 'cmacs-clawtilla-page)

(declare-function cmacs-clawtilla-chat "cmacs-clawtilla-chat")
(declare-function json-pretty-print-buffer "json")

;;;; Choices.

(defun cmacs-clawtilla-federation-read-tier (prompt &optional default)
  "Read a tier with PROMPT, the library's summary of each beside it."
  (let* ((tiers (cmacs-clawtilla-ask-parsed "fed-tiers"))
         (choices (mapcar (lambda (tier)
                            (cons (alist-get 'label tier) tier))
                          tiers))
         (completion-extra-properties
          (list :annotation-function
                (lambda (label)
                  (concat "  " (alist-get 'summary
                                          (cdr (assoc label choices)))))))
         (initial (car (seq-find (lambda (choice)
                                   (equal (alist-get 'nick (cdr choice))
                                          default))
                                 choices))))
    (alist-get 'nick
               (cdr (assoc (completing-read prompt choices nil t nil nil initial)
                           choices)))))

(defun cmacs-clawtilla-federation--peer ()
  "Return the linked fleet at point."
  (let ((peer (cmacs-clawtilla-page-row 'fed-peer)))
    (if (consp peer) peer (user-error "No linked fleet at point"))))

(defun cmacs-clawtilla-federation--alias ()
  "Return the alias of the linked fleet at point."
  (alist-get 'alias (cmacs-clawtilla-federation--peer)))


;;;; Drawing the page.

(defun cmacs-clawtilla-federation--draw-status ()
  "Draw who this fleet is and how it is reached."
  (let ((status (cmacs-clawtilla-page-data 'status)))
    (insert "  " (propertize (or (alist-get 'name status) "This fleet")
                             'face 'cmacs-clawtilla-team)
            "  " (cmacs-clawtilla-dim
                  (if (eq t (alist-get 'enabled status))
                      (or (alist-get 'endpoint status) "no address")
                    "federation is off"))
            "\n")
    (dolist (line (list (and (alist-get 'safety_words status)
                             (format "safety words: %s"
                                     (alist-get 'safety_words status)))
                        (and (alist-get 'fleet_id status)
                             (format "fleet id: %s"
                                     (alist-get 'fleet_id status)))
                        (and (not (member (alist-get 'owner status) '(nil "")))
                             (format "owner: %s" (alist-get 'owner status)))
                        (alist-get 'hint status)))
      (when line (insert "      " (cmacs-clawtilla-dim line) "\n")))
    ;; The old way of linking still works and is on its way out; said
    ;; where the new one is, with the daemon's own advice.
    (when-let* ((old (alist-get 'deprecated status)))
      (insert "      " (propertize (format "%s" old)
                                   'face 'cmacs-clawtilla-busy)
              "\n"))
    (insert "\n")))

(defun cmacs-clawtilla-federation--draw-peer (index peer)
  "Draw the linked fleet PEER, the INDEXth of `federation.peer.list'."
  (let* ((text (cmacs-clawtilla-page-member-text 'peers 'peers index))
         (view (cmacs-clawtilla-ask-parsed "fed-peer" :peer (cons :json text))))
    (cmacs-clawtilla-page-insert-row
     'fed-peer peer
     (concat (propertize (or (alist-get 'glyph view) "?")
                         'face (cmacs-clawtilla-page-tone-face
                                (alist-get 'tone view)))
             " " (propertize (or (alist-get 'title view)
                                 (alist-get 'alias peer) "?")
                             'face 'cmacs-clawtilla-team)
             "  " (propertize (or (alist-get 'tier_label peer)
                                  (alist-get 'tier peer) "")
                              'face (cmacs-clawtilla-page-tone-face
                                     (alist-get 'tier_tone peer)))
             (if (alist-get 'spark view)
                 (concat "  " (cmacs-clawtilla-dim (alist-get 'spark view)))
               "")
             (if (eq t (alist-get 'muted peer))
                 (concat "  " (cmacs-clawtilla-dim "muted")) "")
             (if (eq t (alist-get 'hidden peer))
                 (concat "  " (cmacs-clawtilla-dim "hidden")) ""))
     (alist-get 'summary view)
     (alist-get 'weather view))))

(defun cmacs-clawtilla-federation--draw ()
  "Draw the Federation page."
  (cmacs-clawtilla-federation--draw-status)
  (let ((peers (cmacs-clawtilla-page-data 'peers 'peers))
        (invites (cmacs-clawtilla-page-data 'peers 'invites))
        (rules (cmacs-clawtilla-page-data 'rules 'rules))
        (entries (cmacs-clawtilla-page-data 'audit 'entries)))
    (if (null peers)
        (cmacs-clawtilla-page-insert-note
         "No linked fleets"
         "Press i to make an invite for another fleet's owner, or a to accept one they sent you.")
      (insert "  " (cmacs-clawtilla-dim "Linked fleets") "\n")
      (seq-do-indexed (lambda (peer index)
                        (cmacs-clawtilla-federation--draw-peer index peer))
                      peers))
    (when invites
      (insert "\n  " (cmacs-clawtilla-dim "Invites not yet used") "\n")
      (dolist (invite invites)
        (cmacs-clawtilla-page-insert-row
         'fed-invite invite
         (format "%s  %s" (or (alist-get 'id invite) "?")
                 (cmacs-clawtilla-dim
                  (string-join
                   (delq nil (list (alist-get 'tier invite)
                                   (alist-get 'note invite)))
                   " · "))))))
    (insert "\n  " (cmacs-clawtilla-dim "Rules") "\n")
    (if (null rules)
        (insert "      " (cmacs-clawtilla-dim "none; each tier's own apply")
                "\n")
      (seq-do-indexed
       (lambda (rule index)
         (cmacs-clawtilla-page-insert-row
          'fed-rule index
          (format "%s" (if (stringp rule) rule
                         (cmacs-clawtilla-federation--rule-text rule)))))
       rules))
    (when entries
      (insert "\n  " (cmacs-clawtilla-dim "What has crossed") "\n")
      (seq-do-indexed
       (lambda (_entry index)
         (when-let* ((line (cmacs-clawtilla-ask
                            "fed-audit"
                            :entry (cons :json (cmacs-clawtilla-page-member-text
                                                'audit 'entries index)))))
           (insert "      " (cmacs-clawtilla-dim line) "\n")))
       entries))))

(defun cmacs-clawtilla-federation--rule-text (rule)
  "Return RULE, an object, as one line."
  (mapconcat (lambda (pair)
               (format "%s: %s" (car pair)
                       (if (listp (cdr pair))
                           (string-join (mapcar (lambda (v) (format "%s" v))
                                                (cdr pair))
                                        " ")
                         (cdr pair))))
             rule "  "))


;;;; Invites.

(defun cmacs-clawtilla-federation--show-invite (invite)
  "Show INVITE, the reply to `federation.invite.create'.
It is a secret: \\`w' copies it, when you ask."
  (let ((buffer (get-buffer-create "*clawtilla invite*"))
        (paste (or (alist-get 'paste invite) "")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)
            (qr (and (alist-get 'uri invite) (display-graphic-p)
                     (image-type-available-p 'svg)
                     (alist-get 'qr_svg invite))))
        (erase-buffer)
        (insert (propertize "An invite for another fleet\n\n"
                            'face 'cmacs-clawtilla-heading)
                (format "Send this to its owner.  It can be used once.  They will see this fleet's safety words:\n\n    %s\n\nIt gives them %s here.\n\n"
                        (or (alist-get 'safety_words invite) "?")
                        (or (alist-get 'tier invite) "?")))
        (cond (qr (insert-image (create-image qr 'svg t :scale 1.0)) (insert "\n\n"))
              ((alist-get 'uri invite)
               (insert (or (cmacs-clawtilla-ask "qr-terminal"
                                                :text (alist-get 'uri invite))
                           "")
                       "\n")))
        (insert paste "\n\n"
                (cmacs-clawtilla-dim
                 (format "Reaches this fleet at %s.  Press w to copy it."
                         (or (alist-get 'endpoint invite) "?")))
                "\n")
        (goto-char (point-min)))
      (special-mode)
      (use-local-map (copy-keymap (current-local-map)))
      (local-set-key (kbd "w") (lambda () (interactive)
                                 (kill-new paste)
                                 (message "Copied; paste it where you talk to them")))
      ;; A secret: never offered for saving, gone with the buffer.
      (setq-local buffer-offer-save nil)
      (setq-local truncate-lines nil))
    (cmacs-clawtilla-display buffer)))

(defun cmacs-clawtilla-federation-invite (tier confirm note endpoint)
  "Make a one-use invite giving whoever accepts it TIER here.
CONFIRM asks you before the link goes live.  NOTE is for you; ENDPOINT
overrides the address this fleet says it is reached at."
  (interactive
   (list (cmacs-clawtilla-federation-read-tier "They get: " "limited")
         (y-or-n-p "Ask you before the link goes live? ")
         (read-string "Note (for you): ")
         (read-string "Address, if not this fleet's usual one: ")))
  (let ((buffer (current-buffer)))
    (cmacs-clawtilla-request
     (cmacs-clawtilla-current) "federation.invite.create"
     (append (cmacs-clawtilla-payload :tier tier :note note :endpoint endpoint)
             (list (cons 'confirm (if confirm t :false))))
     (lambda (data err)
       (if err
           (message "clawtilla: %s" err)
         (cmacs-clawtilla-federation--show-invite data)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (derived-mode-p 'cmacs-clawtilla-page-mode)
               (cmacs-clawtilla-page-load buffer)))))))))

(defun cmacs-clawtilla-federation-accept (invite)
  "Look at INVITE, and link with the fleet that made it if you agree.
What it says is shown before anything is sent to them: who it is from,
their safety words, and what they would give this fleet."
  ;; Read here and not by `interactive', and into no history: it is a
  ;; secret, and both are written to disk.
  (interactive (list nil))
  (let* ((invite (or invite
                     (string-trim (let ((history-add-new-input nil))
                                    (read-string "Invite: " nil t)))))
         (conn (cmacs-clawtilla-current))
        (buffer (current-buffer)))
    (cmacs-clawtilla-request
     conn "federation.invite.inspect" (list (cons 'invite invite))
     (lambda (data err)
       (cond
        (err (message "clawtilla: %s" err))
        ((alist-get 'problem data)
         (message "clawtilla: that invite cannot be used: %s"
                  (alist-get 'problem data)))
        (t (run-at-time 0 nil #'cmacs-clawtilla-federation--accept
                        conn buffer invite data)))))))

(defun cmacs-clawtilla-federation--said (value)
  "VALUE, what a stranger's invite says, as one short line of text.
It stands in a question: a line break in it would put words there that
this client did not."
  (truncate-string-to-width
   (string-trim (replace-regexp-in-string
                 "[[:cntrl:]\u2028\u2029\u202a-\u202e\u2066-\u2069]+" " "
                 (substring-no-properties (format "%s" (or value "?")))))
   80 nil nil t))

(defun cmacs-clawtilla-federation--accept (conn buffer invite details)
  "Ask about the INVITE that DETAILS describe, then link on CONN.
Runs from a timer so the question is not asked inside a reply's callback,
which is the editor's own event loop.  BUFFER is redrawn after."
  (when (yes-or-no-p
         ;; Their safety words first: nothing they call themselves can
         ;; push them away or come before them.
         (format "Safety words: %s\nFrom %s%s (%s)\nThey give this fleet: %s\n%sLink with them? "
                 (cmacs-clawtilla-federation--said (alist-get 'safety_words details))
                 (cmacs-clawtilla-federation--said (alist-get 'name details))
                 (if (alist-get 'owner details)
                     (format ", %s's" (cmacs-clawtilla-federation--said (alist-get 'owner details)))
                   "")
                 (cmacs-clawtilla-federation--said (or (alist-get 'endpoint details) "no address"))
                 (cmacs-clawtilla-federation--said (or (alist-get 'tier_summary details)
                             (alist-get 'tier details)))
                 (if (eq t (alist-get 'expired details)) "It has expired.\n" "")))
    (let ((tier (cmacs-clawtilla-federation-read-tier "You give them: "
                                                      "limited"))
          (alias (read-string "Call them: "
                              (cmacs-clawtilla-federation--said (alist-get 'name details)))))
      (message "clawtilla: linking with %s…" alias)
      (cmacs-clawtilla-request
       conn "federation.invite.accept"
       (cmacs-clawtilla-payload :invite invite :tier tier :alias alias)
       (lambda (_data err)
         (message "clawtilla: %s" (or err (format "linked with %s" alias)))
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (when (derived-mode-p 'cmacs-clawtilla-page-mode)
               (cmacs-clawtilla-page-load buffer)))))))))


;;;; One linked fleet.

(defun cmacs-clawtilla-federation--act (kind said &optional confirm)
  "Send KIND for the fleet at point, then say SAID.  CONFIRM asks first."
  (let ((alias (cmacs-clawtilla-federation--alias)))
    (when (or (null confirm) (yes-or-no-p (format confirm alias)))
      (cmacs-clawtilla-page-send kind (list (cons 'alias alias))
                                 (format said alias)))))

(defun cmacs-clawtilla-federation-approve ()
  "Let the fleet at point in: it accepted an invite that asks you first."
  (interactive)
  (cmacs-clawtilla-federation--act "federation.peer.approve" "%s is linked"))

(defun cmacs-clawtilla-federation-revoke ()
  "End the link with the fleet at point."
  (interactive)
  (cmacs-clawtilla-federation--act
   "federation.peer.revoke" "the link with %s is ended"
   "End the link with %s?  Work in flight follows its on-revoke setting. "))

(defun cmacs-clawtilla-federation-forget ()
  "Forget the fleet at point: its link, its key and its history here."
  (interactive)
  (cmacs-clawtilla-federation--act
   "federation.peer.forget" "%s is forgotten"
   "Forget %s entirely?  Linking again needs a new invite. "))

(defun cmacs-clawtilla-federation--flip (kind field said)
  "Send KIND turning FIELD of the fleet at point over, saying SAID."
  (let* ((peer (cmacs-clawtilla-federation--peer))
         (value (not (eq t (alist-get field peer)))))
    (cmacs-clawtilla-page-send
     kind (list (cons 'alias (alist-get 'alias peer))
                (cons 'value (if value t :false)))
     (format "%s is %s%s" (alist-get 'alias peer) (if value "" "no longer ")
             said))))

(defun cmacs-clawtilla-federation-hide ()
  "Hide the fleet at point from the fleet list, or show it again."
  (interactive)
  (cmacs-clawtilla-federation--flip "federation.peer.hide" 'hidden "hidden"))

(defun cmacs-clawtilla-federation-mute ()
  "Mute the fleet at point, or unmute it."
  (interactive)
  (cmacs-clawtilla-federation--flip "federation.peer.mute" 'muted "muted"))

(defun cmacs-clawtilla-federation-ping ()
  "Ask the fleet at point to answer, and say how long it took."
  (interactive)
  (let ((alias (cmacs-clawtilla-federation--alias)))
    (message "clawtilla: asking %s…" alias)
    (cmacs-clawtilla-page-send
     "federation.peer.ping" (list (cons 'alias alias))
     (lambda (data) (format "%s answered in %s ms" alias
                            (alist-get 'ms data))))))

(defun cmacs-clawtilla-federation-tier ()
  "Change what the fleet at point may do here."
  (interactive)
  (let ((peer (cmacs-clawtilla-federation--peer)))
    (cmacs-clawtilla-page-send
     "federation.peer.set"
     (list (cons 'alias (alist-get 'alias peer))
           (cons 'tier (cmacs-clawtilla-federation-read-tier
                        "Tier: " (alist-get 'tier peer))))
     "tier changed")))

(defun cmacs-clawtilla-federation-describe ()
  "Show the fleet at point: its grant, where each value came from, and more."
  (interactive)
  (cmacs-clawtilla-page-open "federation-peer" cmacs-clawtilla-connection
                             nil nil (cmacs-clawtilla-federation--alias)))

(defun cmacs-clawtilla-federation-rules ()
  "Edit the rules as lines: one rule, one line, in YAML's flow style.
An empty answer leaves them as they are."
  (interactive)
  (let* ((rules (cmacs-clawtilla-faithful-get
                 (cmacs-clawtilla-faithful
                  (cmacs-clawtilla-page-text 'rules))
                 'rules))
         (conn cmacs-clawtilla-connection)
         (page (current-buffer)))
    (cmacs-clawtilla-federation--edit-rules conn page (or rules []))))

(defvar-local cmacs-clawtilla-federation--page nil)

(defvar cmacs-clawtilla-federation-rules-mode-map
  (let ((map (make-sparse-keymap)))
    (define-key map (kbd "C-c C-c") #'cmacs-clawtilla-federation-rules-save)
    (define-key map (kbd "C-c C-k") #'quit-window)
    map)
  "Keymap for `cmacs-clawtilla-federation-rules-mode'.")

(define-derived-mode cmacs-clawtilla-federation-rules-mode prog-mode
  "Clawtilla-Rules"
  "Major mode for a fleet's federation rules, as JSON.

\\{cmacs-clawtilla-federation-rules-mode-map}"
  :group 'cmacs-clawtilla
  (setq header-line-format
        "One JSON object per rule.  C-c C-c saves, C-c C-k gives up."))

(defun cmacs-clawtilla-federation--edit-rules (conn page rules)
  "Edit RULES, a vector, for CONN; PAGE is reloaded when they are saved."
  (let ((buffer (get-buffer-create "*clawtilla federation rules*")))
    (with-current-buffer buffer
      (erase-buffer)
      (insert (json-serialize rules :null-object :json-null
                              :false-object :json-false))
      (require 'json)
      (ignore-errors (json-pretty-print-buffer))
      (goto-char (point-min))
      (cmacs-clawtilla-federation-rules-mode)
      (setq-local cmacs-clawtilla-connection conn)
      (setq cmacs-clawtilla-federation--page page))
    (pop-to-buffer buffer)))

(defun cmacs-clawtilla-federation-rules-save ()
  "Send the rules in this buffer.  The daemon refuses what it cannot read."
  (interactive)
  (let* ((text (buffer-substring-no-properties (point-min) (point-max)))
         (rules (condition-case err
                    (json-parse-string text :object-type 'alist
                                       :null-object :null
                                       :false-object :false)
                  (error (user-error "Not JSON: %s"
                                     (error-message-string err)))))
         (editor (current-buffer))
         (page cmacs-clawtilla-federation--page))
    (cmacs-clawtilla-request
     cmacs-clawtilla-connection "federation.rules" (list (cons 'rules rules))
     (lambda (_data err)
       (if err
           (message "clawtilla: %s" err)
         (message "clawtilla: rules saved")
         (when (buffer-live-p editor) (kill-buffer editor))
         (when (buffer-live-p page)
           (with-current-buffer page (cmacs-clawtilla-page-load page))))))))

(cmacs-clawtilla-define-page "federation"
  :title "Federation"
  :intro "Other fleets linked with this one.  Every request between fleets is signed, and what a linked fleet may do here is its tier, less what its grant takes away."
  :fetch '((status "federation.status")
           (peers "federation.peer.list" ((include_hidden . t)))
           (rules "federation.rules")
           (audit "federation.audit" ((limit . 12))))
  :draw #'cmacs-clawtilla-federation--draw
  ;; Not on audit: reading the page is itself audited on some tiers.
  :events (lambda (kind _data)
            (and (string-prefix-p "federation." kind)
                 (not (member kind '("federation.audit" "federation.typing")))))
  :verbs '(("i" "invite another fleet" cmacs-clawtilla-federation-invite)
           ("a" "accept an invite" cmacs-clawtilla-federation-accept)
           ("RET" "its grant, value by value" cmacs-clawtilla-federation-describe)
           ("s" "change its tier" cmacs-clawtilla-federation-tier)
           ("A" "approve" cmacs-clawtilla-federation-approve)
           ("p" "ping" cmacs-clawtilla-federation-ping)
           ("m" "mute / unmute" cmacs-clawtilla-federation-mute)
           ("z" "hide / show" cmacs-clawtilla-federation-hide)
           ("R" "edit the rules" cmacs-clawtilla-federation-rules)
           ("X" "end the link" cmacs-clawtilla-federation-revoke)
           ("D" "forget it" cmacs-clawtilla-federation-forget)))


;;;; One fleet's grant.

(defun cmacs-clawtilla-federation--draw-grant ()
  "Draw one linked fleet's grant, each value and where it came from."
  (let ((peer (cmacs-clawtilla-page-data 'peer)))
    (dolist (problem (alist-get 'problems peer))
      (insert "  " (propertize (format "%s" problem)
                               'face 'cmacs-clawtilla-error)
              "\n"))
    (dolist (line (list (alist-get 'endpoint peer)
                        (and (alist-get 'safety_words peer)
                             (format "safety words: %s"
                                     (alist-get 'safety_words peer)))
                        (and (alist-get 'on_revoke peer)
                             (format "when the link ends: %s"
                                     (alist-get 'on_revoke peer)))))
      (when line (insert "  " (cmacs-clawtilla-dim line) "\n")))
    (insert "\n")
    (dolist (field (alist-get 'grant peer))
      (cmacs-clawtilla-page-insert-row
       'fed-field field
       (concat (propertize (format "%-22s" (alist-get 'name field))
                           'face 'cmacs-clawtilla-agent)
               " " (cmacs-clawtilla-federation--value field)
               "  " (cmacs-clawtilla-dim (format "%s" (alist-get 'source field))))
       (alist-get 'doc field)))))

(defun cmacs-clawtilla-federation--value (field)
  "Return the value of grant FIELD as text."
  (let ((value (alist-get 'value field)))
    (cond ((eq value t) "yes")
          ((null value) "no")
          ((listp value) (string-join (mapcar (lambda (v) (format "%s" v))
                                              value)
                                      ", "))
          (t (format "%s" value)))))

(defun cmacs-clawtilla-federation-set-field (&optional clear)
  "Override the grant field at point; with CLEAR, go back to the tier's."
  (interactive "P")
  (let* ((field (cmacs-clawtilla-page-row 'fed-field))
         (name (alist-get 'name field))
         (spec (seq-find (lambda (entry) (equal (alist-get 'name entry) name))
                         (cmacs-clawtilla-ask-parsed "fed-grant-fields")))
         (value
          (unless clear
            (pcase (alist-get 'kind spec)
              ("bool" (if (y-or-n-p (format "%s? " name)) "true" "false"))
              ("enum" (completing-read (format "%s: " name)
                                       (alist-get 'choices spec) nil t))
              (_ (read-string (format "%s: " name)
                              (cmacs-clawtilla-federation--value field)))))))
    (cmacs-clawtilla-page-send
     "federation.peer.set"
     (list (cons 'alias (cmacs-clawtilla-page-arg))
           (cons 'grant (list (cons (intern name) (or value "")))))
     (if clear (format "%s is its tier's again" name)
       (format "%s set" name)))))

(defun cmacs-clawtilla-federation-clear-field ()
  "Give the grant field at point back to the tier."
  (interactive)
  (cmacs-clawtilla-federation-set-field t))

(cmacs-clawtilla-define-page "federation-peer"
  :title "What a linked fleet may do here"
  :intro "Each value is its tier's unless it says it was overridden."
  :fetch `((peer "federation.peer.show"
                 ,(lambda () (list (cons 'alias (cmacs-clawtilla-page-arg))))))
  :draw #'cmacs-clawtilla-federation--draw-grant
  :events "\\`federation\\.peer"
  :verbs '(("RET" "override it" cmacs-clawtilla-federation-set-field)
           ("x" "back to the tier's" cmacs-clawtilla-federation-clear-field)))

;;;###autoload
(defun cmacs-clawtilla-federation (&optional conn)
  "Show the fleets linked with this one, on CONN."
  (interactive)
  (cmacs-clawtilla-page-open "federation" conn))


;;;; In the fleet buffer.

(defvar-local cmacs-clawtilla-federation--terms nil
  "The filters switched on in this fleet buffer.")
(defvar-local cmacs-clawtilla-federation--show-hidden nil)

(defun cmacs-clawtilla-federation--draw-remote-agent (agent json fleet)
  "Draw AGENT of a linked fleet; JSON is it as the daemon sent it.
FLEET is the text of the fleet it is listed under."
  (let ((view (cmacs-clawtilla-ask-parsed "fed-agent" :agent (cons :json json)))
        (more (cmacs-clawtilla-ask-parsed "fed-member"
                                          :fleet (cons :json fleet)
                                          :agent (cons :json json))))
    (cmacs-clawtilla-insert-section
     :type 'fed-agent :value agent :level 1 :foldable nil
     :heading
     (concat (propertize "●" 'face (cmacs-clawtilla-page-tone-face
                                     (alist-get 'tone view)))
             " " (propertize (or (alist-get 'name agent) "?")
                             'face 'cmacs-clawtilla-agent
                             'help-echo (alist-get 'details more))
             (if (eq t (alist-get 'lead more))
                 (concat " " (cmacs-clawtilla-badge "lead"))
               "")
             "  " (cmacs-clawtilla-dim
                   (string-join (delq nil (list (alist-get 'presence view)
                                                (alist-get 'team agent)))
                                " · "))))))

(defun cmacs-clawtilla-federation-draw-fleets (json)
  "Draw the linked fleets of `agent.list', whose `fleets' is the text JSON."
  (let* ((faithful (cmacs-clawtilla-faithful json))
         (fleets (cmacs-clawtilla--parse json))
         (chips (and fleets (cmacs-clawtilla-ask-parsed
                             "fed-chips" :fleets (cons :json json))))
         (terms (vconcat cmacs-clawtilla-federation--terms)))
    (when fleets
      (insert (propertize "Linked fleets" 'face 'cmacs-clawtilla-heading) "  "
              (mapconcat
               (lambda (chip)
                 (propertize (alist-get 'label chip)
                             'face (if (member (alist-get 'term chip)
                                               cmacs-clawtilla-federation--terms)
                                       'cmacs-clawtilla-badge
                                     'cmacs-clawtilla-dim)))
               chips "  ")
              "\n")
      (seq-do-indexed
       (lambda (fleet index)
         (let ((text (cmacs-clawtilla-faithful-text
                      (cmacs-clawtilla-faithful-get faithful index))))
           (when (cmacs-clawtilla-ask
                  "fed-matches" :fleet (cons :json text) :terms terms
                  :hidden (if cmacs-clawtilla-federation--show-hidden
                              t :false))
             (cmacs-clawtilla-federation--draw-fleet fleet text faithful
                                                     index))))
       fleets)
      (insert "\n"))))

(defun cmacs-clawtilla-federation--draw-fleet (fleet text faithful index)
  "Draw FLEET, its JSON TEXT, the INDEXth of the listing FAITHFUL."
  (let ((view (cmacs-clawtilla-ask-parsed "fed-peer" :peer (cons :json text))))
    (cmacs-clawtilla-insert-section
     :type 'fed-fleet :value fleet :level 0 :foldable t
     :heading
     (concat (propertize (or (alist-get 'glyph view) "?")
                         'face (cmacs-clawtilla-page-tone-face
                                (alist-get 'health_tone fleet)))
             " " (propertize (or (alist-get 'label fleet)
                                 (alist-get 'alias fleet) "?")
                             'face (if (or (eq t (alist-get 'muted fleet))
                                           (eq t (alist-get 'hidden fleet)))
                                       'cmacs-clawtilla-dim
                                     'cmacs-clawtilla-team)
                             'help-echo (string-join
                                         (delq nil
                                               (list (alist-get 'summary view)
                                                     (alist-get 'weather view)))
                                         "\n"))
             "  " (propertize (or (alist-get 'tier fleet) "")
                              'face (cmacs-clawtilla-page-tone-face
                                     (alist-get 'tier_tone fleet)))
             (if (alist-get 'spark view)
                 (concat "  " (cmacs-clawtilla-dim (alist-get 'spark view)))
               "")
             "  " (cmacs-clawtilla-dim
                   (format "%d" (length (alist-get 'agents fleet)))))
     :body (lambda ()
             (seq-do-indexed
              (lambda (agent n)
                (cmacs-clawtilla-federation--draw-remote-agent
                 agent
                 (cmacs-clawtilla-faithful-text
                  (cmacs-clawtilla-faithful-get faithful index 'agents n))
                 text))
              (alist-get 'agents fleet))
             ;; What was handed to them and is still open.
             (dolist (task (cmacs-clawtilla-ask-parsed
                            "fed-tasks" :fleet (cons :json text)))
               (cmacs-clawtilla-insert-section
                :type 'fed-task :value task :level 1 :foldable nil
                :heading (cmacs-clawtilla-dim
                          (or (alist-get 'line task) ""))))))))

(defun cmacs-clawtilla-federation-filter (json)
  "Switch one of the linked fleets' filters on or off.
JSON is the `fleets' of `agent.list'; returns non-nil if it changed."
  (let* ((chips (cmacs-clawtilla-ask-parsed "fed-chips"
                                            :fleets (cons :json json)))
         (choices (append (mapcar (lambda (chip)
                                    (cons (alist-get 'label chip)
                                          (alist-get 'term chip)))
                                  chips)
                          '(("Show hidden" . hidden))))
         (term (cdr (assoc (completing-read "Filter: " choices nil t)
                           choices))))
    (cond ((null term) nil)
          ((eq term 'hidden)
           (setq cmacs-clawtilla-federation--show-hidden
                 (not cmacs-clawtilla-federation--show-hidden))
           t)
          ((member term cmacs-clawtilla-federation--terms)
           (setq cmacs-clawtilla-federation--terms
                 (delete term cmacs-clawtilla-federation--terms))
           t)
          (t (push term cmacs-clawtilla-federation--terms) t))))

(defun cmacs-clawtilla-federation-open-agent (conn agent)
  "Open the conversation with AGENT of a linked fleet, on CONN.
The daemon makes the room or finds it; the other fleet's grant decides
whether what is written there lands."
  (cmacs-clawtilla-request
   conn "federation.open" (list (cons 'ref (alist-get 'ref agent)))
   (lambda (data err)
     (let ((room (alist-get 'room data)))
       (cond (err (message "clawtilla: %s" err))
             (room (cmacs-clawtilla-chat conn nil (list (cons 'id room)))))))))

(provide 'cmacs-clawtilla-federation)

;;; cmacs-clawtilla-federation.el ends here
