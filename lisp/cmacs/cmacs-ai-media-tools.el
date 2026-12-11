;;; cmacs-ai-media-tools.el --- Media jobs as agent tools  -*- lexical-binding: t; -*-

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

;; media_submit, media_estimate, media_list, media_status, media_fetch
;; and media_cancel.  An agent sees and cancels its own jobs only.
;;
;; media_submit spends nothing: a job that can cost money becomes a row
;; waiting for the person (cmacs-ai-media.el), and neither these tools nor
;; `cmacs-brigade-auto-approve' can approve it.  That is why it needs no
;; :confirm: a confirmation is something a setting can turn off.
;;
;; An agent may not name a picture for a service that is not your own
;; machine -- that is a way to send one of your files out -- nor hand
;; ComfyUI a workflow, which is a program.  ACE-Step, the other server
;; the user runs, takes no picture at all.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-brigade-registry)

(declare-function cmacs-ai-media-available-p "cmacs-ai-media" ())
(declare-function cmacs-ai-media-create "cmacs-ai-media" (service model prompt &rest keys))
(declare-function cmacs-ai-media-jobs "cmacs-ai-media" (&optional owner))
(declare-function cmacs-ai-media-cancel "cmacs-ai-media" (id))
(declare-function cmacs-ai-media-charges-p "cmacs-ai-media" (service))
(declare-function cmacs-ai-media--cost-text "cmacs-ai-media" (job))
(declare-function cmacs-ai-media--price "cmacs-ai-media" (answer))
(declare-function cmacs-ai-media--client-for "cmacs-ai-media" (service))
(declare-function cmacs-ai-media--ensure "cmacs-ai-media" ())
(declare-function cmacs-ai-media--estimate "cmacs-ai-media.c" (handle model prompt params callback))
(declare-function cmacs-ai-media-fetch "cmacs-ai-media" (job))
(declare-function cmacs-ai-media-job-id "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-state "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-service "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-model "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-prompt "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-message "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-status "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-files "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-ai-media-job-results "cmacs-ai-media" (cl-x) t)
(declare-function cmacs-redact-file-p "cmacs-redact" (file))
(defvar cmacs-ai-media-services)
(defvar cmacs-brigade-current-call)

(defun cmacs-ai-media-tools--owner ()
  "Who is calling: an agent's task, or \"rpc\" for a caller with none.
From the dispatch, never from an argument."
  (let ((task (plist-get cmacs-brigade-current-call :task))
        (agent (plist-get cmacs-brigade-current-call :agent)))
    (cond ((and task (not (equal task ""))) (format "%s" task))
          ((and agent (not (equal agent ""))) (format "%s" agent))
          (t "rpc"))))

(defun cmacs-ai-media-tools--ready ()
  "Load the jobs, or signal why there are none."
  (unless (and (require 'cmacs-ai-media nil t) (cmacs-ai-media-available-p))
    (error "Media services are not in this build"))
  (cmacs-ai-media--ensure))

(defun cmacs-ai-media-tools--service (name)
  "The service called NAME."
  (or (cl-find name cmacs-ai-media-services :key #'symbol-name :test #'equal)
      (error "There is no service %S; there are %s" name
             (mapconcat #'symbol-name cmacs-ai-media-services ", "))))

(defun cmacs-ai-media-tools--mine (id)
  "The caller's job ID.
The same answer whether it is someone else's or does not exist."
  (or (cl-find id (cmacs-ai-media-jobs (cmacs-ai-media-tools--owner))
               :key #'cmacs-ai-media-job-id :test #'equal)
      (error "You have no job %s" id)))

(defun cmacs-ai-media-tools--line (job)
  "JOB in one line."
  (format "%s  %s  %s %s  %s%s" (cmacs-ai-media-job-id job)
          (cmacs-ai-media-job-state job) (cmacs-ai-media-job-service job)
          (or (cmacs-ai-media-job-model job) "") (cmacs-ai-media--cost-text job)
          (if (cmacs-ai-media-job-message job)
              (concat "  -- " (cmacs-ai-media-job-message job)) "")))

(defun cmacs-ai-media-tools--params (text)
  "The JSON object TEXT, checked, or nil."
  (when (and (stringp text) (not (string-blank-p text)))
    (let ((v (condition-case nil (json-parse-string text :object-type 'hash-table)
               (error nil))))
      (unless (hash-table-p v) (error "params is a JSON object, as text"))
      (when (gethash "workflow" v)
        (error "A workflow is the user's to choose, not a parameter"))
      ;; Each of these replaces what the user is shown: `operation' the
      ;; model, the rest the prompt (`caption' is ACE-Step's, and wins
      ;; over the prompt there).  The C gate checks the first four for
      ;; services that charge; here every service is held to all of them.
      (dolist (name '("operation" "prompt" "description" "action_description"
                      "caption"))
        (when (gethash name v)
          (error "%s is said by model or prompt, not by a parameter" name)))
      text)))

(cmacs-brigade-deftool media-submit
  "Ask for an image, a video, a 3D model, pixel art or music from a media
service: comfyui (the user's own server), acestep (music on the user's
own ACE-Step server: model song, lm or synth; the prompt is the
caption), higgsfield (images, video), meshy (3D: text-to-3d,
image-to-3d, ...) or pixellab (image, character-8, tileset-topdown,
...).  Returns the job's id.  A comfyui or acestep job starts at once.
Any other costs money and WAITS FOR THE USER to approve it in the
editor; tell them it is there, do not wait for it in a loop, and do not
ask again.  Look at it later with media_status and take the files with
media_fetch."
  ((service string "comfyui, acestep, higgsfield, meshy or pixellab")
   (prompt string "What to make")
   (model string "The model or operation; not for comfyui; for acestep song, lm or synth" :optional t)
   (params string "The service's own parameters, a JSON object as text" :optional t)
   (image string "A picture to start from, a file name; comfyui only" :optional t))
  :group 'media :destructive t
  :undo '(irreversible "a job that has started cannot be unstarted; media_cancel withdraws one that has not")
  (cmacs-ai-media-tools--ready)
  (let* ((svc (cmacs-ai-media-tools--service service))
         (image (and (stringp image) (not (string-empty-p image))
                     (expand-file-name image)))
         job)
    (when image
      (unless (eq svc 'comfyui)
        (error "Only the user may send one of their files to %s" service))
      (require 'cmacs-redact)
      (when (cmacs-redact-file-p image)
        (error "That file is not available")))
    (setq job (cmacs-ai-media-create svc model prompt
                                     :params (cmacs-ai-media-tools--params params)
                                     :image image
                                     :owner (cmacs-ai-media-tools--owner)))
    (if (cmacs-ai-media-charges-p svc)
        (format "Job %s is waiting for the user to approve it (it costs money). Nothing has been sent."
                (cmacs-ai-media-job-id job))
      (format "Job %s is %s." (cmacs-ai-media-job-id job)
              (cmacs-ai-media-job-state job)))))

(cmacs-brigade-deftool media-estimate
  "What a media job would cost, without asking for it.  Some services do
not say."
  ((service string "higgsfield, meshy, pixellab, comfyui or acestep")
   (model string "The model or operation")
   (prompt string "The prompt")
   (params string "The service's own parameters, a JSON object as text" :optional t))
  :group 'media :async t
  (cmacs-ai-media-tools--ready)
  (let ((svc (cmacs-ai-media-tools--service service)))
    (cond
     ((not (cmacs-ai-media-charges-p svc))
      (funcall done "Nothing: it is the user's own server."))
     ((eq svc 'higgsfield)
      ;; Pricing sends the prompt out, which is not an agent's to do.
      (funcall done "Higgsfield is asked for its price when the user looks at the job."))
     (t
      (cmacs-ai-media--estimate
       (cmacs-ai-media--client-for svc) model prompt
       (cmacs-ai-media-tools--params params)
       (lambda (answer)
         (funcall done (or (plist-get answer :error)
                           (cmacs-ai-media--price answer)))))))))

(cmacs-brigade-deftool media-list
  "The media jobs you asked for, newest first, and how each is doing."
  ()
  :group 'media
  (cmacs-ai-media-tools--ready)
  (let ((jobs (cmacs-ai-media-jobs (cmacs-ai-media-tools--owner))))
    (if jobs
        (mapconcat #'cmacs-ai-media-tools--line (seq-take jobs 50) "\n")
      "You have no media jobs.")))

(cmacs-brigade-deftool media-status
  "How one of your media jobs is doing: pending (waiting for the user),
submitting, queued, running, done, failed, refused, cancelled, or unknown
(the answer never came; it may exist and will not be sent again)."
  ((id string "The job's id, from media_submit"))
  :group 'media
  (cmacs-ai-media-tools--ready)
  (let ((job (cmacs-ai-media-tools--mine id)))
    (concat (cmacs-ai-media-tools--line job)
            (if (cmacs-ai-media-job-status job)
                (format "\nservice says: %s" (cmacs-ai-media-job-status job)) "")
            (if (cmacs-ai-media-job-files job)
                (concat "\nfiles:\n"
                        (mapconcat (lambda (f) (format "  %s  %s" (car f) (cdr f)))
                                   (cmacs-ai-media-job-files job) "\n"))
              ""))))

(cmacs-brigade-deftool media-fetch
  "The files of one of your finished media jobs, on this machine.
Downloads any that are missing and returns where they are."
  ((id string "The job's id"))
  :group 'media
  (cmacs-ai-media-tools--ready)
  (let ((job (cmacs-ai-media-tools--mine id)))
    (cond
     ((not (eq 'done (cmacs-ai-media-job-state job)))
      (format "It is %s." (cmacs-ai-media-job-state job)))
     ((cl-every (lambda (r)
                  (let ((f (cdr (assoc (car r) (cmacs-ai-media-job-files job)))))
                    (and f (file-exists-p f))))
                (cmacs-ai-media-job-results job))
      (mapconcat (lambda (f) (format "%s  %s" (car f) (cdr f)))
                 (cmacs-ai-media-job-files job) "\n"))
     (t (cmacs-ai-media-fetch job)
        "Downloading; ask again in a moment."))))

(cmacs-brigade-deftool media-cancel
  "Withdraw one of your media jobs that is waiting for approval, or ask
the service to cancel one that has not started."
  ((id string "The job's id"))
  :group 'media :destructive t
  :undo '(irreversible "a withdrawn job has to be asked for again")
  (cmacs-ai-media-tools--ready)
  (let ((job (cmacs-ai-media-tools--mine id)))
    (cmacs-ai-media-cancel id)
    (format "%s is %s." id (cmacs-ai-media-job-state job))))

(provide 'cmacs-ai-media-tools)

;;; cmacs-ai-media-tools.el ends here
