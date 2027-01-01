/* cmacs-gsurf-control.c --- toolkit-neutral gsurf control surface.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Elisp entry points for the libgsurf features that work on a bare
 * GsurfView (no GsurfWindow), which is exactly what cmacs embeds:
 *
 *   - page input:   trusted key / click / text injection (gsurf 0.5.10),
 *                   and "click the element matching a CSS selector";
 *   - network:      add a cookie to the view's session, cookie accept
 *                   policy, proxy;
 *   - containers:   list / define / temporary containers, and creating a
 *                   buffer's view inside a container;
 *   - identity:     the process-unique view id and the opener id, which is
 *                   how a buffer tree is drawn;
 *   - actions:      every GsurfAction by name, dispatched to the modules
 *                   that implement one (dark_mode, form_autofill, ...);
 *   - input mode:   the module manager's NORMAL/INSERT/FOLLOW/... mode,
 *                   the per-view DOM editing state, and the mode-changed
 *                   signal bridged to an Emacs hook;
 *   - keybind help: every core + module keybinding with its description.
 *
 * Window-only gsurf features (wmux panes, the tab tree provider, the
 * gsurfctl control socket, kiosk/PWA windows, the --lrg=3d tab space) are
 * deliberately absent: in cmacs, Emacs windows and buffers are the panes
 * and tabs.
 *
 * This unit sees gsurf.h (GTK-free) through cmacs-gsurf-internal.h but no
 * GTK/WebKit: anything that touches the native widget -- notably the focus
 * borrowing that trusted input needs -- lives in cmacs-gsurf-view.c behind
 * cmacs_gsurf_view_send_input.
 *
 * GC: no Lisp_Object is ever stored in GLib memory.  Async results (cookie
 * store, click-element) reach Lisp through the staticpro'd callback cookie
 * registry in cmacs-eval-dispatch.c, after hopping onto the cmacs main
 * context; the GsurfView is ref-held across the gap and the owning buffer
 * is re-resolved through the reverse map before anything touches it. */

#include <config.h>

#ifdef HAVE_CMACS_GSURF

#include "lisp.h"
#include "buffer.h"
#include "coding.h"
#include "cmacs-gsurf.h"
#include "cmacs-gsurf-internal.h"
#include "cmacs-eval-dispatch.h"
#include "cmacs-glib-loop.h"

#include <gsurf/gsurf.h>
#include <math.h>
#include <string.h>

void syms_of_cmacs_gsurf_control (void);

/* The defun layer builds modifier masks from these mirrors; keep them
   honest against gsurf's own enum. */
G_STATIC_ASSERT (CMACS_GSURF_MOD_SHIFT == GSURF_MOD_SHIFT);
G_STATIC_ASSERT (CMACS_GSURF_MOD_CTRL  == GSURF_MOD_CTRL);
G_STATIC_ASSERT (CMACS_GSURF_MOD_ALT   == GSURF_MOD_ALT);
G_STATIC_ASSERT (CMACS_GSURF_MOD_SUPER == GSURF_MOD_SUPER);

/* ── Small helpers ──────────────────────────────────────────────────── */

/* BUFFER's view, or signal `cmacs-gsurf-error'.  */
static CmacsGsurfView *
require_view (Lisp_Object buffer)
{
  CHECK_BUFFER (buffer);
  CmacsGsurfView *v = cmacs_gsurf_view_for_buffer (buffer);
  if (!v)
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("no gsurf view attached to buffer"));
  return v;
}

/* BUFFER's GsurfView, or signal.  */
static GsurfView *
require_gsurf (Lisp_Object buffer)
{
  GsurfView *gv = cmacs_gsurf_view_gsurf (require_view (buffer));
  if (gv == NULL)
    xsignal1 (Qcmacs_gsurf_error, build_string ("gsurf view has no engine"));
  return gv;
}

/* The gsurf runtime (backend + modules) must be up for module-backed
   calls; signal otherwise rather than talk to an empty manager.  */
static void
require_runtime (void)
{
  if (!cmacs_gsurf_available_p ())
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("gsurf runtime not started (open a gsurf buffer first)"));
}

/* UTF-8 bytes of a Lisp string, for the gsurf API.  */
static const char *
utf8 (Lisp_Object string)
{
  return SSDATA (code_convert_string_norecord (string, intern ("utf-8"),
                                               true));
}

/* A string or symbol argument as its name; nil -> NULL; else signal.  */
static Lisp_Object
string_or_symbol_name (Lisp_Object x)
{
  if (NILP (x))
    return Qnil;
  if (SYMBOLP (x))
    return SYMBOL_NAME (x);
  CHECK_STRING (x);
  return x;
}

/* Build a Lisp string from a possibly-NULL C string (NULL -> nil).  */
static Lisp_Object
string_or_nil (const char *s)
{
  return s ? build_string (s) : Qnil;
}

/* Signal `cmacs-gsurf-error' with a message and free ERR (a g_malloc'd
   string from the view layer).  Never returns.  */
static AVOID
signal_c_error (char *err)
{
  Lisp_Object msg = build_string (err ? err : "gsurf error");
  cmacs_gsurf_string_free (err);
  xsignal1 (Qcmacs_gsurf_error, msg);
}

/* Map one modifier name to its GsurfKeyMod flag (0 if unknown).  Accepts
   the Emacs names (control, meta, shift, super), gsurf's (ctrl, alt) and
   the one-letter Emacs prefixes (C, M, S, s).  */
static unsigned int
modifier_flag (const char *name)
{
  if (!strcmp (name, "shift") || !strcmp (name, "S"))
    return CMACS_GSURF_MOD_SHIFT;
  if (!strcmp (name, "control") || !strcmp (name, "ctrl")
      || !strcmp (name, "C"))
    return CMACS_GSURF_MOD_CTRL;
  if (!strcmp (name, "meta") || !strcmp (name, "alt") || !strcmp (name, "M")
      || !strcmp (name, "A"))
    return CMACS_GSURF_MOD_ALT;
  if (!strcmp (name, "super") || !strcmp (name, "s"))
    return CMACS_GSURF_MOD_SUPER;
  return 0;
}

/* Fold a list of modifier symbols/strings into a GsurfKeyMod mask, or
   signal on an unknown one (a typo must not silently become no-mod).  */
static unsigned int
modifier_mask (Lisp_Object mods)
{
  unsigned int mask = 0;
  Lisp_Object tail;

  if (NILP (mods))
    return 0;
  if (SYMBOLP (mods) || STRINGP (mods))
    mods = list1 (mods);
  for (tail = mods; CONSP (tail); tail = XCDR (tail))
    {
      Lisp_Object name = string_or_symbol_name (XCAR (tail));
      unsigned int flag;
      if (NILP (name))
        continue;
      flag = modifier_flag (SSDATA (name));
      if (flag == 0)
        xsignal2 (Qcmacs_gsurf_error,
                  build_string ("unknown modifier"), XCAR (tail));
      mask |= flag;
    }
  return mask;
}

/* KEY (a key name string/symbol, or an integer keysym) -> keysym, or
   signal when the name is not a key.  */
static unsigned int
key_to_keyval (Lisp_Object key)
{
  if (FIXNATP (key))
    return (unsigned int) XFIXNAT (key);
  Lisp_Object name = string_or_symbol_name (key);
  if (NILP (name) || SCHARS (name) == 0)
    xsignal1 (Qcmacs_gsurf_error, build_string ("empty key name"));
  unsigned int keyval = cmacs_gsurf_keyval_from_name (utf8 (name));
  if (keyval == 0)
    xsignal2 (Qcmacs_gsurf_error, build_string ("unknown key"), key);
  return keyval;
}

/* ── Page input ─────────────────────────────────────────────────────── */

DEFUN ("cmacs-gsurf-keyval", Fcmacs_gsurf_keyval, Scmacs_gsurf_keyval, 1, 1, 0,
       doc: /* Return the X keysym gsurf uses for key NAME, or nil.
NAME is a string or symbol: a DOM `KeyboardEvent.key' name ("Enter",
"Tab", "Escape", "Backspace", "ArrowLeft", "PageDown", ...), an X keysym
name ("Return", "Left", "space", ...; named keys match
case-insensitively) or a single character.  Nil means NAME is not a
key.  Display-free.  */)
  (Lisp_Object name)
{
  name = string_or_symbol_name (name);
  if (NILP (name))
    return Qnil;
  unsigned int k = cmacs_gsurf_keyval_from_name (utf8 (name));
  return k ? make_fixnum (k) : Qnil;
}

DEFUN ("cmacs-gsurf-modifier-mask", Fcmacs_gsurf_modifier_mask,
       Scmacs_gsurf_modifier_mask, 1, 1, 0,
       doc: /* Return the gsurf modifier mask for MODIFIERS.
MODIFIERS is a list of symbols or strings (or a single one): `shift',
`control' (or `ctrl', "C"), `meta' (or `alt', "M") and `super' ("s").
Signals `cmacs-gsurf-error' on an unknown modifier.  Display-free; the
same parsing `cmacs-gsurf-send-key' and `cmacs-gsurf-click' use.  */)
  (Lisp_Object modifiers)
{
  return make_fixnum (modifier_mask (modifiers));
}

/* Can this key take text out of the page?  Anything but plain typing and
   moving can: a chord copies or cuts (Ctrl+C, Ctrl+Insert, the page's
   own), or selects everything (Ctrl+A), which on its own hands the text
   to the primary selection; and so does shift with a key that moves, or
   deletes.  AltGr is no modifier here.  */
static bool
key_takes_text (unsigned int keyval, unsigned int mask)
{
  if (mask & ~CMACS_GSURF_MOD_SHIFT)
    return true;
  /* The named keys: X's function keysyms, less the ones shift changes
     nothing about.  XF86Copy and its like are vendor keysyms.  */
  if (keyval >= 0x10000000 && keyval <= 0x1fffffff)
    return true;
  return ((mask & CMACS_GSURF_MOD_SHIFT)
	  && keyval >= 0xff00 && keyval <= 0xffff
	  && keyval != 0xff09 && keyval != 0xff0d && keyval != 0xff8d
	  && keyval != 0xff08);
}

DEFUN ("cmacs-gsurf-send-key", Fcmacs_gsurf_send_key, Scmacs_gsurf_send_key,
       2, 3, 0,
       doc: /* Press and release KEY in BUFFER's gsurf page.
KEY is a key name (see `cmacs-gsurf-keyval') or an integer keysym;
MODIFIERS a list such as (control shift).  The page sees a trusted
keyboard event (GTK3), delivered to whatever has DOM focus.  Keyboard
focus is borrowed for the call and handed straight back to Emacs, so
this works while Emacs holds the keyboard.  The page must have been
shown at least once.  Returns t, or signals `cmacs-gsurf-error'.

While the page holds a secret only typing and moving are sent: a key with
control, meta or super, or shift with a moving key, could copy the page to
a clipboard, and signals `cmacs-gsurf-secret-hold'.  */)
  (Lisp_Object buffer, Lisp_Object key, Lisp_Object modifiers)
{
  CmacsGsurfView *v = require_view (buffer);
  unsigned int keyval = key_to_keyval (key);
  unsigned int mask = modifier_mask (modifiers);
  char *err = NULL;
  if (key_takes_text (keyval, mask))
    cmacs_gsurf_require_no_secret (v);
  if (!cmacs_gsurf_view_send_input (v, CMACS_GSURF_INPUT_KEY, 0, 0,
                                    keyval, mask, NULL, &err))
    signal_c_error (err);
  return Qt;
}

