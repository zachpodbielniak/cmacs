/* cmacs-media-save.h --- replace a picture or video only when it is written.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The writers of raylib, libregnum and ffmpeg open their destination and
 * write into it, so one that fails half way has already destroyed what
 * was there.  Shared by the imgedit and vidstudio bridges: write to the
 * name `cmacs_media_save_begin' returns, then call `cmacs_media_save_end',
 * which moves the result into place or throws it away. */

#ifndef CMACS_MEDIA_SAVE_H
#define CMACS_MEDIA_SAVE_H

#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <glib.h>
#include <glib/gstdio.h>

/* The file PATH names: a link is written through, not replaced. */
static inline char *
cmacs_media_save_target (const char *path)
{
  char *real = realpath (path, NULL);
  char *target = g_strdup (real != NULL ? real : path);

  free (real);
  return target;
}

/* The name to write PATH's new contents to; free it with
   cmacs_media_save_end.  It keeps the extension, which picks the format,
   and holds the process id, so whoever kills an exporting child can take
   its leavings away.  PATH itself where nothing can be moved into place:
   a device, or a directory that takes no new files. */
static inline char *
cmacs_media_save_begin (const char *path)
{
  static gint counter;
  char *target = cmacs_media_save_target (path);
  char *dir = g_path_get_dirname (target);
  const char *slash = strrchr (target, '/');
  const char *dot = strrchr (slash != NULL ? slash : target, '.');
  char *tmp;

  if ((g_file_test (target, G_FILE_TEST_EXISTS)
       && !g_file_test (target, G_FILE_TEST_IS_REGULAR))
      || g_access (dir, W_OK) != 0)
    tmp = g_strdup (path);
  else
    tmp = g_strdup_printf ("%s/.cmacs-save-%ld-%d%s", dir, (long) getpid (),
                           g_atomic_int_add (&counter, 1),
                           dot != NULL ? dot : "");
  g_free (dir);
  g_free (target);
  return tmp;
}

/* Finish the save of PATH written to TMP (freed here).  OK says whether
   the writer succeeded.  TRUE when PATH now holds the new contents; when
   not, PATH is as it was and *ERROR_MSG is set unless it already is. */
static inline gboolean
cmacs_media_save_end (char *tmp, const char *path, gboolean ok,
                      char **error_msg)
{
  if (strcmp (tmp, path) != 0)
    {
      char *target = cmacs_media_save_target (path);
      GStatBuf st;

      if (ok && g_stat (target, &st) == 0)
        (void) g_chmod (tmp, st.st_mode & 07777);
      if (ok && g_rename (tmp, target) != 0)
        {
          if (error_msg != NULL && *error_msg == NULL)
            *error_msg = g_strdup_printf ("could not write '%s': %s", path,
                                          g_strerror (errno));
          ok = FALSE;
        }
      if (!ok)
        (void) g_unlink (tmp);
      g_free (target);
    }
  g_free (tmp);
  return ok;
}

#endif /* CMACS_MEDIA_SAVE_H */
