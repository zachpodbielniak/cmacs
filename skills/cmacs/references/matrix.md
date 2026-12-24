# Matrix: the lattice client

`M-x cmacs-lattice`, a native Matrix client over the lattice daemon. Summarises `doc_org/cmacs/lattice.org`.

## Hard rules

- **Never send, react, edit, delete, join or leave for the user unless they asked for that message in that room.** There is deliberately no MCP tool, D-Bus method or `emacsctl` verb for it.
- **The buffers hold other people's decrypted messages.** Do not read `*lattice*` or `*lattice: ROOM*` buffers unasked. They are in `cmacs-ai-view-exclude-modes`.
- **Never answer the question about unverified sessions, or a passphrase prompt.** Both are the user's.
- **Never link liblattice or matrix-glib into Emacs** (SQLCipher against the plain SQLite). Never open lattice's store.

## Facts

- Needs lattice >= 0.53.0 on `PATH` (`cmacs-lattice-program`). The daemon has the accounts, keys and notifications; `lattice daemon status` says whether it runs.
- Configure flag `--with-cmacs-lattice`, needs `--with-cmacs-glib`; `IS-CMACS-LATTICE`.
- Commands: `cmacs-lattice`, `cmacs-lattice-find-room`, `cmacs-lattice-sign-in`, `cmacs-lattice-switch-account`, `cmacs-lattice-join`, `cmacs-lattice-direct`, `cmacs-lattice-disconnect`.
- Options: `cmacs-lattice-socket`, `cmacs-lattice-start-daemon`, `cmacs-lattice-show-rooms`, `cmacs-lattice-show-images`, `cmacs-lattice-image-width`, `cmacs-lattice-send-typing`.
- Hooks: `cmacs-lattice-changed-functions` (`connection`, `accounts`, `rooms`), `cmacs-lattice-event-functions` (each daemon event). Both run inside a GLib callback: no prompts, nothing slow.
- `(cmacs-lattice-request METHOD PLIST CALLBACK)` asks the daemon anything; it never waits. Protocol: `docs/architecture/daemon.org` in lattice.
- Not here yet: verification, recovery, calls, games, voting, spaces, room settings, search. Another lattice client does them at the same time.

## Config

```elisp
(when IS-CMACS-LATTICE
  (keymap-global-set "C-c m" #'cmacs-lattice)
  (setq cmacs-lattice-show-rooms t))
```