DEFUN ("cmacs-gsurf-click", Fcmacs_gsurf_click, Scmacs_gsurf_click, 3, 5, 0,
       doc: /* Click at X, Y (CSS pixels from the view's top-left) in BUFFER.
Optional BUTTON is 1 (left, the default), 2 (middle) or 3 (right);
MODIFIERS is a list as for `cmacs-gsurf-send-key'.  The pointer moves
there, then the button is pressed and released: a trusted click on GTK3.
Coordinates are what `getBoundingClientRect' reports, so zoom is
accounted for.  Returns t, or signals `cmacs-gsurf-error'.  */)
  (Lisp_Object buffer, Lisp_Object x, Lisp_Object y, Lisp_Object button,
   Lisp_Object modifiers)
{
  CmacsGsurfView *v = require_view (buffer);
  CHECK_NUMBER (x);
  CHECK_NUMBER (y);
  unsigned int btn = 1;
  if (!NILP (button))
    {
      CHECK_FIXNAT (button);
      if (XFIXNAT (button) < 1 || XFIXNAT (button) > 3)
        args_out_of_range_3 (button, make_fixnum (1), make_fixnum (3));
      btn = (unsigned int) XFIXNAT (button);
    }
  unsigned int mask = modifier_mask (modifiers);
  char *err = NULL;
  if (!cmacs_gsurf_view_send_input (v, CMACS_GSURF_INPUT_CLICK,
                                    XFLOATINT (x), XFLOATINT (y),
                                    btn, mask, NULL, &err))
    signal_c_error (err);
  return Qt;
}

DEFUN ("cmacs-gsurf-type", Fcmacs_gsurf_type, Scmacs_gsurf_type, 2, 2, 0,
       doc: /* Type TEXT into whatever has DOM focus in BUFFER's page.
One trusted key press per character (GTK3); a newline is Return.  Focus
a field first, e.g. with `cmacs-gsurf-click-element'.  Keyboard focus is
borrowed for the call and returned to Emacs.  Returns t, or signals
`cmacs-gsurf-error'.  */)
  (Lisp_Object buffer, Lisp_Object text)
{
  CmacsGsurfView *v = require_view (buffer);
  CHECK_STRING (text);
  char *err = NULL;
  if (!cmacs_gsurf_view_send_input (v, CMACS_GSURF_INPUT_TEXT, 0, 0, 0, 0,
                                    utf8 (text), &err))
    signal_c_error (err);
  return Qt;
}

DEFUN ("cmacs-gsurf-locate-script", Fcmacs_gsurf_locate_script,
       Scmacs_gsurf_locate_script, 1, 1, 0,
       doc: /* Return gsurf's JavaScript that locates CSS SELECTOR.
Evaluated in a page, the script finds the first match, scrolls it into
view, focuses it, and yields a JSON array [X, Y] (its centre in CSS
pixels, ready for `cmacs-gsurf-click') or null.  This is the one
definition of "the element" every gsurf caller shares.  Display-free.  */)
  (Lisp_Object selector)
{
  CHECK_STRING (selector);
  gchar *js = gsurf_view_locate_script (utf8 (selector));
  Lisp_Object r = build_string (js ? js : "null");
  g_free (js);
  return r;
}

/* Parse "[x, y]" (the locate script's JSON) into X/Y.  Returns false for
   "null", an empty result, or anything that is not two numbers.  Exposed
   to Lisp as `cmacs-gsurf--parse-point' for the tests.  */
static bool
parse_point (const char *json, double *x, double *y)
{
  const char *p = json;
  char *end;

  if (p == NULL)
    return false;
  while (*p == ' ' || *p == '\t' || *p == '\n') p++;
  if (*p++ != '[')
    return false;
  *x = g_ascii_strtod (p, &end);
  if (end == p)
    return false;
  p = end;
  while (*p == ' ') p++;
  if (*p++ != ',')
    return false;
  *y = g_ascii_strtod (p, &end);
  if (end == p)
    return false;
  p = end;
  while (*p == ' ') p++;
  return *p == ']' && isfinite (*x) && isfinite (*y);
}

DEFUN ("cmacs-gsurf--parse-point", Fcmacs_gsurf__parse_point,
       Scmacs_gsurf__parse_point, 1, 1, 0,
       doc: /* Internal: parse the locate script's JSON STRING into (X . Y).
Returns nil for "null" or malformed input.  */)
  (Lisp_Object string)
{
  double x, y;
  CHECK_STRING (string);
  if (!parse_point (SSDATA (string), &x, &y))
    return Qnil;
  return Fcons (make_float (x), make_float (y));
}

/* In-flight click-element: locate (async JS) -> click on the main thread. */
typedef struct
{
  GsurfView   *gv;         /* reffed for the async gap */
  uint64_t     cb_cookie;  /* 0 = no callback */
  unsigned int button;
  char        *json;       /* the script's value, owned */
  char        *js_error;   /* JS evaluation error, owned, or NULL */
} CmacsGsurfClickCall;

static gboolean
click_element_main (gpointer data)
{
  CmacsGsurfClickCall *c = data;
  Lisp_Object result = Qnil;
  double x = 0, y = 0;
  /* Re-validate: the buffer may have been killed while the JS ran. */
  CmacsGsurfView *v = cmacs_gsurf_view_from_gsurf (c->gv);

  if (v == NULL)
    result = build_string ("gsurf buffer was killed");
  else if (c->js_error)
    result = build_string (c->js_error);
  else if (parse_point (c->json, &x, &y))
    {
      char *err = NULL;
      if (cmacs_gsurf_view_send_input (v, CMACS_GSURF_INPUT_CLICK, x, y,
                                       c->button, 0, NULL, &err))
        result = Qt;
      else
        result = build_string (err ? err : "click not delivered");
      cmacs_gsurf_string_free (err);
    }
  /* else: no element matched -> nil */

  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie, result);
  g_free (c->json);
  g_free (c->js_error);
  g_object_unref (c->gv);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
click_element_js_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfClickCall *c = user;
  GError *err = NULL;
  (void) source;
  c->json = gsurf_view_run_javascript_finish (c->gv, res, &err);
  if (err != NULL)
    c->js_error = g_strdup (err->message);
  g_clear_error (&err);
  /* Never touch Lisp from the WebKit completion: hop to the main loop. */
  g_main_context_invoke (cmacs_glib_get_context (), click_element_main, c);
}

DEFUN ("cmacs-gsurf-click-element", Fcmacs_gsurf_click_element,
       Scmacs_gsurf_click_element, 2, 4, 0,
       doc: /* Click the first element matching CSS SELECTOR in BUFFER.
The element is located with `cmacs-gsurf-locate-script' (scrolled into
view and focused), then clicked at its centre with a trusted click.
Asynchronous: optional CALLBACK is called with t when clicked, nil when
nothing matched, or an error message string.  Optional BUTTON is as for
`cmacs-gsurf-click'.  Returns t once the lookup is started.  */)
  (Lisp_Object buffer, Lisp_Object selector, Lisp_Object callback,
   Lisp_Object button)
{
  GsurfView *gv = require_gsurf (buffer);
  CHECK_STRING (selector);
  unsigned int btn = 1;
  if (!NILP (button))
    {
      CHECK_FIXNAT (button);
      if (XFIXNAT (button) < 1 || XFIXNAT (button) > 3)
        args_out_of_range_3 (button, make_fixnum (1), make_fixnum (3));
      btn = (unsigned int) XFIXNAT (button);
    }

  gchar *js = gsurf_view_locate_script (utf8 (selector));
  CmacsGsurfClickCall *c = g_new0 (CmacsGsurfClickCall, 1);
  c->gv        = g_object_ref (gv);
  c->button    = btn;
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  gsurf_view_run_javascript_async (gv, js, NULL, click_element_js_done, c);
  g_free (js);
  return Qt;
}

/* ── Cookies + network ──────────────────────────────────────────────── */

typedef struct
{
  GsurfView *gv;         /* reffed: the GTask's source object */
  uint64_t   cb_cookie;  /* 0 = no callback */
  gboolean   ok;
  char      *error;      /* owned, or NULL */
} CmacsGsurfCookieCall;

static gboolean
cookie_main (gpointer data)
{
  CmacsGsurfCookieCall *c = data;
  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (
      c->cb_cookie,
      c->ok ? Qt : build_string (c->error ? c->error : "cookie not stored"));
  g_free (c->error);
  g_object_unref (c->gv);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
cookie_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfCookieCall *c = user;
  GError *err = NULL;
  (void) source;
  c->ok = gsurf_view_add_cookie_finish (c->gv, res, &err);
  if (err != NULL)
    c->error = g_strdup (err->message);
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), cookie_main, c);
}

/* A required string member of the cookie plist, or signal.  */
static Lisp_Object
cookie_string (Lisp_Object plist, const char *key, bool required)
{
  Lisp_Object v = plist_get (plist, intern (key));
  if (NILP (v))
    {
      if (required)
        xsignal2 (Qcmacs_gsurf_error,
                  build_string ("cookie is missing"), intern (key));
      return Qnil;
    }
  CHECK_STRING (v);
  return v;
}

/* :same-site -> gsurf's 0 none / 1 lax / 2 strict.  */
static int
cookie_same_site (Lisp_Object v)
{
  if (NILP (v))
    return 0;
  if (FIXNATP (v) && XFIXNAT (v) <= 2)
    return (int) XFIXNAT (v);
  Lisp_Object name = string_or_symbol_name (v);
  if (!strcmp (SSDATA (name), "none")) return 0;
  if (!strcmp (SSDATA (name), "lax"))  return 1;
  if (!strcmp (SSDATA (name), "strict")) return 2;
  xsignal2 (Qcmacs_gsurf_error, build_string ("bad :same-site"), v);
}

DEFUN ("cmacs-gsurf-add-cookie", Fcmacs_gsurf_add_cookie,
       Scmacs_gsurf_add_cookie, 2, 3, 0,
       doc: /* Add a cookie to the session of BUFFER's gsurf view.
COOKIE is a plist:
  :name STRING      required
  :value STRING     required
  :domain STRING    required; "example.com", or ".example.com" for the
                    host and its subdomains
  :path STRING      default "/"
  :expires NUMBER   Unix seconds; omitted, nil or <= 0 = session cookie
  :secure BOOL      https only
  :http-only BOOL   hidden from document.cookie
  :same-site SYM    `none' (default), `lax' or `strict'
The cookie goes into the view's own session -- its container's cookie
jar for a view in a container -- replacing one with the same name,
domain and path.  Asynchronous: optional CALLBACK is called with t when
stored or an error message string.  */)
  (Lisp_Object buffer, Lisp_Object cookie, Lisp_Object callback)
{
  GsurfView *gv = require_gsurf (buffer);
  CHECK_LIST (cookie);

  Lisp_Object name   = cookie_string (cookie, ":name", true);
  Lisp_Object value  = cookie_string (cookie, ":value", true);
  Lisp_Object domain = cookie_string (cookie, ":domain", true);
  Lisp_Object path   = cookie_string (cookie, ":path", false);
  Lisp_Object expires = plist_get (cookie, intern (":expires"));
  if (!NILP (expires))
    CHECK_NUMBER (expires);
  if (SCHARS (name) == 0)
    xsignal1 (Qcmacs_gsurf_error, build_string ("cookie :name is empty"));
  if (SCHARS (domain) == 0)
    xsignal1 (Qcmacs_gsurf_error, build_string ("cookie :domain is empty"));

  int same_site = cookie_same_site (plist_get (cookie, intern (":same-site")));

  /* Each encoded string is copied out at once: the next encoding call
     allocates, and Lisp string data must not be held across that.  gsurf
     copies the (borrowed) cookie strings before add_cookie_async
     returns, so the copies are freed right after the call.  */
  char *c_name   = g_strdup (utf8 (name));
  char *c_value  = g_strdup (utf8 (value));
  char *c_domain = g_strdup (utf8 (domain));
  char *c_path   = NILP (path) ? NULL : g_strdup (utf8 (path));

  GsurfCookie gc;
  memset (&gc, 0, sizeof gc);
  gc.name      = c_name;
  gc.value     = c_value;
  gc.domain    = c_domain;
  gc.path      = c_path;
  gc.expires   = NILP (expires) ? 0 : (gint64) XFLOATINT (expires);
  gc.secure    = !NILP (plist_get (cookie, intern (":secure")));
  gc.http_only = !NILP (plist_get (cookie, intern (":http-only")));
  gc.same_site = same_site;

  CmacsGsurfCookieCall *c = g_new0 (CmacsGsurfCookieCall, 1);
  c->gv        = g_object_ref (gv);
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  gsurf_view_add_cookie_async (gv, &gc, NULL, cookie_done, c);
  g_free (c_name);
  g_free (c_value);
  g_free (c_domain);
  g_free (c_path);
  return Qt;
}

