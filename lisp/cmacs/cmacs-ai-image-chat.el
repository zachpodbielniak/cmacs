;;; cmacs-ai-image-chat.el --- image generation from the chat buffer  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Two ways to get an image out of a `cmacs-ai-chat' buffer:
;;
;; - `/image PROMPT' in the compose section generates one directly, with
;;   no model turn involved.
;;
;; - the `generate_image' tool, which lets the model itself decide to
;;   draw something mid-conversation.
;;
;; The tool is deliberately *not* named `ai_...'.  The MCP bridge hides
;; every tool matching "^ai_" from in-process chat buffers, to stop the
;; model calling itself recursively -- and an in-process chat buffer is
;; exactly where this one needs to be visible.
;;
;; Generated images are attached to the chat node, so the existing
;; end-of-turn preview in `cmacs-ai-chat' renders them with no extra
;; work here.

;;; Code:

(require 'cmacs-ai)
(require 'cmacs-ai-image)
(eval-when-compile (require 'cmacs-redact))

(declare-function cmacs-ai-chat--insert-heading "cmacs-ai-chat"
                  (buf label body &optional level))
(declare-function cmacs-ai-define-tool "cmacs-ai-call"
                  (name description params callback))
(declare-function cmacs-ai-image-parts "cmacs-ai-vision.c" (images))
(declare-function cmacs-ai-tools-image-file "cmacs-ai-tools" (path))
(declare-function cmacs-project-tools--root "cmacs-project-tools" ())
(declare-function cmacs-ai--register-tool "cmacs-ai-call" (executor spec))

(declare-function cmacs-ai-chat--history-end "cmacs-ai-chat" ())
(declare-function cmacs-ai-chat--seal-history "cmacs-ai-chat")
(declare-function cmacs-ai-image-cancel "cmacs-ai-image.c" (handle))
(defvar cmacs-ai-chat--allow-history-edit)
(defvar cmacs-ai-chat--compose-marker)

(defcustom cmacs-ai-chat-enable-image-tool t
  "Whether chat buffers offer the model a `generate_image' tool.
When enabled the model can produce images itself mid-conversation;
they are attached to the chat node and previewed inline."
  :type 'boolean
  :group 'cmacs-ai-image)

;;;; The tool -----------------------------------------------------------

(defun cmacs-ai-image-chat--parse-refs (raw)
  "Split RAW, a comma-separated reference list, into a reference list.
Each item is PATH or PATH::ROLE.

The list is a string rather than structured data because the MCP
bridge's schema translator rejects nested objects, so every tool
parameter has to be flat."
  (when (and raw (stringp raw) (not (string-empty-p raw)))
    (delq nil
          (mapcar (lambda (item)
                    (let* ((s (string-trim item))
                           (bits (split-string s "::" t)))
                      (cond
                       ((string-empty-p s) nil)
                       ((cdr bits) (cons (expand-file-name (car bits))
                                         (cadr bits)))
                       (t (expand-file-name s)))))
                  (split-string raw "," t)))))

;; Both `generate_image' tools, this file's and the registry's, send what
;; a model named to a remote service.
(defun cmacs-ai-image-chat--model-refs (raw)
  "Return RAW's reference list, as `cmacs-ai-image-chat--parse-refs' does.
RAW comes from a model, so each file has to be an image of the workspace
that it could have read: see `cmacs-ai-tools-image-file'.  Signals,
naming the file, when one is not; nothing is sent then."
  (require 'cmacs-ai-tools)
  (require 'cmacs-project-tools)
  (require 'cmacs-redact)
  (cmacs-redact-as-model
    (mapcar
     (lambda (ref)
       (let* ((path (if (consp ref) (car ref) ref))
              (file (or (cmacs-ai-tools-image-file path)
                        (error "reference not readable: %s" path))))
         ;; Size and type, by the bytes.
         (cmacs-ai-image-parts (list :file file))
         (if (consp ref) (cons file (cdr ref)) file)))
     (let ((default-directory (cmacs-project-tools--root)))
       (cmacs-ai-image-chat--parse-refs raw)))))

(defconst cmacs-ai-image-chat--providers '("gemini" "openai" "grok")
  "The providers a model may ask for by name.")

(defun cmacs-ai-image-chat--request (input-json)
  "Read INPUT-JSON, the arguments of a `generate_image' call.
