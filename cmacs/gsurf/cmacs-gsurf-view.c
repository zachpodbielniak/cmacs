/* cmacs-gsurf-view.c --- per-buffer gsurf view + live GTK embed.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Owns the buffer <-> GsurfView registry and the xwidget-style live
 * embed: each view's native WebKitGTK widget is parented into the pgtk
 * frame's GtkFixed (FRAME_GTK_WIDGET) and moved/sized to cover the
 * window body showing the buffer.  This is the one translation unit
 * that touches GTK directly; gsurf.h is itself GTK-free, so including
 * it alongside gtk/gtk.h + pgtkterm.h is safe (no type clashes).
 *
 * GsurfView signals are bridged to Emacs abnormal hooks
 * (cmacs-gsurf-{load,uri,title}-changed-functions) through the safe
 * dispatch layer so page events can drive Lisp. */

#include <config.h>

#ifdef HAVE_CMACS_GSURF

#include "lisp.h"
#include "buffer.h"
#include "frame.h"
#include "blockinput.h"
#include "cmacs-gsurf.h"
#include "cmacs-gsurf-internal.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"

#include <gsurf/gsurf.h>
#include <gtk/gtk.h>
#include <gdk/gdkkeysyms.h>

#ifdef HAVE_CMACS_GSURF_LRG
/* The libregnum backend's view (no GTK widget; rendered to a GrlTexture and
   composited by lrgterm).  Only the LRG-specific helpers below touch it. */
#include <gsurf/backend/lrg/gsurf-lrg-view.h>
#endif

#ifdef HAVE_PGTK
#include "pgtkterm.h"
#endif

/* ── View struct ────────────────────────────────────────────────────── */

struct CmacsGsurfView
{
  Lisp_Object  buffer;       /* GC-rooted via Vcmacs_gsurf__buffers */
  guint        view_id;
  GsurfView   *view;         /* owned ref (gsurf_view_new) */
  GtkWidget   *widget;       /* native WebKitGTK widget (owned by view) */
  GtkWidget   *parent_fixed; /* current FRAME_GTK_WIDGET it sits in, or NULL */
  gboolean     offscreen;    /* headless: parked far off-area in the
                                frame's GtkFixed so WebKit runs JS but the
                                view is never visible (gsurf-lite) */
  gboolean     shown;
  /* Our explicit focus intent.  The web widget is created NON-focusable
   * (gtk_widget_set_can_focus FALSE) so a page that autofocuses an
   * element (DuckDuckGo's search box, etc.) cannot steal the GtkWindow's
   * keyboard focus from the Emacs edit widget -- by default Emacs (and
   * evil's SPC leader, C-w, M-x, ...) keeps every key.  `focused' is set
   * only when WE deliberately hand keys to the page (focus_page/follow),
   * which is the one moment we flip can_focus TRUE + grab.  Tracking our
   * own intent here (rather than querying gtk_widget_has_focus on the
   * outer widget, which lies when a descendant holds focus) makes the
   * Elisp focus logic reliable. */
  gboolean     focused;

  /* TRUE only while cmacs_gsurf_view_send_input is delivering synthetic
   * (agent / command) input to the page.  on_view_key_press then lets the
   * key straight through to WebKit: it is page input, not a command for
   * the modal module, and it must not trip the "page grabbed focus behind
   * our back" safety net or the Escape handoff. */
  gboolean     injecting;

  /* A title or URI change was kept from Emacs because the page is under
   * a secret hold; the committed load that ends the hold pushes the new
   * ones (on_load_changed).  */
  gboolean     push_pending;

  /* libregnum (--lrg) backend: there is no GtkWidget; the page is rendered
   * to a GrlTexture and composited by lrgterm into the buffer's window rect.
   * `is_lrg' selects that path in place/hide/focus/etc.; lrg_w/lrg_h are the
   * last window-body size the page was laid out at. */
  gboolean     is_lrg;
  int          lrg_w;
  int          lrg_h;
#ifdef HAVE_CMACS_GSURF_LRG
  struct cmacs_gsurf_lrg_page lrg_page;
#endif
};

/* ── Registries ─────────────────────────────────────────────────────── */

static GHashTable  *cmacs_gsurf__views   = NULL;  /* id -> CmacsGsurfView* */
static GHashTable  *cmacs_gsurf__by_view = NULL;  /* GsurfView* -> CmacsGsurfView* */
static guint        cmacs_gsurf__next_id = 1;
static Lisp_Object  Vcmacs_gsurf__buffers;        /* buffer -> make_uint(id) */

Lisp_Object *cmacs_gsurf__buffers_root (void);
Lisp_Object *
cmacs_gsurf__buffers_root (void)
{
  return &Vcmacs_gsurf__buffers;
}

static void
registry_init (void)
{
  if (!cmacs_gsurf__views)
    cmacs_gsurf__views = g_hash_table_new (g_direct_hash, g_direct_equal);
  if (!cmacs_gsurf__by_view)
    cmacs_gsurf__by_view = g_hash_table_new (g_direct_hash, g_direct_equal);
  if (NILP (Vcmacs_gsurf__buffers))
    Vcmacs_gsurf__buffers = CALLN (Fmake_hash_table, QCtest, Qeq);
}

bool
cmacs_gsurf_registry_empty_p (void)
{
  return !cmacs_gsurf__views
    || g_hash_table_size (cmacs_gsurf__views) == 0;
}

/* ── Signal -> Emacs hook bridge ────────────────────────────────────── */

/* Forward decl: defined in the focus section below.  on_load_changed
 * re-asserts the non-focusable subtree because WebKit rebuilds its
 * focusable WebKitWebViewBase on each navigation (and may autofocus a
 * page element), which would otherwise re-steal the keyboard. */
static void set_webview_focusable (CmacsGsurfView *v, gboolean can);

static void
run_hook2 (const char *hook, Lisp_Object buffer, Lisp_Object arg)
{
  cmacs_dispatch_safe_call3 (intern ("run-hook-with-args"),
                             intern (hook), buffer, arg);
}

/* Like run_hook2 but for a buffer-only abnormal hook (no extra arg). */
static void
run_hook1 (const char *hook, Lisp_Object buffer)
{
  cmacs_dispatch_safe_call2 (intern ("run-hook-with-args"),
                             intern (hook), buffer);
}

/* Escape STR into a freshly g_malloc'd Elisp double-quoted string literal
 * (backslash + double-quote escaped).  Used to embed a URI safely into a
 * deferred Elisp form for cmacs_gsurf_emacs_eval_async.  Caller g_free's. */
static char *
el_string (const char *str)
{
  GString *s = g_string_new ("\"");
  for (const char *p = str ? str : ""; *p; p++)
    {
      if (*p == '\\' || *p == '"')
        g_string_append_c (s, '\\');
      g_string_append_c (s, *p);
    }
  g_string_append_c (s, '"');
  return g_string_free (s, FALSE);
}

/* Whether what V's page says about itself must stay out of Emacs.  A
 * script of the page can put a typed secret in the title, the URI or a
 * link, and from a hook that would reach the buffer name, the journal and
 * the D-Bus event stream: the same read the secret-hold gate refuses.  */
static gboolean
page_text_held (CmacsGsurfView *v)
{
  if (!cmacs_gsurf_view_secret_held (v))
    return FALSE;
  v->push_pending = TRUE;
  return TRUE;
}

static void
on_uri_changed (GsurfView *view, const gchar *uri, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  if (page_text_held (v)) return;
  run_hook2 ("cmacs-gsurf-uri-changed-functions", v->buffer,
             build_string (uri ? uri : ""));
}

