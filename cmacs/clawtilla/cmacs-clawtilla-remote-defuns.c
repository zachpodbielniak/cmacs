/* cmacs-clawtilla-remote-defuns.c -- the Lisp half of cmacs-clawtilla-remote.c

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

/* A C copy of STRING, or NULL for nil; free with `xfree'.  */
static char *
dup_or_null (Lisp_Object string)
{
  if (NILP (string))
    return NULL;

  CHECK_STRING (string);
  return xstrdup (SSDATA (ENCODE_UTF_8 (string)));
}

/* TEXT, which the library half allocated, as a Lisp string or nil.  */
static Lisp_Object
take_string (char *text)
{
  Lisp_Object result = text != NULL ? build_string (text) : Qnil;

  cmacs_clawt_free (text);
  return result;
}

static uint64_t
handle_arg (Lisp_Object value)
{
  return check_uinteger_max (value, UINT64_MAX);
}

/* Whether a request owed to COOKIE was STARTED; a callback nobody will
   call is dropped.  */
static Lisp_Object
started_p (bool started, uint64_t cookie)
{
  if (!started)
    cmacs_dispatch_callback_drop (cookie);

  return started ? Qt : Qnil;
}

/* Refuse unless a person's own command is asking.  WHAT finishes "Only
   the user may ...".  */
static void
person_only (const char *what)
{
  if (cmacs_dispatch_asked_from_aside_p ())
    error ("Only the user may %s", what);
}

DEFUN ("cmacs-clawtilla--file-put", Fcmacs_clawtilla__file_put,
       Scmacs_clawtilla__file_put, 4, 4, 0,
       doc: /* Send the file PATH to AGENT's exchange on HANDLE.

It is read on a worker and travels in pieces when it is large.  CALLBACK
receives (JSON ERROR), JSON being the daemon's `attachment.put' reply.
Returns nil when HANDLE names no connection.  */)
  (Lisp_Object handle, Lisp_Object agent, Lisp_Object path,
   Lisp_Object callback)
{
  char *c_agent;
  char *c_path;
  uint64_t cookie;
  uint64_t c_handle = handle_arg (handle);
  bool started;

  CHECK_STRING (agent);
  CHECK_STRING (path);
  c_agent = dup_or_null (agent);
  c_path = xstrdup (SSDATA (ENCODE_FILE (path)));
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_file_put (c_handle, c_agent, c_path, cookie);
  xfree (c_agent);
  xfree (c_path);
  return started_p (started, cookie);
}

DEFUN ("cmacs-clawtilla--file-get", Fcmacs_clawtilla__file_get,
       Scmacs_clawtilla__file_get, 4, 4, 0,
       doc: /* Fetch the attachment ID from HANDLE into the file PATH.

The file is written whole or not at all, for its owner only.  CALLBACK
receives (JSON ERROR).  Returns nil when HANDLE names no connection.  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object path,
   Lisp_Object callback)
{
  char *c_id;
  char *c_path;
  uint64_t cookie;
  uint64_t c_handle = handle_arg (handle);
  bool started;

  CHECK_STRING (id);
  CHECK_STRING (path);
  c_id = dup_or_null (id);
  c_path = xstrdup (SSDATA (ENCODE_FILE (path)));
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_file_get (c_handle, c_id, c_path, cookie);
  xfree (c_id);
  xfree (c_path);
  return started_p (started, cookie);
}

DEFUN ("cmacs-clawtilla--verify-list", Fcmacs_clawtilla__verify_list,
       Scmacs_clawtilla__verify_list, 2, 2, 0,
       doc: /* Show HANDLE's verification prompts the open DECISIONS.

DECISIONS is the `decisions' array of a `decision.list' reply, as JSON.
Returns a JSON array of what to do about the prompts, in order: each has
a `change' of "open", "update" or "close" and what to draw, or for a
close its `outcome'.  nil when DECISIONS is no list.  */)
  (Lisp_Object handle, Lisp_Object decisions)
{
  char *c_decisions;
  char *json;
  uint64_t c_handle = handle_arg (handle);

  CHECK_STRING (decisions);
  c_decisions = dup_or_null (decisions);
  json = cmacs_clawt_verify_list (c_handle, c_decisions);
  xfree (c_decisions);
  return take_string (json);
}