DEFUN ("cmacs-gsurf-set-cookie-policy", Fcmacs_gsurf_set_cookie_policy,
       Scmacs_gsurf_set_cookie_policy, 2, 2, 0,
       doc: /* Set the cookie accept POLICY of BUFFER's view's session.
POLICY is `always', `never' or `no-third-party'.  The policy belongs to
the network session, so it applies to every view sharing it (all views
in the default container, or all views in one container).  */)
  (Lisp_Object buffer, Lisp_Object policy)
{
  GsurfView *gv = require_gsurf (buffer);
  Lisp_Object name = string_or_symbol_name (policy);
  int p;
  if (NILP (name))
    wrong_type_argument (Qsymbolp, policy);
  if (!strcmp (SSDATA (name), "always"))               p = 0;
  else if (!strcmp (SSDATA (name), "never"))           p = 1;
  else if (!strcmp (SSDATA (name), "no-third-party"))  p = 2;
  else
    xsignal2 (Qcmacs_gsurf_error, build_string ("unknown cookie policy"),
              policy);
  gsurf_view_set_cookie_accept_policy (gv, p);
  return Qt;
}

DEFUN ("cmacs-gsurf-set-proxy", Fcmacs_gsurf_set_proxy,
       Scmacs_gsurf_set_proxy, 2, 2, 0,
       doc: /* Route the network of BUFFER's view through proxy URI.
URI is e.g. "socks5://127.0.0.1:9050" or "http://proxy:3128"; nil or ""
returns to the system default.  The proxy belongs to the view's web
context, so it applies to every view sharing that session.  For a
per-container proxy use `cmacs-gsurf-container-set-network'.  */)
  (Lisp_Object buffer, Lisp_Object uri)
{
  GsurfView *gv = require_gsurf (buffer);
  if (!NILP (uri))
    CHECK_STRING (uri);
  gsurf_view_set_proxy (gv, NILP (uri) ? NULL : utf8 (uri));
  return Qt;
}

/* ── Containers ─────────────────────────────────────────────────────── */

/* The registry exists once the library is initialised; containers are
   defined by the `containers' module or by Emacs.  config_ensure is
   display-free, so these work before the first browser buffer.  */
static GsurfContainerRegistry *
registry (void)
{
  cmacs_gsurf_config_ensure ();
  return gsurf_container_registry_get_default ();
}

/* A container as a plist.  */
static Lisp_Object
container_plist (GsurfContainer *c)
{
  return listn (16,
                intern (":id"),        string_or_nil (gsurf_container_get_id (c)),
                intern (":name"),      string_or_nil (gsurf_container_get_name (c)),
                intern (":color"),     string_or_nil (gsurf_container_get_color (c)),
                intern (":temporary"), gsurf_container_get_temporary (c) ? Qt : Qnil,
                intern (":views"),     make_fixnum (gsurf_container_get_n_views (c)),
                intern (":data-dir"),  string_or_nil (gsurf_container_get_data_dir (c)),
                intern (":proxy"),     string_or_nil (gsurf_container_get_proxy (c)),
                intern (":user-agent"),
                string_or_nil (gsurf_container_get_user_agent (c)));
}

DEFUN ("cmacs-gsurf-containers", Fcmacs_gsurf_containers,
       Scmacs_gsurf_containers, 0, 0, 0,
       doc: /* Return the gsurf browsing containers as a list of plists.
Each has :id, :name, :color, :temporary, :views (live view count),
:data-dir, :proxy and :user-agent.  Persistent containers come first in
definition order, then temporary ones.  The default container (the
engine's own session) is not listed.  */)
  (void)
{
  GPtrArray *all = gsurf_container_registry_list (registry ());
  Lisp_Object out = Qnil;
  if (all != NULL)
    {
      for (guint i = all->len; i > 0; i--)
        out = Fcons (container_plist (g_ptr_array_index (all, i - 1)), out);
      g_ptr_array_unref (all);
    }
  return out;
}

DEFUN ("cmacs-gsurf-containers-enabled-p", Fcmacs_gsurf_containers_enabled_p,
       Scmacs_gsurf_containers_enabled_p, 0, 0, 0,
       doc: /* Return t when a container placement policy is installed.
That is the `containers' gsurf module being active: it decides which
container each new view opens in (host rules, the opener's container,
the new-tab policy).  Without it a view goes in the container it asks
for, or the default one.  */)
  (void)
{
  return gsurf_container_registry_has_resolver (registry ()) ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf-container-define", Fcmacs_gsurf_container_define,
       Scmacs_gsurf_container_define, 1, 3, 0,
       doc: /* Define (or rename/recolour) persistent container ID.
ID is 1-64 characters of [A-Za-z0-9_-] (not "temporary", "default" or a
"tmp-" name); optional NAME is its display name (default ID), COLOR a
CSS colour.  Its cookies and storage live under
$XDG_DATA_HOME/gsurf/containers/ID.  Returns the container's plist.  */)
  (Lisp_Object id, Lisp_Object name, Lisp_Object color)
{
  GError *err = NULL;
  CHECK_STRING (id);
  if (!NILP (name))  CHECK_STRING (name);
  if (!NILP (color)) CHECK_STRING (color);
  char *c_id    = g_strdup (utf8 (id));
  char *c_name  = NILP (name) ? NULL : g_strdup (utf8 (name));
  char *c_color = NILP (color) ? NULL : g_strdup (utf8 (color));
  GsurfContainer *c = gsurf_container_registry_define (
    registry (), c_id, c_name, c_color, &err);
  g_free (c_id);
  g_free (c_name);
  g_free (c_color);
  if (c == NULL)
    {
      Lisp_Object msg = build_string (err ? err->message : "define failed");
      g_clear_error (&err);
      xsignal2 (Qcmacs_gsurf_error, msg, id);
    }
  return container_plist (c);
}

DEFUN ("cmacs-gsurf-container-new-temporary",
       Fcmacs_gsurf_container_new_temporary,
       Scmacs_gsurf_container_new_temporary, 0, 1, 0,
       doc: /* Create a temporary container and return its id ("tmp-N").
Optional COLOR is a CSS colour.  The container and all its data are
destroyed shortly after its last view closes (or if no view ever uses
it).  Pass the id to `cmacs-gsurf-attach-in-container'; the string
"temporary" there creates one implicitly.  */)
  (Lisp_Object color)
{
  if (!NILP (color)) CHECK_STRING (color);
  GsurfContainer *c = gsurf_container_registry_new_temporary (
    registry (), NILP (color) ? NULL : utf8 (color));
  return c ? string_or_nil (gsurf_container_get_id (c)) : Qnil;
}

DEFUN ("cmacs-gsurf-container-set-network",
       Fcmacs_gsurf_container_set_network,
       Scmacs_gsurf_container_set_network, 2, 4, 0,
       doc: /* Give container ID its own PROXY and USER-AGENT.
PROXY is a URL (http, https, socks4, socks4a, socks5), "none" for a
direct connection, or nil for the global proxy.  PROXY-IGNORE is a list
of hosts that bypass it.  USER-AGENT (or nil) replaces the global user
agent for the container's views from their next navigation.  A live
session switches proxy at once.  Signals on an invalid proxy.  */)
  (Lisp_Object id, Lisp_Object proxy, Lisp_Object proxy_ignore,
   Lisp_Object user_agent)
{
  GError *err = NULL;
  CHECK_STRING (id);
  if (!NILP (proxy))      CHECK_STRING (proxy);
  if (!NILP (user_agent)) CHECK_STRING (user_agent);
  CHECK_LIST (proxy_ignore);

  /* Copy the ignore list into a NULL-terminated C vector; the strings are
     g_strdup'd because utf8 () may allocate (and GC) between elements.  */
  GPtrArray *ign = g_ptr_array_new_with_free_func (g_free);
  for (Lisp_Object t = proxy_ignore; CONSP (t); t = XCDR (t))
    {
      CHECK_STRING (XCAR (t));
      g_ptr_array_add (ign, g_strdup (utf8 (XCAR (t))));
    }
  g_ptr_array_add (ign, NULL);

  char *c_id    = g_strdup (utf8 (id));
  char *c_proxy = NILP (proxy) ? NULL : g_strdup (utf8 (proxy));
  char *c_ua    = NILP (user_agent) ? NULL : g_strdup (utf8 (user_agent));
  gboolean ok = gsurf_container_registry_set_network (
    registry (), c_id, c_proxy,
    ign->len > 1 ? (const gchar * const *) ign->pdata : NULL,
    c_ua, &err);
  g_free (c_id);
  g_free (c_proxy);
  g_free (c_ua);
  g_ptr_array_unref (ign);
  if (!ok)
    {
      Lisp_Object msg = build_string (err ? err->message : "set-network failed");
      g_clear_error (&err);
      xsignal2 (Qcmacs_gsurf_error, msg, id);
    }
  return Qt;
}

DEFUN ("cmacs-gsurf-attach-in-container", Fcmacs_gsurf_attach_in_container,
       Scmacs_gsurf_attach_in_container, 2, 4, 0,
       doc: /* Attach a gsurf view to BUFFER in browsing CONTAINER.
CONTAINER is a container id, "temporary" (a new temporary container),
"default" (the engine's own session), or nil (let the `containers'
module decide, else default).  Optional OPENER is the gsurf buffer this
one was opened from: it is recorded as the view's opener (see
`cmacs-gsurf-opener-id') and, with the module's inherit_opener, keeps
the link in the opener's container.  Optional URI is a placement hint
for host rules; it is not loaded.  WebKit fixes a view's session when
it is created, so a view's container never changes.  Like
`cmacs-gsurf-attach' this is a no-op on a buffer that already has a
view.  Returns t.  */)
  (Lisp_Object buffer, Lisp_Object container, Lisp_Object opener,
   Lisp_Object uri)
{
  CHECK_BUFFER (buffer);
  if (cmacs_gsurf_view_for_buffer (buffer))
    return Qt;
  container = string_or_symbol_name (container);
  if (!NILP (uri)) CHECK_STRING (uri);
  CmacsGsurfView *ov = NULL;
  if (!NILP (opener))
    {
      CHECK_BUFFER (opener);
      ov = cmacs_gsurf_view_for_buffer (opener);  /* gone -> no opener */
    }
  if (!cmacs_gsurf_runtime_ensure ())
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("gsurf backend unavailable (no display?)"));

  /* Copy out of Lisp before creating the view: view construction runs
     module hooks that may call back into Lisp (and GC).  */
  char *c_container = NILP (container) ? NULL : g_strdup (utf8 (container));
  char *c_uri       = NILP (uri) ? NULL : g_strdup (utf8 (uri));
  CmacsGsurfView *v = cmacs_gsurf_view_new_full (buffer, ov, c_container,
                                                 c_uri);
  g_free (c_container);
  g_free (c_uri);
  if (!v)
    xsignal1 (Qcmacs_gsurf_error, build_string ("failed to create gsurf view"));
  return Qt;
}

DEFUN ("cmacs-gsurf-container-id", Fcmacs_gsurf_container_id,
       Scmacs_gsurf_container_id, 1, 1, 0,
       doc: /* Return the id of the container BUFFER's view browses in.
Nil means the default container.  Fixed for the life of the view.  */)
  (Lisp_Object buffer)
{
  return string_or_nil (gsurf_view_get_container_id (require_gsurf (buffer)));
}

/* ── Identity (buffer tree) ─────────────────────────────────────────── */

DEFUN ("cmacs-gsurf-view-id", Fcmacs_gsurf_view_id, Scmacs_gsurf_view_id,
       1, 1, 0,
       doc: /* Return the process-unique gsurf id of BUFFER's view.
Ids start at 1 and are never reused, so they stay meaningful after a
view closes (an opener id can name a buffer that is gone).  */)
  (Lisp_Object buffer)
{
  return make_uint (gsurf_view_get_id (require_gsurf (buffer)));
}

DEFUN ("cmacs-gsurf-opener-id", Fcmacs_gsurf_opener_id,
       Scmacs_gsurf_opener_id, 1, 1, 0,
       doc: /* Return the view id BUFFER's view was opened from, or nil.
Nil means the user opened it directly.  The id is kept after the opener
closes; resolve it with `cmacs-gsurf-buffer-for-view-id'.  */)
  (Lisp_Object buffer)
{
  guint64 id = gsurf_view_get_opener_id (require_gsurf (buffer));
  return id ? make_uint (id) : Qnil;
}