static void
on_title_changed (GsurfView *view, const gchar *title, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  if (page_text_held (v)) return;
  run_hook2 ("cmacs-gsurf-title-changed-functions", v->buffer,
             build_string (title ? title : ""));
}

static void
on_load_changed (GsurfView *view, gint event, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;

  /* Unless the user explicitly handed the page the keyboard, re-assert
   * the non-focusable subtree on every load: WebKit rebuilds its
   * WebKitWebViewBase and a page may autofocus an element (DuckDuckGo's
   * search box), which would otherwise grab the toplevel's focus away
   * from Emacs and make keys (SPC leader, C-w, ...) scroll the page. */
  if (!v->focused)
    {
      block_input ();
      set_webview_focusable (v, FALSE);
      if (v->widget
          && (gtk_widget_has_focus (v->widget)
              || gtk_widget_is_focus (v->widget)))
        {
          GtkWidget *fixed = v->parent_fixed
            ? v->parent_fixed : gtk_widget_get_parent (v->widget);
          if (fixed) gtk_widget_grab_focus (fixed);
        }
      unblock_input ();
    }

  /* This commit ended a secret hold: say what the new document is.  */
  if (event == GSURF_LOAD_COMMITTED && v->push_pending
      && !cmacs_gsurf_view_secret_held (v))
    {
      v->push_pending = FALSE;
      on_uri_changed (v->view, gsurf_view_get_uri (v->view), v);
      on_title_changed (v->view, gsurf_view_get_title (v->view), v);
    }

  /* GsurfLoadEvent: 0 started, 1 redirected, 2 committed, 3 finished. */
  const char *sym;
  switch (event)
    {
    case 0:  sym = "started";   break;
    case 2:  sym = "committed"; break;
    case 3:  sym = "finished";  break;
    default: sym = "changed";   break;
    }
  run_hook2 ("cmacs-gsurf-load-changed-functions", v->buffer, intern (sym));
}

/* The link URI under the pointer (or "" when the pointer leaves a link). */
static void
on_hovered_uri_changed (GsurfView *view, const gchar *uri, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  if (cmacs_gsurf_view_secret_held (v)) return;
  run_hook2 ("cmacs-gsurf-hovered-uri-changed-functions", v->buffer,
             build_string (uri ? uri : ""));
}

/* Estimated load progress, 0.0 .. 1.0. */
static void
on_progress_changed (GsurfView *view, gdouble progress, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  run_hook2 ("cmacs-gsurf-progress-changed-functions", v->buffer,
             make_float (progress));
}

/* The web content process crashed / was killed. */
static void
on_web_process_terminated (GsurfView *view, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  run_hook1 ("cmacs-gsurf-crashed-functions", v->buffer);
}

/* The page favicon changed. */
static void
on_favicon_changed (GsurfView *view, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  run_hook1 ("cmacs-gsurf-favicon-changed-functions", v->buffer);
}

/* A popup / new-window request (target=_blank, window.open, middle-click).
 * Returning a live popup GsurfView from inside WebKit's `create' emission
 * is unsafe: the returned view must be brand-new + unrealized for WebKit to
 * take over, and we cannot create an Emacs buffer + view synchronously
 * inside a GLib-dispatched signal (it would re-enter the command loop / GC
 * during emission).  So block the WebKit-managed popup (return NULL) and
 * async-open a normal gsurf buffer with the requested URI instead. */
static GsurfView *
on_create_view (GsurfView *view, const gchar *uri, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer))
    return NULL;
  if (uri && *uri)
    {
      char *lit  = el_string (uri);
      /* Pass the opener's gsurf view id so the popup buffer is created
       * with this view as its opener (tab tree + the containers module's
       * inherit_opener).  An id, not a buffer: the form runs later, from
       * an idle, and the opener may be gone by then. */
      char *form = g_strdup_printf ("(cmacs-gsurf--open-popup %s %" G_GUINT64_FORMAT ")",
                                    lit, gsurf_view_get_id (v->view));
      cmacs_gsurf_emacs_eval_async (form);
      g_free (form);
      g_free (lit);
    }
  return NULL;
}

/* "Open Link in New Tab" from the page context menu (and any module that
 * calls gsurf_view_request_new_view).  The standalone gsurf binary opens a
 * child tab; cmacs opens a child *buffer*.  As with create-view, a buffer
 * cannot be made synchronously inside the GLib-dispatched emission, so the
 * request is deferred to an idle as an Elisp form carrying the URI, the
 * BACKGROUND flag and the opener's view id.  Returning TRUE tells the
 * (true-handled) accumulator that the request was taken. */
static gboolean
on_new_view_requested (GsurfView *view, const gchar *uri, gboolean background,
                       gpointer user)
{
  CmacsGsurfView *v = user;
  (void) view;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer) || !uri || !*uri)
    return FALSE;
  char *lit  = el_string (uri);
  char *form = g_strdup_printf ("(cmacs-gsurf--open-child %s %s %" G_GUINT64_FORMAT ")",
                                lit, background ? "t" : "nil",
                                gsurf_view_get_id (v->view));
  cmacs_gsurf_emacs_eval_async (form);
  g_free (form);
  g_free (lit);
  return TRUE;
}

/* GsurfView:editing changed: a DOM editable element gained or lost focus
 * in the page.  Drives the per-buffer INSERT indicator in the mode line. */
static void
on_editing_notify (GObject *obj, GParamSpec *pspec, gpointer user)
{
  CmacsGsurfView *v = user;
  (void) pspec;
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer)) return;
  run_hook2 ("cmacs-gsurf-editing-changed-functions", v->buffer,
             gsurf_view_get_editing (GSURF_VIEW (obj)) ? Qt : Qnil);
}

/* ── Focus handoff ──────────────────────────────────────────────────────
 *
 * The live WebKitGTK child grabs GTK keyboard focus when shown or
 * clicked; once it has focus, Emacs's key handling (and therefore evil,
 * C-w, C-x, M-x, ...) never sees keystrokes.  We make focus explicit:
 *   - On the first placement we hand focus back to the frame's edit
 *     widget, so a freshly-opened gsurf buffer is in Emacs/evil control
 *     (the page is shown but not capturing keys).
 *   - Escape pressed in the page returns focus to Emacs (see the
 *     key-press handler) and asks evil to drop to normal state.
 *   - Elisp window-selection hooks call cmacs_gsurf_release_focus when
 *     the user moves to a non-gsurf window, so leaving the buffer (even
 *     by mouse) always restores Emacs keyboard control.
 * The page is (re)focused only on an explicit click or
 * `cmacs-gsurf-focus-page'. */

/* Set can-focus on a widget AND every descendant.  Crucial for WebKit:
 * a WebKitWebView is a GtkContainer whose actual key-consuming widget is
 * an internal WebKitWebViewBase DESCENDANT, so `can_focus(FALSE)' on the
 * outer widget alone does NOT stop the page from grabbing the toplevel's
 * keyboard focus (the descendant is still focusable).  Toggling the whole
 * subtree is what actually keeps keys with Emacs by default. */
static void
set_focusable_cb (GtkWidget *child, gpointer can)
{
  gtk_widget_set_can_focus (child, GPOINTER_TO_INT (can));
  if (GTK_IS_CONTAINER (child))
    gtk_container_forall (GTK_CONTAINER (child), set_focusable_cb, can);
}

static void
set_webview_focusable (CmacsGsurfView *v, gboolean can)
{
  if (!v || !v->widget) return;
  gtk_widget_set_can_focus (v->widget, can);
  if (GTK_IS_CONTAINER (v->widget))
    gtk_container_forall (GTK_CONTAINER (v->widget), set_focusable_cb,
                          GINT_TO_POINTER (can));
}

