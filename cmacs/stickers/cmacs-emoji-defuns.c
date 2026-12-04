/* cmacs-emoji-defuns.c -- the emoji index, from Lisp.

Copyright (C) 2026  Zach Podbielniak

This file is part of cmacs.

cmacs is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published
by the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

cmacs is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
License for more details.

You should have received a copy of the GNU Affero General Public
License along with cmacs.  If not, see <https://www.gnu.org/licenses/>.  */

/*
 * The index is libgowl's (deps/gowl/src/emoji): every Unicode emoji
 * compiled in with CLDR's keywords, the user's own entries from
 * $XDG_CONFIG_HOME/gowl/emoji.yaml, and use counts in
 * $XDG_STATE_HOME/gowl/emoji-stats.tsv -- the SAME file the gowl
 * compositor's menu and emoji module, and the `gowl-emoji' program,
 * read and write.  That shared file is the point of these DEFUNs: an
 * emoji picked in Emacs (`cmacs-emoji-insert') rises in the Super+space
 * menu's recents, and the other way round.
 *
 * Part of the stickers subsystem (--with-cmacs-stickers), not a flag of
 * its own: the same library, the same rules.
 *
 *   - Everything that crosses is a C string, an integer or a boolean;
 *     no Lisp_Object is kept in GLib memory.
 *   - The index has its own lock and touches no compositor state, so
 *     none of these takes the gowl lock: they work with gowl running,
 *     stopped or never started.
 *   - The process has ONE default index; under --gowl the emoji module
 *     uses it too, so a tone set here is the tone the menu shows.
 *
 * An emoji comes back as a plist:
 *   (:text TEXT :base BASE :name NAME :group GROUP :group-slug SLUG
 *    :subgroup SUB :keywords (KW ...) :custom BOOL :favorite BOOL
 *    :uses N :last-used SECONDS)
 */

#include <config.h>

#include <string.h>
#include <glib.h>

#include "lisp.h"
#include "coding.h"

#include "emoji/gowl-emoji.h"
#include "cmacs-stickers.h"

/* ------------------------------------------------------------------ */
/* Conversions                                                        */
/* ------------------------------------------------------------------ */

/* A keyword, interned at use, never DEFSYMed: :name, :text and friends
   are common enough that another file may already DEFSYM them, and a
   second DEFSYM splits the symbol (AGENTS.md). */
static Lisp_Object
kw (const char *name)
{
  return intern_c_string (name);
}

/* A UTF-8 C string as a Lisp string; nil for NULL. */
static Lisp_Object
lstr (const char *s)
{
  if (s == NULL)
    return Qnil;
  return make_string (s, strlen (s));
}

/* A Lisp string as a fresh UTF-8 C string (g_free it). */
static char *
cstr (Lisp_Object s)
{
  CHECK_STRING (s);
  return g_strdup (SSDATA (ENCODE_UTF_8 (s)));
}

/* A tone given as a symbol, a string or nil, as a GowlEmojiTone.
   Signals for a name that is not one. */
static GowlEmojiTone
tone_arg (Lisp_Object tone)
{
  GowlEmojiTone t;
  g_autofree char *name = NULL;

  if (NILP (tone))
    return GOWL_EMOJI_TONE_NONE;
  if (SYMBOLP (tone))
    tone = SYMBOL_NAME (tone);
  name = cstr (tone);
  if (!gowl_emoji_tone_from_string (name, &t))
    xsignal2 (Qerror, build_string ("Not a skin tone (none, light, "
                                    "medium-light, medium, medium-dark, dark)"),
              tone);
  return t;
}

static Lisp_Object
emoji_plist (GowlEmoji *e)
{
  const char * const *kws = gowl_emoji_get_keywords (e);
  Lisp_Object lkw = Qnil;
  Lisp_Object p = Qnil;
  int i;

  for (i = 0; kws != NULL && kws[i] != NULL; i++)
    lkw = Fcons (lstr (kws[i]), lkw);
  lkw = Fnreverse (lkw);

  /* Built back to front, so the plist reads in the documented order. */
  p = Fcons (kw (":last-used"),
             Fcons (make_int (gowl_emoji_get_last_used (e)), p));
  p = Fcons (kw (":uses"), Fcons (make_fixnum (gowl_emoji_get_use_count (e)), p));
  p = Fcons (kw (":favorite"),
             Fcons (gowl_emoji_get_favorite (e) ? Qt : Qnil, p));
  p = Fcons (kw (":custom"), Fcons (gowl_emoji_get_custom (e) ? Qt : Qnil, p));
  p = Fcons (kw (":keywords"), Fcons (lkw, p));
  p = Fcons (kw (":subgroup"), Fcons (lstr (gowl_emoji_get_subgroup (e)), p));
  p = Fcons (kw (":group-slug"), Fcons (lstr (gowl_emoji_get_group_slug (e)), p));
  p = Fcons (kw (":group"), Fcons (lstr (gowl_emoji_get_group (e)), p));
  p = Fcons (kw (":name"), Fcons (lstr (gowl_emoji_get_name (e)), p));
  p = Fcons (kw (":base"), Fcons (lstr (gowl_emoji_get_base_text (e)), p));
  p = Fcons (kw (":text"), Fcons (lstr (gowl_emoji_get_text (e)), p));
  return p;
}