DEFUN ("cmacs-gsurf-buffer-for-view-id", Fcmacs_gsurf_buffer_for_view_id,
       Scmacs_gsurf_buffer_for_view_id, 1, 1, 0,
       doc: /* Return the live gsurf buffer whose view has id ID, or nil.  */)
  (Lisp_Object id)
{
  if (!FIXNATP (id))
    return Qnil;
  GsurfView *gv = gsurf_view_lookup ((guint64) XFIXNAT (id));
  CmacsGsurfView *v = cmacs_gsurf_view_from_gsurf (gv);
  return v ? cmacs_gsurf_view_buffer (v) : Qnil;
}

/* ── Actions ────────────────────────────────────────────────────────── */

DEFUN ("cmacs-gsurf-actions", Fcmacs_gsurf_actions, Scmacs_gsurf_actions,
       0, 0, 0,
       doc: /* Return every gsurf action as an alist of (NAME . DESCRIPTION).
NAME is the canonical action string ("reload", "dark-mode-toggle", ...)
accepted by `cmacs-gsurf-dispatch-action' and by gsurf keybinding
configs.  The list is the whole GsurfAction enum; which of them do
something in an Emacs buffer depends on the modules loaded (see
`cmacs-gsurf-run-action', which also maps the core ones onto cmacs
commands).  Display-free.  */)
  (void)
{
  Lisp_Object out = Qnil;
  for (int a = GSURF_ACTION_LAST - 1; a > GSURF_ACTION_NONE; a--)
    {
      const char *nick = gsurf_action_to_string ((GsurfAction) a);
      const char *desc = gsurf_action_get_description ((GsurfAction) a);
      if (nick == NULL)
        continue;
      out = Fcons (Fcons (build_string (nick), build_string (desc ? desc : "")),
                   out);
    }
  return out;
}

DEFUN ("cmacs-gsurf-dispatch-action", Fcmacs_gsurf_dispatch_action,
       Scmacs_gsurf_dispatch_action, 2, 2, 0,
       doc: /* Offer gsurf ACTION to the modules, acting on BUFFER's view.
ACTION is an action name (string or symbol; `-' and `_' both accepted),
e.g. "dark-mode-toggle", "dark-mode-toggle-site" or "form-autofill".
Returns t when a module performed it and nil when nothing did (no
loaded module implements it -- the core navigation actions are not
module actions; `cmacs-gsurf-run-action' maps those to cmacs commands).
Signals `cmacs-gsurf-error' for an unknown action name, or one refused
in kiosk mode.  */)
  (Lisp_Object buffer, Lisp_Object action)
{
  GsurfView *gv = require_gsurf (buffer);
  Lisp_Object name = string_or_symbol_name (action);
  GError *err = NULL;
  if (NILP (name))
    wrong_type_argument (Qstringp, action);
  GsurfAction a = gsurf_action_from_string (utf8 (name));
  if (a == GSURF_ACTION_NONE)
    xsignal2 (Qcmacs_gsurf_error, build_string ("unknown gsurf action"),
              action);
  require_runtime ();
  /* print, save-page, ...: an action that hands the page over is a read
     of it.  gsurf knows which those are.  */
  if (!gsurf_view_check_secret_hold_run (gv, gsurf_action_to_string (a), NULL))
    cmacs_gsurf_require_no_secret (require_view (buffer));
  if (gsurf_module_manager_execute_action (gsurf_module_manager_get_default (),
                                           NULL, gv, a, &err))
    return Qt;
  if (err != NULL && g_error_matches (err, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED))
    {
      g_clear_error (&err);
      return Qnil;
    }
  Lisp_Object msg = build_string (err ? err->message : "action failed");
  g_clear_error (&err);
  xsignal2 (Qcmacs_gsurf_error, msg, action);
}

/* ── Input mode ─────────────────────────────────────────────────────── */

/* GsurfModePolicy -> lower-case symbol (`normal', `insert', ...).  */
static Lisp_Object
mode_symbol (GsurfModePolicy mode)
{
  const char *label = gsurf_mode_policy_get_label (mode);
  if (label == NULL)
    return Qnil;
  gchar *lower = g_ascii_strdown (label, -1);
  Lisp_Object sym = intern (lower);
  g_free (lower);
  return sym;
}

DEFUN ("cmacs-gsurf-input-modes", Fcmacs_gsurf_input_modes,
       Scmacs_gsurf_input_modes, 0, 0, 0,
       doc: /* Return the gsurf input modes as a list of symbols.
`normal' (keys are commands), `insert' (keys go to the page), `follow'
(link hints up), `find' and `passthrough' (every key, Escape included,
goes to the page).  Display-free.  */)
  (void)
{
  Lisp_Object out = Qnil;
  for (int m = GSURF_MODE_PASSTHROUGH; m >= GSURF_MODE_NORMAL; m--)
    out = Fcons (mode_symbol ((GsurfModePolicy) m), out);
  return out;
}

DEFUN ("cmacs-gsurf-input-mode", Fcmacs_gsurf_input_mode,
       Scmacs_gsurf_input_mode, 0, 0, 0,
       doc: /* Return the gsurf input mode in effect, as a symbol.
This is the mode the modal module published (see
`cmacs-gsurf-input-modes').  It only governs keys while a page holds the
keyboard (after \\[cmacs-gsurf-focus-page]); while Emacs has it, Emacs
keymaps apply.  Per-page typing is `cmacs-gsurf-editing-p'.  */)
  (void)
{
  if (!cmacs_gsurf_available_p ())
    return intern ("normal");
  return mode_symbol (gsurf_module_manager_get_mode (
                        gsurf_module_manager_get_default ()));
}

DEFUN ("cmacs-gsurf-set-input-mode", Fcmacs_gsurf_set_input_mode,
       Scmacs_gsurf_set_input_mode, 1, 1, 0,
       doc: /* Publish MODE as the gsurf input mode.
MODE is a symbol or string from `cmacs-gsurf-input-modes'.  This is what
the modal module itself does on `i' / Escape; it runs
`cmacs-gsurf-input-mode-changed-functions' when the mode in effect
changes.  It does not move keyboard focus.  */)
  (Lisp_Object mode)
{
  Lisp_Object name = string_or_symbol_name (mode);
  if (NILP (name))
    wrong_type_argument (Qsymbolp, mode);
  require_runtime ();
  for (int m = GSURF_MODE_NORMAL; m <= GSURF_MODE_PASSTHROUGH; m++)
    {
      const char *label = gsurf_mode_policy_get_label ((GsurfModePolicy) m);
      if (label && !g_ascii_strcasecmp (label, SSDATA (name)))
        {
          gsurf_module_manager_set_mode (gsurf_module_manager_get_default (),
                                         (GsurfModePolicy) m);
          return mode_symbol ((GsurfModePolicy) m);
        }
    }
  xsignal2 (Qcmacs_gsurf_error, build_string ("unknown input mode"), mode);
}

DEFUN ("cmacs-gsurf-editing-p", Fcmacs_gsurf_editing_p,
       Scmacs_gsurf_editing_p, 1, 1, 0,
       doc: /* Return t if an editable element has DOM focus in BUFFER's page.
A text input, textarea, contenteditable or select.  Changes are reported
through `cmacs-gsurf-editing-changed-functions'.  */)
  (Lisp_Object buffer)
{
  return gsurf_view_get_editing (require_gsurf (buffer)) ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf-typing-p", Fcmacs_gsurf_typing_p,
       Scmacs_gsurf_typing_p, 1, 1, 0,
       doc: /* Return t if a bare key for BUFFER's page would be typed text.
True when the modal module passes keys through (INSERT) or a page field
has focus in NORMAL mode; FOLLOW keeps the keys even over a field.  This
is the routing rule the page-focused key handler applies.  */)
  (Lisp_Object buffer)
{
  GsurfView *gv = require_gsurf (buffer);
  if (!cmacs_gsurf_available_p ())
    return gsurf_view_get_editing (gv) ? Qt : Qnil;
  return gsurf_module_manager_is_typing (gsurf_module_manager_get_default (),
                                         gv) ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf-blur-editable", Fcmacs_gsurf_blur_editable,
       Scmacs_gsurf_blur_editable, 1, 1, 0,
       doc: /* Leave the focused field in BUFFER's page.
Blurs `document.activeElement' and clears the editing state at once, so
the next page key is a command, not text.  Touches no keyboard focus.  */)
  (Lisp_Object buffer)
{
  gsurf_view_blur_editable (require_gsurf (buffer));
  return Qt;
}

/* mode-changed is emitted from inside GTK key dispatch and from
   `cmacs-gsurf-set-input-mode' itself; deliver it from an idle so the
   hook never runs nested inside either.  */
static gboolean
mode_changed_idle (gpointer data)
{
  GsurfModePolicy mode = (GsurfModePolicy) GPOINTER_TO_INT (data);
  cmacs_dispatch_safe_call2 (intern ("run-hook-with-args"),
                             intern ("cmacs-gsurf-input-mode-changed-functions"),
                             mode_symbol (mode));
  return G_SOURCE_REMOVE;
}

static void
on_mode_changed (GsurfModuleManager *mgr, GsurfModePolicy mode, gpointer user)
{
  (void) mgr; (void) user;
  GSource *src = g_idle_source_new ();
  g_source_set_callback (src, mode_changed_idle,
                         GINT_TO_POINTER ((int) mode), NULL);
  g_source_attach (src, cmacs_glib_get_context ());
  g_source_unref (src);
}

void
cmacs_gsurf_control_init (void)
{
  static gboolean wired = FALSE;
  if (wired)
    return;
  wired = TRUE;
  g_signal_connect (gsurf_module_manager_get_default (), "mode-changed",
                    G_CALLBACK (on_mode_changed), NULL);
}

/* ── Keybinding help ────────────────────────────────────────────────── */

DEFUN ("cmacs-gsurf-keybinds", Fcmacs_gsurf_keybinds,
       Scmacs_gsurf_keybinds, 0, 0, 0,
       doc: /* Return gsurf's keybinding help rows as a list of plists.
Each has :key (config notation), :pretty (display form), :description,
:source ("core" or the module name) and :action.  Rows are every core
`keybinds:' entry plus each active module that publishes keybindings,
core first, then by module and key.  Module rows act while a page holds
the keyboard; core rows are the standalone gsurf window's bindings,
which cmacs maps onto `cmacs-gsurf-mode-map' instead.  Rebuilt on every
call.  */)
  (void)
{
  Lisp_Object out = Qnil;
  cmacs_gsurf_config_ensure ();
  GPtrArray *rows =
    gsurf_module_manager_collect_keybinds (gsurf_module_manager_get_default ());
  if (rows == NULL)
    return Qnil;
  for (guint i = rows->len; i > 0; i--)
    {
      GsurfKeybindHelp *h = g_ptr_array_index (rows, i - 1);
      const char *key = gsurf_keybind_help_get_key (h);
      gchar *pretty = gsurf_keybind_help_pretty_key (key);
      out = Fcons (listn (10,
                          intern (":key"),    string_or_nil (key),
                          intern (":pretty"), string_or_nil (pretty ? pretty : key),
                          intern (":description"),
                          string_or_nil (gsurf_keybind_help_get_description (h)),
                          intern (":source"),
                          string_or_nil (gsurf_keybind_help_get_source (h)),
                          intern (":action"),
                          string_or_nil (gsurf_keybind_help_get_action (h))),
                   out);
      g_free (pretty);
    }
  g_ptr_array_unref (rows);
  return out;
}

/* ── gsurf 0.7: secret hold, secret fill, frames, export, site zoom ── *
 *
 * Every asynchronous call below follows the click-element pattern: the
 * GsurfView is ref-held across the gap, the one-shot Lisp callback sits
 * in the staticpro'd cookie registry, the completion hops onto the cmacs
 * main context before it builds a Lisp object, and the owning buffer is
 * re-resolved through the reverse map.  The callbacks of these calls get
 * t or a plist on success and (:error MESSAGE) on failure.  */

/* (:error MESSAGE) for an async callback.  */
static Lisp_Object
error_result (const char *message)
{
  return list2 (intern (":error"), build_string (message ? message : "gsurf error"));
}

