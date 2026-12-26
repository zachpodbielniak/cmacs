;;; cmacs-secondbrain-ingest-tests.el --- Tests for the second-brain ingester  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Three tiers.
;;
;;   - Pure transforms: classification, slugs, the Markdown and CSV
;;     readers, caption parsing, the HTML reader on a fixture, redaction,
;;     the analysis JSON reader, option normalisation, robots.txt.  No
;;     network, no model, no notes tree.
;;
;;   - The pipeline on a temporary notes tree with the model disabled:
;;     every fixture format goes in and an Org node comes out with an id,
;;     a header, an index bullet and the right placement; collisions,
;;     appends, explicit directories, dry runs and cancellation.
;;
;;   - The surfaces: the D-Bus interface (Tree, Ingest, IngestStatus,
;;     Doctor) through the live service, and `emacsctl sb'.  Skipped
;;     when the build lacks them.
;;
;; Nothing here reaches the network or a model.  The YouTube and web
;; fetch paths are exercised up to their command builders and response
;; handling; the live paths were verified by hand and are documented as
;; such rather than tested against a service that may be down.

;;; Code:

(require 'ert)
(require 'cmacs)
(require 'cl-lib)
(require 'cmacs-secondbrain-ingest-extract)
(require 'cmacs-secondbrain-ingest-ai)
(require 'cmacs-secondbrain-ingest)

(defconst cmacs-secondbrain-ingest-tests--fixtures
  (expand-file-name "fixtures/ingest"
                    (file-name-directory (or load-file-name buffer-file-name
                                             default-directory)))
  "Where the fixture files live.")

(defconst cmacs-secondbrain-ingest-tests--office-fixtures
  (expand-file-name "fixtures/office"
                    (file-name-directory (or load-file-name buffer-file-name
                                             default-directory))))

(defun cmacs-secondbrain-ingest-tests--fixture (name)
  (expand-file-name name cmacs-secondbrain-ingest-tests--fixtures))

(defun cmacs-secondbrain-ingest-tests--read (file)
  (with-temp-buffer (insert-file-contents file) (buffer-string)))

(defmacro cmacs-secondbrain-ingest-tests--with-root (var &rest body)
  "Run BODY with VAR bound to a fresh PARA tree, the ingester pointed at it,
the model off and related-note search off."
  (declare (indent 1) (debug t))
  `(let* ((,var (file-name-as-directory (make-temp-file "sbi-test-root-" t)))
          (cmacs-secondbrain-ingest-root ,var)
          (cmacs-secondbrain-ingest-link-related nil)
          (cmacs-secondbrain-ingest-refresh-view nil)
          (cmacs-secondbrain-ingest-update-roam-db nil)
          (cmacs-secondbrain-ingest-placement 'inbox)
          (cmacs-secondbrain-ingest-verbose nil)
          (cmacs-secondbrain-ingest--jobs nil))
     (dolist (d '("00_inbox" "01_projects/personal" "01_projects/work"
                  "02_areas/personal" "02_areas/dailies" "03_resources/personal"
                  "03_resources/technical/linux" "04_archives/01_projects"))
       (make-directory (expand-file-name d ,var) t))
     (with-temp-file (expand-file-name "00_index.org" ,var)
       (insert ":PROPERTIES:\n:ID:       root-index\n:END:\n#+title: Notes\n\n* Contents\n- [[id:x][Existing]]\n"))
     (with-temp-file (expand-file-name "03_resources/technical/linux/00_index.org" ,var)
       (insert ":PROPERTIES:\n:ID:       linux-index\n:END:\n#+title: Linux Index\n\n- [[id:y][Some note]]\n"))
     (unwind-protect (progn ,@body)
       (ignore-errors (delete-directory ,var t)))))

