;;; cmacs-brigade-isolation.el --- Where an agent may make a mess  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Three shipped backends -- `none', `worktree' and `podman' -- all
;; registered through the same public API a user would use to add a
;; fourth.
;;
;; Worktrees go outside the repository being worked on.  A worktree under
;; the repo is walked by every other agent's `rg' and `find', which turns
;; every search into duplicate hits across sibling checkouts and quietly
;; degrades everything.
;;
;; Every teardown tolerates being called twice and being called after a
;; prepare that failed halfway, because it runs from an unwind path --
;; which is exactly when the state is least predictable, and a backend
;; that only cleans up after a tidy success is one that leaks after every
;; interesting failure.

;;; Code:

(require 'cmacs-brigade)
(require 'cmacs-brigade-registry)
(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-brigade-log)

(defcustom cmacs-brigade-podman-image "fedora:latest"
  "Container image used by the `podman' isolation backend."
  :type 'string
  :group 'cmacs-brigade)

(defcustom cmacs-brigade-podman-program "podman"
  "Container program.  Podman rather than docker: rootless by default."
  :type 'string
  :group 'cmacs-brigade)

(defcustom cmacs-brigade-worktree-build nil
  "Whether an agent worktree is expected to be buildable.

Off by default.  A fresh worktree of a large C project needs a full
rebuild before anything compiles, which for cmacs is roughly twenty
minutes -- worth paying deliberately, never by accident because an agent
happened to be given a worktree."
  :type 'boolean
  :group 'cmacs-brigade)


;;;; none

(defun cmacs-brigade-isolation--none-prepare (_agent-id)
  (list :cwd default-directory :env nil))

(cmacs-brigade-register-isolation
 :name 'none
 :prepare #'cmacs-brigade-isolation--none-prepare
 :teardown #'ignore
 :describe (lambda () "no isolation"))


;;;; worktree

(defun cmacs-brigade-isolation--worktree-path (agent-id)
  (expand-file-name (format "agent-%s" agent-id)
                    cmacs-brigade-worktree-root))

(defvar cmacs-brigade-isolation--worktrees (make-hash-table :test 'equal)
  "Agent id -> the worktree made for it.
A plist of :repo, :dest, :branch, :base, and :kept once a teardown has
decided to leave it.  Recorded because by teardown the current buffer
says nothing about which repository the agent worked in.")

(defun cmacs-brigade-isolation--git (dir &rest args)
  "Run git ARGS in DIR.  Return its output, trimmed, or nil if it failed."
  (with-temp-buffer
    (let ((default-directory (file-name-as-directory dir))
          ;; An Emacs that is somebody's GIT_EDITOR inherited a
          ;; repository in its environment, and that would win over DIR.
          (process-environment (append '("GIT_DIR" "GIT_WORK_TREE"
                                         "GIT_INDEX_FILE")
                                       process-environment)))
      (when (eql 0 (ignore-errors
                     (apply #'call-process "git" nil '(t nil) nil args)))
        (string-trim (buffer-string))))))

(defun cmacs-brigade-isolation--worktree-of (dest)
  "Return the git directory DEST is a worktree of, or nil."
  (when-let* ((top (and (file-directory-p dest)
                        (cmacs-brigade-isolation--git
                         dest "rev-parse" "--show-toplevel")))
              ((file-equal-p top dest)))
    (cmacs-brigade-isolation--git
     dest "rev-parse" "--path-format=absolute" "--git-common-dir")))

(defun cmacs-brigade-isolation--worktree-work (tree)
  "Say what removing TREE and its branch would destroy, or nil for nothing.

Every question git cannot answer counts as work: the cost of a wrong
\"yes\" is a directory to delete by hand, and of a wrong \"no\" the
agent's work."
  (let* ((repo (plist-get tree :repo))
         (dest (plist-get tree :dest))
         (branch (plist-get tree :branch))
         (ref (concat "refs/heads/" branch))
         (there (file-exists-p dest))
         (ours (and there (cmacs-brigade-isolation--worktree-of dest)))
         (dirty (and ours (cmacs-brigade-isolation--git
                           dest "status" "--porcelain"
                           "--untracked-files=normal"
                           "--ignore-submodules=none")))
         ;; The worktree's own HEAD as well as the branch: an agent may
         ;; have committed on a detached one.
         (tips (delq nil (list (and ours (cmacs-brigade-isolation--git
                                          dest "rev-parse" "HEAD"))
                               (cmacs-brigade-isolation--git
                                repo "rev-parse" "--verify" "--quiet" ref)))))
    (cond
     ((and there (not ours))
      (unless (and (file-directory-p dest) (directory-empty-p dest))
        "it is not a git worktree any more"))
     ((and ours (not (equal dirty "")))
      "it has uncommitted changes")
     (tips
      ;; Commits no other branch, tag or checkout reaches.  Without
      ;; `--single-worktree' git counts the HEAD of the very worktree in
      ;; question as another place that has them.
      (let ((own (apply #'cmacs-brigade-isolation--git repo
                        "rev-list" "--count"
                        (append tips
                                (list "--not" "HEAD")
                                (when-let* ((base (plist-get tree :base)))
                                  (list base))
                                (list (concat "--exclude=" ref)
                                      "--exclude=refs/stash"
                                      "--single-worktree" "--all")))))
        (unless (equal own "0")
          "it has commits that are on no other branch"))))))

(defun cmacs-brigade-isolation--worktree-put-away (agent-id tree)
  "Remove TREE, AGENT-ID's worktree, and its branch if no work is lost.
Otherwise keep both and say where they are.  Return non-nil when kept."
  (let* ((repo (plist-get tree :repo))
         (dest (plist-get tree :dest))
         (branch (plist-get tree :branch))
         (work (cmacs-brigade-isolation--worktree-work tree)))
    (unless work
      ;; `--force' because git refuses to remove a checkout with
      ;; submodules without it, clean or not.  Also for a directory that
      ;; is gone already: this is what clears git's record of it.
      (cmacs-brigade-isolation--git repo "worktree" "remove" "--force" dest)
      ;; Not recursive: what git would not remove is not ours to.
      (when (file-directory-p dest) (ignore-errors (delete-directory dest)))
      (if (file-exists-p dest)
          (setq work "git would not remove it")
        (cmacs-brigade-isolation--git repo "branch" "-D" branch)))
    (when work
      (let ((text (format "kept the worktree at %s (branch %s): %s"
                          (abbreviate-file-name dest) branch work)))
        (message "cmacs-brigade: %s: %s" agent-id text)
        ;; In the log too: at Emacs's exit nobody sees a message.
        (cmacs-brigade-log-append agent-id "state" :state "worktree-kept"
                                  :reason text))
      t)))

(defun cmacs-brigade-isolation--worktree-prepare (agent-id)
  "Create a git worktree for AGENT-ID and return where it should run.

It is made from the repository `default-directory' is in, which the
runner binds to the task's own directory.  A worktree left by an earlier
run of the same agent is removed only when that loses nothing; otherwise
it stays and this one gets a numbered name beside it."
  (unless (executable-find "git")
    (user-error "cmacs-brigade: worktree isolation needs git"))
  (when (file-remote-p default-directory)
    (user-error "cmacs-brigade: worktree isolation needs a local directory"))
  (let* ((repo (cmacs-brigade-isolation--git
                default-directory "rev-parse" "--show-toplevel"))
         (base (and repo (cmacs-brigade-isolation--git
                          repo "rev-parse" "--verify" "HEAD")))
         (path (cmacs-brigade-isolation--worktree-path agent-id))
         (n 1)
         dest branch)
    (unless (and repo (not (string-empty-p repo)))
      (user-error "cmacs-brigade: %s is not in a git repository"
                  (abbreviate-file-name default-directory)))
    (unless base
      (user-error "cmacs-brigade: %s has no commit to start from" repo))
    (make-directory cmacs-brigade-worktree-root t)
    (cmacs-brigade-isolation--worktree-teardown agent-id)
    (while (not dest)
      (let* ((suffix (if (= n 1) "" (format "-%d" n)))
             (try (concat path suffix))
             (name (format "brigade/%s%s" agent-id suffix))
             (tree (list :repo repo :dest try :branch name))
             (taken (lambda ()
                      (or (file-exists-p try)
                          (cmacs-brigade-isolation--git
                           repo "rev-parse" "--verify" "--quiet"
                           (concat "refs/heads/" name))))))
        ;; A leftover may be another repository's, so it is asked.
        (when (file-exists-p try)
          (cmacs-brigade-isolation--worktree-put-away
           agent-id
           (plist-put (copy-sequence tree) :repo
                      (or (cmacs-brigade-isolation--worktree-of try) repo))))
        ;; A branch with no worktree, from a half-finished teardown.
        (when (and (not (file-exists-p try)) (funcall taken))
          (cmacs-brigade-isolation--worktree-put-away agent-id tree))
        (if (funcall taken)
            (setq n (1+ n))
          (setq dest try branch name))))
    ;; Clears git's record of a worktree somebody deleted by hand, which
    ;; would refuse the path.  Not `worktree prune': that forgets every
    ;; missing worktree, the user's on an unmounted disk included.
    (cmacs-brigade-isolation--git repo "worktree" "remove" "--force" dest)
    (unless (cmacs-brigade-isolation--git
             repo "worktree" "add" "-b" branch dest base)
      (user-error "cmacs-brigade: could not create a worktree at %s" dest))
    (puthash agent-id (list :repo repo :dest dest :branch branch :base base)
             cmacs-brigade-isolation--worktrees)
    (list :cwd (file-name-as-directory dest)
          :env (list (cons "CMACS_BRIGADE_WORKTREE" dest)
                     (cons "CMACS_BRIGADE_BRANCH" branch)))))

(defun cmacs-brigade-isolation--worktree-teardown (agent-id)
  "Put AGENT-ID's worktree away.  Safe when it was never created.

Removed with its branch when the tree is clean and every commit is
reachable from somewhere else; otherwise both are kept and the user is
told where they are."
  (let* ((path (cmacs-brigade-isolation--worktree-path agent-id))
         (tree (or (gethash agent-id cmacs-brigade-isolation--worktrees)
                   ;; Made by an earlier Emacs: the directory knows whose
                   ;; it is.
                   (when-let* ((repo (cmacs-brigade-isolation--worktree-of
                                      path)))
                     (list :repo repo :dest path
                           :branch (format "brigade/%s" agent-id))))))
    ;; Said once: cancelling tears down twice.
    (when (and tree (not (plist-get tree :kept)))
      (if (cmacs-brigade-isolation--worktree-put-away agent-id tree)
          (puthash agent-id (append tree '(:kept t))
                   cmacs-brigade-isolation--worktrees)
        (remhash agent-id cmacs-brigade-isolation--worktrees)))))

(cmacs-brigade-register-isolation
 :name 'worktree
 :prepare #'cmacs-brigade-isolation--worktree-prepare
 :teardown #'cmacs-brigade-isolation--worktree-teardown
 :describe (lambda () "git worktree"))


;;;; podman

(defvar cmacs-brigade-isolation-podman-extra-args nil
  "Extra arguments for the `podman run' that starts an agent's container.
Bound around `cmacs-brigade-isolation--podman-prepare' by a provider that
builds on this one -- `desktop-podman' mounts its Wayland socket file
this way -- so that it need not carry a copy of the command.")

(defun cmacs-brigade-isolation--podman-name (agent-id)
  (format "cmacs-brigade-%s" agent-id))

(defun cmacs-brigade-isolation--podman-prepare (agent-id)
  "Start a container for AGENT-ID."
  (unless (executable-find cmacs-brigade-podman-program)
    (user-error "cmacs-brigade: container isolation needs %s"
                cmacs-brigade-podman-program))
  (let ((name (cmacs-brigade-isolation--podman-name agent-id)))
    (cmacs-brigade-isolation--podman-teardown agent-id)
    (unless (zerop (apply #'call-process cmacs-brigade-podman-program
                          nil nil nil
                          `("run" "-d" "--name" ,name
                            "--network" "none"
                            ,@cmacs-brigade-isolation-podman-extra-args
                            ,cmacs-brigade-podman-image
                            "sleep" "infinity")))
      (user-error "cmacs-brigade: could not start container %s" name))
    (list :cwd default-directory
          :env (list (cons "CMACS_BRIGADE_CONTAINER" name)))))

(defun cmacs-brigade-isolation--podman-teardown (agent-id)
  "Remove AGENT-ID's container if there is one."
  (when (executable-find cmacs-brigade-podman-program)
    (ignore-errors
      (call-process cmacs-brigade-podman-program nil nil nil
                    "rm" "-f" (cmacs-brigade-isolation--podman-name agent-id)))))

(cmacs-brigade-register-isolation
 :name 'podman
 :prepare #'cmacs-brigade-isolation--podman-prepare
 :teardown #'cmacs-brigade-isolation--podman-teardown
 :describe (lambda () "podman container"))


;;;; Dispatch

(defun cmacs-brigade-isolation-prepare (kind agent-id)
  "Prepare KIND isolation for AGENT-ID.  Returns a plist with :cwd/:env."
  (let ((iso (cmacs-brigade-registry-get 'isolation (or kind 'none))))
    (unless iso
      (user-error "cmacs-brigade: no isolation backend named %s" kind))
    (funcall (plist-get iso :prepare) agent-id)))

(defun cmacs-brigade-isolation-teardown (kind agent-id)
  "Tear down KIND isolation for AGENT-ID.  Never signals."
  (let ((iso (cmacs-brigade-registry-get 'isolation (or kind 'none))))
    (when iso
      (condition-case err
          (funcall (or (plist-get iso :teardown) #'ignore) agent-id)
        (error
         ;; Teardown failing must not mask whatever failure brought us
         ;; here; report and continue.
         (message "cmacs-brigade: %s teardown for %s failed: %s"
                  kind agent-id (error-message-string err)))))))

(defun cmacs-brigade-isolation-available-p (kind)
  "Return non-nil when KIND isolation can actually run here."
  (pcase kind
    ('none t)
    ('worktree (and (executable-find "git") t))
    ('podman (and (executable-find cmacs-brigade-podman-program) t))
    (_ (and (cmacs-brigade-registry-get 'isolation kind) t))))

(provide 'cmacs-brigade-isolation)

;; The `desktop', `desktop-worktree' and `desktop-podman' providers.
;; After the `provide', because that file builds on the functions above
;; and asks for this one when it needs them.
(require 'cmacs-brigade-desktop nil 'noerror)

;;; cmacs-brigade-isolation.el ends here