/* A JavaScript string literal for S that cannot end the literal or the
   script: everything but ASCII letters, digits, space and a few
   punctuation characters is written as a \uXXXX escape of its UTF-16
   code units.  Returns NULL for S that is not UTF-8.  */
static char *
js_quote (const char *s)
{
  glong n = 0;
  gunichar2 *u = g_utf8_to_utf16 (s, -1, NULL, &n, NULL);
  GString *out;

  if (u == NULL)
    return NULL;
  out = g_string_sized_new ((gsize) n * 6 + 2);
  g_string_append_c (out, '"');
  for (glong i = 0; i < n; i++)
    {
      gunichar2 c = u[i];
      if (c < 0x80 && (g_ascii_isalnum ((gchar) c)
                       || strchr (" .#-_[]=:>~*+,()@", (int) c) != NULL)
          && c != 0)
        g_string_append_c (out, (gchar) c);
      else
        g_string_append_printf (out, "\\u%04x", (unsigned int) c);
    }
  g_string_append_c (out, '"');
  g_free (u);
  return g_string_free (out, FALSE);
}

/* The host of GV's page, lowercased, or NULL (about:blank, file:, a
   data: URI).  Freshly allocated.  */
static char *
view_host (GsurfView *gv)
{
  const gchar *uri = gsurf_view_get_uri (gv);
  GUri *parsed = uri ? g_uri_parse (uri, G_URI_FLAGS_NONE, NULL) : NULL;
  char *host = NULL;

  if (parsed != NULL)
    {
      const gchar *h = g_uri_get_host (parsed);
      if (h != NULL && *h != '\0')
        host = g_ascii_strdown (h, -1);
      g_uri_unref (parsed);
    }
  return host;
}

/* Check a FRAME argument: nil (the main frame), a fixnum id from
   `cmacs-gsurf-frames', or a string that is an id or a site ("host",
   "host:port", "*.host").  Never URI text: gsurf matches a site against
   the host of each frame's URI, and a URI is refused here rather than
   silently matching nothing.  Signals; allocates nothing, so a DEFUN
   calls it before anything else.  */
static void
check_frame_arg (Lisp_Object frame)
{
  if (NILP (frame) || FIXNATP (frame))
    return;
  CHECK_STRING (frame);
  if (memchr (SSDATA (frame), '/', SBYTES (frame)) != NULL
      || memchr (SSDATA (frame), '?', SBYTES (frame)) != NULL)
    xsignal2 (Qcmacs_gsurf_error,
              build_string ("a frame is an id or a site (host), not a URI"),
              frame);
}

/* A checked FRAME argument as gsurf takes it: a freshly allocated C
   string, or NULL for the main frame.  */
static char *
frame_arg (Lisp_Object frame)
{
  if (NILP (frame))
    return NULL;
  if (FIXNATP (frame))
    return g_strdup_printf ("%" pI "d", XFIXNAT (frame));
  if (SCHARS (frame) == 0)
    return NULL;
  return g_strdup (utf8 (frame));
}

DEFUN ("cmacs-gsurf-secret-hold-p", Fcmacs_gsurf_secret_hold_p,
       Scmacs_gsurf_secret_hold_p, 1, 1, 0,
       doc: /* Return non-nil when BUFFER's page is under a secret hold.
A hold is put on a page a secret (a password, a one-time code) was
typed into -- by `cmacs-gsurf-fill-secret', or by
`cmacs-gsurf-set-secret-hold'.  While it lasts every cmacs path that
reads the page refuses with `cmacs-gsurf-secret-hold': scripts,
snapshots, PDF and MHTML export, frame listings and frame scripts, and
the agent tools, D-Bus methods and emacsctl verbs built on them.  Only
a navigation that commits a new document ends it.  */)
  (Lisp_Object buffer)
{
  return cmacs_gsurf_view_secret_held (require_view (buffer)) ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf-set-secret-hold", Fcmacs_gsurf_set_secret_hold,
       Scmacs_gsurf_set_secret_hold, 1, 1, 0,
       doc: /* Put BUFFER's current page under a secret hold.
Use it after typing a secret into the page by any other means.  There is
deliberately no way to lift a hold: leaving the page does.  Returns t.  */)
  (Lisp_Object buffer)
{
  cmacs_gsurf_view_set_secret_hold (require_view (buffer));
  return Qt;
}

/* ── Filling a secret (human only) ── */

typedef struct
{
  GsurfView   *gv;          /* reffed for the async gap */
  uint64_t     cb_cookie;   /* 0 = no callback */
  char        *secret;      /* the secret, wiped before it is freed */
  size_t       secret_len;
  char        *host;        /* the page must still be on this host */
  bool         submit;
  char        *state;       /* the field script's value, owned */
  bool         js_failed;
} CmacsGsurfFill;

static void
fill_free (CmacsGsurfFill *c)
{
  if (c->secret != NULL)
    explicit_bzero (c->secret, c->secret_len);
  g_free (c->secret);
  g_free (c->host);
  g_free (c->state);
  g_object_unref (c->gv);
  g_free (c);
}

/* The field script: SELECTOR's first match, or the element that has the
   focus when SELECTOR is NULL; scrolled into view, focused, its contents
   selected so the secret replaces them.  Evaluates to "ok", "frame" (the
   focus is inside a frame), "readonly", "unfocused" or null.  It never
   reads or sets a value.  */
static char *
fill_field_script (const char *quoted_selector)
{
  return g_strdup_printf (
    "(function(){var s=%s;"
    "var e=s?document.querySelector(s):document.activeElement;"
    "if(!e||e===document.body||e===document.documentElement)return null;"
    "var t=e.tagName;if(t==='IFRAME'||t==='FRAME')return 'frame';"
    "var ok=e.isContentEditable||t==='TEXTAREA'||(t==='INPUT'&&"
    "!/^(button|checkbox|color|file|hidden|image|radio|range|reset|submit)$/i"
    ".test(e.type||''));"
    "if(!ok||e.disabled||e.readOnly)return 'readonly';"
    "if(e.scrollIntoView)e.scrollIntoView({block:'center',inline:'center'});"
    "e.focus({preventScroll:true});"
    "try{if(e.select)e.select();else{var r=document.createRange();"
    "r.selectNodeContents(e);var g=getSelection();g.removeAllRanges();"
    "g.addRange(r);}}catch(x){}"
    "if(document.activeElement!==e)return 'unfocused';return 'ok';})()",
    quoted_selector ? quoted_selector : "null");
}

static gboolean
fill_main (gpointer data)
{
  CmacsGsurfFill *c = data;
  Lisp_Object result = Qt;
  CmacsGsurfView *v = cmacs_gsurf_view_from_gsurf (c->gv);
  char *host = NULL;

  /* 1. The buffer, and the field.  No message below quotes the secret. */
  if (v == NULL)
    result = error_result ("gsurf buffer was killed; nothing was typed");
  else if (c->js_failed || c->state == NULL)
    result = error_result (c->js_failed
                           ? "the field could not be located; nothing was typed"
                           : "no such field on the page; nothing was typed");
  else if (strcmp (c->state, "frame") == 0)
    result = error_result ("the field is inside a frame; nothing was typed");
  else if (strcmp (c->state, "readonly") == 0)
    result = error_result ("not a field a secret can be typed into");
  else if (strcmp (c->state, "ok") != 0)
    result = error_result ("the field would not take the focus");
  /* 2. Still on the host the secret is for, read at the moment of
        typing: a redirect or a script may have moved the page.  */
  else if ((host = view_host (c->gv)) == NULL
           || strcmp (host, c->host) != 0)
    result = error_result ("the page left the host the secret is for; "
                           "nothing was typed");
  /* 3. The secret over the selection, then Enter when asked.  */
  else
    {
      char *err = NULL;
      if (!cmacs_gsurf_view_send_input (v, CMACS_GSURF_INPUT_TEXT, 0, 0, 0,
                                        0, c->secret, &err)
          || (c->submit
              && !cmacs_gsurf_view_send_input (
                   v, CMACS_GSURF_INPUT_KEY, 0, 0,
                   cmacs_gsurf_keyval_from_name ("Enter"), 0, NULL, &err)))
        result = error_result ("typing the secret failed");
      cmacs_gsurf_string_free (err);
    }

  g_free (host);
  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie, result);
  fill_free (c);
  return G_SOURCE_REMOVE;
}

static void
fill_located (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFill *c = user;
  GError *err = NULL;
  (void) source;
  c->state = gsurf_view_run_javascript_finish (c->gv, res, &err);
  c->js_failed = (err != NULL);
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), fill_main, c);
}

DEFUN ("cmacs-gsurf--asked-from-aside-p", Fcmacs_gsurf__asked_from_aside_p,
       Scmacs_gsurf__asked_from_aside_p, 0, 0, 0,
       doc: /* Return t if this does not run for a command of the user's.
That is under an RPC, a GLib callback, a Lisp thread, a timer, a process
filter or a hook, which is decided in C: no binding in the calling form
changes the answer.  It is
also t while `inhibit-interaction' or a variable of an agent's tool call
is non-nil.  */)
  (void)
{
  return cmacs_dispatch_asked_from_aside_p () ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf--rewrite-typed-uri", Fcmacs_gsurf__rewrite_typed_uri,
       Scmacs_gsurf__rewrite_typed_uri, 1, 1, 0,
       doc: /* Internal: what the gsurf modules make of INPUT, or nil.
INPUT is what the user typed at the prompt for an address.  Return the
address to load instead, or nil when no module wants the input (or none
is loaded).

A module may act on the input: `elisp' evaluates it and `open_in_emacs'
opens a file, both answering "about:blank".  So this is for the user's
prompt only: it signals `cmacs-gsurf-error' when
`cmacs-gsurf--asked-from-aside-p' says that the call is not the user's,
and nothing that loads a given address may call it.  */)
  (Lisp_Object input)
{
  GsurfModuleManager *mgr;
  gchar *out;
  Lisp_Object r;

  CHECK_STRING (input);
  if (cmacs_dispatch_asked_from_aside_p ())
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("address keywords are for the user only"));
  /* The modules load with the first view; this may be before it.  */
  if (!cmacs_gsurf_runtime_ensure ())
    return Qnil;
  mgr = gsurf_module_manager_get_default ();
  if (mgr == NULL)
    return Qnil;
  out = gsurf_module_manager_dispatch_rewrite_uri (mgr, utf8 (input));
  if (out == NULL)
    return Qnil;
  r = build_string (out);
  g_free (out);
  return r;
}

