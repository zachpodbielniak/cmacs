/* cmacs-whisper-context.c --- whisper_context cache.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Holds a global hash mapping `model_path -> struct whisper_context*'.
 * First lookup loads + caches; subsequent lookups are O(1).  Thread-
 * safe via a single GMutex (only the loader path is contended).
 *
 * No automatic eviction at this stage: whisper models are large
 * (74 MB - 2.9 GB) but few in practice (usually one).  Future work:
 * idle-timer eviction after N seconds of disuse.
 *
 * A context's *default state* (the one `whisper_full' uses) is not
 * safe to share between threads, and the voice loop runs partial,
 * wake-word and final transcriptions that can overlap -- as can
 * cmacs-transcribe's parallel pool.  `cmacs_whisper_context_claim_default'
 * hands the default state to exactly one job at a time; a job that
 * loses the race allocates a private `whisper_state' instead (see
 * cmacs-whisper-job.c), so weights stay shared and inference stays
 * parallel without two threads ever writing one state.
 *
 * This file also installs the whisper/ggml log filter: whisper.cpp
 * logs several INFO lines per call, and the streaming VAD is called
 * ten times a second, which would fill the journal of a `--gowl'
 * session.  Only WARN and ERROR reach stderr unless the environment
 * variable CMACS_WHISPER_DEBUG is set.
 *
 * And it loads ggml's CPU backend.  The bundled ggml is built with
 * GGML_BACKEND_DL + GGML_CPU_ALL_VARIANTS: the CPU code is not linked
 * into Emacs but shipped as one libggml-cpu-<level>.so per instruction
 * level (sse42 ... haswell ... zen4), and the best one this CPU can run
 * is chosen by cpuid at load time.  That is what keeps one container
 * image runnable on every x86_64 (and aarch64) machine; a build that
 * compiled ggml for the builder's CPU SIGILLed on any machine without
 * that CPU's extensions (venture #274).  whisper.cpp never loads
 * backends itself, so nothing works until
 * cmacs_whisper_backends_ensure() has run -- every model load goes
 * through it.
 */

#include <config.h>

#ifdef HAVE_CMACS_WHISPER

#include <glib.h>
#include <whisper.h>
#include <ggml-backend.h>

#include <link.h>
#include <stdio.h>
#include <string.h>
#include "cmacs-whisper.h"

static GHashTable *contexts = NULL;
static GHashTable *default_busy = NULL; /* set of ctx whose default state
                                            is claimed; guarded by ctx_mtx */
static GMutex      ctx_mtx;
static gboolean    inited = FALSE;

/* Level of the last record printed, so GGML_LOG_LEVEL_CONT lines
   (continuations) follow the decision made for their first line.  */
static enum ggml_log_level log_last_level = GGML_LOG_LEVEL_NONE;
static gboolean            log_verbose = FALSE;

/* cmacs_whisper__log:
 * @level: the ggml log level of @text.
 * @text: one log record (usually newline-terminated).
 * @user: unused.
 *
 * whisper/ggml log callback that drops DEBUG and INFO records (unless
 * CMACS_WHISPER_DEBUG was set at init) and writes the rest to stderr.
 * Runs on whatever thread logged; touches only stdio and two statics
 * whose races are benign (a continuation line printed or not).  */
static void
cmacs_whisper__log (enum ggml_log_level level, const char *text, void *user)
{
  (void) user;
  if (level != GGML_LOG_LEVEL_CONT)
    log_last_level = level;
  if (!log_verbose && log_last_level < GGML_LOG_LEVEL_WARN)
    return;
  if (text)
    fputs (text, stderr);
}

/* The answer of the one backend load: NULL when a CPU backend is
   registered, else why not.  Written once inside the GOnce.  */
static gchar *backends_error = NULL;

/* cmacs_whisper__find_ggml:
 * @info: one loaded object.
 * @size: sizeof *@info.
 * @data: (out): a gchar ** receiving the directory of libggml.
 *
 * dl_iterate_phdr() callback: stop at the object whose file name is
 * libggml.so[.N...] and record its directory.
 *
 * Returns: non-zero (stop) once found.  */
static int
cmacs_whisper__find_ggml (struct dl_phdr_info *info, size_t size, void *data)
{
  gchar **dir = data;
  const char *base;

  (void) size;
  if (info->dlpi_name == NULL || info->dlpi_name[0] == '\0')
    return 0;
  base = strrchr (info->dlpi_name, '/');
  base = base != NULL ? base + 1 : info->dlpi_name;
  if (strcmp (base, "libggml.so") != 0
      && strncmp (base, "libggml.so.", strlen ("libggml.so.")) != 0)
    return 0;
  *dir = g_path_get_dirname (info->dlpi_name);
  return 1;
}

/* cmacs_whisper__backend_dir:
 *
 * Where to look for ggml's dynamic backends.  CMACS_GGML_BACKEND_DIR
 * when set (a dev override, like CMACS_MODULE_DIR); otherwise the
 * directory the running libggml was loaded from, as the dynamic linker
 * resolved it.  The variants are built and installed beside libggml --
 * deps/whisper.cpp/build/bin in a tree, $(libdir)/cmacs when installed
 * -- so this needs no compile-time path and is right for both.
 *
 * The loaded-object list, not dladdr() on a ggml function: Emacs is
 * linked as a non-PIE executable, so the address of a library function
 * taken in Emacs is its PLT entry IN THE EXECUTABLE, and dladdr()
 * answers "src/emacs" -- which looked for backends in src/.
 *
 * Deliberately NOT ggml_backend_load_all(): its default search includes
 * the current working directory, and Emacs's cwd is wherever the user
 * happens to be, so any libggml-*.so lying there would be dlopened.
 *
 * Returns: (transfer full) (nullable): a directory, or NULL.  */
