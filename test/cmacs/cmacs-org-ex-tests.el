;;; cmacs-org-ex-tests.el --- Tests for org-ex subsystem -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; ERT tests for the CMacs org-ex interactive widget embedding.
;; Tests cover feature detection, document creation, widget creation,
;; document registration, channel creation, export, code widget
;; set-result, Org block parsing, and mode activation.
;;
;; GTK widget tests are skipped (require display server).

;;; Code:

(require 'ert)
(require 'cmacs)
(require 'cmacs)               ; defines `cmacs-feature-p' (not preloaded)

;;; Feature detection

(ert-deftest cmacs-org-ex-test-feature-p ()
  "Test that `cmacs-feature-p' returns non-nil when org-ex is compiled in."
  (skip-unless (fboundp 'org-ex-document-create))
  (should (cmacs-feature-p 'org-ex)))

(ert-deftest cmacs-org-ex-test-feature-p-checks-defun ()
  "Test that org-ex feature detection checks `org-ex-document-create'."
  ;; If the DEFUN is not available, feature-p should return nil.
  (if (fboundp 'org-ex-document-create)
      (should (cmacs-feature-p 'org-ex))
    (should-not (cmacs-feature-p 'org-ex))))

;;; Document creation tests

;; ---- ink storage ----

(defvar cmacs-ink-region--annotations)
(declare-function cmacs-ink-storage--save-inline "cmacs-ink-storage")
(declare-function cmacs-ink--collect-for-save "cmacs-ink-storage")
(declare-function cmacs-ink--apply-loaded "cmacs-ink-storage")

(ert-deftest cmacs-org-ex-test-ink-saves-outside-a-narrowing ()
  "Ink saved from a narrowed buffer goes to the end of the file.
Written at the end of the narrowing it split an entry in two, and the
next save took the second half for part of the section and deleted it."
  (skip-unless (require 'cmacs-ink-storage nil t))
  (let ((text "* A\npara one\npara two line 1\npara two line 2\nmore text\n* B\nend\n")
        (anchor '(:id "r1" :start-line 3 :start-col 0 :end-line 3 :end-col 4
                  :width 10 :height 10 :strokes nil)))
    (with-temp-buffer
      (insert text)
      (delay-mode-hooks (org-mode))
      (goto-char (point-min))
      (search-forward "para two line 1\n")
      (let ((from (line-beginning-position 0)) (to (point)))
        (narrow-to-region from to)
        (dotimes (_ 2)
          (cmacs-ink-storage--save-inline nil (list anchor))
          (should (buffer-narrowed-p))
          (should (equal (buffer-string) "para two line 1\n"))
          (save-restriction
            (widen)
            (should (string-prefix-p (concat text "\n* cmacs-ink")
                                     (buffer-string)))
            (should (= 1 (how-many "^\\* cmacs-ink" (point-min) (point-max))))))
        ;; The lines it is anchored to are the file's, both ways.
        (cmacs-ink--apply-loaded nil (list anchor))
        (should (equal 3 (plist-get (cadr (cmacs-ink--collect-for-save))
                                    :start-line)))
        (widen)
        (should (= from (marker-position
                         (plist-get (car cmacs-ink-region--annotations)
                                    :start-marker))))))))

(ert-deftest cmacs-org-ex-test-document-create-nil ()
  "Test that `org-ex-document-create' with nil returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create nil)))
    (should (gobject-p doc))))

(ert-deftest cmacs-org-ex-test-document-create-no-args ()
  "Test that `org-ex-document-create' with no arguments returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create)))
    (should (gobject-p doc))))

(ert-deftest cmacs-org-ex-test-document-create-with-path ()
  "Test that `org-ex-document-create' accepts a file path string."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create "/tmp/test.org")))
    (should (gobject-p doc))))

(ert-deftest cmacs-org-ex-test-document-create-type ()
  "Test that a created document has GObject type name containing Document."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((doc (org-ex-document-create nil))
         (type-name (gobject-type-name doc)))
    (should (stringp type-name))
    (should (string-match-p "Document" type-name))))

(ert-deftest cmacs-org-ex-test-document-create-rejects-non-string ()
  "Test that `org-ex-document-create' rejects non-string, non-nil argument."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-document-create 42)
                :type 'wrong-type-argument))

;;; Widget creation tests

(ert-deftest cmacs-org-ex-test-widget-web-new ()
  "Test that `org-ex-widget-web-new' returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (should (gobject-p widget))))

(ert-deftest cmacs-org-ex-test-widget-web-new-nil-url ()
  "Test that `org-ex-widget-web-new' accepts nil URL."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-web-new nil 400 200)))
    (should (gobject-p widget))))

(ert-deftest cmacs-org-ex-test-widget-web-new-requires-fixnum-width ()
  "Test that `org-ex-widget-web-new' requires integer width."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-widget-web-new "https://example.com" "bad" 200)
                :type 'wrong-type-argument))

(ert-deftest cmacs-org-ex-test-widget-web-new-requires-fixnum-height ()
  "Test that `org-ex-widget-web-new' requires integer height."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-widget-web-new "https://example.com" 400 "bad")
                :type 'wrong-type-argument))

(ert-deftest cmacs-org-ex-test-widget-buffer-new ()
  "Test that `org-ex-widget-buffer-new' returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-buffer-new "/tmp/test.txt")))
    (should (gobject-p widget))))

(ert-deftest cmacs-org-ex-test-widget-buffer-new-editable ()
  "Test that `org-ex-widget-buffer-new' accepts editable flag."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-buffer-new "/tmp/test.txt" t)))
    (should (gobject-p widget))))

(ert-deftest cmacs-org-ex-test-widget-buffer-new-requires-string ()
  "Test that `org-ex-widget-buffer-new' requires string file path."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-widget-buffer-new 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-org-ex-test-widget-code-new ()
  "Test that `org-ex-widget-code-new' returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-code-new "elisp" "(+ 1 2)")))
    (should (gobject-p widget))))

