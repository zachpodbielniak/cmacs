/* cmacs-clawtilla-call-defuns.c -- the Lisp half of cmacs-clawtilla-call.c

Copyright (C) 2026 Zach Podbielniak

This file is part of GNU Emacs.

SPDX-License-Identifier: AGPL-3.0-or-later  */

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA

#include "lisp.h"
#include "coding.h"

#include <glib.h>

#include "cmacs-eval-dispatch.h"
#include "cmacs-clawtilla.h"

/* A C copy of STRING, or NULL for nil; free with `xfree'.  The caller
   checked that it is one of the two, so that nothing leaks.  */
static char *
dup_or_null (Lisp_Object string)
{
  return NILP (string) ? NULL : xstrdup (SSDATA (ENCODE_UTF_8 (string)));
}

static void
check_string_or_nil (Lisp_Object value)
{
  if (!NILP (value))
    CHECK_STRING (value);
}

/* Refuse unless a person's own command is asking.  What opens the
   microphone, the camera or the screen is never an agent's, a timer's or
   an RPC's to ask for; what closes them is refused to nobody.  */
static void
person_only (const char *what)
{
  if (cmacs_dispatch_asked_from_aside_p ())
    error ("Only the user may %s", what);
}

/* Signal PROBLEM, when there is one, and drop COOKIE, which nobody will
   answer.  */
static void
started_or_error (const char *problem, uint64_t cookie)
{
  if (problem != NULL)
    {
      cmacs_dispatch_callback_drop (cookie);
      error ("%s", problem);
    }
}

DEFUN ("cmacs-clawtilla--call-open", Fcmacs_clawtilla__call_open,
       Scmacs_clawtilla__call_open, 7, 7, 0,
       doc: /* Call AGENT over HANDLE; with RING, answer that one instead.

INPUT and OUTPUT are GStreamer descriptions of the microphone and the
speaker, nil for the desktop's own.  ECHO-CANCEL takes the speaker's
sound out of the microphone's.  CALLBACK receives (JSON ERROR) when the
daemon answered: JSON is `cmacs-clawtilla--call-state'.  What happens
after that arrives as the event `client.call', with a `state' of
"connected", "ended" or "picture-off" and a `text'.

This opens the microphone, so only a command the user ran may ask for
it: it signals from a hook, a timer, a process filter, an agent's tool
or an RPC.  Signals when a call is on already.  */)
  (Lisp_Object handle, Lisp_Object agent, Lisp_Object ring,
   Lisp_Object input, Lisp_Object output, Lisp_Object echo_cancel,
   Lisp_Object callback)
{
  uint64_t c_handle = check_uinteger_max (handle, UINT64_MAX);
  char *c_agent, *c_ring, *c_input, *c_output;
  const char *problem;
  uint64_t cookie;

  person_only ("call an agent");
  check_string_or_nil (agent);
  check_string_or_nil (ring);
  check_string_or_nil (input);
  check_string_or_nil (output);
  c_agent = dup_or_null (agent);
  c_ring = dup_or_null (ring);
  c_input = dup_or_null (input);
  c_output = dup_or_null (output);
  cookie = cmacs_dispatch_callback_register (callback);
  problem = cmacs_clawt_call_open (c_handle, c_agent, c_ring, c_input,
                                   c_output, !NILP (echo_cancel), cookie);
  xfree (c_agent);
  xfree (c_ring);
  xfree (c_input);
  xfree (c_output);
  started_or_error (problem, cookie);
  return Qt;
}

