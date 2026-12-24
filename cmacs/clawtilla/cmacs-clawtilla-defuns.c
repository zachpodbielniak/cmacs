/* Clawtilla fleet client for CMacs -- Lisp primitives.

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

#ifdef HAVE_CMACS_CLAWTILLA

/* This translation unit must not see <clawtilla.h>.  See
   cmacs-clawtilla.h for why the split is worth keeping.  */
#include "lisp.h"
#include "coding.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-clawtilla.h"

/* Vcmacs_clawtilla_event_functions and Vcmacs_clawtilla_state_functions
   are DEFVAR_LISP'd below and are deliberately NOT declared here.
   make-docfile emits each one into globals.h as a macro expanding to a
   struct member, so a `static Lisp_Object' of that name expands into a
   syntax error reported in globals.h -- a file that does not mention
   the source that caused it.  */

static Lisp_Object
cmacs_clawt_string (const char *text)
{
  return text != NULL ? build_string (text) : Qnil;
}

/* A handle or a cursor arrives as a Lisp integer and is a uint64 here.
   `check_uinteger_max' takes fixnums and bignums both, and signals for
   a negative or oversized one -- which is the right place for that
   error, because this is still the caller's stack.  */
static uint64_t
cmacs_clawt_uint (Lisp_Object value)
{
  return check_uinteger_max (value, UINT64_MAX);
}

static char *
cmacs_clawt_dup (Lisp_Object string)
{
  Lisp_Object encoded;

  CHECK_STRING (string);
  encoded = ENCODE_UTF_8 (string);

  return xstrdup (SSDATA (encoded));
}

/* ------------------------------------------------------------------
   Delivery out of GLib callbacks.

   Everything below runs from a GLib callback, where Emacs is not
   expecting Lisp: `cmacs_dispatch_safe_call*' is what clears
   `waiting_for_input' around the call, without which an error signalled
   inside the handler aborts Emacs rather than unwinding.
   ------------------------------------------------------------------ */

void
cmacs_clawt_deliver_reply (uint64_t cookie, const char *json,
                           const char *error)
{
  Lisp_Object payload = cmacs_clawt_string (json);
  Lisp_Object message = cmacs_clawt_string (error);

  /* The cookie is spent here whichever way the request went, so a
     reply that somehow arrived twice cannot call Lisp twice.  */
  cmacs_dispatch_callback_invokeN (cookie, 2,
                                   ((Lisp_Object[]) { payload, message }));
  cmacs_dispatch_callback_drop (cookie);
}

/* Run a hook, rather than calling one.

   These two used to hand the hook's VALUE to cmacs_dispatch_safe_callN
   as the function to call.  A hook's value is a LIST of functions, and
   funcalling a list is not running a hook -- it fails inside the
   dispatch guard, where the error is swallowed by design because
   signalling out of a GLib callback would abort Emacs rather than
   unwind.  So every daemon event and every connection-state change was
   delivered to nothing, in silence: no live redraws, no appended
   messages, no alerts, and no error anywhere to say why.

   `run-hook-with-args' takes the hook's SYMBOL, so that is what goes
   through the guard now.  */
static void
cmacs_clawt_run_hook (Lisp_Object hook, ptrdiff_t nargs, Lisp_Object *args)
{
  Lisp_Object call[4];
  ptrdiff_t i;

  eassert (nargs <= 3);

  call[0] = hook;

  for (i = 0; i < nargs; i++)
    call[i + 1] = args[i];

  cmacs_dispatch_safe_callN (Qrun_hook_with_args, nargs + 1, call);
}

void
cmacs_clawt_deliver_event (uint64_t handle, const char *kind,
                           const char *json)
{
  Lisp_Object args[3];

  args[0] = make_uint (handle);
  args[1] = cmacs_clawt_string (kind);
  args[2] = cmacs_clawt_string (json);

  cmacs_clawt_run_hook (Qcmacs_clawtilla_event_functions, 3, args);
}

void
cmacs_clawt_deliver_state (uint64_t handle, const char *state)
{
  Lisp_Object args[2];

  args[0] = make_uint (handle);
  args[1] = cmacs_clawt_string (state);

  cmacs_clawt_run_hook (Qcmacs_clawtilla_state_functions, 2, args);
}

/* ------------------------------------------------------------------
   Primitives.
   ------------------------------------------------------------------ */

DEFUN ("cmacs-clawtilla-supported-p", Fcmacs_clawtilla_supported_p,
       Scmacs_clawtilla_supported_p, 0, 0, 0,
       doc: /* Return non-nil if this build has the clawtilla client.

The runtime companion to `IS-CMACS-CLAWTILLA': the variable says the
subsystem was compiled in, this says its primitives are reachable.  */)
  (void)
{
  return Qt;
}

DEFUN ("cmacs-clawtilla--default-socket", Fcmacs_clawtilla__default_socket,
       Scmacs_clawtilla__default_socket, 0, 0, 0,
       doc: /* Return the socket path a local daemon listens on by default.

Asked of the library rather than rebuilt here, so a change to where
clawtillad listens does not need a matching edit in cmacs.  */)
  (void)
{
  char *path = cmacs_clawt_default_socket_path ();
  Lisp_Object result = cmacs_clawt_string (path);

  g_free (path);
  return result;
}

DEFUN ("cmacs-clawtilla--connect-local", Fcmacs_clawtilla__connect_local,
       Scmacs_clawtilla__connect_local, 2, 2, 0,
       doc: /* Connect to the daemon on SOCKET-PATH; call CALLBACK when done.

SOCKET-PATH nil means the library's default.  Returns the connection
handle immediately -- the connection is not established yet, and
`cmacs-clawtilla--connected-p' is nil until CALLBACK has run.

CALLBACK receives (PAYLOAD ERROR): a JSON string and nil on success, or
nil and a message on failure.  Failure is not signalled because it is
discovered in a GLib callback, where signalling aborts Emacs rather
than unwinding.  */)
  (Lisp_Object socket_path, Lisp_Object callback)
{
  char *path = NULL;
  uint64_t handle;
  uint64_t cookie;

  if (!NILP (socket_path))
    path = cmacs_clawt_dup (socket_path);

  cookie = cmacs_dispatch_callback_register (callback);
  handle = cmacs_clawt_connect_local (path, cookie);
  xfree (path);

  if (handle == 0)
    {
      cmacs_dispatch_callback_drop (cookie);
      return Qnil;
    }

  return make_uint (handle);
}

