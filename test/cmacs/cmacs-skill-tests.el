;;; cmacs-skill-tests.el --- the /cmacs agent skill stays in sync  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `skills/cmacs' is the agent-facing map of everything cmacs adds to
;; GNU Emacs.  A map that silently misses a subsystem is worse than no
;; map: an agent reads it, concludes the feature does not exist, and
;; reimplements it.  So:
;;
;; - every configure-time feature name in `cmacs_feature_names[]'
;;   (cmacs/core/cmacs-features.c, the single source of truth for what
;;   can be compiled in) must appear, as a `code span', in SKILL.md's
;;   routing table -- adding a `--with-cmacs-<name>' without a skill row
;;   fails here;
;; - admin/cmacs-skill-check.sh (frontmatter, links, ShellCheck) passes;
;; - skills/install-skill.sh installs, reinstalls, archives a collision,
;;   leaves a foreign checkout's link alone and uninstalls, all inside a
;;   throwaway HOME -- never the real one;
;; - SKILL.md's `synced-to:' line names a commit, and
;;   admin/cmacs-skill-drift.sh lists what changed after it (outside
;;   skills/) and moves it with --stamp -- checked in a throwaway repo.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defun cmacs-skill-tests--root ()
  "The source tree root, or nil."
  (let ((roots (list (and load-file-name
                          (expand-file-name
                           "../.." (file-name-directory load-file-name)))
                     source-directory
                     default-directory)))
    (cl-loop for r in roots
             when (and r (file-readable-p
                          (expand-file-name "skills/cmacs/SKILL.md" r)))
             return (file-name-as-directory r))))

(defun cmacs-skill-tests--feature-names (root)
  "Every name in `cmacs_feature_names[]' under ROOT."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "cmacs/core/cmacs-features.c" root))
    (goto-char (point-min))
    (when (re-search-forward "cmacs_feature_names\\[\\][^{]*{" nil t)
      (let ((end (save-excursion (re-search-forward "^};" nil t)))
            (names nil))
        (while (re-search-forward "\"\\([a-z0-9-]+\\)\"" end t)
          (push (match-string 1) names))
        (delete-dups (nreverse names))))))

(defun cmacs-skill-tests--routing-table (root)
  "The text of SKILL.md's routing section under ROOT."
  (with-temp-buffer
    (insert-file-contents (expand-file-name "skills/cmacs/SKILL.md" root))
    (goto-char (point-min))
    (should (re-search-forward "^## Feature routing" nil t))
    (buffer-substring (point)
                      (or (re-search-forward "^## " nil t) (point-max)))))

(ert-deftest cmacs-skill-test-every-feature-has-a-row ()
  "Each compiled-in feature name is routed somewhere in SKILL.md."
  (let ((root (cmacs-skill-tests--root)))
    (skip-unless root)
    (let* ((names (cmacs-skill-tests--feature-names root))
           (table (cmacs-skill-tests--routing-table root))
           (missing (cl-remove-if
                     (lambda (n) (string-search (format "`%s`" n) table))
                     names)))
      (should (> (length names) 30))
      (should (equal missing nil)))))

(ert-deftest cmacs-skill-test-bundle-validates ()
  "admin/cmacs-skill-check.sh reports no errors."
  (let ((root (cmacs-skill-tests--root)))
    (skip-unless (and root (executable-find "bash")))
    (let ((default-directory root))
      (with-temp-buffer
        (let ((status (call-process "bash" nil t nil
                                    "admin/cmacs-skill-check.sh"
                                    "skills/cmacs")))
          (unless (eq status 0) (message "%s" (buffer-string)))
          (should (eq status 0)))))))

(defun cmacs-skill-tests--install (root home &rest args)
  "Run the installer from ROOT with HOME, passing ARGS; return exit status."
  ;; Expand while HOME is still the real one: with HOME rebound, a
  ;; `~' in `default-directory' or ROOT would resolve inside the
  ;; throwaway home.
  (setq root (file-truename root))
  (let ((default-directory (file-name-as-directory root))
        (process-environment
         (append (list (concat "HOME=" home)
                       "AGENTS_HOME" "CLAUDE_DIR" "GROK_DIR"
                       "SKILLS_LINK" "FORCE")
                 process-environment)))
    (with-temp-buffer
      (let ((status (apply #'call-process "bash" nil t nil
                           (expand-file-name "skills/install-skill.sh" root)
                           args)))
        (unless (eq status 0) (message "%s" (buffer-string)))
        status))))

