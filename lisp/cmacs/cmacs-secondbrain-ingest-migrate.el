;;; cmacs-secondbrain-ingest-migrate.el --- Markdown notes to Org, in bulk  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The notes repository moved from Markdown to Org, and a tail of `.md'
;; files is still in it: archived tickets, people cards, a few captures.
;; This migrates them IN PLACE -- each becomes an Org node in the same
;; directory, with the same base name, its front matter mapped onto the
;; header keywords, and its links rewritten -- through the ingest
;; pipeline, so a migrated note is indistinguishable from an ingested
;; one: an `:ID:', an index bullet, and (if asked) a summary.
;;
;; Links are the part worth doing carefully.  The old notes link to each
;; other as `[[02_areas/work/people/x.md]]', as `![[path.md]]' (the
;; repository's own transclusion convention, which the org notes keep),
;; and as `[text](other.md)'.  A note that will be migrated in the same
;; batch gets its id minted UP FRONT, so a link to it can be rewritten as
;; `[[id:...]]' before the target exists; a link to an org note that is
;; already there resolves through its `:ID:'; a link to nothing stays as
;; it was and is reported.  A dangling id would be worse than a stale
;; path.  So ids are minted only for notes that will be written: an org
;; note without one is linked by file name.
;;
;; Front matter is kept in full.  What the note header has a place for
;; goes there; a simple `key: value' becomes a list item in a `Front
;; matter' section, where its links work; and whatever this file does not
;; understand -- nested maps, block text, anchors -- is kept as the YAML
;; it was, in a source block of that section.
;;
;; Nothing runs by default.  `cmacs-secondbrain-ingest-migrate' plans,
;; and returns the plan, unless told to apply it.  Originals are kept
;; unless `:remove' says otherwise, and even then they go to the trash.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'org-id)
(require 'cmacs-secondbrain-ingest)

;;;; Configuration ----------------------------------------------------------

(defcustom cmacs-secondbrain-ingest-migrate-exclude
  '("/\\.git/" "/\\.claude/" "/\\.vimban/" "/trees/" "/\\.ingested/"
    "\\`CLAUDE\\.md\\'" "\\`README\\.md\\'" "/node_modules/")
  "Regexps matched against a Markdown file's path (and its base name).
A match leaves it alone: tooling files, agent memory, vimban's own store."
  :type '(repeat regexp)
  :group 'cmacs-secondbrain-ingest)

(defcustom cmacs-secondbrain-ingest-migrate-include-archives nil
  "Whether `04_archives' is migrated.  The archive is mostly finished
tickets; converting them is safe but noisy, so it is opt-in."
  :type 'boolean
  :group 'cmacs-secondbrain-ingest)

(defcustom cmacs-secondbrain-ingest-migrate-front-matter-keys
  '(("title" . :title) ("description" . :description) ("summary" . :description)
    ("tags" . :tags) ("created" . :created) ("date" . :created)
    ("aliases" . :aliases))
  "Front-matter keys that map onto the note header.

When two keys map onto the same thing, the first of them here that the
note has is used.  Every other key, and every value the header cannot
hold as it was written, is kept in a `* Front matter' section, so nothing
a ticket knew is lost."
  :type '(alist :key-type string :value-type symbol)
  :group 'cmacs-secondbrain-ingest)

;;;; Front matter -----------------------------------------------------------

(cl-defstruct (cmacs-secondbrain-ingest-migrate-field
               (:constructor cmacs-secondbrain-ingest-migrate--field)
               (:copier nil))
  key      ; the key, or nil for lines that belong to no key
  value    ; a string or list of strings; as good as could be made of it
  raw      ; the lines it was written as
  exact)   ; whether VALUE says everything RAW does

(defun cmacs-secondbrain-ingest-migrate--scalar (text)
  "Read TEXT, a YAML scalar on one line.  Return (VALUE . EXACT)."
  (let ((s (string-trim text)))
    (cond
     ((string-match "\\`'\\(\\(?:[^']\\|''\\)*\\)'\\'" s)
      (cons (string-replace "''" "'" (match-string 1 s)) t))
     ((string-match "\\`\"\\([^\"\\]*\\)\"\\'" s)
      (cons (match-string 1 s) t))
     ;; With escapes; YAML's are those of JSON and a few more.
     ((string-match-p "\\`\".*\"\\'" s)
      (let ((v (ignore-errors (json-parse-string s))))
        (cons (if (stringp v) (string-replace "\n" " " v) s)
              (and (stringp v) (not (string-search "\n" v))))))
     ;; An unclosed quote, or a comment after a value.
     ((string-match "\\`\\(.*?\\)[ \t]+#.*\\'" s)
      (cons (car (cmacs-secondbrain-ingest-migrate--scalar (match-string 1 s))) nil))
     ((string-match-p "\\`['\"]" s) (cons s nil))
     (t (cons s t)))))

