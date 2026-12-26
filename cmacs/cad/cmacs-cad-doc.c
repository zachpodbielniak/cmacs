/* cmacs-cad-doc.c --- CAD document registry + async evaluation.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The render half of the firewall: this file talks to cad-glib (and
 * exposes a plain-C surface to cmacs-cad-defuns.c), never to pgtk
 * internals.  Documents are keyed by absolute path through the
 * libregnum CAD manager so the editor's CAD_PART nodes and the .cad
 * buffer workflow share one cache.
 *
 * Async evaluation runs cad-glib's GTask worker; completion lands on
 * the cmacs GMainContext and invokes a GC-rooted Lisp callback via
 * the dispatch-cookie machinery (the piper pattern: never stash a
 * bare Lisp_Object in C heap memory).
 */

#include <config.h>

#ifdef HAVE_CMACS_CAD

#include "lisp.h"
#include "cmacs-cad.h"
#include "../glib/cmacs-eval-dispatch.h"

#include "cmacs-cad-internal.h"

#include <cad-glib.h>
#include <string.h>
#include <sys/stat.h>

/* Per-document bookkeeping beyond what cad-glib stores: a generation
 * counter so stale async completions are discarded, and what the file
 * was when its text was last looked at. */
typedef struct
{
  CadDocument *document;        /* ref */
  guint64 generation;
  struct timespec mtime;
  off_t size;
  ino_t inode;
} CmacsCadEntry;

static GHashTable *cmacs_cad_docs;   /* abs path -> CmacsCadEntry* */

static void
cmacs_cad_entry_free (gpointer data)
{
  CmacsCadEntry *entry = data;

  g_clear_object (&entry->document);
  g_free (entry);
}

/* ── Consent ─────────────────────────────────────────────────────
 *
 * A .ccad part is C, compiled and run in this process with all of the
 * user's rights.  cad-glib asks the function below before it hands any
 * part to the compiler, whoever asked for the evaluation: a buffer, a
 * tool, the libregnum editor baking a CAD_PART node of a level, an Org
 * block.  So this set is the one gate, and it starts empty: a part runs
 * only when Lisp has recorded the user's yes to exactly that text at
 * exactly that path (cmacs-cad-code-ensure in lisp/cmacs/cmacs-cad.el).
 *
 * Called on evaluation threads: no Lisp here. */

static GMutex cmacs_cad_code_mutex;
static GHashTable *cmacs_cad_code_set;   /* hash -> itself */

char *
cmacs_cad_code_hash (const char *path, const char *source)
{
  char *abs_path = g_canonicalize_filename (path, NULL);
  GChecksum *sum = g_checksum_new (G_CHECKSUM_SHA256);
  char *hash;

  /* With the NUL, so a path and a text cannot trade characters. */
  g_checksum_update (sum, (const guchar *) abs_path, strlen (abs_path) + 1);
  g_checksum_update (sum, (const guchar *) source, strlen (source));
  hash = g_strdup (g_checksum_get_string (sum));
  g_checksum_free (sum);
  g_free (abs_path);
  return hash;
}

void
cmacs_cad_code_allow (const char *hash)
{
  g_mutex_lock (&cmacs_cad_code_mutex);
  if (cmacs_cad_code_set == NULL)
    cmacs_cad_code_set = g_hash_table_new_full (g_str_hash, g_str_equal,
                                                g_free, NULL);
  g_hash_table_add (cmacs_cad_code_set, g_strdup (hash));
  g_mutex_unlock (&cmacs_cad_code_mutex);
}

gboolean
cmacs_cad_code_allowed_p (const char *hash)
{
  gboolean allowed;

  g_mutex_lock (&cmacs_cad_code_mutex);
  allowed = cmacs_cad_code_set != NULL
            && g_hash_table_contains (cmacs_cad_code_set, hash);
  g_mutex_unlock (&cmacs_cad_code_mutex);
  return allowed;
}

void
cmacs_cad_code_forget (void)
{
  g_mutex_lock (&cmacs_cad_code_mutex);
  g_clear_pointer (&cmacs_cad_code_set, g_hash_table_unref);
  g_mutex_unlock (&cmacs_cad_code_mutex);
}

