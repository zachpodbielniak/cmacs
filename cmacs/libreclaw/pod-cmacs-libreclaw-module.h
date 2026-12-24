/* pod-cmacs-libreclaw-module.h — Podomation bridge for libreclaw
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * A PodModule (dual role: event source + event handler) that bridges
 * libreclaw GObject signals into podomation DSL events, and
 * podomation handler actions back into libreclaw API calls.
 *
 * Registered on cmacs's shared PodEngine by `cmacs-libreclaw-start'.
 * Follows the same structure as pod-cmacs-module.c / pod-gowl-module.c
 * and is compiled into temacs (no external .so).
 *
 * Events emitted (prefix `on_cm_lc_'), each with a dictionary of strings
 * (a message's `timestamp' is an integer):
 *   on_cm_lc_message              channel room thread sender_id sender body
 *                                 timestamp: a message came in
 *   on_cm_lc_response             channel room body: a message was sent
 *   on_cm_lc_response_failed      channel room body error: it was not
 *   on_cm_lc_channel_connected    channel
 *   on_cm_lc_channel_disconnected channel
 *   on_cm_lc_channel_error        channel error
 *   on_cm_lc_session_created      session
 *   on_cm_lc_session_destroyed    session (also when it is only put away)
 * libreclaw does not say when a channel joins or leaves a room.
 *
 * Handler actions supported:
 *   send_message(channel, room, body)
 *   join_room(channel, room)      (Matrix; an alias will do)
 *   leave_room(channel, room)     (Matrix)
 *   set_buffer_property(channel, room, key, value)  (Elisp-side only)
 */

#pragma once

#include <glib-object.h>

G_BEGIN_DECLS

struct _PodModule;

/* Constructor — returns a PodModule* (so callers don't need to
 * include the full GObject-type boilerplate for this internal type). */
struct _PodModule *pod_cmacs_libreclaw_module_new (void);

/* Fire EVENT_NAME with EVENT_DATA (an a{sv}; a floating one is taken) on
 * every started instance.  Main thread. */
void pod_cmacs_libreclaw_module_emit (const gchar *event_name,
                                      GVariant    *event_data);

/* Whether a rule sent this message, which is asked once for each report
 * of a message sent or not sent: a rule does not hear of its own. */
gboolean pod_cmacs_libreclaw_module_sent_by_rule (const gchar *channel,
                                                  const gchar *room,
                                                  const gchar *body);

/* The app is going; what it has not reported it never will. */
void pod_cmacs_libreclaw_module_forget_sends (void);

G_END_DECLS