(defun cmacs-secondbrain-ingest-tests--run (input &rest opts)
  "Ingest INPUT with OPTS and the model off; wait; return the job."
  (let ((jobs (apply #'cmacs-secondbrain-ingest-run input :no-ai t opts)))
    (cmacs-secondbrain-ingest-wait jobs 30)
    (car jobs)))

;;;; Classification -------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-classify-urls ()
  "YouTube in all its spellings, plain URLs, and files by extension."
  (dolist (u '("https://youtu.be/dQw4w9WgXcQ"
               "https://www.youtube.com/watch?v=dQw4w9WgXcQ&t=1"
               "https://youtube.com/shorts/abc123"
               "https://m.youtube.com/watch?v=abc"
               "https://music.youtube.com/watch?v=abc"
               "https://www.youtube.com/live/abc"))
    (should (eq 'youtube (plist-get (cmacs-secondbrain-ingest-classify u) :kind))))
  (should (eq 'url (plist-get (cmacs-secondbrain-ingest-classify "https://example.com/x") :kind)))
  (should (plist-get (cmacs-secondbrain-ingest-classify "https://example.com/x") :url-p))
  (should (eq 'pdf (plist-get (cmacs-secondbrain-ingest-classify "/no/such/file.PDF") :kind)))
  (should (eq 'office (plist-get (cmacs-secondbrain-ingest-classify "a.docx") :kind)))
  (should (eq 'office-legacy (plist-get (cmacs-secondbrain-ingest-classify "a.doc") :kind)))
  (should (eq 'email (plist-get (cmacs-secondbrain-ingest-classify "a.eml") :kind)))
  (should (eq 'audio (plist-get (cmacs-secondbrain-ingest-classify "a.opus") :kind)))
  (should (eq 'video (plist-get (cmacs-secondbrain-ingest-classify "a.mkv") :kind)))
  (should (eq 'data (plist-get (cmacs-secondbrain-ingest-classify "a.yaml") :kind)))
  (should (eq 'markdown (plist-get (cmacs-secondbrain-ingest-classify "x" "md") :kind)))
  (should (eq 'org (plist-get (cmacs-secondbrain-ingest-classify "x" 'org) :kind))))

(ert-deftest cmacs-secondbrain-ingest-test-classify-sniffs-extensionless ()
  "A file with no extension is classified by its bytes."
  (let ((pdf (make-temp-file "sbi-sniff-"))
        (org (make-temp-file "sbi-sniff-"))
        (txt (make-temp-file "sbi-sniff-")))
    (unwind-protect
        (progn
          (with-temp-file pdf (set-buffer-multibyte nil) (insert "%PDF-1.4\n%garbage"))
          (with-temp-file org (insert "#+title: Hello\n\n* Body\n"))
          (with-temp-file txt (insert "just words\n"))
          (should (eq 'pdf (plist-get (cmacs-secondbrain-ingest-classify pdf) :kind)))
          (should (eq 'org (plist-get (cmacs-secondbrain-ingest-classify org) :kind)))
          (should (eq 'text (plist-get (cmacs-secondbrain-ingest-classify txt) :kind))))
      (dolist (f (list pdf org txt)) (ignore-errors (delete-file f))))))

;;;; Slugs and names ----------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-slugify ()
  (should (equal "cafe_how_to_x_2026" (cmacs-secondbrain-ingest-slugify "  Café: How-To X! (2026) ")))
  (should (equal "untitled" (cmacs-secondbrain-ingest-slugify "!!!")))
  (should (equal "abc" (cmacs-secondbrain-ingest-slugify "abc_def" 4)))
  (should (equal "dont_stop" (cmacs-secondbrain-ingest-slugify "Don't Stop"))))

(ert-deftest cmacs-secondbrain-ingest-test-filename-from-url ()
  (should (equal "how_to_x" (cmacs-secondbrain-ingest-filename-from-url
                             "https://example.com/blog/how-to-x.html?a=1#frag")))
  (should (equal "example_com" (cmacs-secondbrain-ingest-filename-from-url "https://www.example.com/")))
  (should (equal "example_com" (cmacs-secondbrain-ingest-filename-from-url "https://example.com/index.php"))))

(ert-deftest cmacs-secondbrain-ingest-test-slug-tag ()
  (should (equal "foo_bar" (cmacs-secondbrain-ingest-slug-tag "#Foo Bar")))
  (should (equal "" (cmacs-secondbrain-ingest-slug-tag "###"))))

;;;; Readers --------------------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-markdown-native ()
  "The no-pandoc Markdown reader handles the constructs notes actually use."
  (let ((org (cmacs-secondbrain-ingest-markdown->org
              (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-tests--fixture "sample.md")))))
    (should (string-match-p "^\\* Systemd Timers$" org))
    (should (string-match-p "^\\*\\* Steps$" org))
    (should (string-match-p "\\*timers\\*" org))
    (should (string-match-p "~code~" org))
    (should (string-match-p "\\[\\[https://example.com\\]\\[link\\]\\]" org))
    (should (string-match-p "^- \\[ \\] follow up" org))
    (should (string-match-p "~\\.timer~" org)))
  (let ((org (cmacs-secondbrain-ingest-markdown->org
              "a **b** and _c_ and snake_case_name\n\n```sh\necho hi\n#+end_src\n```\n\n| x | y |\n|---|:-:|\n| 1 | 2 |\n\n> q\n")))
    (should (string-match-p "\\*b\\*" org))
    (should (string-match-p "/c/" org))
    (should (string-match-p "snake_case_name" org))
    ;; A line that would close the block early is escaped with a comma.
    (should (string-match-p "#\\+begin_src sh\necho hi\n,#\\+end_src\n#\\+end_src" org))
    (should (string-match-p "|---\\+---|" org))
    (should (string-match-p "#\\+begin_quote\nq\n#\\+end_quote" org))))

(ert-deftest cmacs-secondbrain-ingest-test-csv ()
  "Quoted fields, doubled quotes and embedded delimiters survive."
  (let ((rows (cmacs-secondbrain-ingest-parse-csv
               (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-tests--fixture "sample.csv")))))
    (should (= 3 (length rows)))
    (should (equal '("name" "role" "notes") (car rows)))
    (should (equal "Owns the \"budget\" question" (nth 2 (nth 1 rows))))
    (should (equal "Likes commas, apparently" (nth 2 (nth 2 rows)))))
  (let ((table (cmacs-secondbrain-ingest-data->org "a,b\n1,x|y\n" "csv")))
    (should (string-match-p "^| a | b |\n|---\\+---|\n| 1 | x\\\\vert{}y |$" table)))
  (should (string-match-p "#\\+begin_src json" (cmacs-secondbrain-ingest-data->org "{\"a\":1}" "json")))
  (should (equal "\t" (cmacs-secondbrain-ingest--csv-delimiter "a\tb\tc\n1\t2\t3"))))

(ert-deftest cmacs-secondbrain-ingest-test-vtt ()
  "Rolling YouTube captions collapse to one line each with real end times."
  (let ((segs (cmacs-secondbrain-ingest-parse-vtt
               (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-tests--fixture "sample.vtt")))))
    (should (equal '("welcome to the talk" "today we cover" "systemd & timers" "thanks for watching")
                   (mapcar (lambda (s) (cdr (assq :text s))) segs)))
    (should (= 0 (cdr (assq :start (car segs)))))
    (should (= 2500 (cdr (assq :end (car segs)))))
    (should (= 68 (cmacs-secondbrain-ingest-segments-duration segs)))
    (let ((cmacs-secondbrain-ingest-transcript-paragraph-seconds 60))
      (let ((paras (cmacs-secondbrain-ingest-segments->paragraphs segs t)))
        (should (string-prefix-p "[0:00] welcome to the talk" paras))
        (should (string-match-p "\n\n\\[1:05\\] thanks for watching\\'" paras))))))

(ert-deftest cmacs-secondbrain-ingest-test-clock ()
  (should (equal "0:05" (cmacs-secondbrain-ingest-ms->clock 5000)))
  (should (equal "1:01:05" (cmacs-secondbrain-ingest-ms->clock 3665000))))

(ert-deftest cmacs-secondbrain-ingest-test-html-reader ()
  "The article is found, the chrome dropped, the metadata read."
  (skip-unless (fboundp 'libxml-parse-html-region))
  (let* ((html (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-tests--fixture "sample.html")))
         (doc (cmacs-secondbrain-ingest-html->doc html "https://example.com/posts/hello")))
    (should (equal "Hello Post" (plist-get doc :title)))
    (should (equal "A post about greetings." (plist-get doc :description)))
    (should (equal "Alice Example" (cdr (assoc "Author" (plist-get doc :meta)))))
    (should (string-match-p "first paragraph" (plist-get doc :text)))
    (should-not (string-match-p "Subscribe" (plist-get doc :text)))
    (should-not (string-match-p "Copyright" (plist-get doc :text)))
    (should-not (string-match-p "About" (plist-get doc :body)))
    ;; With a working pandoc the heading is an Org heading; the shr
    ;; fallback keeps it as text.  The test runner's HOME is
    ;; /nonexistent, which breaks a distrobox-exported pandoc, so the
    ;; fallback is what usually runs here.  Either way the heading is
    ;; present and the navigation is not.
    (should (string-match-p "Hello Post" (plist-get doc :body)))
    (when (equal (plist-get doc :extractor) 'libxml+pandoc)
      (unless (plist-get doc :warnings)
        (should (string-match-p "^\\* Hello Post" (plist-get doc :body)))))
    (should (equal "https://example.com/posts/hello"
                   (cmacs-secondbrain-ingest-html-saved-from html)))
    (should (equal '("https://example.com/other")
                   (cmacs-secondbrain-ingest-html-links
                    "<a href='/other'>x</a><a href='#f'>y</a><a href='mailto:a'>z</a><a href='/other#x'>w</a>"
                    "https://example.com/p")))))

(ert-deftest cmacs-secondbrain-ingest-test-eml-reader ()
  "Headers decode, the text part is taken, attachments are listed not inlined."
  (let ((doc (cmacs-secondbrain-ingest-eml->doc (cmacs-secondbrain-ingest-tests--fixture "sample.eml"))))
    (should (equal "Quarterly plan – draft" (plist-get doc :title)))
    (should (equal "Alice Example <alice@example.com>" (cdr (assoc "From" (plist-get doc :meta)))))
    (should (string-match-p "plan.pdf (application/pdf)" (cdr (assoc "Attachments" (plist-get doc :meta)))))
    (should (string-match-p "hiring freeze" (plist-get doc :body)))
    (should-not (string-match-p "JVBERi" (plist-get doc :body)))))

(ert-deftest cmacs-secondbrain-ingest-test-org-header-strip ()
  (let ((r (cmacs-secondbrain-ingest-strip-org-header
            ":PROPERTIES:\n:ID:       abc-1\n:END:\n#+title: T\n#+filetags: :a:b:\n\n* Body\ntext")))
    (should (equal "abc-1" (cdr (assoc "id" (car r)))))
    (should (equal "T" (cdr (assoc "title" (car r)))))
    (should (equal "* Body\ntext" (cdr r)))))

(ert-deftest cmacs-secondbrain-ingest-test-prose-heuristic ()
  (should (cmacs-secondbrain-ingest-looks-like-prose-p
           "This is a sentence that is long enough and ends with a full stop.\nAnother sentence follows it and also ends properly."))
  (should-not (cmacs-secondbrain-ingest-looks-like-prose-p "{\n  \"a\": 1,\n  \"b\": 2\n}"))
  (should (equal "one two\n\nthree" (cmacs-secondbrain-ingest-paragraphs->org "one\ntwo\n\nthree")))
  (should (equal "- a\n- b" (cmacs-secondbrain-ingest-paragraphs->org "- a\n- b"))))

(ert-deftest cmacs-secondbrain-ingest-test-demote-and-custom-ids ()
  (should (equal "** A\n*** B" (cmacs-secondbrain-ingest-demote "* A\n** B")))
  (should (equal "* A\ntext\n" (cmacs-secondbrain-ingest-strip-custom-ids
                                "* A\n:PROPERTIES:\n:CUSTOM_ID: a\n:END:\ntext\n"))))

;;;; Commands the pipeline would run ------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-ytdlp-commands ()
  (skip-unless (cmacs-secondbrain-ingest-tool-p 'yt-dlp))
  (let ((cmd (cmacs-secondbrain-ingest-ytdlp-subtitles-command "https://youtu.be/x" "/tmp/d")))
    (should (member "--write-auto-subs" cmd))
    (should (member "--skip-download" cmd))
    (should (equal "https://youtu.be/x" (car (last cmd))))
    (should (member "--" cmd)))
  (should (member "-J" (cmacs-secondbrain-ingest-ytdlp-metadata-command "u")))
  (let ((cmd (cmacs-secondbrain-ingest-ytdlp-audio-command "u" "/tmp/d")))
    (should (member "bestaudio/best" cmd))))

(ert-deftest cmacs-secondbrain-ingest-test-ytdlp-metadata ()
  (let ((meta (cmacs-secondbrain-ingest-ytdlp-meta->alist
               "{\"id\":\"abc\",\"title\":\"T\",\"channel\":\"C\",\"duration\":3725,\"upload_date\":\"20260101\",\"webpage_url\":\"https://youtu.be/abc\",\"chapters\":[{\"start_time\":0,\"title\":\"Intro\"}]}")))
    (should (equal "T" (cdr (assoc "title" meta))))
    (should (equal "1:02:05" (cdr (assoc "Duration" meta))))
    (should (equal "2026-01-01" (cdr (assoc "Uploaded" meta))))
    (should (equal '((0 . "Intro")) (cdr (assoc "chapters" meta))))))

(ert-deftest cmacs-secondbrain-ingest-test-ffmpeg-command ()
  (skip-unless (cmacs-secondbrain-ingest-tool-p 'ffmpeg))
  (let ((cmd (cmacs-secondbrain-ingest-ffmpeg-wav-command "/in.mp3" "/out.wav")))
    (should (member "16000" cmd))
    (should (member "pcm_s16le" cmd))
    (should (equal "/out.wav" (car (last cmd))))))

(ert-deftest cmacs-secondbrain-ingest-test-robots ()
  (let ((rules (cmacs-secondbrain-ingest-parse-robots
                (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-tests--fixture "robots.txt")))))
    (should (equal '("/admin/" "/tmp/") rules))
    (should (cmacs-secondbrain-ingest--robots-allow-p "https://x.com/blog/a" rules))
    (should-not (cmacs-secondbrain-ingest--robots-allow-p "https://x.com/admin/x" rules)))
  (should (cmacs-secondbrain-ingest--same-site-p "https://www.x.com/a" "https://x.com/b"))
  (should-not (cmacs-secondbrain-ingest--same-site-p "https://x.com/a" "https://y.com/b")))

;;;; Redaction ------------------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-redaction-defaults ()
  "Default rules catch secrets and leave ordinary numbers alone."
  (let ((r (cmacs-secondbrain-ingest-redact-count
            "mail a@b.co, call 555-123-4567, ts 1700000000, ip 10.0.0.1, AKIAABCDEFGHIJKLMNOP, order 12345678")))
    (should (= 4 (cdr r)))
    (should (string-match-p "<redacted:email>" (car r)))
    (should (string-match-p "<redacted:phone>" (car r)))
    (should (string-match-p "<redacted:ipv4>" (car r)))
    (should (string-match-p "<redacted:aws-key>" (car r)))
    (should (string-match-p "1700000000" (car r)))
    (should (string-match-p "12345678" (car r)))))

(ert-deftest cmacs-secondbrain-ingest-test-redaction-named-rules ()
  (should (= 1 (cdr (cmacs-secondbrain-ingest-redact-count "n 12345678" '(bank-account)))))
  (should (= 0 (cdr (cmacs-secondbrain-ingest-redact-count "n 12345678" '(email)))))
  (let ((cmacs-secondbrain-ingest-redaction-label-rule nil))
    (should (equal "<redacted>" (cmacs-secondbrain-ingest-redact "x@y.zz"))))
  (should (string-match-p "<redacted:private-key>"
                          (cmacs-secondbrain-ingest-redact
                           "-----BEGIN RSA PRIVATE KEY-----\nabc\n-----END RSA PRIVATE KEY-----"))))

;;;; The model's answer -------------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-analysis-json ()
  "Fenced, chatty JSON still parses; fields are validated and slugified."
  (let ((a (cmacs-secondbrain-ingest-normalize-analysis
            (cmacs-secondbrain-ingest-parse-json
             "Sure! ```json\n{\"title\":\" A Title \",\"description\":\"d\",\"summary_type\":\"Meeting\",\"tags\":[\"Foo Bar\",\"#baz\",\"foo_bar\"],\"para\":{\"path\":\"/03_resources/technical/linux/\",\"confidence\":\"0.8\",\"reason\":\"r\"},\"language\":\"EN\"}\n```"))))
    (should (equal "A Title" (plist-get a :title)))
    (should (eq 'meeting (plist-get a :summary-type)))
    (should (equal '("foo_bar" "baz") (plist-get a :tags)))
    (should (equal "03_resources/technical/linux" (plist-get a :path)))
    (should (= 0.8 (plist-get a :confidence)))
    (should (equal "en" (plist-get a :language))))
  (let ((a (cmacs-secondbrain-ingest-normalize-analysis
            (cmacs-secondbrain-ingest-parse-json "{\"summary_type\":\"nonsense\",\"para\":{\"confidence\":7}}"))))
    (should-not (plist-get a :summary-type))
    (should (= 1.0 (plist-get a :confidence))))
  (should-not (cmacs-secondbrain-ingest-parse-json "no json here"))
  (should-not (cmacs-secondbrain-ingest-normalize-analysis nil)))

(ert-deftest cmacs-secondbrain-ingest-test-summary-system ()
  (should (memq 'youtube (cmacs-secondbrain-ingest-summary-types)))
  (should (eq 'auto (car (cmacs-secondbrain-ingest-summary-types))))
  (let ((s (cmacs-secondbrain-ingest-summary-system 'meeting t "Be brief.")))
    (should (string-match-p "Action items" s))
    (should (string-match-p "Principles" s))
    (should (string-match-p "Be brief" s)))
  (should (string-match-p "TL;DR" (cmacs-secondbrain-ingest-summary-system 'no-such-type)))
  (should (eq 'youtube (cmacs-secondbrain-ingest-default-summary-type 'video)))
  (should (eq 'email (cmacs-secondbrain-ingest-default-summary-type 'email))))

(ert-deftest cmacs-secondbrain-ingest-test-sample ()
  (let ((s (cmacs-secondbrain-ingest-sample (make-string 1000 ?a) 100)))
    (should (string-match-p "characters omitted" s))
    (should (< (length s) 200)))
  (should (equal "abc" (cmacs-secondbrain-ingest-sample "abc" 100))))

(ert-deftest cmacs-secondbrain-ingest-test-analysis-prompt-mentions-tree ()
  (let ((p (cmacs-secondbrain-ingest-analysis-prompt
            (list :kind 'markdown :source "/x.md" :text "hello")
            "03_resources/technical (3 notes)"
            (list :para "03_resources" :tags '("linux")))))
    (should (string-match-p "03_resources/technical (3 notes)" p))
    (should (string-match-p "already decided the PARA category is 03_resources" p))
    (should (string-match-p "already tagged this: linux" p))
    (should (string-match-p "hello" p))))

;;;; Options and placement --------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-normalize-options ()
  (let ((o (cmacs-secondbrain-ingest-normalize-options
            '(:para "resource" :tags "a, B,c" :type "meeting" :sanitize "email,phone" :depth "2"))))
    (should (eq 'resources (plist-get o :para)))
    (should (equal '("a" "b" "c") (plist-get o :tags)))
    (should (eq 'meeting (plist-get o :type)))
    (should (equal '(email phone) (plist-get o :sanitize)))
    (should (= 2 (plist-get o :depth))))
  (should (eq 'detect (plist-get (cmacs-secondbrain-ingest-normalize-options '(:para "auto")) :para)))
  (should (eq t (plist-get (cmacs-secondbrain-ingest-normalize-options '(:sanitize "true")) :sanitize)))
  (should-error (cmacs-secondbrain-ingest-normalize-options '(:para "nonsense")))
  (should-error (cmacs-secondbrain-ingest-normalize-options '(:type "nonsense"))))

(ert-deftest cmacs-secondbrain-ingest-test-options-from-json ()
  (let ((o (cmacs-secondbrain-ingest-options-from-json
            "{\"para\":\"areas\",\"no_summary\":true,\"tags\":[\"x\",\"y\"],\"bogus\":1,\"max_pages\":5}")))
    (should (eq 'areas (plist-get o :para)))
    (should (eq t (plist-get o :no-summary)))
    (should (equal '("x" "y") (plist-get o :tags)))
    (should (= 5 (plist-get o :max-pages)))
    (should-not (plist-member o :bogus)))
  (should (null (cmacs-secondbrain-ingest-options-from-json "")))
  (should-error (cmacs-secondbrain-ingest-options-from-json "[1]")))

(ert-deftest cmacs-secondbrain-ingest-test-validate-path ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (should (cmacs-secondbrain-ingest-validate-path root "03_resources/technical/linux"))
    (should (cmacs-secondbrain-ingest-validate-path root "/03_resources/technical/linux/"))
    (should-not (cmacs-secondbrain-ingest-validate-path root "03_resources/technical/nope"))
    (should (cmacs-secondbrain-ingest-validate-path root "03_resources/technical/nope" t))
    (should-not (cmacs-secondbrain-ingest-validate-path root "../etc"))
    (should-not (cmacs-secondbrain-ingest-validate-path root "/etc"))
    (should-not (cmacs-secondbrain-ingest-validate-path root "04_archives/01_projects"))
    (should (cmacs-secondbrain-ingest-validate-path root "04_archives/01_projects" nil t))
    (should-not (cmacs-secondbrain-ingest-validate-path root "02_areas/dailies"))
    (should-not (cmacs-secondbrain-ingest-validate-path root "random/dir"))))

(ert-deftest cmacs-secondbrain-ingest-test-candidate-dirs ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((dirs (cmacs-secondbrain-ingest-candidate-dirs root)))
      (should (member "03_resources/technical/linux" dirs))
      (should (member "00_inbox" dirs))
      (should-not (cl-some (lambda (d) (string-prefix-p "04_archives" d)) dirs))
      (should-not (member "02_areas/dailies" dirs))
      ;; Shallowest first.
      (should (< (cl-position "03_resources" dirs :test #'equal)
                 (cl-position "03_resources/technical/linux" dirs :test #'equal))))
    (let ((dirs (cmacs-secondbrain-ingest-candidate-dirs root "01_projects")))
      (should (equal '("01_projects" "01_projects/personal" "01_projects/work") dirs)))))

(ert-deftest cmacs-secondbrain-ingest-test-tree ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((tree (cmacs-secondbrain-ingest-tree root)))
      (should (member "03_resources/technical/linux/" tree))
      (should (member "04_archives/" tree)))
    (should (equal '("03_resources/personal/" "03_resources/technical/" "03_resources/technical/linux/")
                   (cmacs-secondbrain-ingest-tree root 'resources)))
    (should-error (cmacs-secondbrain-ingest-tree root 'resources "nope"))
    (with-temp-file (expand-file-name "03_resources/technical/linux/a_note.org" root) (insert "x"))
    (should (member "03_resources/technical/linux/a_note.org"
                    (cmacs-secondbrain-ingest-tree root 'resources "technical" t)))
    (should-not (member "03_resources/technical/linux/00_index.org"
                        (cmacs-secondbrain-ingest-tree root 'resources "technical" t)))))

(ert-deftest cmacs-secondbrain-ingest-test-placement-fallbacks ()
  "A model answer below confidence, outside the tree, or in the archive goes to the inbox."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((job (cmacs-secondbrain-ingest-job--create :id "t" :input "x" :kind 'text :options nil)))
      (cl-flet ((place (a) (setf (cmacs-secondbrain-ingest-job-analysis job) a)
                       (setf (cmacs-secondbrain-ingest-job-warnings job) nil)
                       (cmacs-secondbrain-ingest--resolve-target-dir job)))
        (should (equal (expand-file-name "03_resources/technical/linux/" root)
                       (place '(:path "03_resources/technical/linux" :confidence 0.9))))
        (should (equal (expand-file-name "00_inbox/" root)
                       (place '(:path "03_resources/technical/linux" :confidence 0.3))))
        (should (cmacs-secondbrain-ingest-job-warnings job))
        (should (equal (expand-file-name "00_inbox/" root)
                       (place '(:path "03_resources/technical/made_up" :confidence 0.99))))
        (should (equal (expand-file-name "00_inbox/" root)
                       (place '(:path "04_archives/01_projects" :confidence 0.99))))
        (should (equal (expand-file-name "00_inbox/" root) (place nil)))))))

(ert-deftest cmacs-secondbrain-ingest-test-explicit-dirs ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (cl-flet ((dir-for (&rest opts)
                (cmacs-secondbrain-ingest--explicit-dir
                 (cmacs-secondbrain-ingest-job--create
                  :id "t" :input "x" :kind 'text
                  :options (cmacs-secondbrain-ingest-normalize-options opts)))))
      (should (equal (expand-file-name "03_resources/personal/" root) (dir-for :para "resources")))
      (should (equal (expand-file-name "00_inbox/" root) (dir-for :para "inbox")))
      (should (equal (expand-file-name "03_resources/technical/linux/" root)
                     (dir-for :para "resources" :category "technical/linux")))
      (should (equal (expand-file-name "01_projects/work/" root) (dir-for :directory "01_projects/work")))
      (should-not (dir-for :para "detect"))
      (should-not (dir-for))
      (let ((cmacs-secondbrain-ingest-create-directories nil))
        (should-error (dir-for :para "resources" :category "does/not/exist")))
      (should-error (dir-for :directory "/etc")))))

;;;; The pipeline, model off -------------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-markdown-explicit ()
  "A Markdown file lands where asked, as a node, in the index, with tags."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((job (cmacs-secondbrain-ingest-tests--run
                 (cmacs-secondbrain-ingest-tests--fixture "sample.md")
                 :para "resources" :category "technical/linux" :tags "linux, Systemd"))
           (file (cmacs-secondbrain-ingest-job-note-file job))
           (text (and file (cmacs-secondbrain-ingest-tests--read file))))
      (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
      (should (equal (expand-file-name "03_resources/technical/linux/systemd_timers.org" root) file))
      (should (string-match-p "\\`:PROPERTIES:\n:ID:       [0-9a-f-]+\n:END:\n#\\+title: Systemd Timers\n" text))
      (should (string-match-p "^#\\+filetags: :linux:systemd:$" text))
      (should (string-match-p "^#\\+categories: resources, technical, linux, markdown$" text))
      (should (string-match-p "^#\\+created: [0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}T[0-9:]\\{8\\}[-+][0-9]\\{4\\}$" text))
      (should (string-match-p "^\\* Metadata$" text))
      (should (string-match-p "^\\* Content\n\\*\\* Systemd Timers" text))
      (should-not (string-match-p "^\\* Summary" text))
      ;; The index gained a bullet, after the existing one.
      (let ((index (cmacs-secondbrain-ingest-tests--read
                    (expand-file-name "03_resources/technical/linux/00_index.org" root))))
        (should (string-match-p (format "- \\[\\[id:y\\]\\[Some note\\]\\]\n- \\[\\[id:%s\\]\\[Systemd Timers\\]\\]"
                                        (cmacs-secondbrain-ingest-job-note-id job))
                                index))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-text-creates-directory ()
  "A new category gets an index of its own, linked from the parent index."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((job (cmacs-secondbrain-ingest-tests--run
                 nil :text "* Hello\nSome org text here." :para "areas"
                 :category "personal/newtopic" :title "Custom Title"))
           (file (cmacs-secondbrain-ingest-job-note-file job)))
      (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
      (should (equal (expand-file-name "02_areas/personal/newtopic/custom_title.org" root) file))
      (let ((new-index (expand-file-name "02_areas/personal/newtopic/00_index.org" root))
            (parent-index (expand-file-name "02_areas/personal/00_index.org" root)))
        (should (file-exists-p new-index))
        (should (file-exists-p parent-index))
        (should (cmacs-secondbrain-ingest-file-id new-index))
        (should (string-match-p "Custom Title" (cmacs-secondbrain-ingest-tests--read new-index)))
        (should (string-match-p (format "\\[\\[id:%s\\]\\[Newtopic Index\\]\\]"
                                        (cmacs-secondbrain-ingest-file-id new-index))
                                (cmacs-secondbrain-ingest-tests--read parent-index)))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-collision-modes ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((f (cmacs-secondbrain-ingest-tests--fixture "sample.md")))
      (cmacs-secondbrain-ingest-tests--run f :para "inbox")
      (let ((second (cmacs-secondbrain-ingest-tests--run f :para "inbox")))
        (should (equal (expand-file-name "00_inbox/systemd_timers_2.org" root)
                       (cmacs-secondbrain-ingest-job-note-file second))))
      (let ((third (cmacs-secondbrain-ingest-tests--run f :para "inbox" :append t)))
        (should (equal (expand-file-name "00_inbox/systemd_timers.org" root)
                       (cmacs-secondbrain-ingest-job-note-file third)))
        (should (cmacs-secondbrain-ingest-job-appended third))
        (should (string-match-p "^\\* Ingested "
                                (cmacs-secondbrain-ingest-tests--read
                                 (cmacs-secondbrain-ingest-job-note-file third)))))
      (let ((cmacs-secondbrain-ingest-on-collision 'error))
        (let ((fourth (cmacs-secondbrain-ingest-tests--run f :para "inbox")))
          (should (eq 'failed (cmacs-secondbrain-ingest-job-stage fourth)))
          (should (string-match-p "already exists" (cmacs-secondbrain-ingest-job-error fourth))))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-every-fixture ()
  "Every fixture format becomes a node with a body."
  (cmacs-secondbrain-ingest-tests--with-root root
    (dolist (f '("sample.eml" "sample.csv" "sample.html" "sample.json" "sample.md"))
      (let* ((job (cmacs-secondbrain-ingest-tests--run (cmacs-secondbrain-ingest-tests--fixture f)))
             (text (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-job-note-file job))))
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
        (should (string-match-p "^#\\+title: .+" text))
        (should (string-match-p "^#\\+description: .+" text))
        (should-not (string-match-p "^#\\+description: .*\n.*\n#\\+authors" text))
        (should (string-match-p "^\\* \\(?:Content\\|Message\\|Data\\)$" text))))
    (let ((job (cmacs-secondbrain-ingest-tests--run (cmacs-secondbrain-ingest-tests--fixture "sample.eml"))))
      (should (equal "Quarterly plan – draft" (cmacs-secondbrain-ingest-job-title job)))
      (should (string-match-p "\\`Email from Alice" (cmacs-secondbrain-ingest-job-description job))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-office ()
  (skip-unless (and (fboundp 'cmacs-office-supported-p) (cmacs-office-supported-p)))
  (cmacs-secondbrain-ingest-tests--with-root root
    (dolist (f '("sample.docx" "sample.xlsx" "sample.pptx" "sample.odt"))
      (let* ((job (cmacs-secondbrain-ingest-tests--run
                   (expand-file-name f cmacs-secondbrain-ingest-tests--office-fixtures)))
             (text (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-job-note-file job))))
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
        (should (string-match-p "Extractor :: cmacs-office" text))
        (should (string-match-p "cmacs office fixture\\|widget" text))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-sanitize ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((job (cmacs-secondbrain-ingest-tests--run
                 nil :text "Contact me at someone@example.com or 555-123-4567 tomorrow."
                 :sanitize t :title "Contact"))
           (text (cmacs-secondbrain-ingest-tests--read (cmacs-secondbrain-ingest-job-note-file job))))
      (should-not (string-match-p "someone@example.com" text))
      (should (string-match-p "<redacted:email>" text))
      (should (string-match-p "Redactions :: 2" text)))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-hooks-and-status ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((infos nil) (finished nil))
      (let ((cmacs-secondbrain-ingest-after-note-functions (list (lambda (info) (push info infos))))
            (cmacs-secondbrain-ingest-after-job-functions (list (lambda (job) (push job finished)))))
        (let* ((job (cmacs-secondbrain-ingest-tests--run
                     (cmacs-secondbrain-ingest-tests--fixture "sample.md") :para "inbox"))
               (status (json-parse-string (cmacs-secondbrain-ingest-status-json
                                           (cmacs-secondbrain-ingest-job-id job))
                                          :object-type 'hash-table)))
          (should (= 1 (length infos)))
          (should (equal (cmacs-secondbrain-ingest-job-note-file job) (plist-get (car infos) :file)))
          (should (eq 'markdown (plist-get (car infos) :kind)))
          (should (memq job finished))
          (should (equal "done" (gethash "stage" status)))
          (should (eq t (gethash "done" status)))
          (should (equal (cmacs-secondbrain-ingest-job-note-file job) (gethash "note_file" status)))
          (should (string-match-p "\\`\\[{" (cmacs-secondbrain-ingest-list-json))))))))

(ert-deftest cmacs-secondbrain-ingest-test-pipeline-failure-is-contained ()
  "An unreadable input fails its job and nothing else."
  (cmacs-secondbrain-ingest-tests--with-root root
    (should-error (cmacs-secondbrain-ingest-run "/no/such/file.pdf"))
    (let ((bad (make-temp-file "sbi-bad-" nil ".pdf")))
      (unwind-protect
          (progn
            (with-temp-file bad (insert "not a pdf"))
            (let ((job (cmacs-secondbrain-ingest-tests--run bad :para "inbox")))
              (should (eq 'failed (cmacs-secondbrain-ingest-job-stage job)))
              (should (stringp (cmacs-secondbrain-ingest-job-error job)))))
        (ignore-errors (delete-file bad))))))

(ert-deftest cmacs-secondbrain-ingest-test-cancel ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((job (cmacs-secondbrain-ingest-enqueue (cmacs-secondbrain-ingest-tests--fixture "sample.md") :para "inbox")))
      (should (eq 'queued (cmacs-secondbrain-ingest-job-stage job)))
      (cmacs-secondbrain-ingest-cancel job)
      (should (eq 'cancelled (cmacs-secondbrain-ingest-job-stage job)))
      (should (eq job (cmacs-secondbrain-ingest-job (cmacs-secondbrain-ingest-job-id job))))
      (should-error (cmacs-secondbrain-ingest-cancel "sbi-nope")))))

(ert-deftest cmacs-secondbrain-ingest-test-plan-and-dry-run ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((plan (cmacs-secondbrain-ingest-plan (cmacs-secondbrain-ingest-tests--fixture "sample.md")
                                               '(:para "resources" :category "technical/linux"))))
      (should (equal "markdown" (plist-get plan :kind)))
      (should (string-suffix-p "03_resources/technical/linux/" (plist-get plan :target)))
      (should (plist-get plan :strategies)))
    (should (equal "inbox" (progn (setq cmacs-secondbrain-ingest-placement 'inbox)
                                  (and (string-match-p "00_inbox"
                                                       (plist-get (cmacs-secondbrain-ingest-plan
                                                                   (cmacs-secondbrain-ingest-tests--fixture "sample.md") nil)
                                                                  :target))
                                       "inbox"))))
    (let ((cmacs-secondbrain-ingest-placement 'detect))
      (should (equal "detect" (plist-get (cmacs-secondbrain-ingest-plan
                                          (cmacs-secondbrain-ingest-tests--fixture "sample.md") nil)
                                         :target))))
    (let ((out (json-parse-string
                (cmacs-secondbrain-ingest-from-json
                 (json-serialize (vector (cmacs-secondbrain-ingest-tests--fixture "sample.md")))
                 "{\"dry_run\": true, \"para\": \"inbox\"}")
                :object-type 'hash-table :array-type 'list)))
      (should (= 1 (length out)))
      (should (equal "markdown" (gethash "kind" (car out))))
      ;; A dry run queues nothing.
      (should (null cmacs-secondbrain-ingest--jobs)))))

(ert-deftest cmacs-secondbrain-ingest-test-from-json-runs ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((out (json-parse-string
                 (cmacs-secondbrain-ingest-from-json
                  (json-serialize (vector (cmacs-secondbrain-ingest-tests--fixture "sample.md")))
                  "{\"para\": \"inbox\", \"no_ai\": true}")
                 :object-type 'hash-table :array-type 'list))
           (id (gethash "id" (car out))))
      (should (stringp id))
      (cmacs-secondbrain-ingest-wait id 30)
      (should (equal "done" (gethash "stage" (json-parse-string (cmacs-secondbrain-ingest-status-json id)
                                                                :object-type 'hash-table)))))))

(ert-deftest cmacs-secondbrain-ingest-test-text-guess ()
  (should (eq 'org (cmacs-secondbrain-ingest-guess-text-format "#+title: x\n* h")))
  (should (eq 'markdown (cmacs-secondbrain-ingest-guess-text-format "# Title\n\nsome **bold**")))
  (should (eq 'data (cmacs-secondbrain-ingest-guess-text-format "{\"a\": 1}")))
  (should (eq 'html (cmacs-secondbrain-ingest-guess-text-format "<!DOCTYPE html><html>")))
  (should (eq 'text (cmacs-secondbrain-ingest-guess-text-format "plain words"))))

(ert-deftest cmacs-secondbrain-ingest-test-register-in-index-idempotent ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((dir (expand-file-name "03_resources/technical/linux" root)))
      (cmacs-secondbrain-ingest-register-in-index dir "zzz" "Zed" root)
      (cmacs-secondbrain-ingest-register-in-index dir "zzz" "Zed" root)
      (let ((text (cmacs-secondbrain-ingest-tests--read (expand-file-name "00_index.org" dir))))
        (should (= 1 (cl-count-if (lambda (l) (string-match-p "id:zzz" l)) (split-string text "\n"))))))
    ;; The root index has a Contents heading; the bullet goes under it.
    (cmacs-secondbrain-ingest-register-in-index root "qqq" "Queue [x]" root)
    (let ((text (cmacs-secondbrain-ingest-tests--read (expand-file-name "00_index.org" root))))
      (should (string-match-p "\\* Contents\n- \\[\\[id:x\\]\\[Existing\\]\\]\n- \\[\\[id:qqq\\]\\[Queue x\\]\\]" text)))))

(ert-deftest cmacs-secondbrain-ingest-test-doctor-shape ()
  (let ((d (cmacs-secondbrain-ingest-doctor)))
    (should (assq 'pandoc d))
    (should (assq 'cmacs-ai d))
    (should (cl-every (lambda (e) (and (symbolp (car e)) (stringp (nth 2 e)))) d))))

(ert-deftest cmacs-secondbrain-ingest-test-queue-buffer-renders ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--run (cmacs-secondbrain-ingest-tests--fixture "sample.md") :para "inbox")
    (save-window-excursion
      (cmacs-secondbrain-ingest-queue)
      (with-current-buffer cmacs-secondbrain-ingest-buffer-name
        (should (derived-mode-p 'cmacs-secondbrain-ingest-mode))
        (should (string-match-p "sbi-[0-9]+ +done" (buffer-string)))
        (should (string-match-p "Systemd Timers" (buffer-string)))))
    (kill-buffer cmacs-secondbrain-ingest-buffer-name)))

;;;; Surfaces -----------------------------------------------------------------------

(defun cmacs-secondbrain-ingest-tests--pid-name ()
  (format "org.cmacs.Editor.Pid%d" (emacs-pid)))

(defun cmacs-secondbrain-ingest-tests--wait-for-name ()
  "Pump the loop until this instance owns its per-PID bus name.
`cmacs-dbus-start' returns before `g_bus_own_name_on_connection' has
acquired the name; the first call after it raced that and got
ServiceUnknown."
  (let ((deadline (time-add (current-time) 5)))
    (while (and (not (ignore-errors (dbus-ping :session (cmacs-secondbrain-ingest-tests--pid-name) 200)))
                (time-less-p (current-time) deadline))
      (accept-process-output nil 0.05)
      (sit-for 0.02))))

(defmacro cmacs-secondbrain-ingest-tests--with-service (&rest body)
  (declare (indent 0))
  `(unwind-protect (progn (cmacs-dbus-start)
                          (cmacs-secondbrain-ingest-tests--wait-for-name)
                          ,@body)
     (cmacs-dbus-stop)))

(defun cmacs-secondbrain-ingest-tests--dbus-p ()
  (and (fboundp 'cmacs-dbus-start) (fboundp 'cmacs-feature-p)
       (cmacs-feature-p 'glib) (cmacs-feature-p 'secondbrain)
       (require 'dbus nil t)))

(defun cmacs-secondbrain-ingest-tests--call (method &rest args)
  "Call METHOD on THIS instance's SecondBrain interface over the session bus.
Addressed by the per-PID name: the well-known `org.cmacs.Editor' may be
owned by the user's live session, whose build could predate this
interface -- and a test must never drive that session anyway."
  (let ((name (cmacs-secondbrain-ingest-tests--pid-name)))
    (apply #'dbus-call-method :session name "/org/cmacs/Editor"
           "org.cmacs.Editor1.SecondBrain" method :timeout 20000 args)))

(ert-deftest cmacs-secondbrain-ingest-test-dbus-tree-and-doctor ()
  (skip-unless (cmacs-secondbrain-ingest-tests--dbus-p))
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--with-service
      (let ((tree (json-parse-string (cmacs-secondbrain-ingest-tests--call "Tree" "resources" "" nil)
                                     :array-type 'list)))
        (should (member "03_resources/technical/linux/" tree)))
      (let ((doc (json-parse-string (cmacs-secondbrain-ingest-tests--call "Doctor")
                                    :object-type 'hash-table :array-type 'list)))
        (should (cl-some (lambda (e) (equal "pandoc" (gethash "name" e))) doc))))))

(ert-deftest cmacs-secondbrain-ingest-test-dbus-ingest-roundtrip ()
  (skip-unless (cmacs-secondbrain-ingest-tests--dbus-p))
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--with-service
      (let* ((jobs (json-parse-string
                    (cmacs-secondbrain-ingest-tests--call
                     "Ingest" (json-serialize (vector (cmacs-secondbrain-ingest-tests--fixture "sample.md")))
                     "{\"para\":\"inbox\",\"no_ai\":true}")
                    :object-type 'hash-table :array-type 'list))
             (id (gethash "id" (car jobs))))
        (should (stringp id))
        (cmacs-secondbrain-ingest-wait id 30)
        (let ((status (json-parse-string (cmacs-secondbrain-ingest-tests--call "IngestStatus" id)
                                         :object-type 'hash-table)))
          (should (equal "done" (gethash "stage" status)))
          (should (file-exists-p (gethash "note_file" status))))
        (should (string-match-p "\\`\\[" (cmacs-secondbrain-ingest-tests--call "IngestList")))
        (should-error (cmacs-secondbrain-ingest-tests--call "IngestStatus" "sbi-nope"))))))

(defvar cmacs-secondbrain-ingest-tests--emacsctl
  (expand-file-name "../../src/emacsctl"
                    (file-name-directory (or load-file-name buffer-file-name default-directory))))

(defun cmacs-secondbrain-ingest-tests--emacsctl (&rest args)
  "Run emacsctl against this instance; return (EXIT . OUTPUT)."
  (let* ((buf (generate-new-buffer " *emacsctl-sb-test*"))
         (proc (make-process :name "emacsctl-sb" :buffer buf :noquery t :sentinel #'ignore
                             :command (append (list cmacs-secondbrain-ingest-tests--emacsctl
                                                    "--instance" (number-to-string (emacs-pid)))
                                              args))))
    (unwind-protect
        (progn
          (while (process-live-p proc)
            (accept-process-output proc 0.1)
            (sit-for 0.05))
          (cons (process-exit-status proc)
                (with-current-buffer buf (buffer-string))))
      (kill-buffer buf))))

(ert-deftest cmacs-secondbrain-ingest-test-emacsctl-help-and-aliases ()
  (skip-unless (and (file-executable-p cmacs-secondbrain-ingest-tests--emacsctl)
                    (fboundp 'cmacs-dbus-start)))
  (let ((help (cmacs-secondbrain-ingest-tests--emacsctl "sb" "--help")))
    (should (= 0 (car help)))
    (should (string-match-p "ingest" (cdr help)))
    (should (string-match-p "tree" (cdr help))))
  (let ((alias (cmacs-secondbrain-ingest-tests--emacsctl "second-brain" "--help")))
    (should (= 0 (car alias)))
    (should (string-match-p "ingest" (cdr alias))))
  (let ((verb (cmacs-secondbrain-ingest-tests--emacsctl "secondbrain" "ingest" "--help")))
    (should (= 0 (car verb)))
    (should (string-match-p "--para" (cdr verb)))
    (should (string-match-p "--wait" (cdr verb)))))

(ert-deftest cmacs-secondbrain-ingest-test-emacsctl-tree-and-ingest ()
  (skip-unless (cmacs-secondbrain-ingest-tests--dbus-p))
  (skip-unless (file-executable-p cmacs-secondbrain-ingest-tests--emacsctl))
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--with-service
      (let ((tree (cmacs-secondbrain-ingest-tests--emacsctl "sb" "tree" "-p" "resources" "-o" "raw")))
        (should (= 0 (car tree)))
        (should (string-match-p "03_resources/technical/linux/" (cdr tree))))
      (let ((dry (cmacs-secondbrain-ingest-tests--emacsctl
                  "sb" "ingest" "--dry-run" "-p" "inbox" "-o" "json"
                  (cmacs-secondbrain-ingest-tests--fixture "sample.md"))))
        (should (= 0 (car dry)))
        (should (string-match-p "\"kind\" *: *\"markdown\"" (cdr dry))))
      (let ((run (cmacs-secondbrain-ingest-tests--emacsctl
                  "sb" "ingest" "-N" "-p" "inbox" "-w" "-o" "json"
                  (cmacs-secondbrain-ingest-tests--fixture "sample.md"))))
        (should (= 0 (car run)))
        (should (string-match-p "\"stage\" *: *\"done\"" (cdr run)))
        (should (string-match-p "systemd_timers.org" (cdr run))))
      (let ((jobs (cmacs-secondbrain-ingest-tests--emacsctl "sb" "jobs" "-o" "json")))
        (should (= 0 (car jobs)))
        (should (string-match-p "sbi-" (cdr jobs)))))))

;;;; The drop folder -------------------------------------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-drop-ignores-junk ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((cmacs-secondbrain-ingest-drop-directory (expand-file-name "drop" root)))
      (make-directory (cmacs-secondbrain-ingest--drop-dir) t)
      (dolist (n '(".hidden.md" "x.md~" "dl.pdf.part" "dl.crdownload"))
        (with-temp-file (expand-file-name n (cmacs-secondbrain-ingest--drop-dir)) (insert "x"))
        (should-not (cmacs-secondbrain-ingest-drop (expand-file-name n (cmacs-secondbrain-ingest--drop-dir)))))
      (should-not (cmacs-secondbrain-ingest-drop (expand-file-name "missing.md" (cmacs-secondbrain-ingest--drop-dir)))))))

(ert-deftest cmacs-secondbrain-ingest-test-drop-settles-then-ingests-and-moves ()
  "A dropped file is ingested once its size holds, then moved to .ingested/."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((cmacs-secondbrain-ingest-drop-directory (expand-file-name "drop" root))
           (cmacs-secondbrain-ingest-drop-settle 0.2)
           (cmacs-secondbrain-ingest-drop-options '(:para inbox :no-ai t))
           (cmacs-secondbrain-ingest-drop-after 'move)
           (dir (cmacs-secondbrain-ingest--drop-dir))
           (file (expand-file-name "note.md" dir)))
      (make-directory dir t)
      (copy-file (cmacs-secondbrain-ingest-tests--fixture "sample.md") file)
      (should (cmacs-secondbrain-ingest-drop file))
      ;; A second event for the same file is a no-op while it is pending.
      (should (cmacs-secondbrain-ingest-drop file))
      (let ((deadline (time-add (current-time) 20)))
        (while (and (time-less-p (current-time) deadline)
                    (or (gethash file cmacs-secondbrain-ingest--drop-pending)
                        (null cmacs-secondbrain-ingest--jobs)
                        (not (cmacs-secondbrain-ingest--finished-p (car cmacs-secondbrain-ingest--jobs)))))
          (accept-process-output nil 0.1) (sit-for 0.05)))
      (let ((job (car cmacs-secondbrain-ingest--jobs)))
        (should job)
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
        (should (file-exists-p (expand-file-name "00_inbox/systemd_timers.org" root))))
      (should-not (file-exists-p file))
      (should (file-exists-p (expand-file-name ".ingested/note.md" dir))))))

(ert-deftest cmacs-secondbrain-ingest-test-drop-url-file ()
  (let ((f (make-temp-file "sbi-url-" nil ".url")))
    (unwind-protect
        (progn
          (with-temp-file f (insert "[InternetShortcut]\nURL=https://example.com/a\n"))
          (should (equal "https://example.com/a" (cmacs-secondbrain-ingest--drop-url-file f)))
          (with-temp-file f (insert "  https://example.com/b \n"))
          (should (equal "https://example.com/b" (cmacs-secondbrain-ingest--drop-url-file f)))
          (with-temp-file f (insert "not a url\nmore\n"))
          (should-not (cmacs-secondbrain-ingest--drop-url-file f)))
      (delete-file f))))

(ert-deftest cmacs-secondbrain-ingest-test-podomation-rule ()
  (let ((dsl (cmacs-secondbrain-ingest-podomation-rule "/tmp/drop\"quoted" "org.cmacs.Editor")))
    (should (string-match-p "= inotify->new(\"/tmp/drop\\\\\"quoted\")" dsl))
    (should (string-match-p "cmacs->new(\"org.cmacs.Editor\")" dsl))
    (should (string-match-p "on_create => sb_editor->eval(\"(cmacs-secondbrain-ingest-drop" dsl))
    (should (string-match-p "on_move => sb_editor->eval(\"(cmacs-secondbrain-ingest-drop" dsl))
    ;; Nothing about the file goes into the form: its name is anybody's.
    (should-not (string-search "event->" dsl))
    (should-not (string-search "{" dsl)))
  (should-error (cmacs-secondbrain-ingest-podomation-rule "/tmp/a{event->path}"))
  (should-error (cmacs-secondbrain-ingest-podomation-rule "/tmp/a" "x\"); evil"))
  (let ((cmacs-secondbrain-ingest-podomation-instance nil))
    (should (string-match-p (format "Pid%d" (emacs-pid))
                            (cmacs-secondbrain-ingest-podomation-rule "/tmp/x")))))

(defun cmacs-secondbrain-ingest-tests--until (predicate &optional seconds)
  "Wait until PREDICATE holds, at most SECONDS (15); return what it did."
  (let ((deadline (+ (float-time) (or seconds 15))) value)
    (while (and (not (setq value (funcall predicate)))
                (< (float-time) deadline))
      (accept-process-output nil 0.05))
    value))

(defvar cmacs-secondbrain-ingest-tests--pwned nil)

(ert-deftest cmacs-secondbrain-ingest-test-podomation-rule-loads-and-is-safe ()
  "The engine takes the rule, and a file name is never read as Lisp."
  (skip-unless (fboundp 'cmacs-podomation-eval-dsl))
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((dir (expand-file-name "drop é" root)) (dropped nil)
           (cmacs-secondbrain-ingest-tests--pwned nil)
           (bad "a\" (setq cmacs-secondbrain-ingest-tests--pwned t) \"b.txt")
           (was (cmacs-podomation-running-p)))
      (cl-letf (((symbol-function 'cmacs-secondbrain-ingest-drop)
                 (lambda (path) (cl-pushnew path dropped :test #'equal) t)))
        (unwind-protect
            (progn
              (cmacs-secondbrain-ingest-podomation-install dir)
              (cmacs-secondbrain-ingest-tests--until #'ignore 0.3)
              (with-temp-file (expand-file-name bad dir) (insert "x"))
              (should (cmacs-secondbrain-ingest-tests--until (lambda () dropped)))
              (should (equal (list (expand-file-name bad dir)) dropped))
              (should-not cmacs-secondbrain-ingest-tests--pwned))
          (unless was (ignore-errors (cmacs-podomation-stop))))))))

(defmacro cmacs-secondbrain-ingest-tests--with-drop (spec &rest body)
  "Run BODY with a drop folder of its own.
SPEC is (ROOT DIR AFTER): the notes, the folder, and what is done with a
file once it is read."
  (declare (indent 1))
  (pcase-let ((`(,root ,dir ,after) spec))
    `(cmacs-secondbrain-ingest-tests--with-root ,root
       (let* ((cmacs-secondbrain-ingest-drop-directory (expand-file-name "drop" ,root))
              (process-environment
               (cons (concat "XDG_STATE_HOME=" (expand-file-name "state" ,root))
                     process-environment))
              (cmacs-secondbrain-ingest-drop-settle 0.05)
              (cmacs-secondbrain-ingest-drop-options '(:para inbox :no-ai t))
              (cmacs-secondbrain-ingest-drop-after ,after)
              (cmacs-secondbrain-ingest--drop-pending (make-hash-table :test 'equal))
              (cmacs-secondbrain-ingest--drop-running (make-hash-table :test 'equal))
              (cmacs-secondbrain-ingest--drop-seen 'unread)
              (,dir (cmacs-secondbrain-ingest--drop-dir)))
         (make-directory ,dir t)
         ,@body))))

(defun cmacs-secondbrain-ingest-tests--sweep ()
  "Sweep the drop folder, wait for what it starts, return how many it took."
  (prog1 (cmacs-secondbrain-ingest-drop-sweep)
    (should (cmacs-secondbrain-ingest-tests--until
             (lambda ()
               (and (zerop (hash-table-count cmacs-secondbrain-ingest--drop-pending))
                    (zerop (hash-table-count cmacs-secondbrain-ingest--drop-running))))))))

(ert-deftest cmacs-secondbrain-ingest-test-drop-keep-reads-a-file-once ()
  "A file that stays is read again only when it changes, in a new session too."
  (cmacs-secondbrain-ingest-tests--with-drop (root dir 'keep)
    (let ((file (expand-file-name "keepme.md" dir)))
      (with-temp-file file (insert "# Keep Me\n\nBody.\n"))
      (should (= 1 (cmacs-secondbrain-ingest-tests--sweep)))
      (should (= 0 (cmacs-secondbrain-ingest-tests--sweep)))
      ;; Another session knows it from the disk.
      (setq cmacs-secondbrain-ingest--drop-seen 'unread)
      (should (= 0 (cmacs-secondbrain-ingest-tests--sweep)))
      (should (= 1 (length (directory-files (expand-file-name "00_inbox" root)
                                            nil "\\`keep_me"))))
      (with-temp-file file (insert "# Keep Me\n\nBody, and more of it.\n"))
      (should (= 1 (cmacs-secondbrain-ingest-tests--sweep))))))

(ert-deftest cmacs-secondbrain-ingest-test-drop-in-flight-is-not-taken-twice ()
  (cmacs-secondbrain-ingest-tests--with-drop (_root dir 'keep)
    (let ((file (expand-file-name "one.md" dir)) (callback nil) (runs 0))
      (with-temp-file file (insert "# One\n"))
      (cl-letf (((symbol-function 'cmacs-secondbrain-ingest-run)
                 (lambda (_in &rest opts)
                   (cl-incf runs)
                   (setq callback (plist-get opts :callback)))))
        (should (= 1 (cmacs-secondbrain-ingest-drop-sweep)))
        (should (cmacs-secondbrain-ingest-tests--until (lambda () callback)))
        (should (= 0 (cmacs-secondbrain-ingest-drop-sweep)))
        (should-not (cmacs-secondbrain-ingest-drop file))
        ;; It failed: not again until it changes, or the next session.
        (funcall callback (cmacs-secondbrain-ingest-job--create :stage 'failed))
        (should (= 0 (cmacs-secondbrain-ingest-drop-sweep)))
        (setq cmacs-secondbrain-ingest--drop-seen 'unread)
        (should (= 1 (cmacs-secondbrain-ingest-drop-sweep)))
        (should (= 1 runs))))))

;;;; What a program, a mail or a page may do to a note ----------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-program-output-is-its-stdout ()
  "What a program says on stderr, or Emacs about its pipe, is no answer."
  (cmacs-secondbrain-ingest-tests--with-root _root
    (let ((job (cmacs-secondbrain-ingest-job--create :id "t" :stage 'acquiring)))
      (dotimes (_ 12)
        (let ((got nil))
          (cmacs-secondbrain-ingest--run-process
           job "p" '("sh" "-c" "echo warned >&2; echo '{\"a\": 1}'")
           (lambda (code out) (setq got (list code out))))
          (should (cmacs-secondbrain-ingest-tests--until (lambda () got)))
          (should (equal '(0 "{\"a\": 1}\n") got))))
      ;; A failure says why.
      (let ((got nil))
        (cmacs-secondbrain-ingest--run-process
         job "p" '("sh" "-c" "echo broken >&2; exit 3")
         (lambda (code out) (setq got (list code out))))
        (should (cmacs-secondbrain-ingest-tests--until (lambda () got)))
        (should (= 3 (car got)))
        (should (string-search "broken" (cadr got)))))))

(ert-deftest cmacs-secondbrain-ingest-test-mail-in-any-charset ()
  "Mail that is not ASCII becomes a note, with nothing asked."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((n 0))
      (pcase-dolist
          (`(,type ,cte ,bytes)
           '(("text/plain; charset=utf-8" "quoted-printable" "Gr=C3=BC=C3=9Fe")
             ("text/plain; charset=iso-8859-1" "quoted-printable" "Gr=FC=DFe")
             ("text/plain; charset=\"ISO-8859-1\"" "8bit" "Gr\374\337e")
             ("text/plain; charset=utf-8" "base64" "R3LDvMOfZQ==")
             ("text/plain" "8bit" "Gr\303\274\303\237e")
             ("text/html; charset=utf-8" "quoted-printable"
              "<html><body><p>Gr=C3=BC=C3=9Fe</p></body></html>")))
        (let ((file (expand-file-name (format "m%d.eml" (cl-incf n)) root))
              (coding-system-for-write 'no-conversion))
          (with-temp-file file
            (set-buffer-multibyte nil)
            (insert (format "From: =?utf-8?Q?J=C3=B6rg?= <j@example.org>\nSubject: M%d\nMIME-Version: 1.0\nContent-Type: %s\nContent-Transfer-Encoding: %s\n\n%s\n"
                            n type cte (string-to-unibyte bytes))))
          (let* ((inhibit-interaction t)
                 (coding-system-for-write nil)
                 (job (cmacs-secondbrain-ingest-tests--run file :para 'inbox)))
            (should (equal '(done nil)
                           (list (cmacs-secondbrain-ingest-job-stage job)
                                 (cmacs-secondbrain-ingest-job-error job))))
            (let ((text (cmacs-secondbrain-ingest-tests--read
                         (cmacs-secondbrain-ingest-job-note-file job))))
              (should (string-search "Grüße" text))
              (should (string-search "Jörg" text)))))))))

(ert-deftest cmacs-secondbrain-ingest-test-page-text-stays-in-its-line ()
  "A page's title and description cannot add lines to a note or an index."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((job (cmacs-secondbrain-ingest-enqueue
                nil :text "Body text." :format 'text :no-ai t
                :para 'inbox :title "Bad [title]\n* not a heading"
                :description "one\n* line two\n#+title: other")))
      (cmacs-secondbrain-ingest-start (list job))
      (should (cmacs-secondbrain-ingest-wait job 20))
      (let ((text (cmacs-secondbrain-ingest-tests--read
                   (cmacs-secondbrain-ingest-job-note-file job)))
            (index (cmacs-secondbrain-ingest-tests--read
                    (expand-file-name "00_inbox/00_index.org" root))))
        (should (string-match-p "^#\\+title: Bad \\[title\\] \\* not a heading$" text))
        (should (string-match-p "^#\\+description: one \\* line two #\\+title: other$" text))
        (should-not (string-match-p "^\\* \\(not\\|line\\)" text))
        (should (string-match-p "\\]\\[Bad title \\* not a heading\\]\\]$" index))
        (should-not (string-match-p "^\\* not" index))))
    (let ((link (cmacs-secondbrain-ingest--org-link "/a/b[1].pdf" "x\n[y]")))
      (should (string-suffix-p "][x y]]" link))
      (should (equal "file:/a/b[1].pdf"
                     (with-temp-buffer
                       (org-mode)
                       (insert link)
                       (goto-char 3)
                       (org-element-property :raw-link (org-element-context))))))))

(ert-deftest cmacs-secondbrain-ingest-test-site-page-metadata-is-one-line ()
  (cmacs-secondbrain-ingest-tests--with-root _root
    (let ((job (cmacs-secondbrain-ingest-enqueue
                nil :text "x" :format 'text :no-ai t :para 'inbox :title "Site")))
      (setf (cmacs-secondbrain-ingest-job-doc job)
            (list :kind 'crawl :source "https://example.org" :body "" :text "")
            (cmacs-secondbrain-ingest-job-pages job)
            (list (list :title "Page [1]\nmore" :body "Hello."
                        :meta '(("Description" . "a\n* line two")))))
      (cmacs-secondbrain-ingest--stage-link job)
      (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
      (let* ((index (cmacs-secondbrain-ingest-job-note-file job))
             (page (car (directory-files (file-name-directory index) t "\\`page"))))
        (should-not (string-match-p "^\\* line two"
                                    (cmacs-secondbrain-ingest-tests--read page)))
        (should (string-match-p "\\]\\[Page 1 more\\]\\]$"
                                (cmacs-secondbrain-ingest-tests--read index)))))))

(ert-deftest cmacs-secondbrain-ingest-test-pandoc-output-is-tidied ()
  (should (equal "Para one.\n\nPara two.\n"
                 (cmacs-secondbrain-ingest--tidy-org
                  "<<anchor-1>>\n\nPara one.\n\n\n\n<<x>>\nPara two.\n")))
  ;; Code keeps its blank lines.
  (let ((code "#+begin_src python\na\n\n\n\nb\n<<ref>>\n#+end_src"))
    (should (equal (concat "x\n\n" code "\n\ny")
                   (cmacs-secondbrain-ingest--tidy-org
                    (concat "x\n\n\n\n" code "\n\n\n\ny"))))))

;;;; Review -----------------------------------------------------------------------------

(defun cmacs-secondbrain-ingest-tests--draft (&rest opts)
  "Queue some text for review with OPTS; return (JOB . DRAFT-BUFFER)."
  (let ((job (apply #'cmacs-secondbrain-ingest-enqueue nil :format 'text
                    :no-ai t :para 'inbox :review t :start t opts)))
    (should (cmacs-secondbrain-ingest-tests--until
             (lambda () (memq (cmacs-secondbrain-ingest-job-stage job)
                              '(reviewing queued failed)))))
    (cons job
          (cl-find-if (lambda (b)
                        (eq job (buffer-local-value
                                 'cmacs-secondbrain-ingest--review-job b)))
                      (buffer-list)))))

(ert-deftest cmacs-secondbrain-ingest-test-killed-draft-frees-the-queue ()
  (cmacs-secondbrain-ingest-tests--with-root _root
    (let ((cmacs-secondbrain-ingest-parallel-jobs 1))
      (let ((one (cmacs-secondbrain-ingest-tests--draft :text "one" :title "One")))
        (should (eq 'reviewing (cmacs-secondbrain-ingest-job-stage (car one))))
        (kill-buffer (cdr one))
        (should (eq 'cancelled (cmacs-secondbrain-ingest-job-stage (car one)))))
      (let ((two (cmacs-secondbrain-ingest-tests--draft :text "two" :title "Two")))
        (should (eq 'reviewing (cmacs-secondbrain-ingest-job-stage (car two))))
        (with-current-buffer (cdr two)
          (goto-char (point-max)) (insert "\nMine.\n")
          (cmacs-secondbrain-ingest-review-accept))
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage (car two))))
        (should (string-search "Mine." (cmacs-secondbrain-ingest-tests--read
                                        (cmacs-secondbrain-ingest-job-note-file
                                         (car two)))))))))

(ert-deftest cmacs-secondbrain-ingest-test-reviewed-append-is-what-is-added ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((file (expand-file-name "00_inbox/log.org" root)))
      (with-temp-file file (insert "#+title: Log\n\nOld text.\n"))
      (let ((draft (cmacs-secondbrain-ingest-tests--draft
                    :text "New text." :title "Log" :append t)))
        (with-current-buffer (cdr draft)
          ;; It shows what is added, not a note that is not written.
          (should-not (string-search "#+title:" (buffer-string)))
          (goto-char (point-max)) (insert "\nMy remark.\n")
          (cmacs-secondbrain-ingest-review-accept))
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage (car draft)))))
      (let ((text (cmacs-secondbrain-ingest-tests--read file)))
        (should (string-search "Old text." text))
        (should (string-search "New text." text))
        (should (string-search "My remark." text))))))

(ert-deftest cmacs-secondbrain-ingest-test-reviewed-site-keeps-the-edits ()
  (cmacs-secondbrain-ingest-tests--with-root _root
    (let ((job (cmacs-secondbrain-ingest-enqueue
                nil :text "x" :format 'text :no-ai t :para 'inbox :title "Site"
                :review t))
          draft)
      (setf (cmacs-secondbrain-ingest-job-doc job)
            (list :kind 'crawl :source "https://example.org" :body "" :text "")
            (cmacs-secondbrain-ingest-job-pages job)
            (list (list :title "Page A" :body "Hello." :meta nil)))
      (cmacs-secondbrain-ingest--stage-link job)
      (setq draft (cl-find-if (lambda (b)
                                (eq job (buffer-local-value
                                         'cmacs-secondbrain-ingest--review-job b)))
                              (buffer-list)))
      (with-current-buffer draft
        (goto-char (point-max)) (insert "\nMy remark.\n")
        (cmacs-secondbrain-ingest-review-accept))
      (let ((text (cmacs-secondbrain-ingest-tests--read
                   (cmacs-secondbrain-ingest-job-note-file job))))
        (should (string-search "My remark." text))
        (should (string-match-p "^\\* Contents\n- \\[\\[id:[^]]+\\]\\[Page A\\]\\]$" text))
        (should-not (string-search "The pages are listed here" text))))))

;;;; Migration -------------------------------------------------------------------------

(require 'cmacs-secondbrain-ingest-migrate)

(ert-deftest cmacs-secondbrain-ingest-test-migrate-front-matter ()
  (let ((r (cmacs-secondbrain-ingest-migrate-split-front-matter
            "---\ntitle: A Title\ntags:\n- one\n- two\nstatus: done\nrelates_to: []\ncreated: '2026-02-18T21:13:49'\n---\n\n# A Title\n\nbody\n")))
    (should (equal "A Title" (cdr (assoc "title" (car r)))))
    (should (equal '("one" "two") (cdr (assoc "tags" (car r)))))
    (should (equal "done" (cdr (assoc "status" (car r)))))
    (should (null (cdr (assoc "relates_to" (car r)))))
    (should (equal "2026-02-18T21:13:49" (cdr (assoc "created" (car r)))))
    (should (string-prefix-p "\n# A Title" (cdr r))))
  (should (null (car (cmacs-secondbrain-ingest-migrate-split-front-matter "# no front matter\n"))))
  (should (string-match-p "\\`2026-02-18T21:13:49[-+][0-9]\\{4\\}\\'"
                          (cmacs-secondbrain-ingest-migrate--iso "2026-02-18T21:13:49"))))

(defun cmacs-secondbrain-ingest-tests--md-tree (root)
  "Populate ROOT with a small Markdown tree; return the people dir."
  (let ((people (expand-file-name "02_areas/work/people/" root)))
    (make-directory people t)
    (with-temp-file (expand-file-name "alice.md" people)
      (insert "---\ntitle: Alice Example\ntags: [people, work]\nmanager: '![[02_areas/work/people/bob.md]]'\ncreated: '2025-12-22T21:23:43'\n---\n\n# Alice Example\n\nReports to [[02_areas/work/people/bob.md]]. See [notes](../../../01_projects/work/plan.md) and [[nowhere.md]].\n"))
    (with-temp-file (expand-file-name "bob.md" people)
      (insert "# Bob\n\nManages [[02_areas/work/people/alice.md|Alice]].\n"))
    ;; An org note that already exists, with an id, to link to.
    (make-directory (expand-file-name "01_projects/work" root) t)
    (with-temp-file (expand-file-name "01_projects/work/plan.org" root)
      (insert ":PROPERTIES:\n:ID:       plan-id\n:END:\n#+title: The Plan\n"))
    ;; Things that must be left alone.
    (make-directory (expand-file-name ".claude/commands" root) t)
    (with-temp-file (expand-file-name ".claude/commands/x.md" root) (insert "# x"))
    (make-directory (expand-file-name "04_archives/01_projects/personal/done" root) t)
    (with-temp-file (expand-file-name "04_archives/01_projects/personal/done/old.md" root) (insert "# old"))
    people))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-plan ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--md-tree root)
    (let* ((plan (cmacs-secondbrain-ingest-migrate-plan nil root))
           (entries (plist-get plan :entries))
           (alice (cl-find-if (lambda (e) (string-suffix-p "alice.md" (plist-get e :source))) entries))
           (bob (cl-find-if (lambda (e) (string-suffix-p "bob.md" (plist-get e :source))) entries)))
      (should (= 2 (plist-get plan :count)))
      (should alice) (should bob)
      (should (equal "Alice Example" (plist-get alice :title)))
      (should (equal '("people" "work") (plist-get alice :tags)))
      (should (string-prefix-p "2025-12-22T21:23:43" (plist-get alice :created)))
      (should (equal (expand-file-name "02_areas/work/people/alice.org" root) (plist-get alice :target)))
      ;; Cross-links inside the batch resolve to the pre-minted ids...
      (should (string-match-p (format "\\[\\[id:%s\\]\\[Bob\\]\\]" (plist-get bob :id)) (plist-get alice :body)))
      (should (string-match-p (format "\\[\\[id:%s\\]\\[Alice\\]\\]" (plist-get alice :id)) (plist-get bob :body)))
      ;; ...the transclusion (in the front matter, kept as a section)
      ;; keeps its form with .org...
      (should (string-match-p "!\\[\\[02_areas/work/people/bob.org\\]\\]" (plist-get alice :body)))
      (should (string-match-p "^## Front matter" (plist-get alice :body)))
      ;; ...an existing org note resolves through its :ID:...
      (should (string-match-p "\\[\\[id:plan-id\\]\\[notes\\]\\]" (plist-get alice :body)))
      ;; ...and a dangling link is left alone and reported.
      (should (string-match-p "\\[\\[nowhere.md\\]\\]" (plist-get alice :body)))
      (should (member "nowhere.md" (plist-get plan :unresolved)))
      (should-not (cl-some (lambda (e) (string-match-p "\\.claude\\|04_archives" (plist-get e :source))) entries))
      ;; Nothing was written.
      (should-not (file-exists-p (plist-get alice :target))))
    (should (= 3 (plist-get (cmacs-secondbrain-ingest-migrate-plan nil root t) :count)))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-apply ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--md-tree root)
    (let* ((done nil)
           (plan (cmacs-secondbrain-ingest-migrate nil :apply t :root root
                                                   :callback (lambda (_jobs) (setq done t))))
           (jobs (plist-get plan :jobs)))
      (should (= 2 (length jobs)))
      (cmacs-secondbrain-ingest-wait jobs 30)
      (let ((deadline (time-add (current-time) 5)))
        (while (and (not done) (time-less-p (current-time) deadline))
          (accept-process-output nil 0.1) (sit-for 0.05)))
      (should done)
      (let* ((alice (cl-find-if (lambda (e) (string-suffix-p "alice.md" (plist-get e :source))) (plist-get plan :entries)))
             (target (plist-get alice :target))
             (text (cmacs-secondbrain-ingest-tests--read target)))
        (should (file-exists-p target))
        (should (string-match-p (format "\\`:PROPERTIES:\n:ID:       %s\n" (plist-get alice :id)) text))
        (should (string-match-p "^#\\+title: Alice Example$" text))
        (should (string-match-p "^#\\+filetags: :people:work:migrated:$" text))
        (should (string-match-p "^#\\+created: 2025-12-22T21:23:43" text))
        (should (string-match-p "\\*+ Front matter\n+- manager: !\\[\\[02_areas/work/people/bob.org\\]\\]" text))
        (should-not (string-match-p "^#\\+description: #" text))
        (should (string-match-p "id:plan-id" text))
        ;; The original is kept without :remove, and the index knows the note.
        (should (file-exists-p (plist-get alice :source)))
        (should (string-match-p (plist-get alice :id)
                                (cmacs-secondbrain-ingest-tests--read
                                 (expand-file-name "02_areas/work/people/00_index.org" root)))))
      ;; Running the plan again skips what now exists.
      (should (cl-every (lambda (e) (plist-get e :exists))
                        (plist-get (cmacs-secondbrain-ingest-migrate-plan nil root) :entries))))))

(defun cmacs-secondbrain-ingest-tests--write (root file text)
  "Write TEXT to FILE under ROOT; return its absolute name."
  (let ((path (expand-file-name file root)))
    (make-directory (file-name-directory path) t)
    (with-temp-file path (insert text))
    path))

(defun cmacs-secondbrain-ingest-tests--migrate (root &rest opts)
  "Migrate the Markdown under ROOT with OPTS, wait, and return the plan."
  (let* ((done nil)
         (plan (apply #'cmacs-secondbrain-ingest-migrate nil :apply t :root root
                      :callback (lambda (_) (setq done t)) opts))
         (deadline (time-add nil 30)))
    (while (and (not done) (time-less-p nil deadline))
      (accept-process-output nil 0.05))
    (should done)
    plan))

(defun cmacs-secondbrain-ingest-tests--entry (plan name)
  "The entry of PLAN whose source file is called NAME."
  (cl-find name (plist-get plan :entries) :test #'equal
           :key (lambda (e) (file-name-nondirectory (plist-get e :source)))))

(defconst cmacs-secondbrain-ingest-tests--rich-yaml
  "title: Rich Note
description: What it is about
summary: A second description
aliases: [Richie, \"Rich, the note\"]
created: 2025-01-02T03:04:05
date: 2024-12-31
status: open
# a comment somebody wrote
owner:
  name: Carol
  mail: carol@example.org
steps:
  - do: one
    by: Dan
  - do: two
notes: |
  first line
  second *line*
anchor: &here value
"
  "Front matter with every shape the migration used to drop.")

(ert-deftest cmacs-secondbrain-ingest-test-migrate-keeps-all-front-matter ()
  "Nothing of the front matter is lost, whatever shape it has."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--write
     root "03_resources/rich.md"
     (concat "---\n" cmacs-secondbrain-ingest-tests--rich-yaml "---\n\n# Rich Note\n\nBody text.\n"))
    (let* ((plan (cmacs-secondbrain-ingest-tests--migrate root))
           (text (cmacs-secondbrain-ingest-tests--read
                  (plist-get (cmacs-secondbrain-ingest-tests--entry plan "rich.md") :target))))
      (should (string-match-p "^#\\+title: Rich Note$" text))
      (should (string-match-p "^#\\+description: What it is about$" text))
      (should (string-match-p "^#\\+created: 2025-01-02T03:04:05" text))
      (should (string-match-p "^:ROAM_ALIASES: \"Richie\" \"Rich, the note\"$" text))
      ;; The key that lost to another one for its place in the header.
      (should (string-match-p "summary: A second description" text))
      (should (string-match-p "date: 2024-12-31" text))
      (should (string-match-p "status: open" text))
      ;; What has a structure is kept as it was written.
      (dolist (raw '("# a comment somebody wrote"
                     "owner:\n  name: Carol\n  mail: carol@example.org"
                     "steps:\n  - do: one\n    by: Dan\n  - do: two"
                     "notes: |\n  first line\n  second *line*"
                     "anchor: &here value"))
        ;; Org may indent or comma-escape the lines of a block.
        (dolist (line (split-string raw "\n"))
          (should (string-search (string-trim line) text))))
      (should (string-match-p "#\\+begin_src yaml" text))
      (should (string-match-p "Body text\\." text)))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-front-matter-is-whole ()
  "The fields read from a front matter add up to the front matter."
  (let ((split (cmacs-secondbrain-ingest-migrate--split
                (concat "---\n" cmacs-secondbrain-ingest-tests--rich-yaml "---\nbody\n"))))
    (should (equal "body\n" (cdr split)))
    (should (equal cmacs-secondbrain-ingest-tests--rich-yaml
                   (concat (mapconcat #'cmacs-secondbrain-ingest-migrate-field-raw
                                      (car split) "\n")
                           "\n"))))
  ;; A rule, some text and a rule is no front matter: all of it is body.
  (let ((text "---\njust text\n---\nmore\n"))
    (should (equal (cons nil text) (cmacs-secondbrain-ingest-migrate--split text)))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-names-and-links-agree ()
  "A note is written under the name its plan, and the links, give it."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--write
     root "03_resources/My Note-One.md" "# One\n\nFirst.\n")
    (cmacs-secondbrain-ingest-tests--write
     root "03_resources/two.md"
     "# Two\n\n![[03_resources/My Note-One.md]]\n\nand [it](My%20Note-One.md)\n")
    (let* ((plan (cmacs-secondbrain-ingest-tests--migrate root))
           (one (cmacs-secondbrain-ingest-tests--entry plan "My Note-One.md"))
           (text (cmacs-secondbrain-ingest-tests--read
                  (expand-file-name "03_resources/two.org" root))))
      (should (equal (expand-file-name "03_resources/My Note-One.org" root)
                     (plist-get one :target)))
      (should (file-exists-p (plist-get one :target)))
      (should (string-search "![[03_resources/My Note-One.org]]" text))
      (should (string-search (format "[[id:%s][it]]" (plist-get one :id)) text))
      (should (equal (plist-get one :id)
                     (cmacs-secondbrain-ingest-file-id (plist-get one :target)))))
    ;; So a second run finds them, and makes no `_2' copies.
    (let ((before (directory-files-recursively root "\\.org\\'")))
      (should (cl-every (lambda (e) (plist-get e :exists))
                        (plist-get (cmacs-secondbrain-ingest-migrate-plan nil root) :entries)))
      (cmacs-secondbrain-ingest-tests--migrate root)
      (should (equal before (directory-files-recursively root "\\.org\\'"))))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-mints-no-id-for-a-skipped-note ()
  "A note that is not written gets no id for others to link to."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((org (cmacs-secondbrain-ingest-tests--write
                root "03_resources/old.org" "#+title: Old\n\nNo id here.\n")))
      (cmacs-secondbrain-ingest-tests--write root "03_resources/old.md" "# Old\n")
      (cmacs-secondbrain-ingest-tests--write
       root "03_resources/new.md" "# New\n\nSee [[03_resources/old.md]].\n")
      (let ((plan (cmacs-secondbrain-ingest-tests--migrate root)))
        (should-not (plist-get (cmacs-secondbrain-ingest-tests--entry plan "old.md") :id))
        (should (equal "#+title: Old\n\nNo id here.\n" (cmacs-secondbrain-ingest-tests--read org)))
        ;; Every id linked to is some note's own.
        (let ((ids (delq nil (mapcar #'cmacs-secondbrain-ingest-file-id
                                     (directory-files-recursively root "\\.org\\'"))))
              (text (cmacs-secondbrain-ingest-tests--read
                     (expand-file-name "03_resources/new.org" root)))
              (pos 0))
          (while (string-match "\\[\\[id:\\([^]]+\\)\\]" text pos)
            (setq pos (match-end 0))
            (should (member (match-string 1 text) ids)))
          (should (string-search "[[file:old.org][" text)))))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-trashes-only-what-it-wrote ()
  "With :remove, a source goes to the trash only when its note was written."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((good (cmacs-secondbrain-ingest-tests--write root "03_resources/good.md" "# Good\n"))
          (late (cmacs-secondbrain-ingest-tests--write root "03_resources/late.md" "# Late\n"))
          (trashed nil))
      (cl-letf* ((plan-fn (symbol-function 'cmacs-secondbrain-ingest-migrate-plan))
                 ((symbol-function 'cmacs-secondbrain-ingest-migrate-plan)
                  (lambda (&rest args)
                    (prog1 (apply plan-fn args)
                      ;; Somebody makes the note between plan and write.
                      (cmacs-secondbrain-ingest-tests--write
                       root "03_resources/late.org" "mine\n"))))
                 ((symbol-function 'move-file-to-trash)
                  (lambda (f &rest _) (push f trashed))))
        (cmacs-secondbrain-ingest-tests--migrate root :remove 'trash))
      (should (equal (list good) trashed))
      (should (file-exists-p late))
      (should (equal "mine\n" (cmacs-secondbrain-ingest-tests--read
                               (expand-file-name "03_resources/late.org" root)))))))

;;;; A migrated note takes the place of its source ---------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-migrate-holds-the-content-always ()
  "Settings for new notes cannot make a migrated one an empty shell."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((source (cmacs-secondbrain-ingest-tests--write
                   root "03_resources/whole.md"
                   "# Whole\n\nWrite to someone@example.org, password: hunter2secret.\n\nThe end of it.\n"))
          (trashed nil)
          (cmacs-secondbrain-ingest-include-content nil)
          (cmacs-secondbrain-ingest-sanitize t)
          (cmacs-secondbrain-ingest-max-content-chars 10))
      (cl-letf (((symbol-function 'move-file-to-trash)
                 (lambda (f &rest _) (push f trashed))))
        (cmacs-secondbrain-ingest-tests--migrate root :remove 'trash))
      (let ((text (cmacs-secondbrain-ingest-tests--read
                   (expand-file-name "03_resources/whole.org" root))))
        (should (string-search "someone@example.org" text))
        (should (string-search "hunter2secret" text))
        (should (string-search "The end of it." text)))
      (should (equal (list source) trashed)))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-keeps-what-its-note-lacks ()
  "A source is removed only when the note holds every word of it."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--write root "03_resources/lossy.md" "# Lossy\n\nalpha beta gamma\n")
    (let* ((trashed nil)
           (convert (symbol-function 'cmacs-secondbrain-ingest-text->doc)))
      (cl-letf (((symbol-function 'move-file-to-trash)
                 (lambda (f &rest _) (push f trashed)))
                ;; A converter that drops something.
                ((symbol-function 'cmacs-secondbrain-ingest-text->doc)
                 (lambda (&rest args)
                   (let ((doc (apply convert args)))
                     (plist-put doc :body
                                (string-replace "beta " "" (plist-get doc :body)))))))
        (cmacs-secondbrain-ingest-tests--migrate root :remove 'trash))
      (should (file-exists-p (expand-file-name "03_resources/lossy.org" root)))
      (should-not trashed)
      (should (cl-some (lambda (job)
                         (cl-some (lambda (w) (string-search "beta" w))
                                  (cmacs-secondbrain-ingest-job-warnings job)))
                       cmacs-secondbrain-ingest--jobs))))
  ;; Nor when it was written to since the plan was made.
  (let ((f (make-temp-file "sbi-changed" nil ".md" "words")))
    (unwind-protect
        (should (string-search
                 "changed" (cmacs-secondbrain-ingest-migrate--not-whole
                            (list :source f :body "words" :digest "0") f)))
      (delete-file f))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-reaches-every-place ()
  "Dailies, the root and indices are migrated where they are."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--write root "02_areas/dailies/2025-01-01.md" "# A day\n\nIt was.\n")
    (cmacs-secondbrain-ingest-tests--write root "top.md" "# Top\n\nAt the root.\n")
    (cmacs-secondbrain-ingest-tests--write root "03_resources/personal/00_index.md" "# Personal\n\nA list.\n")
    (cmacs-secondbrain-ingest-tests--write root "03_resources/personal/n.md" "# N\n\nNote.\n")
    (let* ((plan (cmacs-secondbrain-ingest-tests--migrate root))
           (id (plist-get (cmacs-secondbrain-ingest-tests--entry plan "00_index.md") :id))
           (read (lambda (f) (cmacs-secondbrain-ingest-tests--read
                              (expand-file-name f root)))))
      (dolist (job (plist-get plan :jobs))
        (should (equal '(done nil)
                       (list (cmacs-secondbrain-ingest-job-stage job)
                             (cmacs-secondbrain-ingest-job-error job)))))
      (should (string-search "It was." (funcall read "02_areas/dailies/2025-01-01.org")))
      (should (string-search "At the root." (funcall read "top.org")))
      (let ((index (funcall read "03_resources/personal/00_index.org")))
        ;; It lists the note, and not itself.
        (should-not (string-search (format "[[id:%s]" id) index))
        (should (string-search "][N]]" index)))
      ;; The index above lists it.
      (should (string-search (format "[[id:%s]" id)
                             (funcall read "03_resources/00_index.org"))))))

(ert-deftest cmacs-secondbrain-ingest-test-migrate-json-says-false ()
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--write root "03_resources/a.md" "# A\n")
    (let ((json (cmacs-secondbrain-ingest-migrate-plan-json nil root)))
      (should (string-match-p "\"exists\":false" json)))))

;;;; The pipeline does not block, stall or overwrite -----------------------------------------

(ert-deftest cmacs-secondbrain-ingest-test-site-never-overwrites-a-directory ()
  "A site whose name is taken goes beside the directory, not into it."
  (skip-unless (and (executable-find "zip") (executable-find "unzip")
                    (fboundp 'libxml-parse-html-region)))
  (cmacs-secondbrain-ingest-tests--with-root root
    (let* ((src (file-name-as-directory (make-temp-file "sbi-site-" t)))
           (zip (expand-file-name "export.zip" src))
           (default-directory src)
           (index (expand-file-name "03_resources/technical/linux/00_index.org" root))
           (before (cmacs-secondbrain-ingest-tests--read index)))
      (unwind-protect
          (progn
            (cmacs-secondbrain-ingest-tests--write
             src "index.html" "<html><head><title>Home</title></head><body><p>Hello there.</p></body></html>")
            (should (eq 0 (call-process "zip" nil nil nil "-q" zip "index.html")))
            (let ((job (cmacs-secondbrain-ingest-tests--run
                        zip :directory "03_resources/technical" :title "Linux")))
              (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
              (should (equal (expand-file-name "03_resources/technical/linux_2/00_index.org" root)
                             (cmacs-secondbrain-ingest-job-note-file job)))
              (should (equal before (cmacs-secondbrain-ingest-tests--read index))))
            (let* ((cmacs-secondbrain-ingest-on-collision 'error)
                   (job (cmacs-secondbrain-ingest-tests--run
                         zip :directory "03_resources/technical" :title "Linux")))
              (should (eq 'failed (cmacs-secondbrain-ingest-job-stage job)))
              (should (equal before (cmacs-secondbrain-ingest-tests--read index)))))
        (delete-directory src t)))))

(ert-deftest cmacs-secondbrain-ingest-test-queue-survives-synchronous-failures ()
  "Jobs that fail the moment they start do not leave the rest queued."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((cmacs-secondbrain-ingest-parallel-jobs 1)
          (cmacs-secondbrain-ingest-strategies
           (append '((sbi-test-none)) cmacs-secondbrain-ingest-strategies))
          (jobs nil))
      (dotimes (_ 4)
        (let ((job (cmacs-secondbrain-ingest-enqueue
                    (cmacs-secondbrain-ingest-tests--fixture "sample.md") :no-ai t :para "inbox")))
          (setf (cmacs-secondbrain-ingest-job-kind job) 'sbi-test-none)
          (push job jobs)))
      (push (cmacs-secondbrain-ingest-enqueue nil :text "Fine." :no-ai t :para "inbox") jobs)
      (setq jobs (nreverse jobs))
      (cmacs-secondbrain-ingest-start jobs)
      (cmacs-secondbrain-ingest-wait jobs 10)
      ;; Only the stages: a failure prints what it compares.
      (setq jobs (mapcar #'cmacs-secondbrain-ingest-job-stage jobs))
      (should (equal '(failed failed failed failed done) jobs)))))

(defmacro cmacs-secondbrain-ingest-tests--with-command (argv &rest body)
  "Run BODY where reading a Markdown file means running ARGV on it."
  (declare (indent 1) (debug t))
  `(let ((cmacs-secondbrain-ingest--strategies
          (copy-hash-table cmacs-secondbrain-ingest--strategies))
         (cmacs-secondbrain-ingest-strategies '((markdown . (sbi-test)))))
     (cmacs-secondbrain-ingest-register-strategy
      'sbi-test :needs nil :doc "test"
      :run (lambda (file _kind)
             (let ((r (cmacs-secondbrain-ingest--run ,argv)))
               (unless (eq 0 (car r)) (error "%s" (cdr r)))
               (list :title "Slow" :body (cdr r) :text (cdr r) :source file))))
     ,@body))

(ert-deftest cmacs-secondbrain-ingest-test-extraction-does-not-block ()
  "Starting a job returns while the program that reads its file still runs."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--with-command '("sh" "-c" "sleep 1; echo extracted")
      (let* ((start (float-time))
             (jobs (cmacs-secondbrain-ingest-run
                    (cmacs-secondbrain-ingest-tests--fixture "sample.md") :no-ai t :para "inbox"))
             (job (car jobs)))
        (should (< (- (float-time) start) 0.8))
        (should (eq 'extracting (cmacs-secondbrain-ingest-job-stage job)))
        (should (process-live-p (cmacs-secondbrain-ingest-job-process job)))
        (should (cmacs-secondbrain-ingest-wait jobs 10))
        (should (eq 'done (cmacs-secondbrain-ingest-job-stage job)))
        (should (string-search "extracted" (cmacs-secondbrain-ingest-tests--read
                                            (cmacs-secondbrain-ingest-job-note-file job))))))))

(ert-deftest cmacs-secondbrain-ingest-test-extraction-times-out ()
  "A program that never ends is killed, in the pipeline and called directly."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((cmacs-secondbrain-ingest-command-timeout 1)
          (start (float-time)))
      (cmacs-secondbrain-ingest-tests--with-command '("sleep" "60")
        (let ((job (cmacs-secondbrain-ingest-tests--run
                    (cmacs-secondbrain-ingest-tests--fixture "sample.md") :para "inbox")))
          (should (eq 'failed (cmacs-secondbrain-ingest-job-stage job)))
          (should (string-search "timed out" (cmacs-secondbrain-ingest-job-error job)))))
      (when (executable-find "timeout")
        (let ((r (cmacs-secondbrain-ingest--run '("sleep" "60"))))
          (should-not (eq 0 (car r)))
          (should (string-search "timed out" (cdr r)))))
      (should (< (- (float-time) start) 20)))))

(ert-deftest cmacs-secondbrain-ingest-test-extraction-can-be-cancelled ()
  "Cancelling stops the program and the job stays cancelled."
  (cmacs-secondbrain-ingest-tests--with-root root
    (cmacs-secondbrain-ingest-tests--with-command '("sleep" "60")
      (let* ((job (car (cmacs-secondbrain-ingest-run
                        (cmacs-secondbrain-ingest-tests--fixture "sample.md")
                        :no-ai t :para "inbox")))
             (proc (cmacs-secondbrain-ingest-job-process job)))
        (should (process-live-p proc))
        (cmacs-secondbrain-ingest-cancel job)
        (dotimes (_ 5) (accept-process-output nil 0.05))
        (should-not (process-live-p proc))
        (should (eq 'cancelled (cmacs-secondbrain-ingest-job-stage job)))
        (should-not (cmacs-secondbrain-ingest-job-note-file job))))))

(ert-deftest cmacs-secondbrain-ingest-test-sanitize-covers-metadata ()
  "No field of a document carries a secret into the note."
  (cmacs-secondbrain-ingest-tests--with-root root
    (let ((cmacs-secondbrain-ingest-strategies '((markdown . (sbi-meta))))
          (cmacs-secondbrain-ingest--strategies
           (copy-hash-table cmacs-secondbrain-ingest--strategies)))
      (cmacs-secondbrain-ingest-register-strategy
       'sbi-meta :needs nil :doc "test"
       :run (lambda (_file _kind)
              (list :title "Mail" :body "Nothing here." :text "Nothing here."
                    :description "from secret@example.com"
                    :source "mailto:secret@example.com"
                    :meta (list (cons "From" "Bob <secret@example.com>")
                                (cons "description" "write to secret@example.com")
                                (cons "chapters" '((0 . "ask secret@example.com")))))))
      (let* ((job (cmacs-secondbrain-ingest-tests--run
                   (cmacs-secondbrain-ingest-tests--fixture "sample.md")
                   :para "inbox" :sanitize t))
             (text (cmacs-secondbrain-ingest-tests--read
                    (cmacs-secondbrain-ingest-job-note-file job))))
        (should (string-search "Bob <<redacted:email>>" text))
        (should-not (string-search "secret@example.com" text))
        (should-not (string-search "secret@example.com"
                                   (format "%S" (cmacs-secondbrain-ingest-job-doc job))))))))

;;;; cmacs-ai: /ingest ---------------------------------------------------------------------

(require 'cmacs-ai-ingest nil t)

(ert-deftest cmacs-secondbrain-ingest-test-ai-slash-parse ()
  (skip-unless (featurep 'cmacs-ai-ingest))
  (should-not (cmacs-ai-ingest-parse-command "hello /ingest"))
  (pcase-let ((`(,input ,text . ,opts) (cmacs-ai-ingest-parse-command "/ingest -p resources -c technical/linux -t a,b https://x.y/z")))
    (should (equal "https://x.y/z" input))
    (should (null text))
    (should (equal "resources" (plist-get opts :para)))
    (should (equal "technical/linux" (plist-get opts :category)))
    (should (equal "a,b" (plist-get opts :tags))))
  (pcase-let ((`(,input ,text . ,opts) (cmacs-ai-ingest-parse-command "/ingest -n --title \"My Note\" -- some free text here")))
    (should (null input))
    (should (equal "some free text here" text))
    (should (eq t (plist-get opts :no-summary)))
    (should (equal "My Note" (plist-get opts :title))))
  (pcase-let ((`(,input ,text . ,opts) (cmacs-ai-ingest-parse-command "/ingest-chat")))
    (should (null input)) (should (null text)) (should (plist-get opts :chat)))
  (pcase-let ((`(,input ,_text . ,_opts) (cmacs-ai-ingest-parse-command "/ingest ~/x.pdf")))
    (should (equal "~/x.pdf" input))))

(ert-deftest cmacs-secondbrain-ingest-test-ai-chat-title ()
  (skip-unless (featurep 'cmacs-ai-ingest))
  (should (equal "T" (cmacs-ai-ingest--chat-title "#+title: T\n** zach\nhello")))
  (should (equal "how do I rsync a directory" (cmacs-ai-ingest--chat-title "** zach\n\nhow do I rsync a directory\n** claude\nlike so")))
  (should (string-prefix-p "Chat " (cmacs-ai-ingest--chat-title ""))))

;;;; Incremental memory update ---------------------------------------------------------

(require 'cmacs-brigade-memory nil t)

(ert-deftest cmacs-secondbrain-ingest-test-memory-update-files ()
  "Changing one file replaces its rows and appends the new ones; nothing else moves."
  (skip-unless (and (featurep 'cmacs-brigade-memory) (fboundp 'cmacs-brigade-index-writer-copy)))
  (let* ((root (file-name-as-directory (make-temp-file "sbi-mem-root-" t)))
         (idx (file-name-as-directory (make-temp-file "sbi-mem-idx-" t)))
         (a (expand-file-name "a.org" root))
         (b (expand-file-name "b.org" root))
         (cmacs-brigade-memory-index-dir idx)
         (cmacs-brigade-memory-roots (list (list :path root :kind 'org)))
         (cmacs-brigade-embed-dim 4)
         (cmacs-brigade-embed-batch 8)
         (cmacs-brigade-memory--handle nil)
         (cmacs-brigade-memory--meta nil)
         (cmacs-brigade-memory--update nil)
         (cmacs-brigade-memory--update-queue nil)
         (cmacs-brigade-memory--build nil))
    (unwind-protect
        (progn
          (with-temp-file a (insert "#+title: A\n* One\nalpha text\n"))
          (with-temp-file b (insert "#+title: B\n* Two\nbeta text\n"))
          ;; A three-row index: two rows for a, one for b.
          (let ((w (cmacs-brigade-index-writer-new idx 4)))
            (cmacs-brigade-index-writer-add w [1 0 0 0])
            (cmacs-brigade-index-writer-add w [0 1 0 0])
            (cmacs-brigade-index-writer-add w [0 0 1 0])
            (cmacs-brigade-index-writer-commit w))
          (cmacs-brigade-memory--write-meta
           (list (list :path a :display "a.org" :heading "a1" :text "old a1")
                 (list :path a :display "a.org" :heading "a2" :text "old a2")
                 (list :path b :display "b.org" :heading "b" :text "old b")))
          (cmacs-brigade-memory--write-manifest
           (list :version 1 :model cmacs-brigade-embed-model :dim 4
                 :chunk-target cmacs-brigade-chunk-target-bytes :count 3 :files 2))
          (should (cmacs-brigade-memory-index-exists-p))
          ;; Stub the embedder: every chunk becomes the same unit vector.
          (let ((result nil) (calls 0))
            (cl-letf (((symbol-function 'cmacs-brigade-memory--embed-async)
                       (lambda (texts on-ok _on-error)
                         (cl-incf calls)
                         (run-at-time 0 nil on-ok (mapcar (lambda (_) [0 0 0 1]) texts))
                         nil)))
              (should (cmacs-brigade-memory-update-files a (lambda (n) (setq result n))))
              (let ((deadline (time-add (current-time) 10)))
                (while (and (null result) (time-less-p (current-time) deadline))
                  (accept-process-output nil 0.1) (sit-for 0.05))))
            (should (numberp result))
            (should (>= result 1))
            (should (>= calls 1))
            ;; b's row survived in place; a's old rows are gone; a's new rows follow.
            (let* ((h (cmacs-brigade-index-open idx))
                   (info (cmacs-brigade-index-info h))
                   (meta (progn (setq cmacs-brigade-memory--meta nil) (cmacs-brigade-memory--load-meta))))
              (should (= (plist-get info :count) (length meta)))
              (should (= (plist-get info :count) (+ 1 result)))
              (should (equal b (plist-get (aref meta 0) :path)))
              (should (equal a (plist-get (aref meta 1) :path)))
              (should-not (equal "old a1" (plist-get (aref meta 1) :text)))
              ;; Row 0 is still b's [0 0 1 0].
              (should (equal 0 (car (car (cmacs-brigade-index-search h [0 0 1 0] 1)))))
              (cmacs-brigade-index-close h))
            (should (= (+ 1 result) (plist-get (cmacs-brigade-memory-manifest) :count)))
            ;; A deleted file just loses its rows.
            (delete-file b)
            (setq result nil)
            (cl-letf (((symbol-function 'cmacs-brigade-memory--embed-async)
                       (lambda (texts on-ok _on-error)
                         (run-at-time 0 nil on-ok (mapcar (lambda (_) [0 0 0 1]) texts)) nil)))
              (cmacs-brigade-memory-update-files b (lambda (n) (setq result n)))
              (let ((deadline (time-add (current-time) 10)))
                (while (and (null result) (time-less-p (current-time) deadline))
                  (accept-process-output nil 0.1) (sit-for 0.05))))
            (should (= 0 result))
            (should (cl-every (lambda (m) (equal a (plist-get m :path)))
                              (progn (setq cmacs-brigade-memory--meta nil)
                                     (cmacs-brigade-memory--load-meta))))))
      (ignore-errors (cmacs-brigade-memory-close))
      (ignore-errors (delete-directory root t))
      (ignore-errors (delete-directory idx t)))))

(ert-deftest cmacs-secondbrain-ingest-test-memory-update-refuses-without-index ()
  (skip-unless (and (featurep 'cmacs-brigade-memory) (fboundp 'cmacs-brigade-index-writer-copy)))
  (let* ((root (file-name-as-directory (make-temp-file "sbi-mem-root-" t)))
         (idx (make-temp-file "sbi-mem-idx-" t))
         (cmacs-brigade-memory-index-dir idx)
         (cmacs-brigade-memory-roots (list (list :path root :kind 'org)))
         (f (expand-file-name "a.org" root)))
    (unwind-protect
        (progn
          (with-temp-file f (insert "x"))
          (should-not (cmacs-brigade-memory-index-exists-p))
          (should-not (cmacs-brigade-memory-update-files f))
          ;; Outside every root: nothing to do, callback still told.
          (let ((n 'unset))
            (should-not (cmacs-brigade-memory-update-files "/no/such/root/x.org" (lambda (k) (setq n k))))
            (should (eql 0 n))))
      (ignore-errors (delete-directory root t))
      (ignore-errors (delete-directory idx t)))))

(provide 'cmacs-secondbrain-ingest-tests)
;;; cmacs-secondbrain-ingest-tests.el ends here

;;; Private hosts

(ert-deftest cmacs-secondbrain-ingest-test-private-host-p ()
  "Loopback, link-local, RFC 1918 and local names are private; the rest are not."
  (dolist (h '("localhost" "LOCALHOST" "127.0.0.1" "127.9.9.9" "10.1.2.3"
               "172.16.0.1" "172.31.255.255" "192.168.1.1" "169.254.1.1"
               "0.0.0.0" "100.64.0.1" "::1" "fd00::1" "fe80::1"
               "[::1]" "printer.local" "wiki.internal" "box.home.arpa"
               "foo.localhost"))
    (should (cmacs-secondbrain-ingest-private-host-p h)))
  (dolist (h '("example.com" "8.8.8.8" "172.32.0.1" "192.169.1.1"
               "100.128.0.1" "2606:4700::1111" "local.example.com"))
    (should-not (cmacs-secondbrain-ingest-private-host-p h)))
  (should-not (cmacs-secondbrain-ingest-private-host-p nil)))

(ert-deftest cmacs-secondbrain-ingest-test-fetch-refuses-private-host ()
  "The fetcher answers a private URL with an error, without touching the network."
  (let ((cmacs-secondbrain-ingest-allow-private-hosts nil)
        (result nil))
    (cl-letf (((symbol-function 'url-retrieve)
               (lambda (&rest _) (error "url-retrieve must not be called"))))
      (cmacs-secondbrain-ingest-fetch-url
       "http://127.0.0.1:8080/secret" (lambda (r) (setq result r))))
    (should result)
    (should-not (plist-get result :ok))
    (should (string-match-p "private host" (plist-get result :error)))))

(ert-deftest cmacs-secondbrain-ingest-test-cli-directory-is-private ()
  "With the default nil, the CLI cwd is a fresh 0700 directory of our own."
  (let ((cmacs-secondbrain-ingest-cli-directory nil)
        (cmacs-secondbrain-ingest--cli-private-dir nil))
    (unwind-protect
        (let ((dir (cmacs-secondbrain-ingest--cli-directory)))
          (should (file-directory-p dir))
          (should-not (equal (directory-file-name dir)
                             (directory-file-name temporary-file-directory)))
          (should (equal (logand (file-modes dir) #o077) 0))
          ;; Stable across calls within a session.
          (should (equal dir (cmacs-secondbrain-ingest--cli-directory))))
      (cmacs-secondbrain-ingest--cli-directory-cleanup))))
