;;; cmacs-ai-media.el --- Images, video, 3D and pixel art from job services  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak

;; Author: Zach Podbielniak
;; Keywords: data, tools
;; SPDX-License-Identifier: AGPL-3.0-or-later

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

;;; Commentary:

;; Five services that make media as queued jobs: ComfyUI and ACE-Step
;; (servers you run: images, and music on acestep.cpp's ace-server), and
;; Higgsfield, Meshy and PixelLab (which charge).
;;
;;   M-x cmacs-ai-media           the jobs, whatever submitted them
;;   M-x cmacs-ai-media-submit    a new one
;;   M-x cmacs-ai-media-song      a song: ACE-Step composes, then renders
;;   M-x cmacs-ai-media-doctor    what each service is, and whether it answers
;;
;; A JOB THAT COSTS MONEY IS NEVER SUBMITTED BY SUBMITTING IT.  Whoever
;; asks -- you, an agent, an MCP client, D-Bus, emacsctl, a keyboard
;; macro -- it becomes a row that is `pending', with its price where the
;; service says one.  `a' in the job buffer approves it: you are asked,
;; in words the C half makes from the request, and your yes is good for
;; that exact request, once.  The C half refuses to submit without it,
;; so no path through Lisp leads around it by accident.  See the manual
;; for what that does not stop.
;;
;; A submit that times out may have been charged.  It is never sent
;; again: the row says `unknown', and what to do about it.
;;
;; Results expire in days, so a job that finishes is downloaded at once.
;; The list is kept in $XDG_STATE_HOME/cmacs/media and survives a restart;
;; credentials are asked of auth-source each time and kept nowhere.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'tabulated-list)

(declare-function cmacs-ai-media--client "cmacs-ai-media.c" (service &optional options))
(declare-function cmacs-ai-media--client-free "cmacs-ai-media.c" (handle))
(declare-function cmacs-ai-media--abilities "cmacs-ai-media.c" (handle))
(declare-function cmacs-ai-media--approve "cmacs-ai-media.c" (handle model prompt params price))
(declare-function cmacs-ai-media--submit "cmacs-ai-media.c" (handle model prompt params token callback))
(declare-function cmacs-ai-media--estimate "cmacs-ai-media.c" (handle model prompt params callback))
(declare-function cmacs-ai-media--poll "cmacs-ai-media.c" (handle id callback))
(declare-function cmacs-ai-media--download "cmacs-ai-media.c" (handle url file callback))
(declare-function cmacs-ai-media--cancel "cmacs-ai-media.c" (handle id callback))
(declare-function cmacs-ai-media--picture "cmacs-ai-media.c" (handle file type callback))
(declare-function cmacs-ai-media--balance "cmacs-ai-media.c" (handle callback))
(declare-function cmacs-ai-media--probe "cmacs-ai-media.c" (handle callback))
(declare-function auth-source-search "auth-source" (&rest spec))
(declare-function cmacs-evil-setup-mode-map "cmacs-evil" (map &optional mode states))
(declare-function cmacs-imgedit-add-layer-from-file "cmacs-imgedit-defuns.c" (handle path &optional name))
(declare-function cmacs-imgedit--render "cmacs-imgedit" ())
(declare-function cmacs-imgedit-check-asset "cmacs-imgedit-cleanup" (file callback))
(declare-function cmacs-imgedit-clean-up-file "cmacs-imgedit-cleanup" (file &optional kind grid))
(declare-function cmacs-video-open-file "cmacs-video" (file))
(declare-function dired-goto-file "dired" (file))
(defvar cmacs-imgedit--handle)

(defgroup cmacs-ai-media nil
  "Images, video, 3D and pixel art from job services."
  :group 'cmacs-ai
  :prefix "cmacs-ai-media-")

;;;; Customization

(defcustom cmacs-ai-media-comfyui-url "http://127.0.0.1:8188"
  "Where your ComfyUI server is."
  :type 'string)

(defcustom cmacs-ai-media-comfyui-workflow nil
  "File holding the ComfyUI workflow to run, exported with Export (API).
Its text widgets say where a request goes: {{prompt}}, {{negative_prompt}},
{{seed}}, {{image}}."
  :type '(choice (const nil) file))

(defcustom cmacs-ai-media-acestep-url "http://127.0.0.1:8080"
  "Where your acestep.cpp ace-server is (ACE-Step music).
A trailing /v1 is dropped.  ace-server has no authentication of its
own; a key for a proxy in front of it goes in auth-source under the
host `cmacs-ai-media-auth-hosts' names for `acestep'."
  :type 'string)

(defcustom cmacs-ai-media-acestep-timeout nil
  "Seconds one ACE-Step job may take, queueing included, or nil.
nil is ai-glib's 900; 0 is no deadline.  The first job also loads the
models, so it is the slow one."
  :type '(choice (const :tag "ai-glib default (900)" nil) natnum))

(defcustom cmacs-ai-media-urls nil
  "Other base URLs for the services, an alist of (SERVICE . URL).
For a proxy, or a test.  Nil uses each service's own."
  :type '(alist :key-type symbol :value-type string))

(defcustom cmacs-ai-media-auth-hosts
  '((higgsfield . "api.higgsfield.ai") (meshy . "api.meshy.ai")
    (pixellab . "api.pixellab.ai") (comfyui . "comfyui")
    (acestep . "acestep"))
  "The auth-source host each service's credential is under.
For Higgsfield the login is the key id and the password its secret; for
the others the password is the key.  A ~/.authinfo.gpg line:
  machine api.meshy.ai login meshy password msy_..."
  :type '(alist :key-type symbol :value-type string))

(defcustom cmacs-ai-media-directory
  (expand-file-name "cmacs/media" (or (getenv "XDG_DATA_HOME") "~/.local/share"))
  "Where the results of jobs are put, a directory for each job."
  :type 'directory)

(defcustom cmacs-ai-media-state-file
  (expand-file-name "cmacs/media/jobs.json"
                    (or (getenv "XDG_STATE_HOME") "~/.local/state"))
  "Where the list of jobs is kept."
  :type 'file)

(defcustom cmacs-ai-media-keep 200
  "Most finished jobs the list keeps.  Their files are never deleted."
  :type 'natnum)

(defcustom cmacs-ai-media-max-pending-per-owner 8
  "Most jobs one agent may have waiting for your approval."
  :type 'natnum)

(defcustom cmacs-ai-media-finished-functions '(cmacs-ai-media-announce)
  "Functions called with a job when it is finished, whatever way it ended."
  :type 'hook)

(defconst cmacs-ai-media-services '(comfyui acestep higgsfield meshy pixellab)
  "The services.")

(defconst cmacs-ai-media-local-services '(comfyui acestep)
  "The services that are servers you run, and charge nothing.")

(defconst cmacs-ai-media-models
  '((higgsfield "higgsfield-ai/soul/v2/standard" "higgsfield-ai/soul/standard"
                "kling-video/v2.5-turbo/pro/text-to-video"
                "kling-video/v2.5-turbo/pro/image-to-video"
                "minimax/hailuo-2.3/standard/text-to-video"
                "minimax/hailuo-2.3/standard/image-to-video")
    (meshy "text-to-3d" "image-to-3d" "multi-image-to-3d" "retexture" "remesh"
           "rig" "animate")
    (pixellab "image" "bitforge" "rotate" "inpaint" "animate" "character-4"
              "character-8" "character-animate" "tileset-topdown"
              "tileset-sidescroller" "isometric-tile" "map-object")
    (acestep "song" "lm" "synth"))
  "Some of what each service makes.  Higgsfield has many more.")

;;;; Jobs

(cl-defstruct (cmacs-ai-media-job (:constructor cmacs-ai-media-job--make)
                                  (:copier nil))
  "One job.  STATE is a symbol:
pending (waiting for your approval), refused, submitting, unknown (a
submit whose answer never came: it may have been charged), queued,
running, done, failed, cancelled."
  id service model prompt params image
  (state 'pending) job-id owner
  created updated
  price                                 ; what is known of it, a string
  results files
  status message credits micro-usd expires
  interval due busy)

(defvar cmacs-ai-media--jobs nil "The jobs, newest first.")
(defvar cmacs-ai-media--loaded nil)
(defvar cmacs-ai-media--timer nil)
(defvar cmacs-ai-media--clients nil "(SERVICE . HANDLE) of the clients made.")
(defvar cmacs-ai-media--sequence 0)

(defun cmacs-ai-media-available-p ()
  "Non-nil when this cmacs has the media services."
  (fboundp 'cmacs-ai-media--client))

(defun cmacs-ai-media--ensure ()
  "Signal unless this cmacs has the media services."
  (unless (cmacs-ai-media-available-p)
    (user-error "This cmacs was built without --with-cmacs-ai"))
  (cmacs-ai-media--load))

(defun cmacs-ai-media-charges-p (service)
  "Non-nil when a job of SERVICE can cost money.
Only ComfyUI and ACE-Step, which you run, do not.  A service nothing is
known of does: not knowing the price is not knowing that there is none."
  (not (memq service cmacs-ai-media-local-services)))

(defconst cmacs-ai-media--kept
  '(id service model prompt params image state job-id owner created updated price
       results files status message credits micro-usd expires)
  "The slots of a job that are kept between sessions.")

(defun cmacs-ai-media--slot (job slot)
  "The value of JOB's SLOT, a symbol."
  (cl-struct-slot-value 'cmacs-ai-media-job slot job))

(defvar cmacs-ai-media--dropped nil "Ids taken off the list in this session.")

(defun cmacs-ai-media--read-list ()
  "The jobs in the state file, as they are there."
  (mapcar
   (lambda (entry)
     (let ((job (cmacs-ai-media-job--make)))
       (dolist (slot cmacs-ai-media--kept job)
         (let ((v (alist-get slot entry)))
           (setf (cl-struct-slot-value 'cmacs-ai-media-job slot job)
                 (pcase slot
                   ((or 'service 'state) (and v (intern v)))
                   ((or 'results 'files)
                    (mapcar (lambda (p) (cons (car p) (cadr p))) v))
                   (_ v)))))))
   (with-temp-buffer
     (insert-file-contents cmacs-ai-media-state-file)
     (json-parse-buffer :object-type 'alist :array-type 'list :null-object nil))))

(defun cmacs-ai-media--merge (jobs)
  "JOBS with what another Emacs has written since, whichever is newer.
One writing its own older copy would lose the other's job ids: a paid job
nobody could find, and a row that looks unsent."
  (condition-case nil
      (when (file-readable-p cmacs-ai-media-state-file)
        (dolist (theirs (cmacs-ai-media--read-list))
          (let ((ours (cl-find (cmacs-ai-media-job-id theirs) jobs
                               :key #'cmacs-ai-media-job-id :test #'equal)))
            (cond ((member (cmacs-ai-media-job-id theirs) cmacs-ai-media--dropped))
                  ((null ours)
                   (setq jobs (append jobs (list theirs))
                         cmacs-ai-media--jobs (append cmacs-ai-media--jobs (list theirs))))
                  ((> (or (cmacs-ai-media-job-updated theirs) 0)
                      (+ 0.001 (or (cmacs-ai-media-job-updated ours) 0)))
                   (dolist (slot cmacs-ai-media--kept)
                     (setf (cl-struct-slot-value 'cmacs-ai-media-job slot ours)
                           (cmacs-ai-media--slot theirs slot))))))))
    (error nil))
  jobs)

(defun cmacs-ai-media--save ()
  "Keep the list."
  (when cmacs-ai-media--loaded
    (let* ((finished 0)
           ;; Merged first: the ones taken off now are still in the file,
           ;; and would come straight back.  In order of age, because what
           ;; another Emacs has is put at the end.
           (jobs (cl-remove-if
                  (lambda (j)
                    (and (memq (cmacs-ai-media-job-state j)
                               '(done failed cancelled refused))
                         (> (cl-incf finished) cmacs-ai-media-keep)))
                  (cl-stable-sort
                   (copy-sequence (cmacs-ai-media--merge cmacs-ai-media--jobs))
                   #'> :key (lambda (j) (or (cmacs-ai-media-job-created j) 0))))))
      (setq cmacs-ai-media--jobs jobs)
      (condition-case err
          (let ((dir (file-name-directory cmacs-ai-media-state-file))
                (coding-system-for-write 'utf-8-unix)
                (print-length nil) (print-level nil))
            (unless (file-directory-p dir)
              (make-directory dir t)
              (set-file-modes dir #o700))
            (with-file-modes #o600
              (let ((tmp (concat cmacs-ai-media-state-file ".new")))
                (write-region
                 (json-serialize
                  (vconcat
                   (mapcar
                    (lambda (j)
                      (cl-loop
                       for slot in cmacs-ai-media--kept
                       for v = (cmacs-ai-media--slot j slot)
                       collect
                       (cons slot
                             (cond ((null v) :null)
                                   ((symbolp v) (symbol-name v))
                                   ((memq slot '(results files))
                                    (vconcat (mapcar (lambda (p)
                                                       (vector (or (car p) "")
                                                               (or (cdr p) "")))
                                                     v)))
                                   (t v)))))
                    jobs))
                  :null-object :null)
                 nil tmp nil 'quiet)
                (rename-file tmp cmacs-ai-media-state-file t))))
        (error (message "cmacs-ai-media: the job list was not kept: %s"
                        (error-message-string err)))))))

(defun cmacs-ai-media--load ()
  "Read the kept list, once."
  (unless cmacs-ai-media--loaded
    (setq cmacs-ai-media--loaded t)
    (when (file-readable-p cmacs-ai-media-state-file)
      (condition-case err
          (dolist (job (reverse (cmacs-ai-media--read-list)))
            ;; A submit this Emacs was in the middle of when it went.
            (when (and (eq (cmacs-ai-media-job-state job) 'submitting)
                       (not (cmacs-ai-media--sender-lives-p job)))
              (cmacs-ai-media--unknown job "Emacs stopped before the answer came"))
            (cmacs-ai-media--shed-pictures job)
            (setf (cmacs-ai-media-job-due job) (float-time))
            (push job cmacs-ai-media--jobs))
        (error (message "cmacs-ai-media: the job list could not be read: %s"
                        (error-message-string err))
               ;; Whatever is in it is not to be written over.
               (ignore-errors
                 (rename-file cmacs-ai-media-state-file
                              (concat cmacs-ai-media-state-file
                                      (format-time-string ".bad-%s"))
                              t)))))
    (cmacs-ai-media--arm)))

(defun cmacs-ai-media--shed-pictures (job)
  "Take the pictures out of JOB's parameters, once nothing will send them.
Meshy and PixelLab take one inside the request, up to 20 MB of it, and
the list is written at every change of any job."
  (when-let* ((json (cmacs-ai-media-job-params job))
              ((> (length json) 4096))
              ((not (memq (cmacs-ai-media-job-state job)
                          '(pending submitting))))
              (params (ignore-errors (json-parse-string json)))
              ((hash-table-p params)))
    (let (shed)
      (maphash (lambda (key value)
                 (let ((text (if (stringp value) value
                               (json-serialize value))))
                   (when (string-match-p "[A-Za-z0-9+/]\\{2048\\}" text)
                     (push (cons key (length text)) shed))))
               params)
      (when shed
        (pcase-dolist (`(,key . ,size) shed)
          (puthash key (format "(a picture, %d kB, not kept)"
                               (/ (* 3 size) 4096))
                   params))
        (setf (cmacs-ai-media-job-params job) (json-serialize params))))))

(defun cmacs-ai-media--changed (job state &optional message)
  "Put JOB in STATE, with MESSAGE, and tell everyone."
  (setf (cmacs-ai-media-job-state job) state
        (cmacs-ai-media-job-updated job) (float-time))
  (when message (setf (cmacs-ai-media-job-message job) message))
  (cmacs-ai-media--shed-pictures job)
  (cmacs-ai-media--save)
  (cmacs-ai-media--redraw))

(defun cmacs-ai-media--unknown (job why)
  "JOB's submit may or may not have happened, because of WHY."
  (setf (cmacs-ai-media-job-state job) 'unknown
        (cmacs-ai-media-job-message job)
        (concat why (if (cmacs-ai-media-charges-p (cmacs-ai-media-job-service job))
                        ".  It may have been charged; it will not be sent again.  \
Look in the service's own list of jobs."
                      "."))))

(defun cmacs-ai-media-get (id)
  "The job called ID, or nil."
  (cl-find id cmacs-ai-media--jobs :key #'cmacs-ai-media-job-id :test #'equal))

(defun cmacs-ai-media-jobs (&optional owner)
  "Every job, newest first; with OWNER, only that one's."
  (cmacs-ai-media--ensure)
  (if owner
      (cl-remove-if-not (lambda (j) (equal owner (cmacs-ai-media-job-owner j)))
                        cmacs-ai-media--jobs)
    cmacs-ai-media--jobs))

;;;; Clients

(defun cmacs-ai-media--secret (service)
  "The credential of SERVICE from auth-source: (LOGIN . SECRET), or nil."
  (require 'auth-source)
  (when-let* ((host (alist-get service cmacs-ai-media-auth-hosts))
              (found (car (auth-source-search :host host :max 1
                                              :require '(:secret))))
              (secret (plist-get found :secret)))
    (cons (plist-get found :user)
          (if (functionp secret) (funcall secret) secret))))

(defun cmacs-ai-media--client-for (service)
  "A client of SERVICE, made from what auth-source says."
  (or (alist-get service cmacs-ai-media--clients)
      (let* ((secret (cmacs-ai-media--secret service))
             (url (pcase service
                    ('comfyui cmacs-ai-media-comfyui-url)
                    ('acestep cmacs-ai-media-acestep-url)
                    (_ (alist-get service cmacs-ai-media-urls))))
             (workflow (and (eq service 'comfyui) cmacs-ai-media-comfyui-workflow
                            (file-readable-p cmacs-ai-media-comfyui-workflow)
                            (with-temp-buffer
                              (insert-file-contents cmacs-ai-media-comfyui-workflow)
                              (buffer-string)))))
        (when (and (null secret) (cmacs-ai-media-charges-p service))
          (user-error "No credential for %s: add one to ~/.authinfo.gpg, machine %s"
                      service (alist-get service cmacs-ai-media-auth-hosts)))
        (setf (alist-get service cmacs-ai-media--clients)
              (cmacs-ai-media--client
               service
               (append (and url (list :url url))
                       (and workflow (list :workflow workflow))
                       (and (eq service 'acestep) cmacs-ai-media-acestep-timeout
                            (list :timeout cmacs-ai-media-acestep-timeout))
                       (and secret
                            (if (eq service 'higgsfield)
                                (list :key (car secret) :secret (cdr secret))
                              (list :key (cdr secret))))))))))

(defun cmacs-ai-media-forget-clients ()
  "Forget the clients made, so the next job asks auth-source again.
Run this after changing a credential, a URL, the ComfyUI workflow or the
ACE-Step timeout."
  (interactive)
  (dolist (c cmacs-ai-media--clients)
    (ignore-errors (cmacs-ai-media--client-free (cdr c))))
  (setq cmacs-ai-media--clients nil))

;;;; Prices

(defun cmacs-ai-media--price (answer)
  "What ANSWER, an estimate, says, in words."
  (let ((micro (plist-get answer :micro-usd)) (credits (plist-get answer :credits)))
    (cond ((numberp micro) (cond ((zerop micro) "nothing")
                                 ((< micro 100) "less than $0.0001")
                                 (t (concat "$" (replace-regexp-in-string
                                                 "\\.?0+\\'" ""
                                                 (format "%.4f" (/ micro 1e6)))))))
          ((numberp credits) (format "%d credits" credits))
          (t "an unknown amount"))))

(defun cmacs-ai-media--ask-price (job)
  "Find out what JOB would cost, in the background."
  (when (cmacs-ai-media-charges-p (cmacs-ai-media-job-service job))
    (condition-case err
        (cmacs-ai-media--estimate
         (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
         (cmacs-ai-media-job-model job) (cmacs-ai-media-job-prompt job)
         (cmacs-ai-media-job-params job)
         (lambda (answer)
           (if (plist-get answer :error)
               (setf (cmacs-ai-media-job-message job) (plist-get answer :error)
                     (cmacs-ai-media-job-price job) "an unknown amount")
             (setf (cmacs-ai-media-job-price job) (cmacs-ai-media--price answer)))
           (cmacs-ai-media--save)
           (cmacs-ai-media--redraw)))
      (error (setf (cmacs-ai-media-job-message job) (error-message-string err))))))

;;;; Submitting

(defun cmacs-ai-media--model-facing-p ()
  "Non-nil when this runs for a model or over an RPC, not for the user."
  (or inhibit-interaction
      (bound-and-true-p cmacs-brigade-current-call)
      (bound-and-true-p cmacs-journal--in-tool-call)))
(defvar cmacs-brigade-current-call)
(defvar cmacs-journal--in-tool-call)

(defun cmacs-ai-media--one-charge (service model json)
  "The parameters JSON of a job of SERVICE and MODEL, the cheaper half of it.
Meshy's text-to-3d makes the shape and its texture at one price.  Unless
JSON says something about the texture it is asked for the shape alone,
and `cmacs-ai-media-refine' asks for the texture, with its own approval.
\(Meshy's old way of saying so, a \"mode\", ends on 2027-03-15.  JSON may
still hold one until then, and is then left as it is.)"
  (if (not (and (eq service 'meshy) (equal model "text-to-3d")))
      json
    (let ((params (if json (json-parse-string json)
                    (make-hash-table :test #'equal))))
      (unless (cl-some (lambda (key)
                         (string-match-p
                          "\\`\\(?:mode\\|should_texture\\|texture_.*\\|hd_texture\\|enable_pbr\\)\\'"
                          key))
                       (hash-table-keys params))
        (puthash "should_texture" :false params))
      (json-serialize params))))

(defun cmacs-ai-media-refine (id)
  "Ask for the texture of ID, a finished Meshy shape made from text.
The words the shape was made from describe the texture too.  It is a job
of its own, with its own price and its own approval."
  (interactive (list (cmacs-ai-media--id-at-point "Refine: " 'done)))
  (let* ((job (or (cmacs-ai-media-get id) (user-error "No job %s" id)))
         (task (and (equal "text-to-3d" (cmacs-ai-media-job-model job))
                    (eq 'done (cmacs-ai-media-job-state job))
                    ;; `.step' is what a job asked for as a "preview" is called.
                    (string-match "\\`text-to-3d\\(?:\\.step\\)?:\\([^:]+\\)\\'"
                                  (or (cmacs-ai-media-job-job-id job) ""))
                    (match-string 1 (cmacs-ai-media-job-job-id job)))))
    (unless task (user-error "%s is not a finished Meshy shape made from text" id))
    (cmacs-ai-media-create
     'meshy "retexture" nil
     :params `((input_task_id . ,task)
               (texture_prompt . ,(or (cmacs-ai-media-job-prompt job) ""))))))

(defun cmacs-ai-media--acestep-params (operation json)
  "JSON, an object of ACE-Step parameters, saying OPERATION.
ACE-Step's operation is a parameter; here it is the job's model, so it
is shown where a model is and the two cannot disagree."
  (let ((params (if json (json-parse-string json)
                  (make-hash-table :test #'equal))))
    (puthash "operation" operation params)
    (json-serialize params)))

(defvar cmacs-ai-media--songs (make-hash-table :test #'equal)
  "Ids of ACE-Step lm jobs whose plan is to be rendered when they are done.
In this Emacs only: after a restart the plan is a file, and
`cmacs-ai-media-render-plan' renders it.")

(defun cmacs-ai-media--plan (file)
  "The ACE-Step plan in FILE, a hash table.
ace-server answers an lm job with an array whose first element is the
plan."
  (let ((v (with-temp-buffer
             (insert-file-contents file)
             (json-parse-buffer))))
    (when (and (vectorp v) (> (length v) 0))
      (setq v (aref v 0)))
    (unless (hash-table-p v)
      (user-error "%s holds no ACE-Step plan" file))
    v))

(defun cmacs-ai-media-render-plan (file &optional owner)
  "Render the ACE-Step plan in FILE to audio, as a new synth job.
OWNER is who asked, nil for you.  Return the job."
  (interactive
   (list (read-file-name "Plan (an lm job's plan.json): " cmacs-ai-media-directory
                         nil t)))
  (let ((plan (cmacs-ai-media--plan file)))
    (remhash "operation" plan)
    (cmacs-ai-media-create 'acestep "synth" nil
                           :params (json-serialize plan) :owner owner)))

(defun cmacs-ai-media--render-song (job)
  "When JOB is the lm half of a song and is done, render its plan.
On `cmacs-ai-media-finished-functions'."
  (when (gethash (cmacs-ai-media-job-id job) cmacs-ai-media--songs)
    (remhash (cmacs-ai-media-job-id job) cmacs-ai-media--songs)
    (let ((file (cdr (assoc "plan" (cmacs-ai-media-job-files job)))))
      (if (and (eq 'done (cmacs-ai-media-job-state job)) file)
          (condition-case err
              (cmacs-ai-media-render-plan file (cmacs-ai-media-job-owner job))
            (error
             (setf (cmacs-ai-media-job-message job)
                   (concat "not rendered: " (error-message-string err)))
             (cmacs-ai-media--redraw)))
        (setf (cmacs-ai-media-job-message job)
              (or (cmacs-ai-media-job-message job) "no plan to render"))))))

(cl-defun cmacs-ai-media-create (service model prompt &key params image owner)
  "Make a job of SERVICE: MODEL, PROMPT, and PARAMS, an alist or a JSON object.
IMAGE is a picture to start from, a file name.  OWNER is who asked, nil
for you.  A ComfyUI or ACE-Step job is submitted; one that can cost
money waits for `cmacs-ai-media-approve'.  Return the job.

For ACE-Step MODEL is the operation: \"lm\" (the language model writes
the song out: lyrics, tempo, key and its audio codes), \"synth\" (render
a plan, or a caption and a duration, to audio) or \"song\" (both: an lm
job whose plan is rendered by a synth job when it is done)."
  (cmacs-ai-media--ensure)
  (unless (memq service cmacs-ai-media-services)
    (user-error "There is no media service %s (%s)" service
                (mapconcat #'symbol-name cmacs-ai-media-services ", ")))
  (when (and (not (eq service 'comfyui))
             (or (not (stringp model)) (string-empty-p model)))
    (user-error "%s needs a model" service))
  (when (and (eq service 'acestep)
             (not (member model (cdr (assq 'acestep cmacs-ai-media-models)))))
    (user-error "ACE-Step does %s, not %s"
                (string-join (cdr (assq 'acestep cmacs-ai-media-models)) ", ")
                model))
  (when (and image (eq service 'acestep))
    (user-error "ACE-Step takes no picture"))
  (when (and owner
             (>= (cl-count-if (lambda (j) (and (equal owner (cmacs-ai-media-job-owner j))
                                               (eq 'pending (cmacs-ai-media-job-state j))))
                              cmacs-ai-media--jobs)
                 cmacs-ai-media-max-pending-per-owner))
    (user-error "%s has %d jobs waiting for approval already" owner
                cmacs-ai-media-max-pending-per-owner))
  (let* ((json (cond ((null params) nil)
                     ((stringp params)
                      (let ((v (json-parse-string params :object-type 'hash-table)))
                        (unless (hash-table-p v) (user-error "PARAMS is a JSON object"))
                        params))
                     (t (json-serialize params))))
         (json (cmacs-ai-media--one-charge service model json))
         (song (and (eq service 'acestep) (equal model "song")))
         (model (if song "lm" model))
         (json (if (eq service 'acestep)
                   (cmacs-ai-media--acestep-params model json)
                 json))
         (job (cmacs-ai-media-job--make
               :id (format "m%s-%d" (format-time-string "%y%m%d%H%M%S")
                           (cl-incf cmacs-ai-media--sequence))
               :service service :model (if (eq service 'comfyui) nil model)
               :prompt prompt :params json
               :image (and image (expand-file-name image)) :owner owner
               :created (float-time) :updated (float-time))))
    (when image
      (cmacs-ai-media--check-picture (expand-file-name image)
                                     (and owner (eq service 'comfyui))))
    (push job cmacs-ai-media--jobs)
    (cmacs-ai-media--save)
    (when song
      (puthash (cmacs-ai-media-job-id job) t cmacs-ai-media--songs)
      (add-hook 'cmacs-ai-media-finished-functions
                #'cmacs-ai-media--render-song))
    (if (cmacs-ai-media-charges-p service)
        (progn
          ;; Meshy's table is local; asking Higgsfield sends it the prompt,
          ;; so somebody else's job is priced when you look at it.
          (unless (and owner (eq service 'higgsfield))
            (cmacs-ai-media--ask-price job))
          (message "cmacs-ai-media: %s is waiting for your approval (M-x cmacs-ai-media)"
                   (cmacs-ai-media-job-id job)))
      (cmacs-ai-media--with-picture
       job (lambda () (cmacs-ai-media--send job nil))))
    (cmacs-ai-media--redraw)
    job))

(defun cmacs-ai-media--check-picture (file local-only)
  "Signal unless FILE is a picture on this machine, by what is in it.
LOCAL-ONLY, for a file somebody else named, also wants ComfyUI to be on
this machine: otherwise naming a file is a way to send it out."
  (when (file-remote-p file) (user-error "A picture is a file on this machine"))
  (let ((attributes (file-attributes (file-truename file))))
    (unless (and attributes (null (file-attribute-type attributes))
                 (eq ?- (aref (file-attribute-modes attributes) 0))
                 (<= (file-attribute-size attributes) (* 20 1024 1024))
                 (file-readable-p file))
      (user-error "Not a picture of at most 20 MB: %s" file)))
  (unless (string-match-p "\\`\\(?:\211PNG\\|\377\330\377\\|GIF8\\|RIFF....WEBP\\)"
                          (with-temp-buffer
                            (set-buffer-multibyte nil)
                            (insert-file-contents-literally file nil 0 16)
                            (buffer-string)))
    (user-error "Not a PNG, JPEG, GIF or WebP: %s" file))
  (when (and local-only
             (not (string-match-p
                   "\\`http://\\(?:127\\.0\\.0\\.1\\|localhost\\|\\[::1\\]\\)\\(?::\\|/\\|\\'\\)"
                   cmacs-ai-media-comfyui-url)))
    (user-error "ComfyUI is on another machine; only the user may send it a file")))

(defun cmacs-ai-media--mime (file)
  "The MIME type of the picture FILE."
  (pcase (downcase (or (file-name-extension file) ""))
    ("png" "image/png") ("webp" "image/webp") ("gif" "image/gif")
    ((or "jpg" "jpeg") "image/jpeg") (_ "application/octet-stream")))

(defun cmacs-ai-media--picture-param (job)
  "The name of the parameter a picture of JOB goes into."
  (if (eq (cmacs-ai-media-job-service job) 'pixellab)
      (pcase (cmacs-ai-media-job-model job)
        ("rotate" "from_image") ("inpaint" "inpainting_image")
        ("animate" "reference_image") (_ "init_image"))
    "image_url"))

(defun cmacs-ai-media--with-picture (job then)
  "Put JOB's picture among its parameters, if it has one, and call THEN.
For Higgsfield and ComfyUI that uploads the file."
  (let ((file (cmacs-ai-media-job-image job)))
    (if (null file)
        (funcall then)
      (condition-case err
          (cmacs-ai-media--picture
           (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
           file (cmacs-ai-media--mime file)
           (lambda (answer)
             (cond
              ;; Withdrawn while the picture was on its way.
              ((not (eq 'pending (cmacs-ai-media-job-state job))))
              ((plist-get answer :error)
               (cmacs-ai-media--changed job 'failed (plist-get answer :error)))
              (t
               (let ((params (if (cmacs-ai-media-job-params job)
                                 (json-parse-string (cmacs-ai-media-job-params job))
                               (make-hash-table :test #'equal))))
                 (puthash (cmacs-ai-media--picture-param job)
                          (json-parse-string (plist-get answer :json)) params)
                 (setf (cmacs-ai-media-job-params job) (json-serialize params)
                       (cmacs-ai-media-job-image job) nil)
                 (cmacs-ai-media--save)
                 (funcall then))))))
        (error (cmacs-ai-media--changed job 'failed (error-message-string err)))))))

(defconst cmacs-ai-media--refusals
  '(invalid-api-key invalid-request model-not-found content-filtered
                    permission-denied insufficient-quota rate-limited
                    not-supported configuration-error serialization-error
                    context-length-exceeded)
  "Errors that say a submit did not happen.  After any other, it may have.")

(defun cmacs-ai-media--send (job token)
  "Submit JOB, with TOKEN when it needs one."
  (setf (cmacs-ai-media-job-message job) nil)
  (cmacs-ai-media--changed job 'submitting)
  (condition-case err
      (cmacs-ai-media--submit
       (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
       (cmacs-ai-media-job-model job) (cmacs-ai-media-job-prompt job)
       (cmacs-ai-media-job-params job) token
       (lambda (answer)
         (cond
          ((plist-get answer :id)
           (setf (cmacs-ai-media-job-job-id job) (plist-get answer :id)
                 (cmacs-ai-media-job-interval job) 2
                 (cmacs-ai-media-job-due job) (+ (float-time) 2))
           (cmacs-ai-media--changed job 'queued)
           (cmacs-ai-media--arm))
          ((memq (plist-get answer :code) cmacs-ai-media--refusals)
           (cmacs-ai-media--changed job 'failed (plist-get answer :error))
           (run-hook-with-args 'cmacs-ai-media-finished-functions job))
          (t
           ;; A timeout, a dropped connection, a 5xx, an answer that made
           ;; no sense: the job may exist.  Never sent again.
           (cmacs-ai-media--unknown job (format "The answer did not come: %s"
                                                (plist-get answer :error)))
           (cmacs-ai-media--changed job 'unknown)
           (run-hook-with-args 'cmacs-ai-media-finished-functions job)))))
    (error
     ;; Refused before anything was sent, so the claim was for nothing.
     (ignore-errors (delete-file (cmacs-ai-media--claim-file job)))
     (cmacs-ai-media--changed job 'pending (error-message-string err))
     (signal (car err) (cdr err)))))

;;;; Approving

(defun cmacs-ai-media--pending (job)
  "Signal unless JOB is waiting for approval."
  (unless (eq 'pending (cmacs-ai-media-job-state job))
    (user-error "%s is %s; only a pending job can be approved or refused"
                (cmacs-ai-media-job-id job) (cmacs-ai-media-job-state job))))

;;;###autoload
(defun cmacs-ai-media-approve (id)
  "Spend money on the pending job ID, if you say yes when asked.
Only a person can run this.  The yes is for exactly what you are shown,
once; a job whose request changed afterwards has to be approved again."
  (interactive (list (cmacs-ai-media--id-at-point "Approve: " 'pending)))
  (when (or (cmacs-ai-media--model-facing-p) noninteractive)
    (user-error "Only you can approve a paid job"))
  (let ((job (or (cmacs-ai-media-get id) (user-error "No job %s" id))))
    (cmacs-ai-media--pending job)
    (when (and (null (cmacs-ai-media-job-price job))
               (eq 'higgsfield (cmacs-ai-media-job-service job)))
      (cmacs-ai-media--ask-price job)
      (user-error "Asking Higgsfield what it would cost; press again in a moment"))
    (if (cmacs-ai-media-job-image job)
        (when (yes-or-no-p (format "Send the picture %s to %s? (nothing is charged yet) "
                                   (abbreviate-file-name (cmacs-ai-media-job-image job))
                                   (cmacs-ai-media-job-service job)))
          (let (now)
            (cmacs-ai-media--with-picture
             job (lambda ()
                   (cmacs-ai-media--ask-price job)
                   (setq now t)
                   (message "The picture is there; approve %s again to spend" id)
                   (cmacs-ai-media--redraw)))
            ;; Meshy and PixelLab take the picture inside the request, so
            ;; there was nothing to wait for and it can go on.
            (when now (cmacs-ai-media--approve-1 job))))
      (cmacs-ai-media--approve-1 job))))

(defun cmacs-ai-media--approve-1 (job)
  "Ask about JOB, and submit it when the answer is yes."
  (let ((token (cmacs-ai-media--approve
                (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
                (cmacs-ai-media-job-model job) (cmacs-ai-media-job-prompt job)
                (cmacs-ai-media-job-params job)
                (or (cmacs-ai-media-job-price job) "an unknown amount"))))
    (cond
     ((null token) (message "Not approved; nothing was sent"))
     ;; Everything goes on while a question is on the screen: the job can
     ;; have been withdrawn, or approved from another frame or another
     ;; Emacs.
     ((not (eq 'pending (cmacs-ai-media-job-state job)))
      (user-error "%s became %s while you were asked; nothing was sent"
                  (cmacs-ai-media-job-id job) (cmacs-ai-media-job-state job)))
     ((not (cmacs-ai-media--claim job))
      (user-error "%s has been sent already, from another Emacs"
                  (cmacs-ai-media-job-id job)))
     (t (cmacs-ai-media--send job token)))))

(defun cmacs-ai-media--claim-file (job)
  "The file whose being there says that JOB has been sent."
  (expand-file-name (concat "sent/" (cmacs-ai-media-job-id job))
                    (file-name-directory cmacs-ai-media-state-file)))

(defun cmacs-ai-media--claim (job)
  "Claim the sending of JOB.  Non-nil the first time ever, in any Emacs.
Made with O_EXCL, and never taken back: a paid job is sent once, whatever
two Emacsen that share the list think its state is."
  (let ((file (cmacs-ai-media--claim-file job)))
    (make-directory (file-name-directory file) t)
    (condition-case nil
        (with-file-modes #o600
          (write-region (number-to-string (emacs-pid)) nil file nil 'quiet nil 'excl)
          t)
      (file-already-exists nil))))

(defun cmacs-ai-media--sender-lives-p (job)
  "Non-nil when another Emacs that is still running is sending JOB."
  (let* ((file (cmacs-ai-media--claim-file job))
         (pid (and (file-readable-p file)
                   (with-temp-buffer (insert-file-contents file)
                                     (string-to-number (buffer-string))))))
    (and pid (/= pid (emacs-pid)) (process-attributes pid) t)))

(defun cmacs-ai-media-refuse (id)
  "Refuse the pending job ID.  Nothing is sent."
  (interactive (list (cmacs-ai-media--id-at-point "Refuse: " 'pending)))
  (let ((job (or (cmacs-ai-media-get id) (user-error "No job %s" id))))
    (cmacs-ai-media--pending job)
    (cmacs-ai-media--changed job 'refused "You refused it")
    (run-hook-with-args 'cmacs-ai-media-finished-functions job)))

;;;; Waiting and fetching

(defun cmacs-ai-media--active-p (job)
  "Non-nil when JOB is worth asking about."
  (and (cmacs-ai-media-job-job-id job)
       (memq (cmacs-ai-media-job-state job) '(queued running))))

(defun cmacs-ai-media--arm ()
  "Wake up when the next job is due to be asked about."
  (when (timerp cmacs-ai-media--timer)
    (cancel-timer cmacs-ai-media--timer))
  (setq cmacs-ai-media--timer nil)
  (let ((due (cl-loop for j in cmacs-ai-media--jobs
                      when (and (cmacs-ai-media--active-p j)
                                (not (cmacs-ai-media-job-busy j)))
                      minimize (or (cmacs-ai-media-job-due j) (float-time)))))
    (when (and due (cmacs-ai-media-available-p))
      (setq cmacs-ai-media--timer
            (run-with-timer (max 0.5 (- due (float-time))) nil
                            #'cmacs-ai-media--tick)))))

(defun cmacs-ai-media--tick ()
  "Ask about the jobs that are due."
  (setq cmacs-ai-media--timer nil)
  (dolist (j cmacs-ai-media--jobs)
    (when (and (cmacs-ai-media--active-p j)
               (not (cmacs-ai-media-job-busy j))
               (<= (or (cmacs-ai-media-job-due j) 0) (float-time)))
      (cmacs-ai-media-check j)))
  (cmacs-ai-media--arm))

(defun cmacs-ai-media-check (job)
  "Ask the service where JOB is."
  (setf (cmacs-ai-media-job-busy job) t)
  (condition-case err
      (cmacs-ai-media--poll
       (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
       (cmacs-ai-media-job-job-id job)
       (lambda (answer) (cmacs-ai-media--polled job answer)))
    (error
     (setf (cmacs-ai-media-job-busy job) nil
           (cmacs-ai-media-job-message job) (error-message-string err)
           ;; No credential now; ask again much later, not in a loop.
           (cmacs-ai-media-job-due job) (+ (float-time) 600)))))

(defun cmacs-ai-media--polled (job answer)
  "Take ANSWER, what the service says about JOB."
  (setf (cmacs-ai-media-job-busy job) nil
        (cmacs-ai-media-job-interval job)
        (min 30 (* 1.5 (or (cmacs-ai-media-job-interval job) 2)))
        (cmacs-ai-media-job-due job)
        (+ (float-time) (cmacs-ai-media-job-interval job)))
  (if (plist-get answer :error)
      ;; Asking is free and harmless: keep asking, unless the service
      ;; says it knows no such job.
      (if (memq (plist-get answer :code) '(invalid-request model-not-found))
          (progn
            (cmacs-ai-media--changed job 'failed (plist-get answer :error))
            (run-hook-with-args 'cmacs-ai-media-finished-functions job))
        (setf (cmacs-ai-media-job-message job) (plist-get answer :error)
              (cmacs-ai-media-job-due job) (+ (float-time) 60)))
    ;; The id moves: Meshy's text-to-3d is two tasks one after the other,
    ;; and only the newest id can be asked about after a restart.
    (when (plist-get answer :id)
      (setf (cmacs-ai-media-job-job-id job) (plist-get answer :id)))
    (setf (cmacs-ai-media-job-status job) (plist-get answer :status)
          (cmacs-ai-media-job-message job) (plist-get answer :message)
          (cmacs-ai-media-job-expires job) (plist-get answer :expires)
          (cmacs-ai-media-job-credits job) (plist-get answer :credits)
          (cmacs-ai-media-job-micro-usd job) (plist-get answer :micro-usd))
    (pcase (plist-get answer :state)
      ('done
       (setf (cmacs-ai-media-job-results job) (plist-get answer :results))
       (cmacs-ai-media--changed job 'done)
       (cmacs-ai-media-fetch job))
      ((and state (or 'failed 'cancelled))
       (cmacs-ai-media--changed job state)
       (run-hook-with-args 'cmacs-ai-media-finished-functions job))
      (state (cmacs-ai-media--changed job (or state 'running)))))
  (cmacs-ai-media--arm))

(defun cmacs-ai-media--extension (name url)
  "The extension for the result called NAME at URL."
  (let ((path (car (split-string (or url "") "[?#]"))))
    (cond ((string-match "\\`data:\\([a-z]+/[a-z0-9.+-]+\\)" (or url ""))
           (pcase (match-string 1 url)
             ("image/png" "png") ("image/jpeg" "jpg") ("image/webp" "webp")
             ("image/gif" "gif") ("application/json" "json")
             ("video/mp4" "mp4") ("model/gltf-binary" "glb") (_ "bin")))
          ((string-match "[?&]filename=[^&]*\\.\\([a-z0-9]\\{2,5\\}\\)\\(?:&\\|\\'\\)"
                         (or url ""))
           (match-string 1 url))
          ((string-match "\\.\\([A-Za-z0-9]\\{2,5\\}\\)\\'" path)
           (downcase (match-string 1 path)))
          ((equal name "plan") "json")
          ((equal name "audio") "mp3")
          ((string-match-p "glb" name) "glb")
          ((string-match-p "fbx" name) "fbx")
          ((string-match-p "spritesheet" name) "zip")
          ((string-match-p "thumbnail\\|texture\\|image\\|frame" name) "png")
          (t "bin"))))

(defun cmacs-ai-media--file (job name url)
  "Where the result NAME of JOB at URL goes."
  (expand-file-name
   (concat (replace-regexp-in-string "[^A-Za-z0-9_.-]" "-" name)
           (if (string-match-p "\\.[A-Za-z0-9]\\{2,5\\}\\'" name) ""
             (concat "." (cmacs-ai-media--extension name url))))
   (expand-file-name (cmacs-ai-media-job-id job) cmacs-ai-media-directory)))

(defun cmacs-ai-media-fetch (job)
  "Download what is missing of JOB's results."
  (let* ((missing (cl-remove-if
                   (lambda (r) (let ((f (cdr (assoc (car r) (cmacs-ai-media-job-files job)))))
                                 (and f (file-exists-p f))))
                   (cmacs-ai-media-job-results job)))
         (left (length missing)) (failed nil))
    (if (null missing)
        (run-hook-with-args 'cmacs-ai-media-finished-functions job)
      (dolist (r missing)
        (let ((file (cmacs-ai-media--file job (car r) (cdr r)))
              (done (lambda (answer)
                      (if (plist-get answer :error)
                          (push (format "%s: %s" (car r) (plist-get answer :error)) failed)
                        (setf (alist-get (car r) (cmacs-ai-media-job-files job)
                                         nil nil #'equal)
                              (plist-get answer :file))
                        (cmacs-ai-media--check-file job (plist-get answer :file)))
                      (when (zerop (cl-decf left))
                        (when failed
                          (setf (cmacs-ai-media-job-message job)
                                (concat "not downloaded: " (string-join failed "; "))))
                        (cmacs-ai-media--save)
                        (cmacs-ai-media--redraw)
                        (run-hook-with-args 'cmacs-ai-media-finished-functions job)))))
          (make-directory (file-name-directory file) t)
          (condition-case err
              (cmacs-ai-media--download
               (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
               (cdr r) file done)
            (error (funcall done (list :error (error-message-string err))))))))))

(defun cmacs-ai-media--check-file (job file)
  "Look whether FILE, a result of JOB, can be used, and only say when not.
A broken picture or model stays where it is: it was paid for, and
another program may still read it."
  (when (and file (require 'cmacs-imgedit-cleanup nil t))
    (cmacs-imgedit-check-asset
     file
     (lambda (wrong)
       (when wrong
         (let ((warning (format "%s may be damaged: %s"
                                (file-name-nondirectory file) wrong))
               (old (cmacs-ai-media-job-message job)))
           (setf (cmacs-ai-media-job-message job)
                 (if (and old (not (equal old ""))) (concat old "; " warning) warning))
           (cmacs-ai-media--save)
           (cmacs-ai-media--redraw)
           (message "cmacs-ai-media: %s: %s (kept)" (cmacs-ai-media-job-id job)
                    warning)))))))

(defun cmacs-ai-media-announce (job)
  "Say that JOB is finished."
  (message "cmacs-ai-media: %s %s%s" (cmacs-ai-media-job-id job)
           (cmacs-ai-media-job-state job)
           (if (cmacs-ai-media-job-message job)
               (concat ": " (cmacs-ai-media-job-message job)) "")))

(defun cmacs-ai-media-cancel (id)
  "Ask the service to cancel the job ID, if it has not started.
A pending job is refused instead: nothing was ever sent."
  (interactive (list (cmacs-ai-media--id-at-point "Cancel: ")))
  (let ((job (or (cmacs-ai-media-get id) (user-error "No job %s" id))))
    (cond
     ((eq 'pending (cmacs-ai-media-job-state job))
      (cmacs-ai-media--changed job 'refused "withdrawn"))
     ((not (cmacs-ai-media--active-p job))
      (user-error "%s is %s" id (cmacs-ai-media-job-state job)))
     ((not (memq 'cancel (cmacs-ai-media--abilities
                          (cmacs-ai-media--client-for
                           (cmacs-ai-media-job-service job)))))
      (user-error "%s cannot cancel a job" (cmacs-ai-media-job-service job)))
     (t
      (cmacs-ai-media--cancel
       (cmacs-ai-media--client-for (cmacs-ai-media-job-service job))
       (cmacs-ai-media-job-job-id job)
       (lambda (answer)
         (if (plist-get answer :error)
             (progn (setf (cmacs-ai-media-job-message job) (plist-get answer :error))
                    (message "cmacs-ai-media: %s" (plist-get answer :error))
                    (cmacs-ai-media--redraw))
           (cmacs-ai-media--changed job 'cancelled))))))))

;;;; A new job

(defun cmacs-ai-media--size (service model)
  "PixelLab's MODEL wants a size: ask for it.  Nil for any other SERVICE."
  (when (and (eq service 'pixellab)
             (member model '("image" "bitforge" "rotate" "inpaint" "character-4"
                             "character-8" "isometric-tile")))
    (let ((n (read-number "Size (pixels, square): " 64)))
      `((image_size . ((width . ,n) (height . ,n)))))))

;;;###autoload
(defun cmacs-ai-media-submit (service model prompt &optional image params)
  "Ask SERVICE for a job of MODEL from PROMPT.
IMAGE is a picture to start from and PARAMS the service's own parameters,
a JSON object.  ComfyUI's and ACE-Step's run at once; one that can cost
money waits in \\[cmacs-ai-media] for you to approve it."
  (interactive
   (let* ((service (intern (completing-read "Service: " cmacs-ai-media-services nil t)))
          (model (unless (eq service 'comfyui)
                   (completing-read "Model or operation: "
                                    (cdr (assq service cmacs-ai-media-models))
                                    nil (not (eq service 'higgsfield)))))
          (prompt (read-string "Prompt: "
                               (and (use-region-p)
                                    (buffer-substring-no-properties
                                     (region-beginning) (region-end)))))
          (image (when (and (not (eq service 'acestep))
                            (or current-prefix-arg
                                (member model '("image-to-3d" "rotate" "animate" "inpaint"))
                                (string-match-p "image-to" (or model ""))))
                   (read-file-name "Picture to start from: " nil nil t)))
          (size (cmacs-ai-media--size service model))
          (extra (read-string "Parameters (JSON object, empty: none): ")))
     (list service model prompt image
           (cond ((not (string-blank-p extra)) extra)
                 (size (json-serialize size))))))
  (let ((job (cmacs-ai-media-create service model prompt
                                    :image image :params params)))
    (cmacs-ai-media)
    job))

(defun cmacs-ai-media-balance (service)
  "Say what is left in the account at SERVICE."
  (interactive (list (intern (completing-read "Balance of: " '("meshy" "pixellab") nil t))))
  (cmacs-ai-media--ensure)
  (cmacs-ai-media--balance
   (cmacs-ai-media--client-for service)
   (lambda (answer)
     (message "%s: %s" service
              (or (plist-get answer :error)
                  (string-join
                   (delq nil
                         (list (and (plist-get answer :credits)
                                    (format "%d credits" (plist-get answer :credits)))
                               (and (plist-get answer :generations)
                                    (format "%.0f generations" (plist-get answer :generations)))
                               (and (plist-get answer :micro-usd)
                                    (cmacs-ai-media--price answer))
                               (plist-get answer :status)))
                   ", "))))))

;;;; ACE-Step songs

;;;###autoload
(defun cmacs-ai-media-song (caption &optional lyrics duration)
  "Make a song from CAPTION on your ACE-Step server.
LYRICS empty lets the model write them; \"[Instrumental]\" makes none.
DURATION is in seconds.  ACE-Step's language model plans the song (an
lm job), and its plan is rendered to audio (a synth job) when it is
done; both are rows in \\[cmacs-ai-media], and charge nothing."
  (interactive
   (list (read-string "Song (caption): ")
         (read-string "Lyrics (empty: the model writes them): ")
         (read-number "Seconds: " 120)))
  (let ((job (cmacs-ai-media-create
              'acestep "song" caption
              :params `((lyrics . ,(or lyrics ""))
                        ,@(and duration `((duration . ,duration)))))))
    (when (called-interactively-p 'any) (cmacs-ai-media))
    job))

;;;; Doctor

(defun cmacs-ai-media--doctor-line (buffer text)
  "Add TEXT as a line at the end of BUFFER, if it is still there."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((inhibit-read-only t))
        (save-excursion (goto-char (point-max)) (insert text "\n"))))))

;;;###autoload
(defun cmacs-ai-media-doctor ()
  "Say what each media service is, and whether the ones you run answer.
Asks ACE-Step's server (GET /props), which queues nothing and costs
nothing; says whether a credential is set for each service that charges,
never what it is.  Nothing is submitted."
  (interactive)
  (cmacs-ai-media--ensure)
  (let ((buffer (get-buffer-create "*Media doctor*")))
    (with-current-buffer buffer
      (let ((inhibit-read-only t)) (erase-buffer))
      (special-mode))
    (cmacs-ai-media--doctor-line
     buffer (format "comfyui     %s  (yours, free)%s" cmacs-ai-media-comfyui-url
                    (if cmacs-ai-media-comfyui-workflow
                        (format ", workflow %s" cmacs-ai-media-comfyui-workflow)
                      ", no workflow set")))
    (cmacs-ai-media--doctor-line
     buffer (format "acestep     %s  (yours, free)  asking..." cmacs-ai-media-acestep-url))
    (condition-case err
        (cmacs-ai-media--probe
         (cmacs-ai-media--client-for 'acestep)
         (lambda (answer)
           (cmacs-ai-media--doctor-line
            buffer (if (plist-get answer :ok)
                       "acestep     answers"
                     (format "acestep     does not answer: %s"
                             (plist-get answer :error))))))
      (error (cmacs-ai-media--doctor-line
              buffer (format "acestep     %s" (error-message-string err)))))
    (dolist (service '(higgsfield meshy pixellab))
      (cmacs-ai-media--doctor-line
       buffer (format "%-11s %s  (charges)  %s" service
                      (or (alist-get service cmacs-ai-media-urls) "its own URL")
                      (if (ignore-errors (cmacs-ai-media--secret service))
                          "credential set"
                        (format "no credential (machine %s in ~/.authinfo.gpg)"
                                (alist-get service cmacs-ai-media-auth-hosts))))))
    (when (called-interactively-p 'any) (display-buffer buffer))
    buffer))

;;;; The job buffer

(defconst cmacs-ai-media--buffer "*Media jobs*")

(defface cmacs-ai-media-pending '((t :inherit warning :weight bold))
  "Face of a job waiting for your approval.")
(defface cmacs-ai-media-unknown '((t :inherit error :weight bold))
  "Face of a job that may have been charged and may not exist.")

(defun cmacs-ai-media--state-text (job)
  "JOB's state as the buffer shows it."
  (let ((state (symbol-name (cmacs-ai-media-job-state job))))
    (pcase (cmacs-ai-media-job-state job)
      ('pending (propertize "PENDING" 'face 'cmacs-ai-media-pending))
      ('unknown (propertize "UNKNOWN" 'face 'cmacs-ai-media-unknown))
      ('done (propertize state 'face 'success))
      ((or 'failed 'refused 'cancelled) (propertize state 'face 'shadow))
      (_ state))))

(defun cmacs-ai-media--cost-text (job)
  "What JOB cost, or would cost, as the buffer shows it."
  (cond ((not (cmacs-ai-media-charges-p (cmacs-ai-media-job-service job))) "free")
        ((cmacs-ai-media-job-micro-usd job)
         (cmacs-ai-media--price (list :micro-usd (cmacs-ai-media-job-micro-usd job))))
        ((cmacs-ai-media-job-credits job)
         (format "%d credits" (cmacs-ai-media-job-credits job)))
        ((cmacs-ai-media-job-price job)
         (if (equal (cmacs-ai-media-job-price job) "an unknown amount") "unknown"
           (concat "~" (cmacs-ai-media-job-price job))))
        (t "unknown")))

(defun cmacs-ai-media--entries ()
  "The rows of the job buffer."
  (mapcar
   (lambda (j)
     (list (cmacs-ai-media-job-id j)
           (vector (cmacs-ai-media--state-text j)
                   (symbol-name (cmacs-ai-media-job-service j))
                   (or (cmacs-ai-media-job-model j) "")
                   (cmacs-ai-media--cost-text j)
                   (or (cmacs-ai-media-job-owner j) "you")
                   (format-time-string "%m-%d %H:%M" (cmacs-ai-media-job-created j))
                   (replace-regexp-in-string
                    "[\n\t]+" " "
                    (concat (or (cmacs-ai-media-job-prompt j) "")
                            (if (cmacs-ai-media-job-message j)
                                (propertize
                                 (concat "  -- " (cmacs-ai-media-job-message j))
                                 'face 'shadow)
                              ""))))))
   cmacs-ai-media--jobs))

(defun cmacs-ai-media--redraw ()
  "Draw the job buffer again, if there is one."
  (when-let* ((buf (get-buffer cmacs-ai-media--buffer)))
    (with-current-buffer buf
      (when (derived-mode-p 'cmacs-ai-media-mode)
        (tabulated-list-print t)))))

(defvar-keymap cmacs-ai-media-mode-map
  :doc "Keymap for `cmacs-ai-media-mode'."
  :parent tabulated-list-mode-map
  "RET" #'cmacs-ai-media-show
  "a"   #'cmacs-ai-media-approve
  "r"   #'cmacs-ai-media-refuse
  "+"   #'cmacs-ai-media-submit
  "x"   #'cmacs-ai-media-cancel
  "R"   #'cmacs-ai-media-refine
  "c"   #'cmacs-ai-media-check-at-point
  "d"   #'cmacs-ai-media-download
  "o"   #'cmacs-ai-media-open
  "i"   #'cmacs-ai-media-insert
  "I"   #'cmacs-ai-media-to-imgedit
  "C"   #'cmacs-ai-media-clean-up
  "D"   #'cmacs-ai-media-drop
  "g r" #'cmacs-ai-media-refresh)

(define-derived-mode cmacs-ai-media-mode tabulated-list-mode "Media"
  "Major mode for the list of media jobs.
A PENDING job costs money and has not been sent: \\[cmacs-ai-media-approve]
asks you and sends it, \\[cmacs-ai-media-refuse] refuses it.

\\{cmacs-ai-media-mode-map}"
  :group 'cmacs-ai-media
  (setq tabulated-list-format
        [("State" 11 t) ("Service" 11 t) ("Model" 24 t) ("Cost" 13 nil)
         ("By" 12 t) ("Made" 12 t) ("Prompt" 0 nil)]
        tabulated-list-entries #'cmacs-ai-media--entries
        tabulated-list-padding 1)
  (setq-local revert-buffer-function (lambda (&rest _) (cmacs-ai-media-refresh)))
  (tabulated-list-init-header)
  (hl-line-mode 1))

(with-eval-after-load 'cmacs-evil
  (cmacs-evil-setup-mode-map cmacs-ai-media-mode-map 'cmacs-ai-media-mode))

;;;###autoload
(defun cmacs-ai-media ()
  "Show the media jobs."
  (interactive)
  (cmacs-ai-media--ensure)
  (with-current-buffer (get-buffer-create cmacs-ai-media--buffer)
    (unless (derived-mode-p 'cmacs-ai-media-mode) (cmacs-ai-media-mode))
    (tabulated-list-print t)
    (pop-to-buffer (current-buffer))))

(defun cmacs-ai-media-refresh ()
  "Draw the list again."
  (interactive)
  (cmacs-ai-media--redraw))

(defun cmacs-ai-media--id-at-point (prompt &optional state)
  "The id of the job at point, or ask with PROMPT for one in STATE."
  (cmacs-ai-media--ensure)
  (or (and (derived-mode-p 'cmacs-ai-media-mode) (tabulated-list-get-id))
      (let ((ids (cl-loop for j in cmacs-ai-media--jobs
                          when (or (null state) (eq state (cmacs-ai-media-job-state j)))
                          collect (cmacs-ai-media-job-id j))))
        (unless ids (user-error "No such job"))
        (completing-read prompt ids nil t))))

(defun cmacs-ai-media--at-point ()
  "The job at point."
  (or (cmacs-ai-media-get (cmacs-ai-media--id-at-point "Job: "))
      (user-error "No job here")))

(defun cmacs-ai-media--params-text (job)
  "JOB's parameters, with a picture inside one said and not shown."
  (replace-regexp-in-string
   "\"\\(?:data:[^\"]\\{60\\}[^\"]*\\|[A-Za-z0-9+/=]\\{200,\\}\\)\"" "\"(a picture)\""
   (or (cmacs-ai-media-job-params job) "")))

(defun cmacs-ai-media-show ()
  "Show everything about the job at point."
  (interactive)
  (let ((job (cmacs-ai-media--at-point)))
    (with-help-window "*Media job*"
      (with-current-buffer standard-output
        (cl-flet ((line (name value)
                    (when (and value (not (equal value "")))
                      (insert (propertize (string-pad name 12)
                                          'face 'font-lock-property-name-face)
                              (format "%s\n" value)))))
          (line "job" (cmacs-ai-media-job-id job))
          (line "state" (cmacs-ai-media--state-text job))
          (line "service" (cmacs-ai-media-job-service job))
          (line "model" (cmacs-ai-media-job-model job))
          (line "asked by" (or (cmacs-ai-media-job-owner job) "you"))
          (line "cost" (cmacs-ai-media--cost-text job))
          (line "prompt" (cmacs-ai-media-job-prompt job))
          (line "parameters" (cmacs-ai-media--params-text job))
          (line "picture" (cmacs-ai-media-job-image job))
          (line "their id" (cmacs-ai-media-job-job-id job))
          (line "status" (cmacs-ai-media-job-status job))
          (line "message" (cmacs-ai-media-job-message job))
          (line "expires" (cmacs-ai-media-job-expires job))
          (dolist (f (cmacs-ai-media-job-files job))
            (insert "\n")
            (insert-text-button (format "%s  %s" (string-pad (car f) 16) (cdr f))
                                'action (lambda (_) (cmacs-ai-media--open-file (cdr f)))
                                'follow-link t))
          (let ((picture (cl-find-if
                          (lambda (f) (string-match-p "\\.\\(png\\|jpe?g\\|webp\\|gif\\)\\'"
                                                      (cdr f)))
                          (cmacs-ai-media-job-files job))))
            (when (and picture (display-graphic-p) (file-exists-p (cdr picture)))
              (insert "\n\n")
              (insert-image (create-image (cdr picture) nil nil
                                          :max-width 480 :max-height 360)))))))))

(defun cmacs-ai-media-check-at-point ()
  "Ask the service where the job at point is, now."
  (interactive)
  (let ((job (cmacs-ai-media--at-point)))
    (cond ((cmacs-ai-media-job-job-id job)
           (cmacs-ai-media-check job))
          ((eq 'unknown (cmacs-ai-media-job-state job))
           (message "The service never said what it called it: look in its own list of jobs"))
          (t (message "It has not been sent")))))

(defun cmacs-ai-media-download ()
  "Download what is missing of the job at point."
  (interactive)
  (let ((job (cmacs-ai-media--at-point)))
    (unless (cmacs-ai-media-job-results job) (user-error "It has no results"))
    (cmacs-ai-media-fetch job)))

(defun cmacs-ai-media-drop ()
  "Take the finished job at point off the list.  Its files stay."
  (interactive)
  (let ((job (cmacs-ai-media--at-point)))
    (when (memq (cmacs-ai-media-job-state job) '(pending submitting queued running))
      (user-error "It is %s" (cmacs-ai-media-job-state job)))
    (when (y-or-n-p (format "Take %s off the list (its files stay)? "
                            (cmacs-ai-media-job-id job)))
      (push (cmacs-ai-media-job-id job) cmacs-ai-media--dropped)
      (setq cmacs-ai-media--jobs (delq job cmacs-ai-media--jobs))
      (cmacs-ai-media--save)
      (cmacs-ai-media--redraw))))

;;;; Using what came back

(defun cmacs-ai-media--read-file (job &optional regexp)
  "One of JOB's files, asking when there are several; REGEXP narrows them."
  (let ((files (cl-remove-if-not
                (lambda (f) (and (file-exists-p (cdr f))
                                 (or (null regexp) (string-match-p regexp (cdr f)))))
                (cmacs-ai-media-job-files job))))
    (cond ((null files) (user-error "It has no such file (d downloads)"))
          ((cdr files) (cdr (assoc (completing-read "File: " files nil t) files)))
          (t (cdar files)))))

(defun cmacs-ai-media--open-file (file)
  "Open FILE, a job's result, with what there is for it."
  (cond ((and (string-match-p "\\.\\(mp4\\|webm\\|mov\\)\\'" file)
              (fboundp 'cmacs-video-open-file))
         (cmacs-video-open-file file))
        ((string-match-p "\\.\\(glb\\|gltf\\|fbx\\|obj\\|zip\\|bin\\)\\'" file)
         (dired-other-window (file-name-directory file))
         (dired-goto-file file))
        (t (find-file-other-window file))))

(defun cmacs-ai-media-open ()
  "Open a result of the job at point.
A picture in its buffer, a video in the player, a 3D model where it is:
the libregnum editor imports a GLB from there."
  (interactive)
  (cmacs-ai-media--open-file (cmacs-ai-media--read-file (cmacs-ai-media--at-point))))

(defun cmacs-ai-media-insert (buffer)
  "Insert a link to a result of the job at point into Org BUFFER, at its point."
  (interactive
   (list (completing-read
          "Into: " (cl-loop for b in (buffer-list)
                            when (eq 'org-mode (buffer-local-value 'major-mode b))
                            collect (buffer-name b))
          nil t)))
  (let* ((job (cmacs-ai-media--at-point))
         (file (cmacs-ai-media--read-file job)))
    (with-current-buffer buffer
      (insert (format "#+caption: %s\n[[file:%s]]\n"
                      (replace-regexp-in-string
                       "[\n]+" " " (or (cmacs-ai-media-job-prompt job) ""))
                      (abbreviate-file-name file))))
    (message "Linked in %s" buffer)))

(defun cmacs-ai-media-to-imgedit (buffer)
  "Add a picture of the job at point as a layer of the imgedit BUFFER."
  (interactive
   (list (completing-read
          "Into: " (cl-loop for b in (buffer-list)
                            when (buffer-local-value 'major-mode b)
                            when (eq 'cmacs-imgedit-mode
                                     (buffer-local-value 'major-mode b))
                            collect (buffer-name b))
          nil t)))
  (unless (fboundp 'cmacs-imgedit-add-layer-from-file)
    (user-error "This cmacs was built without imgedit"))
  (let ((file (cmacs-ai-media--read-file (cmacs-ai-media--at-point)
                                         "\\.\\(png\\|jpe?g\\|webp\\|gif\\)\\'")))
    (with-current-buffer buffer
      (undo-boundary)
      (cmacs-imgedit-add-layer-from-file cmacs-imgedit--handle file)
      (undo-boundary)
      (when (fboundp 'cmacs-imgedit--render) (cmacs-imgedit--render)))
    (message "Added to %s" buffer)))

(defun cmacs-ai-media-clean-up (&optional kind)
  "Clean up a picture of the job at point into a new file beside it.
Enlarged, blurred pixel art becomes a sprite at its true resolution; a
prefix argument asks for the KIND (see `cmacs-imgedit-clean-up-file').
The result of the job is not changed."
  (interactive
   (list (and current-prefix-arg
              (intern (completing-read "Kind: " '("pixel" "sprite" "tile") nil t)))))
  (unless (fboundp 'cmacs-imgedit--clean-picture)
    (user-error "This cmacs was built without imgedit"))
  (require 'cmacs-imgedit-cleanup)
  (cmacs-imgedit-clean-up-file
   (cmacs-ai-media--read-file (cmacs-ai-media--at-point)
                              "\\.\\(png\\|jpe?g\\|gif\\)\\'")
   (or kind 'pixel)))

(provide 'cmacs-ai-media)

;;; cmacs-ai-media.el ends here
