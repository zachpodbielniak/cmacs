;;; cmacs-gowl-media-tests.el --- Tests for gowl media keys -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for `cmacs-gowl-media' -- the volume, brightness and
;; media-player layer the XF86 keys are bound to under `emacs --gowl'.
;;
;; Everything here runs headless.  The parsers, the OSD renderer and
;; the bind table are pure functions of their inputs, so none of it
;; needs a compositor or the backend programs; the async process
;; plumbing is the only part that does, and it is exercised through
;; `cmacs-gowl-media--available-p' rather than by actually spawning
;; wpctl.

;;; Code:

(require 'ert)
(require 'cmacs)
(require 'cl-lib)
(require 'cmacs-gowl-media)
(require 'cmacs-gowl nil t)

(declare-function cmacs-feature-p "cmacs-glib-tests")

;;; Volume parsing

(ert-deftest cmacs-gowl-media-test-parse-volume-plain ()
  "wpctl's ordinary output parses to a level and an unmuted flag."
  (let ((parsed (cmacs-gowl-media--parse-volume "Volume: 0.65\n")))
    (should parsed)
    (should (< (abs (- (car parsed) 0.65)) 0.001))
    (should-not (cdr parsed))))

(ert-deftest cmacs-gowl-media-test-parse-volume-muted ()
  "The [MUTED] suffix is reported without disturbing the level."
  (let ((parsed (cmacs-gowl-media--parse-volume "Volume: 0.30 [MUTED]\n")))
    (should parsed)
    (should (< (abs (- (car parsed) 0.30)) 0.001))
    (should (cdr parsed))))

(ert-deftest cmacs-gowl-media-test-parse-volume-integer ()
  "A level with no decimal point still parses."
  (let ((parsed (cmacs-gowl-media--parse-volume "Volume: 1\n")))
    (should parsed)
    (should (< (abs (- (car parsed) 1.0)) 0.001))))

(ert-deftest cmacs-gowl-media-test-parse-volume-garbage ()
  "Unrecognised output is nil, not a bogus level.
The caller distinguishes the two: nil means \"say the volume changed\"
rather than \"claim it is at 0%\"."
  (should-not (cmacs-gowl-media--parse-volume nil))
  (should-not (cmacs-gowl-media--parse-volume ""))
  (should-not (cmacs-gowl-media--parse-volume "wpctl: no such node\n")))

;;; Brightness parsing

(ert-deftest cmacs-gowl-media-test-parse-brightness ()
  "brightnessctl -m output parses to a fraction of maximum.
The level comes from current/max rather than the percentage field,
which brightnessctl rounds."
  (let ((value (cmacs-gowl-media--parse-brightness
                "amdgpu_bl1,backlight,128,50%,255")))
    (should value)
    (should (< (abs (- value (/ 128.0 255))) 0.001))))

(ert-deftest cmacs-gowl-media-test-parse-brightness-zero ()
  "A zero level is a real answer, distinct from a parse failure."
  (let ((value (cmacs-gowl-media--parse-brightness
                "intel_backlight,backlight,0,0%,1000")))
    (should value)
    (should (= value 0.0))))

(ert-deftest cmacs-gowl-media-test-parse-brightness-garbage ()
  "Short, empty or absent output is nil rather than a division by zero."
  (should-not (cmacs-gowl-media--parse-brightness nil))
  (should-not (cmacs-gowl-media--parse-brightness ""))
  (should-not (cmacs-gowl-media--parse-brightness "device,backlight,10"))
  ;; A max of zero would divide by zero if it were not guarded.
  (should-not (cmacs-gowl-media--parse-brightness "d,backlight,0,0%,0")))

;;; OSD rendering

(defmacro cmacs-gowl-media-tests--capture-osd (&rest body)
  "Run BODY with the OSD captured, returning the last (LABEL VALUE TEXT).
Deliberately does not bind `cmacs-gowl-media-osd': a caller that binds
it to nil is testing that no OSD is produced at all, and a binding
here would override theirs."
  (declare (indent 0))
  `(let* ((captured nil)
          (cmacs-gowl-media-osd-function
           (lambda (label value text)
             (setq captured (list label value text)))))
     ,@body
     captured))

(ert-deftest cmacs-gowl-media-test-osd-bar-width ()
  "The bar is exactly `cmacs-gowl-media-osd-width' cells wide."
  (let* ((cmacs-gowl-media-osd-width 10)
         (osd (cmacs-gowl-media-tests--capture-osd
                (cmacs-gowl-media--osd "Volume" 0.5)))
         (text (nth 2 osd)))
    (should (string-match-p "Volume" text))
    (should (string-match-p "50%" text))
    ;; Five filled, five empty.
    (should (string-match-p (concat (make-string 5 ?█)
                                    (make-string 5 ?░))
                            text))))