/* Make V's web widget subtree non-focusable so it cannot capture the
 * GtkWindow's keyboard focus, then (if it somehow holds it) hand focus
 * back to the frame edit widget (its GtkFixed parent == FRAME_GTK_WIDGET).
 * Safe to call from a GTK signal handler: it touches no Lisp. */
static void
release_to_emacs (CmacsGsurfView *v)
{
  if (!v) return;
  set_webview_focusable (v, FALSE);
  v->focused = FALSE;
  GtkWidget *fixed = v->parent_fixed;
  if (fixed == NULL && v->widget)
    fixed = gtk_widget_get_parent (v->widget);
  if (fixed != NULL)
    gtk_widget_grab_focus (fixed);
}

/* Translate a GDK modifier mask to gsurf's GsurfKeyMod flags. */
static guint
translate_mods (guint state)
{
  guint m = GSURF_MOD_NONE;
  if (state & GDK_SHIFT_MASK)   m |= GSURF_MOD_SHIFT;
  if (state & GDK_CONTROL_MASK) m |= GSURF_MOD_CTRL;
  if (state & GDK_MOD1_MASK)    m |= GSURF_MOD_ALT;
  if (state & GDK_SUPER_MASK)   m |= GSURF_MOD_SUPER;
  return m;
}

static gboolean
on_view_key_press (GtkWidget *w, GdkEventKey *ev, gpointer user)
{
  CmacsGsurfView *v = user;
  GsurfModuleManager *mgr = gsurf_module_manager_get_default ();
  guint mods = translate_mods (ev->state);
  gboolean has_mod =
    (mods & (GSURF_MOD_CTRL | GSURF_MOD_ALT | GSURF_MOD_SUPER)) != 0;
  gboolean is_escape = (ev->keyval == GDK_KEY_Escape);
  (void) w;

  /* Synthetic input from cmacs_gsurf_view_send_input: hand it to WebKit
   * untouched (no module dispatch, no Escape handoff, no safety net). */
  if (v->injecting)
    return FALSE;

  /* Escape ALWAYS hands control back to Emacs/evil -- it is the
   * universal "return to the editor" gesture and must never be swallowed
   * by a module.  We still dispatch it to the modules first so the modal
   * module can clean up (clear a link-hint overlay, leave INSERT mode,
   * blur a focused field), but we IGNORE whether it consumed the event
   * and unconditionally pull GTK focus back to the frame (no Lisp --
   * safe here) + schedule an idle that drops evil to normal state.
   *
   * This is the fix for "after Esc, Space still scrolls the page": the
   * modal module consumes Escape in both NORMAL and INSERT modes, so
   * dispatching-then-returning left focus on the WebKit widget and the
   * page kept receiving keys (Space = scroll).  Returning focus here
   * unconditionally guarantees one Escape is enough. */
  if (is_escape)
    {
      gsurf_module_manager_dispatch_key_event (
        mgr, v->view, ev->keyval, ev->hardware_keycode, mods,
        GSURF_MODE_NORMAL);
      /* If a page field still has DOM focus (the modal module may already
       * have blurred it), leave it the way gsurf's own Escape binding
       * does: blur document.activeElement and clear the editing state at
       * once, so the INSERT indicator drops with this key rather than one
       * asynchronous focusout report later.  JS only -- no GTK focus. */
      if (v->view && gsurf_view_get_editing (v->view))
        gsurf_view_blur_editable (v->view);
      release_to_emacs (v);
      cmacs_gsurf_emacs_eval_async ("(cmacs-gsurf--on-escape)");
      return TRUE;
    }

  /* Safety net: a key reached the web widget although we never handed it
   * focus (the page grabbed GTK focus behind our back despite
   * can_focus=FALSE -- shouldn't happen, but WebKit is large).  Bounce
   * focus back to Emacs and swallow this one key rather than let the page
   * act on it; the next key then reaches Emacs normally. */
  if (!v->focused)
    {
      release_to_emacs (v);
      return TRUE;
    }

  /* While the page is "typing" -- a DOM editable element is focused, or
   * the modal module is in INSERT passthrough -- bare keys must reach
   * the page and not be consumed by an input-handler module.  Modified
   * keys still dispatch (shortcuts). */
  gboolean passthrough =
    gsurf_module_manager_get_input_passthrough (mgr)
    || (v->view && gsurf_view_get_editing (v->view));

  if (!(passthrough && !has_mod))
    {
      /* Give the input-handler modules (modal: hjkl scroll, f link
       * hints, i insert; tabs; ...) first crack at the key.  This is the
       * dispatch the standalone gsurf binary runs from its window key
       * handler -- cmacs runs it here because it parents the raw
       * GsurfView with no GsurfWindow, so without this the modal module
       * never sees a keystroke (hjkl/f do nothing). */
      if (gsurf_module_manager_dispatch_key_event (
            mgr, v->view, ev->keyval, ev->hardware_keycode, mods,
            GSURF_MODE_NORMAL))
        return TRUE;
    }

  return FALSE;
}

/* ── Construction / destruction ─────────────────────────────────────── */

CmacsGsurfView *
cmacs_gsurf_view_new (Lisp_Object buffer)
{
  return cmacs_gsurf_view_new_full (buffer, NULL, NULL, NULL);
}

/* Create BUFFER's view with gsurf's identity metadata: OPENER (the view it
 * was opened from, or NULL) is recorded for the tab/buffer tree and lets
 * the containers module keep a link in its opener's container;
 * CONTAINER_ID (NULL, a container id, "temporary" or "default") requests
 * the browsing container -- the registry's resolver has the final say;
 * URI is only a placement hint for that resolver (it is not loaded).
 * WebKit fixes a view's session at construction, so the container can
 * never change afterwards. */