#ifdef CAD_HAVE_CRISPY
static gboolean
cmacs_cad_code_gate (const char *path, const char *source, gpointer data)
{
  char *hash;
  gboolean allowed;

  (void) data;
  if (path == NULL || source == NULL)
    return FALSE;
  hash = cmacs_cad_code_hash (path, source);
  allowed = cmacs_cad_code_allowed_p (hash);
  g_free (hash);
  return allowed;
}
#endif

/* Install the gate.  Before the first evaluation, so at startup. */
void
cmacs_cad_code_gate_init (void)
{
#ifdef CAD_HAVE_CRISPY
  cad_frontend_crispy_set_allow_func (cmacs_cad_code_gate, NULL);
#endif
}

static void
cmacs_cad_ensure_frontends (void)
{
  cad_frontend_sexp_get_default ();
#ifdef CAD_HAVE_CRISPY
  cad_frontend_crispy_get_default ();
#endif
}

static GHashTable *
cmacs_cad_docs_table (void)
{
  if (cmacs_cad_docs == NULL)
    cmacs_cad_docs = g_hash_table_new_full (g_str_hash, g_str_equal,
                                            g_free, cmacs_cad_entry_free);

  return cmacs_cad_docs;
}

/* Remember in ENTRY what the file ABS_PATH is now; TRUE when that is not
 * what it was.  A file that is gone changes nothing. */
static gboolean
cmacs_cad_entry_stat (CmacsCadEntry *entry, const char *abs_path)
{
  struct stat st;

  if (stat (abs_path, &st) != 0
      || (st.st_size == entry->size && st.st_ino == entry->inode
          && st.st_mtim.tv_sec == entry->mtime.tv_sec
          && st.st_mtim.tv_nsec == entry->mtime.tv_nsec))
    return FALSE;
  entry->size = st.st_size;
  entry->inode = st.st_ino;
  entry->mtime = st.st_mtim;
  return TRUE;
}

/* Take over the text of ABS_PATH when the file was written since ENTRY
 * last looked: an agent's editor, a checkout or another program changed
 * it.  Saving the very text that is in memory is no change. */
static void
cmacs_cad_entry_refresh (CmacsCadEntry *entry, const char *abs_path)
{
  char *text = NULL;
  const char *old;

  if (!cmacs_cad_entry_stat (entry, abs_path)
      || !g_file_get_contents (abs_path, &text, NULL, NULL))
    return;
  old = cad_document_get_source (entry->document);
  if (g_strcmp0 (text, old) != 0)
    {
      cad_document_set_source (entry->document, text);
      entry->generation++;
    }
  g_free (text);
}

/* Returns the entry for PATH, creating (and parsing) on demand. */
static CmacsCadEntry *
cmacs_cad_entry_for (const char *path,
                     GError **error)
{
  GHashTable *table = cmacs_cad_docs_table ();
  char *abs_path;
  CmacsCadEntry *entry;
  CadDocument *document;

  cmacs_cad_ensure_frontends ();

  abs_path = g_canonicalize_filename (path, NULL);
  entry = g_hash_table_lookup (table, abs_path);
  if (entry != NULL)
    {
      cmacs_cad_entry_refresh (entry, abs_path);
      g_free (abs_path);
      return entry;
    }

  document = cad_document_new_from_file (abs_path, error);
  if (document == NULL)
    {
      g_free (abs_path);
      return NULL;
    }

  entry = g_new0 (CmacsCadEntry, 1);
  entry->document = document;
  cmacs_cad_entry_stat (entry, abs_path);
  g_hash_table_replace (table, abs_path, entry);

  return entry;
}

/* ---- plain-C surface for the defuns ---- */

CadDocument *
cmacs_cad_doc_open (const char *path,
                    GError **error)
{
  CmacsCadEntry *entry = cmacs_cad_entry_for (path, error);

  return entry != NULL ? entry->document : NULL;
}