(ert-deftest cmacs-gowl-media-test-osd-clamps-over-unity ()
  "A level above 1.0 renders a full bar, not one that overruns it.
wpctl can report amplification above 100%, and the percentage still
says so -- but the bar has a fixed width."
  (let* ((cmacs-gowl-media-osd-width 10)
         (osd (cmacs-gowl-media-tests--capture-osd
                (cmacs-gowl-media--osd "Volume" 1.4)))
         (text (nth 2 osd)))
    (should (string-match-p "140%" text))
    (should (string-match-p (make-string 10 ?█) text))
    (should-not (string-match-p "░" text))))

(ert-deftest cmacs-gowl-media-test-osd-clamps-below-zero ()
  "A negative level renders an empty bar rather than erroring."
  (let* ((cmacs-gowl-media-osd-width 8)
         (osd (cmacs-gowl-media-tests--capture-osd
                (cmacs-gowl-media--osd "Volume" -0.2)))
         (text (nth 2 osd)))
    (should (string-match-p (make-string 8 ?░) text))))

(ert-deftest cmacs-gowl-media-test-osd-suffix ()
  "A state suffix such as \"muted\" is appended after the percentage."
  (let* ((osd (cmacs-gowl-media-tests--capture-osd
                (cmacs-gowl-media--osd "Volume" 0.4 "muted")))
         (text (nth 2 osd)))
    (should (string-match-p "muted" text))))

(ert-deftest cmacs-gowl-media-test-osd-no-value ()
  "With no level -- a track change -- the OSD is the label and suffix.
No bar and no percentage, because there is nothing to measure."
  (let* ((osd (cmacs-gowl-media-tests--capture-osd
                (cmacs-gowl-media--osd "Next" nil "Sabaton - Bismarck")))
         (text (nth 2 osd)))
    (should (equal text "Next: Sabaton - Bismarck"))
    (should-not (string-match-p "%" text))
    (should-not (nth 1 osd))))

(ert-deftest cmacs-gowl-media-test-osd-disabled ()
  "With `cmacs-gowl-media-osd' nil the function is never called."
  (let ((cmacs-gowl-media-osd nil))
    (should-not (cmacs-gowl-media-tests--capture-osd
                  (cmacs-gowl-media--osd "Volume" 0.5)))))

;;; The compositor's pill