DEFUN ("cmacs-clawtilla--verify-settled", Fcmacs_clawtilla__verify_settled,
       Scmacs_clawtilla__verify_settled, 2, 3, 0,
       doc: /* Tell HANDLE's verification prompts that the decision ID settled.

ANSWER is the `answer' of the `decision.settled' event.  Returns what
`cmacs-clawtilla--verify-list' does.  */)
  (Lisp_Object handle, Lisp_Object id, Lisp_Object answer)
{
  char *c_id;
  char *c_answer;
  char *json;
  uint64_t c_handle = handle_arg (handle);

  CHECK_STRING (id);
  if (!NILP (answer))
    CHECK_STRING (answer);
  c_id = dup_or_null (id);
  c_answer = dup_or_null (answer);
  json = cmacs_clawt_verify_settled (c_handle, c_id, c_answer);
  xfree (c_id);
  xfree (c_answer);
  return take_string (json);
}

DEFUN ("cmacs-clawtilla--verify-dismiss", Fcmacs_clawtilla__verify_dismiss,
       Scmacs_clawtilla__verify_dismiss, 2, 2, 0,
       doc: /* Note that the person closed the verification prompt ID on HANDLE.

It is not opened again for that flow.  */)
  (Lisp_Object handle, Lisp_Object id)
{
  char *c_id;
  uint64_t c_handle = handle_arg (handle);

  CHECK_STRING (id);
  c_id = dup_or_null (id);
  cmacs_clawt_verify_dismiss (c_handle, c_id);
  xfree (c_id);
  return Qnil;
}

