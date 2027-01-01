;;; cmacs-packaging-tests.el --- building, installing and updating cmacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The scripts and make rules between a source tree and an installed
;; cmacs.  Everything here runs on scratch directories: the installer is
;; given --prefix and a fake `podman' that hands out a directory, so no
;; image is pulled, nothing is mounted and / is never written.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)

(defconst cmacs-packaging-tests--root
  (expand-file-name "../.." (file-name-directory
                             (or load-file-name buffer-file-name)))
  "The cmacs source tree.")

(defconst cmacs-packaging-tests--old-pam-sha256
  "a8651a80cdb2ccdc099205a0214192e1614c978a0bf7a757731591b647ae7ace"
  "Checksum of the only etc/pam.d/gowl shipped before container-etc-sums.")

(defun cmacs-packaging-tests--file (name)
  "NAME in the source tree, absolute."
  (expand-file-name name cmacs-packaging-tests--root))

(defun cmacs-packaging-tests--text (file)
  "The contents of FILE, absolute or relative to the source tree."
  (with-temp-buffer
    (insert-file-contents (cmacs-packaging-tests--file file))
    (buffer-string)))

(defun cmacs-packaging-tests--write (file text &optional mode)
  "Write TEXT to FILE, creating its directory; MODE defaults to #o644."
  (make-directory (file-name-directory file) t)
  (write-region text nil file nil 'silent)
  (set-file-modes file (or mode #o644)))

(defmacro cmacs-packaging-tests--with-dir (var &rest body)
  "Run BODY with VAR bound to a scratch directory, deleted afterwards."
  (declare (indent 1) (debug (symbolp body)))
  `(let ((,var (file-truename (make-temp-file "cmacs-packaging-" t))))
     (unwind-protect (progn ,@body)
       (delete-directory ,var t))))

(defun cmacs-packaging-tests--run (env program &rest args)
  "Run PROGRAM with ARGS and ENV prepended; return (STATUS . OUTPUT)."
  (with-temp-buffer
    (let* ((process-environment (append env process-environment))
           (status (apply #'call-process program nil t nil args)))
      (cons status (buffer-string)))))

;;; The container installer

(defun cmacs-packaging-tests--image (dir files)
  "Make DIR an image root holding FILES, an alist of name to contents.
A contents of (link TARGET) makes a symlink.  Like a real image it also
has the ld.so configuration, unless its name is \"no-etc\"."
  (unless (equal (file-name-nondirectory dir) "no-etc")
    (cmacs-packaging-tests--write
     (expand-file-name "etc/ld.so.conf.d/cmacs.conf" dir)
     "/usr/lib64/cmacs\n"))
  (dolist (f files)
    (let ((path (expand-file-name (car f) dir)))
      (if (consp (cdr f))
          (progn (make-directory (file-name-directory path) t)
                 (make-symbolic-link (cadr (cdr f)) path t))
        (cmacs-packaging-tests--write path (cdr f)))))
  (cmacs-packaging-tests--write
   (expand-file-name "usr/share/cmacs/container-release" dir)
   (format "distro=fedora\nrelease=44\narch=x86_64\nversion=1\nbuilt=%s\n"
           (file-name-nondirectory dir))))

(defun cmacs-packaging-tests--install (scratch image dest &rest args)
  "Install the directory IMAGE into DEST through a fake podman in SCRATCH."
  (let ((bin (expand-file-name "bin" scratch)))
    (cmacs-packaging-tests--write
     (expand-file-name "podman" bin)
     "#!/bin/sh
case \"$1\" in
	create) echo fake ;;
	mount)  echo \"$CMACS_FAKE_IMAGE\" ;;
	umount|rm) ;;
	*) echo \"podman $1 is not allowed in a test\" >&2; exit 97 ;;
esac
" #o755)
    (apply #'cmacs-packaging-tests--run
           (list (concat "PATH=" bin path-separator (getenv "PATH"))
                 (concat "CMACS_FAKE_IMAGE=" image)
                 "CMACS_INSTALL_IN_USERNS=1")
           (cmacs-packaging-tests--file "install-from-container")
           "--local" "--prefix" dest args)))

(defmacro cmacs-packaging-tests--with-installer (&rest body)
  "Run BODY with `scratch' and `dest' bound, and the local function `install'.
\(install NAME FILES ARGS...) installs an image and returns the output."
  (declare (indent 0) (debug t))
  `(cmacs-packaging-tests--with-dir scratch
     (let ((dest (expand-file-name "dest" scratch)))
       (make-directory dest)
       (cl-flet ((install (name files &rest args)
                   (let ((image (expand-file-name name scratch)))
                     (cmacs-packaging-tests--image image files)
                     (let ((r (apply #'cmacs-packaging-tests--install
                                     scratch image dest args)))
                       (unless (equal (car r) 0)
                         (ert-fail (list 'installer-failed r)))
                       (cdr r))))
                 (in (name) (expand-file-name name dest)))
         ,@body))))

(ert-deftest cmacs-packaging-install-never-writes-into-a-file ()
  "An update replaces a file; whoever holds the old one keeps it.
Written in place, a running emacs is \"Text file busy\" and a mapped
library changes under the program using it."
  (cmacs-packaging-tests--with-installer
    (install "one" '(("usr/lib64/libx.so" . "old library")))
    ;; An open descriptor, not a second hard link: `cp -a' unlinks a file
    ;; with several links by itself, and that hid the bug from this test.
    (let* ((output "")
           (reader (make-process
                    :name "holds-the-old-file" :connection-type 'pipe
                    :command (list "sh" "-c"
                                   "exec 3<\"$1\"; echo ready; read x; cat <&3"
                                   "sh" (in "usr/lib64/libx.so"))
                    :sentinel #'ignore
                    :filter (lambda (_p s) (setq output (concat output s))))))
      (unwind-protect
          (progn
            (with-timeout (10 (ert-fail "the reader never started"))
              (while (not (string-match-p "ready" output))
                (accept-process-output reader 0.1)))
            (install "two" '(("usr/lib64/libx.so" . "new library")))
            (process-send-string reader "go\n")
            (with-timeout (10 (ert-fail "the reader never answered"))
              (while (process-live-p reader)
                (accept-process-output reader 0.1)))
            (accept-process-output reader 0.1))
        (when (process-live-p reader) (delete-process reader)))
      (should (equal output "ready\nold library"))
      (should (equal (cmacs-packaging-tests--text (in "usr/lib64/libx.so"))
                     "new library")))))

