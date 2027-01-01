/* cmacs-libregnum-lrgeditor.h --- host libregnum's lrgeditor shell in a view.
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * libregnum's editor application (`lrgeditor': menu bar, toolbar, docked
 * hierarchy / inspector / assets / console panels, scene viewport, play
 * session, IPC server) is an LrgEditorApp drawn on an LrgCanvas.  The
 * standalone program runs its own window loop; this host drives the same
 * object frame by frame instead -- input in, lrg_editor_app_process_frame(),
 * lrg_canvas_render() into the view's framebuffer -- so the whole editor
 * lives inside an Emacs window.
 *
 * TU split (same rule as the rest of cmacs/libregnum):
 *   - cmacs-libregnum-lrgeditor.c sees <libregnum.h> and never lisp.h;
 *   - cmacs-libregnum-lrgeditor-defuns.c sees lisp.h and never libregnum;
 *   - this header is plain C + GLib so both can include it.
 * The host is owned by the view's render context (render.c), which calls
 * _frame() and _draw() from its render_to_bgra path. */

#ifndef CMACS_LIBREGNUM_LRGEDITOR_H
#define CMACS_LIBREGNUM_LRGEDITOR_H

#include <glib.h>

G_BEGIN_DECLS

typedef struct CmacsLrgeditorHost CmacsLrgeditorHost;

/* Key phases for cmacs_lrgeditor_host_key(). */
#define CMACS_LRGEDITOR_KEY_PRESS   (0)
#define CMACS_LRGEDITOR_KEY_REPEAT  (1)
#define CMACS_LRGEDITOR_KEY_RELEASE (2)

/* Modifier bits, numerically identical to LrgInputModifiers. */
#define CMACS_LRGEDITOR_MOD_SHIFT (1u << 0)
#define CMACS_LRGEDITOR_MOD_CTRL  (1u << 1)
#define CMACS_LRGEDITOR_MOD_ALT   (1u << 2)
#define CMACS_LRGEDITOR_MOD_SUPER (1u << 3)

/* Mouse buttons, numerically identical to GrlMouseButton. */
#define CMACS_LRGEDITOR_BUTTON_LEFT   (0)
#define CMACS_LRGEDITOR_BUTTON_RIGHT  (1)
#define CMACS_LRGEDITOR_BUTTON_MIDDLE (2)

/* Lifetime.  _new needs a current GL context (the canvas loads fonts), so
 * it is called once the view's render context exists.  SETTINGS_PATH NULL
 * shares the standalone editor's $XDG_CONFIG_HOME/libregnum/editor.yaml.
 * RAY_TRACING FALSE draws levels that ask for ray tracing without it: its
 * first picture waits up to half a second on this thread.
 *
 * _free does not wait for running jobs (a render can take minutes): it
 * cancels them, and what their threads worked with is freed from cmacs's
 * main context when they end. */
extern CmacsLrgeditorHost *cmacs_lrgeditor_host_new (const char *settings_path,
                                                     gboolean ray_tracing,
                                                     char **error_msg);
extern void cmacs_lrgeditor_host_free (CmacsLrgeditorHost *self);

/* WAKE (DATA) is called from cmacs's main context, never from inside the
 * event, when something other than input asks for a new picture: a request
 * over the editor protocol was handled, or the document changed.  It may
 * draw. */
typedef void (*CmacsLrgeditorWakeFunc) (gpointer data);
extern void cmacs_lrgeditor_host_set_wake (CmacsLrgeditorHost *self,
                                           CmacsLrgeditorWakeFunc wake,
                                           gpointer data);

/* The LrgEditor the shell edits (an LrgEditor *, typed as a pointer so
 * this header stays libregnum-free).  Borrowed. */
extern gpointer cmacs_lrgeditor_host_get_editor (CmacsLrgeditorHost *self);

/* Documents.  _open takes a project directory (or its project.ryaml), a
 * level or prefab, a sequence, or any file a data editor handles (.rsong,
 * .rmat, .rbt, ...), routed as the shell's assets panel routes a double
 * click; a file inside another project opens that project first.
 * _can_open answers whether a FILE has such an editor (no host needed:
 * the answer comes from the file's format). */
extern gboolean cmacs_lrgeditor_host_open (CmacsLrgeditorHost *self,
                                           const char *path,
                                           char **error_msg);
extern gboolean cmacs_lrgeditor_host_can_open (const char *path);
/* TRUE if _open of PATH would replace the level being edited. */
extern gboolean cmacs_lrgeditor_host_open_replaces (CmacsLrgeditorHost *self,
                                                    const char *path);
extern gboolean cmacs_lrgeditor_host_new_project (CmacsLrgeditorHost *self,
                                                  const char *dir,
                                                  const char *name,
                                                  char **error_msg);

