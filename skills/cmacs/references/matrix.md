# Matrix: the lattice client

`M-x cmacs-lattice`, a native Matrix client over the lattice daemon. Summarises `doc_org/cmacs/lattice.org`.

## Hard rules

- **Never send, react, edit, delete, join or leave for the user unless they asked for that message in that room.** There is deliberately no MCP tool, D-Bus method or `emacsctl` verb for it.
- **The buffers hold other people's decrypted messages.** Do not read `*lattice*` or `*lattice: ROOM*` buffers unasked. They are in `cmacs-ai-view-exclude-modes`.
- **Never answer the question about unverified sessions, a passphrase prompt, a verification's emoji or the lock's PIN, never read the recovery key buffer, and never join, answer or record a call.** All of it is the user's.
- **Never link liblattice or matrix-glib into Emacs** (SQLCipher against the plain SQLite). Never open lattice's store.

## Facts

- `deps/lattice` is built and installed with cmacs; `cmacs-lattice-program` names another. The daemon has the accounts, keys and notifications; `lattice daemon status` says whether it runs.
- Configure flag `--with-cmacs-lattice`, needs `--with-cmacs-glib`; `IS-CMACS-LATTICE`.
- Commands: `cmacs-lattice`, `cmacs-lattice-find-room`, `cmacs-lattice-sign-in`, `cmacs-lattice-switch-account`, `cmacs-lattice-join`, `cmacs-lattice-direct`, `cmacs-lattice-disconnect`.
- Keys in a room: `C-c C-c` (`ZZ`) sends, `C-c C-k` (`ZQ`) clears, **`RET` never sends**. Files are chips in the text (`C-c C-a`, clipboard `C-c C-y`, drag and drop) and go with it. Under Evil both buffers are in normal state; on a message `r` `c` `D` `R` reply, edit, delete, react. Doom: everything on `SPC m`, bound with `cmacs-evil-localleader`.
- `cmacs-lattice-share` puts Dired's marked files, the region or the buffer's file into a message; the user sends it.
- Options: `cmacs-lattice-socket`, `cmacs-lattice-start-daemon`, `cmacs-lattice-show-rooms`, `cmacs-lattice-show-images`, `cmacs-lattice-image-width`, `cmacs-lattice-send-typing`.
- Hooks: `cmacs-lattice-changed-functions` (`connection`, `accounts`, `rooms`), `cmacs-lattice-event-functions` (each daemon event). Both run inside a GLib callback: no prompts, nothing slow.
- `(cmacs-lattice-request METHOD PLIST CALLBACK)` asks the daemon anything; it never waits. Protocol: `docs/architecture/daemon.org` in lattice.
- Menus: `cmacs-lattice-menu-chat` (`C-c ?`), `cmacs-lattice-menu-rooms` (`?`); under Doom the same table on `SPC m`.
- More commands: `cmacs-lattice-security`, `cmacs-lattice-verifications`, `cmacs-lattice-search`, `cmacs-lattice-search-all`, `cmacs-lattice-query` (LQL), `cmacs-lattice-pinned`, `cmacs-lattice-threads`, `cmacs-lattice-directory`, `cmacs-lattice-room-info`, `cmacs-lattice-spaces`, `cmacs-lattice-create-room`, `cmacs-lattice-room-export`, `cmacs-lattice-settings`, `cmacs-lattice-call`, `cmacs-lattice-answer`, `cmacs-lattice-scheduled`, `cmacs-lattice-lock`.
- More options: `cmacs-lattice-lock-after`, `cmacs-lattice-translate-to`, `cmacs-lattice-jump-limit`, `cmacs-lattice-call-width`, `cmacs-lattice-call-rate`.
- Also: `cmacs-lattice-dashboard`, `cmacs-lattice-room-widgets`, `cmacs-lattice-preferences`, `cmacs-lattice-plugins`, `cmacs-lattice-smart-folder` (`-new`, `-edit`, `-watch`, `-delete`), `cmacs-lattice-saved-queries`, `cmacs-lattice-rooms-move`, `cmacs-lattice-rooms-space`, `cmacs-lattice-mark-all-read`, `cmacs-lattice-packs`, `cmacs-lattice-polls`, `cmacs-lattice-game-open` (RET on a game), AI commands `cmacs-lattice-ai-*`.
- Since lattice 0.75 (`cmacs-lattice-more.el`): `cmacs-lattice-emoji-add` / `-remove` / `-share` / `-clean-up`, `cmacs-lattice-held` (`-send`, `-discard`: messages an earlier run did not send), `cmacs-lattice-room-address`, `cmacs-lattice-room-listed`, `cmacs-lattice-room-mute-here`, `cmacs-lattice-space-mute-here`, `cmacs-lattice-room-hide-media` (this device only), `cmacs-lattice-chat-read-file`, `cmacs-lattice-direct-with`, `cmacs-lattice-room-invite-person`. **Never send what is held, or list a room publicly, for the user.**
- **Never grant a plugin a capability, change a preference that asks for confirmation, or play a move for the user.**
- A plugin's list (`picker.*`) holds pictures, which `RET` sends to the room, or cards (`/jellyseerr`), whose lines run `picker.act` and send nothing. Requesting something from a card is the user's to do.
- Games, dashboard, plugins, preferences and QR codes are computed by the daemon (`play.*`, `board.*`, `folders.*`, `plugins.*`, `picker.*`, `config.*`, `text.*`); a daemon that is too old answers "too old for this".
- Drafts are kept in `$XDG_STATE_HOME/cmacs/lattice-drafts.eld` (0600) unless `cmacs-lattice-save-drafts` is nil.
- `cmacs-lattice-tests.el` fails when `deps/lattice` has a named or slash command with no counterpart here.

## Config

```elisp
(when IS-CMACS-LATTICE
  (keymap-global-set "C-c m" #'cmacs-lattice)
  (setq cmacs-lattice-show-rooms t))
```
