/* Clawtilla fleet client for CMacs -- Lisp entry points of the drawn office.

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

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA_OFFICE

/* Sees lisp.h, never clawtilla or libregnum.  */
#include "lisp.h"
#include "buffer.h"
#include "coding.h"
#include "cmacs-libregnum.h"
#include "cmacs-libregnum-render.h"
#include "cmacs-clawtilla.h"
#include "cmacs-clawtilla-office.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"

static CmacsLibregnumView *
office_view (Lisp_Object buffer)
{
  CmacsLibregnumView *v;

  CHECK_BUFFER (buffer);
  v = cmacs_libregnum_view_for_buffer (buffer);
  if (!v)
    error ("No libregnum view in that buffer");
  return v;
}

/* The office BUFFER shows, or signal.  */
static CmacsClawtOffice *
office_of (Lisp_Object buffer)
{
  gpointer data = NULL;
  const CmacsLibregnumGuest *guest
    = cmacs_libregnum_render_ctx_guest
        (cmacs_libregnum_view_get_render_ctx (office_view (buffer)), &data);

  if (guest != &cmacs_clawt_office_guest)
    error ("That buffer does not show the office");
  return data;
}

static void
office_wake (Lisp_Object buffer)
{
  CmacsLibregnumView *v = office_view (buffer);

  cmacs_libregnum_view_set_animated (v, TRUE, 0);
  cmacs_libregnum_view_request_redraw (v);
}

/* A click arrives in the middle of drawing a frame, where Lisp must not
   run; the view id, not the buffer, makes the hop, so a buffer killed
   meanwhile is simply not found.  */
struct office_click
{
  guint view_id;
  char *agent;
};

static gboolean
office_click_idle (gpointer user)
{
  struct office_click *click = user;
  CmacsLibregnumView *v = cmacs_libregnum_view_lookup (click->view_id);

  if (v)
    cmacs_dispatch_safe_call2 (intern ("cmacs-clawtilla-office-view--clicked"),
                               cmacs_libregnum_view_get_buffer (v),
                               build_string (click->agent));
  g_free (click->agent);
  g_free (click);
  return G_SOURCE_REMOVE;
}

static void
office_clicked (gpointer token, const char *agent)
{
  struct office_click *click = g_new0 (struct office_click, 1);
  GSource *source = g_idle_source_new ();

  click->view_id = GPOINTER_TO_UINT (token);
  click->agent = g_strdup (agent);
  /* Attached rather than invoked: g_main_context_invoke runs at once when
     this thread owns the context, which is exactly the middle of the
     frame this has to get out of.  */
  g_source_set_callback (source, office_click_idle, click, NULL);
  g_source_attach (source, cmacs_glib_get_context ());
  g_source_unref (source);
}

DEFUN ("cmacs-clawtilla-office--attach", Fcmacs_clawtilla_office__attach,
       Scmacs_clawtilla_office__attach, 2, 3, 0,
       doc: /* Draw the office of connection HANDLE in BUFFER's libregnum view.
WORLD names a world pack; nil is the one the daemon is set to.  */)
  (Lisp_Object buffer, Lisp_Object handle, Lisp_Object world)
{
  CmacsLibregnumView *v = office_view (buffer);
  CmacsClawtOffice *office;
  char *err = NULL;
  char *c_world = NULL;

  CHECK_INTEGER (handle);
  if (!NILP (world))
    {
      CHECK_STRING (world);
      c_world = g_strdup (SSDATA (ENCODE_UTF_8 (world)));
    }
  office = cmacs_clawt_office_new
    (XFIXNUM (handle), c_world, office_clicked,
     GUINT_TO_POINTER (cmacs_libregnum_view_get_id (v)), &err);
  g_free (c_world);
  if (!office)
    {
      Lisp_Object text = build_string (err ? err : "could not be drawn");

      g_free (err);
      xsignal1 (Qerror, text);
    }
  cmacs_libregnum_render_ctx_guest_attach
    (cmacs_libregnum_view_get_render_ctx (v), &cmacs_clawt_office_guest,
     office);
  office_wake (buffer);
  return Qt;
}