/* A GPtrArray of emoji as a list of plists; unrefs ARR. */
static Lisp_Object
emoji_list (GPtrArray *arr)
{
  Lisp_Object out = Qnil;
  guint i;

  for (i = 0; i < arr->len; i++)
    out = Fcons (emoji_plist (g_ptr_array_index (arr, i)), out);
  g_ptr_array_unref (arr);
  return Fnreverse (out);
}

static GowlEmojiIndex *
index_ (void)
{
  return gowl_emoji_index_get_default ();
}

/* ------------------------------------------------------------------ */
/* Reading                                                            */
/* ------------------------------------------------------------------ */

DEFUN ("cmacs-emoji-unicode-version", Fcmacs_emoji_unicode_version,
       Scmacs_emoji_unicode_version, 0, 0, 0,
       doc: /* Return the Unicode emoji version of the built-in table.  */)
  (void)
{
  return lstr (gowl_emoji_unicode_version ());
}

DEFUN ("cmacs-emoji-search", Fcmacs_emoji_search, Scmacs_emoji_search,
       1, 2, 0,
       doc: /* Return emoji matching QUERY, best first, as plists.
Every word of QUERY must match the emoji's name, a CLDR keyword, or one
of the user's keywords (emoji.yaml); `:thumbs_up:' is read as `thumbs
up'.  Emoji used often, and favourites, rank higher.  An empty QUERY
lists every emoji in Unicode order.  LIMIT, when non-nil, caps the
count.

Each plist has :text (in the current skin tone), :base, :name, :group,
:group-slug, :subgroup, :keywords, :custom, :favorite, :uses and
:last-used.  */)
  (Lisp_Object query, Lisp_Object limit)
{
  g_autofree char *q = cstr (query);
  guint n = 0;

  if (!NILP (limit))
    {
      CHECK_FIXNAT (limit);
      n = (guint) XFIXNAT (limit);
    }
  return emoji_list (gowl_emoji_index_search (index_ (), q, n));
}

DEFUN ("cmacs-emoji-recent", Fcmacs_emoji_recent, Scmacs_emoji_recent,
       0, 1, 0,
       doc: /* Return the emoji used last, as plists, last first.
Uses are counted by every program sharing the stats file: the gowl
menu and emoji module, `gowl-emoji', and this Emacs.  LIMIT caps the
count (default 40).  */)
  (Lisp_Object limit)
{
  guint n = 40;

  if (!NILP (limit))
    {
      CHECK_FIXNAT (limit);
      n = (guint) XFIXNAT (limit);
    }
  return emoji_list (gowl_emoji_index_recent (index_ (), n));
}

DEFUN ("cmacs-emoji-favorites", Fcmacs_emoji_favorites,
       Scmacs_emoji_favorites, 0, 0, 0,
       doc: /* Return the favourite emoji, as plists, most used first.  */)
  (void)
{
  return emoji_list (gowl_emoji_index_favorites (index_ ()));
}

DEFUN ("cmacs-emoji-groups", Fcmacs_emoji_groups, Scmacs_emoji_groups,
       0, 0, 0,
       doc: /* Return the emoji groups as a list of (SLUG . NAME).
Unicode's groups in Unicode's order (("smileys" . "Smileys & Emotion")
...), then the groups of the user's own entries.  */)
  (void)
{
  g_auto (GStrv) groups = gowl_emoji_index_list_groups (index_ ());
  Lisp_Object out = Qnil;
  int i;

  for (i = 0; groups[i] != NULL; i++)
    {
      g_autofree char *slug = gowl_emoji_group_slug (groups[i]);

      out = Fcons (Fcons (lstr (slug), lstr (groups[i])), out);
    }
  return Fnreverse (out);
}

DEFUN ("cmacs-emoji-group", Fcmacs_emoji_group, Scmacs_emoji_group,
       1, 1, 0,
       doc: /* Return the emoji of GROUP, as plists, in Unicode's order.
GROUP is a group's name or slug (`smileys', `Food & Drink', `custom').  */)
  (Lisp_Object group)
{
  g_autofree char *g = cstr (group);

  return emoji_list (gowl_emoji_index_list_group (index_ (), g));
}

DEFUN ("cmacs-emoji-get", Fcmacs_emoji_get, Scmacs_emoji_get, 1, 1, 0,
       doc: /* Return the plist of the emoji TEXT-OR-NAME names, or nil.
TEXT-OR-NAME is the emoji itself (any skin tone), a user entry's text,
or a name: `fire', `thumbs up', `:thumbs_up:'.  */)
  (Lisp_Object text_or_name)
{
  g_autofree char *t = cstr (text_or_name);
  g_autoptr (GowlEmoji) e = gowl_emoji_index_lookup (index_ (), t);

  return e != NULL ? emoji_plist (e) : Qnil;
}