CmacsGsurfView *
cmacs_gsurf_view_new_full (Lisp_Object buffer, CmacsGsurfView *opener,
                           const char *container_id, const char *uri)
{
  CHECK_BUFFER (buffer);
  registry_init ();

  GsurfView *gv = gsurf_view_new_full (opener ? opener->view : NULL,
                                       (container_id && *container_id)
                                       ? container_id : NULL,
                                       (uri && *uri) ? uri : NULL,
                                       FALSE);
  if (gv == NULL)
    return NULL;

  GsurfConfig *cfg = cmacs_gsurf_config ();
  if (cfg != NULL && cfg->settings != NULL)
    gsurf_view_apply_settings (gv, cfg->settings);

  GtkWidget *w = (GtkWidget *) gsurf_view_get_native_widget (gv);

#ifdef HAVE_CMACS_GSURF_LRG
  gboolean is_lrg = GSURF_IS_LRG_VIEW (gv);
#else
  gboolean is_lrg = FALSE;
#endif

  /* GTK backends embed a real native widget; the LRG backend has none
   * (it composites a GrlTexture).  Only the GTK path requires a widget. */
  if (w == NULL && !is_lrg)
    {
      g_object_unref (gv);
      return NULL;
    }

  CmacsGsurfView *v = g_new0 (CmacsGsurfView, 1);
  v->buffer  = buffer;
  v->view    = gv;
  v->widget  = (w != NULL) ? g_object_ref_sink (w) : NULL;
  v->is_lrg  = is_lrg;
  v->view_id = cmacs_gsurf__next_id++;

  g_signal_connect (gv, "uri-changed",   G_CALLBACK (on_uri_changed),   v);
  g_signal_connect (gv, "title-changed", G_CALLBACK (on_title_changed), v);
  g_signal_connect (gv, "load-changed",  G_CALLBACK (on_load_changed),  v);
  /* The previously-dropped signals: link hover, load progress, web-process
   * crash, favicon, and popup/new-window requests.  All are on GV
   * (== v->view) with data V, so g_signal_handlers_disconnect_by_data
   * (v->view, v) in cmacs_gsurf_view_destroy tears them down. */
  g_signal_connect (gv, "hovered-uri-changed",
                    G_CALLBACK (on_hovered_uri_changed), v);
  g_signal_connect (gv, "progress-changed",
                    G_CALLBACK (on_progress_changed), v);
  g_signal_connect (gv, "web-process-terminated",
                    G_CALLBACK (on_web_process_terminated), v);
  g_signal_connect (gv, "favicon-changed",
                    G_CALLBACK (on_favicon_changed), v);
  g_signal_connect (gv, "create-view",
                    G_CALLBACK (on_create_view), v);
  /* "Open Link in New Tab" -> a child buffer; DOM editing state -> the
   * mode-line INSERT indicator.  Same data V, so the destroy-time
   * disconnect_by_data (v->view, v) covers both. */
  g_signal_connect (gv, "new-view-requested",
                    G_CALLBACK (on_new_view_requested), v);
  g_signal_connect (gv, "notify::editing",
                    G_CALLBACK (on_editing_notify), v);

  /* A view in a non-default container browses in its own WebKitWebContext,
   * whose downloads never reach the default context's handler.  Track the
   * view's session too (idempotent per session; NULL = the default one). */
  cmacs_gsurf_downloads_track_session (gsurf_view_get_session (gv));

  /* GTK-backend-only widget wiring.  The LRG backend has no GtkWidget:
   * input is injected by lrgterm into the page (cmacs-gsurf-lrg.c), focus is
   * an explicit gsurf_lrg_view_set_focus(), and permissions flow through the
   * gsurf module manager inside the LRG view. */
  if (v->widget != NULL)
    {
      /* Intercept Escape on the web widget so the user can always hand
       * control back to Emacs/evil.  Connected non-after so it runs before
       * WebKit's own key handling. */
      gtk_widget_add_events (v->widget, GDK_KEY_PRESS_MASK);
      g_signal_connect (v->widget, "key-press-event",
                        G_CALLBACK (on_view_key_press), v);

      /* Permission requests (geolocation, notifications, camera/mic, ...).
       * Connected on the native WebKitWebView (== v->widget in WK2GTK 4.1)
       * with data V; cmacs_gsurf_view_destroy disconnects by data on
       * v->widget before unreffing it, so no callback fires on a freed view. */
      cmacs_gsurf_permissions_attach (v->widget, v);

      /* Create the web widget NON-focusable: by default keyboard focus stays
       * with the Emacs frame, so SPC (the evil/Doom leader), C-w, M-x, etc.
       * all work in a gsurf buffer.  A page that autofocuses an element
       * cannot grab keys because gtk_widget_grab_focus is a no-op on a
       * non-focusable widget.  We flip this TRUE only on explicit
       * focus_page/follow; pointer events (clicks, scroll wheel, link nav)
       * are delivered regardless of focusability, so mouse browsing still
       * works fully.  Press `i'/RET to type into the page.  Recurse into the
       * subtree: a WebKitWebView's key-consuming widget is a descendant
       * (WebKitWebViewBase), so the outer widget alone is not enough. */
      set_webview_focusable (v, FALSE);
    }

  g_hash_table_insert (cmacs_gsurf__views,
                       GUINT_TO_POINTER (v->view_id), v);
  g_hash_table_insert (cmacs_gsurf__by_view, gv, v);
  Fputhash (buffer, make_uint (v->view_id), Vcmacs_gsurf__buffers);
  return v;
}

/* ── Offscreen (headless) views ────────────────────────────────────── *
 *
 * gsurf-lite renders a page with no on-screen widget: the post-JS DOM is
 * extracted and re-rendered as Emacs text via shr.
 *
 * WebKit only spawns its web process / lays out / runs JavaScript once
 * its widget is realized inside a real on-screen GtkWindow.  A pure
 * GtkOffscreenWindow does NOT start it (verified empirically: the
 * run-javascript callback never fires), so instead we park the widget in
 * the selected frame's GtkFixed at a normal viewport size but far below
 * the visible area, where GTK clips it away.  It is realized (so it runs
 * JS with a real 1280x1024 viewport -- important for real sites' layout)
 * yet never visible, and it is never resized to a window rect
 * (cmacs_gsurf_view_place / _hide are no-ops for offscreen views), so it
 * can never cover the rendered text. */

#define CMACS_GSURF_OFFSCREEN_X 0
#define CMACS_GSURF_OFFSCREEN_Y 100000   /* below any plausible frame */
#define CMACS_GSURF_OFFSCREEN_W 1280
#define CMACS_GSURF_OFFSCREEN_H 1024

#ifdef HAVE_PGTK
/* Park V's widget in frame F, out of sight but realized.  */
static void
park_offscreen (CmacsGsurfView *v, struct frame *f)
{
  GtkWidget *fixed = FRAME_GTK_WIDGET (f);
  GtkWidget *cur;

  if (fixed == NULL || !GTK_IS_FIXED (fixed))
    return;
  block_input ();
  v->offscreen = TRUE;
  cur = gtk_widget_get_parent (v->widget);
  if (cur != fixed)
    {
      if (cur != NULL)
        gtk_container_remove (GTK_CONTAINER (cur), v->widget);
      gtk_fixed_put (GTK_FIXED (fixed), v->widget,
                     CMACS_GSURF_OFFSCREEN_X, CMACS_GSURF_OFFSCREEN_Y);
      v->parent_fixed = fixed;
    }
  else
    gtk_fixed_move (GTK_FIXED (fixed), v->widget,
                    CMACS_GSURF_OFFSCREEN_X, CMACS_GSURF_OFFSCREEN_Y);
  gtk_widget_set_size_request (v->widget,
                               CMACS_GSURF_OFFSCREEN_W, CMACS_GSURF_OFFSCREEN_H);
  /* Showing it inside the already-realized frame realizes the widget ->
     WebKit spawns its web process and starts running JS / laying out. */
  gtk_widget_show (v->widget);
  v->shown = TRUE;
  set_webview_focusable (v, FALSE);
  unblock_input ();
}

/* A top-level pgtk frame to park a widget in, not EXCEPT; the selected
   one when it will do.  NULL when there is none.  */
static struct frame *
parking_frame (struct frame *except)
{
  struct frame *sf = SELECTED_FRAME ();
  Lisp_Object tail, frame;

  if (sf != NULL && sf != except && FRAME_LIVE_P (sf) && FRAME_PGTK_P (sf))
    return sf;
  FOR_EACH_FRAME (tail, frame)
    {
      struct frame *f = XFRAME (frame);

      if (f != except && FRAME_LIVE_P (f) && FRAME_PGTK_P (f)
          && FRAME_PARENT_FRAME (f) == NULL && !FRAME_TOOLTIP_P (f))
        return f;
    }
  return NULL;
}
#endif

/* An offscreen view whose frame went away while no other could take it is
   not realized: give it a home again before it is asked to load.  */
static void
ensure_parked (CmacsGsurfView *v)
{
#ifdef HAVE_PGTK
  if (v != NULL && v->offscreen && !v->is_lrg && v->widget != NULL
      && gtk_widget_get_parent (v->widget) == NULL)
    {
      struct frame *f = parking_frame (NULL);

      if (f != NULL)
        park_offscreen (v, f);
    }
#else
  (void) v;
#endif
}

/* FRAME is about to be deleted.  GTK destroys the widgets in it, and with
   a WebKitWebView its page: take ours out first.  The next
   `cmacs-gsurf-place' puts a view in whatever frame shows its buffer; an
   offscreen one moves to another frame now.  */
