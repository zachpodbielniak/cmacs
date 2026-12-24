/* cmacs-clawtilla-point-defuns.c -- the Lisp half of cmacs-clawtilla-point.c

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

DEFUN ("cmacs-clawtilla--point-capture", Fcmacs_clawtilla__point_capture,
       Scmacs_clawtilla__point_capture, 2, 2, 0,
       doc: /* Capture what is under the pointer; call CALLBACK with what it is.

CALLBACK receives (JSON ERROR).  JSON has the capture's `id', the `app'
and window `title', the `detail' line a client shows, whether there is an
`image', and `notes'.  What was read stays in this process until it is
sent with `cmacs-clawtilla--point-send'.

With IDENTIFY-ONLY non-nil only the window is named: no picture and no
text.  The deny list of point.yaml is asked first either way.  */)
  (Lisp_Object identify_only, Lisp_Object callback)
{
  cmacs_clawt_point_capture (!NILP (identify_only),
                             cmacs_dispatch_callback_register (callback));
  return Qt;
}

DEFUN ("cmacs-clawtilla--point-drop", Fcmacs_clawtilla__point_drop,
       Scmacs_clawtilla__point_drop, 1, 1, 0,
       doc: /* Forget the capture ID, picture and all.  */)
  (Lisp_Object id)
{
  return cmacs_clawt_point_drop (handle_arg (id)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--point-image", Fcmacs_clawtilla__point_image,
       Scmacs_clawtilla__point_image, 1, 1, 0,
       doc: /* Return the picture of the capture ID as PNG data, or nil.  */)
  (Lisp_Object id)
{
  const void *data;
  size_t size;

  cmacs_clawt_point_image (handle_arg (id), &data, &size);
  return data != NULL ? make_unibyte_string (data, size) : Qnil;
}

DEFUN ("cmacs-clawtilla--point-open", Fcmacs_clawtilla__point_open,
       Scmacs_clawtilla__point_open, 5, 5, 0,
       doc: /* Open a conversation on HANDLE about the capture CAPTURE.

AGENTS is `agent.list's `agents' as JSON and CHIEF its fleet-wide chief
of staff or nil; libclawt picks who is asked from them, or takes AGENT
when it names one that can be asked.  Returns the conversation's id, nil
when there is no such connection or capture.  Its changes arrive as the
event `client.point'.  */)
  (Lisp_Object handle, Lisp_Object capture, Lisp_Object agents,
   Lisp_Object chief, Lisp_Object agent)
{
  uint64_t c_handle = handle_arg (handle);
  uint64_t c_capture = handle_arg (capture);
  char *c_agents;
  char *c_chief;
  char *c_agent;
  uint64_t id;

  CHECK_STRING (agents);
  if (!NILP (chief))
    CHECK_STRING (chief);
  if (!NILP (agent))
    CHECK_STRING (agent);
  c_agents = dup_or_null (agents);
  c_chief = dup_or_null (chief);
  c_agent = dup_or_null (agent);
  id = cmacs_clawt_point_open (c_handle, c_capture, c_agents, c_chief,
                               c_agent);
  xfree (c_agents);
  xfree (c_chief);
  xfree (c_agent);
  return id != 0 ? make_uint (id) : Qnil;
}

DEFUN ("cmacs-clawtilla--point-set-agent", Fcmacs_clawtilla__point_set_agent,
       Scmacs_clawtilla__point_set_agent, 2, 2, 0,
       doc: /* Ask AGENT from now on in the conversation ID.  */)
  (Lisp_Object id, Lisp_Object agent)
{
  uint64_t c_id = handle_arg (id);
  char *c_agent;
  bool done;

  CHECK_STRING (agent);
  c_agent = dup_or_null (agent);
  done = cmacs_clawt_point_set_agent (c_id, c_agent);
  xfree (c_agent);
  return done ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--point-state", Fcmacs_clawtilla__point_state,
       Scmacs_clawtilla__point_state, 1, 1, 0,
       doc: /* Return where the conversation ID is, as JSON, or nil.

It has the `agent', its `name' and `room', the `state' ("composing",
"sending", "waiting" or "failed"), the `status' line, and `turns', each
with `mine' and `text'.  */)
  (Lisp_Object id)
{
  return take_string (cmacs_clawt_point_state (handle_arg (id)));
}

DEFUN ("cmacs-clawtilla--point-send", Fcmacs_clawtilla__point_send,
       Scmacs_clawtilla__point_send, 4, 4, 0,
       doc: /* Send TEXT in the conversation ID, as a work item when WORK.

The first message carries what was captured, the picture included.
CALLBACK receives (JSON ERROR) once it reached the agent's mailbox.

This sends a piece of the screen, so only a command the user ran may ask
for it: it signals from a hook, a timer, a process filter, an agent's
tool or an RPC.  */)
  (Lisp_Object id, Lisp_Object work, Lisp_Object text, Lisp_Object callback)
{
  uint64_t c_id = handle_arg (id);
  char *c_text;
  uint64_t cookie;
  bool started;

  person_only ("send a piece of the screen");
  if (!NILP (text))
    CHECK_STRING (text);
  c_text = dup_or_null (text);
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_point_send (c_id, !NILP (work), c_text, cookie);
  xfree (c_text);
  return started_p (started, cookie);
}

DEFUN ("cmacs-clawtilla--point-close", Fcmacs_clawtilla__point_close,
       Scmacs_clawtilla__point_close, 1, 1, 0,
       doc: /* End the conversation ID here.  The agent keeps its side.  */)
  (Lisp_Object id)
{
  return cmacs_clawt_point_close (handle_arg (id)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--point-set", Fcmacs_clawtilla__point_set,
       Scmacs_clawtilla__point_set, 3, 4, 0,
       doc: /* Set KEY of point.yaml to TEXT; call CALLBACK with (JSON ERROR).

The rest of the file stays as it is.  PATH nil is clawtilla's own file.
The deny list lives there, so only a command the user ran may change it.  */)
  (Lisp_Object key, Lisp_Object text, Lisp_Object callback,
   Lisp_Object path)
{
  char *c_key;
  char *c_text;
  char *c_path = NULL;

  person_only ("change what may be captured");
  CHECK_STRING (key);
  CHECK_STRING (text);
  if (!NILP (path))
    {
      CHECK_STRING (path);
      c_path = xstrdup (SSDATA (ENCODE_FILE (path)));
    }
  c_key = dup_or_null (key);
  c_text = dup_or_null (text);
  cmacs_clawt_point_set (c_path, c_key, c_text,
                         cmacs_dispatch_callback_register (callback));
  xfree (c_key);
  xfree (c_text);
  xfree (c_path);
  return Qt;
}

void
syms_of_cmacs_clawtilla_point (void)
{
  defsubr (&Scmacs_clawtilla__point_capture);
  defsubr (&Scmacs_clawtilla__point_drop);
  defsubr (&Scmacs_clawtilla__point_image);
  defsubr (&Scmacs_clawtilla__point_open);
  defsubr (&Scmacs_clawtilla__point_set_agent);
  defsubr (&Scmacs_clawtilla__point_state);
  defsubr (&Scmacs_clawtilla__point_send);
  defsubr (&Scmacs_clawtilla__point_close);
  defsubr (&Scmacs_clawtilla__point_set);
}

#endif /* HAVE_CMACS_CLAWTILLA */