Returns (PROMPT PROVIDER MODEL . OPTIONS), or signals what is wrong."
  (let* ((args (json-parse-string input-json :object-type 'alist))
         (text (lambda (key)
                 (let ((v (alist-get key args)))
                   (and (stringp v) (not (string-blank-p v)) v))))
         (prompt (funcall text 'prompt))
         (provider (funcall text 'provider))
         (refs (cmacs-ai-image-chat--model-refs (funcall text 'references)))
         (opts nil))
    (unless prompt
      (error "missing 'prompt'"))
    ;; Checked against a list and not just interned: it is the model's
    ;; word, and any provider at all can be named by a symbol.
    (unless (or (null provider)
                (member (downcase provider) cmacs-ai-image-chat--providers))
      (error "no image provider '%s' (one of: %s)" provider
             (string-join cmacs-ai-image-chat--providers ", ")))
    (dolist (pair '((aspect . :aspect) (size . :custom-size)
                    (quality . :quality)))
      (when-let* ((v (funcall text (car pair))))
        (setq opts (append opts (list (cdr pair) v)))))
    (when refs
      (setq opts (append opts (list :references refs))))
    (cons prompt
          (cons (and provider (intern (downcase provider)))
                (cons (funcall text 'model) opts)))))

(defun cmacs-ai-image-chat--place (images prompt buffer)
  "Put IMAGES of PROMPT in BUFFER; return how many.
In a chat that is the end of the conversation, not the compose area,
where the next message may be half typed."
  (with-current-buffer buffer
    (if (bound-and-true-p cmacs-ai-chat--compose-marker)
        (let ((inhibit-read-only t)
              (cmacs-ai-chat--allow-history-edit t))
          (prog1 (cmacs-ai-image--place
                  images prompt buffer
                  (copy-marker (cmacs-ai-chat--history-end)))
            (cmacs-ai-chat--seal-history)))
      (cmacs-ai-image--place images prompt buffer (copy-marker (point-max))))))

(defun cmacs-ai-image-chat--start (input-json buffer done)
  "Start the `generate_image' call with arguments INPUT-JSON for BUFFER.
DONE is called once, later, with (OK . TEXT), TEXT being what to tell
the model.  Returns a function that cancels it; signals when it cannot
be started.  See `cmacs-ai-chat--start-async-tool'."
  (pcase-let* ((`(,prompt ,provider ,model . ,opts)
                (cmacs-ai-image-chat--request input-json))
               (handle (cmacs-ai-image--client provider model)))
    (condition-case err
        (let ((job
               (cmacs-ai-image-generate-async
                handle prompt
                (lambda (payload)
                  (ignore-errors (cmacs-ai-client-free handle))
                  (funcall
                   done
                   (condition-case place-err
                       (let ((images (plist-get payload :images)))
                         (cond
                          ((plist-get payload :error)
                           (cons nil (format "generate_image failed: %s"
                                             (plist-get payload :error))))
                          ((null images)
                           (cons nil "generate_image: the provider returned no images"))
                          ((not (buffer-live-p buffer))
                           (cons nil "generate_image: the buffer is gone"))
                          (t
                           (let ((n (cmacs-ai-image-chat--place
                                     images prompt buffer)))
                             (cons (> n 0)
                                   (format "Generated and inserted %d image%s into the buffer."
                                           n (if (= n 1) "" "s")))))))
                     (error (cons nil (format "generate_image failed: %s"
                                              (error-message-string place-err)))))))
                opts)))
          (lambda () (ignore-errors (cmacs-ai-image-cancel job))))
      (error
       (ignore-errors (cmacs-ai-client-free handle))
       (signal (car err) (cdr err))))))

(defun cmacs-ai-image-chat--tool-callback (_name input-json _id)
  "Handle a `generate_image' call with arguments INPUT-JSON.
Returns a string for the model.  Emacs would stand still for as long as
the provider takes if this waited, so it does not: the image goes into
the buffer when it comes.  A chat does better, and has the model wait:
see the `cmacs-ai-chat-async' property below."
  (condition-case err
      (progn
        (cmacs-ai-image-chat--start
         input-json (current-buffer)
         (lambda (result) (message "%s" (cdr result))))
        "Started; the image will be inserted into the buffer when it is ready.")
    (error
     (format "generate_image failed: %s" (error-message-string err)))))

(put 'cmacs-ai-image-chat--tool-callback 'cmacs-ai-chat-async
     #'cmacs-ai-image-chat--start)

(defun cmacs-ai-image-chat-tool-spec ()
  "Return the `generate_image' tool spec.
Every parameter is a flat scalar; the MCP bridge rejects nested
objects, so the reference list is a comma-separated string."
  (cmacs-ai-define-tool
   "generate_image"
   (concat "Generate an image from a text prompt and insert it into the "
           "current buffer. Use this when the user asks for a picture, "
           "diagram, illustration or logo.")
   '(("prompt" "string" "What the image should depict." t)
     ("references" "string"
      "Optional comma-separated reference images to condition on, \
each PATH or PATH::ROLE, e.g. \"logo.png::style,cat.jpg::subject\". \
Files of the project only."
      nil)
     ("provider" "string" "gemini, openai or grok. Omit for the default."
      nil)
     ("model" "string" "Model id. Omit for the provider default." nil)
     ("aspect" "string" "Aspect ratio such as 16:9. Omit for square." nil)
     ("size" "string" "Pixel size such as 1024x1024 (OpenAI models)." nil)
     ("quality" "string" "low, medium, high, standard or hd." nil))
   #'cmacs-ai-image-chat--tool-callback))

;;;###autoload
(defun cmacs-ai-image-chat-register (executor)
  "Register `generate_image' on EXECUTOR.
Called from `cmacs-ai-chat''s executor setup; a no-op when
`cmacs-ai-chat-enable-image-tool' is nil or images are unavailable."
  (when (and executor
             cmacs-ai-chat-enable-image-tool
             (cmacs-ai-image--available-p)
             (fboundp 'cmacs-ai--register-tool))
    (condition-case err
        (cmacs-ai--register-tool executor (cmacs-ai-image-chat-tool-spec))
      (error
       (message "cmacs-ai-image: could not register generate_image: %S"
                err)))))

;;;; The /image shortcut -------------------------------------------------

;;;###autoload
(defun cmacs-ai-image-chat-slash-command (line)
  "Handle LINE when it is a `/image ...' compose-buffer command.
Returns non-nil when LINE was consumed, so the caller knows not to
send it to the model."
  (when (string-match "\\`[ \t]*/image[ \t]+\\(.+\\)\\'" line)
    (let ((prompt (string-trim (match-string 1 line))))
      (cmacs-ai-image--run prompt nil (current-buffer) (point-max-marker)
                           (cmacs-ai-image--default-done prompt))
      t)))

(with-eval-after-load 'cmacs-ai-chat
  (add-hook 'cmacs-ai-chat-slash-command-functions
            #'cmacs-ai-image-chat-slash-command))

(defvar cmacs-ai-chat-slash-command-functions)

(provide 'cmacs-ai-image-chat)
;;; cmacs-ai-image-chat.el ends here