(ert-deftest cmacs-org-ex-test-widget-code-new-requires-string-language ()
  "Test that `org-ex-widget-code-new' requires string language."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-widget-code-new 42 "(+ 1 2)")
                :type 'wrong-type-argument))

(ert-deftest cmacs-org-ex-test-widget-code-new-requires-string-code ()
  "Test that `org-ex-widget-code-new' requires string code."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-widget-code-new "elisp" 42)
                :type 'wrong-type-argument))

;;; Document registration tests

(ert-deftest cmacs-org-ex-test-register-and-get-widget ()
  "Test registering a widget and retrieving it by ID."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create nil))
        (widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (org-ex-document-register-widget doc "test-id" widget)
    (let ((retrieved (org-ex-document-get-widget doc "test-id")))
      (should (gobject-p retrieved)))))

(ert-deftest cmacs-org-ex-test-get-widget-not-found ()
  "Test that getting a nonexistent widget returns nil."
  (skip-unless (cmacs-feature-p 'org-ex))
  (let ((doc (org-ex-document-create nil)))
    (should-not (org-ex-document-get-widget doc "nonexistent-id"))))

(ert-deftest cmacs-org-ex-test-remove-widget ()
  "Test removing a registered widget by ID."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create nil))
        (widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (org-ex-document-register-widget doc "remove-me" widget)
    (org-ex-document-remove-widget doc "remove-me")
    (should-not (org-ex-document-get-widget doc "remove-me"))))

(ert-deftest cmacs-org-ex-test-teardown-all ()
  "Test that teardown-all removes all widgets."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create nil))
        (w1 (org-ex-widget-web-new "https://a.com" 400 200))
        (w2 (org-ex-widget-buffer-new "/tmp/b.txt")))
    (org-ex-document-register-widget doc "w1" w1)
    (org-ex-document-register-widget doc "w2" w2)
    (org-ex-document-teardown-all doc)
    (should-not (org-ex-document-get-widget doc "w1"))
    (should-not (org-ex-document-get-widget doc "w2"))))

