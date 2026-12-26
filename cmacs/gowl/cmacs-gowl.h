/* cmacs-gowl.h — Gowl Wayland compositor integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Embeds gowl (GObject Wayland compositor) into CMacs so that Emacs
 * itself becomes the Wayland window manager.
 */

#ifndef CMACS_GOWL_H
#define CMACS_GOWL_H

#include <config.h>

#ifdef HAVE_CMACS_GOWL

#include <gowl.h>

/* Start the compositor dispatch thread. */
extern void cmacs_gowl_start_thread (void);
/* Install before mapping host windows, including early --gowl startup. */
extern void cmacs_gowl_install_close_protection (GowlCompositor *);
extern gboolean cmacs_gowl_load_default_modules (GowlCompositor *, GError **);
/* Hand cmacs's references to the compositor's config and module
   manager over to the compositor, so both go when it does, after its
   own teardown.  Both launch paths call it once both are set. */
extern void cmacs_gowl_hand_over_config_and_modules (GowlCompositor *);

/* Launch COMMAND (a shell-style command line, parsed with
 * g_shell_parse_argv -- no shell is involved) as a client of the running
 * compositor: WAYLAND_DISPLAY and the toolkit hints point at gowl's own
 * socket.  On success stores the child's pid in *PID and returns TRUE;
 * on failure sets *ERROR.  The one implementation behind `gowl-spawn',
 * the bacon/D-Bus/MCP Spawn dispatch and anything else that wants a
 * client started. */
extern gboolean cmacs_gowl_spawn_command (const gchar *command,
                                          GPid *pid, GError **error);

/* The running --gowl compositor, or NULL when gowl is not active.  Other
 * cmacs subsystems (e.g. cmacs-screensaver) use this to push raw frames into
 * the wallpaper / lock-screen sinks. */
extern GowlCompositor *cmacs_gowl_get_compositor (void);

/* Keybind action names <-> GowlAction values.
 *
 * gowl already registers every action as a GEnum with a nick
 * ("kill-client", "set-mfact", ...), so these resolve through
 * g_enum_get_value_by_nick/g_enum_get_value rather than repeating the
 * list.  A hand-written copy is how `codex-cli' ended up working in one
 * cmacs-ai surface and unknown in two others; the same shape of bug
 * here would be a new gowl action that binds from Elisp and not from
 * D-Bus, or vice versa.
 *
 * Underscores are accepted as well as hyphens, matching gowl's own YAML
 * parser, so `kill_client' and `kill-client' both resolve. */
extern gboolean cmacs_gowl_action_from_name (const gchar *name,
                                             gint *out_action);

/* The canonical nick for ACTION, or NULL when it is not a known value.
 * Returned string is owned by the enum class and must not be freed. */
extern const gchar *cmacs_gowl_action_to_name (gint action);

/* Lock/unlock the compositor dispatch mutex.  Scene-graph mutations from a
 * thread other than the gowl dispatch thread (e.g. the screensaver frame
 * pump on the Emacs main thread) MUST be wrapped in these to avoid racing
 * the compositor's render/dispatch.  The lock is recursive. */
extern void cmacs_gowl_lock (void);
extern void cmacs_gowl_unlock (void);

/* The monitor a command with none named acts on: the focused window's,
 * else the selected one.  NULL when there is none.  Call it, and use the
 * answer, under the gowl lock. */
extern GowlMonitor *cmacs_gowl_focused_monitor (void);

/* Lock the session as `gowl-lock' does: the configured lock program, or
 * the screenlock module with a PAM service.  Takes the (recursive) gowl
 * lock itself; signals nothing, FALSE with ERROR set on failure. */
extern gboolean cmacs_gowl_lock_session (GError **error);

/* Read gowl.yaml from its search path into the running config and apply
 * it, keeping what Lisp added on top.  *READ is FALSE when the config
 * says cmacs must not evaluate that file.  Takes the gowl lock itself;
 * signals nothing, FALSE with ERROR set when the file does not parse.
 * `gowl-config-reloaded-hook' runs from the main loop afterwards. */
extern gboolean cmacs_gowl_reload_from_search_path (gboolean *read,
                                                    GError **error);

/* For --gowl's main(), before the dispatch thread runs: point the lock
 * command at the gowl-lock this build has and get the in-process lock
 * ready; and keep what a compiled gowl config.c added across a reload
 * (N_BINDS and N_RULES are the counts before it ran). */
extern void cmacs_gowl_early_start_lock (void);
extern void cmacs_gowl_record_c_config (GowlConfig *config, guint n_binds,
                                        guint n_rules);

/* Inhibit parent compositor keyboard shortcuts (nested mode). */
extern void cmacs_gowl_inhibit_parent_shortcuts (GowlCompositor *comp);

/* Whether a live compositor already owns this seat, deciding the
   wlroots backend.  Probes rather than trusting the environment: a
   socket file or a display name left behind by a dead session would
   otherwise nest us inside nothing.  Clears any dead WAYLAND_DISPLAY /
   DISPLAY it finds, and sets WLR_BACKENDS=wayland when nested. */
extern gboolean cmacs_gowl_detect_nested (void);

/* Xwidget integration callbacks — called from xwidget.c for gowl type. */
struct xwidget;
#include <gtk/gtk.h>
extern void cmacs_gowl_xwidget_setup (struct xwidget *xw,
                                       GtkWidget *view_widget,
                                       struct frame *frame);
extern void cmacs_gowl_xwidget_teardown (struct xwidget *xw);
extern gboolean cmacs_gowl_xwidget_draw_cb (GtkWidget *widget,
                                             cairo_t *cr,
                                             gpointer data);
extern gboolean cmacs_gowl_xwidget_event_cb (GtkWidget *widget,
                                              GdkEvent *event,
                                              gpointer data);

/* Focus helpers — called from the event forwarder in xwidget.c. */
extern void cmacs_gowl_xwidget_keyboard_enter (struct xwidget *xw);
extern void cmacs_gowl_xwidget_keyboard_leave (void);

/* Return the GtkWidget from an xwidget's gowl embed view, or NULL when
   there is no view, or its widget went with the frame it was in. */
extern GtkWidget *cmacs_gowl_xwidget_get_widget (struct xwidget *xw);

/* The two names a compiled C config expects to resolve against the
   embedding process: standalone gowl defines them in its main.c, cmacs
   defines them in cmacs-gowl.c.  Declared here rather than only defined
   there, so the definitions have a prototype.

   cmacs_gowl_compositor is deliberately NOT repeated here -- it is
   declared in cmacs-eval-dispatch.h, and a second declaration is a
   redundant redeclaration in every file that sees both. */
extern GowlCompositor *gowl_compositor;
extern GowlConfig     *gowl_config;

#endif /* HAVE_CMACS_GOWL */
#endif /* CMACS_GOWL_H */
