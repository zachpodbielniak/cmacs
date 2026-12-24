/*
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 */

/* cmacs-dbus-iface-search.c --- search/replace/occur via D-Bus.
 * Mirrors cmacsgi's `search', `replace', and `occur' subcommands. */

#include <config.h>

#ifdef HAVE_CMACS_GLIB

#include "cmacs-dbus.h"
#include "cmacs-dbus-internal.h"

#include <gio/gio.h>
#include <string.h>

static const gchar *iface_xml =
  "<node>"
  "  <interface name='org.cmacs.Editor1.Search'>"
  "    <method name='Search'>"
  "      <arg type='s' name='pattern' direction='in'/>"
  "      <arg type='s' name='hits' direction='out'/>"
  "    </method>"
  "    <method name='Replace'>"
  "      <arg type='s' name='pattern' direction='in'/>"
  "      <arg type='s' name='replacement' direction='in'/>"
  "      <arg type='s' name='count' direction='out'/>"
  "    </method>"
  "    <method name='Occur'>"
  "      <arg type='s' name='pattern' direction='in'/>"
  "      <arg type='s' name='matches' direction='out'/>"
  "    </method>"
  "  </interface>"
  "</node>";

static GDBusNodeInfo *iface_info = NULL;

/* Both loops below step one character past an empty match (`$', `x*').
   re-search-forward leaves point where such a match is, so searching on
   from there finds it again for ever -- on the editor's main thread.  */
static void
on_method_call (GDBusConnection *c, const gchar *s, const gchar *o,
                const gchar *i, const gchar *m, GVariant *p,
                GDBusMethodInvocation *iv, gpointer u)
{
  (void) c; (void) s; (void) o; (void) i; (void) u;

  /* Served from the capability table when the method has a row in
     cmacs-dbus-forward-table.h; the bodies below are the methods
     that have none.  */
  if (cmacs_dbus_forward (i, m, p, iv))
    return;

  if (g_strcmp0 (m, "Search") == 0)
    {
      const gchar *pat;
      const gchar *args[1];
      g_variant_get (p, "(&s)", &pat);
      args[0] = pat;
      cmacs_dbus_eval_to_reply (iv,
        "(save-excursion"
        " (let ((c 0) (pos (point-min)))"
        "  (while (and (<= pos (point-max))"
        "              (goto-char pos)"
        "              (re-search-forward \"%s\" nil t))"
        "    (setq c (1+ c)"
        "          pos (if (= (match-beginning 0) (match-end 0))"
        "                  (1+ (point)) (point))))"
        "  (format \"%%d match(es)\" c)))",
        args, 1);
    }
  else if (g_strcmp0 (m, "Replace") == 0)
    {
      const gchar *pat, *rep;
      const gchar *args[2];
      g_variant_get (p, "(&s&s)", &pat, &rep);
      args[0] = pat; args[1] = rep;
      cmacs_dbus_eval_to_reply (iv,
        "(save-excursion"
        " (let ((c 0) (pos (point-min)) empty)"
        "  (while (and (<= pos (point-max))"
        "              (goto-char pos)"
        "              (re-search-forward \"%s\" nil t))"
        "    (setq empty (= (match-beginning 0) (match-end 0)))"
        "    (replace-match \"%s\" t nil)"
        "    (setq c (1+ c) pos (if empty (1+ (point)) (point))))"
        "  (format \"%%d replacement(s)\" c)))",
        args, 2);
    }
  else
    g_dbus_method_invocation_return_dbus_error (
      iv, "org.freedesktop.DBus.Error.UnknownMethod", m);
}

static const GDBusInterfaceVTable vtable = {
  on_method_call, NULL, NULL, { NULL }
};

guint
cmacs_dbus_iface_search_register (GDBusConnection *conn, const gchar *path,
                                   GError **error)
{
  if (iface_info == NULL)
    {
      iface_info = g_dbus_node_info_new_for_xml (iface_xml, error);
      if (iface_info == NULL) return 0;
    }
  return g_dbus_connection_register_object (
    conn, path, iface_info->interfaces[0], &vtable, NULL, NULL, error);
}

void
cmacs_dbus_iface_search_unregister (GDBusConnection *conn, guint id)
{
  if (id > 0) g_dbus_connection_unregister_object (conn, id);
  if (iface_info != NULL) { g_dbus_node_info_unref (iface_info); iface_info = NULL; }
}

#endif /* HAVE_CMACS_GLIB */