(ert-deftest cmacs-packaging-install-does-not-write-through-symlinks ()
  "A symlink where the image has a file is replaced, its target untouched."
  (cmacs-packaging-tests--with-installer
    (cmacs-packaging-tests--write (in "elsewhere/precious") "mine")
    (make-directory (in "usr/bin") t)
    (make-symbolic-link "../../elsewhere/precious" (in "usr/bin/emacs"))
    (install "one" '(("usr/bin/emacs" . "new binary")))
    (should (equal (cmacs-packaging-tests--text (in "elsewhere/precious"))
                   "mine"))
    (should-not (file-symlink-p (in "usr/bin/emacs")))
    (should (equal (cmacs-packaging-tests--text (in "usr/bin/emacs"))
                   "new binary"))))

(ert-deftest cmacs-packaging-install-follows-a-directory-symlink ()
  "Arch's /usr/lib64 is a symlink to lib: the image's directory merges into it."
  (cmacs-packaging-tests--with-installer
    (make-directory (in "usr/lib") t)
    (make-symbolic-link "lib" (in "usr/lib64"))
    (install "one" '(("usr/lib64/cmacs/libx.so" . "library")))
    (should (equal (file-symlink-p (in "usr/lib64")) "lib"))
    (should (equal (cmacs-packaging-tests--text (in "usr/lib/cmacs/libx.so"))
                   "library"))))

(ert-deftest cmacs-packaging-install-prunes-what-the-image-dropped ()
  "Only files of the last manifest that the new image lacks are deleted."
  (cmacs-packaging-tests--with-installer
    (install "one" '(("usr/lib64/keep.so" . "1") ("usr/lib64/gone.so" . "1")
                     ("usr/lib64/link.so" link "gone.so")))
    (cmacs-packaging-tests--write (in "usr/lib64/yours.so") "yours")
    (install "two" '(("usr/lib64/keep.so" . "2")))
    (should (file-exists-p (in "usr/lib64/keep.so")))
    (should (file-exists-p (in "usr/lib64/yours.so")))
    (should-not (file-exists-p (in "usr/lib64/gone.so")))
    (should-not (file-symlink-p (in "usr/lib64/link.so")))))

(ert-deftest cmacs-packaging-prune-knows-lib64-is-lib ()
  "A file that moved between two names of one directory is not deleted.
It was just installed there; the old manifest merely spells it otherwise."
  (cmacs-packaging-tests--with-installer
    (make-directory (in "usr/lib") t)
    (make-symbolic-link "lib" (in "usr/lib64"))
    (install "one" '(("usr/lib64/bacon/modules/m.so" . "old")
                     ("usr/lib64/gone.so" . "old")))
    (install "two" '(("usr/lib/bacon/modules/m.so" . "new")))
    (should (equal (cmacs-packaging-tests--text
                    (in "usr/lib/bacon/modules/m.so"))
                   "new"))
    (should-not (file-exists-p (in "usr/lib/gone.so")))))

(ert-deftest cmacs-packaging-install-keeps-an-edited-etc-file ()
  "An edited /etc file stays, with the image's version beside it."
  (cmacs-packaging-tests--with-installer
    (install "one" '(("usr/bin/x" . "1") ("etc/a.conf" . "one")
                     ("etc/b.conf" . "one") ("etc/c.conf" . "one")))
    (cmacs-packaging-tests--write (in "etc/b.conf") "edited")
    (delete-file (in "etc/c.conf"))
    (cmacs-packaging-tests--write (in "etc/admin.conf") "admin")
    (make-symbolic-link "admin.conf" (in "etc/c.conf"))
    (should (string-match-p
             "/etc/b\\.conf\\.cmacs-new"
             (install "dry" '(("usr/bin/x" . "2") ("etc/a.conf" . "two")
                              ("etc/b.conf" . "two") ("etc/c.conf" . "two"))
                      "--dry-run")))
    (should-not (file-exists-p (in "etc/b.conf.cmacs-new")))
    (install "two" '(("usr/bin/x" . "2") ("etc/a.conf" . "two")
                     ("etc/b.conf" . "two") ("etc/c.conf" . "two")))
    ;; Untouched since the last install: updated.
    (should (equal (cmacs-packaging-tests--text (in "etc/a.conf")) "two"))
    (should-not (file-exists-p (in "etc/a.conf.cmacs-new")))
    ;; Edited, or made a symlink: kept.
    (should (equal (cmacs-packaging-tests--text (in "etc/b.conf")) "edited"))
    (should (equal (cmacs-packaging-tests--text (in "etc/b.conf.cmacs-new"))
                   "two"))
    (should (equal (file-symlink-p (in "etc/c.conf")) "admin.conf"))
    (should (equal (cmacs-packaging-tests--text (in "etc/admin.conf"))
                   "admin"))
    ;; Adopting the new version resumes the updates, and drops the copy.
    (rename-file (in "etc/b.conf.cmacs-new") (in "etc/b.conf") t)
    (install "three" '(("usr/bin/x" . "3") ("etc/b.conf" . "three")))
    (should (equal (cmacs-packaging-tests--text (in "etc/b.conf")) "three"))
    (should-not (file-exists-p (in "etc/b.conf.cmacs-new")))
    (should-not (file-exists-p (in "etc/c.conf.cmacs-new")))
    ;; Dropped by the image: gone when unedited, kept when not ours.
    (should-not (file-exists-p (in "etc/a.conf")))
    (should (file-symlink-p (in "etc/c.conf")))))