(ert-deftest cmacs-skill-test-installer-round-trip ()
  "Install, reinstall, collision, foreign link and uninstall in a temp HOME."
  (let ((root (cmacs-skill-tests--root)))
    (skip-unless (and root (executable-find "bash")))
    (let* ((home (file-truename (make-temp-file "cmacs-skill-home " t)))
           (shared (expand-file-name ".agents/skills/cmacs" home))
           (claude (expand-file-name ".claude/skills/cmacs" home))
           (grok (expand-file-name ".grok/skills/cmacs" home))
           (backups (expand-file-name ".agents/.agent-skills-backups" home)))
      (unwind-protect
          (progn
            ;; A pre-existing real directory where the Claude link goes
            ;; must be archived, not deleted.
            (make-directory claude t)
            (should (eq 0 (cmacs-skill-tests--install root home "install")))
            (should (file-regular-p (expand-file-name "SKILL.md" shared)))
            (should-not (file-symlink-p shared))
            (should (equal (file-truename claude) (file-truename shared)))
            (should (equal (file-truename grok) (file-truename shared)))
            (should (file-directory-p backups))
            ;; Reinstall is idempotent for the links.
            (should (eq 0 (cmacs-skill-tests--install root home "install")))
            (should (file-symlink-p claude))
            ;; A dep skill linked into another checkout is kept.
            (let* ((elsewhere (make-temp-file "other-checkout" t))
                   (dep (expand-file-name ".agents/skills/gowl-msg" home)))
              (make-directory (file-name-directory dep) t)
              (make-symbolic-link elsewhere dep)
              (should (eq 0 (cmacs-skill-tests--install root home
                                                        "install" "all")))
              (should (equal (file-truename dep) (file-truename elsewhere)))
              (delete-directory elsewhere t))
            ;; Uninstall removes links and archives the owned copy.
            (should (eq 0 (cmacs-skill-tests--install root home
                                                      "uninstall" "all")))
            (should-not (file-exists-p shared))
            (should-not (file-symlink-p claude))
            (should-not (file-symlink-p grok)))
        (delete-directory home t)))))

(provide 'cmacs-skill-tests)

(defun cmacs-skill-tests--git (dir &rest args)
  "Run git ARGS in DIR with a fixed identity; return trimmed stdout."
  (with-temp-buffer
    (let ((process-environment
           (append '("GIT_AUTHOR_NAME=t" "GIT_AUTHOR_EMAIL=t@t"
                     "GIT_COMMITTER_NAME=t" "GIT_COMMITTER_EMAIL=t@t"
                     "GIT_CONFIG_NOSYSTEM=1" "GIT_CONFIG_GLOBAL=/dev/null")
                   process-environment))
          (default-directory (file-name-as-directory dir)))
      (unless (zerop (apply #'call-process "git" nil t nil args))
        (error "git %S failed: %s" args (buffer-string)))
      (string-trim (buffer-string)))))

(ert-deftest cmacs-skill-test-drift-and-stamp ()
  "drift lists only non-skill changes after synced-to; --stamp moves it."
  (let ((root (cmacs-skill-tests--root)))
    (skip-unless (and root (executable-find "git")))
    (setq root (file-truename root))
    (let ((repo (file-truename (make-temp-file "cmacs-skill-drift " t))))
      (unwind-protect
          (let* ((script (expand-file-name "admin/cmacs-skill-drift.sh" repo))
                 (skill (expand-file-name "skills/cmacs/SKILL.md" repo))
                 (run (lambda (&rest args)
                        (with-temp-buffer
                          (list (apply #'call-process script nil t nil args)
                                (buffer-string))))))
            (make-directory (file-name-directory script) t)
            (make-directory (file-name-directory skill) t)
            (copy-file (expand-file-name "admin/cmacs-skill-drift.sh" root)
                       script)
            (set-file-modes script #o755)
            (cmacs-skill-tests--git repo "init" "-q")
            (with-temp-file skill
              (insert "x\nsynced-to: " (make-string 40 ?0)
                      "\nsynced-on: 2000-01-01\n"))
            (cmacs-skill-tests--git repo "add" "-A")
            (cmacs-skill-tests--git repo "commit" "-qm" "base")
            (let ((base (cmacs-skill-tests--git repo "rev-parse" "HEAD")))
              ;; Stamp the base, then change one source file and the
              ;; skill: only the source change is drift.
              (should (zerop (car (funcall run "--stamp"))))
              (should (equal (string-trim (cadr (funcall run "--since")))
                             base))
              (cmacs-skill-tests--git repo "commit" "-qam" "stamp")
              (with-temp-file (expand-file-name "feature.c" repo)
                (insert "int x;\n"))
              (with-temp-file skill
                (insert-file-contents skill)
                (goto-char (point-max))
                (insert "more\n"))
              (cmacs-skill-tests--git repo "add" "-A")
              (cmacs-skill-tests--git repo "commit" "-qm" "feat: x")
              (let ((stat (funcall run "--stat")))
                (should (zerop (car stat)))
                (should (string-match-p "feature\\.c" (cadr stat)))
                (should-not (string-match-p "SKILL\\.md" (cadr stat))))
              (should (string-match-p "feat: x" (cadr (funcall run "--log"))))
              ;; Moving the stamp to HEAD leaves no drift.
              (should (zerop (car (funcall run "--stamp"))))
              (should (equal (string-trim (cadr (funcall run "--since")))
                             (cmacs-skill-tests--git repo "rev-parse" "HEAD")))
              (should (string-empty-p
                       (string-trim (cadr (funcall run "--log")))))
              ;; A stamp that names no commit is refused.
              (with-temp-file skill
                (insert "synced-to: " (make-string 40 ?f) "\n"))
              (should-not (zerop (car (funcall run "--since"))))))
        (delete-directory repo t)))))

;;; cmacs-skill-tests.el ends here