void
cmacs_gsurf_frame_going (Lisp_Object frame)
{
#ifdef HAVE_PGTK
  struct frame *f = XFRAME (frame);
  GtkWidget *fixed;
  GHashTableIter it;
  gpointer val;

  if (!cmacs_gsurf__views || !FRAME_LIVE_P (f) || !FRAME_PGTK_P (f))
    return;
  fixed = FRAME_GTK_WIDGET (f);
  if (fixed == NULL)
    return;
  block_input ();
  g_hash_table_iter_init (&it, cmacs_gsurf__views);
  while (g_hash_table_iter_next (&it, NULL, &val))
    {
      CmacsGsurfView *v = val;
      struct frame *to;

      if (v == NULL || v->widget == NULL
          || gtk_widget_get_parent (v->widget) != fixed)
        continue;
      set_webview_focusable (v, FALSE);
      v->focused = FALSE;
      gtk_container_remove (GTK_CONTAINER (fixed), v->widget);
      v->parent_fixed = NULL;
      v->shown = FALSE;
      if (v->offscreen && (to = parking_frame (f)) != NULL)
        park_offscreen (v, to);
    }
  unblock_input ();
#else
  (void) frame;
#endif
}

void
cmacs_gsurf_view_make_offscreen (CmacsGsurfView *v)
{
  if (v == NULL || v->offscreen)
    return;
#ifdef HAVE_CMACS_GSURF_LRG
  if (v->is_lrg)
    {
      /* The LRG engine already renders into an offscreen surface and runs
       * JS without being composited; mark offscreen so place/hide are
       * no-ops and lrgterm never draws this view's texture. */
      v->offscreen = TRUE;
      return;
    }
#endif
  if (v->widget == NULL)
    return;
#ifdef HAVE_PGTK
  struct frame *f = SELECTED_FRAME ();
  if (f == NULL || !FRAME_LIVE_P (f) || !FRAME_PGTK_P (f))
    return;
  park_offscreen (v, f);
#endif
}

bool
cmacs_gsurf_view_offscreen_p (CmacsGsurfView *v)
{
  return v != NULL && v->offscreen;
}

void
cmacs_gsurf_view_destroy (CmacsGsurfView *v)
{
  if (!v) return;

  block_input ();
  /* Whatever the backend: V is the data of every handler on the view, and
     gsurf may keep the view for a while after this. */
  if (v->view != NULL)
    g_signal_handlers_disconnect_by_data (v->view, v);
  if (v->widget != NULL)
    {
      /* Also disconnect handlers placed on the native web widget itself
       * (key-press, permission-request, and the Phase-3 JS message handler)
       * before it is unreffed, so a late callback can't deref a freed V. */
      g_signal_handlers_disconnect_by_data (v->widget, v);
      GtkWidget *parent = gtk_widget_get_parent (v->widget);
      if (parent != NULL)
        gtk_container_remove (GTK_CONTAINER (parent), v->widget);
      g_object_unref (v->widget);
      v->widget = NULL;
    }
  unblock_input ();

  if (cmacs_gsurf__views)
    g_hash_table_remove (cmacs_gsurf__views,
                         GUINT_TO_POINTER (v->view_id));
  /* Drop the GsurfView* -> view reverse entry BEFORE freeing V so a late
   * JS-bridge message (cmacs_gsurf_js_message) resolves to nothing and
   * no-ops instead of dereferencing a freed view. */
  if (cmacs_gsurf__by_view && v->view)
    g_hash_table_remove (cmacs_gsurf__by_view, v->view);
  if (!NILP (Vcmacs_gsurf__buffers))
    Fremhash (v->buffer, Vcmacs_gsurf__buffers);

#ifdef HAVE_CMACS_GSURF_LRG
  g_clear_object (&v->lrg_page.texture);
#endif
  if (v->view != NULL)
    g_object_unref (v->view);
  g_free (v);
}

CmacsGsurfView *
cmacs_gsurf_view_for_buffer (Lisp_Object buffer)
{
  if (NILP (Vcmacs_gsurf__buffers) || !cmacs_gsurf__views)
    return NULL;
  Lisp_Object id = Fgethash (buffer, Vcmacs_gsurf__buffers, Qnil);
  if (NILP (id))
    return NULL;
  return g_hash_table_lookup (cmacs_gsurf__views,
                              GUINT_TO_POINTER ((guint) XFIXNUM (id)));
}

Lisp_Object
cmacs_gsurf_view_buffer (CmacsGsurfView *v)
{
  return v ? v->buffer : Qnil;
}

/* The native web widget (WebKitWebView in WK2GTK 4.1) as a void* so the
 * webkit-only translation units (snapshot/print) can reach the WebKit API
 * without the rest of cmacs seeing a WebKit type. */
void *
cmacs_gsurf_view_native_widget (CmacsGsurfView *v)
{
  return v ? (void *) v->widget : NULL;
}

/* The wrapped GsurfView (borrowed), for the gsurf-typed translation units
 * (cmacs-gsurf-control.c, cmacs-gsurf-lrg.c). */
GsurfView *
cmacs_gsurf_view_gsurf (CmacsGsurfView *v)
{
  return v ? v->view : NULL;
}

/* Reverse lookup: the cmacs view wrapping GV, or NULL when GV belongs to
 * no live gsurf buffer (killed mid-flight, or a view cmacs did not make).
 * Async completions use it to re-validate before touching a view. */
CmacsGsurfView *
cmacs_gsurf_view_from_gsurf (GsurfView *gv)
{
  if (gv == NULL || !cmacs_gsurf__by_view)
    return NULL;
  return g_hash_table_lookup (cmacs_gsurf__by_view, gv);
}

guint
cmacs_gsurf_reload_site (const char *pattern)
{
  /* Referenced first: a load runs hooks, and a hook may kill a buffer. */
  GPtrArray *found = g_ptr_array_new_with_free_func (g_object_unref);
  gchar *site = gsurf_site_settings_normalize_pattern (pattern);
  GHashTableIter it;
  gpointer val;
  guint n;

  if (cmacs_gsurf__views != NULL && site != NULL)
    {
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          GsurfView *gv = cmacs_gsurf_view_gsurf (val);
          gchar *host = gv == NULL ? NULL
            : gsurf_site_settings_site_for_uri (gsurf_view_get_uri (gv));
          if (host != NULL && gsurf_site_settings_pattern_matches (site, host))
            g_ptr_array_add (found, g_object_ref (gv));
          g_free (host);
        }
    }
  for (guint i = 0; i < found->len; i++)
    gsurf_view_reload (g_ptr_array_index (found, i), FALSE);
  n = found->len;
  g_ptr_array_unref (found);
  g_free (site);
  return n;
}

#ifdef HAVE_CMACS_GSURF_LRG
/* ── LRG-backend accessors (used by cmacs-gsurf-lrg.c) ───────────────── */

gboolean
cmacs_gsurf_view_is_lrg (CmacsGsurfView *v)
{
  return v != NULL && v->is_lrg;
}

gboolean
cmacs_gsurf_view_focused_p (CmacsGsurfView *v)
{
  return v != NULL && v->focused;
}

struct cmacs_gsurf_lrg_page *
cmacs_gsurf_view_lrg_page (CmacsGsurfView *v)
{
  return &v->lrg_page;
}

void
cmacs_gsurf_lrg_window_going (void)
{
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        g_clear_object (&((CmacsGsurfView *) val)->lrg_page.texture);
    }
}

/* Whether an LRG view that can be on screen is under a secret hold.  */
gboolean
cmacs_gsurf_lrg_any_secret_held (void)
{
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          CmacsGsurfView *v = val;
          if (v && v->is_lrg && !v->offscreen
              && cmacs_gsurf_view_secret_held (v))
            return TRUE;
        }
    }
  return FALSE;
}