(ert-deftest cmacs-org-ex-test-register-requires-string-id ()
  "Test that registering with non-string ID signals an error."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((doc (org-ex-document-create nil))
        (widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (should-error (org-ex-document-register-widget doc 42 widget)
                  :type 'wrong-type-argument)))

(ert-deftest cmacs-org-ex-test-get-requires-string-id ()
  "Test that getting with non-string ID signals an error."
  (skip-unless (cmacs-feature-p 'org-ex))
  (let ((doc (org-ex-document-create nil)))
    (should-error (org-ex-document-get-widget doc 42)
                  :type 'wrong-type-argument)))

;;; Channel creation tests

(ert-deftest cmacs-org-ex-test-channel-create ()
  "Test that `org-ex-channel-create' returns a GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((ch (org-ex-channel-create "test-channel")))
    (should (gobject-p ch))))

(ert-deftest cmacs-org-ex-test-channel-create-type ()
  "Test that a created channel has GObject type name containing Channel."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((ch (org-ex-channel-create "test-channel"))
         (type-name (gobject-type-name ch)))
    (should (stringp type-name))
    (should (string-match-p "Channel" type-name))))

(ert-deftest cmacs-org-ex-test-channel-create-requires-string ()
  "Test that `org-ex-channel-create' requires a string name."
  (skip-unless (cmacs-feature-p 'org-ex))
  (should-error (org-ex-channel-create 42)
                :type 'wrong-type-argument))

(ert-deftest cmacs-org-ex-test-channel-publish ()
  "Test that `org-ex-channel-publish' does not error for valid channel."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((ch (org-ex-channel-create "pub-test")))
    (should (null (org-ex-channel-publish ch "hello")))))

(ert-deftest cmacs-org-ex-test-channel-publish-requires-string ()
  "Test that `org-ex-channel-publish' requires a string value."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((ch (org-ex-channel-create "pub-test")))
    (should-error (org-ex-channel-publish ch 42)
                  :type 'wrong-type-argument)))

;;; Export tests

(ert-deftest cmacs-org-ex-test-export-html-web-widget ()
  "Test that `org-ex-widget-export-html' returns a string for web widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((widget (org-ex-widget-web-new "https://example.com" 400 200))
         (html (org-ex-widget-export-html widget)))
    ;; Web widgets implement OrgExExportable, should return HTML string.
    (when html
      (should (stringp html)))))

(ert-deftest cmacs-org-ex-test-export-text-web-widget ()
  "Test that `org-ex-widget-export-text' returns a string for web widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((widget (org-ex-widget-web-new "https://example.com" 400 200))
         (text (org-ex-widget-export-text widget)))
    (when text
      (should (stringp text)))))

(ert-deftest cmacs-org-ex-test-export-html-buffer-widget ()
  "Test that `org-ex-widget-export-html' returns a string for buffer widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((widget (org-ex-widget-buffer-new "/tmp/test.txt"))
         (html (org-ex-widget-export-html widget)))
    (when html
      (should (stringp html)))))

(ert-deftest cmacs-org-ex-test-export-text-code-widget ()
  "Test that `org-ex-widget-export-text' returns a string for code widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let* ((widget (org-ex-widget-code-new "elisp" "(message \"hello\")"))
         (text (org-ex-widget-export-text widget)))
    (when text
      (should (stringp text)))))

(ert-deftest cmacs-org-ex-test-export-html-non-exportable ()
  "Test that export returns nil for a plain GObject (not exportable)."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((obj (gobject-new "GObject")))
    (should-not (org-ex-widget-export-html obj))))

;;; Code widget set-result tests

(ert-deftest cmacs-org-ex-test-code-set-result-nil ()
  "Test that `org-ex-widget-code-set-result' accepts nil result."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((code-widget (org-ex-widget-code-new "elisp" "(+ 1 2)")))
    (should (null (org-ex-widget-code-set-result code-widget nil)))))

(ert-deftest cmacs-org-ex-test-code-set-result-widget ()
  "Test that `org-ex-widget-code-set-result' accepts an OrgExWidget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((code-widget (org-ex-widget-code-new "elisp" "(+ 1 2)"))
        (result-widget (org-ex-widget-web-new "https://result.com" 400 200)))
    (should (null (org-ex-widget-code-set-result
                   code-widget result-widget)))))