static gchar *
cmacs_whisper__backend_dir (void)
{
  const char *env;
  gchar *dir;

  env = g_getenv ("CMACS_GGML_BACKEND_DIR");
  if (env != NULL && *env != '\0')
    return g_strdup (env);
  dir = NULL;
  dl_iterate_phdr (cmacs_whisper__find_ggml, &dir);
  return dir;
}

/* cmacs_whisper__backends_load:
 * @data: unused.
 *
 * The body of the once-only backend load.  A ggml with the CPU backend
 * linked in (a system whisper built that way) already has a CPU device,
 * and nothing is loaded.
 *
 * Returns: NULL (the result lives in backends_error).  */
static gpointer
cmacs_whisper__backends_load (gpointer data)
{
  g_autofree gchar *dir = NULL;

  (void) data;
  if (ggml_backend_dev_by_type (GGML_BACKEND_DEVICE_TYPE_CPU) != NULL)
    return NULL;

  dir = cmacs_whisper__backend_dir ();
  if (dir != NULL)
    ggml_backend_load_all_from_path (dir);

  if (ggml_backend_dev_by_type (GGML_BACKEND_DEVICE_TYPE_CPU) == NULL)
    {
      backends_error = g_strdup_printf (
        "cmacs-whisper: no ggml CPU backend this CPU can run in %s "
        "(expected libggml-cpu-*.so; set CMACS_GGML_BACKEND_DIR to "
        "override)", dir != NULL ? dir : "(unknown directory)");
      g_printerr ("%s\n", backends_error);
    }
  return NULL;
}

/* cmacs_whisper_backends_ensure:
 * @error: (out) (optional): set when no CPU backend could be loaded.
 *
 * Load ggml's CPU backend, once per process.  Safe from any thread;
 * the first caller does the work and the rest wait for it.
 *
 * Returns: TRUE when a CPU backend is registered and whisper may be
 * used; FALSE, with @error set, when there is none -- whisper.cpp
 * would otherwise abort the whole process on the first model load.  */
gboolean
cmacs_whisper_backends_ensure (GError **error)
{
  static GOnce once = G_ONCE_INIT;

  g_once (&once, cmacs_whisper__backends_load, NULL);
  if (backends_error != NULL)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_NOENT,
                           backends_error);
      return FALSE;
    }
  return TRUE;
}

void
cmacs_whisper_context_init (void)
{
  if (inited) return;
  g_mutex_init (&ctx_mtx);
  contexts = g_hash_table_new_full (g_str_hash, g_str_equal,
                                    g_free, NULL /* leak ctx on shutdown */);
  default_busy = g_hash_table_new (g_direct_hash, g_direct_equal);
  log_verbose = g_getenv ("CMACS_WHISPER_DEBUG") != NULL;
  whisper_log_set (cmacs_whisper__log, NULL);
  inited = TRUE;
}

struct whisper_context *
cmacs_whisper_context_get (const char *path, GError **error)
{
  if (!path || !*path)
    {
      g_set_error_literal (error, G_FILE_ERROR, G_FILE_ERROR_INVAL,
                           "cmacs-whisper: empty model path");
      return NULL;
    }
  cmacs_whisper_context_init ();
  if (!cmacs_whisper_backends_ensure (error))
    return NULL;
  g_mutex_lock (&ctx_mtx);
  struct whisper_context *ctx = g_hash_table_lookup (contexts, path);
  if (!ctx)
    {
      struct whisper_context_params cparams = whisper_context_default_params ();
      ctx = whisper_init_from_file_with_params (path, cparams);
      if (ctx)
        g_hash_table_insert (contexts, g_strdup (path), ctx);
      else
        g_set_error (error, G_FILE_ERROR, G_FILE_ERROR_NOENT,
                     "cmacs-whisper: failed to load model: %s", path);
    }
  g_mutex_unlock (&ctx_mtx);
  return ctx;
}

/* cmacs_whisper_context_claim_default:
 * @ctx: a context returned by cmacs_whisper_context_get().
 *
 * Try to take exclusive use of @ctx's default state.  Never blocks.
 *
 * Returns: TRUE when the caller may run `whisper_full' on @ctx and must
 * later call cmacs_whisper_context_release_default(); FALSE when another
 * job holds it and the caller should use a private state.  */
gboolean
cmacs_whisper_context_claim_default (struct whisper_context *ctx)
{
  gboolean won;

  cmacs_whisper_context_init ();
  g_mutex_lock (&ctx_mtx);
  won = !g_hash_table_contains (default_busy, ctx);
  if (won)
    g_hash_table_add (default_busy, ctx);
  g_mutex_unlock (&ctx_mtx);
  return won;
}

/* cmacs_whisper_context_release_default:
 * @ctx: a context whose default state the caller claimed.
 *
 * Give @ctx's default state back.  */
void
cmacs_whisper_context_release_default (struct whisper_context *ctx)
{
  g_mutex_lock (&ctx_mtx);
  g_hash_table_remove (default_busy, ctx);
  g_mutex_unlock (&ctx_mtx);
}

void
cmacs_whisper_context_free_all (void)
{
  if (!inited) return;
  g_mutex_lock (&ctx_mtx);
  GHashTableIter it;
  gpointer key, val;
  g_hash_table_iter_init (&it, contexts);
  while (g_hash_table_iter_next (&it, &key, &val))
    whisper_free ((struct whisper_context *) val);
  g_hash_table_remove_all (contexts);
  g_mutex_unlock (&ctx_mtx);
}

#endif /* HAVE_CMACS_WHISPER */