/* The LRG view that currently holds page focus (keys go to it), or NULL. */
CmacsGsurfView *
cmacs_gsurf_lrg_focused_view (void)
{
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          CmacsGsurfView *v = val;
          if (v && v->is_lrg && v->focused)
            return v;
        }
    }
  return NULL;
}
#endif /* HAVE_CMACS_GSURF_LRG */

/* ── Placement (the live embed) ─────────────────────────────────────── */

void
cmacs_gsurf_view_place (CmacsGsurfView *v, Lisp_Object frame,
                        int x, int y, int w, int h)
{
  if (!v) return;
  /* Headless (gsurf-lite) views are never shown on a frame -- placing one
     would yank the live page on top of the text buffer. */
  if (v->offscreen) return;
#ifdef HAVE_CMACS_GSURF_LRG
  if (v->is_lrg)
    {
      /* No native reparenting: record the window-body size and lay the page
       * out at it.  lrgterm composites the page's GrlTexture into this rect
       * during its present (cmacs-gsurf-lrg.c).  FRAME / X / Y are implicit
       * in the per-present window walk, so they are unused here. */
      (void) frame; (void) x; (void) y;
      v->lrg_w = MAX (1, w);
      v->lrg_h = MAX (1, h);
      v->shown = TRUE;
      if (v->view != NULL)
        gsurf_lrg_view_resize (GSURF_LRG_VIEW (v->view),
                               v->lrg_w, v->lrg_h, 1.0);
      return;
    }
#endif
  if (!v->widget) return;
#ifdef HAVE_PGTK
  struct frame *f = XFRAME (frame);
  if (!FRAME_LIVE_P (f) || !FRAME_PGTK_P (f))
    return;
  GtkWidget *fixed = FRAME_GTK_WIDGET (f);
  if (fixed == NULL || !GTK_IS_FIXED (fixed))
    return;

  block_input ();
  GtkWidget *cur = gtk_widget_get_parent (v->widget);
  if (cur != fixed)
    {
      if (cur != NULL)
        gtk_container_remove (GTK_CONTAINER (cur), v->widget);
      gtk_fixed_put (GTK_FIXED (fixed), v->widget, x, y);
      v->parent_fixed = fixed;
    }
  else
    gtk_fixed_move (GTK_FIXED (fixed), v->widget, x, y);

  gtk_widget_set_size_request (v->widget, MAX (1, w), MAX (1, h));
  gtk_widget_show (v->widget);
  v->shown = TRUE;

  /* Re-assert the non-focusable subtree now that the widget is shown and
   * its WebKitWebViewBase descendant is realised (it did not exist when
   * the view was created).  Unless the user explicitly focused the page,
   * this guarantees keyboard focus stays with the Emacs frame so SPC/C-w/
   * M-x work; without recursing into the descendant, a page that
   * autofocuses an element would re-steal the keyboard. */
  if (!v->focused)
    {
      set_webview_focusable (v, FALSE);
      if (gtk_widget_has_focus (v->widget) || gtk_widget_is_focus (v->widget))
        gtk_widget_grab_focus (fixed);
    }
  unblock_input ();
#else
  (void) frame; (void) x; (void) y; (void) w; (void) h;
#endif
}

/* ── Focus control (called from the defun layer) ────────────────────── */

#ifdef HAVE_CMACS_GSURF_LRG
/* Give exclusive page focus to the LRG view V: drop focus on every other
   LRG view (only one page receives keys at a time), then focus V's page so
   WebKit shows the caret and routes keys to the DOM. */
static void
lrg_focus_exclusive (CmacsGsurfView *v)
{
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          CmacsGsurfView *o = val;
          if (o && o != v && o->is_lrg && o->focused)
            {
              if (o->view != NULL)
                gsurf_lrg_view_set_focus (GSURF_LRG_VIEW (o->view), FALSE);
              o->focused = FALSE;
            }
        }
    }
  v->focused = TRUE;
  if (v->view != NULL)
    gsurf_lrg_view_set_focus (GSURF_LRG_VIEW (v->view), TRUE);
}
#endif

void
cmacs_gsurf_view_focus_page (CmacsGsurfView *v)
{
  if (!v) return;
#ifdef HAVE_CMACS_GSURF_LRG
  if (v->is_lrg)
    {
      lrg_focus_exclusive (v);
      return;
    }
#endif
  if (!v->widget) return;
#ifdef HAVE_PGTK
  block_input ();
  /* Flip the whole subtree focusable, then grab -- this is the one place
   * the page is allowed to take the keyboard.  WebKit then routes keys to
   * the focused DOM element and the modal module's hjkl/f/i apply. */
  set_webview_focusable (v, TRUE);
  /* gsurf_view_focus is the backend's own "focus the page" (on GTK3 it is
   * exactly gtk_widget_grab_focus on the WebKitWebView); it only works
   * because the subtree was just made focusable. */
  gsurf_view_focus (v->view);
  v->focused = TRUE;
  unblock_input ();
#endif
}

/* Focus the page and trigger the modal module's link-hint (follow) mode
 * by dispatching `f' to it, so the hint labels appear immediately.  The
 * chord the user then types arrives through on_view_key_press (the page
 * now has GTK focus) and is dispatched to the modal module in FOLLOW
 * mode, which matches it and clicks the target. */
void
cmacs_gsurf_view_follow (CmacsGsurfView *v)
{
  if (!v || !v->view) return;
#ifdef HAVE_CMACS_GSURF_LRG
  if (v->is_lrg)
    lrg_focus_exclusive (v);
  else
#endif
    {
      if (!v->widget) return;
#ifdef HAVE_PGTK
      block_input ();
      set_webview_focusable (v, TRUE);
      gsurf_view_focus (v->view);
      v->focused = TRUE;
      unblock_input ();
#endif
    }
  gsurf_module_manager_dispatch_key_event (
    gsurf_module_manager_get_default (), v->view,
    GDK_KEY_f, 0, GSURF_MOD_NONE, GSURF_MODE_NORMAL);
}

bool
cmacs_gsurf_view_page_focused_p (CmacsGsurfView *v)
{
  /* Report OUR intent, not gtk_widget_has_focus on the outer widget --
   * WebKit's focusable content is a descendant, so the outer widget can
   * report no focus while the page actually holds the keyboard.  `focused'
   * is true exactly between an explicit focus_page/follow and the next
   * release (Escape / window switch / release_focus). */
  return v ? (bool) v->focused : false;
}

/* Hand keyboard focus to the selected frame's edit widget, so Emacs
 * (and evil) regain control.  Used by the window-selection hook and the
 * `cmacs-gsurf-release-focus' command.  Also makes EVERY gsurf view
 * non-focusable again, so no page can re-grab the keyboard behind our
 * back once the user is back in Emacs. */
void
cmacs_gsurf_release_focus (void)
{
#ifdef HAVE_CMACS_GSURF_LRG
  /* Drop page focus on every LRG view so subsequent keys go to Emacs.  No
   * GTK focus to restore -- lrgterm routes keys to Emacs by default once no
   * page is focused. */
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          CmacsGsurfView *v = val;
          if (v && v->is_lrg)
            {
              if (v->focused && v->view != NULL)
                gsurf_lrg_view_set_focus (GSURF_LRG_VIEW (v->view), FALSE);
              v->focused = FALSE;
            }
        }
    }