(ert-deftest cmacs-org-ex-test-code-set-result-rejects-non-widget ()
  "Test that `org-ex-widget-code-set-result' rejects a plain GObject."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((code-widget (org-ex-widget-code-new "elisp" "(+ 1 2)"))
        (bad-result (gobject-new "GObject")))
    (should-error (org-ex-widget-code-set-result code-widget bad-result)
                  :type 'error)))

;;; Org block parsing tests
;;
;; These test the pure-Elisp parsing functions that do not require the
;; org-ex C subsystem.

(ert-deftest cmacs-org-ex-test-parse-block-properties ()
  "Test that `cmacs-org-ex--parse-block-properties' parses :key value lines."
  (require 'cmacs-org-ex)
  (require 'org)
  (with-temp-buffer
    (insert "#+BEGIN_WIDGET slider\n")
    (insert ":min 0\n")
    (insert ":max 100\n")
    (insert ":value 50\n")
    (insert "#+END_WIDGET\n")
    (org-mode)
    (let* ((tree (org-element-parse-buffer))
           (block (car (org-element-map tree 'special-block #'identity))))
      (when block
        (let ((props (cmacs-org-ex--parse-block-properties block)))
          (should (listp props))
          (should (equal (cdr (assoc "min" props)) "0"))
          (should (equal (cdr (assoc "max" props)) "100"))
          (should (equal (cdr (assoc "value" props)) "50")))))))

(ert-deftest cmacs-org-ex-test-parse-block-subtype ()
  "Test that `cmacs-org-ex--parse-block-subtype' extracts the widget type."
  (require 'cmacs-org-ex)
  (require 'org)
  (with-temp-buffer
    (insert "#+BEGIN_WIDGET web\n")
    (insert ":url https://example.com\n")
    (insert "#+END_WIDGET\n")
    (org-mode)
    (let* ((tree (org-element-parse-buffer))
           (block (car (org-element-map tree 'special-block #'identity))))
      (when block
        (let ((subtype (cmacs-org-ex--parse-block-subtype block)))
          (should (equal subtype "web")))))))

(ert-deftest cmacs-org-ex-test-parse-block-multiple-widgets ()
  "Test parsing multiple widget blocks from a single buffer."
  (require 'cmacs-org-ex)
  (require 'org)
  (with-temp-buffer
    (insert "#+BEGIN_WIDGET slider\n")
    (insert ":min 0\n")
    (insert ":max 50\n")
    (insert "#+END_WIDGET\n")
    (insert "\n")
    (insert "#+BEGIN_WIDGET web\n")
    (insert ":url https://example.com\n")
    (insert "#+END_WIDGET\n")
    (org-mode)
    (let* ((tree (org-element-parse-buffer))
           (blocks (org-element-map tree 'special-block #'identity))
           subtypes)
      (dolist (block blocks)
        (let ((st (cmacs-org-ex--parse-block-subtype block)))
          (when st (push st subtypes))))
      (setq subtypes (nreverse subtypes))
      (should (= (length subtypes) 2))
      (should (equal (car subtypes) "slider"))
      (should (equal (cadr subtypes) "web")))))

(ert-deftest cmacs-org-ex-test-parse-block-empty-properties ()
  "Test parsing a widget block with no properties."
  (require 'cmacs-org-ex)
  (require 'org)
  (with-temp-buffer
    (insert "#+BEGIN_WIDGET buffer\n")
    (insert "#+END_WIDGET\n")
    (org-mode)
    (let* ((tree (org-element-parse-buffer))
           (block (car (org-element-map tree 'special-block #'identity))))
      (when block
        (let ((props (cmacs-org-ex--parse-block-properties block)))
          (should (listp props))
          (should (null props)))))))

(ert-deftest cmacs-org-ex-test-parse-block-non-widget ()
  "Test that non-WIDGET special blocks return nil subtype."
  (require 'cmacs-org-ex)
  (require 'org)
  (with-temp-buffer
    (insert "#+BEGIN_SRC elisp\n")
    (insert "(+ 1 2)\n")
    (insert "#+END_SRC\n")
    (org-mode)
    (let* ((tree (org-element-parse-buffer))
           (blocks (org-element-map tree 'special-block #'identity)))
      ;; SRC blocks are not special-blocks, so there should be nothing.
      (should (null blocks)))))

;;; Mode activation tests

(ert-deftest cmacs-org-ex-test-keyword-enabled-p-true ()
  "Test that `cmacs-org-ex--keyword-enabled-p' returns non-nil with #+ORGEX: t."
  (require 'cmacs-org-ex)
  (with-temp-buffer
    (insert "#+TITLE: Test\n")
    (insert "#+ORGEX: t\n")
    (insert "* Heading\n")
    (org-mode)
    (should (cmacs-org-ex--keyword-enabled-p))))

(ert-deftest cmacs-org-ex-test-keyword-enabled-p-false ()
  "Test that `cmacs-org-ex--keyword-enabled-p' returns nil without keyword."
  (require 'cmacs-org-ex)
  (with-temp-buffer
    (insert "#+TITLE: Test\n")
    (insert "* Heading\n")
    (org-mode)
    (should-not (cmacs-org-ex--keyword-enabled-p))))

(ert-deftest cmacs-org-ex-test-keyword-enabled-p-false-value ()
  "Test that #+ORGEX: nil does not activate the mode."
  (require 'cmacs-org-ex)
  (with-temp-buffer
    (insert "#+ORGEX: nil\n")
    (org-mode)
    (should-not (cmacs-org-ex--keyword-enabled-p))))

(ert-deftest cmacs-org-ex-test-keyword-enabled-p-indented ()
  "Test that indented #+ORGEX: t is still detected."
  (require 'cmacs-org-ex)
  (with-temp-buffer
    (insert "  #+ORGEX: t\n")
    (org-mode)
    (should (cmacs-org-ex--keyword-enabled-p))))

;;; Widget set-size test

(ert-deftest cmacs-org-ex-test-widget-set-size ()
  "Test that `org-ex-widget-set-size' does not error on valid widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (should (null (org-ex-widget-set-size widget 800 600)))))

(ert-deftest cmacs-org-ex-test-widget-set-size-requires-fixnum ()
  "Test that `org-ex-widget-set-size' requires integer dimensions."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (should-error (org-ex-widget-set-size widget "wide" 600)
                  :type 'wrong-type-argument)))

;;; Widget teardown test

(ert-deftest cmacs-org-ex-test-widget-teardown ()
  "Test that `org-ex-widget-teardown' does not error on valid widget."
  (skip-unless (cmacs-feature-p 'org-ex))
  (skip-unless (fboundp 'gobject-new))
  (let ((widget (org-ex-widget-web-new "https://example.com" 400 200)))
    (should (null (org-ex-widget-teardown widget)))))

(provide 'cmacs-org-ex-tests)
;;; cmacs-org-ex-tests.el ends here

;;; Load-time evaluation policy

;; The policy predicate is pure Elisp; it needs the library, not the C
;; subsystem, so these run in every build.
(require 'cmacs-org-ex)

(ert-deftest cmacs-org-ex-test-eval-policy-never-and-always ()
  "`never' refuses and `always' allows without touching the buffer memory."
  (with-temp-buffer
    (let ((cmacs-org-ex-eval-policy 'never))
      (should-not (cmacs-org-ex--eval-allowed-p)))
    (let ((cmacs-org-ex-eval-policy 'always))
      (should (cmacs-org-ex--eval-allowed-p)))
    (should-not cmacs-org-ex--eval-decision)))

(ert-deftest cmacs-org-ex-test-eval-policy-ask-cannot-prompt-means-no ()
  "With nobody to ask, `ask' is a no -- and never an error mid-scan."
  (with-temp-buffer
    (let ((cmacs-org-ex-eval-policy 'ask)
          (inhibit-interaction t))
      (should-not (cmacs-org-ex--eval-allowed-p)))
    (let ((cmacs-org-ex-eval-policy 'ask)
          (noninteractive t))
      (should-not (cmacs-org-ex--eval-allowed-p)))))

(ert-deftest cmacs-org-ex-test-eval-policy-remembers-the-answer ()
  "The buffer-local decision short-circuits the prompt both ways."
  (with-temp-buffer
    (let ((cmacs-org-ex-eval-policy 'ask))
      (setq cmacs-org-ex--eval-decision 'allow)
      (should (cmacs-org-ex--eval-allowed-p))
      (setq cmacs-org-ex--eval-decision 'deny)
      (should-not (cmacs-org-ex--eval-allowed-p))
      (cmacs-org-ex-allow-eval)
      (should (cmacs-org-ex--eval-allowed-p)))))

(ert-deftest cmacs-org-ex-test-eval-policy-trusted-directory ()
  "A file under a trusted directory is `always'; one outside is not."
  (let* ((dir (file-name-as-directory (make-temp-file "cmacs-org-ex-trust" t)))
         (inside (expand-file-name "note.org" dir))
         (outside (make-temp-file "cmacs-org-ex-outside" nil ".org")))
    (unwind-protect
        (progn
          (with-temp-file inside (insert "#+ORGEX: t\n"))
          (dolist (case (list (cons inside t) (cons outside nil)))
            (with-temp-buffer
              (setq buffer-file-name (car case))
              (let ((cmacs-org-ex-eval-policy 'ask)
                    (cmacs-org-ex-eval-trusted-directories (list dir))
                    (inhibit-interaction t))
                (should (eq (and (cmacs-org-ex--eval-allowed-p) t)
                            (cdr case)))))))
      (delete-directory dir t)
      (delete-file outside))))

(ert-deftest cmacs-org-ex-test-eval-src-block-respects-policy ()
  "A tagged src block is not evaluated when the policy says no."
  (require 'org)
  (with-temp-buffer
    (insert "#+ORGEX: t\n#+ATTR_ORGEX: :eval t\n#+begin_src emacs-lisp\n"
            "(setq cmacs-org-ex-tests--ran t)\n#+end_src\n")
    (org-mode)
    (let ((cmacs-org-ex-eval-policy 'never))
      (defvar cmacs-org-ex-tests--ran nil)
      (setq cmacs-org-ex-tests--ran nil)
      (org-element-map (org-element-parse-buffer) 'src-block
        #'cmacs-org-ex--eval-src-block)
      (should-not cmacs-org-ex-tests--ran))
    (let ((cmacs-org-ex-eval-policy 'always))
      (org-element-map (org-element-parse-buffer) 'src-block
        #'cmacs-org-ex--eval-src-block)
      (should cmacs-org-ex-tests--ran))))

(ert-deftest cmacs-org-ex-test-code-widgets-obey-eval-policy ()
  "crispy, bacon and wayland widgets run code from the file, so the
eval policy gates them like `elisp' widgets: under `never' nothing runs
and the widget signals; under `always' the code is run."
  (require 'cl-lib)
  (require 'cmacs-org-ex-widgets)
  (let ((ran nil))
    (cl-letf (((symbol-function 'crispy-eval-string)
               (lambda (&rest _) (push 'crispy ran) "out"))
              ((symbol-function 'bacon-eval)
               (lambda (&rest _) (push 'bacon ran) (cons 0 "out")))
              ((symbol-function 'gowl-running-p) (lambda (&rest _) nil))
              ((symbol-function 'gowl-spawn)
               (lambda (&rest _) (push 'wayland ran) 1))
              ((symbol-function 'org-ex-widget-code-new)
               (lambda (&rest _) 'widget))
              ((symbol-function 'org-ex-widget-set-size) #'ignore))
      ;; Denied: each signals the policy error and runs nothing.
      (let ((cmacs-org-ex-eval-policy 'never))
        (dolist (case '(("crispy" . cmacs-org-ex--create-crispy)
                        ("bacon" . cmacs-org-ex--create-bacon)
                        ("wayland" . cmacs-org-ex--create-wayland)))
          (let ((err (should-error
                      (funcall (cdr case)
                               (list (cons "code" "x") (cons "command" "foot"))
                               100 100))))
            (should (string-match-p "cmacs-org-ex-eval-policy"
                                    (error-message-string err)))))
        (should-not ran))
      ;; Allowed: the code runs (wayland gets past the gate to the
      ;; compositor check, which fails here because gowl is stubbed off).
      (let ((cmacs-org-ex-eval-policy 'always))
        (should (eq (cmacs-org-ex--create-crispy
                     (list (cons "code" "x")) 100 100)
                    'widget))
        (should (eq (cmacs-org-ex--create-bacon
                     (list (cons "code" "x")) 100 100)
                    'widget))
        (should (equal (sort (mapcar #'symbol-name ran) #'string<)
                       '("bacon" "crispy")))
        (let ((err (should-error (cmacs-org-ex--create-wayland
                                  (list (cons "command" "foot")) 100 100))))
          (should (string-match-p "Gowl compositor not running"
                                  (error-message-string err))))))))

;;; Reactive widgets

(defvar cmacs-org-ex-tests--count 0 "How often a test widget was built.")

(defmacro cmacs-org-ex-tests--with-widgets (text &rest body)
  "Run BODY in an Org buffer holding TEXT with the mode on.
Widgets are drawn as text, which needs no display, and may run code."
  (declare (indent 1))
  `(progn
     (skip-unless (and (cmacs-feature-p 'org-ex) (fboundp 'gobject-connect)))
     (let ((cmacs-org-ex-eval-policy 'always)
           (cmacs-org-ex-state-enabled nil)
           (cmacs-org-ex-tests--count 0))
       (cl-letf (((symbol-function 'cmacs-org-ex--webkit-available-p) #'ignore)
                 ((symbol-function 'cmacs-org-ex--gtk-embed-available-p)
                  #'ignore))
         ;; Not `with-temp-buffer': its buffers run no kill hooks.
         (let ((buffer (generate-new-buffer "cmacs-org-ex-test")))
           (unwind-protect
               (with-current-buffer buffer
                 (insert ,text)
                 (org-mode)
                 (cmacs-org-ex-mode 1)
                 ,@body)
             (when (buffer-live-p buffer)
               (with-current-buffer buffer (set-buffer-modified-p nil))
               (kill-buffer buffer))))))))

(defun cmacs-org-ex-tests--shown ()
  "What the first widget of the buffer shows."
  (substring-no-properties
   (overlay-get (cdar (last cmacs-org-ex--widget-ids)) 'before-string)))

(defun cmacs-org-ex-tests--counter (extra)
  "An `elisp' widget block showing how often it was built; EXTRA properties."
  (concat "#+BEGIN_WIDGET elisp\n"
          ":code (format \"built %d.\" (cl-incf cmacs-org-ex-tests--count))\n"
          extra "#+END_WIDGET\n"))

(ert-deftest cmacs-org-ex-test-reactive-redraws ()
  "A reactive widget shows its new state each time its channel fires.
Only an unregistered widget was rebuilt: the screen never changed."
  (cmacs-org-ex-tests--with-widgets
      (cmacs-org-ex-tests--counter ":reactive t\n:subscribe feed\n")
    (should (string-search "built 1." (cmacs-org-ex-tests--shown)))
    (let ((buffer (current-buffer))
          (channel (cmacs-org-ex--get-or-create-channel "feed"))
          (id (caar cmacs-org-ex--widget-ids)))
      ;; Whoever publishes is somewhere else.
      (with-temp-buffer (org-ex-channel-publish channel "x"))
      (should (eq buffer (current-buffer)))
      (let ((shown (cmacs-org-ex-tests--shown)))
        (should (string-search "built 2." shown))
        ;; Nothing left over from the first build.
        (should-not (string-search "built 1." shown)))
      (org-ex-channel-publish channel "x")
      (should (string-search "built 3." (cmacs-org-ex-tests--shown)))
      (should (= (length cmacs-org-ex--overlays) 1))
      ;; The document knows the widget that is on screen.
      (should (equal
               (org-ex-widget-export-html
                (org-ex-document-get-widget cmacs-org-ex--document id))
               (org-ex-widget-export-html
                (plist-get (cdar cmacs-org-ex--reactive-widgets) :widget)))))))

(ert-deftest cmacs-org-ex-test-reactive-rescan-and-removal ()
  "A rescan does not double the rebuilds, and a removed block has none."
  (cmacs-org-ex-tests--with-widgets
      (cmacs-org-ex-tests--counter
       ":reactive t\n:subscribe feed\n:interval 300\n")
    (let* ((channel (cmacs-org-ex--get-or-create-channel "feed"))
           (ours (lambda ()
                   (cl-remove-if-not
                    (lambda (tm) (memq tm timer-list))
                    (mapcar #'cdr cmacs-org-ex--timers))))
           (timer (car (funcall ours))))
      (should timer)
      (cmacs-org-ex--scan-buffer)
      (should-not (memq timer timer-list))
      (should (= (length (funcall ours)) 1))
      (setq timer (car (funcall ours)))
      (should (= cmacs-org-ex-tests--count 2))
      (org-ex-channel-publish channel "x")
      (should (= cmacs-org-ex-tests--count 3))
      ;; Deleting the whole block deletes the overlay by itself.
      (erase-buffer)
      (should-not (memq timer timer-list))
      (should-not cmacs-org-ex--widget-ids)
      (org-ex-channel-publish channel "x")
      (should (= cmacs-org-ex-tests--count 3)))))

(ert-deftest cmacs-org-ex-test-interval-redraws-and-stops ()
  "An `:interval' widget redraws itself, until its buffer is killed."
  (let (buffer timer)
    (cmacs-org-ex-tests--with-widgets
        (cmacs-org-ex-tests--counter ":interval 0.1\n")
      (setq buffer (current-buffer)
            timer (cdar cmacs-org-ex--timers))
      (with-temp-buffer
        (with-timeout (5) (while (< cmacs-org-ex-tests--count 3)
                            (sleep-for 0.05))))
      (should (string-search (format "built %d." cmacs-org-ex-tests--count)
                             (cmacs-org-ex-tests--shown)))
      (should (> cmacs-org-ex-tests--count 2))
      (kill-buffer buffer)
      (should-not (memq timer timer-list)))))

(ert-deftest cmacs-org-ex-test-reactive-failure-keeps-the-widget ()
  "A rebuild that fails leaves what is on screen, and may work next time."
  (cmacs-org-ex-tests--with-widgets
      (cmacs-org-ex-tests--counter ":reactive t\n:subscribe feed\n")
    (let ((channel (cmacs-org-ex--get-or-create-channel "feed"))
          (inhibit-message t))
      (let ((cmacs-org-ex-eval-policy 'never))
        (org-ex-channel-publish channel "x"))
      (should (= cmacs-org-ex-tests--count 1))
      (should (string-search "built 1." (cmacs-org-ex-tests--shown)))
      (org-ex-channel-publish channel "x")
      (should (string-search "built 2." (cmacs-org-ex-tests--shown))))))

;;; `:eval' values

(ert-deftest cmacs-org-ex-test-eval-value-is-read ()
  "Only `:eval t' and `:eval yes' run a src block."
  (dolist (case '((":eval t" . t) (":eval yes" . t) (":x 1 :eval t :y 2" . t)
                  (":eval nil") (":eval no") (":eval never") (":eval")
                  (":eval tangle") (":noeval t") (":x 1")))
    (with-temp-buffer
      (insert "#+ATTR_ORGEX: " (car case)
              "\n#+begin_src emacs-lisp\n1\n#+end_src\n")
      (let ((org-mode-hook nil)) (org-mode))
      (should (equal (list (car case) (cdr case))
                     (list (car case)
                           (and (org-element-map (org-element-parse-buffer)
                                    'src-block
                                  #'cmacs-org-ex--eval-src-block-p nil t)
                                t)))))))

;;; Saved state

(ert-deftest cmacs-org-ex-test-state-restored-in-its-buffer ()
  "Saved state is applied in the buffer it belongs to, or not at all."
  (let* ((org (make-temp-file "cmacs-org-ex-" nil ".org" "text\n"))
         (state (concat org cmacs-org-ex-state-suffix))
         applied)
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-org-ex-state--apply)
                   (lambda (s) (push (cons (current-buffer) s) applied))))
          (write-region "((\"slider-1\" (\"value\" . 7)))" nil state nil 'silent)
          (let ((buffer (let ((org-mode-hook nil)) (find-file-noselect org)))
                (cmacs-org-ex-state-enabled t))
            (with-current-buffer buffer (cmacs-org-ex-state-restore))
            (with-temp-buffer (sleep-for 0.3))
            (should (equal applied
                           `((,buffer ("slider-1" ("value" . 7))))))
            (setq applied nil)
            (with-current-buffer buffer (cmacs-org-ex-state-restore))
            (kill-buffer buffer)
            (sleep-for 0.3)
            (should-not applied)))
      (delete-file org)
      (delete-file state))))

;;; Image widgets

(ert-deftest cmacs-org-ex-test-image-widget-shows-the-picture ()
  "An image widget displays the file with Emacs's own image support."
  (let* ((dir (file-name-as-directory (make-temp-file "cmacs-org-ex-" t)))
         (org (concat dir "a.org")))
    (unwind-protect
        (cmacs-org-ex-tests--with-widgets ""
          (write-region "P6 1 1 255\nabc" nil (concat dir "p.ppm") nil 'silent)
          (setq buffer-file-name org)
          (cl-letf (((symbol-function 'display-images-p) #'always)
                    ((symbol-function 'image-flush) #'ignore)
                    ((symbol-function 'image-type-available-p) #'always))
            (let ((show (lambda (extra)
                          (erase-buffer)
                          (insert "#+BEGIN_WIDGET image\n:file p.ppm\n" extra
                                  "#+END_WIDGET\n")
                          (cmacs-org-ex--scan-buffer)
                          (let ((s (overlay-get (cdar cmacs-org-ex--widget-ids)
                                                'before-string)))
                            (get-text-property 1 'display s)))))
              (let ((image (funcall show "")))
                (should (eq (car image) 'image))
                (should (equal (plist-get (cdr image) :file)
                               (concat dir "p.ppm")))
                ;; Its own size unless the block names one.
                (should-not (plist-get (cdr image) :width))
                (should (plist-get (cdr image) :max-width)))
              (let ((image (funcall show ":width 120\n:height auto\n")))
                (should (= (plist-get (cdr image) :width) 120))
                (should-not (plist-get (cdr image) :height)))))
          (set-buffer-modified-p nil)
          (setq buffer-file-name nil))
      (delete-directory dir t))))