(ert-deftest cmacs-packaging-install-first-update-without-checksums ()
  "An install that predates the checksums keeps what it cannot vouch for."
  (cmacs-packaging-tests--with-installer
    (cmacs-packaging-tests--write (in "etc/a.conf") "who wrote this?")
    (install "one" '(("usr/bin/x" . "1") ("etc/a.conf" . "one")))
    (should (equal (cmacs-packaging-tests--text (in "etc/a.conf"))
                   "who wrote this?"))
    (should (equal (cmacs-packaging-tests--text (in "etc/a.conf.cmacs-new"))
                   "one")))
  ;; The one exception is the PAM profile, whose only old version is known.
  (should (string-match-p (concat cmacs-packaging-tests--old-pam-sha256
                                  "  etc/pam\\.d/gowl")
                          (cmacs-packaging-tests--text
                           "install-from-container"))))

(ert-deftest cmacs-packaging-install-image-without-etc ()
  "An image with only /usr installs; it used to stop without a word."
  (cmacs-packaging-tests--with-installer
    (install "no-etc" '(("usr/bin/x" . "1")))
    (should (equal (cmacs-packaging-tests--text (in "usr/bin/x")) "1"))
    (should-not (file-exists-p (in "etc")))))

(defun cmacs-packaging-tests--functions (file &rest names)
  "The shell functions NAMES of the script FILE, as text."
  (with-temp-buffer
    (insert (cmacs-packaging-tests--text file))
    (mapconcat (lambda (name)
                 (goto-char (point-min))
                 (re-search-forward (format "^%s () {\n" name))
                 (buffer-substring (match-beginning 0)
                                   (progn (re-search-forward "^}\n")
                                          (point))))
               names "")))

(defun cmacs-packaging-tests--shell (env script &rest args)
  "Run SCRIPT with bash, ENV and ARGS; return (STATUS . OUTPUT)."
  (apply #'cmacs-packaging-tests--run env "bash" "-c"
         (concat "set -euo pipefail\n" script) "bash" args))

(ert-deftest cmacs-packaging-install-leaves-the-info-directory ()
  "The system's Info directory gains the manuals and loses nothing."
  (cmacs-packaging-tests--with-installer
    (cmacs-packaging-tests--write
     (in "usr/share/info/dir")
     "This is the file .../info/dir\n\n\037\nFile: dir\tNode: Top\n\n* Menu:\n\nTheirs\n* Sed: (sed).  Theirs.\n")
    (let ((manual (lambda (name)
                    (format "INFO-DIR-SECTION Emacs\nSTART-INFO-DIR-ENTRY\n* %s: (%s).  Ours.\nEND-INFO-DIR-ENTRY\n\n\037\nFile: %s.info, Node: Top\n\n%s\n"
                            name name name name)))
          (dir (lambda () (cmacs-packaging-tests--text
                           (in "usr/share/info/dir")))))
      (install "one" `(("usr/share/info/dir" . "the image's own")
                       ("usr/share/info/cmacs.info" . ,(funcall manual "Cmacs"))
                       ("usr/share/info/gone.info" . ,(funcall manual "Gone"))))
      (should (string-match-p "\\* Sed: (sed)" (funcall dir)))
      (when (executable-find "install-info")
        (should (string-match-p "\\* Cmacs: (Cmacs)" (funcall dir)))
        (should (string-match-p "\\* Gone: (Gone)" (funcall dir))))
      ;; A manifest of an older installer lists it, and it is still not ours.
      (let ((manifest (in "usr/share/cmacs/container-manifest")))
        (should-not (string-match-p "info/dir$"
                                    (cmacs-packaging-tests--text manifest)))
        (cmacs-packaging-tests--write
         manifest (concat (cmacs-packaging-tests--text manifest)
                          "usr/share/info/dir\n")))
      (install "two" `(("usr/share/info/cmacs.info"
                        . ,(funcall manual "Cmacs"))))
      (should (string-match-p "\\* Sed: (sed)" (funcall dir)))
      (should-not (file-exists-p (in "usr/share/info/gone.info")))
      (should-not (string-match-p "\\* Gone: (Gone)" (funcall dir))))))

(ert-deftest cmacs-packaging-install-asks-for-root-first ()
  "Without root, installing to / stops before podman is touched.
Inside `podman unshare' everybody is root, so asking there said yes."
  (skip-unless (/= 0 (user-uid)))
  (cmacs-packaging-tests--with-dir scratch
    (let ((bin (expand-file-name "bin" scratch)))
      (cmacs-packaging-tests--write (expand-file-name "podman" bin)
                                    "#!/bin/sh\necho PODMAN \"$@\"\nexit 9\n"
                                    #o755)
      (let ((r (cmacs-packaging-tests--run
                (list (concat "PATH=" bin path-separator (getenv "PATH")))
                (cmacs-packaging-tests--file "install-from-container")
                "--local" "44")))
        (should (equal (car r) 1))
        (should (string-match-p "needs root" (cdr r)))
        (should-not (string-match-p "PODMAN" (cdr r)))))))

(ert-deftest cmacs-packaging-install-knows-ubuntu-derivatives ()
  "Mint, Zorin and elementary take the image of the Ubuntu under them."
  (cmacs-packaging-tests--with-dir scratch
    (let ((os (expand-file-name "os-release" scratch))
          (script (concat (cmacs-packaging-tests--functions
                           "install-from-container"
                           "ubuntu_release" "detect_target" "host_release")
                          "OS_RELEASE=\"$1\"\ndetect_target; host_release\n")))
      (pcase-dolist
          (`(,text . ,wanted)
           '(("ID=linuxmint\nID_LIKE=\"ubuntu debian\"\nVERSION_ID=\"22.1\"\nUBUNTU_CODENAME=noble\n" . "24.04\n24.04\n")
             ("ID=zorin\nID_LIKE=\"ubuntu debian\"\nVERSION_ID=\"17\"\nUBUNTU_CODENAME=jammy\n" . "22.04\n22.04\n")
             ("ID=elementary\nID_LIKE=ubuntu\nVERSION_ID=\"8\"\nUBUNTU_CODENAME=noble\n" . "24.04\n24.04\n")
             ("ID=other\nID_LIKE=ubuntu\nVERSION_ID=\"3\"\nUBUNTU_CODENAME=noble\n" . "24.04\n24.04\n")
             ("ID=ubuntu\nVERSION_ID=\"26.04\"\nUBUNTU_CODENAME=resolute\n" . "26.04\n26.04\n")
             ("ID=immutablue\nID_LIKE=fedora\nVERSION_ID=44\n" . "44\n44\n")
             ("ID=omarchy\nID_LIKE=arch\n" . "arch\n\n")))
        (cmacs-packaging-tests--write os text)
        (should (equal (cmacs-packaging-tests--shell nil script os)
                       (cons 0 wanted))))
      ;; A release nobody has heard of is an error, not a made-up tag.
      (cmacs-packaging-tests--write
       os "ID=linuxmint\nVERSION_ID=\"99\"\nUBUNTU_CODENAME=zz_unknown\n")
      (should-not (equal 0 (car (cmacs-packaging-tests--shell
                                 nil script os)))))))

