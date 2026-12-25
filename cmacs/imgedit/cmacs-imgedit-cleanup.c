/* cmacs-imgedit-cleanup.c --- Generated pictures to usable assets.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * An image generator asked for pixel art returns a large picture that only
 * looks like it: every "pixel" is ten or so real ones, a little blurred, not
 * quite on a grid, in thousands of colours.  This finds that grid and brings
 * the picture back to one pixel per art pixel (libregnum's
 * lrg-pixel-cleanup.h), or keys and trims a sprite or makes a tile repeat
 * (LrgAssetCleanup).  It also checks downloads (lrg-asset-validation.h).
 *
 * Everything here is CPU work on images of its own, so it runs on GTask
 * worker threads: a second on a large picture would stop the editor, and
 * under --gowl the desktop.  Like cmacs-imgedit-doc.c this TU includes
 * <libregnum.h> and never lisp.h. */

#include <config.h>

#ifdef HAVE_CMACS_IMGEDIT

#include "cmacs-imgedit-cleanup.h"
#include <libregnum.h>
#include <string.h>

typedef struct
{
  char *input;
  char *output;                 /* NULL: only check INPUT */
  CmacsImgeditCleanupOptions options;
  CmacsImgeditCleanupResult result;     /* its error is in the GTask */
  CmacsImgeditCleanupDone done;
  gpointer data;
} CleanupJob;

static void
cleanup_job_free (gpointer p)
{
  CleanupJob *job = p;

  g_free (job->input);
  g_free (job->output);
  g_free (job);
}

/* The picture in the file PATH, or NULL with ERROR.  A PNG or JPEG goes
   through libregnum's checks, which refuse a truncated file raylib would
   show half of; other formats are raylib's to read. */
static GrlImage *
cleanup_load (const char *path, GError **error)
{
  g_autoptr (GMappedFile) file = NULL;
  g_autoptr (GBytes) bytes = NULL;
  const char *type;
  GrlImage *image;

  file = g_mapped_file_new (path, FALSE, error);
  if (file == NULL)
    return NULL;
  bytes = g_mapped_file_get_bytes (file);
  type = lrg_asset_sniff_type (bytes);
  if (g_strcmp0 (type, "image/png") == 0 || g_strcmp0 (type, "image/jpeg") == 0)
    return lrg_asset_validate_image (bytes, NULL, error);

  image = grl_image_new_from_file (path);
  if (image == NULL || grl_image_get_width (image) <= 0)
    {
      g_clear_object (&image);
      g_set_error (error, G_IO_ERROR, G_IO_ERROR_NOT_SUPPORTED,
                   "Cannot read %s as a picture", path);
    }
  return image;
}

static LrgPixelCleanupFlags
cleanup_flags (guint steps)
{
  LrgPixelCleanupFlags flags = LRG_PIXEL_CLEANUP_NONE;

  if (steps & CMACS_IMGEDIT_CLEANUP_BACKGROUND)
    flags |= LRG_PIXEL_CLEANUP_BACKGROUND;
  if (steps & CMACS_IMGEDIT_CLEANUP_ALPHA)
    flags |= LRG_PIXEL_CLEANUP_ALPHA;
  if (steps & CMACS_IMGEDIT_CLEANUP_ORPHANS)
    flags |= LRG_PIXEL_CLEANUP_ORPHANS;
  if (steps & CMACS_IMGEDIT_CLEANUP_JAGGIES)
    flags |= LRG_PIXEL_CLEANUP_JAGGIES;
  return flags;
}

typedef struct
{
  guint8 rgb[3];
  guint  count;
} CleanupShade;

static gint
cleanup_shade_compare (gconstpointer a, gconstpointer b)
{
  const CleanupShade *x = a, *y = b;

  return x->count < y->count ? 1 : x->count > y->count ? -1
         : memcmp (x->rgb, y->rgb, sizeof x->rgb);
}

/* Grain gives cells of one colour slightly different shades.  Give every
   opaque colour of SPRITE that is within SHADE_DISTANCE per channel of a
   more common one that colour.  Steps drawn on purpose are further apart. */
#define SHADE_DISTANCE 18