#endif
#ifdef HAVE_PGTK
  block_input ();
  if (cmacs_gsurf__views)
    {
      GHashTableIter it;
      gpointer val;
      g_hash_table_iter_init (&it, cmacs_gsurf__views);
      while (g_hash_table_iter_next (&it, NULL, &val))
        {
          CmacsGsurfView *v = val;
          if (v && v->widget)
            set_webview_focusable (v, FALSE);
          if (v && !v->is_lrg)
            v->focused = FALSE;
        }
    }
  struct frame *f = SELECTED_FRAME ();
  if (f != NULL && FRAME_LIVE_P (f) && FRAME_PGTK_P (f))
    {
      GtkWidget *wdg = FRAME_GTK_WIDGET (f);
      if (wdg != NULL)
        gtk_widget_grab_focus (wdg);
    }
  unblock_input ();
#endif
}

void
cmacs_gsurf_view_hide (CmacsGsurfView *v)
{
  if (!v) return;
  /* Headless (gsurf-lite) views stay realized so WebKit keeps running;
     never hide them. */
  if (v->offscreen) return;
#ifdef HAVE_CMACS_GSURF_LRG
  if (v->is_lrg)
    {
      /* Nothing to unmap; lrgterm simply stops compositing a buffer whose
       * window is gone.  Drop focus so keys return to Emacs. */
      v->shown = FALSE;
      if (v->focused && v->view != NULL)
        gsurf_lrg_view_set_focus (GSURF_LRG_VIEW (v->view), FALSE);
      v->focused = FALSE;
      return;
    }
#endif
  if (!v->widget) return;
  block_input ();
  gtk_widget_hide (v->widget);
  v->shown = FALSE;
  unblock_input ();
}

/* ── Navigation / state wrappers ────────────────────────────────────── */

void
cmacs_gsurf_view_load_uri (CmacsGsurfView *v, const char *uri)
{
  ensure_parked (v);
  if (v && v->view) gsurf_view_load_uri (v->view, uri);
}

void
cmacs_gsurf_view_reload (CmacsGsurfView *v, bool nocache)
{
  ensure_parked (v);
  if (v && v->view) gsurf_view_reload (v->view, nocache);
}

void
cmacs_gsurf_view_stop (CmacsGsurfView *v)
{ if (v && v->view) gsurf_view_stop_loading (v->view); }

void
cmacs_gsurf_view_go_back (CmacsGsurfView *v)
{ if (v && v->view) gsurf_view_go_back (v->view); }

void
cmacs_gsurf_view_go_forward (CmacsGsurfView *v)
{ if (v && v->view) gsurf_view_go_forward (v->view); }

bool
cmacs_gsurf_view_can_go_back (CmacsGsurfView *v)
{ return v && v->view && gsurf_view_can_go_back (v->view); }

bool
cmacs_gsurf_view_can_go_forward (CmacsGsurfView *v)
{ return v && v->view && gsurf_view_can_go_forward (v->view); }

char *
cmacs_gsurf_view_get_uri (CmacsGsurfView *v)
{
  if (!v || !v->view) return NULL;
  const gchar *u = gsurf_view_get_uri (v->view);
  return (u && *u) ? g_strdup (u) : NULL;
}

char *
cmacs_gsurf_view_get_title (CmacsGsurfView *v)
{
  if (!v || !v->view) return NULL;
  const gchar *t = gsurf_view_get_title (v->view);
  return (t && *t) ? g_strdup (t) : NULL;
}

double
cmacs_gsurf_view_get_progress (CmacsGsurfView *v)
{
  return (v && v->view)
    ? gsurf_view_get_estimated_load_progress (v->view) : 0.0;
}

void
cmacs_gsurf_view_set_zoom (CmacsGsurfView *v, double z)
{ if (v && v->view) gsurf_view_set_zoom_level (v->view, z); }

double
cmacs_gsurf_view_get_zoom (CmacsGsurfView *v)
{ return (v && v->view) ? gsurf_view_get_zoom_level (v->view) : 1.0; }

void
cmacs_gsurf_view_run_js (CmacsGsurfView *v, const char *js)
{ if (v && v->view) gsurf_view_run_javascript_async (v->view, js, NULL, NULL, NULL); }

/* ---- run-javascript with a Lisp callback (result return channel) --- *
 *
 * The fire-and-forget path above discards the script value.  This
 * variant delivers it back to a one-shot Lisp CALLBACK.  GC safety: the
 * callback lives in the staticpro'd cookie registry in
 * cmacs-eval-dispatch.c (never a raw Lisp_Object across the async gap).
 *
 * Threading: gsurf's run_javascript_async passes the underlying
 * WebKitWebView (not the GsurfView) as the GAsyncResult source object,
 * so we stash a ref to the GsurfView -- ref-held so it outlives a buffer
 * kill mid-flight -- and hop through the cmacs GMainContext before
 * touching Lisp (build_string + the callback must run on the main
 * thread; webkit's callback already fires there, but the invoke keeps
 * us robust to backend threading and matches the whisper pattern). */

typedef struct
{
  GsurfView *view;      /* reffed; _finish needs it (source is the webview) */
  uint64_t   cb_cookie;
  char      *result;    /* owned; set in finish, consumed in main */
} CmacsGsurfJsCall;

static gboolean
js_result_main (gpointer data)
{
  CmacsGsurfJsCall *c = data;
  /* A secret typed while the script ran: its value is dropped, as a
     script refused up front would have been (the secret-hold gate). */
  bool held = cmacs_gsurf_view_secret_held (
    cmacs_gsurf_view_from_gsurf (c->view));
  cmacs_dispatch_callback_invoke1 (c->cb_cookie,
                                   build_string ((c->result && !held)
                                                 ? c->result : ""));
  g_free (c->result);
  g_object_unref (c->view);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
js_finish_cb (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfJsCall *c = user;
  GError *err = NULL;
  (void) source;
  c->result = gsurf_view_run_javascript_finish (c->view, res, &err);
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), js_result_main, c);
}

void
cmacs_gsurf_view_run_js_cb (CmacsGsurfView *v, const char *js,
                            Lisp_Object callback)
{
  if (!v || !v->view)
    return;
  if (NILP (callback))
    {
      gsurf_view_run_javascript_async (v->view, js, NULL, NULL, NULL);
      return;
    }
  CmacsGsurfJsCall *c = g_new0 (CmacsGsurfJsCall, 1);
  c->view      = g_object_ref (v->view);
  c->cb_cookie = cmacs_dispatch_callback_register (callback);
  gsurf_view_run_javascript_async (v->view, js, NULL, js_finish_cb, c);
}

/* ---- user-script injection (idempotent per-page bootstrap) -------- *
 *
 * Wraps gsurf_view_add_user_script (the WebKitUserContentManager path
 * the stock userscripts module uses).  Caret mode injects its engine
 * once per view here so it survives navigation / SPA route changes;
 * gsurf-lite uses it for its extraction helper. */

void
cmacs_gsurf_view_add_user_script (CmacsGsurfView *v, const char *src,
                                  bool at_end)
{
  if (v && v->view && src)
    gsurf_view_add_user_script (v->view, src, at_end);
}

/* ---- synthetic page input (gsurf 0.5.10 send_key/click/text) ------ *
 *
 * On GTK3 gsurf delivers these as GTK's own events, so the page sees them
 * as trusted (isTrusted).  That collides with cmacs's focus model in two
 * ways, both handled here:
 *
 *  1. GTK routes a key event to the toplevel's FOCUS widget.  A cmacs web
 *     widget is non-focusable unless the user handed it the keyboard, so
 *     an injected key would land in the Emacs edit widget -- typing into
 *     Emacs, not the page.  We therefore BORROW focus for the duration of
 *     the call: make the subtree focusable and focus it, deliver, then
 *     hand focus straight back to Emacs (release_to_emacs) unless the user
 *     had focused the page themselves.  WebKit forwards each event to the
 *     web process before the unfocus notification, which arrives after
 *     them in order, so every key is processed while the page is focused.
 *
 *  2. on_view_key_press would treat the injected keys as user keystrokes
 *     (module dispatch, the Escape handoff, the "not focused" safety net).
 *     `injecting' makes it pass them to WebKit untouched.
 *
 * The widget must be realized (shown at least once): gsurf reports
 * G_IO_ERROR_NOT_INITIALIZED otherwise, and we surface that message.  The
 * libregnum backend has no native input; gsurf falls back to untrusted
 * DOM events from JavaScript there, and no focus juggling is needed. */