DEFUN ("cmacs-clawtilla--connect-tcp", Fcmacs_clawtilla__connect_tcp,
       Scmacs_clawtilla__connect_tcp, 6, 6, 0,
       doc: /* Connect to a daemon at HOST:PORT with TOKEN; call CALLBACK.

TLS non-nil uses TLS.  INSECURE non-nil accepts a certificate that does
not validate, which trusts anything answering on that address and is
never the default.

A remote daemon is the reason this is asynchronous: DNS, a TLS
handshake, or a tailnet that has moved can take seconds, and under
`--gowl' this process is also the compositor.  See
`cmacs-clawtilla--connect-local' for the CALLBACK contract.  */)
  (Lisp_Object host, Lisp_Object port, Lisp_Object token, Lisp_Object tls,
   Lisp_Object insecure, Lisp_Object callback)
{
  char *c_host;
  char *c_token = NULL;
  uint64_t handle;
  uint64_t cookie;

  CHECK_FIXNUM (port);
  c_host = cmacs_clawt_dup (host);

  if (!NILP (token))
    c_token = cmacs_clawt_dup (token);

  cookie = cmacs_dispatch_callback_register (callback);
  handle = cmacs_clawt_connect_tcp (c_host, (int) XFIXNUM (port), c_token,
                                    !NILP (tls), !NILP (insecure), cookie);
  xfree (c_host);
  xfree (c_token);

  if (handle == 0)
    {
      cmacs_dispatch_callback_drop (cookie);
      return Qnil;
    }

  return make_uint (handle);
}

DEFUN ("cmacs-clawtilla--request", Fcmacs_clawtilla__request,
       Scmacs_clawtilla__request, 4, 5, 0,
       doc: /* Send KIND with PAYLOAD on HANDLE; call CALLBACK with the reply.

PAYLOAD is a JSON string or nil.  CALLBACK receives (PAYLOAD ERROR) as
`cmacs-clawtilla--connect-local' describes.

TIMEOUT is how many seconds to wait for the reply before CALLBACK gets
an error instead; nil or 0 means no limit.  A reply that comes after
that is dropped, so CALLBACK is called once either way.

There is deliberately no synchronous form.  The library's blocking
request turns the caller's main context while it waits, and here that
context is the editor's -- turning it from inside a primitive re-enters
Lisp where Emacs does not expect it.  */)
  (Lisp_Object handle, Lisp_Object kind, Lisp_Object payload,
   Lisp_Object callback, Lisp_Object timeout)
{
  char *c_kind;
  char *c_payload = NULL;
  uint64_t cookie;
  unsigned int c_timeout = 0;
  bool sent;

  CHECK_INTEGER (handle);
  if (!NILP (timeout))
    c_timeout = (unsigned int) check_integer_range (timeout, 0, G_MAXINT / 1000);
  c_kind = cmacs_clawt_dup (kind);

  if (!NILP (payload))
    c_payload = cmacs_clawt_dup (payload);

  cookie = cmacs_dispatch_callback_register (callback);
  sent = cmacs_clawt_request (cmacs_clawt_uint (handle), c_kind, c_payload,
                              c_timeout, cookie);
  xfree (c_kind);
  /* A payload can hold a password or a key.  */
  if (c_payload != NULL)
    explicit_bzero (c_payload, strlen (c_payload));
  xfree (c_payload);

  if (!sent)
    {
      cmacs_dispatch_callback_drop (cookie);
      return Qnil;
    }

  return Qt;
}

DEFUN ("cmacs-clawtilla--subscribe", Fcmacs_clawtilla__subscribe,
       Scmacs_clawtilla__subscribe, 3, 3, 0,
       doc: /* Subscribe HANDLE to the event stream from CURSOR.

CALLBACK receives (PAYLOAD ERROR); PAYLOAD carries `resumed', which is
false when the daemon could not resume from CURSOR.  That is a gap in
the stream, not a failure: anything cached from before it has to be
refetched rather than appended to.  */)
  (Lisp_Object handle, Lisp_Object cursor, Lisp_Object callback)
{
  uint64_t cookie;
  bool sent;

  CHECK_INTEGER (handle);
  CHECK_INTEGER (cursor);

  cookie = cmacs_dispatch_callback_register (callback);
  sent = cmacs_clawt_subscribe (cmacs_clawt_uint (handle),
                                cmacs_clawt_uint (cursor), cookie);

  if (!sent)
    {
      cmacs_dispatch_callback_drop (cookie);
      return Qnil;
    }

  return Qt;
}

