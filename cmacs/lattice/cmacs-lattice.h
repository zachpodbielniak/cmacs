/* Client of the lattice Matrix daemon -- shared declarations.

Copyright (C) 2026 Zach Podbielniak

This file is part of CMacs.

CMacs is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version.

CMacs is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for
more details.

You should have received a copy of the GNU Affero General Public License
along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#ifndef CMACS_LATTICE_H
#define CMACS_LATTICE_H

#include <config.h>

#ifdef HAVE_CMACS_LATTICE

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

/* ------------------------------------------------------------------
   `cmacs-lattice-conn.c' owns the socket: it sees GIO and never
   `lisp.h'.  `cmacs-lattice-defuns.c' sees `lisp.h' and never GIO.
   Handles are integers and what crosses is C strings, so no
   `Lisp_Object' ever lives in GLib memory.

   liblattice itself is NOT linked, and must not be: it brings
   SQLCipher, which has to be the only SQLite of a process, and Emacs
   links the plain one.
   ------------------------------------------------------------------ */

/* The socket of the daemon for the user's own store; free with g_free
   through cmacs_lattice_free.  */
extern char *cmacs_lattice_default_socket (void);
extern void cmacs_lattice_free (char *text);

/* Starts connecting; returns the handle at once.  Everything after it,
   failure included, arrives through the two functions below, never from
   inside this call.  */
extern uint64_t cmacs_lattice_open (const char *path);

/* Queues LINE (LEN bytes, without its newline).  False when the handle
   is not connected or the other end stopped reading.  The copy made of
   it is wiped once written: a passphrase goes this way.  */
extern bool cmacs_lattice_send (uint64_t handle, const char *line,
                                size_t len);
extern void cmacs_lattice_close (uint64_t handle);
extern bool cmacs_lattice_is_open (uint64_t handle);

/* The picture of a call in PATH, scaled down to at most MAX_WIDTH, as RGB
   bytes (free with cmacs_lattice_free), or NULL when PATH is no picture of
   the daemon HANDLE is connected to.  */
extern unsigned char *cmacs_lattice_frame_rgb (uint64_t handle,
                                               const char *path, int width,
                                               int height, int stride,
                                               int max_width, int *out_w,
                                               int *out_h);

/* Implemented in the defuns half; called on the main thread, from a GLib
   callback.  STATE is "open" or "closed"; WHY says what went wrong.  */
extern void cmacs_lattice_deliver_line (uint64_t handle, const char *line,
                                        size_t len);
extern void cmacs_lattice_deliver_state (uint64_t handle, const char *state,
                                         const char *why);

extern void syms_of_cmacs_lattice_defuns (void);

#endif /* HAVE_CMACS_LATTICE */
#endif /* CMACS_LATTICE_H */