(defun cmacs-secondbrain-ingest-migrate--flow-list (text)
  "Read TEXT, a YAML list in brackets.  Return (ITEMS . EXACT)."
  (let ((pos 0) (items nil) (ok t)
        (item-re "[ \t]*\\('[^']*'\\|\"[^\"\\]*\"\\|[^][{}'\",#&*!|>%@`][^][{}\",#]*\\)[ \t]*\\(,\\|\\'\\)"))
    (while (and ok (< pos (length text)))
      (if (and (string-match item-re text pos) (= (match-beginning 0) pos))
          (let ((next (match-end 0)) (item (match-string 1 text)))
            (push (car (cmacs-secondbrain-ingest-migrate--scalar item)) items)
            (setq pos next))
        (setq ok (string-blank-p (substring text pos))
              pos (if ok (length text) pos))))
    (if ok (cons (nreverse items) t)
      ;; Not understood; a guess, for a list of tags.
      (cons (mapcar (lambda (i) (string-trim i "['\" ]+" "['\" ]+"))
                    (split-string text "," t))
            nil))))

(defun cmacs-secondbrain-ingest-migrate--read-value (head more)
  "Read the YAML value that starts with HEAD and goes on in the lines MORE.
HEAD is what follows the colon.  Return (VALUE . EXACT)."
  (let* ((head (string-trim head))
         (lines (cl-remove-if #'string-blank-p more))
         (item-re "\\`\\([ \t]*\\)-[ \t]+\\(.*?\\)[ \t]*\\'"))
    (cond
     ;; Everything on the one line.
     ((null lines)
      (cond ((member head '("null" "~")) (cons "" t))
            ;; [[a link]] is not a list, whatever YAML thinks.
            ((string-match-p "\\`\\[\\[.*\\]\\]\\'" head) (cons head t))
            ((string-match "\\`\\[\\(.*\\)\\]\\'" head)
             (cmacs-secondbrain-ingest-migrate--flow-list (match-string 1 head)))
            (t (cmacs-secondbrain-ingest-migrate--scalar head))))
     ;; A list with an item on each line.
     ((and (string-empty-p head)
           (cl-every (lambda (l) (string-match-p item-re l)) lines))
      (let* ((indent nil) (exact t)
             (items (mapcar
                     (lambda (l)
                       (string-match item-re l)
                       (let* ((in (match-string 1 l)) (text (match-string 2 l))
                              (v (cmacs-secondbrain-ingest-migrate--scalar text)))
                         (unless (and (equal in (or indent (setq indent in)))
                                      (cdr v)
                                      ;; Not itself a map, list or block.
                                      (or (string-match-p "\\`['\"]\\|\\`!?\\[\\[" text)
                                          (not (string-match-p
                                                "\\`[-[{&*!|>]\\|:\\(?:[ \t]\\|\\'\\)" text))))
                           (setq exact nil))
                         (car v)))
                     lines)))
        (cons items exact)))
     ;; Text over several lines, folded or not: good for a description.
     ((or (string-match-p "\\`[|>][-+0-9]*\\'" head)
          (and (not (string-empty-p head))
               (not (string-match-p "\\`[[{&*]" head))))
      (cons (string-trim
             (string-join (mapcar #'string-trim
                                  (if (string-match-p "\\`[|>]" head) lines
                                    (cons head lines)))
                          " ")
             "['\"]" "['\"]")
            nil))
     ;; A map, or something else with a structure.
     (t (cons (string-join (cons head more) "\n") nil)))))

(defun cmacs-secondbrain-ingest-migrate--split (text)
  "Return (FIELDS . BODY) for Markdown TEXT with an optional front matter.
FIELDS lists a `cmacs-secondbrain-ingest-migrate-field' for each
top-level key; together their `raw' texts are the whole front matter."
  (if (not (string-match "\\`---[ \t]*\n\\(\\(?:.*\n\\)*?\\)\\(?:---\\|\\.\\.\\.\\)[ \t]*\\(?:\n\\|\\'\\)" text))
      (cons nil text)
    (let ((yaml (match-string 1 text))
          (body (substring text (match-end 0)))
          (groups nil))
      ;; A line that starts with a key starts a field; any other belongs
      ;; to the field above it.
      (dolist (line (split-string (string-remove-suffix "\n" yaml) "\n"))
        (if (or (string-match "\\`\\([^] \t\n#:'\"[{},&*!|>%@`-][^:\n]*?\\)[ \t]*:\\(?:[ \t]+\\(.*\\)\\)?\\'" line)
                (string-match "\\`[\"']\\([^\"'\n]+\\)[\"'][ \t]*:\\(?:[ \t]+\\(.*\\)\\)?\\'" line))
            (push (list (match-string 1 line) (or (match-string 2 line) "") line) groups)
          (unless groups (push (list nil "" nil) groups))
          (setcar groups (append (car groups) (list line)))))
      (let ((fields
             (mapcar
              (pcase-lambda (`(,key ,head ,first . ,more))
                (let ((v (if key (cmacs-secondbrain-ingest-migrate--read-value head more)
                           (cons "" nil))))
                  (cmacs-secondbrain-ingest-migrate--field
                   :key key :value (car v) :exact (cdr v)
                   :raw (string-join (if first (cons first more) more) "\n"))))
              (nreverse groups))))
        (if (cl-some #'cmacs-secondbrain-ingest-migrate-field-key fields)
            (cons (cl-remove-if (lambda (f)
                                  (string-blank-p (cmacs-secondbrain-ingest-migrate-field-raw f)))
                                fields)
                  body)
          ;; A rule, some text and a rule: not front matter.
          (cons nil (if (string-blank-p yaml) body text)))))))

(defun cmacs-secondbrain-ingest-migrate--front (fields)
  "FIELDS as an alist of (KEY . VALUE)."
  (delq nil (mapcar (lambda (f)
                      (and (cmacs-secondbrain-ingest-migrate-field-key f)
                           (cons (cmacs-secondbrain-ingest-migrate-field-key f)
                                 (cmacs-secondbrain-ingest-migrate-field-value f))))
                    fields)))

(defun cmacs-secondbrain-ingest-migrate-split-front-matter (text)
  "Return (FRONT . BODY) for Markdown TEXT with an optional YAML front matter.
FRONT is an alist of (KEY . VALUE) where a VALUE is a string or, for a
YAML list, a list of strings; nil when there is no front matter.  Values
with more structure than that are returned as their YAML text."
  (let ((split (cmacs-secondbrain-ingest-migrate--split text)))
    (cons (cmacs-secondbrain-ingest-migrate--front (car split)) (cdr split))))

(defun cmacs-secondbrain-ingest-migrate--header (fields)
  "Work out what of FIELDS goes into the note header.
Return a plist (:title :description :tags :created :aliases :rest), where
:rest lists the fields the header does not hold, or not as written."
  (let ((out nil) (used nil))
    (dolist (what '(:title :description :created :tags :aliases))
      (let* ((key (cl-loop for (k . w) in cmacs-secondbrain-ingest-migrate-front-matter-keys
                           when (and (eq w what)
                                     (cl-find k fields :test #'equal
                                              :key #'cmacs-secondbrain-ingest-migrate-field-key))
                           return k))
             (field (and key (cl-find key fields :test #'equal
                                      :key #'cmacs-secondbrain-ingest-migrate-field-key)))
             (value (and field (cmacs-secondbrain-ingest-migrate-field-value field)))
             (exact (and field (cmacs-secondbrain-ingest-migrate-field-exact field))))
        (pcase what
          ((or :title :description)
           (when (and (stringp value) (not (string-blank-p value))
                      (not (string-search "\n" value)))
             (setq out (plist-put out what value))
             (when exact (push field used))))
          (:created
           (let ((iso (cmacs-secondbrain-ingest-migrate--iso value)))
             (when iso
               (setq out (plist-put out what iso))
               (when exact (push field used)))))
          (_
           (let* ((items (cond ((listp value) value)
                               ((string-search "\n" value) nil)
                               ((eq what :aliases) (and (not (string-blank-p value)) (list value)))
                               (t (split-string value "[, ]+" t))))
                  ;; A quote ends an alias; a tag has few characters.
                  (good (if (eq what :aliases)
                            (cl-remove-if (lambda (i) (or (string-blank-p i) (string-search "\"" i)))
                                          items)
                          (cmacs-secondbrain-ingest--split-tags items))))
             (when items
               (setq out (plist-put out what (if (eq what :aliases) good items)))
               (when (and exact (equal good items)) (push field used))))))))
    (plist-put out :rest (cl-remove-if (lambda (f) (memq f used)) fields))))

(defun cmacs-secondbrain-ingest-migrate--iso (value)
  "Return VALUE as an ISO 8601 timestamp with offset, or nil."
  (when (and (stringp value) (not (string-empty-p value)))
    (condition-case nil
        (let ((time (or (ignore-errors (date-to-time value))
                        (ignore-errors (encode-time (parse-time-string value))))))
          (and time (format-time-string "%FT%T%z" time)))
      (error nil))))

;;;; Link rewriting -------------------------------------------------------------

(defun cmacs-secondbrain-ingest-migrate--org-nodes (root)
  "Return a hash of root-relative `.org' path -> (ID TITLE FILE) for ROOT.
ID is nil for an org file that is not a node."
  (let ((h (make-hash-table :test 'equal)))
    (dolist (f (directory-files-recursively root "\\.org\\'"))
      (unless (string-match-p "/\\.git/\\|/trees/" f)
        (puthash (file-relative-name f root)
                 (list (cmacs-secondbrain-ingest-file-id f)
                       (cmacs-secondbrain-ingest-file-title f) f)
                 h)))
    h))

(defun cmacs-secondbrain-ingest-migrate--resolve (target from root nodes planned)
  "Resolve link TARGET written in file FROM to (ID TITLE FILE), or nil.
NODES maps existing org notes; PLANNED maps Markdown sources being
migrated to their pre-minted ids.  TARGET may be root-relative or
relative to FROM's directory, with or without an extension, and may have
its spaces and such written as in a URL."
  (let* ((clean (car (split-string target "[#|]")))
         (plain (if (string-search "%" clean)
                    (decode-coding-string (url-unhex-string clean) 'utf-8)
                  clean))
         (candidates (delete-dups
                      (cl-loop for c in (list clean plain)
                               collect c
                               collect (file-relative-name
                                        (expand-file-name c (file-name-directory from)) root)))))
    (cl-loop for c in candidates
             for org = (concat (file-name-sans-extension c) ".org")
             for md = (concat (file-name-sans-extension c) ".md")
             for hit = (or (gethash org nodes)
                           (gethash (expand-file-name md root) planned))
             when hit return hit)))

(defun cmacs-secondbrain-ingest-migrate--link (hit from label)
  "Return an Org link to HIT, a resolved target, for the note made of FROM.
LABEL defaults to the target's title."
  (format "[[%s][%s]]"
          (if (car hit) (concat "id:" (car hit))
            (concat "file:" (file-relative-name (nth 2 hit) (file-name-directory from))))
          (or label (nth 1 hit))))

(defun cmacs-secondbrain-ingest-migrate-rewrite-links (text from root nodes planned)
  "Rewrite the Markdown links in TEXT (from file FROM under ROOT).
Returns (TEXT . UNRESOLVED), where UNRESOLVED lists link targets that
matched no note.  Transclusion links `![[path.md]]' keep their form with
the path re-pointed to `.org'; `[[path.md]]' and `[text](path.md)' become
`[[id:ID][text]]', or a file link when the target has no id."
  (let ((unresolved nil))
    (cl-flet ((resolve (target)
                (or (cmacs-secondbrain-ingest-migrate--resolve target from root nodes planned)
                    (progn (cl-pushnew target unresolved :test #'equal) nil))))
      ;; ![[path]] transclusions: only the extension changes.
      (setq text (replace-regexp-in-string
                  "!\\[\\[\\([^]|\n]+\\.md\\)\\(|[^]]*\\)?\\]\\]"
                  (lambda (m)
                    (let ((target (match-string 1 m))
                          (label (or (match-string 2 m) "")))
                      (if (resolve target)
                          (format "![[%s.org%s]]" (file-name-sans-extension target) label)
                        m)))
                  text t t))
      ;; [[path.md]] and [[path.md|label]] wikilinks.
      (setq text (replace-regexp-in-string
                  "\\(^\\|[^!]\\)\\[\\[\\([^]|\n]+\\.md\\)\\(?:|\\([^]]*\\)\\)?\\]\\]"
                  (lambda (m)
                    (let* ((pre (match-string 1 m))
                           (target (match-string 2 m))
                           (label (match-string 3 m))
                           (hit (resolve target)))
                      (if hit
                          (concat pre (cmacs-secondbrain-ingest-migrate--link hit from label))
                        m)))
                  text t t))
      ;; [text](path.md) links.
      (setq text (replace-regexp-in-string
                  "\\[\\([^]\n]+\\)\\](\\([^)\n#]+\\.md\\)\\(#[^)]*\\)?)"
                  (lambda (m)
                    (let* ((label (match-string 1 m))
                           (target (match-string 2 m))
                           (hit (resolve target)))
                      (if hit (cmacs-secondbrain-ingest-migrate--link hit from label) m)))
                  text t t)))
    (cons text (nreverse unresolved))))

;;;; Planning ---------------------------------------------------------------

(defun cmacs-secondbrain-ingest-migrate-candidates (&optional dir root include-archives)
  "Return the Markdown files under DIR (default: the whole ROOT) to migrate."
  (let* ((root (file-name-as-directory (expand-file-name (or root (cmacs-secondbrain-ingest-root)))))
         (dir (file-name-as-directory (expand-file-name (or dir root) root))))
    (cl-remove-if
     (lambda (f)
       (let ((rel (file-relative-name f root)))
         (or (cl-some (lambda (re) (or (string-match-p re f)
                                        (string-match-p re (file-name-nondirectory f))))
                      cmacs-secondbrain-ingest-migrate-exclude)
             (and (not (or include-archives cmacs-secondbrain-ingest-migrate-include-archives))
                  (string-prefix-p "04_archives/" rel)))))
     (directory-files-recursively dir "\\.md\\'"))))

(defun cmacs-secondbrain-ingest-migrate-plan (&optional dir root include-archives)
  "Plan the migration of the Markdown under DIR; nothing is written.

Returns a plist (:root :count :entries :unresolved) where each entry is
\(:source :target :title :id :tags :created :links :unresolved :exists).
An existing `.org' twin (same base name) is reported with :exists and is
skipped when the plan is applied; its :id is the one it has, or nil."
  (let* ((root (file-name-as-directory (expand-file-name (or root (cmacs-secondbrain-ingest-root)))))
         (files (cmacs-secondbrain-ingest-migrate-candidates dir root include-archives))
         (nodes (cmacs-secondbrain-ingest-migrate--org-nodes root))
         (planned (make-hash-table :test 'equal))
         (entries nil) (all-unresolved nil))
    ;; Pass one: mint ids so cross-links inside the batch resolve.  Not
    ;; for a note whose org twin exists: nothing would ever carry that id,
    ;; and links to the note resolve to the twin.
    (dolist (f files)
      (let* ((target (concat (file-name-sans-extension f) ".org"))
             (split (cmacs-secondbrain-ingest-migrate--split
                     (cmacs-secondbrain-ingest--read-file f)))
             (header (cmacs-secondbrain-ingest-migrate--header (car split)))
             (title (or (plist-get header :title)
                        (cmacs-secondbrain-ingest--md-title (cdr split))
                        (replace-regexp-in-string "[_-]+" " " (file-name-base f)))))
        (puthash f (if (file-exists-p target)
                       (list (cmacs-secondbrain-ingest-file-id target) title target)
                     (list (org-id-new) title target))
                 planned)))
    ;; Pass two: the entries, with links resolved against both maps.
    (dolist (f files)
      (let* ((read (cmacs-secondbrain-ingest--read-file f))
             (split (cmacs-secondbrain-ingest-migrate--split read))
             (header (cmacs-secondbrain-ingest-migrate--header (car split)))
             (section (cmacs-secondbrain-ingest-migrate--front-section
                       (plist-get header :rest)))
             (rewritten (cmacs-secondbrain-ingest-migrate-rewrite-links
                         (if (car section)
                             (concat (cdr split) "\n\n" (car section))
                           (cdr split))
                         f root nodes planned))
             (idt (gethash f planned)))
        (setq all-unresolved (append all-unresolved (cdr rewritten)))
        (push (list :source f :target (nth 2 idt)
                    :digest (secure-hash 'sha256 read)
                    :title (nth 1 idt) :id (car idt)
                    :tags (plist-get header :tags)
                    :description (plist-get header :description)
                    :aliases (plist-get header :aliases)
                    :created (or (plist-get header :created)
                                 (format-time-string "%FT%T%z"
                                                     (file-attribute-modification-time (file-attributes f))))
                    :front (cmacs-secondbrain-ingest-migrate--front (car split))
                    :body (concat (car rewritten)
                                  (and (cdr section)
                                       (concat (if (car section) "\n\n" "\n\n## Front matter\n\n")
                                               (cdr section))))
                    :links (- (length (split-string (cdr split) "\\[\\[\\|](" t)) 1)
                    :unresolved (cdr rewritten)
                    :exists (file-exists-p (nth 2 idt)))
              entries)))
    (list :root root :count (length entries) :entries (nreverse entries)
          :unresolved (delete-dups all-unresolved))))

(defun cmacs-secondbrain-ingest-migrate-plan-json (&optional dir root include-archives)
  "The plan as JSON, without the bodies."
  (let ((plan (cmacs-secondbrain-ingest-migrate-plan dir root include-archives)))
    (json-serialize
     (list :root (plist-get plan :root)
           :count (plist-get plan :count)
           :unresolved (vconcat (plist-get plan :unresolved))
           :entries (vconcat
                     (mapcar (lambda (e)
                               (list :source (plist-get e :source)
                                     :target (plist-get e :target)
                                     :title (plist-get e :title)
                                     :tags (vconcat (plist-get e :tags))
                                     :created (plist-get e :created)
                                     :unresolved (vconcat (plist-get e :unresolved))
                                     :exists (if (plist-get e :exists) t :false)))
                             (plist-get plan :entries)))))))

;;;; Applying -----------------------------------------------------------------

(defun cmacs-secondbrain-ingest-migrate--item (field)
  "Return FIELD as a Markdown list item, or nil if that would lose something.
It would when the value is more than a word or a list of words, and when
it has characters Markdown gives a meaning to -- except links, which are
wanted."
  (let* ((key (cmacs-secondbrain-ingest-migrate-field-key field))
         (value (cmacs-secondbrain-ingest-migrate-field-value field))
         (text (cond ((null value) "[]")
                     ((listp value) (string-join value ", "))
                     (t value)))
         (plain (replace-regexp-in-string
                 "!?\\[\\[[^]\n]+\\]\\]\\|\\[[^]\n]+\\]([^)\n]+)" "" text)))
    (when (and key (cmacs-secondbrain-ingest-migrate-field-exact field)
               (not (and (listp value)
                         (cl-some (lambda (i) (or (string-empty-p i) (string-search "," i)))
                                  value)))
               (cl-every (lambda (s)
                           (not (string-match-p
                                 "[]*`<>\\~^$|&\n\t{}[]\\|  \\|\\(?:\\`\\|[^[:alnum:]]\\)_\\|_\\(?:\\'\\|[^[:alnum:]_]\\)\\|__"
                                 s)))
                         (list key (if (null value) "" plain))))
      (string-trim-right (format "- %s: %s" key text)))))

(defun cmacs-secondbrain-ingest-migrate--front-section (fields)
  "Render FIELDS, those the note header does not hold.  Return (LIST . YAML).

LIST is the section with a list item for each simple field; its values
keep their links so the rewriter can resolve them like any other.  YAML
is a code block with the source of every other field, to follow it.
Either may be nil.

Written as Markdown, not Org, because it is appended to the Markdown
body before conversion: an Org heading dropped into Markdown text would
come out as a bullet."
  (let ((items nil) (raw nil))
    (dolist (field fields)
      (let ((item (cmacs-secondbrain-ingest-migrate--item field)))
        (if item (push item items)
          (push (cmacs-secondbrain-ingest-migrate-field-raw field) raw))))
    (cons (and items
               (concat "## Front matter\n\n" (string-join (nreverse items) "\n")))
          (and raw
               (let* ((text (string-join (nreverse raw) "\n"))
                      (fence (if (string-match-p "^[ \t]*```" text) "~~~" "```")))
                 (concat fence "yaml\n" text "\n" fence "\n"))))))

(defun cmacs-secondbrain-ingest-migrate--words (text)
  "Return a table of the words of TEXT, in lower case, and how often each is.
What numbers a list is left out, and an HTML entity counts as the
character it is: both are written anew."
  (let ((words (make-hash-table :test 'equal))
        (text (replace-regexp-in-string
               "&\\(?:[a-zA-Z]+\\|#[0-9]+\\|#[xX][0-9a-fA-F]+\\);" " "
               (replace-regexp-in-string "^[ \t]*[0-9]+[.)][ \t]" "" text)))
        (at 0))
    (while (string-match "[[:alnum:]]+" text at)
      (setq at (match-end 0))
      (cl-incf (gethash (downcase (match-string 0 text)) words 0)))
    words))

(defun cmacs-secondbrain-ingest-migrate--content (note)
  "Return the title and the content section of the Org file NOTE.
Not its description or summary: those say again what the content says,
and would hide that it is not there."
  (with-temp-buffer
    (insert (cmacs-secondbrain-ingest--read-file note))
    (goto-char (point-min))
    (let ((title (and (re-search-forward "^#\\+title: \\(.*\\)$" nil t)
                      (match-string 1)))
          (start (and (re-search-forward "^\\* Content$" nil t) (point))))
      (concat title "\n"
              (and start
                   (buffer-substring
                    start (if (re-search-forward "^\\* See also$" nil t)
                              (match-beginning 0)
                            (point-max))))))))

(defun cmacs-secondbrain-ingest-migrate--not-whole (entry note)
  "Return why the source of the plan ENTRY must stay, or nil.
NOTE is the Org file made of it.  The source goes only when it still says
what the plan read, and every word of that is in the content of NOTE as often."
  (let ((source (plist-get entry :source)) (missing nil))
    (cond
     ((not (equal (plist-get entry :digest)
                  (secure-hash 'sha256 (cmacs-secondbrain-ingest--read-file source))))
      "it has changed since it was read")
     ((not (and note (file-readable-p note))) "its note cannot be read")
     (t
      (let ((have (cmacs-secondbrain-ingest-migrate--words
                   (cmacs-secondbrain-ingest-migrate--content note))))
        (maphash (lambda (word n)
                   (when (< (gethash word have 0) n) (push word missing)))
                 (cmacs-secondbrain-ingest-migrate--words (plist-get entry :body))))
      (and missing
           (format "not in the note as it was: %s"
                   (string-join (seq-take (sort missing #'string<) 8) ", ")))))))

;;;###autoload
(defun cmacs-secondbrain-ingest-migrate (&optional dir &rest opts)
  "Migrate the Markdown notes under DIR (default: the whole tree) to Org.

Without `:apply', only plans: returns the plan plist and, interactively,
shows it.  With `:apply' each note goes through the ingest pipeline into
its own directory with its own base name, its pre-minted id, its front
matter mapped onto the header and its links rewritten.  A note whose
`.org' file appeared since the plan was made is not migrated: its job
fails and both files stay.  Other OPTS:

  :include-archives  also migrate 04_archives
  :ai                let the model summarise and tag (default: no model)
  :remove            what to do with the original: nil keeps it,
                     `trash' moves it to the system trash, once the
                     note is found to hold every word of it
  :callback          function of the list of jobs when all are done
  :root              notes root

Returns the plan, with :jobs added when applied."
  (interactive (list (read-directory-name "Migrate Markdown under: " (cmacs-secondbrain-ingest-root))))
  (let* ((root (or (plist-get opts :root) (cmacs-secondbrain-ingest-root)))
         (plan (cmacs-secondbrain-ingest-migrate-plan dir root (plist-get opts :include-archives))))
    (if (not (plist-get opts :apply))
        (progn
          (when (called-interactively-p 'any)
            (cmacs-secondbrain-ingest-migrate-show-plan plan))
          plan)
      (let* ((entries (cl-remove-if (lambda (e) (plist-get e :exists)) (plist-get plan :entries)))
             ;; Index files go first and alone: the first note written in
             ;; a directory without an index makes one, in their place.
             (index-p (lambda (e) (equal (file-name-nondirectory (plist-get e :target))
                                         "00_index.org")))
             (indices (cl-remove-if-not index-p entries))
             (others (cl-remove-if index-p entries))
             (remaining (length entries)) (waiting (length indices))
             (index-jobs nil) (other-jobs nil) (jobs nil))
        (cl-labels
            ((finish ()
               (when (functionp (plist-get opts :callback))
                 (funcall (plist-get opts :callback) jobs)))
             (enqueue (e done)
               (let ((source (plist-get e :source)))
                 (cmacs-secondbrain-ingest-enqueue
                  nil
                  :text (plist-get e :body) :format 'markdown :source source
                  :title (plist-get e :title)
                  :description (plist-get e :description)
                  :aliases (plist-get e :aliases)
                  :id (plist-get e :id)
                  :created (plist-get e :created)
                  :tags (append (plist-get e :tags) '("migrated"))
                  :file-name (file-name-nondirectory (plist-get e :target))
                  :directory (file-relative-name (file-name-directory source) root)
                  :in-place t
                  ;; The note is to be the note, not a copy with holes.
                  :sanitize nil
                  :root root
                  :no-ai (not (plist-get opts :ai))
                  :link (and (plist-get opts :ai) t)
                  :callback
                  (lambda (job)
                    (when (and (eq (cmacs-secondbrain-ingest-job-stage job) 'done)
                               (eq (plist-get opts :remove) 'trash)
                               (file-exists-p source))
                      (let ((why (cmacs-secondbrain-ingest-migrate--not-whole
                                  e (cmacs-secondbrain-ingest-job-note-file job))))
                        (if (null why)
                            (ignore-errors (move-file-to-trash source))
                          (cmacs-secondbrain-ingest--warn
                           job "%s was kept: %s" source why)
                          (message "sb migrate: %s was kept: %s"
                                   (abbreviate-file-name source) why))))
                    (cl-decf remaining)
                    (funcall done)
                    (when (<= remaining 0) (finish)))))))
          (setq other-jobs (mapcar (lambda (e) (enqueue e #'ignore)) others)
                index-jobs (mapcar (lambda (e)
                                     (enqueue e (lambda ()
                                                  (when (and (zerop (cl-decf waiting)) other-jobs)
                                                    (cmacs-secondbrain-ingest-start other-jobs)))))
                                   indices)
                jobs (append index-jobs other-jobs))
          (cond ((null jobs) (finish))
                (index-jobs (cmacs-secondbrain-ingest-start index-jobs))
                (t (cmacs-secondbrain-ingest-start other-jobs))))
        (plist-put plan :jobs jobs)))))

(defun cmacs-secondbrain-ingest-migrate-show-plan (plan)
  "Display PLAN in a buffer."
  (with-current-buffer (get-buffer-create "*second brain: migration plan*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (format "Markdown -> Org migration plan for %s\n%d files"
                      (plist-get plan :root) (plist-get plan :count)))
      (insert (format ", %d unresolved link target%s\n\n"
                      (length (plist-get plan :unresolved))
                      (if (= 1 (length (plist-get plan :unresolved))) "" "s")))
      (dolist (e (plist-get plan :entries))
        (insert (format "%s %s\n    -> %s%s\n"
                        (if (plist-get e :exists) "skip" "  ->")
                        (file-relative-name (plist-get e :source) (plist-get plan :root))
                        (plist-get e :title)
                        (if (plist-get e :unresolved)
                            (format "  [unresolved: %s]" (string-join (plist-get e :unresolved) ", "))
                          ""))))
      (insert "\nNothing has been written.  (cmacs-secondbrain-ingest-migrate DIR :apply t)"
              " applies it; :remove 'trash moves the originals to the trash.\n")
      (special-mode))
    (pop-to-buffer (current-buffer))))

(defun cmacs-secondbrain-ingest-migrate-from-json (dir options-json)
  "The D-Bus/MCP face: plan (default) or apply per OPTIONS-JSON.
Options: apply, include_archives, ai, remove (\"trash\").  Returns the
plan as JSON; when applied, also the job ids."
  (let* ((obj (or (cmacs-secondbrain-ingest-json-parse
                   (if (or (null options-json) (string-blank-p options-json)) "{}" options-json))
                  (error "options are not a JSON object")))
         (get (lambda (k) (cmacs-secondbrain-ingest-json-get obj k)))
         (dir (and dir (not (string-empty-p dir)) dir)))
    (if (not (funcall get "apply"))
        (cmacs-secondbrain-ingest-migrate-plan-json dir nil (funcall get "include_archives"))
      (let ((plan (cmacs-secondbrain-ingest-migrate
                   dir :apply t
                   :include-archives (funcall get "include_archives")
                   :ai (funcall get "ai")
                   :remove (and (equal (funcall get "remove") "trash") 'trash))))
        (json-serialize
         (list :root (plist-get plan :root)
               :count (plist-get plan :count)
               :jobs (vconcat (mapcar #'cmacs-secondbrain-ingest-job-id (plist-get plan :jobs)))
               :unresolved (vconcat (plist-get plan :unresolved))))))))

(provide 'cmacs-secondbrain-ingest-migrate)
;;; cmacs-secondbrain-ingest-migrate.el ends here