static void
cleanup_fold_shades (GrlImage *sprite)
{
  g_autoptr (GHashTable) seen = g_hash_table_new (NULL, NULL);
  g_autoptr (GArray) shades = g_array_new (FALSE, FALSE,
                                           sizeof (CleanupShade));
  gsize n = 0, i;
  guint8 *px = grl_image_get_pixels (sprite, &n);
  guint k, m, kept = 0;

  if (px == NULL)
    return;
  for (i = 0; i + 3 < n; i += 4)
    if (px[i + 3] != 0)
      {
        guint key = 1u + (px[i] | (guint) px[i + 1] << 8
                          | (guint) px[i + 2] << 16);
        guint at = GPOINTER_TO_UINT (g_hash_table_lookup
                                     (seen, GUINT_TO_POINTER (key)));

        if (at == 0)
          {
            CleanupShade shade = { { px[i], px[i + 1], px[i + 2] }, 0 };

            /* cost grows with the square of this; a palette is small */
            if (shades->len >= 1024)
              return;
            g_array_append_val (shades, shade);
            at = shades->len;
            g_hash_table_insert (seen, GUINT_TO_POINTER (key),
                                 GUINT_TO_POINTER (at));
          }
        g_array_index (shades, CleanupShade, at - 1).count++;
      }
  g_array_sort (shades, cleanup_shade_compare);

  /* the common ones that stay move to the front */
  g_hash_table_remove_all (seen);
  for (k = 0; k < shades->len; k++)
    {
      CleanupShade shade = g_array_index (shades, CleanupShade, k);
      guint key = 1u + (shade.rgb[0] | (guint) shade.rgb[1] << 8
                        | (guint) shade.rgb[2] << 16);

      for (m = 0; m < kept; m++)
        {
          const CleanupShade *s = &g_array_index (shades, CleanupShade, m);

          if (ABS ((int) s->rgb[0] - shade.rgb[0]) <= SHADE_DISTANCE
              && ABS ((int) s->rgb[1] - shade.rgb[1]) <= SHADE_DISTANCE
              && ABS ((int) s->rgb[2] - shade.rgb[2]) <= SHADE_DISTANCE)
            break;
        }
      if (m == kept)
        g_array_index (shades, CleanupShade, kept++) = shade;
      g_hash_table_insert (seen, GUINT_TO_POINTER (key),
                           GUINT_TO_POINTER (m + 1));
    }
  for (i = 0; i + 3 < n; i += 4)
    if (px[i + 3] != 0)
      {
        guint key = 1u + (px[i] | (guint) px[i + 1] << 8
                          | (guint) px[i + 2] << 16);
        guint at = GPOINTER_TO_UINT (g_hash_table_lookup
                                     (seen, GUINT_TO_POINTER (key)));

        memcpy (px + i, g_array_index (shades, CleanupShade, at - 1).rgb, 3);
      }
}

/* Colours, background and stray pixels of SPRITE, which has one pixel per
   art pixel already.  Only lrg_pixel_cleanup() merges shades of the same
   colour, and it looks for a grid first: an exact enlargement is the grid
   it cannot miss.  Should it still see a coarser one (a picture made of
   larger blocks), do the public steps one by one instead.  */
static GrlImage *
cleanup_sprite (GrlImage *sprite, guint colors, guint steps)
{
  int w = grl_image_get_width (sprite), h = grl_image_get_height (sprite);

  if (w <= 2048 && h <= 2048)
    {
      g_autoptr (GrlImage) large = grl_image_copy (sprite);
      GrlImage *out;

      grl_image_resize_nearest (large, w * 4, h * 4);
      out = lrg_pixel_cleanup (large, colors, cleanup_flags (steps));
      if (out != NULL && grl_image_get_width (out) == w
          && grl_image_get_height (out) == h)
        return out;
      g_clear_object (&out);
    }

  if (steps & CMACS_IMGEDIT_CLEANUP_ALPHA)
    lrg_pixel_threshold_alpha (sprite, 128);
  if (steps & CMACS_IMGEDIT_CLEANUP_BACKGROUND)
    lrg_pixel_remove_background (sprite, NULL, 0.08f, TRUE);
  if (colors > 0)
    {
      g_autoptr (LrgPalette) palette =
        lrg_palette_new_from_image (sprite, colors,
                                    LRG_PALETTE_EXTRACTION_KMEANS);

      lrg_palette_remap_image (palette, sprite, LRG_PIXEL_DITHER_NONE, 0.0f);
    }
  if (steps & CMACS_IMGEDIT_CLEANUP_ORPHANS)
    lrg_pixel_remove_orphans (sprite, 1, 0.12f);
  if (steps & CMACS_IMGEDIT_CLEANUP_JAGGIES)
    lrg_pixel_fix_jaggies (sprite, FALSE);
  return g_object_ref (sprite);
}