/* IPC: start libregnum's LrgEditorServer on this editor, so lrgeditorctl,
 * its MCP verbs and libregnum.el drive the embedded shell.  SOCKET_PATH
 * NULL lets the editor settings / libregnum pick one. */
extern gboolean cmacs_lrgeditor_host_start_server (CmacsLrgeditorHost *self,
                                                   const char *socket_path,
                                                   char **error_msg);
extern const char *cmacs_lrgeditor_host_socket_path (CmacsLrgeditorHost *self);

/* One request line of the editor protocol, handled in-process; the reply
 * line (g_free), or NULL.  Works without a socket. */
extern char *cmacs_lrgeditor_host_dispatch (CmacsLrgeditorHost *self,
                                            const char *line);

/* The same for a method that works for a while (substance.test): REPLY is
 * called once, on the main thread, with COOKIE and the reply line, or
 * with NULL and why there is none.  Maybe before this returns. */
typedef void (*CmacsLrgeditorReply) (guint64 cookie, const char *line,
                                     const char *error);
extern gboolean cmacs_lrgeditor_host_dispatch_async (CmacsLrgeditorHost *self,
                                                     const char *line,
                                                     CmacsLrgeditorReply reply,
                                                     guint64 cookie);

/* Input, in view (framebuffer) pixels.  Everything accumulates into the
 * next frame's LrgCanvasInput, so a press and release faster than a frame
 * are both seen. */
extern void cmacs_lrgeditor_host_pointer (CmacsLrgeditorHost *self,
                                          double x, double y);
extern void cmacs_lrgeditor_host_button (CmacsLrgeditorHost *self,
                                         int button, gboolean press,
                                         double x, double y);
extern void cmacs_lrgeditor_host_wheel (CmacsLrgeditorHost *self,
                                        double dx, double dy);
extern void cmacs_lrgeditor_host_key (CmacsLrgeditorHost *self,
                                      int grl_key, int phase, guint mods);
extern void cmacs_lrgeditor_host_text (CmacsLrgeditorHost *self,
                                       const char *utf8);
extern void cmacs_lrgeditor_host_set_modifiers (CmacsLrgeditorHost *self,
                                                guint mods);
extern void cmacs_lrgeditor_host_release_all (CmacsLrgeditorHost *self);

/* Called by the render context: _frame outside any texture bracket (the
 * viewport renders into its own target during it), _draw inside the
 * view FBO's BeginTextureMode bracket. */
extern void cmacs_lrgeditor_host_frame (CmacsLrgeditorHost *self,
                                        int width, int height);
extern void cmacs_lrgeditor_host_draw (CmacsLrgeditorHost *self);

/* TRUE once since the last call if the edited level changed or was
 * replaced -- the render context then refreshes the node map the older
 * cmacs-libregnum-editor-* DEFUNs address nodes through. */
extern gboolean cmacs_lrgeditor_host_take_level_changed (CmacsLrgeditorHost *self);

/* State and actions. */
extern gboolean cmacs_lrgeditor_host_is_playing (CmacsLrgeditorHost *self);
extern gboolean cmacs_lrgeditor_host_should_quit (CmacsLrgeditorHost *self);

/* What is in no file: the level and its sculpts, with TABS also pictures,
 * data files, scripts and the sequence.  (transfer full), never NULL for
 * a host. */
extern char **cmacs_lrgeditor_host_list_unsaved (CmacsLrgeditorHost *self,
                                                 gboolean tabs);

/* TRUE while something only frames carry forward goes on (a job, a film
 * drawn on the GPU, play, a voxel world streaming in, an animation). */
extern gboolean cmacs_lrgeditor_host_needs_frame (CmacsLrgeditorHost *self);

/* The clock while nothing is drawn: autosave and validation, no GL. */
extern void cmacs_lrgeditor_host_idle (CmacsLrgeditorHost *self);

/* libregnum's cache of generated assets, one for the whole process.
 * DIRECTORY (nullable) can only be chosen before the first use; MAX_BYTES 0
 * leaves the limit.  Returns the directory in use (borrowed). */
extern const char *cmacs_lrgeditor_asset_cache_configure (const char *directory,
                                                          gboolean enabled,
                                                          guint64 max_bytes);
extern gboolean cmacs_lrgeditor_asset_cache_get (guint64 *max_bytes);
extern gint64 cmacs_lrgeditor_host_last_input_us (CmacsLrgeditorHost *self);
extern const char *cmacs_lrgeditor_host_status (CmacsLrgeditorHost *self);
extern gboolean cmacs_lrgeditor_host_activate_action (CmacsLrgeditorHost *self,
                                                      const char *id);
/* NULL-terminated, (transfer full) list of the editor's action ids. */
extern char **cmacs_lrgeditor_host_list_actions (CmacsLrgeditorHost *self);

G_END_DECLS

#endif /* CMACS_LIBREGNUM_LRGEDITOR_H */
