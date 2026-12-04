/* cmacs-stickers-defuns.c -- the sticker library, from Lisp.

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
 * The library itself is libgowl's (deps/gowl/src/stickers): a folder of
 * collections, each of packs that are libresticker `pack.json' folders.
 * These DEFUNs are a thin layer over it for the manager buffer
 * (lisp/cmacs/cmacs-stickers.el), the insert command and the brigade
 * tools:
 *
 *   - Everything that crosses is a C string, an integer or a boolean.
 *     No Lisp_Object is ever kept in GLib memory, and the store keeps no
 *     callback into Lisp, so there is nothing for the GC to miss.
 *   - The store has its own lock and touches no compositor state, so
 *     none of these takes the gowl lock: they work the same with gowl
 *     running, stopped, or never started.
 *   - Importing and exporting zips is not here.  That needs libarchive,
 *     which neither libgowl nor Emacs links; cmacs runs the
 *     `gowl-sticker' program for it, asynchronously.
 *   - A GError is turned into a Lisp string and freed BEFORE signalling:
 *     a signal longjmps past every g_autofree in the function.
 *
 * A sticker comes back as a plist:
 *   (:id ID :name NAME :file FILE :path PATH :collection C
 *    :collection-name CN :pack P :pack-name PN :mime M :width W
 *    :height H :bytes B :animated BOOL :favorite BOOL :mood MOOD
 *    :tags (TAG ...) :uses N)
 */

#include <config.h>

#include <string.h>
#include <glib.h>

#include "lisp.h"
#include "coding.h"

#include "stickers/gowl-sticker.h"
#include "stickers/gowl-sticker-store.h"
#include "cmacs-stickers.h"

/* ------------------------------------------------------------------ */
/* Conversions                                                        */
/* ------------------------------------------------------------------ */

/* A keyword, interned at use: these names are common (:id, :name,
   :path) and DEFSYMing one another file already DEFSYMs would split the
   symbol (AGENTS.md, "Never DEFSYM a name another compiled file
   already DEFSYMs"). */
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

/* A Lisp string argument as a fresh UTF-8 C string (g_free it); NULL
   for nil.  Copied, so nothing holds a pointer into Lisp memory. */
static char *
cstr (Lisp_Object s)
{
  if (NILP (s))
    return NULL;
  CHECK_STRING (s);
  return g_strdup (SSDATA (ENCODE_UTF_8 (s)));
}

/* A list of Lisp strings as a NULL-terminated vector (g_strfreev). */
static char **
cstrv (Lisp_Object list)
{
  GPtrArray *out = g_ptr_array_new ();
  Lisp_Object tail;

  for (tail = list; CONSP (tail); tail = XCDR (tail))
    {
      CHECK_STRING (XCAR (tail));
      g_ptr_array_add (out, g_strdup (SSDATA (ENCODE_UTF_8 (XCAR (tail)))));
    }
  g_ptr_array_add (out, NULL);
  return (char **) g_ptr_array_free (out, FALSE);
}

/* Signal `error' with ERR's message, after freeing ERR.  Never
   returns. */
static AVOID
signal_gerror (GError *err, const char *what)
{
  Lisp_Object msg = lstr (err != NULL ? err->message : "failed");

  if (err != NULL)
    g_error_free (err);
  xsignal2 (Qerror, build_string (what), msg);
}