DEFUN ("cmacs-clawtilla--view-follow", Fcmacs_clawtilla__view_follow,
       Scmacs_clawtilla__view_follow, 1, 1, 0,
       doc: /* Follow the remote-view leases of the daemon on HANDLE.

Every change, whoever made it, arrives as the event `client.view' with
the room as its subject.  */)
  (Lisp_Object handle)
{
  return cmacs_clawt_view_follow (handle_arg (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--view-lease", Fcmacs_clawtilla__view_lease,
       Scmacs_clawtilla__view_lease, 3, 3, 0,
       doc: /* Return how remote view stands in a conversation on HANDLE, or nil.

ROOM names the conversation, or when nil AGENT does.  nil means it is
off.  Otherwise JSON: the banner's `label', its `color', whether the
agent may `drive', and whether this Emacs is the one shown (`mine').  */)
  (Lisp_Object handle, Lisp_Object room, Lisp_Object agent)
{
  char *c_room;
  char *c_agent;
  char *json;
  uint64_t c_handle = handle_arg (handle);

  if (!NILP (room))
    CHECK_STRING (room);
  if (!NILP (agent))
    CHECK_STRING (agent);

  c_room = dup_or_null (room);
  c_agent = dup_or_null (agent);
  json = cmacs_clawt_view_lease (c_handle, c_room, c_agent);
  xfree (c_room);
  xfree (c_agent);
  return take_string (json);
}

DEFUN ("cmacs-clawtilla--view-offer", Fcmacs_clawtilla__view_offer,
       Scmacs_clawtilla__view_offer, 5, 5, 0,
       doc: /* Turn remote view on for a conversation on HANDLE.

ROOM or AGENT names it, as for `cmacs-clawtilla--view-lease'.  With DRIVE
non-nil the agent may act on this machine as well as look.  CALLBACK
receives (JSON ERROR), JSON being the lease.

This shows the screen to an agent, so only a command the user ran may
ask for it: it signals from a hook, a timer, a process filter, an agent's
tool or an RPC.  */)
  (Lisp_Object handle, Lisp_Object room, Lisp_Object agent,
   Lisp_Object drive, Lisp_Object callback)
{
  char *c_room;
  char *c_agent;
  uint64_t cookie;
  bool started;
  uint64_t c_handle = handle_arg (handle);

  person_only ("show the screen to an agent");
  if (!NILP (room))
    CHECK_STRING (room);
  if (!NILP (agent))
    CHECK_STRING (agent);

  c_room = dup_or_null (room);
  c_agent = dup_or_null (agent);
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_view_offer (c_handle, c_room, c_agent, !NILP (drive),
                                    cookie);
  xfree (c_room);
  xfree (c_agent);
  return started_p (started, cookie);
}

DEFUN ("cmacs-clawtilla--view-withdraw", Fcmacs_clawtilla__view_withdraw,
       Scmacs_clawtilla__view_withdraw, 3, 3, 0,
       doc: /* Turn remote view off in a conversation on HANDLE.

ROOM or AGENT names it, as for `cmacs-clawtilla--view-lease'.  Returns
nil when it was not on.  */)
  (Lisp_Object handle, Lisp_Object room, Lisp_Object agent)
{
  char *c_room;
  char *c_agent;
  bool done;
  uint64_t c_handle = handle_arg (handle);

  if (!NILP (room))
    CHECK_STRING (room);
  if (!NILP (agent))
    CHECK_STRING (agent);

  c_room = dup_or_null (room);
  c_agent = dup_or_null (agent);
  done = cmacs_clawt_view_withdraw (c_handle, c_room, c_agent);
  xfree (c_room);
  xfree (c_agent);
  return done ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--view-withdraw-all", Fcmacs_clawtilla__view_withdraw_all,
       Scmacs_clawtilla__view_withdraw_all, 1, 1, 0,
       doc: /* Turn remote view off everywhere on the daemon of HANDLE.

That is every lease, whichever client made it.  */)
  (Lisp_Object handle)
{
  return cmacs_clawt_view_withdraw_all (handle_arg (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--view-context", Fcmacs_clawtilla__view_context,
       Scmacs_clawtilla__view_context, 4, 4, 0,
       doc: /* Ask for the line a message carries while remote view is on.

HANDLE, ROOM and AGENT are as for `cmacs-clawtilla--view-lease'.
CALLBACK receives (JSON ERROR) within half a second, JSON having `line',
which is null when there is nothing to say.  Returns nil, and never
calls CALLBACK, when this Emacs is not the one shown.  */)
  (Lisp_Object handle, Lisp_Object room, Lisp_Object agent,
   Lisp_Object callback)
{
  char *c_room;
  char *c_agent;
  uint64_t cookie;
  bool started;
  uint64_t c_handle = handle_arg (handle);

  if (!NILP (room))
    CHECK_STRING (room);
  if (!NILP (agent))
    CHECK_STRING (agent);

  c_room = dup_or_null (room);
  c_agent = dup_or_null (agent);
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_view_context (c_handle, c_room, c_agent, cookie);
  xfree (c_room);
  xfree (c_agent);
  return started_p (started, cookie);
}

void
syms_of_cmacs_clawtilla_remote (void)
{
  defsubr (&Scmacs_clawtilla__file_put);
  defsubr (&Scmacs_clawtilla__file_get);
  defsubr (&Scmacs_clawtilla__verify_list);
  defsubr (&Scmacs_clawtilla__verify_settled);
  defsubr (&Scmacs_clawtilla__verify_dismiss);
  defsubr (&Scmacs_clawtilla__view_follow);
  defsubr (&Scmacs_clawtilla__view_lease);
  defsubr (&Scmacs_clawtilla__view_offer);
  defsubr (&Scmacs_clawtilla__view_withdraw);
  defsubr (&Scmacs_clawtilla__view_withdraw_all);
  defsubr (&Scmacs_clawtilla__view_context);
}

#endif /* HAVE_CMACS_CLAWTILLA */
