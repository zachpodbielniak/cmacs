/* cmacs-imgedit-cleanup.h --- Cleaning up generated pictures, plain C.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * No libregnum types here, as in cmacs-imgedit-doc.h. */

#ifndef CMACS_IMGEDIT_CLEANUP_H
#define CMACS_IMGEDIT_CLEANUP_H

#include <config.h>

#ifdef HAVE_CMACS_IMGEDIT

#include <glib.h>

typedef enum
{
  CMACS_IMGEDIT_CLEANUP_PIXEL,  /* enlarged, blurred pixel art to its size */
  CMACS_IMGEDIT_CLEANUP_SPRITE, /* background off, specks off, trimmed */
  CMACS_IMGEDIT_CLEANUP_TILE    /* made to repeat */
} CmacsImgeditCleanupKind;

/* Steps after the grid, for CMACS_IMGEDIT_CLEANUP_PIXEL. */
enum
{
  CMACS_IMGEDIT_CLEANUP_BACKGROUND = 1 << 0,
  CMACS_IMGEDIT_CLEANUP_ALPHA      = 1 << 1,
  CMACS_IMGEDIT_CLEANUP_ORPHANS    = 1 << 2,
  CMACS_IMGEDIT_CLEANUP_JAGGIES    = 1 << 3
};

typedef struct
{
  CmacsImgeditCleanupKind kind;
  guint  colors;                /* most colours to keep, 0 = all */
  guint  steps;                 /* CMACS_IMGEDIT_CLEANUP_* */
  double grid;                  /* edge of an art pixel; 0 = find it */
  int    scale;                 /* enlarge the result by this, 1 = not */
} CmacsImgeditCleanupOptions;

typedef struct
{
  const char *error;            /* NULL when it worked */
  int    in_width, in_height;
  int    width, height;
  double grid;                  /* the art pixel found or given */
  double confidence;            /* 0 .. 1 */
  guint  colors;                /* different colours in the result */
} CmacsImgeditCleanupResult;

/* Called on the main thread. */
typedef void (*CmacsImgeditCleanupDone) (const CmacsImgeditCleanupResult *r,
                                         gpointer data);

/* Clean up the picture INPUT into the new PNG file OUTPUT on a worker
   thread, then call DONE.  INPUT is only read. */
extern void
cmacs_imgedit_cleanup_async (const char *input, const char *output,
                             const CmacsImgeditCleanupOptions *options,
                             CmacsImgeditCleanupDone done, gpointer data);

/* Check a PNG, JPEG or GLB file on a worker thread, then call DONE; only
   the error (and the size of a picture) is filled in. */
extern void
cmacs_imgedit_check_asset_async (const char *path,
                                 CmacsImgeditCleanupDone done, gpointer data);

#endif /* HAVE_CMACS_IMGEDIT */
#endif /* CMACS_IMGEDIT_CLEANUP_H */