static Lisp_Object
sticker_plist (GowlStickerStore *store, GowlSticker *s)
{
  const char * const *tags = gowl_sticker_get_tags (s);
  Lisp_Object ltags = Qnil;
  Lisp_Object p = Qnil;
  int i;

  for (i = 0; tags != NULL && tags[i] != NULL; i++)
    ltags = Fcons (lstr (tags[i]), ltags);
  ltags = Fnreverse (ltags);

  /* Built back to front, so the plist reads in the documented order. */
  p = Fcons (kw (":uses"),
             Fcons (make_fixnum (gowl_sticker_store_get_use_count
                                   (store, gowl_sticker_get_id (s))), p));
  p = Fcons (kw (":tags"), Fcons (ltags, p));
  p = Fcons (kw (":mood"), Fcons (lstr (gowl_sticker_get_mood (s)), p));
  p = Fcons (kw (":favorite"),
             Fcons (gowl_sticker_get_favorite (s) ? Qt : Qnil, p));
  p = Fcons (kw (":animated"),
             Fcons (gowl_sticker_get_animated (s) ? Qt : Qnil, p));
  p = Fcons (kw (":bytes"),
             Fcons (make_int ((EMACS_INT) gowl_sticker_get_size (s)), p));
  p = Fcons (kw (":height"), Fcons (make_fixnum (gowl_sticker_get_height (s)), p));
  p = Fcons (kw (":width"), Fcons (make_fixnum (gowl_sticker_get_width (s)), p));
  p = Fcons (kw (":mime"), Fcons (lstr (gowl_sticker_get_mime (s)), p));
  p = Fcons (kw (":pack-name"), Fcons (lstr (gowl_sticker_get_pack_name (s)), p));
  p = Fcons (kw (":pack"), Fcons (lstr (gowl_sticker_get_pack_id (s)), p));
  p = Fcons (kw (":collection-name"),
             Fcons (lstr (gowl_sticker_get_collection_name (s)), p));
  p = Fcons (kw (":collection"),
             Fcons (lstr (gowl_sticker_get_collection_id (s)), p));
  p = Fcons (kw (":path"), Fcons (lstr (gowl_sticker_get_path (s)), p));
  p = Fcons (kw (":file"), Fcons (lstr (gowl_sticker_get_file (s)), p));
  p = Fcons (kw (":name"), Fcons (lstr (gowl_sticker_get_name (s)), p));
  p = Fcons (kw (":id"), Fcons (lstr (gowl_sticker_get_id (s)), p));
  return p;
}

/* A GPtrArray of stickers as a list of plists; unrefs ARR. */
static Lisp_Object
sticker_list (GowlStickerStore *store, GPtrArray *arr)
{
  Lisp_Object out = Qnil;
  guint i;

  for (i = 0; i < arr->len; i++)
    out = Fcons (sticker_plist (store, g_ptr_array_index (arr, i)), out);
  g_ptr_array_unref (arr);
  return Fnreverse (out);
}

static GowlStickerStore *
store (void)
{
  return gowl_sticker_store_get_default ();
}

/* ------------------------------------------------------------------ */
/* Reading                                                            */
/* ------------------------------------------------------------------ */

DEFUN ("cmacs-stickers-directory", Fcmacs_stickers_directory,
       Scmacs_stickers_directory, 0, 0, 0,
       doc: /* Return the sticker library folder.
It is $GOWL_STICKER_DIR, else $XDG_DATA_HOME/gowl/stickers -- the same
folder the gowl compositor, its menu and `gowl-sticker' use.  */)
  (void)
{
  return lstr (gowl_sticker_store_get_root (store ()));
}

DEFUN ("cmacs-stickers-refresh", Fcmacs_stickers_refresh,
       Scmacs_stickers_refresh, 0, 1, 0,
       doc: /* Re-read the sticker library if it changed on disk.
With FORCE non-nil, re-read it whether or not it changed.  Return
non-nil when it was re-read.  */)
  (Lisp_Object force)
{
  if (!NILP (force))
    {
      gowl_sticker_store_reload (store (), NULL);
      return Qt;
    }
  return gowl_sticker_store_refresh (store ()) ? Qt : Qnil;
}

DEFUN ("cmacs-stickers-generation", Fcmacs_stickers_generation,
       Scmacs_stickers_generation, 0, 0, 0,
       doc: /* Return a number that changes whenever the library is re-read.
A view that keys on it knows when it is stale.  */)
  (void)
{
  return make_int ((EMACS_INT) gowl_sticker_store_get_generation (store ()));
}