/* The grid of IMAGE, or NULL.  A picture of a few shapes follows some grid a
   little: 0.27 was the most seen in ones that are no pixel art, 0.44 the
   least in blurred and grainy pixel art. */
#define GRID_CONFIDENCE 0.4

static LrgPixelGrid *
cleanup_find_grid (GrlImage *image, int largest)
{
  g_autoptr (LrgPixelGrid) grid = lrg_pixel_detect_grid (image, largest);

  if (grid != NULL && grid->confidence < GRID_CONFIDENCE)
    return NULL;
  return g_steal_pointer (&grid);
}

/* IMAGE at one pixel per art pixel, or NULL with ERROR.  A picture whose
   grid cannot be found is an error: keying the background of a blurred
   picture and calling that a sprite would look like success. */
static GrlImage *
cleanup_pixel (GrlImage *image, CleanupJob *job, GError **error)
{
  const CmacsImgeditCleanupOptions *o = &job->options;
  g_autoptr (LrgPixelGrid) grid = NULL;
  g_autoptr (GrlImage) sprite = NULL;
  g_autoptr (GrlImage) out = NULL;
  LrgPixelVote vote = LRG_PIXEL_VOTE_MAJORITY;
  int radius;
  /* A few shapes on a plain ground fit some coarse grid.  Pixel art has at
     least eight pixels across; a smaller piece needs its size given. */
  int largest = CLAMP (MIN (grl_image_get_width (image),
                            grl_image_get_height (image)) / 8, 2, 256);

  if (o->grid > 0.0)
    {
      grid = lrg_pixel_grid_new (o->grid, 0.0, 0.0,
                                 grl_image_get_width (image),
                                 grl_image_get_height (image));
      vote = LRG_PIXEL_VOTE_MEDIAN;
    }
  else
    {
      grid = cleanup_find_grid (image, largest);
      /* Grain has edges everywhere, which hide those of the grid.  Look
         for it in smoothed copies; the colours still come from the picture,
         by the median, since no two pixels of a cell are equal. */
      for (radius = 1; radius <= 3 && grid == NULL; radius++)
        {
          g_autoptr (GrlImage) smooth = grl_image_copy (image);

          grl_image_blur_box (smooth, radius);
          grid = cleanup_find_grid (smooth, largest);
          vote = LRG_PIXEL_VOTE_MEDIAN;
        }
      if (grid == NULL)
        {
          g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_NOT_FOUND,
                               "No pixel grid found: this is not enlarged "
                               "pixel art, or it is too blurred or noisy. "
                               "Give the size of an art pixel if you know it");
          return NULL;
        }
    }
  job->result.grid = grid->size;
  job->result.confidence = o->grid > 0.0 ? 1.0 : grid->confidence;

  sprite = lrg_pixel_snap_to_grid (image, grid, vote, TRUE);
  if (sprite == NULL)
    {
      g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_INVALID_DATA,
                           "The picture does not fit that grid");
      return NULL;
    }
  out = cleanup_sprite (sprite, o->colors, o->steps);
  if (out != NULL && o->colors > 0)
    cleanup_fold_shades (out);
  return g_steal_pointer (&out);
}

static guint
cleanup_count_colors (GrlImage *image)
{
  g_autoptr (GHashTable) seen = g_hash_table_new (NULL, NULL);
  gsize n = 0, i;
  const guint8 *px = grl_image_get_pixels (image, &n);

  if (px == NULL || grl_image_get_format (image)
                      != GRL_PIXELFORMAT_UNCOMPRESSED_R8G8B8A8)
    return 0;
  for (i = 0; i + 3 < n; i += 4)
    {
      guint32 color;

      memcpy (&color, px + i, 4);
      if (px[i + 3] != 0)
        g_hash_table_add (seen, GUINT_TO_POINTER (color));
    }
  return g_hash_table_size (seen);
}