DEFUN ("cmacs-clawtilla--disconnect", Fcmacs_clawtilla__disconnect,
       Scmacs_clawtilla__disconnect, 1, 1, 0,
       doc: /* Drop HANDLE's connection, keeping the handle.  */)
  (Lisp_Object handle)
{
  CHECK_INTEGER (handle);
  return cmacs_clawt_disconnect (cmacs_clawt_uint (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--close", Fcmacs_clawtilla__close,
       Scmacs_clawtilla__close, 1, 1, 0,
       doc: /* Forget HANDLE entirely, disconnecting it first.

A handle is never reused, so a reply still in flight for a closed
connection finds nothing rather than finding whatever took its place.  */)
  (Lisp_Object handle)
{
  CHECK_INTEGER (handle);
  return cmacs_clawt_close (cmacs_clawt_uint (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--connected-p", Fcmacs_clawtilla__connected_p,
       Scmacs_clawtilla__connected_p, 1, 1, 0,
       doc: /* Return non-nil if HANDLE has a live link to a daemon.  */)
  (Lisp_Object handle)
{
  CHECK_INTEGER (handle);
  return cmacs_clawt_is_connected (cmacs_clawt_uint (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--reconnecting-p", Fcmacs_clawtilla__reconnecting_p,
       Scmacs_clawtilla__reconnecting_p, 1, 1, 0,
       doc: /* Return non-nil if HANDLE is retrying a lost connection.

Distinct from not being connected: a handle nobody has connected yet is
also not connected, and that is not a state worth drawing.  */)
  (Lisp_Object handle)
{
  CHECK_INTEGER (handle);
  return cmacs_clawt_is_reconnecting (cmacs_clawt_uint (handle)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--set-auto-reconnect",
       Fcmacs_clawtilla__set_auto_reconnect,
       Scmacs_clawtilla__set_auto_reconnect, 2, 2, 0,
       doc: /* Make HANDLE retry a lost connection when ENABLED is non-nil.  */)
  (Lisp_Object handle, Lisp_Object enabled)
{
  CHECK_INTEGER (handle);
  return cmacs_clawt_set_auto_reconnect (cmacs_clawt_uint (handle),
                                         !NILP (enabled)) ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--cursor", Fcmacs_clawtilla__cursor,
       Scmacs_clawtilla__cursor, 1, 1, 0,
       doc: /* Return the event cursor HANDLE has reached.  */)
  (Lisp_Object handle)
{
  CHECK_INTEGER (handle);
  return make_uint (cmacs_clawt_cursor (cmacs_clawt_uint (handle)));
}

DEFUN ("cmacs-clawtilla--connections", Fcmacs_clawtilla__connections,
       Scmacs_clawtilla__connections, 0, 0, 0,
       doc: /* Return every open connection as a JSON string.  */)
  (void)
{
  char *json = cmacs_clawt_handle_list_json ();
  Lisp_Object result = cmacs_clawt_string (json);

  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--enum", Fcmacs_clawtilla__enum,
       Scmacs_clawtilla__enum, 1, 1, 0,
       doc: /* Return the values libclawt enumerates for FAMILY, as JSON.

FAMILY is one of "section", "computer-type", "computer-view",
"import-mode", "measure-unit", "memory-scope", "appearance-scheme",
"appearance-theme", "relabel", "browser-mode", "policy-mode",
"action-class", "usage-period", "decision-state" or "grok-job-state";
nil for anything else.  A Grok job state carries libclawt's `label',
`tone' and `attention' (whether the page's badge counts it).  The three
before the last are walked off their GTypes -- libclawt has no label
table for them -- so their labels are the nicks made readable.  A
usage period's nick is its index, which is what the Fleet page's
payload takes back; a decision state carries `value', the integer
`decision.list' sends.  A section
carries its own pages -- there is no flat page family, because
clawtilla ships no clawt_page_nth() and says why: a page is reached
through its section, never chosen from a list of eleven.

These are asked for rather than written down.  clawtilla's `make parity'
fails a client that spells any of the values out, because having a copy
of the list is what makes a client able to disagree with it -- so a
palette added to libclawt appears in the picker here with no edit.  */)
  (Lisp_Object family)
{
  char *c_family = cmacs_clawt_dup (family);
  char *json = cmacs_clawt_enum_json (c_family);
  Lisp_Object result = cmacs_clawt_string (json);

  xfree (c_family);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--connections-path",
       Fcmacs_clawtilla__connections_path,
       Scmacs_clawtilla__connections_path, 0, 0, 0,
       doc: /* Return the file clawtilla keeps saved connections in.  */)
  (void)
{
  char *path = cmacs_clawt_connections_path ();
  Lisp_Object result = cmacs_clawt_string (path);

  cmacs_clawt_free (path);
  return result;
}

DEFUN ("cmacs-clawtilla--saved-connections",
       Fcmacs_clawtilla__connections_saved,
       Scmacs_clawtilla__connections_saved, 0, 1, 0,
       doc: /* Return the saved connection profiles in PATH as JSON.

PATH nil means clawtilla's own connections file, which every one of its
clients reads -- so a profile added in the GTK client is simply here.
Returns nil when the file cannot be read; a file that does not exist
yet is an empty array, because nobody having saved a profile is the
ordinary first run and not a failure.

Each profile carries a `describe' string built by the library.  That is
the one that hides the token, and rebuilding it here would be a second
chance to print one.  */)
  (Lisp_Object path)
{
  char *c_path = NULL;
  char *error = NULL;
  char *json;
  Lisp_Object result;

  if (!NILP (path))
    c_path = cmacs_clawt_dup (path);

  json = cmacs_clawt_connections_json (c_path, &error);
  result = cmacs_clawt_string (json);

  xfree (c_path);
  cmacs_clawt_free (json);
  cmacs_clawt_free (error);
  return result;
}

DEFUN ("cmacs-clawtilla--connect-profile", Fcmacs_clawtilla__connect_profile,
       Scmacs_clawtilla__connect_profile, 2, 3, 0,
       doc: /* Connect to the saved profile NAME; call CALLBACK when done.

PATH nil means clawtilla's own connections file.  The profile decides
whether this is a unix socket or TCP, and carries the token and the TLS
decision -- the library turns it into the right client, so cmacs does
not have a second opinion about what a profile means.

Returns the handle, or nil if there is no such profile.  See
`cmacs-clawtilla--connect-local' for the CALLBACK contract.  */)
  (Lisp_Object name, Lisp_Object callback, Lisp_Object path)
{
  char *c_name = cmacs_clawt_dup (name);
  char *c_path = NULL;
  char *error = NULL;
  uint64_t cookie;
  uint64_t handle;

  if (!NILP (path))
    c_path = cmacs_clawt_dup (path);

  cookie = cmacs_dispatch_callback_register (callback);
  handle = cmacs_clawt_connect_profile (c_path, c_name, cookie, &error);

  xfree (c_name);
  xfree (c_path);

  if (handle == 0)
    {
      Lisp_Object message = cmacs_clawt_string (error);

      cmacs_dispatch_callback_drop (cookie);
      cmacs_clawt_free (error);

      /* Signalled, not delivered: this failure is found on the caller's
         own stack, so there is no GLib callback to unwind out of.  */
      if (!NILP (message))
        xsignal1 (Qerror, message);

      return Qnil;
    }

  cmacs_clawt_free (error);
  return make_uint (handle);
}

DEFUN ("cmacs-clawtilla--link-notice", Fcmacs_clawtilla__link_notice,
       Scmacs_clawtilla__link_notice, 1, 4, 0,
       doc: /* Return what to tell someone about HANDLE's link, as a string.

NAME names a saved profile, so the advice can say where that daemon is.
EVER-CONNECTED distinguishes "never reached" from "was there and went
away", which is the caller's to remember: once disconnected the client
cannot tell those apart, and they have different remedies -- only one
of which is on this machine.

REMEMBERED non-nil says the link was opened from the last-connection
record (`cmacs-clawtilla-resume') rather than named by somebody.  A
remembered daemon that never answered gets the sentence that says it is
the one this client was last on and points at the local daemon; see
`cmacs-clawtilla--offer-local' for the same rule as a predicate.  */)
  (Lisp_Object handle, Lisp_Object name, Lisp_Object ever_connected,
   Lisp_Object remembered)
{
  char *c_name = NULL;
  char *text;
  Lisp_Object result;

  CHECK_INTEGER (handle);

  if (!NILP (name))
    c_name = cmacs_clawt_dup (name);

  text = cmacs_clawt_link_notice (cmacs_clawt_uint (handle), c_name,
                                  !NILP (ever_connected),
                                  !NILP (remembered));
  result = cmacs_clawt_string (text);

  xfree (c_name);
  cmacs_clawt_free (text);
  return result;
}

/* ------------------------------------------------------------------
   Presentation, answered by the library.

   Every one of these exists because clawtilla already decided it and
   requires its clients to ask rather than answer.  The failures are on
   record there: the CLI read `busy' and `peer' for as long as they
   existed and rendered neither, and the web client drew a bare "busy"
   badge that dropped `peer'.  A sentence assembled in three places is
   three sentences, and `make parity' compares which shared symbols each
   client reaches for so a third one cannot drift quietly.
   ------------------------------------------------------------------ */

DEFUN ("cmacs-clawtilla--activity-label", Fcmacs_clawtilla__activity_label,
       Scmacs_clawtilla__activity_label, 1, 2, 0,
       doc: /* Return what an agent is doing, as the library words it.

BUSY is whether a turn is running and PEER the agent it is with, if
any.  Not assembled here: two other clients already say this sentence,
and a third version of it is a third sentence.  */)
  (Lisp_Object busy, Lisp_Object peer)
{
  char *c_peer = NILP (peer) ? NULL : cmacs_clawt_dup (peer);
  char *text = cmacs_clawt_activity_label (!NILP (busy), c_peer);
  Lisp_Object result = cmacs_clawt_string (text);

  xfree (c_peer);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--team-tally", Fcmacs_clawtilla__team_tally,
       Scmacs_clawtilla__team_tally, 1, 2, 0,
       doc: /* Count AGENTS-JSON for TEAM-ID, as JSON.

TEAM-ID nil counts the agents in no team.  Counted by the library
because three clients counting the same thing is three chances to
disagree about what "active" means.  */)
  (Lisp_Object agents_json, Lisp_Object team_id)
{
  char *c_agents = cmacs_clawt_dup (agents_json);
  char *c_team = NILP (team_id) ? NULL : cmacs_clawt_dup (team_id);
  char *json = cmacs_clawt_team_tally_json (c_agents, c_team);
  Lisp_Object result = cmacs_clawt_string (json);

  xfree (c_agents);
  xfree (c_team);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--unread-should-count",
       Fcmacs_clawtilla__unread_should_count,
       Scmacs_clawtilla__unread_should_count, 5, 7, 0,
       doc: /* Return non-nil if an event should raise an unread count.

ROOM-ID is where it happened, VIEWING the room on screen, FROM who sent
it, EVENT-TS when, CONNECTED-AT when this link came up, and ROOMS a
JSON array of the rooms this client has a row for.

The rule is the library's, and every clause of it earns its place: not
your own message, not the room you are looking at, not older than the
connection, and not a room with no row -- there is nothing there to
show a count on.

ROOMS is not optional in the way it looks.  The library answers nil
when it is empty, so omitting it makes an unread count impossible; the
first cut of this primitive passed nothing and no count could ever
rise.

CHANGE is the message's `change' member, set on a note that an agent's
configuration changed.  Nobody wrote such a note, and it counts as
unread only where the library says so.  */)
  (Lisp_Object room_id, Lisp_Object viewing, Lisp_Object from,
   Lisp_Object event_ts, Lisp_Object connected_at, Lisp_Object rooms,
   Lisp_Object change)
{
  char *c_room = NILP (room_id) ? NULL : cmacs_clawt_dup (room_id);
  char *c_viewing = NILP (viewing) ? NULL : cmacs_clawt_dup (viewing);
  char *c_from = NILP (from) ? NULL : cmacs_clawt_dup (from);
  char *c_rooms = NILP (rooms) ? NULL : cmacs_clawt_dup (rooms);
  char *c_change = NILP (change) ? NULL : cmacs_clawt_dup (change);
  bool counts;

  CHECK_INTEGER (event_ts);
  CHECK_INTEGER (connected_at);

  counts = cmacs_clawt_unread_should_count (c_room, c_viewing, c_from,
                                            XFIXNUM (event_ts),
                                            XFIXNUM (connected_at), c_rooms,
                                            c_change);
  xfree (c_change);
  xfree (c_room);
  xfree (c_viewing);
  xfree (c_from);
  xfree (c_rooms);
  return counts ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--run-is-start", Fcmacs_clawtilla__run_is_start,
       Scmacs_clawtilla__run_is_start, 4, 4, 0,
       doc: /* Return whether a message starts a run, as JSON.

Answers two questions, because they are different ones: a new day
always starts a run, but a run can start without the day changing.  A
client that collapsed them would either lose the day divider or draw
one on every message.  */)
  (Lisp_Object previous_sender, Lisp_Object previous_day, Lisp_Object sender,
   Lisp_Object day)
{
  char *c_ps = NILP (previous_sender) ? NULL
                                      : cmacs_clawt_dup (previous_sender);
  char *c_pd = NILP (previous_day) ? NULL : cmacs_clawt_dup (previous_day);
  char *c_s = NILP (sender) ? NULL : cmacs_clawt_dup (sender);
  char *c_d = NILP (day) ? NULL : cmacs_clawt_dup (day);
  char *json = cmacs_clawt_run_is_start (c_ps, c_pd, c_s, c_d);
  Lisp_Object result = cmacs_clawt_string (json);

  xfree (c_ps);
  xfree (c_pd);
  xfree (c_s);
  xfree (c_d);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--time-label", Fcmacs_clawtilla__time_label,
       Scmacs_clawtilla__time_label, 1, 2, 0,
       doc: /* Return the transcript stamp for SECONDS.

DAY non-nil asks for the day divider's wording instead.  One stamp and
one format across every client, rather than each inventing when a time
needs its date.  */)
  (Lisp_Object seconds, Lisp_Object day)
{
  char *text;
  Lisp_Object result;

  CHECK_INTEGER (seconds);
  text = NILP (day) ? cmacs_clawt_chat_time_label (XFIXNUM (seconds))
                    : cmacs_clawt_chat_day_label (XFIXNUM (seconds));
  result = cmacs_clawt_string (text);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--alert-tier", Fcmacs_clawtilla__alert_tier,
       Scmacs_clawtilla__alert_tier, 1, 3, 0,
       doc: /* Return the alert tier for an event of KIND about SUBJECT.

One of "skip", "routine", "notice" or "error".  Which events are worth
interrupting somebody for is a judgement the library makes once.  */)
  (Lisp_Object kind, Lisp_Object subject, Lisp_Object timestamp)
{
  char *c_kind = cmacs_clawt_dup (kind);
  char *c_subject = NILP (subject) ? NULL : cmacs_clawt_dup (subject);
  char *tier = cmacs_clawt_alert_tier (c_kind, c_subject,
                                       NILP (timestamp)
                                       ? 0 : XFIXNUM (timestamp));
  Lisp_Object result = cmacs_clawt_string (tier);

  xfree (c_kind);
  xfree (c_subject);
  cmacs_clawt_free (tier);
  return result;
}

DEFUN ("cmacs-clawtilla--alert-arrives-read",
       Fcmacs_clawtilla__alert_arrives_read,
       Scmacs_clawtilla__alert_arrives_read, 2, 2, 0,
       doc: /* Return non-nil if an alert of TIER arrives already read.

SHOWING is whether the alerts surface is in front of the person.  An
alert they are looking at when it lands has been seen, and marking it
unread would leave a count nobody can clear by reading.  */)
  (Lisp_Object showing, Lisp_Object tier)
{
  char *c_tier = NILP (tier) ? NULL : cmacs_clawt_dup (tier);
  bool read = cmacs_clawt_alert_arrives_read (!NILP (showing), c_tier);

  xfree (c_tier);
  return read ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--markdown", Fcmacs_clawtilla__markdown,
       Scmacs_clawtilla__markdown, 1, 1, 0,
       doc: /* Render MARKDOWN through the library, returning Pango markup.

Emacs wants text properties rather than markup, so the Lisp side turns
the tags into faces -- but the parse is the library's cmark, which is
the one both graphical clients use.  One markdown implementation for
three clients, rather than two and a hand-rolled third.  */)
  (Lisp_Object markdown)
{
  char *c_markdown = cmacs_clawt_dup (markdown);
  char *pango = cmacs_clawt_markdown (c_markdown);
  Lisp_Object result = cmacs_clawt_string (pango);

  xfree (c_markdown);
  cmacs_clawt_free (pango);
  return result;
}

DEFUN ("cmacs-clawtilla--step-summary", Fcmacs_clawtilla__step_summary,
       Scmacs_clawtilla__step_summary, 2, 4, 0,
       doc: /* Summarise STEPS-JSON between FROM and TO.

Reads "Read 3 files, Changed 2 files, Ran 1 command" rather than
labelling every operation a command.  Counts are tool invocations, not
distinct files.  */)
  (Lisp_Object steps_json, Lisp_Object agent, Lisp_Object from,
   Lisp_Object to)
{
  char *c_steps = cmacs_clawt_dup (steps_json);
  char *c_agent = NILP (agent) ? NULL : cmacs_clawt_dup (agent);
  char *text = cmacs_clawt_step_summary (c_steps, c_agent,
                                         NILP (from) ? 0 : XFIXNUM (from),
                                         NILP (to) ? -1 : XFIXNUM (to));
  Lisp_Object result = cmacs_clawt_string (text);

  xfree (c_steps);
  xfree (c_agent);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--steps", Fcmacs_clawtilla__steps,
       Scmacs_clawtilla__steps, 1, 3, 0,
       doc: /* Split STEPS-JSON into what history has overtaken and what is live.

Returns JSON with `history' and `live'.  MESSAGE-TS is the newest
message already on screen; steps older than it belong in the transcript
above it rather than in the activity line -- which is how a turn's tool
calls stay readable after the answer arrives instead of vanishing.

STEPS-JSON must be the text the daemon sent.  Re-encoding a parsed step
turns a null `failed' into an empty object, and the library reads that
member with a has_member() check that a null passes -- one GLib
CRITICAL per step, per redraw, and a `failed' that reads as true.  */)
  (Lisp_Object steps_json, Lisp_Object agent, Lisp_Object message_ts)
{
  char *c_steps = cmacs_clawt_dup (steps_json);
  char *c_agent = NILP (agent) ? NULL : cmacs_clawt_dup (agent);
  char *json;
  Lisp_Object result;

  if (!NILP (message_ts))
    CHECK_INTEGER (message_ts);

  json = cmacs_clawt_steps_split (c_steps, c_agent,
                                  NILP (message_ts) ? 0
                                                    : XFIXNUM (message_ts));
  result = cmacs_clawt_string (json);

  xfree (c_steps);
  xfree (c_agent);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--step-precedes", Fcmacs_clawtilla__step_precedes,
       Scmacs_clawtilla__step_precedes, 2, 3, 0,
       doc: /* Return non-nil if STEP-JSON belongs before MESSAGE-TS.

This is how live steps merge into history rather than piling up after
it once the turn has finished.  */)
  (Lisp_Object step_json, Lisp_Object message_ts, Lisp_Object agent)
{
  char *c_step = cmacs_clawt_dup (step_json);
  char *c_agent = NILP (agent) ? NULL : cmacs_clawt_dup (agent);
  bool precedes;

  CHECK_INTEGER (message_ts);
  precedes = cmacs_clawt_step_precedes (c_step, c_agent,
                                        XFIXNUM (message_ts));
  xfree (c_step);
  xfree (c_agent);
  return precedes ? Qt : Qnil;
}

/* ------------------------------------------------------------------
   Activity, Fleet and Browser, answered by the library.
   ------------------------------------------------------------------ */

DEFUN ("cmacs-clawtilla--activity-elapsed",
       Fcmacs_clawtilla__activity_elapsed,
       Scmacs_clawtilla__activity_elapsed, 2, 2, 0,
       doc: /* Return how long a turn started at STARTED has been running.

STARTED and NOW are microseconds in the DAEMON's clock: `started' from
the turn and `now' from the same activity.list reply, so this machine's
clock skew never shows as an age.  Worded by the library ("45s",
"3m 12s", "1h 04m"; "just now" for a turn with no start or one stamped
in the future).  */)
  (Lisp_Object started, Lisp_Object now)
{
  char *text;
  Lisp_Object result;

  CHECK_FIXNUM (started);
  CHECK_FIXNUM (now);
  text = cmacs_clawt_activity_elapsed (XFIXNUM (started), XFIXNUM (now));
  result = cmacs_clawt_string (text);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--activity-stop-prompt",
       Fcmacs_clawtilla__activity_stop_prompt,
       Scmacs_clawtilla__activity_stop_prompt, 2, 2, 0,
       doc: /* Return the question to ask before stopping AGENT.

RUNNING is how many turns the agent has.  Stop is `agent.interrupt',
which ends every one of them rather than the row it was pressed on, so
the question has to say so -- and says it in the library's words, the
same ones the GTK and web clients ask.  */)
  (Lisp_Object agent, Lisp_Object running)
{
  char *c_agent = cmacs_clawt_dup (agent);
  char *text;
  Lisp_Object result;

  CHECK_FIXNAT (running);
  text = cmacs_clawt_activity_stop_prompt (c_agent,
                                           (unsigned) XFIXNAT (running));
  result = cmacs_clawt_string (text);
  xfree (c_agent);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--sparkline", Fcmacs_clawtilla__sparkline,
       Scmacs_clawtilla__sparkline, 1, 1, 0,
       doc: /* Return VALUES, a list of costs oldest first, as a text strip.

One character per value, scaled to the largest, with a dot for a day
that cost nothing -- the library's `clawt_usage_sparkline', so the
strip reads the same as the GTK, web and lrg clients'.  */)
  (Lisp_Object values)
{
  ptrdiff_t count = list_length (values);
  int64_t *array = NULL;
  ptrdiff_t i = 0;
  char *text;
  Lisp_Object result;
  Lisp_Object tail;

  if (count > 0)
    array = xnmalloc (count, sizeof *array);

  for (tail = values; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object value = XCAR (tail);

      CHECK_INTEGER (value);
      array[i++] = FIXNUMP (value) ? XFIXNUM (value) : 0;
    }

  text = cmacs_clawt_usage_sparkline (array, (unsigned) count);
  result = cmacs_clawt_string (text);
  xfree (array);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--format-cost", Fcmacs_clawtilla__format_cost,
       Scmacs_clawtilla__format_cost, 1, 1, 0,
       doc: /* Return MICROS, a cost in millionths of a dollar, as money.

Cost crosses the wire as an integer of micro-dollars, never a float,
and is written out by the library so every client rounds alike.  */)
  (Lisp_Object micros)
{
  char *text;
  Lisp_Object result;

  CHECK_INTEGER (micros);
  text = cmacs_clawt_usage_format_cost (FIXNUMP (micros)
                                        ? XFIXNUM (micros) : 0);
  result = cmacs_clawt_string (text);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--fleet-payload", Fcmacs_clawtilla__fleet_payload,
       Scmacs_clawtilla__fleet_payload, 0, 2, 0,
       doc: /* Return the usage.summary payload the Fleet page sends, as JSON.

PERIOD is an index into the "usage-period" enumeration, nil for the
library's default; DAYS is how many days of daily figures, 14 when nil.
The library builds it -- the period's `since', the days, `sort: cost'
-- so the page asks the daemon the same question in every client.  */)
  (Lisp_Object period, Lisp_Object days)
{
  char *json;
  Lisp_Object result;

  if (!NILP (period))
    CHECK_FIXNUM (period);
  if (!NILP (days))
    CHECK_FIXNAT (days);

  json = cmacs_clawt_usage_fleet_payload (NILP (period)
                                          ? -1 : (int) XFIXNUM (period),
                                          NILP (days)
                                          ? 14 : (int) XFIXNAT (days));
  result = cmacs_clawt_string (json);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--fleet-view", Fcmacs_clawtilla__fleet_view,
       Scmacs_clawtilla__fleet_view, 1, 2, 0,
       doc: /* Return what the Fleet page draws from REPLY-JSON, as JSON.

REPLY-JSON is a usage.summary reply exactly as the daemon sent it; NOW
is Unix seconds, used only when the reply carries no `now' of its own.
The answer holds `summary', `budget' (null with no cap), the fleet
`strip', the `stoppable' count, and per agent its `id', `subtitle',
`cost', `share', daily `strip' and whether Stop is offered.  Every one
is the library's wording, shared with the GTK, web and lrg clients.  */)
  (Lisp_Object reply_json, Lisp_Object now)
{
  char *c_reply = cmacs_clawt_dup (reply_json);
  int64_t c_now;
  char *json;
  Lisp_Object result;

  if (!NILP (now))
    CHECK_INTEGER (now);
  /* 0 asks the transport half for this machine's clock.  */
  c_now = (NILP (now) || !FIXNUMP (now)) ? 0 : XFIXNUM (now);
  json = cmacs_clawt_usage_fleet_json (c_reply, c_now);
  result = cmacs_clawt_string (json);
  xfree (c_reply);
  cmacs_clawt_free (json);
  return result;
}

DEFUN ("cmacs-clawtilla--browser-line", Fcmacs_clawtilla__browser_line,
       Scmacs_clawtilla__browser_line, 1, 1, 0,
       doc: /* Return the line drawn above an agent's browser picture.

SESSION-JSON is a session object from `browser.list' or a `browser.*'
reply, as JSON text, or nil for none.  "Running -- Example Domain
(https://example.org/) -- driven by alpha", or that it is not running
and starts on the first browser call: the library's sentence.  */)
  (Lisp_Object session_json)
{
  char *c_session = NILP (session_json) ? NULL
                                        : cmacs_clawt_dup (session_json);
  char *text = cmacs_clawt_browser_session_line (c_session);
  Lisp_Object result = cmacs_clawt_string (text);

  xfree (c_session);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--ask", Fcmacs_clawtilla__ask,
       Scmacs_clawtilla__ask, 1, 2, 0,
       doc: /* Ask libclawt WHAT, with the JSON object ARGS-JSON, and return its answer.

WHAT names a question -- "notice-badge", "task-state", "device-seen",
"ledger-view", "qr" and so on; `cmacs-clawtilla--ask-names' lists them.
ARGS-JSON is the question's arguments as JSON object text, or nil.  The
answer is a string -- JSON text when it has more than one part -- or nil
for no answer or a question this build does not know.

One primitive rather than one per sentence, because every one of these
is the same shape: some values in, the library's words out.  The point
is unchanged from the dedicated primitives beside this one: the words
on screen are libclawt's, the same in every client, and never spelled
out in elisp.

Values that came from the daemon should be spliced into ARGS-JSON as
the text the daemon sent, not re-encoded from the parsed form:
`cmacs-clawtilla-ask' does that for you.  */)
  (Lisp_Object what, Lisp_Object args_json)
{
  char *c_what = cmacs_clawt_dup (what);
  char *c_args = NILP (args_json) ? NULL : cmacs_clawt_dup (args_json);
  char *text = cmacs_clawt_ask (c_what, c_args);
  Lisp_Object result = cmacs_clawt_string (text);

  xfree (c_what);
  xfree (c_args);
  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--ask-names", Fcmacs_clawtilla__ask_names,
       Scmacs_clawtilla__ask_names, 0, 0, 0,
       doc: /* Return the questions `cmacs-clawtilla--ask' answers, as a JSON array.  */)
  (void)
{
  char *text = cmacs_clawt_ask_names ();
  Lisp_Object result = cmacs_clawt_string (text);

  cmacs_clawt_free (text);
  return result;
}

DEFUN ("cmacs-clawtilla--connection-choice",
       Fcmacs_clawtilla__connection_choice,
       Scmacs_clawtilla__connection_choice, 0, 0, 0,
       doc: /* Return the daemon a client with nothing named should open on, as JSON.

An object with `name', `local', `describe', `from_last' -- whether it
is the profile this client was last switched to -- and `notice', a
sentence to show when the remembered profile no longer exists and the
local daemon was chosen instead, else null.  This is libclawt's
clawt_connection_choose, the rule every clawtilla client starts by.
Signals an error if no connection can be chosen at all.  */)
  (void)
{
  char *error = NULL;
  char *json = cmacs_clawt_connection_choice_json (&error);
  Lisp_Object result;

  if (json == NULL)
    {
      Lisp_Object message = cmacs_clawt_string (error);

      cmacs_clawt_free (error);
      xsignal1 (Qerror, NILP (message)
                        ? build_string ("no connection could be chosen")
                        : message);
    }

  result = cmacs_clawt_string (json);
  cmacs_clawt_free (json);
  cmacs_clawt_free (error);
  return result;
}

DEFUN ("cmacs-clawtilla--last-connection", Fcmacs_clawtilla__last_connection,
       Scmacs_clawtilla__last_connection, 0, 0, 0,
       doc: /* Return the saved profile this client was last switched to, or nil.

nil when it was the local daemon, or nothing was ever remembered.  */)
  (void)
{
  char *name = cmacs_clawt_last_load ();
  Lisp_Object result = cmacs_clawt_string (name);

  cmacs_clawt_free (name);
  return result;
}

DEFUN ("cmacs-clawtilla--remember-connection",
       Fcmacs_clawtilla__remember_connection,
       Scmacs_clawtilla__remember_connection, 1, 1, 0,
       doc: /* Remember the saved profile NAME as the daemon to resume next time.

By name only -- never an address or a token, which stay in clawtilla's
connections file.  nil, or a name that is not a saved profile, forgets:
the next start is on the local daemon.  Returns t, or signals with the
reason the record could not be written.  */)
  (Lisp_Object name)
{
  char *c_name = NILP (name) ? NULL : cmacs_clawt_dup (name);
  char *error = NULL;
  bool ok = cmacs_clawt_last_save (c_name, &error);

  xfree (c_name);

  if (!ok)
    {
      Lisp_Object message = cmacs_clawt_string (error);

      cmacs_clawt_free (error);
      xsignal1 (Qerror, message);
    }

  cmacs_clawt_free (error);
  return Qt;
}

DEFUN ("cmacs-clawtilla--offer-local", Fcmacs_clawtilla__offer_local,
       Scmacs_clawtilla__offer_local, 1, 4, 0,
       doc: /* Return non-nil if HANDLE's unreachable daemon should offer the local one.

NAME is the saved profile HANDLE was opened from, EVER-CONNECTED whether
it has answered this session and REMEMBERED whether it was chosen from
the last-connection record rather than named.  libclawt's rule: only a
daemon that never answered, was reached from memory, and is not the
local one already.  */)
  (Lisp_Object handle, Lisp_Object name, Lisp_Object ever_connected,
   Lisp_Object remembered)
{
  char *c_name;
  bool offer;

  CHECK_INTEGER (handle);
  c_name = NILP (name) ? NULL : cmacs_clawt_dup (name);
  offer = cmacs_clawt_offer_local (cmacs_clawt_uint (handle), c_name,
                                   !NILP (ever_connected),
                                   !NILP (remembered));
  xfree (c_name);
  return offer ? Qt : Qnil;
}

DEFUN ("cmacs-clawtilla--vnc-viewer-launch",
       Fcmacs_clawtilla__vnc_viewer_launch,
       Scmacs_clawtilla__vnc_viewer_launch, 1, 2, 0,
       doc: /* Open URI, a `vnc://HOST:PORT' viewer address, in remote-viewer.

PASSWORD is the server's password, or nil for a server with none.  It
never goes on a command line, where any process of the user's could
read it: libclawt writes it into a private `.vv' file that is removed
once the viewer has read it (clawt_vnc_viewer_launch).  URI and
PASSWORD are what `computer.viewer' answered.  Returns t, or signals
with the library's reason -- a missing remote-viewer is said plainly.  */)
  (Lisp_Object uri, Lisp_Object password)
{
  char *c_uri;
  char *c_password;
  char *error = NULL;
  bool ok;

  CHECK_STRING (uri);
  c_uri = cmacs_clawt_dup (uri);
  c_password = NILP (password) ? NULL : cmacs_clawt_dup (password);
  ok = cmacs_clawt_vnc_viewer_launch (c_uri, c_password, &error);
  xfree (c_uri);

  if (c_password != NULL)
    {
      /* Not left lying in the heap.  */
      memset (c_password, 0, strlen (c_password));
      xfree (c_password);
    }

  if (!ok)
    {
      Lisp_Object message = cmacs_clawt_string (error);

      cmacs_clawt_free (error);
      xsignal1 (Qerror, message);
    }

  return Qt;
}

DEFUN ("cmacs-clawtilla--pair", Fcmacs_clawtilla__pair,
       Scmacs_clawtilla__pair, 4, 8, 0,
       doc: /* Pair this machine with the daemon at HOST and PORT using CODE.

CODE is the six digits the daemon showed.  CALLBACK is called with
(JSON ERROR): `{"name": ...}' naming the profile now saved in
clawtilla's connections file, or nil and the reason -- a wrong code
says how many tries are left, in the daemon's words.

NAME is what to call the profile (nil: HOST), TLS and INSECURE as for
`cmacs-clawtilla--connect-tcp', DEVICE-NAME what the daemon calls this
machine (nil: its host name).

Asynchronous: the exchange blocks, so it runs on a worker thread and
the answer arrives on the main one.  Returns t once started, nil if
the arguments could not start anything.  */)
  (Lisp_Object host, Lisp_Object port, Lisp_Object code,
   Lisp_Object callback, Lisp_Object name, Lisp_Object tls,
   Lisp_Object insecure, Lisp_Object device_name)
{
  char *c_host;
  char *c_code;
  char *c_name;
  char *c_device;
  uint64_t cookie;
  bool started;

  /* Every check before the first allocation: a signal past an xstrdup
     leaks it.  */
  CHECK_FIXNUM (port);
  CHECK_STRING (host);
  CHECK_STRING (code);
  if (!NILP (name))
    CHECK_STRING (name);
  if (!NILP (device_name))
    CHECK_STRING (device_name);

  c_host = cmacs_clawt_dup (host);
  c_code = cmacs_clawt_dup (code);
  c_name = NILP (name) ? NULL : cmacs_clawt_dup (name);
  c_device = NILP (device_name) ? NULL : cmacs_clawt_dup (device_name);
  cookie = cmacs_dispatch_callback_register (callback);
  started = cmacs_clawt_pair (c_name, c_host, (int) XFIXNUM (port),
                              !NILP (tls), !NILP (insecure), c_code,
                              c_device, cookie);

  if (!started)
    cmacs_dispatch_callback_drop (cookie);

  xfree (c_host);
  xfree (c_code);
  xfree (c_name);
  xfree (c_device);
  return started ? Qt : Qnil;
}

void
syms_of_cmacs_clawtilla_defuns (void)
{
  /* The hooks are run by symbol, so the symbols are interned here
     rather than reached through the DEFVAR's value.  */
  DEFSYM (Qcmacs_clawtilla_event_functions, "cmacs-clawtilla-event-functions");
  DEFSYM (Qcmacs_clawtilla_state_functions, "cmacs-clawtilla-state-functions");

  DEFVAR_LISP ("cmacs-clawtilla-event-functions",
               Vcmacs_clawtilla_event_functions,
               doc: /* Functions called with (HANDLE KIND JSON) per daemon event.

A hook rather than one callback because more than one buffer wants the
same event: the fleet list redraws an agent's state while that agent's
transcript appends the message, and neither owns the connection.  */);
  Vcmacs_clawtilla_event_functions = Qnil;

  DEFVAR_LISP ("cmacs-clawtilla-state-functions",
               Vcmacs_clawtilla_state_functions,
               doc: /* Functions called with (HANDLE STATE) when a link changes.

STATE is the string "connected", "disconnected" or "resync".  A resync
means the daemon could not resume the event cursor, so the stream has a
gap and anything cached from before it must be refetched.  */);
  Vcmacs_clawtilla_state_functions = Qnil;

  defsubr (&Scmacs_clawtilla_supported_p);
  defsubr (&Scmacs_clawtilla__default_socket);
  defsubr (&Scmacs_clawtilla__connect_local);
  defsubr (&Scmacs_clawtilla__connect_tcp);
  defsubr (&Scmacs_clawtilla__request);
  defsubr (&Scmacs_clawtilla__subscribe);
  defsubr (&Scmacs_clawtilla__disconnect);
  defsubr (&Scmacs_clawtilla__close);
  defsubr (&Scmacs_clawtilla__connected_p);
  defsubr (&Scmacs_clawtilla__reconnecting_p);
  defsubr (&Scmacs_clawtilla__set_auto_reconnect);
  defsubr (&Scmacs_clawtilla__cursor);
  defsubr (&Scmacs_clawtilla__connections);
  defsubr (&Scmacs_clawtilla__enum);
  defsubr (&Scmacs_clawtilla__connections_path);
  defsubr (&Scmacs_clawtilla__connections_saved);
  defsubr (&Scmacs_clawtilla__connect_profile);
  defsubr (&Scmacs_clawtilla__link_notice);
  defsubr (&Scmacs_clawtilla__activity_label);
  defsubr (&Scmacs_clawtilla__team_tally);
  defsubr (&Scmacs_clawtilla__unread_should_count);
  defsubr (&Scmacs_clawtilla__run_is_start);
  defsubr (&Scmacs_clawtilla__time_label);
  defsubr (&Scmacs_clawtilla__alert_tier);
  defsubr (&Scmacs_clawtilla__alert_arrives_read);
  defsubr (&Scmacs_clawtilla__markdown);
  defsubr (&Scmacs_clawtilla__step_summary);
  defsubr (&Scmacs_clawtilla__steps);
  defsubr (&Scmacs_clawtilla__step_precedes);
  defsubr (&Scmacs_clawtilla__activity_elapsed);
  defsubr (&Scmacs_clawtilla__activity_stop_prompt);
  defsubr (&Scmacs_clawtilla__sparkline);
  defsubr (&Scmacs_clawtilla__format_cost);
  defsubr (&Scmacs_clawtilla__fleet_payload);
  defsubr (&Scmacs_clawtilla__fleet_view);
  defsubr (&Scmacs_clawtilla__browser_line);
  defsubr (&Scmacs_clawtilla__ask);
  defsubr (&Scmacs_clawtilla__vnc_viewer_launch);
  defsubr (&Scmacs_clawtilla__ask_names);
  defsubr (&Scmacs_clawtilla__connection_choice);
  defsubr (&Scmacs_clawtilla__last_connection);
  defsubr (&Scmacs_clawtilla__remember_connection);
  defsubr (&Scmacs_clawtilla__offer_local);
  defsubr (&Scmacs_clawtilla__pair);
}

#endif /* HAVE_CMACS_CLAWTILLA */