DEFUN ("cmacs-stickers-collections", Fcmacs_stickers_collections,
       Scmacs_stickers_collections, 0, 0, 0,
       doc: /* Return the sticker library as a list of collection plists.
Each is (:id ID :name NAME :description TEXT :source KIND :source-file
FILE :imported TIME :packs PACKS), KIND being "local" or the shape of
zip it was imported from ("pack", "export", "matrix", "packs",
"takeout").  PACKS is a list of (:id ID :name NAME :author AUTHOR
:count N :cover PATH), COVER being the first sticker's image.  */)
  (void)
{
  GPtrArray *cols = gowl_sticker_store_list_collections (store ());
  Lisp_Object out = Qnil;
  guint i, j;

  for (i = 0; i < cols->len; i++)
    {
      GowlStickerCollection *c = g_ptr_array_index (cols, i);
      GPtrArray *packs = gowl_sticker_collection_get_packs (c);
      Lisp_Object lpacks = Qnil;

      for (j = 0; j < packs->len; j++)
        {
          GowlStickerPack *pk = g_ptr_array_index (packs, j);
          GowlSticker *cover = gowl_sticker_pack_get_cover (pk);

          lpacks = Fcons (list (kw (":id"), lstr (gowl_sticker_pack_get_id (pk)),
                                kw (":name"), lstr (gowl_sticker_pack_get_name (pk)),
                                kw (":author"),
                                lstr (gowl_sticker_pack_get_author (pk)),
                                kw (":count"),
                                make_fixnum (gowl_sticker_pack_get_stickers (pk)->len),
                                kw (":cover"),
                                cover ? lstr (gowl_sticker_get_path (cover)) : Qnil),
                          lpacks);
        }
      out = Fcons (list (kw (":id"), lstr (gowl_sticker_collection_get_id (c)),
                         kw (":name"), lstr (gowl_sticker_collection_get_name (c)),
                         kw (":description"),
                         lstr (gowl_sticker_collection_get_description (c)),
                         kw (":source"),
                         lstr (gowl_sticker_collection_get_source_kind (c)),
                         kw (":source-file"),
                         lstr (gowl_sticker_collection_get_source_file (c)),
                         kw (":imported"),
                         lstr (gowl_sticker_collection_get_imported (c)),
                         kw (":packs"), Fnreverse (lpacks)),
                   out);
    }
  g_ptr_array_unref (cols);
  return Fnreverse (out);
}

DEFUN ("cmacs-stickers-pack-stickers", Fcmacs_stickers_pack_stickers,
       Scmacs_stickers_pack_stickers, 2, 2, 0,
       doc: /* Return the stickers of pack PACK in collection COLLECTION.
A list of sticker plists (see `cmacs-stickers-get'), in pack order.  */)
  (Lisp_Object collection, Lisp_Object pack)
{
  GowlStickerPack *pk;
  GPtrArray *arr;
  char *c, *p;
  guint i;

  c = cstr (collection);
  p = cstr (pack);
  pk = gowl_sticker_store_lookup_pack (store (), c, p);
  g_free (c);
  g_free (p);
  if (pk == NULL)
    return Qnil;
  arr = g_ptr_array_new_with_free_func (g_object_unref);
  for (i = 0; i < gowl_sticker_pack_get_stickers (pk)->len; i++)
    g_ptr_array_add (arr, g_object_ref (g_ptr_array_index
                                        (gowl_sticker_pack_get_stickers (pk), i)));
  g_object_unref (pk);
  return sticker_list (store (), arr);
}

DEFUN ("cmacs-stickers-search", Fcmacs_stickers_search,
       Scmacs_stickers_search, 1, 2, 0,
       doc: /* Search the sticker library for QUERY.
Every word of QUERY must match a sticker's name, tags, mood, pack or
collection, case-insensitively; names count most.  Stickers used often
and favourites rank higher.  An empty QUERY lists favourites and recent
stickers first, then everything.  LIMIT caps the result (default 200).
Return a list of sticker plists.  */)
  (Lisp_Object query, Lisp_Object limit)
{
  char *q = cstr (query);
  GPtrArray *arr;

  gowl_sticker_store_refresh (store ());
  arr = gowl_sticker_store_search (store (), q,
                                   FIXNATP (limit) ? XFIXNAT (limit) : 200);
  g_free (q);
  return sticker_list (store (), arr);
}

DEFUN ("cmacs-stickers-recent", Fcmacs_stickers_recent,
       Scmacs_stickers_recent, 0, 1, 0,
       doc: /* Return the stickers used last, newest first, at most LIMIT.  */)
  (Lisp_Object limit)
{
  return sticker_list (store (), gowl_sticker_store_recent
                                   (store (), FIXNATP (limit) ? XFIXNAT (limit) : 40));
}

DEFUN ("cmacs-stickers-favorites", Fcmacs_stickers_favorites,
       Scmacs_stickers_favorites, 0, 1, 0,
       doc: /* Return the favourite stickers, at most LIMIT (nil for all).  */)
  (Lisp_Object limit)
{
  return sticker_list (store (), gowl_sticker_store_favorites
                                   (store (), FIXNATP (limit) ? XFIXNAT (limit) : 0));
}

DEFUN ("cmacs-stickers-get", Fcmacs_stickers_get, Scmacs_stickers_get, 1, 1, 0,
       doc: /* Return the sticker ID as a plist, or nil when there is none.
ID is COLLECTION/PACK/FILE.  The plist holds :id :name :file :path
:collection :collection-name :pack :pack-name :mime :width :height
:bytes :animated :favorite :mood :tags and :uses.  */)
  (Lisp_Object id)
{
  char *i = cstr (id);
  GowlSticker *s = gowl_sticker_store_lookup (store (), i);
  Lisp_Object out;

  g_free (i);
  if (s == NULL)
    return Qnil;
  out = sticker_plist (store (), s);
  g_object_unref (s);
  return out;
}