DEFUN ("cmacs-gsurf--fill-secret", Fcmacs_gsurf__fill_secret,
       Scmacs_gsurf__fill_secret, 4, 6, 0,
       doc: /* Internal: type SECRET into a field of BUFFER's page on HOST.
Use `cmacs-gsurf-fill-secret', which looks the secret up and asks.

HOST is the host the secret belongs to (case-insensitive); the page must
be on it when the call starts and again at the moment of typing.
SELECTOR is a CSS selector for the field, or nil for the field that has
the focus.  SUBMIT non-nil presses Enter afterwards.  The page is put
under a secret hold before anything else happens.  SECRET is copied to
memory that is wiped once typed; clear the caller's copy with
`clear-string'.  Optional CALLBACK gets t, or (:error MESSAGE) -- never
the secret.  Refused while `inhibit-interaction' is non-nil, and under an
RPC, a GLib callback, a Lisp thread, a timer, a process filter or a hook
whatever is bound: an RPC or agent never fills a secret.  */)
  (Lisp_Object buffer, Lisp_Object host, Lisp_Object selector,
   Lisp_Object secret, Lisp_Object submit, Lisp_Object callback)
{
  GsurfView *gv;
  CmacsGsurfFill *c;
  char *quoted = NULL;
  char *script;
  char *page_host;

  if (cmacs_dispatch_asked_from_aside_p ())
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("filling a secret is for the user only"));
  gv = require_gsurf (buffer);
  CHECK_STRING (host);
  CHECK_STRING (secret);
  if (SCHARS (host) == 0)
    xsignal1 (Qcmacs_gsurf_error, build_string ("a host is required"));
  if (SBYTES (secret) == 0)
    xsignal1 (Qcmacs_gsurf_error, build_string ("the secret is empty"));
  /* The secret's own bytes, without an encoding copy: a multibyte or
     ASCII string's internal form is UTF-8 for every character a secret
     can hold.  Anything else is refused rather than converted.  */
  if (!g_utf8_validate (SSDATA (secret), SBYTES (secret), NULL)
      || memchr (SSDATA (secret), '\0', SBYTES (secret)) != NULL)
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("the secret is not valid text"));
  for (ptrdiff_t i = 0; i < SBYTES (secret); i++)
    if (g_ascii_iscntrl (SREF (secret, i)))
      xsignal1 (Qcmacs_gsurf_error,
                build_string ("the secret holds a control character"));
  if (!NILP (selector))
    {
      CHECK_STRING (selector);
      quoted = js_quote (utf8 (selector));
      if (quoted == NULL)
        xsignal1 (Qcmacs_gsurf_error, build_string ("bad selector"));
    }

  /* 1. The page must be on HOST now.  */
  char *want = g_ascii_strdown (utf8 (host), -1);
  page_host = view_host (gv);
  if (page_host == NULL || strcmp (page_host, want) != 0)
    {
      g_free (page_host);
      g_free (want);
      g_free (quoted);
      xsignal1 (Qcmacs_gsurf_error,
                build_string ("the page is not on the secret's host"));
    }
  g_free (page_host);

  /* 2. The hold goes on before a single key is sent: a fill that fails
        half-way may have left part of the secret in the page.  */
  gsurf_view_set_secret_hold (gv);

  /* 3. Focus and select the field; type in fill_main.  */
  c = g_new0 (CmacsGsurfFill, 1);
  c->gv         = g_object_ref (gv);
  c->host       = want;
  c->submit     = !NILP (submit);
  c->secret_len = (size_t) SBYTES (secret);
  c->secret     = g_malloc (c->secret_len + 1);
  memcpy (c->secret, SSDATA (secret), c->secret_len);
  c->secret[c->secret_len] = '\0';
  c->cb_cookie  = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  script = fill_field_script (quoted);
  gsurf_view_run_javascript_async (gv, script, NULL, fill_located, c);
  g_free (script);
  g_free (quoted);
  return Qt;
}

/* ── Frames (gsurf 0.6) ── */

/* One frame call in flight.  KIND picks the completion.  */
enum
{
  FRAME_LIST,
  FRAME_SCRIPT,
  FRAME_CLICK,
  FRAME_TYPE
};

typedef struct
{
  GsurfView   *gv;          /* reffed for the async gap */
  uint64_t     cb_cookie;   /* 0 = no callback */
  int          kind;
  bool         gated;       /* a read: re-check the secret hold */
  char        *frame;       /* the frame as given, or NULL */
  char        *selector;    /* FRAME_TYPE: the field */
  char        *text;        /* FRAME_TYPE: the text */
  double       x, y;        /* FRAME_CLICK: point in the frame */
  unsigned int button, mods;
  char        *value;       /* result string, owned */
  double       fx, fy;      /* the frame's origin in the view */
  guint64      frame_id;
  char        *error;       /* owned, or NULL */
  bool         borrowed;    /* FRAME_TYPE: input focus was borrowed */
} CmacsGsurfFrameCall;

static void
frame_call_free (CmacsGsurfFrameCall *c)
{
  g_free (c->frame);
  g_free (c->selector);
  g_free (c->text);
  g_free (c->value);
  g_free (c->error);
  g_object_unref (c->gv);
  g_free (c);
}

static CmacsGsurfFrameCall *
frame_call_new (GsurfView *gv, int kind, Lisp_Object frame,
                Lisp_Object callback)
{
  CmacsGsurfFrameCall *c = g_new0 (CmacsGsurfFrameCall, 1);
  c->gv        = g_object_ref (gv);
  c->kind      = kind;
  c->frame     = frame_arg (frame);
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  return c;
}

static gboolean
frame_main (gpointer data)
{
  CmacsGsurfFrameCall *c = data;
  CmacsGsurfView *v = cmacs_gsurf_view_from_gsurf (c->gv);
  Lisp_Object result;

  if (c->kind == FRAME_TYPE)
    cmacs_gsurf_view_input_end (v, c->borrowed);

  if (v == NULL)
    result = error_result ("gsurf buffer was killed");
  else if (c->gated && cmacs_gsurf_view_secret_held (v))
    /* A secret was typed while the read ran: its answer is dropped.  */
    result = error_result (CMACS_GSURF_SECRET_HOLD_MESSAGE);
  else if (c->error != NULL)
    result = error_result (c->error);
  else
    switch (c->kind)
      {
      case FRAME_LIST:
        result = list2 (intern (":frames"),
                        build_string (c->value ? c->value : "[]"));
        break;
      case FRAME_SCRIPT:
        result = list (intern (":value"),
                       build_string (c->value ? c->value : ""),
                       intern (":x"), make_float (c->fx),
                       intern (":y"), make_float (c->fy),
                       intern (":frame-id"),
                       make_uint (c->frame_id));
        break;
      default:
        result = Qt;
        break;
      }

  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie, result);
  frame_call_free (c);
  return G_SOURCE_REMOVE;
}

static void
frame_finish (CmacsGsurfFrameCall *c, GError *err)
{
  if (err != NULL && c->error == NULL)
    c->error = g_strdup (err->message);
  g_main_context_invoke (cmacs_glib_get_context (), frame_main, c);
}

static void
frames_listed (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFrameCall *c = user;
  GError *err = NULL;
  (void) source;
  c->value = gsurf_view_list_frames_finish (c->gv, res, &err);
  frame_finish (c, err);
  g_clear_error (&err);
}

static void
frame_script_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFrameCall *c = user;
  GError *err = NULL;
  (void) source;
  c->value = gsurf_view_run_javascript_in_frame_finish (
    c->gv, res, &c->fx, &c->fy, &c->frame_id, &err);
  frame_finish (c, err);
  g_clear_error (&err);
}

/* FRAME_CLICK step 2: the frame's origin is known; click inside it.  */
static void
frame_click_located (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFrameCall *c = user;
  GError *err = NULL;
  char *v = NULL;
  (void) source;
  v = gsurf_view_run_javascript_in_frame_finish (c->gv, res, &c->fx, &c->fy,
                                                 &c->frame_id, &err);
  g_free (v);
  if (err == NULL)
    {
      /* The resolved id, so the click lands in the frame just measured
         even where several frames are on the site.  */
      char *id = g_strdup_printf ("%" G_GUINT64_FORMAT, c->frame_id);
      CmacsGsurfView *cv = cmacs_gsurf_view_from_gsurf (c->gv);
      bool borrowed = cmacs_gsurf_view_input_begin (cv);
      gsurf_view_send_click_in_frame (c->gv, c->frame_id ? id : NULL,
                                      c->x + c->fx, c->y + c->fy,
                                      c->fx, c->fy, c->button, c->mods,
                                      &err);
      cmacs_gsurf_view_input_end (cv, borrowed);
      g_free (id);
    }
  frame_finish (c, err);
  g_clear_error (&err);
}

static void
frame_typed (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFrameCall *c = user;
  GError *err = NULL;
  (void) source;
  gsurf_view_type_in_frame_finish (c->gv, res, &err);
  frame_finish (c, err);
  g_clear_error (&err);
}

/* FRAME_TYPE step 2: the field is located (and focused, as far as a
   script can) in its frame; type into it.  */
static void
frame_type_located (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfFrameCall *c = user;
  GError *err = NULL;
  double px = 0, py = 0;
  char *json;
  (void) source;
  json = gsurf_view_run_javascript_in_frame_finish (c->gv, res, &c->fx,
                                                    &c->fy, &c->frame_id,
                                                    &err);
  if (err != NULL)
    {
      g_free (json);
      frame_finish (c, err);
      g_clear_error (&err);
      return;
    }
  if (!parse_point (json, &px, &py))
    {
      g_free (json);
      c->error = g_strdup ("no element in the frame matches the selector");
      frame_finish (c, NULL);
      return;
    }
  g_free (json);

  char *id = g_strdup_printf ("%" G_GUINT64_FORMAT, c->frame_id);
  CmacsGsurfView *cv = cmacs_gsurf_view_from_gsurf (c->gv);
  c->borrowed = cmacs_gsurf_view_input_begin (cv);
  gsurf_view_type_in_frame_async (c->gv, c->frame_id ? id : NULL, c->selector,
                                  px + c->fx, py + c->fy, c->fx, c->fy,
                                  c->text, NULL, frame_typed, c);
  g_free (id);
}

DEFUN ("cmacs-gsurf-frames", Fcmacs_gsurf_frames, Scmacs_gsurf_frames,
       2, 2, 0,
       doc: /* List the frames of BUFFER's page; deliver them to CALLBACK.
Cross-origin frames are included, in document order, main frame first.
CALLBACK gets (:frames JSON), JSON an array of objects {id, uri, main,
parent, x, y, width, height, visible} (the box in the view's CSS
pixels), or (:error MESSAGE).  Needs gsurf's frames module (loaded by
default); without it the error says the call is not supported.  A frame
list is a read: signals `cmacs-gsurf-secret-hold' while the page holds a
secret.  */)
  (Lisp_Object buffer, Lisp_Object callback)
{
  CmacsGsurfView *v = require_view (buffer);
  GsurfView *gv = require_gsurf (buffer);
  cmacs_gsurf_require_no_secret (v);
  CmacsGsurfFrameCall *c = frame_call_new (gv, FRAME_LIST, Qnil, callback);
  c->gated = true;
  gsurf_view_list_frames_async (gv, NULL, frames_listed, c);
  return Qt;
}

DEFUN ("cmacs-gsurf-run-javascript-in-frame",
       Fcmacs_gsurf_run_javascript_in_frame,
       Scmacs_gsurf_run_javascript_in_frame, 4, 5, 0,
       doc: /* Run SCRIPT in one FRAME of BUFFER's page; deliver its value.
FRAME is nil (the main frame), an id from `cmacs-gsurf-frames' (a
fixnum or its decimal string), or a site: "host", "host:port" or
"*.host", matched against the host of each frame's URI -- never text in
the URI.  Several frames on the site: the one visible among them, else
an error naming their ids.  Optional REQUIRE is a CSS selector: only
frames with a matching element are considered.

CALLBACK gets (:value STRING :x X :y Y :frame-id ID) -- the value as a
string (JSON for non-strings) and the frame's origin in the view, which
added to a point measured in the frame gives a point for
`cmacs-gsurf-click' -- or (:error MESSAGE).  A script can read the page:
signals `cmacs-gsurf-secret-hold' while the page holds a secret, and a
value that comes back after a hold went on is dropped.  */)
  (Lisp_Object buffer, Lisp_Object frame, Lisp_Object script,
   Lisp_Object callback, Lisp_Object require)
{
  check_frame_arg (frame);
  CmacsGsurfView *v = require_view (buffer);
  GsurfView *gv = require_gsurf (buffer);
  CHECK_STRING (script);
  if (!NILP (require))
    CHECK_STRING (require);
  cmacs_gsurf_require_no_secret (v);
  CmacsGsurfFrameCall *c = frame_call_new (gv, FRAME_SCRIPT, frame,
                                           callback);
  c->gated = true;
  /* Copies: a second encoding may move the first string's data.  */
  char *req = NILP (require) ? NULL : g_strdup (utf8 (require));
  char *js  = g_strdup (utf8 (script));
  gsurf_view_run_javascript_in_frame_async (gv, c->frame, req, js, NULL,
                                            frame_script_done, c);
  g_free (req);
  g_free (js);
  return Qt;
}