gboolean
cmacs_cad_doc_close (const char *path)
{
  char *abs_path;
  gboolean removed;

  if (cmacs_cad_docs == NULL)
    return false;

  abs_path = g_canonicalize_filename (path, NULL);
  removed = g_hash_table_remove (cmacs_cad_docs, abs_path);
  g_free (abs_path);

  return removed;
}

CadDocument *
cmacs_cad_doc_peek (const char *path)
{
  CmacsCadEntry *entry;
  char *abs_path;

  if (cmacs_cad_docs == NULL)
    return NULL;

  abs_path = g_canonicalize_filename (path, NULL);
  entry = g_hash_table_lookup (cmacs_cad_docs, abs_path);
  g_free (abs_path);

  return entry != NULL ? entry->document : NULL;
}

gboolean
cmacs_cad_doc_set_source (const char *path,
                          const char *source,
                          GError **error)
{
  CmacsCadEntry *entry = cmacs_cad_entry_for (path, error);

  if (entry == NULL)
    return false;

  cad_document_set_source (entry->document, source);
  entry->generation++;

  return true;
}

guint64
cmacs_cad_doc_generation (const char *path)
{
  CmacsCadEntry *entry;
  char *abs_path;
  guint64 generation = 0;

  if (cmacs_cad_docs == NULL)
    return 0;

  abs_path = g_canonicalize_filename (path, NULL);
  entry = g_hash_table_lookup (cmacs_cad_docs, abs_path);
  g_free (abs_path);
  if (entry != NULL)
    generation = entry->generation;

  return generation;
}

/* ---- async evaluation ---- */

typedef struct
{
  uint64_t cookie;              /* GC-rooted Lisp callback */
  guint64 generation;           /* doc generation at submit time */
  char *abs_path;
  GHashTable *overrides;        /* nullable, owned */
} CmacsCadEvalJob;

static void
cmacs_cad_eval_job_free (CmacsCadEvalJob *job)
{
  g_free (job->abs_path);
  if (job->overrides != NULL)
    g_hash_table_unref (job->overrides);
  g_free (job);
}

/* Runs on the cmacs GMainContext (GTask completion). */
static void
cmacs_cad_eval_done (GObject *source,
                     GAsyncResult *result,
                     gpointer user_data)
{
  CmacsCadEvalJob *job = user_data;
  CadDocument *document = CAD_DOCUMENT (source);
  GError *error = NULL;
  gboolean ok;
  Lisp_Object payload;

  ok = cad_document_eval_finish (document, result, &error);

  /* Discard stale completions: the document changed under us.  The
   * callback is discarded with them, or its cookie roots the closure
   * for the rest of the session. */
  if (cmacs_cad_doc_generation (job->abs_path) != job->generation)
    {
      g_clear_error (&error);
      cmacs_dispatch_callback_drop (job->cookie);
      cmacs_cad_eval_job_free (job);
      return;
    }

  if (ok)
    payload = list2 (QCok, Qt);
  else
    {
      payload = list2 (QCerror,
                       build_string (error != NULL ? error->message
                                                   : "unknown error"));
      g_clear_error (&error);
    }

  cmacs_dispatch_callback_invoke1 (job->cookie, payload);
  cmacs_cad_eval_job_free (job);
}

void
cmacs_cad_doc_eval_async (const char *path,
                          GHashTable *overrides,
                          uint64_t cookie)
{
  GError *error = NULL;
  CmacsCadEntry *entry = cmacs_cad_entry_for (path, &error);
  CmacsCadEvalJob *job;

  if (entry == NULL)
    {
      Lisp_Object payload =
        list2 (QCerror,
               build_string (error != NULL ? error->message
                                           : "unknown error"));

      g_clear_error (&error);
      cmacs_dispatch_callback_invoke1 (cookie, payload);
      return;
    }

  job = g_new0 (CmacsCadEvalJob, 1);
  job->cookie = cookie;
  job->generation = entry->generation;
  job->abs_path = g_canonicalize_filename (path, NULL);
  job->overrides = overrides != NULL ? g_hash_table_ref (overrides) : NULL;

  cad_document_eval_async (entry->document, overrides, NULL,
                           cmacs_cad_eval_done, job);
}

#endif /* HAVE_CMACS_CAD */