DEFUN ("cmacs-stickers-thumbnail", Fcmacs_stickers_thumbnail,
       Scmacs_stickers_thumbnail, 1, 2, 0,
       doc: /* Return the path of a thumbnail of sticker ID, SIZE pixels at most.
SIZE defaults to 128.  The first frame of an animation; cached by the
image's hash, so a second call is a file test.  Decoding a large
image the first time may take a moment.  */)
  (Lisp_Object id, Lisp_Object size)
{
  char *i = cstr (id);
  GowlSticker *s = gowl_sticker_store_lookup (store (), i);
  GError *err = NULL;
  char *path;
  Lisp_Object out;

  g_free (i);
  if (s == NULL)
    xsignal2 (Qerror, build_string ("No such sticker"), id);
  path = gowl_sticker_store_thumbnail (store (), s,
                                       FIXNATP (size)
                                       ? (guint) clip_to_bounds (8, XFIXNAT (size), 2048)
                                       : 128, &err);
  g_object_unref (s);
  if (path == NULL)
    signal_gerror (err, "Cannot make a thumbnail");
  out = lstr (path);
  g_free (path);
  return out;
}

DEFUN ("cmacs-stickers-note-used", Fcmacs_stickers_note_used,
       Scmacs_stickers_note_used, 1, 1, 0,
       doc: /* Count one use of sticker ID, for ranking and the recent list.  */)
  (Lisp_Object id)
{
  char *i = cstr (id);

  gowl_sticker_store_note_used (store (), i);
  g_free (i);
  return Qnil;
}

DEFUN ("cmacs-stickers-problems", Fcmacs_stickers_problems,
       Scmacs_stickers_problems, 0, 0, 0,
       doc: /* Return what the last load of the library could not use.
A list of messages: packs whose pack.json is broken, listed files that
are missing or are not images.  */)
  (void)
{
  GPtrArray *p = gowl_sticker_store_get_problems (store ());
  Lisp_Object out = Qnil;
  guint i;

  for (i = 0; i < p->len; i++)
    out = Fcons (lstr (g_ptr_array_index (p, i)), out);
  g_ptr_array_unref (p);
  return Fnreverse (out);
}

/* ------------------------------------------------------------------ */
/* Authoring                                                          */
/* ------------------------------------------------------------------ */

DEFUN ("cmacs-stickers-create-collection", Fcmacs_stickers_create_collection,
       Scmacs_stickers_create_collection, 1, 2, 0,
       doc: /* Create a new, empty sticker collection called NAME.
DESCRIPTION is optional.  Return its id, NAME folded to a-z, 0-9 and
dashes and made unique.  */)
  (Lisp_Object name, Lisp_Object description)
{
  char *n, *d, *id;
  GError *err = NULL;
  Lisp_Object out;

  CHECK_STRING (name);
  n = cstr (name);
  d = cstr (description);
  id = gowl_sticker_store_create_collection (store (), n, d, "local", NULL, &err);
  g_free (n);
  g_free (d);
  if (id == NULL)
    signal_gerror (err, "Cannot create the collection");
  out = lstr (id);
  g_free (id);
  return out;
}

DEFUN ("cmacs-stickers-create-pack", Fcmacs_stickers_create_pack,
       Scmacs_stickers_create_pack, 2, 3, 0,
       doc: /* Create a new, empty pack NAME in COLLECTION.
COLLECTION nil means "mine", made on first use.  AUTHOR is optional.
Return the pack's id.  */)
  (Lisp_Object collection, Lisp_Object name, Lisp_Object author)
{
  char *c, *n, *a, *id;
  GError *err = NULL;
  Lisp_Object out;

  CHECK_STRING (name);
  c = cstr (collection);
  n = cstr (name);
  a = cstr (author);
  id = gowl_sticker_store_create_pack (store (), c, n, a, &err);
  g_free (c);
  g_free (n);
  g_free (a);
  if (id == NULL)
    signal_gerror (err, "Cannot create the pack");
  out = lstr (id);
  g_free (id);
  return out;
}