/* Step 1 of every injected input: borrow keyboard focus for a GTK widget
   that does not hold it and stand the key-press filter down.  A widget
   that is not realized is left alone: gsurf refuses it with a precise
   error.  Returns whether focus was borrowed, for
   cmacs_gsurf_view_input_end.  */
bool
cmacs_gsurf_view_input_begin (CmacsGsurfView *v)
{
  bool borrowed = false;

  if (v == NULL)
    return false;
#ifdef HAVE_PGTK
  if (!v->is_lrg && v->widget != NULL && !v->focused
      && gtk_widget_get_realized (v->widget))
    {
      block_input ();
      set_webview_focusable (v, TRUE);
      gsurf_view_focus (v->view);
      unblock_input ();
      borrowed = true;
    }
#endif
  v->injecting = TRUE;
  return borrowed;
}

/* The last step: let the key-press filter run again and give the
   keyboard back to Emacs if it was only BORROWED.  */
void
cmacs_gsurf_view_input_end (CmacsGsurfView *v, bool borrowed)
{
  if (v == NULL)
    return;
  v->injecting = FALSE;
  if (borrowed && !v->focused)
    {
      block_input ();
      release_to_emacs (v);
      unblock_input ();
    }
}

bool
cmacs_gsurf_view_send_input (CmacsGsurfView *v, int kind, double x, double y,
                             unsigned int code, unsigned int mods,
                             const char *text, char **err_out)
{
  GError *err = NULL;
  gboolean ok = FALSE;
  bool borrowed;

  if (err_out) *err_out = NULL;
  if (v == NULL || v->view == NULL)
    {
      if (err_out) *err_out = g_strdup ("no gsurf view");
      return false;
    }

  /* 1. Borrow keyboard focus; 2. deliver, with the key-press filter
     stood down; 3. give the keyboard back to Emacs.  */
  borrowed = cmacs_gsurf_view_input_begin (v);
  switch (kind)
    {
    case CMACS_GSURF_INPUT_KEY:
      ok = gsurf_view_send_key (v->view, code, mods, &err);
      break;
    case CMACS_GSURF_INPUT_CLICK:
      ok = gsurf_view_send_click (v->view, x, y, code ? code : 1, mods, &err);
      break;
    case CMACS_GSURF_INPUT_TEXT:
      ok = gsurf_view_send_text (v->view, text ? text : "", &err);
      break;
    default:
      g_set_error_literal (&err, G_IO_ERROR, G_IO_ERROR_INVALID_ARGUMENT,
                           "unknown input kind");
      break;
    }
  cmacs_gsurf_view_input_end (v, borrowed);

  if (!ok && err_out)
    *err_out = g_strdup (err ? err->message : "input not delivered");
  g_clear_error (&err);
  return ok;
}

/* ---- secret hold (gsurf 0.5.13) ----------------------------------- *
 *
 * gsurf's one gate for reading a page: while a secret (a password, a
 * one-time code) has been typed into the current document, screenshots,
 * scripts and text reads are refused until a main-frame navigation
 * commits a new document.  Fails closed: no view counts as held.  */

bool
cmacs_gsurf_view_secret_held (CmacsGsurfView *v)
{
  return !gsurf_view_check_secret_hold (v ? v->view : NULL, NULL, NULL);
}

void
cmacs_gsurf_view_set_secret_hold (CmacsGsurfView *v)
{
  if (v && v->view)
    gsurf_view_set_secret_hold (v->view);
}

/* gsurf_view_keyval_from_name, for the GTK-free defun layer. */
unsigned int
cmacs_gsurf_keyval_from_name (const char *name)
{
  return name ? gsurf_view_keyval_from_name (name) : 0;
}

void
cmacs_gsurf_view_find (CmacsGsurfView *v, const char *text, bool forward)
{ if (v && v->view) gsurf_view_find (v->view, text, FALSE, forward); }

void
cmacs_gsurf_view_find_next (CmacsGsurfView *v, bool forward)
{
  if (!v || !v->view) return;
  if (forward) gsurf_view_find_next (v->view);
  else         gsurf_view_find_previous (v->view);
}

void
cmacs_gsurf_format_number (char *buf, int size, double d)
{ g_ascii_formatd (buf, size, "%.6g", d); }

void
cmacs_gsurf_string_free (char *s)
{ g_free (s); }

/* ── Host bridge for gsurf modules ──────────────────────────────────── */

/* Idle payload: an Elisp source string to evaluate.  */
static gboolean
eval_idle (gpointer data)
{
  char *src = data;
  /* Evaluate via the Elisp dispatcher, which wraps eval in a
     condition-case so a bad form can't escape into signal_or_quit.
     cmacs_dispatch_safe_call1 clears waiting_for_input for the call. */
  cmacs_dispatch_safe_call1 (intern ("cmacs-gsurf--module-eval"),
                             build_string (src));
  g_free (src);
  return G_SOURCE_REMOVE;
}

/* Called from the cmacs gsurf modules (resolved from the emacs binary at
   module-load time) to run ELISP on the Emacs main thread.  Deferred via
   an idle on the cmacs GMainContext so evaluation never nests inside the
   WebKit signal emission that triggered it. */
void
cmacs_gsurf_emacs_eval_async (const char *elisp)
{
  if (elisp == NULL || *elisp == '\0')
    return;
  GSource *src = g_idle_source_new ();
  g_source_set_callback (src, eval_idle, g_strdup (elisp), NULL);
  g_source_attach (src, cmacs_glib_get_context ());
  g_source_unref (src);
}

/* ── JS -> Emacs message channel host bridge ────────────────────────── *
 *
 * Called from the cmacs JS-bridge gsurf module
 * (modules/gsurf-cmacs-bridge-module.c) when a page posts via
 * window.cmacs.send (window.webkit.messageHandlers.cmacs).  GSURF_VIEW is
 * the GsurfView* the message came from (passed as void* to keep this
 * header gsurf-free); MESSAGE is the raw JSON string {channel,payload}.
 *
 * We own the buffer<->view registry, so we resolve the originating buffer
 * here and hand the message to the Elisp dispatcher.  The reverse map is
 * validated (a freed/unknown view no-ops) so a late callback after a
 * buffer kill is safe.  MESSAGE is delivered as DATA only: the dispatcher
 * parses JSON and routes by channel -- it is never evaluated as code. */
void
cmacs_gsurf_js_message (void *gsurf_view, const char *message)
{
  if (gsurf_view == NULL || message == NULL || !cmacs_gsurf__by_view)
    return;
  CmacsGsurfView *v = g_hash_table_lookup (cmacs_gsurf__by_view, gsurf_view);
  if (!v || NILP (v->buffer) || !BUFFERP (v->buffer))
    return;
  /* What a page sends is page content: the secret-hold gate drops it, as
     it drops the value of a script that was already running.  */
  if (cmacs_gsurf_view_secret_held (v))
    return;
  cmacs_dispatch_safe_call2 (intern ("cmacs-gsurf--js-message"),
                             v->buffer, build_string (message));
}

#endif /* HAVE_CMACS_GSURF */
