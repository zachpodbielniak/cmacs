/* Client of the lattice Matrix daemon -- primitives.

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

/* Four primitives and two hooks into Lisp; what the messages mean is
   `lisp/cmacs/cmacs-lattice.el'.  */

#include <config.h>

#ifdef HAVE_CMACS_LATTICE

#include "lisp.h"
#include "coding.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-lattice.h"

static uint64_t
lattice_handle (Lisp_Object handle)
{
  return check_uinteger_max (handle, UINT64_MAX);
}

/* Both run from a GLib callback: the dispatch helpers keep a signal or a
   throw of the Lisp side from crossing GLib.  */

void
cmacs_lattice_deliver_line (uint64_t handle, const char *line, size_t len)
{
  if (NILP (Vcmacs_lattice__message_function))
    return;
  cmacs_dispatch_safe_call2 (Vcmacs_lattice__message_function,
                             make_uint (handle),
                             make_string_from_utf8 (line, len));
}

void
cmacs_lattice_deliver_state (uint64_t handle, const char *state,
                             const char *why)
{
  if (NILP (Vcmacs_lattice__state_function))
    return;
  cmacs_dispatch_safe_call3 (Vcmacs_lattice__state_function,
                             make_uint (handle), intern (state),
                             why != NULL
                             ? make_string_from_utf8 (why, strlen (why))
                             : Qnil);
}

DEFUN ("cmacs-lattice--default-socket", Fcmacs_lattice__default_socket,
       Scmacs_lattice__default_socket, 0, 0, 0,
       doc: /* Return the socket of the lattice daemon of the user's store.
The daemon need not run.  */)
  (void)
{
  char *path = cmacs_lattice_default_socket ();
  Lisp_Object result = DECODE_FILE (build_unibyte_string (path));

  cmacs_lattice_free (path);
  return result;
}

DEFUN ("cmacs-lattice--open", Fcmacs_lattice__open, Scmacs_lattice__open,
       1, 1, 0,
       doc: /* Start connecting to the lattice daemon's socket PATH.
Return a handle at once.  `cmacs-lattice--state-function' is called with
the handle and `open' when it is connected, or `closed' and the reason
when it is not, or stops being.  A socket that is not this user's, or
that another user's program listens on, is refused.  */)
  (Lisp_Object path)
{
  Lisp_Object encoded;

  CHECK_STRING (path);
  encoded = ENCODE_FILE (Fexpand_file_name (path, Qnil));
  return make_uint (cmacs_lattice_open (SSDATA (encoded)));
}

DEFUN ("cmacs-lattice--send", Fcmacs_lattice__send, Scmacs_lattice__send,
       2, 2, 0,
       doc: /* Queue the one-line message LINE on HANDLE.
Return nil when it is not connected or the daemon stopped reading.  */)
  (Lisp_Object handle, Lisp_Object line)
{
  Lisp_Object encoded;

  CHECK_STRING (line);
  encoded = ENCODE_UTF_8 (line);
  if (memchr (SDATA (encoded), '\n', SBYTES (encoded)) != NULL)
    error ("A message to the lattice daemon is one line");
  return cmacs_lattice_send (lattice_handle (handle), SSDATA (encoded),
                             SBYTES (encoded)) ? Qt : Qnil;
}

DEFUN ("cmacs-lattice--close", Fcmacs_lattice__close, Scmacs_lattice__close,
       1, 1, 0,
       doc: /* Close HANDLE; `cmacs-lattice--state-function' is not called. */)
  (Lisp_Object handle)
{
  cmacs_lattice_close (lattice_handle (handle));
  return Qnil;
}

DEFUN ("cmacs-lattice--open-p", Fcmacs_lattice__open_p,
       Scmacs_lattice__open_p, 1, 1, 0,
       doc: /* Return t while HANDLE is connected.  */)
  (Lisp_Object handle)
{
  return cmacs_lattice_is_open (lattice_handle (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-lattice--frame", Fcmacs_lattice__frame, Scmacs_lattice__frame,
       6, 6, 0,
       doc: /* Return a call's picture as a PPM image, a unibyte string.
HANDLE is the connection it came from and PATH, WIDTH, HEIGHT and STRIDE
are what the daemon said of it.  It is at most MAX-WIDTH pixels wide.
Return nil when PATH is not a picture of that daemon.  */)
  (Lisp_Object handle, Lisp_Object path, Lisp_Object width,
   Lisp_Object height, Lisp_Object stride, Lisp_Object max_width)
{
  unsigned char *rgb;
  char head[64];
  int w = 0, h = 0, n;
  Lisp_Object out;

  CHECK_STRING (path);
  check_integer_range (width, 0, INT_MAX);
  check_integer_range (height, 0, INT_MAX);
  check_integer_range (stride, 0, INT_MAX);
  check_integer_range (max_width, 1, 4096);
  rgb = cmacs_lattice_frame_rgb (lattice_handle (handle),
                                 SSDATA (ENCODE_FILE (path)),
                                 XFIXNUM (width), XFIXNUM (height),
                                 XFIXNUM (stride), XFIXNUM (max_width),
                                 &w, &h);
  if (rgb == NULL)
    return Qnil;
  n = sprintf (head, "P6\n%d %d\n255\n", w, h);
  out = make_uninit_string (n + (ptrdiff_t) w * h * 3);
  memcpy (SDATA (out), head, n);
  memcpy (SDATA (out) + n, rgb, (size_t) w * h * 3);
  cmacs_lattice_free ((char *) rgb);
  return out;
}

void
syms_of_cmacs_lattice_defuns (void)
{
  DEFVAR_LISP ("cmacs-lattice--message-function",
               Vcmacs_lattice__message_function,
    doc: /* Called with a handle and each line the lattice daemon sends. */);
  Vcmacs_lattice__message_function = Qnil;

  DEFVAR_LISP ("cmacs-lattice--state-function",
               Vcmacs_lattice__state_function,
    doc: /* Called with a handle, `open' or `closed', and a reason or nil. */);
  Vcmacs_lattice__state_function = Qnil;

  defsubr (&Scmacs_lattice__default_socket);
  defsubr (&Scmacs_lattice__open);
  defsubr (&Scmacs_lattice__send);
  defsubr (&Scmacs_lattice__close);
  defsubr (&Scmacs_lattice__open_p);
  defsubr (&Scmacs_lattice__frame);
}

#endif /* HAVE_CMACS_LATTICE */