DEFUN ("cmacs-stickers-add-file", Fcmacs_stickers_add_file,
       Scmacs_stickers_add_file, 3, 6, 0,
       doc: /* Add the image FILE to pack PACK of COLLECTION as a new sticker.
COLLECTION nil means "mine".  NAME defaults to FILE's own name; TAGS is
a list of strings.  A still image larger than 512 pixels on its long
side is scaled down to it, as libresticker's packs are, unless NO-SCALE
is non-nil; an animation is kept as it is.  The file is copied.  Return
the new sticker's id.  An image already in the pack is an error.  */)
  (Lisp_Object collection, Lisp_Object pack, Lisp_Object file,
   Lisp_Object name, Lisp_Object tags, Lisp_Object no_scale)
{
  char *c, *p, *f, *n, **t, *id;
  GError *err = NULL;
  Lisp_Object out;

  CHECK_STRING (pack);
  CHECK_STRING (file);
  c = cstr (collection);
  p = cstr (pack);
  f = cstr (Fexpand_file_name (file, Qnil));
  n = cstr (name);
  t = cstrv (tags);
  id = gowl_sticker_store_add_file (store (), c, p, f, n,
                                    (const char * const *) t,
                                    NILP (no_scale), &err);
  g_free (c);
  g_free (p);
  g_free (f);
  g_free (n);
  g_strfreev (t);
  if (id == NULL)
    signal_gerror (err, "Cannot add the sticker");
  out = lstr (id);
  g_free (id);
  return out;
}

DEFUN ("cmacs-stickers-update", Fcmacs_stickers_update,
       Scmacs_stickers_update, 1, MANY, 0,
       doc: /* Change sticker ID: (cmacs-stickers-update ID &rest PROPS).
PROPS is a plist of :name STRING, :tags LIST and :mood STRING; a
property left out is kept.  :name "" goes back to the file's name,
:tags nil clears the tags, :mood "" clears the mood.  The sticker keeps
its id (its file is not renamed).
usage: (cmacs-stickers-update ID &rest PROPS)  */)
  (ptrdiff_t nargs, Lisp_Object *args)
{
  Lisp_Object id = args[0];
  Lisp_Object props = Flist (nargs - 1, args + 1);
  Lisp_Object pname = Fplist_member (props, kw (":name"), Qnil);
  Lisp_Object ptags = Fplist_member (props, kw (":tags"), Qnil);
  Lisp_Object pmood = Fplist_member (props, kw (":mood"), Qnil);
  char *i, *n = NULL, *m = NULL, **t = NULL;
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (id);
  if (!NILP (pname))
    n = NILP (Fcar (Fcdr (pname))) ? g_strdup ("") : cstr (Fcar (Fcdr (pname)));
  if (!NILP (pmood))
    m = NILP (Fcar (Fcdr (pmood))) ? g_strdup ("") : cstr (Fcar (Fcdr (pmood)));
  if (!NILP (ptags))
    t = cstrv (Fcar (Fcdr (ptags)));
  i = cstr (id);
  ok = gowl_sticker_store_update_sticker (store (), i, n,
                                          (const char * const *) t, m, &err);
  g_free (i);
  g_free (n);
  g_free (m);
  g_strfreev (t);
  if (!ok)
    signal_gerror (err, "Cannot change the sticker");
  return Qt;
}

DEFUN ("cmacs-stickers-set-favorite", Fcmacs_stickers_set_favorite,
       Scmacs_stickers_set_favorite, 2, 2, 0,
       doc: /* Make sticker ID a favourite when FLAG is non-nil, else not.  */)
  (Lisp_Object id, Lisp_Object flag)
{
  char *i = cstr (id);
  GError *err = NULL;
  gboolean ok = gowl_sticker_store_set_favorite (store (), i, !NILP (flag), &err);

  g_free (i);
  if (!ok)
    signal_gerror (err, "Cannot change the favourite");
  return flag;
}

DEFUN ("cmacs-stickers-move", Fcmacs_stickers_move,
       Scmacs_stickers_move, 1, 4, 0,
       doc: /* Move sticker ID to PACK of COLLECTION, at POSITION.
COLLECTION or PACK nil keeps the sticker's own; POSITION nil puts it
last, 0 first (the first sticker is a pack's cover).  Moving within its
own pack reorders.  Return non-nil.  */)
  (Lisp_Object id, Lisp_Object collection, Lisp_Object pack,
   Lisp_Object position)
{
  char *i, *c, *p;
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (id);
  i = cstr (id);
  c = cstr (collection);
  p = cstr (pack);
  ok = gowl_sticker_store_move_sticker (store (), i, c, p,
                                        FIXNUMP (position)
                                        ? (gint) XFIXNUM (position) : -1,
                                        &err);
  g_free (i);
  g_free (c);
  g_free (p);
  if (!ok)
    signal_gerror (err, "Cannot move the sticker");
  return Qt;
}

