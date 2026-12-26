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
                       (,(concat "my" backend) . 1)))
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