DEFUN ("cmacs-clawtilla-office-attached-p", Fcmacs_clawtilla_office_attached_p,
       Scmacs_clawtilla_office_attached_p, 1, 1, 0,
       doc: /* Return non-nil if BUFFER shows the drawn office.  */)
  (Lisp_Object buffer)
{
  CmacsLibregnumView *v;
  gpointer data = NULL;

  CHECK_BUFFER (buffer);
  v = cmacs_libregnum_view_for_buffer (buffer);
  return (v && (cmacs_libregnum_render_ctx_guest
                  (cmacs_libregnum_view_get_render_ctx (v), &data)
                == &cmacs_clawt_office_guest))
         ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla-office--key", Fcmacs_clawtilla_office__key,
       Scmacs_clawtilla_office__key, 2, 3, 0,
       doc: /* Press KEY, a raylib key code, in the office BUFFER shows.
SHIFT non-nil holds shift.  Return non-nil if a camera binding uses it.
The key is held for as long as a key repeat takes to arrive.  */)
  (Lisp_Object buffer, Lisp_Object key, Lisp_Object shift)
{
  CmacsClawtOffice *office = office_of (buffer);
  bool used;

  CHECK_FIXNAT (key);
  used = cmacs_clawt_office_key (office, (unsigned) XFIXNAT (key),
                                 !NILP (shift));
  office_wake (buffer);
  return used ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla-office--dismiss", Fcmacs_clawtilla_office__dismiss,
       Scmacs_clawtilla_office__dismiss, 1, 1, 0,
       doc: /* Close what is open over the office in BUFFER; non-nil if something was.  */)
  (Lisp_Object buffer)
{
  bool closed = cmacs_clawt_office_dismiss (office_of (buffer));

  office_wake (buffer);
  return closed ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla-office--set", Fcmacs_clawtilla_office__set,
       Scmacs_clawtilla_office__set, 3, 3, 0,
       doc: /* Set WHAT of the office in BUFFER to VALUE.
WHAT is `mode' (VALUE "2d" or "3d"), `zoom' or `usage' (one of libclawt's
nicknames), or `focus' (an agent's id, or nil).  Return non-nil if VALUE
was one.  */)
  (Lisp_Object buffer, Lisp_Object what, Lisp_Object value)
{
  CmacsClawtOffice *office = office_of (buffer);
  const char *text = NULL;
  bool ok = true;

  CHECK_SYMBOL (what);
  if (!NILP (value))
    {
      CHECK_STRING (value);
      value = ENCODE_UTF_8 (value);
      text = SSDATA (value);
    }
  if (EQ (what, intern ("focus")))
    cmacs_clawt_office_focus (office, text);
  else if (text == NULL)
    ok = false;
  else if (EQ (what, intern ("mode")))
    cmacs_clawt_office_set_mode (office, strcmp (text, "3d") == 0);
  else if (EQ (what, intern ("zoom")))
    ok = cmacs_clawt_office_set_zoom (office, text);
  else if (EQ (what, intern ("usage")))
    ok = cmacs_clawt_office_set_usage (office, text);
  else
    ok = false;
  office_wake (buffer);
  return ok ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla-office--state", Fcmacs_clawtilla_office__state,
       Scmacs_clawtilla_office__state, 1, 1, 0,
       doc: /* Return a plist about the office in BUFFER.
`:mode' "2d" or "3d", `:has-3d', `:people', `:status' (what it is saying,
or nil), `:moving' (somebody is walking or something is loading),
`:frames', how many have been drawn, and `:frame-ms', what the last one
cost.  */)
  (Lisp_Object buffer)
{
  CmacsClawtOffice *office = office_of (buffer);
  const char *status = cmacs_clawt_office_status (office);

  return CALLN (Flist,
                intern (":mode"),
                build_string (cmacs_clawt_office_mode_3d (office)
                              ? "3d" : "2d"),
                intern (":has-3d"),
                cmacs_clawt_office_has_3d (office) ? Qt : Qnil,
                intern (":people"),
                make_fixnum (cmacs_clawt_office_people (office)),
                intern (":status"),
                status ? build_string (status) : Qnil,
                intern (":moving"),
                cmacs_clawt_office_moving (office) ? Qt : Qnil,
                intern (":frames"),
                make_uint (cmacs_clawt_office_frames (office)),
                intern (":frame-ms"),
                make_fixnum (cmacs_libregnum_view_frame_us
                               (office_view (buffer)) / 1000));
}

DEFUN ("cmacs-clawtilla-office--set-adapter-directory",
       Fcmacs_clawtilla_office__set_adapter_directory,
       Scmacs_clawtilla_office__set_adapter_directory, 1, 1, 0,
       doc: /* Let world adapters be loaded from DIRECTORY, or from nowhere if nil.
An adapter is native code a world asks for by name, and the world comes
from the daemon.  */)
  (Lisp_Object directory)
{
  if (NILP (directory))
    cmacs_clawt_office_set_adapter_dir (NULL);
  else
    {
      CHECK_STRING (directory);
      directory = ENCODE_FILE (Fexpand_file_name (directory, Qnil));
      cmacs_clawt_office_set_adapter_dir (SSDATA (directory));
    }
  return Qnil;
}

void
syms_of_cmacs_clawtilla_office (void)
{
  defsubr (&Scmacs_clawtilla_office__attach);
  defsubr (&Scmacs_clawtilla_office_attached_p);
  defsubr (&Scmacs_clawtilla_office__key);
  defsubr (&Scmacs_clawtilla_office__dismiss);
  defsubr (&Scmacs_clawtilla_office__set);
  defsubr (&Scmacs_clawtilla_office__state);
  defsubr (&Scmacs_clawtilla_office__set_adapter_directory);
}

#endif /* HAVE_CMACS_CLAWTILLA_OFFICE */