(ert-deftest cmacs-packaging-prune-asks-the-package-manager ()
  "A stale path that a package owns now is not deleted, on any distro."
  (cmacs-packaging-tests--with-dir scratch
    (let ((stale (expand-file-name "stale" scratch))
          (script (concat "DEST=\n"
                          (cmacs-packaging-tests--functions
                           "install-from-container"
                           "resolve_dirs" "owned_by_packages")
                          "owned_by_packages \"$1\"\n")))
      (cmacs-packaging-tests--write
       stale "usr/lib/zq/libwayland.so.0\nusr/lib/zq/ours.so\nusr/share/zq/a b\n")
      (pcase-dolist
          (`(,name . ,text)
           ;; dpkg knows the file without its usr/.
           '(("dpkg-query" . "for f; do case $f in
/lib/zq/libwayland.so.0|/usr/share/zq/a\\ b) echo \"pkg:amd64: $f\" ;;
*) echo \"no path found matching pattern $f\" >&2 ;; esac; done; exit 1\n")
             ("pacman" . "shift; for f; do case $f in
*libwayland*|*a\\ b) echo \"$f is owned by pkg 1.0-1\" ;;
*) echo \"error: No package owns $f\" >&2 ;; esac; done; exit 1\n")
             ("rpm" . "echo /usr/lib/zq/libwayland.so.0; echo /usr/bin/zq
echo '/usr/share/zq/a b'; echo 'file /usr/lib/zq/ours.so is not owned by any package'; exit 1\n")))
        (let ((bin (expand-file-name (concat "bin-" name) scratch)))
          (dolist (other '("dpkg-query" "pacman" "rpm"))
            (cmacs-packaging-tests--write
             (expand-file-name other bin)
             (concat "#!/bin/sh\n" (if (equal other name) text "exit 1\n"))
             #o755))
          (ert-info ((format "with %s" name))
            (should (equal (cmacs-packaging-tests--shell
                            (list (concat "PATH=" bin path-separator
                                          (getenv "PATH")))
                            script stale)
                           '(0 . "usr/lib/zq/libwayland.so.0\nusr/share/zq/a b\n")))))))
    ;; And the prune uses it.
    (should (string-match-p
             "owned_by_packages \"\\${STALE_LIST}\" >"
             (cmacs-packaging-tests--text "install-from-container")))))

;;; The PAM profile

(defun cmacs-packaging-tests--pam (pamdir dest &optional os-release)
  "Install the PAM profile as DEST for a machine whose stack is in PAMDIR."
  (let ((r (cmacs-packaging-tests--run
            nil (cmacs-packaging-tests--file "admin/cmacs-install-pam.sh")
            "--pamdir" pamdir "--os-release" (or os-release "/nonexistent")
            dest)))
    (should (equal (car r) 0))
    (cdr r)))

(ert-deftest cmacs-packaging-pam-follows-the-machine ()
  "The profile includes the stack that exists, and only that one."
  (cmacs-packaging-tests--with-dir scratch
    (let ((fedora (expand-file-name "fedora" scratch))
          (debian (expand-file-name "debian" scratch))
          (bare (expand-file-name "bare" scratch))
          (os (expand-file-name "os-release" scratch))
          (out (expand-file-name "out/gowl" scratch)))
      (cmacs-packaging-tests--write (expand-file-name "system-auth" fedora) "")
      (cmacs-packaging-tests--write (expand-file-name "common-auth" debian) "")
      (cmacs-packaging-tests--write (expand-file-name "common-account" debian) "")
      (make-directory bare)
      (cl-flet ((profile (dir &optional os-release)
                  (when (file-exists-p out) (delete-file out))
                  (cmacs-packaging-tests--pam dir out os-release)
                  (cmacs-packaging-tests--text out)))
        (should (equal (profile fedora)
                       (cmacs-packaging-tests--text "etc/pam.d/gowl")))
        (should (equal (profile debian)
                       (cmacs-packaging-tests--text "etc/pam.d/gowl.debian")))
        (cmacs-packaging-tests--write os "ID=pop\nID_LIKE=\"ubuntu debian\"\n")
        (should (string-match-p "^auth +include common-auth$" (profile bare os)))
        (cmacs-packaging-tests--write os "ID=arch\n")
        (should (string-match-p "^auth +include system-auth$"
                                (profile bare os)))))))

(ert-deftest cmacs-packaging-pam-leaves-the-administrators-file ()
  "An existing profile is replaced only when it is ours and cannot work."
  (cmacs-packaging-tests--with-dir scratch
    (let ((debian (expand-file-name "debian" scratch))
          (out (expand-file-name "gowl" scratch))
          (stock "#%PAM-1.0\nauth     include system-auth\naccount  include system-auth\n"))
      (cmacs-packaging-tests--write (expand-file-name "common-auth" debian) "")
      (cmacs-packaging-tests--write (expand-file-name "common-account" debian) "")
      ;; Edited: one more rule than we shipped.
      (let ((edited (concat stock "auth required pam_faillock.so\n")))
        (cmacs-packaging-tests--write out edited)
        (cmacs-packaging-tests--pam debian out)
        (should (equal (cmacs-packaging-tests--text out) edited)))
      ;; Ours, and system-auth does not exist here: refuses every password.
      (cmacs-packaging-tests--write out stock)
      (cmacs-packaging-tests--pam debian out)
      (should (string-match-p "^auth +include common-auth$"
                              (cmacs-packaging-tests--text out)))
      ;; Ours, and it works here: left alone.
      (cmacs-packaging-tests--write (expand-file-name "system-auth" debian) "")
      (cmacs-packaging-tests--write out stock)
      (cmacs-packaging-tests--pam debian out)
      (should (equal (cmacs-packaging-tests--text out) stock)))))

(ert-deftest cmacs-packaging-pam-profiles-only-delegate ()
  "Neither profile decides anything itself: both only include."
  (dolist (f '("etc/pam.d/gowl" "etc/pam.d/gowl.debian"))
    (let ((rules (seq-remove
                  (lambda (l) (string-match-p "\\`\\(#\\|\\'\\)" l))
                  (split-string (cmacs-packaging-tests--text f) "\n"))))
      (should (= (length rules) 2))
      (dolist (r rules)
        (should (string-match-p
                 "\\`\\(auth +include \\(common\\|system\\)-auth\\|account +include \\(common-account\\|system-auth\\)\\)\\'"
                 r))))))