DEFUN ("cmacs-gsurf-click-in-frame", Fcmacs_gsurf_click_in_frame,
       Scmacs_gsurf_click_in_frame, 4, 7, 0,
       doc: /* Click at X, Y inside FRAME of BUFFER's page.
X and Y are CSS pixels from the frame's own top-left, as
`getBoundingClientRect' reports inside the frame.  FRAME is as for
`cmacs-gsurf-run-javascript-in-frame'.  The frame's origin is measured
first, then the click is delivered: a trusted click where the backend
has native input, DOM events in the frame otherwise.  BUTTON and
MODIFIERS are as for `cmacs-gsurf-click'.  Asynchronous: optional
CALLBACK gets t or (:error MESSAGE).  A click is not a read, so a secret
hold does not refuse it.  */)
  (Lisp_Object buffer, Lisp_Object frame, Lisp_Object x, Lisp_Object y,
   Lisp_Object button, Lisp_Object modifiers, Lisp_Object callback)
{
  check_frame_arg (frame);
  GsurfView *gv = require_gsurf (buffer);
  CHECK_NUMBER (x);
  CHECK_NUMBER (y);
  unsigned int btn = 1;
  if (!NILP (button))
    {
      CHECK_FIXNAT (button);
      if (XFIXNAT (button) < 1 || XFIXNAT (button) > 3)
        args_out_of_range_3 (button, make_fixnum (1), make_fixnum (3));
      btn = (unsigned int) XFIXNAT (button);
    }
  unsigned int mask = modifier_mask (modifiers);
  CmacsGsurfFrameCall *c = frame_call_new (gv, FRAME_CLICK, frame, callback);
  c->x      = XFLOATINT (x);
  c->y      = XFLOATINT (y);
  c->button = btn;
  c->mods   = mask;
  /* A script that reads nothing: it only asks where the frame is.  */
  gsurf_view_run_javascript_in_frame_async (gv, c->frame, NULL, "null", NULL,
                                            frame_click_located, c);
  return Qt;
}

DEFUN ("cmacs-gsurf-type-in-frame", Fcmacs_gsurf_type_in_frame,
       Scmacs_gsurf_type_in_frame, 4, 5, 0,
       doc: /* Type TEXT into the field matching SELECTOR inside FRAME.
FRAME is as for `cmacs-gsurf-run-javascript-in-frame'.  The field is
located in its frame (scrolled into view and focused, as
`cmacs-gsurf-locate-script' does), clicked where the backend has native
input -- a script cannot move the focus into a cross-origin frame -- and
the keys follow; a newline is Enter.  Asynchronous: optional CALLBACK
gets t once the keys are handed over, or (:error MESSAGE).  Typing is
not a read, so a secret hold does not refuse it.  */)
  (Lisp_Object buffer, Lisp_Object frame, Lisp_Object selector,
   Lisp_Object text, Lisp_Object callback)
{
  check_frame_arg (frame);
  GsurfView *gv = require_gsurf (buffer);
  CHECK_STRING (selector);
  CHECK_STRING (text);
  CmacsGsurfFrameCall *c = frame_call_new (gv, FRAME_TYPE, frame, callback);
  c->selector = g_strdup (utf8 (selector));
  c->text     = g_strdup (utf8 (text));
  gchar *js = gsurf_view_locate_script (c->selector);
  gsurf_view_run_javascript_in_frame_async (gv, c->frame, NULL, js, NULL,
                                            frame_type_located, c);
  g_free (js);
  return Qt;
}

/* ── Export (gsurf 0.7) ── */

typedef struct
{
  GsurfView *gv;          /* reffed for the async gap */
  uint64_t   cb_cookie;   /* 0 = no callback */
  char      *error;       /* owned, or NULL */
} CmacsGsurfExport;

static gboolean
export_main (gpointer data)
{
  CmacsGsurfExport *c = data;
  Lisp_Object result = c->error ? error_result (c->error) : Qt;
  if (c->cb_cookie)
    cmacs_dispatch_callback_invoke1 (c->cb_cookie, result);
  g_free (c->error);
  g_object_unref (c->gv);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
export_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfExport *c = user;
  GError *err = NULL;
  (void) source;
  if (!gsurf_view_export_finish (c->gv, res, &err))
    c->error = g_strdup (err ? err->message : "export failed");
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), export_main, c);
}

DEFUN ("cmacs-gsurf-export-page", Fcmacs_gsurf_export_page,
       Scmacs_gsurf_export_page, 2, 4, 0,
       doc: /* Save or print BUFFER's page.
KIND is `mhtml' (the page and its resources as one MHTML file), `pdf'
(printed to a PDF file, no dialog) or `print' (the print dialog).  FILE
is an absolute file name, required for `mhtml' and `pdf' and ignored for
`print'; an existing file is replaced.  Asynchronous: optional CALLBACK
gets t when the page is saved or printed, or (:error MESSAGE); a dialog
the user cancels is an error.  The file is made from the page: signals
`cmacs-gsurf-secret-hold' while the page holds a secret.  */)
  (Lisp_Object buffer, Lisp_Object kind, Lisp_Object file,
   Lisp_Object callback)
{
  CmacsGsurfView *v = require_view (buffer);
  GsurfView *gv = require_gsurf (buffer);
  GsurfViewExport k;
  Lisp_Object path = Qnil;

  CHECK_SYMBOL (kind);
  if (EQ (kind, intern ("mhtml")))
    k = GSURF_VIEW_EXPORT_MHTML;
  else if (EQ (kind, intern ("pdf")))
    k = GSURF_VIEW_EXPORT_PDF;
  else if (EQ (kind, intern ("print")))
    k = GSURF_VIEW_EXPORT_PRINT;
  else
    xsignal2 (Qcmacs_gsurf_error,
              build_string ("export kind is mhtml, pdf or print"), kind);
  if (k != GSURF_VIEW_EXPORT_PRINT)
    {
      CHECK_STRING (file);
      if (NILP (Ffile_name_absolute_p (file))
          || SREF (file, 0) != '/')
        xsignal2 (Qcmacs_gsurf_error,
                  build_string ("export needs an absolute file name"), file);
      path = ENCODE_FILE (file);
    }
  cmacs_gsurf_require_no_secret (v);

  CmacsGsurfExport *c = g_new0 (CmacsGsurfExport, 1);
  c->gv        = g_object_ref (gv);
  c->cb_cookie = NILP (callback) ? 0
    : cmacs_dispatch_callback_register (callback);
  gsurf_view_export_async (gv, k, NILP (path) ? NULL : SSDATA (path), NULL,
                           export_done, c);
  return Qt;
}

/* ── Per-site zoom (gsurf 0.7) ── */

/* One store, for the file Lisp names; replaced when the name changes.  */
static GsurfSiteZoom *site_zoom = NULL;

static GsurfSiteZoom *
site_zoom_for (Lisp_Object file)
{
  CHECK_STRING (file);
  Lisp_Object enc = ENCODE_FILE (Fexpand_file_name (file, Qnil));
  const char *path = SSDATA (enc);

  if (site_zoom == NULL
      || g_strcmp0 (gsurf_site_zoom_get_path (site_zoom), path) != 0)
    {
      GError *err = NULL;
      g_clear_object (&site_zoom);
      site_zoom = gsurf_site_zoom_new (path);
      if (!gsurf_site_zoom_load (site_zoom, &err))
        {
          /* A file that cannot be read leaves an empty store; the next
             write replaces it.  Said once, here.  */
          g_warning ("gsurf site zoom: %s", err ? err->message : "load failed");
          g_clear_error (&err);
        }
    }
  return site_zoom;
}

DEFUN ("cmacs-gsurf-site-zoom-lookup", Fcmacs_gsurf_site_zoom_lookup,
       Scmacs_gsurf_site_zoom_lookup, 2, 2, 0,
       doc: /* Return the zoom level remembered in FILE for URI's site, or nil.
A site is the URI's host, lowercased, without the port.  FILE is the
YAML store (`cmacs-gsurf-site-zoom-file').  Display-free.  */)
  (Lisp_Object file, Lisp_Object uri)
{
  double level = 1.0;
  CHECK_STRING (uri);
  GsurfSiteZoom *z = site_zoom_for (file);
  bool found = gsurf_site_zoom_lookup (z, utf8 (uri), &level);
  return found ? make_float (level) : Qnil;
}

DEFUN ("cmacs-gsurf-site-zoom-remember", Fcmacs_gsurf_site_zoom_remember,
       Scmacs_gsurf_site_zoom_remember, 4, 4, 0,
       doc: /* Remember LEVEL for URI's site in FILE.
A LEVEL equal to DEFAULT-LEVEL forgets the site.  The file is written
owner-only, atomically, only when something changed; a URI without a
host is ignored.  Returns t, or signals when the file cannot be
written (the level is remembered in memory either way).  */)
  (Lisp_Object file, Lisp_Object uri, Lisp_Object level,
   Lisp_Object default_level)
{
  GError *err = NULL;
  CHECK_STRING (uri);
  CHECK_NUMBER (level);
  CHECK_NUMBER (default_level);
  GsurfSiteZoom *z = site_zoom_for (file);
  if (!gsurf_site_zoom_remember (z, utf8 (uri), XFLOATINT (level),
                                 XFLOATINT (default_level), &err))
    {
      Lisp_Object msg = build_string (err ? err->message : "write failed");
      g_clear_error (&err);
      xsignal1 (Qcmacs_gsurf_error, msg);
    }
  return Qt;
}

DEFUN ("cmacs-gsurf-site-for-uri", Fcmacs_gsurf_site_for_uri,
       Scmacs_gsurf_site_for_uri, 1, 1, 0,
       doc: /* Return the site URI's zoom is remembered under, or nil.
Its host, lowercased, without the port; nil for about:, file: and data:
URIs.  Display-free.  */)
  (Lisp_Object uri)
{
  CHECK_STRING (uri);
  gchar *site = gsurf_site_zoom_site_for_uri (utf8 (uri));
  Lisp_Object r = string_or_nil (site);
  g_free (site);
  return r;
}

/* ── Registration ───────────────────────────────────────────────────── */

/* ── gsurf 0.9 - 0.11: sound, source, commands, per-site settings ── */

DEFUN ("cmacs-gsurf-muted-p", Fcmacs_gsurf_muted_p, Scmacs_gsurf_muted_p,
       1, 1, 0,
       doc: /* Return non-nil when BUFFER's page is muted.  */)
  (Lisp_Object buffer)
{
  return gsurf_view_get_muted (require_gsurf (buffer)) ? Qt : Qnil;
}

DEFUN ("cmacs-gsurf-set-muted", Fcmacs_gsurf_set_muted,
       Scmacs_gsurf_set_muted, 2, 2, 0,
       doc: /* Mute BUFFER's page when MUTED is non-nil, else unmute it.
Every sound of the page is meant, and the pages the buffer goes to next
stay muted too.  Returns MUTED as t or nil.  */)
  (Lisp_Object buffer, Lisp_Object muted)
{
  gsurf_view_set_muted (require_gsurf (buffer), !NILP (muted));
  return NILP (muted) ? Qnil : Qt;
}

DEFUN ("cmacs-gsurf-playing-audio-p", Fcmacs_gsurf_playing_audio_p,
       Scmacs_gsurf_playing_audio_p, 1, 1, 0,
       doc: /* Return non-nil while BUFFER's page plays sound.
A muted page that plays counts.  */)
  (Lisp_Object buffer)
{
  return gsurf_view_get_playing_audio (require_gsurf (buffer)) ? Qt : Qnil;
}

typedef struct
{
  GsurfView *gv;          /* reffed for the async gap */
  uint64_t   cb_cookie;
  GBytes    *bytes;       /* owned, or NULL */
  char      *mime;        /* owned, or NULL */
  char      *error;       /* owned, or NULL */
} CmacsGsurfSource;

static gboolean
source_main (gpointer data)
{
  CmacsGsurfSource *c = data;
  Lisp_Object result;

  /* A secret typed while the bytes were on their way.  The source is what
     the server sent and would not have it, but a held page is not read.  */
  if (c->bytes != NULL
      && cmacs_gsurf_view_secret_held (cmacs_gsurf_view_from_gsurf (c->gv)))
    result = error_result ("the page holds a secret");
  else if (c->bytes != NULL)
    {
      gsize n = 0;
      const char *p = g_bytes_get_data (c->bytes, &n);
      result = list4 (intern (":source"),
                      make_unibyte_string (p ? p : "", (ptrdiff_t) n),
                      intern (":mime"), string_or_nil (c->mime));
    }
  else
    result = error_result (c->error);
  cmacs_dispatch_callback_invoke1 (c->cb_cookie, result);
  g_clear_pointer (&c->bytes, g_bytes_unref);
  g_free (c->mime);
  g_free (c->error);
  g_object_unref (c->gv);
  g_free (c);
  return G_SOURCE_REMOVE;
}