(defun cmacs-gowl-media-tests--pill (&rest osd)
  "Send OSD to the default renderer: (COMMAND . ECHOED)."
  (let ((cmacs-gowl-media-osd t)
        (cmacs-gowl-media-osd-function #'cmacs-gowl-media-osd-compositor)
        command echoed)
    (cl-letf (((symbol-function 'gowl-run-command)
               (lambda (line &rest _) (setq command line) "OK"))
              ((symbol-function 'cmacs-gowl-media-osd-echo)
               (lambda (_label _value text) (setq echoed text))))
      (apply #'cmacs-gowl-media--osd osd))
    (cons command echoed)))

(ert-deftest cmacs-gowl-media-test-pill-says-muted ()
  "The state word goes to the pill with the level."
  (should (equal '("osd volume 40 muted")
                 (cmacs-gowl-media-tests--pill "Volume" 0.4 "muted")))
  (should (equal '("osd volume 40")
                 (cmacs-gowl-media-tests--pill "Volume" 0.4))))

(ert-deftest cmacs-gowl-media-test-pill-says-the-message ()
  "A message without a level is shown, not only its label."
  (should (equal '("osd show Stop: no player")
                 (cmacs-gowl-media-tests--pill "Stop" nil "no player")))
  ;; Too long with its label: the label goes first.
  (should (equal '("osd show Sabaton - Bismarck")
                 (cmacs-gowl-media-tests--pill
                  "Play/pause" nil "Sabaton - Bismarck")))
  ;; Too long without it as well: cut, and whole in the echo area.
  (let ((sent (cmacs-gowl-media-tests--pill
               "Brightness" nil
               "HDR: the panel ignores the backlight -- dim it in the bar")))
    (should (string-prefix-p "osd show HDR: the panel" (car sent)))
    (should (<= (string-width (car sent))
                (+ 9 cmacs-gowl-media--osd-pill-width)))
    (should (string-match-p "dim it in the bar" (cdr sent))))
  ;; One command, whatever a player calls its track.
  (should-not (string-search "\n" (car (cmacs-gowl-media-tests--pill
                                        "Next" nil "a\nquit")))))

;;; Brightness on an output that ignores its backlight

(defmacro cmacs-gowl-media-tests--with-hdr (hdr &rest body)
  "Run BODY with the focused output in HDR when HDR is non-nil.

The two gowl predicates are C DEFUNs, so the stubs take `&rest' --- a
fixed arity here passes under `emacs -Q' and fails only under the real
build, where the callers supply the optional monitor argument."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'gowl-running-p)
              (lambda (&rest _) t))
             ((symbol-function 'gowl-monitor-hdr-p)
              (lambda (&rest _) ,hdr)))
     ,@body))

(ert-deftest cmacs-gowl-media-test-backlight-governs-in-sdr ()
  "In SDR the backlight is the brightness control."
  (cmacs-gowl-media-tests--with-hdr nil
    (should (cmacs-gowl-media--backlight-governs-p))))

(ert-deftest cmacs-gowl-media-test-backlight-does-not-govern-in-hdr ()
  "In HDR it is not: the panel takes its luminance from the signal."
  (cmacs-gowl-media-tests--with-hdr t
    (should-not (cmacs-gowl-media--backlight-governs-p))))

(ert-deftest cmacs-gowl-media-test-brightness-key-runs-nothing-in-hdr ()
  "The key does not spawn brightnessctl for a write that changes nothing.

The write would succeed and the screen would not move, which is the
failure being fixed rather than a cost worth paying."
  (let ((ran nil))
    (cmacs-gowl-media-tests--with-hdr t
      (cl-letf (((symbol-function 'cmacs-gowl-media--run)
                 (lambda (&rest _) (setq ran t))))
        (let ((osd (cmacs-gowl-media-tests--capture-osd
                     (cmacs-gowl-media--adjust-brightness 5))))
          (should-not ran)
          (should osd)
          (should (string-match-p "HDR" (nth 2 osd))))))))

(ert-deftest cmacs-gowl-media-test-brightness-key-runs-in-sdr ()
  "In SDR the same key still goes to the backlight."
  (let ((ran nil))
    (cmacs-gowl-media-tests--with-hdr nil
      (cl-letf (((symbol-function 'cmacs-gowl-media--run)
                 (lambda (&rest _) (setq ran t))))
        (cmacs-gowl-media--adjust-brightness 5)
        (should ran)))))

;;; HDR must not touch the system appearance

(ert-deftest cmacs-gowl-media-test-hdr-does-not-touch-the-theme ()
  "Switching an output into HDR changes no light/dark state.

A fence rather than a fix.  \"Applications set to match system come up
light-themed after enabling HDR\" was reported as an HDR bug and is not
one: the compositor serves no appearance preference and has no path to
the portal that does.  It was two things at once -- a portal whose
Settings interface was routed to a backend that does not implement it,
and a dark interface washed out by an unconverted PQ signal.

What this asserts is that the first half stays true of cmacs: the HDR
command must never acquire a side effect on the theme.  The stubs take
`&rest' because the functions they stand in for are C DEFUNs with an
optional monitor argument."
  (skip-unless (fboundp 'cmacs-gowl-toggle-hdr))
  (let ((themes (copy-sequence custom-enabled-themes))
        (mode   frame-background-mode)
        (hdr    nil))
    (cl-letf (((symbol-function 'gowl-running-p) (lambda (&rest _) t))
              ((symbol-function 'gowl-monitor-hdr-capable-p)
               (lambda (&rest _) t))
              ((symbol-function 'gowl-monitor-hdr-p) (lambda (&rest _) hdr))
              ((symbol-function 'gowl-monitor-info) (lambda (&rest _) nil))
              ((symbol-function 'gowl-focused-monitor) (lambda (&rest _) nil))
              ((symbol-function 'gowl-set-monitor-hdr)
               (lambda (on &rest _) (setq hdr on) t)))
      (cmacs-gowl-toggle-hdr)
      (should hdr)
      (cmacs-gowl-toggle-hdr)
      (should-not hdr))
    (should (equal custom-enabled-themes themes))
    (should (eq frame-background-mode mode))))

;;; Missing backends

(ert-deftest cmacs-gowl-media-test-missing-program-warns-once ()
  "An absent backend reports itself once, not once per keypress.
A media key with no backend installed is a normal state; a message on
every press would be worse than the silence it replaces."
  (let ((cmacs-gowl-media--missing nil)
        (messages 0))
    (cl-letf (((symbol-function 'message)
               (lambda (&rest _) (setq messages (1+ messages)))))
      (should-not (cmacs-gowl-media--available-p
                   "cmacs-gowl-media-no-such-program"))
      (should-not (cmacs-gowl-media--available-p
                   "cmacs-gowl-media-no-such-program"))
      (should-not (cmacs-gowl-media--available-p
                   "cmacs-gowl-media-no-such-program")))
    (should (= messages 1))))

(ert-deftest cmacs-gowl-media-test-run-missing-program-returns-nil ()
  "Running an absent backend is nil, not a process or an error."
  (let ((cmacs-gowl-media--missing '("cmacs-gowl-media-no-such-program")))
    (should-not (cmacs-gowl-media--run
                 "cmacs-gowl-media-no-such-program" '("x")))))

;;; The bind table

(ert-deftest cmacs-gowl-media-test-keybind-table-shape ()
  "Every entry is (KEY COMMAND DESCRIPTION) with a bound command."
  (dolist (entry cmacs-gowl-media-keybinds)
    (should (= (length entry) 3))
    (should (stringp (nth 0 entry)))
    (should (string-prefix-p "XF86" (nth 0 entry)))
    (should (fboundp (nth 1 entry)))
    (should (stringp (nth 2 entry)))
    (should-not (string-empty-p (nth 2 entry)))))

(ert-deftest cmacs-gowl-media-test-keybind-keys-unique ()
  "No key is bound twice -- gowl dispatches the first match, so a
duplicate would silently shadow the later entry."
  (let ((keys (mapcar #'car cmacs-gowl-media-keybinds)))
    (should (= (length keys) (length (delete-dups (copy-sequence keys)))))))

(ert-deftest cmacs-gowl-media-test-keysyms-resolve ()
  "Every media keysym in the table is one gowl can actually parse.
A typo here would fail at bind time in a live session and nowhere
else; `gowl-add-keybind' errors on an unknown keysym."
  (skip-unless (cmacs-feature-p 'gowl))
  (skip-unless (gowl-running-p))
  (dolist (entry cmacs-gowl-media-keybinds)
    (should (gowl-add-keybind (nth 0 entry) 'none nil "test probe"))
    (gowl-remove-keybind (nth 0 entry))))

(provide 'cmacs-gowl-media-tests)

;;; cmacs-gowl-media-tests.el ends here