static void
cleanup_run (GTask *task, gpointer source, gpointer task_data,
             GCancellable *cancellable)
{
  CleanupJob *job = task_data;
  g_autoptr (GrlImage) image = NULL;
  g_autoptr (GrlImage) out = NULL;
  GError *error = NULL;

  (void) source;
  (void) cancellable;
  image = cleanup_load (job->input, &error);
  if (image == NULL)
    {
      g_task_return_error (task, error);
      return;
    }
  job->result.in_width = grl_image_get_width (image);
  job->result.in_height = grl_image_get_height (image);

  if (job->options.kind == CMACS_IMGEDIT_CLEANUP_PIXEL)
    out = cleanup_pixel (image, job, &error);
  else
    {
      g_autoptr (LrgAssetCleanup) cleanup =
        lrg_asset_cleanup_new_for_kind
          (job->options.kind == CMACS_IMGEDIT_CLEANUP_TILE
           ? LRG_ASSET_KIND_TILE : LRG_ASSET_KIND_SPRITE);

      out = lrg_asset_cleanup_apply (cleanup, image, 0, 0, &error);
    }
  if (out == NULL)
    {
      g_task_return_error (task, error);
      return;
    }
  job->result.width = grl_image_get_width (out);
  job->result.height = grl_image_get_height (out);
  job->result.colors = cleanup_count_colors (out);
  if (job->options.scale > 1)
    grl_image_resize_nearest (out, job->result.width * job->options.scale,
                              job->result.height * job->options.scale);
  if (!grl_image_export (out, job->output))
    {
      g_task_return_new_error (task, G_IO_ERROR, G_IO_ERROR_FAILED,
                               "Cannot write %s", job->output);
      return;
    }
  g_task_return_boolean (task, TRUE);
}

static void
check_run (GTask *task, gpointer source, gpointer task_data,
           GCancellable *cancellable)
{
  CleanupJob *job = task_data;
  g_autoptr (GMappedFile) file = NULL;
  g_autoptr (GBytes) bytes = NULL;
  GError *error = NULL;

  (void) source;
  (void) cancellable;
  file = g_mapped_file_new (job->input, FALSE, &error);
  if (file == NULL)
    {
      g_task_return_error (task, error);
      return;
    }
  bytes = g_mapped_file_get_bytes (file);
  if (g_str_has_suffix (job->input, ".glb"))
    {
      g_autoptr (LrgGltfGeometry) model =
        lrg_asset_validate_model (bytes, NULL, &error);

      if (model == NULL)
        {
          g_task_return_error (task, error);
          return;
        }
    }
  else
    {
      g_autoptr (GrlImage) image =
        lrg_asset_validate_image (bytes, NULL, &error);

      if (image == NULL)
        {
          g_task_return_error (task, error);
          return;
        }
      job->result.in_width = grl_image_get_width (image);
      job->result.in_height = grl_image_get_height (image);
    }
  g_task_return_boolean (task, TRUE);
}

/* On the main thread. */
static void
cleanup_finished (GObject *source, GAsyncResult *result, gpointer data)
{
  CleanupJob *job = g_task_get_task_data (G_TASK (result));
  g_autoptr (GError) error = NULL;

  (void) source;
  (void) data;
  if (!g_task_propagate_boolean (G_TASK (result), &error))
    job->result.error = error != NULL ? error->message : "Unknown error";
  job->done (&job->result, job->data);
}

static void
cleanup_start (CleanupJob *job, GTaskThreadFunc func)
{
  GTask *task = g_task_new (NULL, NULL, cleanup_finished, NULL);

  g_task_set_task_data (task, job, cleanup_job_free);
  g_task_run_in_thread (task, func);
  g_object_unref (task);
}

void
cmacs_imgedit_cleanup_async (const char *input, const char *output,
                             const CmacsImgeditCleanupOptions *options,
                             CmacsImgeditCleanupDone done, gpointer data)
{
  CleanupJob *job = g_new0 (CleanupJob, 1);

  job->input = g_strdup (input);
  job->output = g_strdup (output);
  job->options = *options;
  job->done = done;
  job->data = data;
  cleanup_start (job, cleanup_run);
}

void
cmacs_imgedit_check_asset_async (const char *path,
                                 CmacsImgeditCleanupDone done, gpointer data)
{
  CleanupJob *job = g_new0 (CleanupJob, 1);

  job->input = g_strdup (path);
  job->done = done;
  job->data = data;
  cleanup_start (job, check_run);
}

#endif /* HAVE_CMACS_IMGEDIT */