static void
source_done (GObject *source, GAsyncResult *res, gpointer user)
{
  CmacsGsurfSource *c = user;
  GError *err = NULL;
  (void) source;
  c->bytes = gsurf_view_get_source_finish (c->gv, res, &c->mime, &err);
  if (c->bytes == NULL)
    c->error = g_strdup (err ? err->message : "no source");
  g_clear_error (&err);
  g_main_context_invoke (cmacs_glib_get_context (), source_main, c);
}

DEFUN ("cmacs-gsurf-get-source", Fcmacs_gsurf_get_source,
       Scmacs_gsurf_get_source, 2, 2, 0,
       doc: /* Get the source of BUFFER's page as the server sent it.
Not the page as its scripts changed it.  Asynchronous: CALLBACK gets
(:source BYTES :mime TYPE), BYTES being a unibyte string and TYPE a
string or nil, or (:error MESSAGE).  Reads the page: signals
`cmacs-gsurf-secret-hold' while it holds a secret.  */)
  (Lisp_Object buffer, Lisp_Object callback)
{
  CmacsGsurfView *v = require_view (buffer);
  GsurfView *gv = require_gsurf (buffer);

  cmacs_gsurf_require_no_secret (v);
  CmacsGsurfSource *c = g_new0 (CmacsGsurfSource, 1);
  c->gv = g_object_ref (gv);
  c->cb_cookie = cmacs_dispatch_callback_register (callback);
  gsurf_view_get_source_async (gv, NULL, source_done, c);
  return Qt;
}

DEFUN ("cmacs-gsurf-execute-command", Fcmacs_gsurf_execute_command,
       Scmacs_gsurf_execute_command, 2, 2, 0,
       doc: /* Run COMMAND, a gsurf command line, on BUFFER's page.
A module registers its commands when it is on: "reader-toggle" and
"reader-theme-next" (reader), "media-play-pause" (mpris),
"userscript-install URL" (userscripts).  Returns t.  Signals
`cmacs-gsurf-error' for a command nothing registered or one that failed,
and `cmacs-gsurf-secret-hold' while the page holds a secret, whatever
the command: a command can be a script.  */)
  (Lisp_Object buffer, Lisp_Object command)
{
  CmacsGsurfView *v = require_view (buffer);
  GsurfView *gv = require_gsurf (buffer);
  GError *err = NULL;

  CHECK_STRING (command);
  require_runtime ();
  cmacs_gsurf_require_no_secret (v);
  if (gsurf_module_manager_execute_command (gsurf_module_manager_get_default (),
                                            NULL, gv, utf8 (command), &err))
    return Qt;
  Lisp_Object msg = build_string (err ? err->message : "the command failed");
  g_clear_error (&err);
  xsignal2 (Qcmacs_gsurf_error, msg, command);
}

DEFUN ("cmacs-gsurf-sandboxed-p", Fcmacs_gsurf_sandboxed_p,
       Scmacs_gsurf_sandboxed_p, 0, 0, 0,
       doc: /* Return non-nil when page processes run in WebKit's sandbox.
Nil when `cmacs-gsurf-sandbox' is off, and where bubblewrap cannot start
the sandbox, which is tried once.  Display-free.  */)
  (void)
{
  return cmacs_gsurf_sandboxed_p () ? Qt : Qnil;
}

/* The store of per-site settings, or signal.  gsurf's own main() makes
   it; an embedder has to, or `sites:' and every module that asks it see
   nothing at all.  */
static GsurfSiteSettings *
require_site_settings (void)
{
  GsurfSiteSettings *store = gsurf_site_settings_get_default ();
  if (store == NULL)
    xsignal1 (Qcmacs_gsurf_error,
              build_string ("no per-site settings (open a gsurf buffer first)"));
  return store;
}

DEFUN ("cmacs-gsurf--site-settings-open", Fcmacs_gsurf__site_settings_open,
       Scmacs_gsurf__site_settings_open, 1, 1, 0,
       doc: /* Make the store of per-site settings, kept in FILE.
FILE nil keeps choices in memory only.  The `sites:' section of the
configuration is the layer below.  Display-free.  */)
  (Lisp_Object file)
{
  GsurfSiteSettings *store;
  GError *err = NULL;
  Lisp_Object path = Qnil;

  if (!NILP (file))
    {
      CHECK_STRING (file);
      path = ENCODE_FILE (Fexpand_file_name (file, Qnil));
    }
  cmacs_gsurf_config_ensure ();
  store = gsurf_site_settings_new (NILP (path) ? NULL : SSDATA (path));
  gsurf_site_settings_set_config (store, gsurf_config_get_default ());
  if (!NILP (path) && !gsurf_site_settings_load (store, &err))
    g_warning ("gsurf site settings: %s", err ? err->message : "load failed");
  g_clear_error (&err);
  gsurf_site_settings_set_default (store);
  g_object_unref (store);
  return Qt;
}

DEFUN ("cmacs-gsurf-site-settings", Fcmacs_gsurf_site_settings,
       Scmacs_gsurf_site_settings, 1, 1, 0,
       doc: /* Return the settings of the site HOST.
A list of plists, one per setting: :key, :value (a string, or nil when
only a module that is off knows it; zoom is not among them, see
`cmacs-gsurf-remember-zoom'), :source ("session", "site",
"config", "module" or "default"), :choices (a list, or nil for a free
value), :reload (non-nil when a page has to be loaded again for it) and
:description.  */)
  (Lisp_Object host)
{
  GsurfSiteSettings *store = require_site_settings ();
  const gchar *const *keys = gsurf_site_settings_list_keys ();
  Lisp_Object out = Qnil;

  CHECK_STRING (host);
  char *name = g_strdup (utf8 (host));
  for (guint i = 0; keys[i] != NULL; i++)
    {
      GsurfSiteSettingSource from = GSURF_SITE_SETTING_SOURCE_DEFAULT;
      if (!strcmp (keys[i], "zoom"))
        continue;
      gchar *value = gsurf_site_settings_describe (store, name, keys[i], &from);
      const gchar *const *c = gsurf_site_settings_key_get_choices (keys[i]);
      Lisp_Object choices = Qnil;
      for (guint j = 0; c != NULL && c[j] != NULL; j++)
        choices = Fcons (build_string (c[j]), choices);
      out = Fcons (CALLN (Flist, intern (":key"), build_string (keys[i]),
                          intern (":value"), string_or_nil (value),
                          intern (":source"),
                          string_or_nil (gsurf_site_setting_source_to_string (from)),
                          intern (":choices"), Fnreverse (choices),
                          intern (":reload"),
                          gsurf_site_settings_key_needs_reload (keys[i])
                          ? Qt : Qnil,
                          intern (":description"),
                          string_or_nil (gsurf_site_settings_key_get_description
                                         (keys[i]))),
                   out);
      g_free (value);
    }
  g_free (name);
  return Fnreverse (out);
}

DEFUN ("cmacs-gsurf-site-set", Fcmacs_gsurf_site_set, Scmacs_gsurf_site_set,
       3, 3, 0,
       doc: /* Set KEY to VALUE for the site PATTERN and apply it at once.
PATTERN is a host, or "*.domain" for a domain and everything under it.
VALUE is a string; nil forgets the choice.  Pages of the site are loaded
again when the setting needs it.  Returns how many were.  Signals
`cmacs-gsurf-error' for a wrong pattern, key or value.  */)
  (Lisp_Object pattern, Lisp_Object key, Lisp_Object value)
{
  GsurfSiteSettings *store = require_site_settings ();
  GError *err = NULL;
  guint n = 0;

  CHECK_STRING (pattern);
  CHECK_STRING (key);
  if (!NILP (value))
    CHECK_STRING (value);
  if (!strcmp (SSDATA (key), "zoom"))
    xsignal2 (Qcmacs_gsurf_error,
              build_string ("zoom has a memory of its own: "
                            "`cmacs-gsurf-remember-zoom'"), key);
  char *p = g_strdup (utf8 (pattern));
  char *k = g_strdup (utf8 (key));
  char *val = NILP (value) ? NULL : g_strdup (utf8 (value));
  gboolean ok = gsurf_site_settings_set (store, p, k, val, &err);
  /* What a module decides (dark mode, sound, ...) follows by itself. */
  if (ok && gsurf_site_settings_key_needs_reload (k))
    n = cmacs_gsurf_reload_site (p);
  g_free (p);
  g_free (k);
  g_free (val);
  if (!ok)
    {
      Lisp_Object msg = build_string (err ? err->message : "not set");
      g_clear_error (&err);
      xsignal2 (Qcmacs_gsurf_error, msg, key);
    }
  return make_fixnum (n);
}

void
syms_of_cmacs_gsurf_control (void)
{
  /* Page input */
  defsubr (&Scmacs_gsurf_keyval);
  defsubr (&Scmacs_gsurf_modifier_mask);
  defsubr (&Scmacs_gsurf_send_key);
  defsubr (&Scmacs_gsurf_click);
  defsubr (&Scmacs_gsurf_type);
  defsubr (&Scmacs_gsurf_locate_script);
  defsubr (&Scmacs_gsurf__parse_point);
  defsubr (&Scmacs_gsurf_click_element);
  /* Cookies + network */
  defsubr (&Scmacs_gsurf_add_cookie);
  defsubr (&Scmacs_gsurf_set_cookie_policy);
  defsubr (&Scmacs_gsurf_set_proxy);
  /* Containers */
  defsubr (&Scmacs_gsurf_containers);
  defsubr (&Scmacs_gsurf_containers_enabled_p);
  defsubr (&Scmacs_gsurf_container_define);
  defsubr (&Scmacs_gsurf_container_new_temporary);
  defsubr (&Scmacs_gsurf_container_set_network);
  defsubr (&Scmacs_gsurf_attach_in_container);
  defsubr (&Scmacs_gsurf_container_id);
  /* Identity */
  defsubr (&Scmacs_gsurf_view_id);
  defsubr (&Scmacs_gsurf_opener_id);
  defsubr (&Scmacs_gsurf_buffer_for_view_id);
  /* Actions */
  defsubr (&Scmacs_gsurf_actions);
  defsubr (&Scmacs_gsurf_dispatch_action);
  /* Input mode */
  defsubr (&Scmacs_gsurf_input_modes);
  defsubr (&Scmacs_gsurf_input_mode);
  defsubr (&Scmacs_gsurf_set_input_mode);
  defsubr (&Scmacs_gsurf_editing_p);
  defsubr (&Scmacs_gsurf_typing_p);
  defsubr (&Scmacs_gsurf_blur_editable);
  /* Keybinding help */
  defsubr (&Scmacs_gsurf_keybinds);
  /* gsurf 0.7: secret hold + fill, frames, export, site zoom */
  defsubr (&Scmacs_gsurf_secret_hold_p);
  defsubr (&Scmacs_gsurf_set_secret_hold);
  defsubr (&Scmacs_gsurf__asked_from_aside_p);
  defsubr (&Scmacs_gsurf__rewrite_typed_uri);
  defsubr (&Scmacs_gsurf__fill_secret);
  defsubr (&Scmacs_gsurf_frames);
  defsubr (&Scmacs_gsurf_run_javascript_in_frame);
  defsubr (&Scmacs_gsurf_click_in_frame);
  defsubr (&Scmacs_gsurf_type_in_frame);
  defsubr (&Scmacs_gsurf_export_page);
  defsubr (&Scmacs_gsurf_site_zoom_lookup);
  defsubr (&Scmacs_gsurf_site_zoom_remember);
  defsubr (&Scmacs_gsurf_site_for_uri);
  /* gsurf 0.9 - 0.11: sound, source, commands, per-site settings */
  defsubr (&Scmacs_gsurf_muted_p);
  defsubr (&Scmacs_gsurf_set_muted);
  defsubr (&Scmacs_gsurf_playing_audio_p);
  defsubr (&Scmacs_gsurf_get_source);
  defsubr (&Scmacs_gsurf_execute_command);
  defsubr (&Scmacs_gsurf_sandboxed_p);
  defsubr (&Scmacs_gsurf__site_settings_open);
  defsubr (&Scmacs_gsurf_site_settings);
  defsubr (&Scmacs_gsurf_site_set);
}

#endif /* HAVE_CMACS_GSURF */