DEFUN ("cmacs-stickers-move-pack", Fcmacs_stickers_move_pack,
       Scmacs_stickers_move_pack, 3, 3, 0,
       doc: /* Move pack PACK of COLLECTION into collection DEST.  */)
  (Lisp_Object collection, Lisp_Object pack, Lisp_Object dest)
{
  char *c, *p, *d;
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (collection);
  CHECK_STRING (pack);
  CHECK_STRING (dest);
  c = cstr (collection);
  p = cstr (pack);
  d = cstr (dest);
  ok = gowl_sticker_store_move_pack (store (), c, p, d, &err);
  g_free (c);
  g_free (p);
  g_free (d);
  if (!ok)
    signal_gerror (err, "Cannot move the pack");
  return Qt;
}

DEFUN ("cmacs-stickers-rename", Fcmacs_stickers_rename,
       Scmacs_stickers_rename, 2, 3, 0,
       doc: /* Rename TARGET to NAME: a collection id, or COLLECTION/PACK.
EXTRA is a collection's description or a pack's author ("" clears it,
nil keeps it).  The folder, and so the id, does not change.  */)
  (Lisp_Object target, Lisp_Object name, Lisp_Object extra)
{
  char *t, *n, *e, *slash;
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (target);
  t = cstr (target);
  n = cstr (name);
  e = cstr (extra);
  slash = strchr (t, '/');
  if (slash == NULL)
    ok = gowl_sticker_store_rename_collection (store (), t, n, e, &err);
  else
    {
      *slash = '\0';
      ok = gowl_sticker_store_rename_pack (store (), t, slash + 1, n, e, &err);
    }
  g_free (t);
  g_free (n);
  g_free (e);
  if (!ok)
    signal_gerror (err, "Cannot rename");
  return Qt;
}

DEFUN ("cmacs-stickers-remove", Fcmacs_stickers_remove,
       Scmacs_stickers_remove, 1, 1, 0,
       doc: /* Move TARGET to the trash: a sticker, a pack or a collection.
TARGET's slashes say which: COLLECTION, COLLECTION/PACK, or a sticker's
COLLECTION/PACK/FILE id.  Nothing is deleted outright; restore it from
the trash (`gio trash --restore', or any file manager).  */)
  (Lisp_Object target)
{
  char *t;
  char **parts;
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (target);
  t = cstr (target);
  parts = g_strsplit (t, "/", 3);
  switch (g_strv_length (parts))
    {
    case 1:
      ok = gowl_sticker_store_remove_collection (store (), parts[0], &err);
      break;
    case 2:
      ok = gowl_sticker_store_remove_pack (store (), parts[0], parts[1], &err);
      break;
    default:
      ok = gowl_sticker_store_remove_sticker (store (), t, &err);
      break;
    }
  g_strfreev (parts);
  g_free (t);
  if (!ok)
    signal_gerror (err, "Cannot remove");
  return Qt;
}

void
syms_of_cmacs_stickers (void)
{
  defsubr (&Scmacs_stickers_directory);
  defsubr (&Scmacs_stickers_refresh);
  defsubr (&Scmacs_stickers_generation);
  defsubr (&Scmacs_stickers_collections);
  defsubr (&Scmacs_stickers_pack_stickers);
  defsubr (&Scmacs_stickers_search);
  defsubr (&Scmacs_stickers_recent);
  defsubr (&Scmacs_stickers_favorites);
  defsubr (&Scmacs_stickers_get);
  defsubr (&Scmacs_stickers_thumbnail);
  defsubr (&Scmacs_stickers_note_used);
  defsubr (&Scmacs_stickers_problems);
  defsubr (&Scmacs_stickers_create_collection);
  defsubr (&Scmacs_stickers_create_pack);
  defsubr (&Scmacs_stickers_add_file);
  defsubr (&Scmacs_stickers_update);
  defsubr (&Scmacs_stickers_set_favorite);
  defsubr (&Scmacs_stickers_move);
  defsubr (&Scmacs_stickers_move_pack);
  defsubr (&Scmacs_stickers_rename);
  defsubr (&Scmacs_stickers_remove);
  /* The emoji index rides with the stickers: same library, same rules. */
  syms_of_cmacs_stickers_emoji ();
}