DEFUN ("cmacs-clawtilla--call-state", Fcmacs_clawtilla__call_state,
       Scmacs_clawtilla__call_state, 0, 0, 0,
       doc: /* Return the call this Emacs holds, as JSON, or nil for none.

It has the connection's `handle', the `agent', the daemon's id of the
`call', the machine the sound `leaves' for or null, and whether it is
`connected' and `muted' and shows the `camera' or the `screen'.  */)
  (void)
{
  char *text = cmacs_clawt_call_state ();
  Lisp_Object result = text != NULL ? build_string (text) : Qnil;

  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--call-mute", Fcmacs_clawtilla__call_mute,
       Scmacs_clawtilla__call_mute, 1, 1, 0,
       doc: /* Mute the microphone of the call this Emacs holds when ON.

Muted, nothing it hears leaves this machine.  Only a command the user ran
may open it again.  Returns nil when there is no call.  */)
  (Lisp_Object on)
{
  if (NILP (on))
    person_only ("open the microphone");

  return cmacs_clawt_call_mute (!NILP (on)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--call-hang-up", Fcmacs_clawtilla__call_hang_up,
       Scmacs_clawtilla__call_hang_up, 0, 0, 0,
       doc: /* End the call this Emacs holds; return nil when there is none.  */)
  (void)
{
  return cmacs_clawt_call_hang_up () ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--call-show", Fcmacs_clawtilla__call_show,
       Scmacs_clawtilla__call_show, 3, 3, 0,
       doc: /* Show the agent on the call the camera, or with SCREEN a screen.

INPUT is a GStreamer description, nil for the desktop's camera or for a
screen picked in the desktop's own dialog.  CALLBACK receives (JSON
ERROR) when it is on, or is not going to be.  A still goes out at most
once a second until `cmacs-clawtilla--call-hide' or the end of the call.

Only a command the user ran may ask for it.  */)
  (Lisp_Object screen, Lisp_Object input, Lisp_Object callback)
{
  char *c_input;
  const char *problem;
  uint64_t cookie;

  person_only ("show an agent the camera or the screen");
  check_string_or_nil (input);
  c_input = dup_or_null (input);
  cookie = cmacs_dispatch_callback_register (callback);
  problem = cmacs_clawt_call_show (!NILP (screen), c_input, cookie);
  xfree (c_input);
  started_or_error (problem, cookie);
  return Qt;
}

DEFUN ("cmacs-clawtilla--call-hide", Fcmacs_clawtilla__call_hide,
       Scmacs_clawtilla__call_hide, 1, 1, 0,
       doc: /* Stop showing the camera on the call, or with SCREEN the screen.
Return nil when it was not shown.  */)
  (Lisp_Object screen)
{
  return cmacs_clawt_call_hide (!NILP (screen)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--history", Fcmacs_clawtilla__history,
       Scmacs_clawtilla__history, 4, 4, 0,
       doc: /* Read all of ROOM over HANDLE, as AS, from its first message.

Takes as many requests as the conversation needs.  CALLBACK receives
(JSON ERROR): JSON has the `room', its `messages', each with `sender',
`ts' and `body', and a `caveat' to show when the daemon is too old to
give all of it.  Returns nil when HANDLE names no connection.  */)
  (Lisp_Object handle, Lisp_Object room, Lisp_Object as,
   Lisp_Object callback)
{
  uint64_t c_handle = check_uinteger_max (handle, UINT64_MAX);
  char *c_room, *c_as;
  uint64_t cookie;
  bool started;

  CHECK_STRING (room);
  check_string_or_nil (as);
  c_room = dup_or_null (room);
  c_as = dup_or_null (as);
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_history (c_handle, c_room, c_as, cookie);
  xfree (c_room);
  xfree (c_as);
  if (!started)
    cmacs_dispatch_callback_drop (cookie);
  return started ? Qt : Qnil;
}

void
syms_of_cmacs_clawtilla_call (void)
{
  defsubr (&Scmacs_clawtilla__call_open);
  defsubr (&Scmacs_clawtilla__call_state);
  defsubr (&Scmacs_clawtilla__call_mute);
  defsubr (&Scmacs_clawtilla__call_hang_up);
  defsubr (&Scmacs_clawtilla__call_show);
  defsubr (&Scmacs_clawtilla__call_hide);
  defsubr (&Scmacs_clawtilla__history);
}

#endif /* HAVE_CMACS_CLAWTILLA */
