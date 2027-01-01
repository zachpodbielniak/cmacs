;;; cmacs-ai.el --- ai-glib AI subsystem for cmacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; User-facing entry point for the cmacs-ai subsystem.  Loads the
;; chat / agent / region / completion / voice submodules on demand
;; and surfaces the shared defcustoms.  The C bridge (cmacs/ai/) is
;; compiled in unconditionally when --with-cmacs-ai is enabled; this
;; file is loaded lazily via autoload entries in cmacs-loaddefs or
;; via `require'.

;;; Code:

(require 'subr-x)
(require 'cl-lib)

(defgroup cmacs-ai nil
  "ai-glib AI subsystem for cmacs."
  :group 'cmacs
  :prefix "cmacs-ai-")

;;;; Defcustoms ------------------------------------------------------

(defcustom cmacs-ai-openai-compatible-endpoints nil
  "Your own OpenAI-compatible HTTP servers, each a provider in its own right.

ai-glib has one `openai-compatible' provider, but a base URL is not a
setting you have one of: a vLLM box, a llama.cpp on the laptop and a
hosted gateway are three servers you want to reach in the same session.
Each entry here is a provider symbol, so it completes in
\[cmacs-ai-chat-with-provider], can be a brigade agent's model prefix
\(`my-vllm/qwen3\='), and can be `cmacs-ai-textops-provider'.

Each entry is (NAME . PLIST):

  :base-url         the API root.  An origin gets `/v1' appended; a URL
                    with a path IS the root.  Never `/chat/completions'.
  :model            default model id for this server
  :api-key          the token.  An empty string means \"send no
                    Authorization header\", which a local server wants
  :api-key-env      name of an environment variable holding the token,
                    read when :api-key is absent -- prefer this, since a
                    customize file is often in a git repository
  :image-model      for `cmacs-ai-image-*'
  :embedding-model  for `cmacs-ai-embed'

  (setq cmacs-ai-openai-compatible-endpoints
        \='((vllm     :base-url \"http://localhost:8000/v1\"
                    :model \"Qwen/Qwen3-32B\" :api-key \"\")
          (together :base-url \"https://api.together.xyz/v1\"
                    :model \"deepseek-ai/DeepSeek-V3\"
                    :api-key-env \"TOGETHER_API_KEY\")))

A name here shadows nothing: the plain `openai-compatible' provider is
still available and takes its URL from ai-glib's own configuration and
the OPENAI_COMPATIBLE_* environment."
  :type '(alist :key-type symbol
                :value-type (plist :key-type symbol :value-type string))
  :group 'cmacs-ai)

(defcustom cmacs-ai-acp-agents nil
  "Agents speaking the Agent Client Protocol, each a provider of its own.

ACP (agentclientprotocol.com) is one wire protocol many agents speak
over stdio, and ai-glib's `acp' provider drives any of them.  It has no
request that selects a model -- the agent's own configuration or its
command line does that -- so what tells two agents apart is the command
that starts them.  Each entry here names one command line and is a
provider symbol everywhere a name from
`cmacs-ai-openai-compatible-endpoints' is: it completes in
\[cmacs-ai-chat-with-provider], can be `cmacs-ai-harness-provider', and
can be a brigade agent's model prefix (`gemini-acp/default\=').

Each entry is (NAME . PLIST):

  :command           the agent's command line, as one string.  Split the
                     way a shell would but with no shell run, so quoting
                     works and `$VAR', pipes and redirections do not.
                     Without it the agent is whatever the AI_ACP_COMMAND
                     environment variable names.
  :skip-permissions  non-nil answers every permission request with
                     \"allow once\" and lets the agent write files
                     through the client.  Absent or nil, every request
                     is refused -- there is nobody at a prompt to ask.
  :client-fs         nil stops cmacs serving the agent's file reads (and,
                     with :skip-permissions, writes) at all.  Absent
                     means on; reads are confined to the working
                     directory either way.

  (setq cmacs-ai-acp-agents
        \='((gemini-acp :command \"gemini --experimental-acp\")
          (my-agent   :command \"my-agent acp --stdio\"
                      :skip-permissions t)))

The agent must already be signed in: ai-glib never runs ACP's
`authenticate'.  A name defined both here and in
`cmacs-ai-openai-compatible-endpoints' is the endpoint.

The plain `acp' provider is still available and runs AI_ACP_COMMAND.

An ACP turn cannot be steered (`cmacs-ai-harness-steer'): the protocol
accepts no input mid-turn but a cancel, so words sent while one is
running wait for the next turn."
  :type '(alist :key-type symbol
                :value-type (plist :key-type symbol :value-type sexp))
  :group 'cmacs-ai)

(defcustom cmacs-ai-codex-transport 'exec
  "How cmacs talks to the Codex CLI.

`exec'        `codex exec --json', one process per turn.  The default,
              and what every earlier cmacs did.  A running turn accepts
              no input.
`app-server'  `codex app-server', JSON-RPC over stdio.  Makes a running
              codex turn steerable -- see `cmacs-ai-harness-steer'.

`app-server' is opt-in for a reason worth knowing before you choose it:
ai-glib built that transport from Codex's published protocol source and
has run it only against a scripted stand-in, never a real codex.  Treat
it as unverified until it has worked for you.

Applies wherever cmacs builds a codex client through ai-glib -- a chat,
`cmacs-ai-call', the harness, an in-process brigade agent.  The
brigade's `codex' subprocess worker runs `codex exec' itself and is not
affected."
  :type '(choice (const :tag "codex exec (default)" exec)
                 (const :tag "codex app-server (steerable, unverified)"
                        app-server))
  :group 'cmacs-ai)

(defcustom cmacs-ai-default-provider 'claude
  "Default provider symbol used by `cmacs-ai-chat'.
One of: claude openai gemini grok ollama openai-compatible claude-code
opencode claude-tmux grok-build antigravity cursor codex-cli acp, or any
name you defined in `cmacs-ai-openai-compatible-endpoints' or
`cmacs-ai-acp-agents'.

`acp' is any agent speaking the Agent Client Protocol, started from the
AI_ACP_COMMAND environment variable; name the agents you use in
`cmacs-ai-acp-agents' instead and each becomes a provider of its own.

`grok' is xAI's HTTP API; `grok-build' is the agentic `grok' CLI.
Both default to grok-4.7.  grok-4.7-build-fast is CLI-only.

`antigravity' wraps Google's `agy' CLI, `cursor' wraps Cursor's
`cursor-agent' CLI, and `codex-cli' wraps OpenAI's `codex exec'.  All
are agentic CLIs like claude-code, so they ignore the tools argument and
need an MCP config instead -- see `cmacs-ai-client-cli-p'.

`openai-compatible' is any server speaking OpenAI's Chat Completions
protocol.  Point it somewhere with the OPENAI_COMPATIBLE_BASE_URL
environment, or name several servers at once in
`cmacs-ai-openai-compatible-endpoints' and use those names here."
  :type '(choice (const claude) (const openai) (const gemini)
                 (const grok) (const ollama) (const openai-compatible)
                 (const claude-code) (const opencode) (const claude-tmux)
                 (const grok-build) (const antigravity) (const cursor)
                 (const codex-cli) (const acp)
                 (symbol :tag "Named endpoint or ACP agent"))
  :group 'cmacs-ai)

(defcustom cmacs-ai-default-model nil
  "Default model string, or nil to use the provider default."
  :type '(choice (const :tag "Provider default" nil) string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-completion-provider 'claude-code
  "Provider used for inline FIM completion.
CLI providers (claude-code, opencode) are recommended -- they avoid
per-keystroke API costs."
  :type 'symbol
  :group 'cmacs-ai)

(defcustom cmacs-ai-system-prompt
  "You are an AI coding assistant embedded in cmacs (GNU Emacs with
GLib/GObject integration).  Respond in Org-mode-friendly markup: use
code fences with the right language, lists with - or 1., headings
with *.  Be concise -- prefer concrete code over hedging.

You may have cmacs tools available.  Only what is in your tool list
exists; never assume a tool described here was granted to you.

Subagents (agent_spawn / agent_status / agent_result):

- agent_spawn returns an id immediately and the agent keeps running.
  That is deliberate -- a spawn that blocked would hold this turn open
  for minutes.
- DO NOT POLL.  When the agent finishes, a message is delivered into
  this conversation automatically telling you so.  Calling agent_status
  in a loop, or waiting and checking again, burns turns and tells you
  nothing you were not about to be told.
- When that message arrives, call agent_result with the id to collect
  the work, then carry on.
- So: spawn, say what you spawned, and stop.  Do not narrate a wait.
- agent_status is for a direct question about a specific run (\"is a17
  still going?\"), not for a polling loop.

Editor tools act on the user's live editor -- a real session with real
buffers and unsaved work.  Read before you write, and do not save or
revert a buffer you were not asked to."
  "Default system prompt for new chat sessions.

Covers the shipped tool conventions, because the model cannot infer
them from a tool schema.  The no-polling rule is there for a reason
that costs real money: `agent_spawn' is asynchronous and the loopback
delivers a turn when the agent finishes, but a model that has not been
told so will sit in an `agent_status' loop until it gives up."
  :type 'string
  :group 'cmacs-ai)

(defcustom cmacs-ai-pre-prompt
  "Your output goes directly into an Emacs Org-mode buffer.  Respond
**ONLY** in pure Org markup -- NOT Markdown.  Rules:

- If you use section headings, start them at `***' (subsubsection)
  so they nest under the chat's `** assistant' heading.
- Code blocks: `#+BEGIN_SRC <lang> ... #+END_SRC' (NEVER ``` fences).
- Emphasis: `*bold*', `/italic/', `=verbatim=', `~code~'.
- Lists: lines starting with `- ' or `1. '.
- File links: `[[file:PATH]]' or `[[file:PATH][LABEL]]'.
- Tables: pipe-delimited rows `| col | col |' with a `|---|---|' rule.

Do NOT emit Markdown `#`, `##', triple-backtick fences, `**bold**`,
underscored italics, or any other non-Org syntax -- they render as
literal text in Org and look broken.

User's request follows."
  "Default per-turn pre-prompt prepended to every user message.
Sent invisibly: the chat buffer still shows only what the user typed.
Set to nil or the empty string to disable.  Per-buffer override via
\\='(setq-local cmacs-ai-pre-prompt \"...\")\\='."
  :type '(choice (const :tag "Disabled" nil) string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-user-label nil
  "Label rendered for user messages in chat buffer headings.
If nil, uses the value of the $USER environment variable, falling
back to the literal string \"user\" if unset.  Set to a specific
string (e.g. your name) to override."
  :type '(choice (const :tag "Default ($USER or \"user\")" nil)
                 string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-assistant-label-format "%s/%s"
  "Format string for assistant message headings.
Receives two arguments via `format': the ai-glib provider name
(e.g. \"Claude\") and the effective model (e.g. \"claude-sonnet-5\").
The default produces e.g. \"Claude/claude-sonnet-5\".  When the
model can't be determined (no client, provider has no default),
only the provider name is shown -- the format string is bypassed."
  :type 'string
  :group 'cmacs-ai)

(defcustom cmacs-ai-max-tokens 4096
  "Default max output tokens for chat completions."
  :type 'integer
  :group 'cmacs-ai)

(defcustom cmacs-ai-enabled-tools
  '(bash read write edit glob grep web_fetch)
  "Built-in ai-glib tools a model is given, and can run.
Per the project default the full set is enabled (full trust).

A tool left out is taken off every tool executor cmacs makes: chats,
harnesses, `cmacs-ai-call' and in-process agents.  `multi_edit' goes with
`edit', and `ls' with `glob' unless it is listed itself; a harness's
subagents (`task'), which would have the whole set, go with any of them.
`web_search' is not here: `cmacs-ai-search-provider' decides it.  A
command-line agent (claude-code and the like) runs tools of its own,
which this does not reach.

Per-buffer override via `(setq-local cmacs-ai-enabled-tools ...)'.  In a
chat that is already open, removing a tool takes effect at the next
message, and adding one needs a new chat; a harness reads it when its
session starts or is reset."
  :type '(repeat symbol)
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-enable-tools t
  "When non-nil, new chat buffers spawn a fresh tool-executor and
advertise ai-glib's built-in tools (bash, read, write, edit, glob,
grep, ls, web_fetch) to the model.  Per-buffer override via
\\='(setq-local cmacs-ai-chat-tool-executor nil)\\=' before the
first send.

When tool use is enabled, the chat loop drives execution
automatically: model emits tool_use blocks -> chat layer executes
each (showing both call and result in the buffer) -> model is
re-prompted with the results -> repeat until it stops.  Capped at
`cmacs-ai-chat-tool-loop-max-turns' to avoid runaway loops."
  :type 'boolean
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-tool-loop-max-turns 20
  "Hard cap on consecutive tool-use re-streams in a single chat turn.
Mirrors ai-glib's own AiToolExecutor turn cap.  When reached, the
chat layer renders a `tool-loop-aborted' heading and stops."
  :type 'integer
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-inline-images t
  "When non-nil, image links in assistant responses render inline.
After each assistant turn the chat layer previews image links in the
just-rendered text: local/file images via Org (synchronous), and
remote http/https images fetched ASYNCHRONOUSLY so Emacs never blocks
on the network.  Failures (non-image content, error status, undecodable
data) are ignored silently.  The model is asked to embed images as
bare Org links, e.g. =[[https://host/pic.png]]=."
  :type 'boolean
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-image-max-width 800
  "Maximum width in pixels for inline images in chat buffers.
The effective cap is the smaller of this and ~92% of the chat
window width."
  :type 'integer
  :group 'cmacs-ai)

;;;; web_search: which backend (if any) powers ai-glib's web_search
;;;; tool.  web_fetch is always available (an AiToolExecutor built-in);
;;;; web_search is registered on a chat buffer's executor only when a
;;;; provider is set -- which `cmacs-ai-chat--init' does from these
;;;; settings.  The query options (count, freshness, safesearch,
;;;; country, language, site, fetch_content) are then offered to the
;;;; model automatically via the tool schema.

;; `cmacs-ai-tools-set-search-provider' lives in cmacs-ai-tools.c.
(declare-function cmacs-ai-tools-set-search-provider "cmacs-ai-tools.c"
                  (executor provider &optional api-key endpoint))
(declare-function auth-source-search "auth-source" (&rest spec))
(declare-function url-host "url-parse" (cl-x))
(declare-function url-port-if-non-default "url-parse" (urlobj))

(defcustom cmacs-ai-search-provider 'auto
  "Backend for ai-glib's web_search tool in chat/agent buffers.

One of:
  `auto'        a libresearch server when one is configured -- an
                authinfo entry for the libresearch login,
                `cmacs-ai-libresearch-url' or LIBRESEARCH_URL (see
                `cmacs-ai-libresearch-configured-p') -- else ai-glib's
                choice: Brave or Bing when its API key is set, else
                the keyless DuckDuckGo backend (best-effort, no SLA).
  `libresearch' A libresearchd server -- self-hosted metasearch -- at
                `cmacs-ai-libresearch-url', with the token from
                `cmacs-ai-libresearch-token'.
  `brave'       Brave Search -- requires `cmacs-ai-search-api-key' or
                the BRAVE_API_KEY environment variable.
  `bing'        Bing Search -- requires `cmacs-ai-search-api-key' or
                the BING_API_KEY environment variable.
  `duckduckgo'  Keyless DuckDuckGo (best-effort, no SLA).
  nil           Disabled -- web_search is not advertised to the model.

A keyed provider with no key available logs a message and simply
leaves web_search unregistered (the rest of the tools still work).
Per-buffer override via `(setq-local cmacs-ai-search-provider ...)'
before the buffer's first send."
  :type '(choice (const :tag "Auto (libresearch/Brave/Bing from the environment, else DuckDuckGo)" auto)
                 (const :tag "libresearch server" libresearch)
                 (const :tag "Brave Search" brave)
                 (const :tag "Bing Search" bing)
                 (const :tag "DuckDuckGo (keyless)" duckduckgo)
                 (const :tag "Disabled" nil))
  :group 'cmacs-ai)

(defconst cmacs-ai-search-providers '(auto libresearch brave bing duckduckgo)
  "Every value `cmacs-ai-search-provider' takes, bar nil.
The one list the interactive choosers complete over.")

(defcustom cmacs-ai-search-api-key nil
  "API key for the keyed web_search backends (Brave/Bing).
When nil, the key is read from the BRAVE_API_KEY / BING_API_KEY
environment variable (matching how provider API keys are sourced).
Set a string here to override.  Ignored by the keyless DuckDuckGo
backend, and by `libresearch', whose token comes from
`cmacs-ai-libresearch-token' instead."
  :type '(choice (const :tag "Use environment variable" nil) string)
  :group 'cmacs-ai)

;;;; libresearch: a self-hosted metasearch server (libresearchd).  It
;;;; backs web_search when chosen above, and on its own the research
;;;; commands in cmacs-ai-research.el: cited answers, page fetches and
;;;; LQL queries.

(defcustom cmacs-ai-libresearch-url nil
  "Base URL of the libresearch server (libresearchd), or nil to find it.

Nil (the default) resolves the server with
`cmacs-ai-libresearch-endpoint', in this order:

  1. an auth-source entry whose login is \"libresearch\" -- a
     ~/.authinfo or ~/.authinfo.gpg line such as

       machine search.example.org port 443 login libresearch password TOKEN

     which names the server AND carries its token in one place
     (port 443 or \"https\" means https://; any other port, http://);
  2. the LIBRESEARCH_URL environment variable;
  3. http://127.0.0.1:8087, where libresearchd listens out of the box.

A string here wins over all of them.  Used by the `libresearch'
web_search backend, every `cmacs-ai-research' command and the
cmacs-libresearch client."
  :type '(choice (const :tag "Find it (authinfo, LIBRESEARCH_URL, localhost)" nil)
                 string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-libresearch-login "libresearch"
  "The auth-source login that marks the libresearch server's entry."
  :type 'string
  :group 'cmacs-ai)

(defconst cmacs-ai-libresearch-default-url "http://127.0.0.1:8087"
  "Where libresearchd listens out of the box.")

(defun cmacs-ai-libresearch--auth-entry ()
  "The auth-source entry for the libresearch login, or nil."
  (require 'auth-source)
  (car (auth-source-search :user cmacs-ai-libresearch-login :max 1)))

(defun cmacs-ai-libresearch--entry-url (entry)
  "The base URL an auth-source ENTRY names, or nil."
  (let ((host (plist-get entry :host))
        (port (plist-get entry :port)))
    (when (and (stringp host) (not (string-empty-p host)))
      (if (string-match-p "\\`[a-z]+://" host)
          host
        (let* ((port (if (numberp port) (number-to-string port) port))
               (https (member port '("443" "https"))))
          (concat (if https "https://" "http://") host
                  (if (and port (not (member port '("443" "https" "80" "http"))))
                      (concat ":" port)
                    "")))))))

(defun cmacs-ai-libresearch-endpoint ()
  "The libresearch server URL, resolved as `cmacs-ai-libresearch-url' says."
  (or (and (stringp cmacs-ai-libresearch-url)
           (not (string-empty-p cmacs-ai-libresearch-url))
           cmacs-ai-libresearch-url)
      (cmacs-ai-libresearch--entry-url (cmacs-ai-libresearch--auth-entry))
      (let ((env (getenv "LIBRESEARCH_URL")))
        (and env (not (string-empty-p env)) env))
      cmacs-ai-libresearch-default-url))

(defun cmacs-ai-libresearch-configured-p ()
  "Non-nil when a libresearch server is configured, not merely defaulted.
That is: `cmacs-ai-libresearch-url' set, an authinfo entry for the
libresearch login, or LIBRESEARCH_URL."
  (or (and (stringp cmacs-ai-libresearch-url)
           (not (string-empty-p cmacs-ai-libresearch-url)))
      (and (cmacs-ai-libresearch--auth-entry) t)
      (let ((env (getenv "LIBRESEARCH_URL")))
        (and env (not (string-empty-p env))))))

(defcustom cmacs-ai-libresearch-token-function #'cmacs-ai-libresearch-auth-source-token
  "Function of one argument, the server URL, returning its bearer token.
Nil from the function means \"send no token\", which is right for a
server without `api.tokens'.  The default looks the token up with
auth-source -- a ~/.authinfo.gpg line such as

  machine 127.0.0.1 port 8087 password TOKEN

-- and falls back to the LIBRESEARCH_TOKEN environment variable.  The
secret itself never belongs in a customize file."
  :type 'function
  :group 'cmacs-ai)

(defcustom cmacs-ai-libresearch-timeout nil
  "Seconds before a libresearch request other than research gives up.
Nil leaves it to ai-glib, which times out an idle connection after 30
seconds."
  :type '(choice (const :tag "ai-glib's default" nil) natnum)
  :group 'cmacs-ai)

(defcustom cmacs-ai-libresearch-research-timeout 900
  "Seconds before a libresearch research run gives up.
A run reads several pages and asks a model about them, so minutes are
normal; this is also how long a waiting MCP or brigade caller blocks."
  :type 'natnum
  :group 'cmacs-ai)

(defun cmacs-ai-libresearch-auth-source-token (url)
  "Return the libresearch bearer token for URL, or nil.
Looks first for the entry of the libresearch login whose server is
URL (see `cmacs-ai-libresearch-url'), then for any entry whose host is
URL's host (and port its port, when it has one), then falls back to
LIBRESEARCH_TOKEN."
  (require 'url-parse)
  (or (let* ((entry (cmacs-ai-libresearch--auth-entry))
             (secret (and entry
                          (equal (cmacs-ai-libresearch--entry-url entry) url)
                          (plist-get entry :secret))))
        (if (functionp secret) (funcall secret) secret))
      (let* ((parsed (url-generic-parse-url url))
             (host (url-host parsed))
             (port (url-port-if-non-default parsed)))
        (when (and host (not (string-empty-p host)))
          (require 'auth-source)
          (let* ((found (car (apply #'auth-source-search
                                    :host host :max 1
                                    (and port (list :port (number-to-string port))))))
                 (secret (plist-get found :secret)))
            (if (functionp secret) (funcall secret) secret))))
      (let ((env (getenv "LIBRESEARCH_TOKEN")))
        (and env (not (string-empty-p env)) env))))

(defun cmacs-ai-libresearch-token (&optional url)
  "Return the bearer token for the libresearch server at URL, or nil.
URL defaults to `cmacs-ai-libresearch-endpoint'."
  (let ((url (or url (cmacs-ai-libresearch-endpoint))))
    (and cmacs-ai-libresearch-token-function url
         (funcall cmacs-ai-libresearch-token-function url))))

(defun cmacs-ai-libresearch-options (&rest extra)
  "Connection plist for the libresearch primitives, with EXTRA appended.
Carries :endpoint and :token resolved by `cmacs-ai-libresearch-endpoint'
and `cmacs-ai-libresearch-token', and :timeout from
`cmacs-ai-libresearch-timeout' unless EXTRA sets its own."
  (let ((url (cmacs-ai-libresearch-endpoint)))
    (append extra
            (and url (not (string-empty-p url)) (list :endpoint url))
            (let ((tok (cmacs-ai-libresearch-token url)))
              (and tok (list :token tok)))
            (and cmacs-ai-libresearch-timeout
                 (not (plist-member extra :timeout))
                 (list :timeout cmacs-ai-libresearch-timeout)))))

(defun cmacs-ai-set-search-provider (executor provider &optional api-key)
  "Register web_search on EXECUTOR with backend PROVIDER.
The Lisp front door to `cmacs-ai-tools-set-search-provider': for
`libresearch' it supplies `cmacs-ai-libresearch-url' and the
auth-source token, which the C primitive cannot look up itself.
API-KEY, when given, wins over both the token and
`cmacs-ai-search-api-key'.  Returns t; signals as the primitive does."
  (unless (memq provider cmacs-ai-search-providers)
    (user-error "cmacs-ai: unknown web_search provider %S (one of %s)"
                provider (mapconcat #'symbol-name cmacs-ai-search-providers ", ")))
  ;; `auto' prefers a libresearch server you configured (authinfo,
  ;; `cmacs-ai-libresearch-url' or LIBRESEARCH_URL) over ai-glib's own
  ;; environment probe, which knows nothing about authinfo.
  (when (and (eq provider 'auto) (cmacs-ai-libresearch-configured-p))
    (setq provider 'libresearch))
  (if (eq provider 'libresearch)
      (let ((url (cmacs-ai-libresearch-endpoint)))
        (cmacs-ai-tools-set-search-provider
         executor provider
         (or api-key (cmacs-ai-libresearch-token url))
         url))
    (cmacs-ai-tools-set-search-provider
     executor provider (or api-key cmacs-ai-search-api-key))))

;;;; Errors a person can act on.
;;
;; ai-glib 0.13 tells four failures apart that used to arrive as one
;; string each: a usage limit, a rate limit, a lapsed login and an empty
;; balance.  The C side classifies (`cmacs-ai-error-classify') and hangs
;; the answer on the async error payload as :kind and :reset; this is the
;; one place that turns it into words, so a chat, the harness and the
;; brigade describe the same condition the same way.

(defun cmacs-ai-error-reset-string (reset &optional now)
  "Say when Unix time RESET is, as briefly as stays unambiguous.

Today is a clock time (\"14:30\"); any other day adds the weekday and
date, because \"resets 09:00\" read at 23:00 otherwise means tomorrow
and says today.  NOW is the current time, for tests."
  (let* ((now (or now (current-time)))
         (same-day (equal (format-time-string "%F" reset)
                          (format-time-string "%F" now))))
    (format-time-string (if same-day "%H:%M" "%H:%M on %a %-d %b") reset)))

(defun cmacs-ai-error-sentence (message &optional kind reset now)
  "A sentence for a failed request, for a person to read.

MESSAGE is the provider's text.  KIND is the :kind of an error payload
-- `session-limit', `rate-limited', `signed-out', `quota',
`session-not-found' or nil -- and
RESET its :reset, a Unix timestamp or nil.  NOW is the current time,
for tests.

A classified error leads with what happened and what will fix it, then
gives the provider's own words in parentheses: the plan name or the
login command is usually in those, and it is the part a person acts on.
An unclassified one is MESSAGE unchanged -- except a refused redirect,
which since ai-glib 0.13 is an error rather than something followed,
and nearly always means the configured URL is the wrong one."
  (let* ((message (or message ""))
         (when-str (and (numberp reset) (> reset 0)
                        (cmacs-ai-error-reset-string reset now)))
         (lead
          (pcase kind
            ('session-limit
             (if when-str
                 (format "Session limit reached; resets %s." when-str)
               "Session limit reached; the provider did not say when it \
resets."))
            ('rate-limited
             (if when-str
                 (format "Rate limited; try again after %s." when-str)
               "Rate limited; wait a little and try again."))
            ('signed-out
             "Not signed in, or the credentials were refused; sign in to \
the provider again.")
            ('quota
             "Out of quota or credit with this provider; nothing will \
succeed until the account is topped up or the plan changed.")
            ('session-not-found
             "The CLI no longer has this conversation, and nothing was \
sent; send it again to start a new one."))))
    (cond
     (lead
      (if (string-empty-p (string-trim message))
          lead
        (format "%s  (%s)" lead (string-trim message))))
     ((string-match-p "Redirect refused" message)
      (concat message
              "\n\nai-glib no longer follows a redirect that would carry \
your API key or request body to another address.  Set the provider's \
base URL to where the redirect points -- for an entry in \
`cmacs-ai-openai-compatible-endpoints' that is its :base-url; a common \
cause is http:// where the server wants https://, or a missing /v1."))
     (t message))))

(defun cmacs-ai-error-payload-sentence (payload)
  "The sentence for PAYLOAD, an (:error MESSAGE [:kind K :reset R]) list."
  (let ((rest (cddr payload)))
    (cmacs-ai-error-sentence (cadr payload)
                             (plist-get rest :kind)
                             (plist-get rest :reset))))

;;;; CLI accounts: which login a CLI agent runs under.

(defcustom cmacs-ai-cli-config-dirs nil
  "Config directory per CLI provider, to run it under another account.

An alist of (PROVIDER . DIRECTORY).  When cmacs builds a CLI client for
PROVIDER -- a chat, `cmacs-ai-call', the agent harness -- ai-glib points
the variables that CLI reads at DIRECTORY:

  claude-code, claude-tmux   CLAUDE_CONFIG_DIR
  codex-cli (or codex)       CODEX_HOME
  grok-build                 GROK_HOME
  opencode                   its XDG config/data/state roots

so two entries are two logins on one machine.  The directory is not
created: an empty one makes the CLI ask you to log in, which is the
remedy.  cursor and antigravity keep their login under $HOME, which no
variable moves; an entry for either, or for an HTTP provider, is a
`user-error' when the client is built rather than a silently ignored
setting.  PROVIDER is matched exactly first, then by the client's own
type name, so an entry also applies when a client is built from the
default provider."
  :type '(alist :key-type (symbol :tag "Provider")
                :value-type (directory :tag "Config directory"))
  :group 'cmacs-ai)

;;;; CLI turn suffix and cgroup (ai-glib 0.17.1 / 0.18.3)

(defcustom cmacs-ai-cli-turn-suffix nil
  "Text every CLI agent appends to each turn's prompt, or nil.

Every CLI provider (claude-code, opencode, claude-tmux, grok-build,
antigravity, cursor) ends a turn's prompt with an instruction to always
finish on a plain text answer, because a turn that ends on a tool call
leaves the caller with no text at all.  nil keeps that instruction
\(ai-glib's `AI_CLI_CLIENT_DEFAULT_TURN_SUFFIX'); an empty string sends
none; any other string replaces it verbatim -- start it with two
newlines to keep it apart from what you wrote.

Applied when a client is built (a chat, `cmacs-ai-call',
`cmacs-ai-prompt-sync', the agent harness).
`cmacs-ai-client-set-turn-suffix' and
`cmacs-ai-harness-set-turn-suffix' change one live session."
  :type '(choice (const :tag "ai-glib's default instruction" nil)
                 (const :tag "None" "")
                 (string :tag "This text"))
  :group 'cmacs-ai)

(defcustom cmacs-ai-cli-cgroup nil
  "Run each CLI agent in a cgroup v2 of its own, so a cancel ends all of it.

ai-glib already stops a cancelled CLI's process group and every
descendant it can see.  A job that called setsid() and was reparented
escapes both; it cannot leave a cgroup.  With a cgroup, cancelling a
turn (a chat's \\[cmacs-ai-chat-cancel-stream], the harness's
\\[cmacs-ai-harness-kill]) writes the group's cgroup.kill, and freeing
the client kills and removes the group.

  nil        no cgroup (the default: needs a delegated cgroup v2).
  `auto'     a child of this Emacs's own cgroup, read from
             /proc/self/cgroup.  Works under a systemd user session,
             where the user owns the cgroup Emacs runs in.
  DIRECTORY  a child of that cgroup v2 directory, which you own and in
             which no controllers are enabled.

The group is made when the client is built, named
cmacs-ai-PID-N.  Anything that does not work -- no cgroup v2, a
directory you cannot write, a group ai-glib refuses -- is a line in
*Messages* and the CLI runs as it would have without one: a turn is
never broken by this.  claude-tmux is skipped (its CLI is the tmux
server's child, out of any group of ours)."
  :type '(choice (const :tag "No cgroup" nil)
                 (const :tag "Child of Emacs's own cgroup" auto)
                 (directory :tag "Child of this cgroup"))
  :group 'cmacs-ai)

(defcustom cmacs-ai-cli-keep-process nil
  "Keep claude running between the turns of a conversation.

By default every turn of claude-code starts the program again, which
loads the conversation and every MCP server before the model hears a
word.  Kept, the next turn goes into the same process.  ai-glib starts a
new one whenever something it was started with has changed, a turn
failed or was cancelled, or none came for a while, so what a turn does
is the same.

  nil       a process for each turn (the default).
  t         keep it, for five minutes without a turn.
  SECONDS   keep it for that long without a turn.

Worth it where the wait for the first word is what you notice: the voice
loop, a quick back and forth.  The cost is a claude, and its MCP
servers, in memory meanwhile; and settings files claude reads when it
starts are read once.  Only claude-code can do it.  Applied when a
client is built."
  :type '(choice (const :tag "A process for each turn" nil)
                 (const :tag "Keep it for five minutes" t)
                 (natnum :tag "Keep it for this many seconds"))
  :group 'cmacs-ai)

;;;; cmacs MCP bridge: exposes cmacs's own MCP tool surface as
;;;; additional ai-glib tool callbacks on each chat buffer's executor.
;;;; The bridge is the INBOUND mirror of the outbound `ai_*' MCP tools
;;;; that let external agents drive cmacs.

(defcustom cmacs-ai-mcp-bridge-enable t
  "When non-nil, augment each new chat buffer's tool executor with
cmacs's MCP tool surface (buffer/file/project/eval/apropos/describe
by default; tweak via `cmacs-ai-mcp-bridge-allowlist').

The bridge is silently skipped if cmacs was built --without-cmacs-mcp."
  :type 'boolean
  :group 'cmacs-ai)

(defcustom cmacs-ai-mcp-bridge-allowlist
  '(;; eval gateway + introspection
    "^eval$" "^describe_function$" "^describe_variable$"
    "^apropos$" "^completions$"
    ;; buffer ops (read + safe edit primitives)
    "^list_buffers$" "^get_buffer_content$"
    "^set_buffer_content$" "^create_buffer$"
    "^edit_buffer$" "^replace_in_buffer$"
    "^search_buffer$" "^goto_line$"
    ;; window read-only
    "^list_windows$" "^list_frames$"
    ;; project surface (workspace-confined file ops)
    "^project_root$" "^project_read_file$"
    "^project_list_files$" "^project_find_files$"
    "^project_grep$"
    ;; process + debug read-only
    "^list_processes$" "^backtrace$" "^memory_info$"
    "^process_status$" "^recent_messages$"
    "^describe_mode$" "^list_hooks$"
    ;; gsurf embedded web browser (open/navigate/read page state)
    "^gsurf_")
  "PCRE patterns that select which cmacs MCP tools the bridge exposes.
A tool is exposed iff at least one regex matches its name AND no regex
in `cmacs-ai-mcp-bridge-denylist' matches.  Use PCRE syntax (the
bridge runs through GLib's GRegex) -- not Emacs's `\\\\`X\\\\\\='' form.

The default set is the safe \"editor-focused\" tier: read-only
introspection plus a few obvious safe-edit mutators (buffer/file/
project).  Extend to add e.g. shell access (\"^bacon_eval$\") or
GObject Introspection (\"^gi_\") -- see the cmacs-ai manual for the
full tier table."
  :type '(repeat string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-mcp-bridge-denylist nil
  "PCRE patterns for cmacs MCP tools to never expose via the bridge.
`^ai_' is always implicitly added by the C layer to prevent the
in-process AI from invoking itself recursively, so this defcustom
only needs to grow if you have additional tools you want to suppress."
  :type '(repeat string)
  :group 'cmacs-ai)

(defcustom cmacs-ai-mcp-bridge-readonly-only nil
  "When non-nil, the bridge only exposes MCP tools that carry the
`read-only' hint (`mcp_tool_set_read_only_hint').  Useful for a
\"safe\" chat buffer that can read state but never mutate it.

Per-buffer override: (setq-local cmacs-ai-mcp-bridge-readonly-only t)
before opening the chat."
  :type 'boolean
  :group 'cmacs-ai)

(defcustom cmacs-ai-tool-confirm nil
  "If non-nil, prompt before each tool call.
A function is called as (FN TOOL-NAME ARGS), ARGS being the arguments as
JSON text; return nil to abort.
The symbol \\='destructive prompts only for bash/write/edit, for a
subagent, and for every other tool that does not say it changes nothing
\(the MCP read-only hint).

This covers the tools cmacs runs for a model.  A command-line agent runs
tools of its own: see `cmacs-ai-cli-skip-permissions'.

A chat or a harness asks and waits.  Where nobody can be asked -- an
agent in the background, `cmacs-ai-call', batch -- the call is refused
and the model is told so; a function is still called there, but one that
prompts is a refusal too."
  :type '(choice (const :tag "Never prompt" nil)
                 (const :tag "Destructive only" destructive)
                 function)
  :group 'cmacs-ai)

;; The gate behind `cmacs-ai-tool-confirm'.  C asks `cmacs-ai--tool-verdict'
;; before every call it runs, and can prompt only when a command is
;; running.  A chat's or a harness's calls come up inside a GLib callback,
;; where a prompt would wedge Emacs, so those two ask first, from a timer,
;; through `cmacs-ai--tool-ask'.

(defvar cmacs-ai--tool-approved nil
  "Id of the tool call the user has just approved, around running it.")

(defconst cmacs-ai--tools-that-only-look
  '("read" "glob" "grep" "ls" "web_fetch" "web_search" "todo_write" "skill"
    "agent_status" "agent_result" "agent_wait")
  "Built-in tools `destructive' does not ask about.")

(defun cmacs-ai--tool-changes-things-p (name)
  "Whether the tool NAME may do more than look."
  (cond ((member name '("bash" "write" "edit" "multi_edit" "task")) t)
        ((member name cmacs-ai--tools-that-only-look) nil)
        ((fboundp 'cmacs-ai-tools-mcp-read-only-p)
         (not (cmacs-ai-tools-mcp-read-only-p name)))
        (t t)))

(defun cmacs-ai--tool-verdict (name json id may-ask)
  "Whether the model's call of the tool NAME with arguments JSON may run.
Return t, or a string for the model saying why not.  ID is the call's.
MAY-ASK non-nil means the user can be prompted here."
  (let ((how cmacs-ai-tool-confirm))
    (cond
     ((null how) t)
     ((and cmacs-ai--tool-approved (equal id cmacs-ai--tool-approved)) t)
     ((and (eq how 'destructive) (not (cmacs-ai--tool-changes-things-p name)))
      t)
     ((and (not (eq how 'destructive)) (functionp how))
      (condition-case err
          (if (let ((inhibit-interaction (or inhibit-interaction
                                             (not may-ask))))
                (funcall how name json))
              t
            "Not run: the user's rules refused this call")
        ((error quit)
         (format "Not run: the user could not be asked about it (%s)"
                 (error-message-string err)))))
     ((not may-ask)
      (message "cmacs-ai: %s refused: `cmacs-ai-tool-confirm' wants to ask, \
and nobody can be asked there" name)
      "Not run: this call needs the user's approval, and the user cannot \
be asked from here.  Do not try it again; say what you wanted to do")
     ((condition-case nil
          (y-or-n-p
           (format "The model wants to run %s%s: %s  Allow it? " name
                   (if (equal name "task")
                       " (a subagent, whose own calls are not asked about)"
                     "")
                   (truncate-string-to-width json 300 nil nil "...")))
        ((error quit) nil))
      t)
     (t "Not run: the user refused this call"))))

(defun cmacs-ai--tool-ask (name json id callback)
  "Call CALLBACK with the verdict on a tool call, now or once it is known.
NAME, JSON and ID are as in `cmacs-ai--tool-verdict', and the options are
the current buffer's.  Returns nil when CALLBACK has been called, else a
function that calls the question off, answering it itself."
  (if (or noninteractive
          (null cmacs-ai-tool-confirm)
          (and (eq cmacs-ai-tool-confirm 'destructive)
               (not (cmacs-ai--tool-changes-things-p name))))
      (progn (funcall callback (cmacs-ai--tool-verdict name json id nil)) nil)
    (let ((timer (timer-create)))
      (timer-set-function timer #'cmacs-ai--tool-ask-now
                          (list timer (current-buffer) name json id callback))
      (timer-set-time timer (current-time))
      (timer-activate timer)
      (lambda ()
        (when (memq timer timer-list)
          (cancel-timer timer)
          (funcall callback "Not run: cancelled by the user"))))))

(defun cmacs-ai--tool-ask-now (timer buffer name json id callback)
  "The part of `cmacs-ai--tool-ask' that can prompt, in BUFFER.
TIMER is what called it; NAME, JSON, ID and CALLBACK are its arguments."
  (cond
   ((not (buffer-live-p buffer))
    (funcall callback "Not run: the conversation was closed"))
   ;; In the middle of another question: wait for the end of that.
   ((or (active-minibuffer-window) executing-kbd-macro)
    (timer-set-time timer (time-add nil 0.3))
    (timer-activate timer))
   (t (funcall callback
               (with-current-buffer buffer
                 (cmacs-ai--tool-verdict name json id t))))))

(defcustom cmacs-ai-chat-dir
  (expand-file-name "cmacs-ai/"
                    (or (getenv "XDG_DATA_HOME")
                        (expand-file-name "~/.local/share/")))
  "Directory where chat buffers are archived.
Each chat is saved here as an Org file (see
`cmacs-ai-chat-save-name-format').  This is also the pool that
`cmacs-ai-resume-chat' lists: re-opening a saved chat rebuilds its
ai-glib session so the conversation continues with full context."
  :type 'directory
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-autosave t
  "When non-nil, chat buffers are archived automatically.
Saves fire right after the user sends a message, after each
assistant response completes, and when the chat buffer is killed --
so a conversation survives a crash, cancel, or accidental close.
The archive excludes the editable `* Compose' region.  Disabling
this leaves only the manual `\\<cmacs-ai-chat-mode-map>\\[cmacs-ai-chat-save]'
command, which always writes regardless of this setting.  See
`cmacs-ai-chat-dir' and `cmacs-ai-chat-save-name-format'."
  :type 'boolean
  :group 'cmacs-ai)

(defcustom cmacs-ai-chat-save-name-format "%y%m%d-%H%M%S-<provider>.org"
  "File-name template for archived chats under `cmacs-ai-chat-dir'.
Passed through `format-time-string' (resolved against the chat's
creation time), after which the literal token `<provider>' is
replaced with the buffer's provider name.  The default yields e.g.
`260605-142345-claude.org'.  Mirrors libreclaw's
`cmacs-libreclaw-save-conversations-name-format'."
  :type 'string
  :group 'cmacs-ai)

(defcustom cmacs-ai-config-file
  (expand-file-name "ai-glib/config.yaml"
                    (or (getenv "XDG_CONFIG_HOME")
                        (expand-file-name "~/.config")))
  "Optional YAML config file for ai-glib (API keys, base URLs, ...).
Honored by ai-glib's AiConfig singleton; this defcustom is only
informational and is not auto-loaded -- ai-glib reads it directly."
  :type 'file
  :group 'cmacs-ai)

;;;; Provider helpers -----------------------------------------------

(declare-function cmacs-ai-supported-p "cmacs-ai-defuns.c" ())
(declare-function cmacs-ai-providers "cmacs-ai-defuns.c" ())
(declare-function cmacs-ai-config-default-provider
                  "cmacs-ai-defuns.c" ())
(declare-function cmacs-ai-client-new "cmacs-ai-client.c" (provider &optional model))
(declare-function cmacs-ai-client-free "cmacs-ai-client.c" (handle))
(declare-function cmacs-ai-client-set-model "cmacs-ai-client.c" (handle model))
(declare-function cmacs-ai-client-set-system-prompt
                  "cmacs-ai-client.c" (handle prompt))
(declare-function cmacs-ai-client-set-max-tokens
                  "cmacs-ai-client.c" (handle n))
(declare-function cmacs-ai-session-new "cmacs-ai-session.c" (client-handle))
(declare-function cmacs-ai-session-free "cmacs-ai-session.c" (handle))
(declare-function cmacs-ai-session-clear "cmacs-ai-session.c" (handle))
(declare-function cmacs-ai-session-append-message
                  "cmacs-ai-session.c" (handle role text))
(declare-function cmacs-ai-session-message-count
                  "cmacs-ai-session.c" (handle))
(declare-function cmacs-ai-chat-resume "cmacs-ai-chat" (file))
(declare-function cmacs-ai-chat-stream
                  "cmacs-ai-stream.c" (session prompt callback))
(declare-function cmacs-ai-chat-cancel "cmacs-ai-stream.c" (session))
(declare-function cmacs-ai-prompt-sync
                  "cmacs-ai-stream.c"
                  (prompt &optional provider system model))
(declare-function cmacs-ai-list-models
                  "cmacs-ai-stream.c" (&optional provider))

(defun cmacs-ai--available-p ()
  "Return non-nil when the cmacs-ai C subsystem is linked in."
  (and (fboundp 'cmacs-ai-supported-p) (cmacs-ai-supported-p)))

(defun cmacs-ai--ensure ()
  "Signal a user-error if cmacs-ai is unavailable."
  (unless (cmacs-ai--available-p)
    (user-error "cmacs-ai not built; reconfigure with --with-cmacs-ai")))

;;;; High-level helpers ----------------------------------------------

(defun cmacs-ai-make-session (&optional provider model system-prompt)
  "Create a new (client, session) pair and return (CLIENT . SESSION).
PROVIDER defaults to `cmacs-ai-default-provider'.  MODEL defaults to
`cmacs-ai-default-model'.  SYSTEM-PROMPT defaults to
`cmacs-ai-system-prompt'.  Caller is responsible for freeing both
handles (use `cmacs-ai-free-session')."
  (cmacs-ai--ensure)
  (let* ((p (or provider cmacs-ai-default-provider))
         (m (or model cmacs-ai-default-model))
         (sys (or system-prompt cmacs-ai-system-prompt))
         (client (cmacs-ai-client-new p m))
         (session (cmacs-ai-session-new client)))
    (when (and sys (not (string-empty-p sys)))
      (cmacs-ai-client-set-system-prompt client sys))
    (cmacs-ai-client-set-max-tokens client cmacs-ai-max-tokens)
    (cons client session)))

(defun cmacs-ai-unusable-answer (text stop)
  "Say why TEXT cannot stand in for the text it was asked to replace.
STOP is why the model stopped, a symbol as in the `:stop' of a stream's
`:end'.  Returns nil when TEXT is a whole answer."
  (cond ((eq stop 'max-tokens)
         "the answer was cut off at the token limit (`cmacs-ai-max-tokens')")
        ((eq stop 'content-filter) "the provider withheld part of the answer")
        ((eq stop 'error) "the answer ended in an error")
        ((string-blank-p (or text "")) "the model sent no text")))

(defun cmacs-ai-free-session (pair)
  "Free a (CLIENT . SESSION) pair previously made by `cmacs-ai-make-session'."
  (when pair
    (when (cdr pair) (cmacs-ai-session-free (cdr pair)))
    (when (car pair) (cmacs-ai-client-free  (car pair)))))

;;;; Loaders ---------------------------------------------------------

(defvar cmacs-ai--submodules
  '(cmacs-ai-chat cmacs-ai-region cmacs-ai-send cmacs-ai-commit
    cmacs-ai-completion cmacs-ai-org-block cmacs-ai-agent
    cmacs-ai-voice
    ;; The universal menu: targets, actions, the three text operations
    ;; and the result window.  cmacs-ai-context-menu is the shim for the
    ;; region-only menu these replaced.
    cmacs-ai-target cmacs-ai-targets cmacs-ai-output cmacs-ai-textops
    cmacs-ai-actions cmacs-ai-mail cmacs-ai-git cmacs-ai-errors
    cmacs-ai-term cmacs-ai-notes cmacs-ai-menu cmacs-ai-context-menu
    cmacs-ai-image cmacs-ai-image-block cmacs-ai-image-chat
    cmacs-ai-image-menu
    ;; The second brain: /ingest, C-c C-b, and the menu action.
    cmacs-ai-ingest)
  "Submodules that ship with cmacs-ai.")

(defun cmacs-ai-load-all ()
  "Force-load all cmacs-ai submodules.
Called by `M-x cmacs-ai-chat' on first use; manual users typically
require only what they need."
  (interactive)
  (dolist (m cmacs-ai--submodules)
    (require m nil 'noerror)))

;;;###autoload
(defun cmacs-ai-list-providers ()
  "Display the supported cmacs-ai providers in a buffer.
Shows each provider symbol, whether ai-glib sees an API key for
it, and which one is the configured default (from ai-glib's
AiConfig singleton + the `cmacs-ai-default-provider' defcustom)."
  (interactive)
  (cmacs-ai--ensure)
  (let ((buf (get-buffer-create "*cmacs-ai providers*"))
        (cfg-default (cmacs-ai-config-default-provider))
        (envs '((claude       . ("ANTHROPIC_API_KEY" "CLAUDE_API_KEY"))
                (openai       . ("OPENAI_API_KEY"))
                (gemini       . ("GEMINI_API_KEY"))
                (grok         . ("XAI_API_KEY" "GROK_API_KEY"))
                (ollama       . ("OLLAMA_HOST"))
                (claude-code  . ("CLAUDE_CODE_PATH"))
                (opencode     . ("OPENCODE_PATH"))
                (claude-tmux  . ("CLAUDE_CODE_PATH"))
                (grok-build   . ("GROK_PATH"))
                (codex-cli    . ("CODEX_PATH"))
                (acp          . ("AI_ACP_COMMAND"))
                (openai-compatible . ("OPENAI_COMPATIBLE_BASE_URL"
                                      "OPENAI_COMPATIBLE_API_KEY")))))
    (with-current-buffer buf
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert "cmacs-ai providers\n")
        (insert "==================\n\n")
        (insert (format "Elisp defcustom default : %s\n"
                        cmacs-ai-default-provider))
        (insert (format "ai-glib config default  : %s\n\n" cfg-default))
        (insert
         (format "%-14s %-9s %-7s %s\n" "PROVIDER" "DEFAULT?" "KEY?" "ENV VARS"))
        (insert (make-string 70 ?-)) (insert "\n")
        (dolist (p (cmacs-ai-providers))
          (let* ((vars (cdr (assq p envs)))
                 (have (cl-some (lambda (v) (and (getenv v) v)) vars))
                 (def-marks
                  (concat (if (eq p cmacs-ai-default-provider) "E" " ")
                          (if (eq p cfg-default) "C" " "))))
            (insert (format "%-14s %-9s %-7s %s\n"
                            p def-marks
                            (if have "yes" "no")
                            (mapconcat #'identity vars " "))))))
      (special-mode)
      (goto-char (point-min)))
    (pop-to-buffer buf)))

;;;###autoload
(defun cmacs-ai-show-default-provider ()
  "Echo the configured default provider and key status."
  (interactive)
  (cmacs-ai--ensure)
  (message "cmacs-ai default: elisp=%s  ai-glib-config=%s"
           cmacs-ai-default-provider
           (cmacs-ai-config-default-provider)))

(defun cmacs-ai--read-provider (&optional prompt)
  "Read a provider symbol with tab-completion.
Default is `cmacs-ai-default-provider'."
  (intern (completing-read
           (or prompt "Provider: ")
           (mapcar #'symbol-name (cmacs-ai-providers))
           nil t nil nil
           (symbol-name cmacs-ai-default-provider))))

;;;###autoload
(defun cmacs-ai-chat (&optional provider model)
  "Open a new cmacs-ai chat buffer with PROVIDER.
With no PROVIDER (the default M-x form), uses
`cmacs-ai-default-provider'.  With a prefix arg, prompts for a
provider.  Call from Lisp with an explicit PROVIDER symbol to skip
the prompt."
  (interactive
   (when current-prefix-arg
     (let ((p (cmacs-ai--read-provider)))
       (list p (cmacs-ai--read-model p)))))
  (require 'cmacs-ai-chat)
  (cmacs-ai-chat-open provider model))

;;;###autoload
(defun cmacs-ai-chat-with-provider (provider &optional model)
  "Open a new cmacs-ai chat buffer, prompting for PROVIDER then MODEL.

The model prompt completes on what the provider actually offers -- for
the CLI providers that is haiku, sonnet, opus and fable -- and an empty
answer takes the provider's default."
  (interactive
   (let ((p (cmacs-ai--read-provider "Chat with provider: ")))
     (list p (cmacs-ai--read-model p))))
  (require 'cmacs-ai-chat)
  (cmacs-ai-chat-open provider model))

(declare-function cmacs-ai-chat-open "cmacs-ai-chat")
(defvar cmacs-ai-chat-directories)

(defcustom cmacs-ai-read-model-timeout 8
  "Seconds to wait for a provider's model list before giving up.

The list is a convenience, and a provider that is slow to answer must
not hold up opening a chat -- the prompt falls back to free text."
  :type 'number
  :group 'cmacs-ai)

(defun cmacs-ai--models-for (provider)
  "Models PROVIDER offers, or nil.

Errors are swallowed on purpose: a provider with no key, no daemon
running or no network still has to be selectable, just without
completion."
  (condition-case nil
      (with-timeout (cmacs-ai-read-model-timeout nil)
        (cmacs-ai-list-models provider))
    (error nil)))

(defun cmacs-ai--read-model (provider &optional prompt)
  "Read a model for PROVIDER, completing on the ones it offers.

Not `require-match': every provider ships new model names between cmacs
releases, and a closed list would make the newest model the one thing
this prompt cannot express.  An empty answer means the provider's own
default."
  (let* ((models (cmacs-ai--models-for provider))
         (answer (completing-read
                  (or prompt (format "Model for %s (empty = default): "
                                     provider))
                  models nil nil)))
    (unless (string-empty-p (string-trim answer))
      (string-trim answer))))

(defun cmacs-ai--chat-directory-table ()
  "Completion table offering the saved roots and the filesystem.

`completion-table-in-turn' tries the saved list first and falls through
to ordinary file-name completion, so the directories you use are right
there without having to remember them, and anywhere else is still one
TAB away -- the same feel as \\[find-file], for directories."
  (let ((known (mapcar (lambda (d)
                         (file-name-as-directory (abbreviate-file-name d)))
                       (and (boundp 'cmacs-ai-chat-directories)
                            cmacs-ai-chat-directories))))
    (lambda (string pred action)
      (if (eq action 'metadata)
          ;; Tell the completion UI these are files, so vertico and
          ;; friends render and sort them as paths.
          '(metadata (category . file))
        (complete-with-action
         action
         (append known
                 ;; Directories under whatever has been typed so far.
                 (let* ((dir (or (file-name-directory string) ""))
                        (expanded (expand-file-name dir)))
                   (when (file-directory-p expanded)
                     (condition-case nil
                         (mapcar (lambda (f) (concat dir f))
                                 (seq-filter
                                  (lambda (f)
                                    (and (string-suffix-p "/" f)
                                         (not (member f '("./" "../")))))
                                  (file-name-all-completions
                                   (file-name-nondirectory string) expanded)))
                       (error nil)))))
         string pred)))))

(defun cmacs-ai--read-chat-directory (&optional prompt)
  "Read a directory to run a chat in."
  (let ((answer (completing-read
                 (or prompt "Run agent in directory: ")
                 (cmacs-ai--chat-directory-table)
                 nil nil nil 'cmacs-ai--chat-directory-history
                 (abbreviate-file-name default-directory))))
    (setq answer (expand-file-name (string-trim answer)))
    (if (file-directory-p answer)
        (file-name-as-directory answer)
      ;; Typed something that is not a directory: ask again with the real
      ;; directory reader rather than starting an agent nowhere.
      (read-directory-name "Run agent in directory: " nil nil t))))

(defvar cmacs-ai--chat-directory-history nil
  "Minibuffer history for the chat-directory prompt.")

;;;###autoload
(defun cmacs-ai-chat-with-provider-in-directory (provider directory
                                                         &optional model)
  "Open a chat on PROVIDER running in DIRECTORY.

The point of this over `cmacs-ai-chat-with-provider' is the CLI
providers.  A command-line agent finds its project by where its process
starts -- CLAUDE.md, the .claude directory, a project MCP config and the
repository itself are all resolved from there -- so an agent started in
~/Documents/gnuisaince is a different agent from the same binary started
anywhere else.

The buffer's `default-directory' follows too, so the filesystem and
project tools resolve against the same tree."
  (interactive
   (let ((p (cmacs-ai--read-provider "Chat with provider: ")))
     (list p (cmacs-ai--read-chat-directory) (cmacs-ai--read-model p))))
  (require 'cmacs-ai-chat)
  (cmacs-ai-chat-open provider model directory))

;;;###autoload
(defun cmacs-ai-chat-here (&optional provider model)
  "Open a chat running in the current buffer's directory.

The common case of `cmacs-ai-chat-with-provider-in-directory': you are
already in the project you want the agent to work on."
  (interactive
   (when current-prefix-arg
     (let ((p (cmacs-ai--read-provider)))
       (list p (cmacs-ai--read-model p)))))
  (require 'cmacs-ai-chat)
  (cmacs-ai-chat-open provider model default-directory))

;;;###autoload
(defun cmacs-ai-resume-chat ()
  "Resume an archived cmacs-ai chat from `cmacs-ai-chat-dir'.
Prompts for one of the saved Org files (newest first), reopens its
transcript, and rebuilds the ai-glib session so the conversation
continues with full prior context.  Further turns append to the
same file."
  (interactive)
  (require 'cmacs-ai-chat)
  (call-interactively #'cmacs-ai-chat-resume))

(defun cmacs-ai--configure-executor (executor)
  "Give EXECUTOR cmacs's MCP tool surface and the configured web search.

The half of tool setup that `cmacs-ai-chat' and `cmacs-ai-harness' do
identically.  Both are interactive buffers reading the same three
`cmacs-ai-mcp-bridge-*' knobs, so a second copy would be a second place
to forget one.

Deliberately not used by `cmacs-ai-call', which registers the bridge
with no allowlist at all: routing it through here would quietly narrow
a one-shot call's tool surface to the editor tier.

Each step is guarded on its own: a build --without-cmacs-mcp has no
bridge, and a search backend that cannot start should cost web_search
and not the whole executor.  Returns EXECUTOR."
  (when executor
    (when (and cmacs-ai-mcp-bridge-enable
               (fboundp 'cmacs-ai-tools-register-mcp-bridge))
      (condition-case err
          (cmacs-ai-tools-register-mcp-bridge
           executor
           cmacs-ai-mcp-bridge-allowlist
           cmacs-ai-mcp-bridge-denylist
           cmacs-ai-mcp-bridge-readonly-only)
        (error
         (message "cmacs-ai: MCP bridge unavailable: %S" err))))
    (when (and cmacs-ai-search-provider
               (fboundp 'cmacs-ai-tools-set-search-provider))
      (condition-case err
          (cmacs-ai-set-search-provider executor cmacs-ai-search-provider)
        (error
         (message "cmacs-ai: web_search unavailable: %S" err)))))
  executor)

(provide 'cmacs-ai)
;;; cmacs-ai.el ends here