(defconst cmacs-packaging-tests--pam-program "\
#include <security/pam_appl.h>
static int
no_questions (int n, const struct pam_message **m,
              struct pam_response **r, void *d)
{
  return PAM_CONV_ERR;
}
int
main (int argc, char **argv)
{
  struct pam_conv conv = { no_questions, 0 };
  pam_handle_t *pamh = 0;
  int r = pam_start_confdir (\"gowl\", \"nobody\", &conv, argv[1], &pamh);
  if (r == PAM_SUCCESS)
    r = pam_authenticate (pamh, 0);
  if (r == PAM_SUCCESS)
    r = pam_acct_mgmt (pamh, 0);
  return r == PAM_SUCCESS ? 0 : 1;
}
" "Ask the real libpam about the service gowl, configured in argv[1].")

(ert-deftest cmacs-packaging-pam-profiles-in-the-real-libpam ()
  "libpam accepts each profile on its own stack, and what the stack says.
Its answer to the other distribution's profile is a refusal, which is
the bug: the right password did not unlock the screen on Debian."
  (skip-unless (and (executable-find "gcc")
                    (file-exists-p "/usr/include/security/pam_appl.h")))
  (cmacs-packaging-tests--with-dir scratch
    (let ((source (expand-file-name "ask.c" scratch))
          (ask (expand-file-name "ask" scratch)))
      (cmacs-packaging-tests--write source cmacs-packaging-tests--pam-program)
      ;; Fails on a libpam without pam_start_confdir (before 1.4).
      (skip-unless (equal 0 (car (cmacs-packaging-tests--run
                                  nil "gcc" "-o" ask source "-lpam"))))
      (cl-labels
          ((stack (name module)
             (let ((dir (expand-file-name name scratch))
                   (deny "auth required pam_deny.so\naccount required pam_deny.so\n"))
               (cmacs-packaging-tests--write (expand-file-name "other" dir) deny)
               (if (equal name "fedora")
                   (cmacs-packaging-tests--write
                    (expand-file-name "system-auth" dir)
                    (format "auth required %s\naccount required %s\n"
                            module module))
                 (dolist (type '("auth" "account"))
                   (cmacs-packaging-tests--write
                    (expand-file-name (concat "common-" type) dir)
                    (format "%s required %s\n" type module))))
               dir))
           (accepts (dir) (equal 0 (car (cmacs-packaging-tests--run nil ask dir)))))
        (dolist (name '("fedora" "debian"))
          (let* ((dir (stack name "pam_permit.so"))
                 (profile (expand-file-name "gowl" dir)))
            (cmacs-packaging-tests--pam dir profile)
            (should (accepts dir))
            ;; It only passes on what the stack answers.
            (stack name "pam_deny.so")
            (should-not (accepts dir))
            ;; The other profile cannot work here, whatever the stack says.
            (stack name "pam_permit.so")
            (copy-file (cmacs-packaging-tests--file
                        (if (equal name "fedora") "etc/pam.d/gowl.debian"
                          "etc/pam.d/gowl"))
                       profile t)
            (should-not (accepts dir))))))))

;;; The instruction-set check

(ert-deftest cmacs-packaging-isa-check-refuses-to-check-nothing ()
  "A path that is missing, or holds no ELF file, is an error, not \"clean\"."
  (skip-unless (executable-find "objdump"))
  (cmacs-packaging-tests--with-dir scratch
    (let ((script (cmacs-packaging-tests--file "admin/cmacs-isa-check.sh")))
      (dolist (args (list (list (expand-file-name "missing" scratch))
                          (list scratch)
                          (list (expand-file-name invocation-name
                                                  invocation-directory)
                                (expand-file-name "missing" scratch))))
        (let ((r (apply #'cmacs-packaging-tests--run nil script args)))
          (should (equal (car r) 2))
          (should-not (string-match-p "clean for the" (cdr r))))))))

;; The refused image: lattice's Rust encryption picks AVX2 code by cpuid.
(ert-deftest cmacs-packaging-isa-check-knows-rust-backends ()
  "A Rust crate's CPU-selected backend passes; its other code does not."
  (skip-unless (and (executable-find "objdump") (executable-find "gcc")
                    (string-prefix-p "x86_64" system-configuration)))
  (cmacs-packaging-tests--with-dir scratch
    (let ((script (cmacs-packaging-tests--file "admin/cmacs-isa-check.sh"))
          (backend "_RNvMNtNtCs6Xr2vaS6cdc_8poly13057backend4avx2NtB2_5State8finalize"))
      (pcase-dolist (`(,name . ,status)
                     `((,backend . 0)
                       ;; The same crate outside that module, and a C
                       ;; function that only looks like it.
                       ("_RNvMNtNtCs6Xr2vaS6cdc_8poly13057backend4softNtB2_5State8finalize" . 1)
                       (,(concat "my" backend) . 1)
                       ;; memchr's searchers, as Fedora 44's compiler
                       ;; leaves them; and the same module's other code.
                       ("_RNvMs2_NtNtNtNtCscfJKIYkmkzb_6memchr4arch6x86_644avx26memchrNtB5_3Two13find_raw_avx2" . 0)
                       ("_RNvMNtNtNtNtCscfJKIYkmkzb_6memchr4arch6x86_644avx26memchrNtB2_3One14rfind_raw_avx2" . 0)
                       ("_RNvMNtNtNtNtCscfJKIYkmkzb_6memchr4arch6x86_644avx26memchrNtB2_3One13new_unchecked" . 1)))
        (let ((src (expand-file-name "t.c" scratch))
              (obj (expand-file-name "t.o" scratch)))
          (with-temp-file src
            (insert "typedef double v4 __attribute__ ((vector_size (32)));\n"
                    (format "void %s (v4 *a) { *a += *a; }\n" name)))
          (should (equal 0 (car (cmacs-packaging-tests--run
                                 nil "gcc" "-O2" "-mavx2" "-c" "-o" obj src))))
          (should (equal status (car (cmacs-packaging-tests--run
                                      nil script obj)))))))))

;;; The image build

(ert-deftest cmacs-packaging-build-args-are-declared ()
  "Every --build-arg a build passes is an ARG of the Containerfile.
buildah only warns about one that is not, and builds the default."
  (let ((declared nil)
        (passed nil))
    (with-temp-buffer
      (insert (cmacs-packaging-tests--text "Containerfile"))
      (goto-char (point-min))
      (while (re-search-forward "^ARG \\([A-Z_]+\\)" nil t)
        (push (match-string 1) declared)))
    (dolist (f '("build-container" ".forgejo/workflows/build.yaml"))
      (with-temp-buffer
        (insert (cmacs-packaging-tests--text f))
        (goto-char (point-min))
        (while (re-search-forward "--build-arg[= ]\\([A-Z_]+\\)=" nil t)
          (push (match-string 1) passed))))
    (should (member "BASE_IMAGE" passed))
    (should-not (seq-difference passed declared))
    ;; CI goes through the script, which is what the check above covers.
    (should (string-match-p
             "\\./build-container \"\\${VERSION}\""
             (cmacs-packaging-tests--text ".forgejo/workflows/build.yaml")))))

;;; The make rules

(ert-deftest cmacs-packaging-bundled-archives-are-forced ()
  "Each bundled dep's own make decides whether its archive is current.
Without FORCE the rule asks only whether the file exists."
  (let ((mk (cmacs-packaging-tests--text "src/Makefile.in")))
    (dolist (var '("CMACS_BACON_STATIC_LIB" "CMACS_GSURF_STATIC_LIB"
                   "SCREENSAVER_MODULES_SO" "CMACS_API_SO"))
      (should (string-match-p
               (format "^\\$(%s):[^\n]*\\_<FORCE\\_>[^\n]*\n\t" var) mk)))))

(ert-deftest cmacs-packaging-build-context-keeps-dot-d-directories ()
  "The image's build context has the directories named something.d.
`**/*.d' in .containerignore is there for gcc's dependency files, and
matches a directory just as well.  That took etc/pam.d out of the
context, and `make install' in the image failed an hour into the build."
  (let* ((lines (split-string (cmacs-packaging-tests--text ".containerignore")
                              "\n" t))
         (after (cdr (member "**/*.d" lines))))
    (should after)
    ;; After the exclusion: the last matching line wins.
    (dolist (dir '("etc/pam.d" "deps/clawtilla/data/connectors.d"))
      (should (member (concat "!" dir) after)))))

(ert-deftest cmacs-packaging-no-duplicate-definitions-are-allowed ()
  "No flag on the link line lets one definition silently win over another."
  (dolist (f '("configure.ac" "src/Makefile.in"))
    (with-temp-buffer
      (insert (cmacs-packaging-tests--text f))
      (goto-char (point-min))
      ;; The rule that REMOVES muldefs from gowl.pc's line, and comments.
      (while (re-search-forward
              "allow-multiple-definition\\|muldefs" nil t)
        (let ((line (buffer-substring (line-beginning-position)
                                      (line-end-position))))
          (should (string-match-p "\\`\\s-*#\\|\\$(subst " line)))))))

(ert-deftest cmacs-packaging-libregnum-probes-are-linked ()
  "Every library libregnum found for itself is on cmacs's link line.
libregnum's config.mk turns features on by probing the machine, and its
archive then needs libraries configure.ac has to name as well.  temacs
often gets them from another subsystem by luck; the screensaver
renderer, which links libregnum alone, does not."
  (skip-unless (executable-find "nm"))
  (let ((archive (car (file-expand-wildcards
                       (cmacs-packaging-tests--file
                        "deps/libregnum/build/release/lib/liblibregnum.a"))))
        (mk (cmacs-packaging-tests--file "src/Makefile")))
    (skip-unless (and archive (file-exists-p mk)))
    (let ((undefined (cdr (cmacs-packaging-tests--run
                           '("LC_ALL=C") "nm" "-u" archive)))
          (libs (with-temp-buffer
                  (insert-file-contents mk)
                  (re-search-forward "^CMACS_LIBREGNUM_LIBS = \\(.*\\)$")
                  (match-string 1))))
      (pcase-dolist (`(,symbol . ,lib)
                     '((" U wl_proxy_" . "-lwayland-client")
                       (" U fribidi_" . "-lfribidi")
                       (" U hb_" . "-lharfbuzz")
                       (" U lua_" . "-lluajit")
                       (" U gjs_" . "-lgjs")
                       (" U xrCreate" . "-lopenxr_loader")
                       (" U gi_repository_" . "-lgirepository-2.0")))
        (when (string-match-p symbol undefined)
          (ert-info ((format "libregnum needs %s" lib))
            (should (string-match-p (regexp-quote lib) libs))))))))

(ert-deftest cmacs-packaging-libregnum-is-vendored-once ()
  "deps/libregnum is the only libregnum, and only cmacs builds it.
gsurf and screensavers brought one each.  Now they take LRG_DIR, and
without LRG_BUILD=0 would rebuild cmacs's archive, without CAD."
  (should (string-match-p "path = deps/libregnum$"
                          (cmacs-packaging-tests--text ".gitmodules")))
  (dolist (f (file-expand-wildcards
              (cmacs-packaging-tests--file "deps/*/.gitmodules")))
    (ert-info (f)
      (with-temp-buffer
        (insert-file-contents f)
        (should-not (re-search-forward "path = .*libregnum$" nil t)))))
  (let ((mk (cmacs-packaging-tests--text "src/Makefile.in")) (start 0) (n 0))
    (while (string-match "LRG_BACKEND=1\\([^\n]*\\)" mk start)
      (cl-incf n)
      (should (string-search "LRG_BUILD=0" (match-string 1 mk)))
      (setq start (match-end 0)))
    (should (= n 2))))

(ert-deftest cmacs-packaging-libregnum-is-installed-as-built ()
  "The install of libregnum gets the arguments of its build.
Others make it build the library again, without CAD or for another
data directory."
  (let ((mk (cmacs-packaging-tests--text "src/Makefile.in")))
    (dolist (rule '("^\\$(CMACS_LIBREGNUM_STATIC_LIB): FORCE[^\n]*\n\t@\\$(MAKE) \\$(CMACS_LIBREGNUM_ARGS) -C [^ \n]*$"
                    "^install-libregnum:\n\t@\\$(MAKE) \\$(CMACS_LIBREGNUM_ARGS) -C [^ \n]* install$"))
      (should (string-match-p rule mk))))
  (should (string-search "install-libregnum DESTDIR="
                         (cmacs-packaging-tests--text "Makefile.in")))
  ;; A host's own programs never stand in for the image's.
  (dolist (dir '("deps/libregnum/build" "deps/libregnum/deps/*/build"))
    (should (member dir (split-string
                         (cmacs-packaging-tests--text ".containerignore")
                         "\n" t))))
  (should (string-search "admin/cmacs-libregnum-check.sh /build/stage/usr"
                         (cmacs-packaging-tests--text "Containerfile"))))

(ert-deftest cmacs-packaging-dedup-archives-hold-no-duplicates ()
  "crispy and yaml-glib are each defined by one archive of the link."
  (skip-unless (executable-find "nm"))
  (let* ((src (expand-file-name "src/" cmacs-packaging-tests--root))
         (crispy (car (file-expand-wildcards
                       (cmacs-packaging-tests--file
                        "deps/crispy/build/*/libcrispy.a"))))
         (dedup (file-expand-wildcards (concat src "*-dedup.a") t)))
    (skip-unless (and crispy
                      (member (concat src "liblibregnum-dedup.a") dedup)))
    (cl-flet ((defines (archive prefix)
                (let ((r (cmacs-packaging-tests--run
                          '("LC_ALL=C") "nm" "-g" "--defined-only" archive)))
                  (string-match-p (concat " T " prefix) (cdr r)))))
      (should (defines crispy "crispy_"))
      (dolist (name '("libbacon" "libgowl" "libgsurf" "liblibregnum"))
        (let ((archive (concat src name "-dedup.a")))
          (when (member archive dedup)
            (should-not (defines archive "crispy_"))
            (if (equal name "libbacon")
                (should (defines archive "yaml_"))
              (should-not (defines archive "yaml_")))))))))

(ert-deftest cmacs-packaging-install-steps-stop-on-failure ()
  "No cmacs step of `make install' swallows a failed command.
One shell command per recipe line, made of `if' and `for': its status is
that of the last thing it ran, so each needs `set -e'."
  (with-temp-buffer
    (insert (cmacs-packaging-tests--text "Makefile.in"))
    (goto-char (point-min))
    (re-search-forward "^\t## The bundled whisper\\.cpp and ggml, shared")
    (let ((beg (point))
          (end (progn (re-search-forward "^### Windows-specific install") (point)))
          (steps 0))
      (goto-char beg)
      (while (re-search-forward "^\t@\\(.*\\)$" end t)
        (when (string-match-p "\\\\\\'" (match-string 1))
          (cl-incf steps)
          (should (string-prefix-p "set -e; " (match-string 1)))))
      (should (> steps 10))
      (goto-char beg)
      (should-not (re-search-forward "; true$" end t)))))

(ert-deftest cmacs-packaging-modules-install-where-emacs-looks ()
  "Bacon and podomation modules go to ${libdir}, as compiled in."
  (let ((mk (cmacs-packaging-tests--text "Makefile.in"))
        (ac (cmacs-packaging-tests--text "configure.ac")))
    (dolist (d '("bacon" "podomation"))
      (should (string-match-p (format "=\"\\${libdir}/%s/modules\"" d) mk))
      (should (string-match-p (format "\\$cmacs_eff_libdir/%s/modules" d) ac)))
    (should-not (string-match-p "-d /usr/lib64" mk)))
  ;; And as configure expanded it, in a configured tree.
  (let ((mk (cmacs-packaging-tests--file "src/Makefile")))
    (when (file-readable-p mk)
      (let ((text (cmacs-packaging-tests--text mk)))
        (when (string-match "PODOMATION_MODULEDIR=[\\\\\"]*\\([^\\\\\" ]+\\)" text)
          (should (string-prefix-p "/" (match-string 1 text)))
          (should-not (string-match-p "\\$" (match-string 1 text))))))))

(ert-deftest cmacs-packaging-temacs-names-no-archive-nothing-uses ()
  "With a feature off, temacs does not wait for the archive it used.
Some archive variables are assigned for every configuration and the rules
that build the files are not: a fresh tree then had no rule to make them."
  (skip-unless (executable-find "make"))
  (let ((mk (cmacs-packaging-tests--text "src/Makefile.in"))
        (depth 0) (always nil) (objects nil) prerequisites)
    (dolist (line (split-string mk "\n"))
      (cond ((string-match-p "\\`ifn?\\(eq\\|def\\)\\_>" line) (cl-incf depth))
            ((string-prefix-p "endif" line) (cl-decf depth))
            ((and (= depth 0)
                  (string-match "\\`\\(CMACS_[A-Z_]*_STATIC_LIB\\) *=" line))
             (push (match-string 1 line) always))))
    (should (member "CMACS_LIBREGNUM_STATIC_LIB" always))
    (should (string-match "^temacs\\$(EXEEXT): \\(\\(?:.*\\\\\n\\)+.*\\)\n" mk))
    (setq prerequisites (match-string 1 mk))
    (let ((start 0))
      (while (string-match "\\$(\\(CMACS_[A-Z_]*_OBJ\\))" prerequisites start)
        (push (match-string 1 prerequisites) objects)
        (setq start (match-end 0))))
    (cmacs-packaging-tests--with-dir scratch
      (cl-flet ((archives (on)
                  (let ((file (expand-file-name "t.mk" scratch)))
                    (cmacs-packaging-tests--write
                     file
                     (concat (mapconcat (lambda (v) (format "%s = %s.a\n" v v))
                                        always "")
                             (mapconcat (lambda (o) (format "%s = o.o\n" o))
                                        on "")
                             "P = " prerequisites "\n$(info [$(filter %.a,$(P))])\n"
                             "all: ;\n"))
                    (cdr (cmacs-packaging-tests--run
                          nil "make" "-s" "-f" file)))))
        (should (string-prefix-p "[]" (archives nil)))
        (let ((all (archives objects)))
          (dolist (v always)
            ;; Only those temacs links; the rest have other users.
            (when (string-search (format "$(%s)" v) prerequisites)
              (should (string-search (concat v ".a") all)))))))))

(ert-deftest cmacs-packaging-archive-variables-precede-their-use ()
  "A prerequisite is expanded where it is read, so its name comes first.
podomation's edge to ai-glib was empty, and both could build it at once."
  (let ((assigned nil) (early nil))
    (dolist (line (split-string (cmacs-packaging-tests--text "src/Makefile.in")
                                "\n"))
      (cond ((string-match "\\`\\(CMACS_[A-Z_]*_STATIC_LIB\\) *:?=" line)
             (push (match-string 1 line) assigned))
            ;; A rule, not a recipe, a comment or an assignment.
            ((string-match-p "\\`[^#\t=]*:\\([^=]\\|\\'\\)" line)
             (let ((start 0))
               (while (string-match "\\$(\\(CMACS_[A-Z_]*_STATIC_LIB\\))"
                                    line start)
                 (setq start (match-end 0))
                 (unless (member (match-string 1 line) assigned)
                   (push line early)))))))
    (should (member "CMACS_AI_GLIB_STATIC_LIB" assigned))
    (should-not early)))

(defun cmacs-packaging-tests--install-step (comment vars &optional dir)
  "Run the step of Makefile.in's install that follows COMMENT, a regexp.
In DIR, the build tree, or the current directory.
VARS is text of make variables; @NAME@ becomes \"yes\" everywhere."
  (cmacs-packaging-tests--with-dir scratch
    (let ((file (expand-file-name "t.mk" scratch)))
      (with-temp-buffer
        (insert (cmacs-packaging-tests--text "Makefile.in"))
        (goto-char (point-min))
        (re-search-forward (concat "^\t## " comment))
        (re-search-forward "^\t[^#]")
        (let* ((beg (match-beginning 0))
               (end (progn (while (progn (end-of-line)
                                         (eq (char-before) ?\\))
                             (forward-line 1))
                           (point)))
               (step (replace-regexp-in-string
                      "@[A-Z_]+@" "yes" (buffer-substring beg end))))
          (cmacs-packaging-tests--write
           file (concat vars "MKDIR_P = mkdir -p\nINSTALL_PROGRAM = install -c\n"
                        "INSTALL_DATA = install -c -m 644\nall:\n" step "\n"))))
      (let* ((default-directory (or dir default-directory))
             (r (cmacs-packaging-tests--run nil "make" "-s" "-f" file)))
        (unless (equal 0 (car r)) (ert-fail r))
        (cdr r)))))

(ert-deftest cmacs-packaging-installs-gsurf-modules-menu-and-sticker ()
  "What a cmacs-only machine needs of gsurf and gowl is installed.
Neither was, and an installed Emacs had no browser module, an empty
Super+space menu and no sticker import."
  (skip-unless (and (executable-find "make") (executable-find "install")))
  (cmacs-packaging-tests--with-dir top
    (let* ((src (expand-file-name "src" top))
           (dest (expand-file-name "dest" top))
           (vars (format "srcdir = %s\nDESTDIR = %s\nCMACS_DEP_BUILDTYPE = debug
libdir = /usr/lib64\ndatadir = /usr/share\narchlibdir = /usr/libexec/emacs/1/x\n"
                         src dest)))
      (dolist (f '("deps/gsurf/build/debug/modules/adblock.so"
                   "deps/gsurf/build/debug/modules/adblock-webext/w.so"
                   "deps/gsurf/build/debug/modules/adblock-gen/x.h"
                   "cmacs/gsurf/modules/gsurf-elisp-module.so"
                   "cmacs/gsurf/modules/gsurf-elisp-module.c"
                   "deps/gowl/data/menu.yaml"
                   "lib-src/gowl-sticker"))
        (cmacs-packaging-tests--write (expand-file-name f src) f))
      (dolist (step '("gsurf's stock modules" "gowl's launcher menu"
                      "gowl-sticker likewise"))
        (cmacs-packaging-tests--install-step step vars src))
      (should
       (equal (sort (mapcar (lambda (f) (file-relative-name f dest))
                            (directory-files-recursively dest "")))
              '("usr/lib64/cmacs/gsurf/modules/adblock-webext/w.so"
                "usr/lib64/cmacs/gsurf/modules/adblock.so"
                "usr/lib64/cmacs/gsurf/modules/gsurf-elisp-module.so"
                "usr/libexec/emacs/1/x/gowl-sticker"
                "usr/share/gowl/menu.yaml"))))
    ;; Where the program looks.
    (should (string-match-p "GSURF_MODULEDIR=.*\\$libdir/cmacs/gsurf/modules"
                            (cmacs-packaging-tests--text "configure.ac")))
    (should (string-match-p "(executable-find \"gowl-sticker\")"
                            (cmacs-packaging-tests--text
                             "lisp/cmacs/cmacs-stickers.el")))
    (should (member (directory-file-name exec-directory)
                    (mapcar #'directory-file-name (remq nil exec-path))))
    ;; And it is built, needing no libgowl.so: that is not installed.
    (should (string-match-p "^all: \\$(libsrc)/gowl-sticker"
                            (cmacs-packaging-tests--text "src/Makefile.in")))
    (let ((built (cmacs-packaging-tests--file "lib-src/gowl-sticker")))
      (when (and (file-exists-p built) (executable-find "readelf"))
        (should-not (string-match-p
                     "libgowl"
                     (cdr (cmacs-packaging-tests--run
                           nil "readelf" "-d" built))))))))

(ert-deftest cmacs-packaging-api-library-only-when-built ()
  "libcmacs-api.so is installed by the builds that make it, and only those."
  (let ((mk (cmacs-packaging-tests--text "Makefile.in")))
    (should (string-match
             "^\tif test -n \"@CMACS_CRISPY_OBJ@@CMACS_BACON_OBJ@\"; then"
             mk))
    (should (< (match-beginning 0)
               (string-match "cmacs/api/libcmacs-api\\.so" mk)))))

;;; Installing the build dependencies

(ert-deftest cmacs-packaging-deps-prints-one-safe-command ()
  "`install-deps --packages' prints the command it runs, alone on stdout.
For apt that includes --no-remove: a conflict must stop the install and
not uninstall what the machine has."
  (cmacs-packaging-tests--with-dir scratch
    ;; An apt that knows no package, as on 24.04 where wlroots is too old.
    (cmacs-packaging-tests--write (expand-file-name "apt-cache" scratch)
                                  "#!/bin/sh\nexit 1\n" #o755)
    (let ((r (cmacs-packaging-tests--run
              (list (concat "PATH=" scratch path-separator (getenv "PATH")))
              "sh" "-c" "\"$0\" --packages debian 2>/dev/null"
              (cmacs-packaging-tests--file "install-deps"))))
      (should (equal (car r) 0))
      (should (string-match-p
               "\\`\\(sudo \\)?apt-get install -y --no-remove [^\n]*\n\\'"
               (cdr r))))))

(ert-deftest cmacs-packaging-deps-check-asks-what-configure-asks ()
  "`install-deps --check' misses nothing required and invents nothing."
  (skip-unless (and (executable-find "gcc")
                    (file-exists-p "/usr/include/bzlib.h")))
  (cmacs-packaging-tests--with-dir scratch
    (cl-flet ((check (absent)
                (cmacs-packaging-tests--write
                 (expand-file-name "pkg-config" scratch)
                 (format "#!/bin/sh\ncase \"$2\" in %s) exit 1 ;; esac\nexit 0\n"
                         absent)
                 #o755)
                (cdr (cmacs-packaging-tests--run
                      (list (concat "PATH=" scratch path-separator
                                    (getenv "PATH")))
                      (cmacs-packaging-tests--file "install-deps")
                      "--check"))))
      ;; Debian has the header and no bzip2.pc.
      (should-not (string-match-p "bzip2" (check "bzip2")))
      ;; configure stops without these in the default flag set.
      (dolist (m '("nettle" "hogweed" "libdw" "gstreamer-1.0"
                   "gstreamer-audio-1.0"))
        (should (string-match-p
                 (format "MISSING required dependencies (1):\n +%s\n"
                         (regexp-quote m))
                 (check m))))
      ;; Without it configure drops sherpa with only a notice.
      (should (string-match-p "OPTIONAL dependencies (1)[^!]*\n +libonnxruntime\n"
                              (check "libonnxruntime"))))
    (should (string-match-p "libgccjit" (cmacs-packaging-tests--functions
                                         "install-deps" "check_build_deps")))))

(ert-deftest cmacs-packaging-deps-from-source-uses-the-one-copy ()
  "Building the deps names the canonical crispy and yaml-glib.
Their nested checkouts are empty, and gowl stops without the names."
  (cmacs-packaging-tests--with-dir top
    (let ((script (concat
                   "detect_platform () { echo fedora; }\n"
                   "configure_ldconfig () { :; }\npiper () { :; }\n"
                   "make () { echo \"make $*\"; }\nSUDO=\nPREFIX=/p\n"
                   "SCRIPT_DIR=\"$1\"\n"
                   (with-temp-buffer
                     (insert (cmacs-packaging-tests--text "install-deps"))
                     (goto-char (point-min))
                     (re-search-forward "^FROM_SOURCE_DEPS=([^)]*)\n")
                     (match-string 0))
                   (cmacs-packaging-tests--functions "install-deps"
                                                     "build_from_source")
                   "build_from_source\n")))
      ;; Nothing checked out: said so, nothing built.
      (let ((r (cmacs-packaging-tests--shell nil script top)))
        (should (equal (car r) 1))
        (should (string-match-p "cmacs-submodules\\.sh" (cdr r)))
        (should-not (string-match-p "^make " (cdr r))))
      (dolist (d '("yaml-glib" "mcp-glib" "crispy" "bacon" "gowl" "ai-glib"
                   "podomation" "clawtilla/deps/libreclaw"))
        (cmacs-packaging-tests--write
         (expand-file-name (format "deps/%s/Makefile" d) top) ""))
      (let ((r (cmacs-packaging-tests--shell nil script top)))
        (should (equal (car r) 0))
        (dolist (line (split-string (cdr r) "\n" t))
          (when (string-prefix-p "make " line)
            (should (string-search (format "CRISPY_DIR=%s/deps/crispy" top)
                                   line))
            (should (string-search (format "YAMLGLIB_DIR=%s/deps/yaml-glib" top)
                                   line))
            (should-not (string-search " clean" line))))
        (should (string-match-p "deps/gowl all " (cdr r))))))
  ;; With no arguments it installs packages, as every manual says.
  (should (string-match-p "local mode=\"\\${1:---system}\""
                          (cmacs-packaging-tests--text "install-deps"))))

;;; Building for Android

(ert-deftest cmacs-packaging-android-builds-in-a-copy ()
  "The Android build configures a copy; the checkout only gives sources."
  (skip-unless (and (executable-find "git") (executable-find "rsync")))
  (let ((text (cmacs-packaging-tests--text "build-aux/android-build.sh")))
    (should (string-match "^SRC=\"\\$CHECKOUT/build/android-tree\"$" text))
    (should (string-match "^\\./configure " text))
    ;; Nothing goes back to the checkout in between.
    (should-not (string-match-p "cd \"?\\$CHECKOUT" text))
    (cmacs-packaging-tests--with-dir top
      (cl-flet ((in (f) (expand-file-name f top)))
        (dolist (f '("configure.ac" "src/a.c" "src/a.o" "deps/x/x.c"))
          (cmacs-packaging-tests--write (in f) f))
        (cmacs-packaging-tests--write (in ".gitignore") "*.o\n/build/\n")
        (let* ((env '("GIT_CONFIG_GLOBAL=/dev/null" "GIT_CONFIG_SYSTEM=/dev/null"))
               (_ (should (equal 0 (car (cmacs-packaging-tests--run
                                         env "git" "init" "-q" top)))))
               (script (concat
                        "CHECKOUT=\"$1\"; SRC=\"$1/build/android-tree\"\n"
                        (with-temp-buffer
                          (insert text)
                          (goto-char (point-min))
                          (re-search-forward "^sync_sources () {\n")
                          (buffer-substring
                           (match-beginning 0)
                           (progn (re-search-forward "^}\n") (point))))
                        "sync_sources\n"))
               (r (cmacs-packaging-tests--shell env script top)))
          (unless (equal (car r) 0) (ert-fail r))
          (should (equal (cmacs-packaging-tests--text
                          (in "build/android-tree/src/a.c"))
                         "src/a.c"))
          ;; No artifact of the desktop build, and nothing of deps/.
          (should-not (file-exists-p (in "build/android-tree/src/a.o")))
          (should-not (file-exists-p (in "build/android-tree/deps"))))))))

;;; The documentation

(ert-deftest cmacs-packaging-every-flag-is-documented ()
  "Each --with-cmacs-* option is in every place that lists the flag set.
AGENTS.md elides the older ones in its block, so it is not checked."
  (let ((flags nil))
    (with-temp-buffer
      (insert (cmacs-packaging-tests--text "configure.ac"))
      (goto-char (point-min))
      (while (re-search-forward
              "^OPTION_DEFAULT_[A-Z]+(\\[\\(cmacs-[a-z0-9-]+\\)\\]" nil t)
        (push (match-string 1) flags)))
    (should (> (length flags) 40))
    (dolist (doc '(("Containerfile" . 1) ("Justfile" . 1)
                   ;; Two configure blocks; the example and the table.
                   ("README.org" . 2) ("doc_org/cmacs/build.org" . 2)
                   ("doc/cmacs/cmacs.texi" . 1)))
      (with-temp-buffer
        (insert (cmacs-packaging-tests--text (car doc)))
        (dolist (flag flags)
          (goto-char (point-min))
          (let ((n 0)
                (re (concat "^[ |=]*\\(?:\\./configure +\\)?.*--with-" flag
                            "\\(?:[ =\\\\]\\|$\\)")))
            (while (re-search-forward re nil t) (cl-incf n))
            (unless (>= n (cdr doc))
              (ert-fail (list (car doc) flag 'found n 'wanted (cdr doc))))))))))

(ert-deftest cmacs-packaging-documented-files-exist ()
  "Every cmacs source file the manual names is in the tree."
  (let ((missing nil))
    (dolist (file (directory-files-recursively
                   (cmacs-packaging-tests--file "doc_org/cmacs") "\\.org\\'"
                   nil (lambda (d) (not (equal (file-name-nondirectory d)
                                               "deps")))))
      (with-temp-buffer
        (insert-file-contents file)
        (while (re-search-forward
                "[=~]\\(\\(?:lisp/cmacs\\|cmacs\\|admin\\|etc/pam\\.d\\)/[A-Za-z0-9_./-]+\\.\\(?:c\\|h\\|el\\|sh\\)\\)[=~]"
                nil t)
          (let ((name (match-string 1)))
            ;; The template interface of dbus/architecture.org.
            (unless (or (string-match-p "-foo\\." name)
                        (file-exists-p (cmacs-packaging-tests--file name)))
              (push (cons (file-name-nondirectory file) name) missing))))))
    (should-not missing)))

(provide 'cmacs-packaging-tests)

;;; cmacs-packaging-tests.el ends here