DEFUN ("cmacs-emoji-apply-tone", Fcmacs_emoji_apply_tone,
       Scmacs_emoji_apply_tone, 2, 2, 0,
       doc: /* Return TEXT in skin TONE.
TONE is nil or one of `none', `light', `medium-light', `medium',
`medium-dark', `dark' (a symbol or a string).  An emoji with no such
form, and text that is not an emoji, come back as they are.  */)
  (Lisp_Object text, Lisp_Object tone)
{
  GowlEmojiTone t = tone_arg (tone);
  g_autofree char *s = cstr (text);
  g_autofree char *out = gowl_emoji_index_apply_tone (index_ (), s, t);

  return lstr (out);
}

DEFUN ("cmacs-emoji-problem", Fcmacs_emoji_problem, Scmacs_emoji_problem,
       0, 0, 0,
       doc: /* Return what is wrong with the user's emoji.yaml, or nil.  */)
  (void)
{
  g_autofree char *p = gowl_emoji_index_dup_problem (index_ ());

  return lstr (p);
}

DEFUN ("cmacs-emoji-files", Fcmacs_emoji_files, Scmacs_emoji_files, 0, 0, 0,
       doc: /* Return (CUSTOM-FILE . STATS-FILE) of the emoji index.  */)
  (void)
{
  return Fcons (lstr (gowl_emoji_index_get_custom_file (index_ ())),
                lstr (gowl_emoji_index_get_stats_path (index_ ())));
}

/* ------------------------------------------------------------------ */
/* Changing                                                           */
/* ------------------------------------------------------------------ */

DEFUN ("cmacs-emoji-note-used", Fcmacs_emoji_note_used,
       Scmacs_emoji_note_used, 1, 1, 0,
       doc: /* Count a use of the emoji TEXT, in the shared stats file.
The gowl menu's recents, `gowl-emoji recent' and `cmacs-emoji-recent'
all see it.  */)
  (Lisp_Object text)
{
  g_autofree char *t = cstr (text);

  gowl_emoji_index_note_used (index_ (), t);
  return Qnil;
}

DEFUN ("cmacs-emoji-set-favorite", Fcmacs_emoji_set_favorite,
       Scmacs_emoji_set_favorite, 2, 2, 0,
       doc: /* Mark the emoji TEXT a favourite when FAVORITE is non-nil.
Return non-nil when it could be stored (TEXT is one line).  */)
  (Lisp_Object text, Lisp_Object favorite)
{
  g_autofree char *t = cstr (text);

  return gowl_emoji_index_set_favorite (index_ (), t, !NILP (favorite))
         ? Qt : Qnil;
}

DEFUN ("cmacs-emoji-set-tone", Fcmacs_emoji_set_tone, Scmacs_emoji_set_tone,
       1, 1, 0,
       doc: /* Show and insert toned emoji in skin TONE from now on.
TONE is as for `cmacs-emoji-apply-tone'.  The index is the process's,
so under --gowl this is also the tone the Super+space menu shows.  */)
  (Lisp_Object tone)
{
  gowl_emoji_index_set_tone (index_ (), tone_arg (tone));
  return Qnil;
}

DEFUN ("cmacs-emoji-set-custom-file", Fcmacs_emoji_set_custom_file,
       Scmacs_emoji_set_custom_file, 1, 1, 0,
       doc: /* Read the user's emoji entries from FILE from now on.
Nil goes back to $XDG_CONFIG_HOME/gowl/emoji.yaml.  */)
  (Lisp_Object file)
{
  g_autofree char *f = NILP (file) ? NULL : cstr (Fexpand_file_name (file, Qnil));

  gowl_emoji_index_set_custom_file (index_ (), f);
  return Qnil;
}

DEFUN ("cmacs-emoji-reload", Fcmacs_emoji_reload, Scmacs_emoji_reload,
       0, 0, 0,
       doc: /* Re-read emoji.yaml and the stats file now.
Return nil, or a string saying what is wrong with emoji.yaml.  */)
  (void)
{
  GError *err = NULL;
  Lisp_Object msg = Qnil;

  if (!gowl_emoji_index_reload (index_ (), &err))
    {
      msg = lstr (err != NULL ? err->message : "emoji.yaml did not load");
      g_clear_error (&err);
    }
  return msg;
}

void
syms_of_cmacs_stickers_emoji (void)
{
  defsubr (&Scmacs_emoji_unicode_version);
  defsubr (&Scmacs_emoji_search);
  defsubr (&Scmacs_emoji_recent);
  defsubr (&Scmacs_emoji_favorites);
  defsubr (&Scmacs_emoji_groups);
  defsubr (&Scmacs_emoji_group);
  defsubr (&Scmacs_emoji_get);
  defsubr (&Scmacs_emoji_apply_tone);
  defsubr (&Scmacs_emoji_problem);
  defsubr (&Scmacs_emoji_files);
  defsubr (&Scmacs_emoji_note_used);
  defsubr (&Scmacs_emoji_set_favorite);
  defsubr (&Scmacs_emoji_set_tone);
  defsubr (&Scmacs_emoji_set_custom_file);
  defsubr (&Scmacs_emoji_reload);
}
