/* Client of the lattice Matrix daemon -- the socket.

Copyright (C) 2026 Zach Podbielniak

This file is part of CMacs.

CMacs is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the
Free Software Foundation, either version 3 of the License, or (at your
option) any later version.

CMacs is distributed in the hope that it will be useful, but WITHOUT ANY
WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public License for
more details.

You should have received a copy of the GNU Affero General Public License
along with CMacs.  If not, see <https://www.gnu.org/licenses/>.

SPDX-License-Identifier: AGPL-3.0-or-later  */

/* One line of JSON per message, both ways, over a Unix socket.  The
   reads and writes are asynchronous on the CMacs GMainContext, which
   Emacs's main thread runs inside pselect, so there is no thread here
   and nothing that waits: under `--gowl' that thread is the desktop's.

   The daemon hands over decrypted messages and is handed passphrases,
   so who is at the other end is checked before a byte is sent: the
   socket's owner on disk, and the user id the kernel reports for the
   process that listens.  */

#include <config.h>

#ifdef HAVE_CMACS_LATTICE

#include <string.h>
#include <unistd.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <gio/gio.h>
#include <gio/gunixsocketaddress.h>

#include "cmacs-glib-loop.h"
#include "cmacs-lattice.h"

#define READ_SIZE   (64 * 1024)
/* The protocol's own bounds (docs/architecture/daemon.org in lattice).  */
#define MAX_LINE    (16 * 1024 * 1024)
#define MAX_BACKLOG (64 * 1024 * 1024)

typedef struct
{
  gint               ref;
  char              *path;       /* the socket's */
  uint64_t           handle;
  GCancellable      *cancellable;
  GSocketConnection *connection;
  GByteArray        *in;         /* received, not a whole line yet */
  gsize              scanned;    /* of it, how much holds no newline */
  GQueue             out;        /* GByteArray, the head being written */
  gsize              backlog;
  gboolean           writing;
  gboolean           closed;     /* "closed" was said, or nobody listens */
} Conn;

/* handle -> Conn, a reference each.  */
static GHashTable *conns;
static uint64_t last_handle;

static Conn *
conn_ref (Conn *c)
{
  c->ref++;
  return c;
}

/* Overwrites and frees a queued line: it may hold a passphrase.  */
static void
free_line (gpointer data)
{
  GByteArray *line = data;

  explicit_bzero (line->data, line->len);
  g_byte_array_unref (line);
}

static void
conn_unref (gpointer data)
{
  Conn *c = data;

  if (--c->ref > 0)
    return;
  g_queue_clear_full (&c->out, free_line);
  g_byte_array_unref (c->in);
  g_clear_object (&c->connection);
  g_object_unref (c->cancellable);
  g_free (c->path);
  g_free (c);
}

static Conn *
lookup (uint64_t handle)
{
  return conns != NULL ? g_hash_table_lookup (conns, &handle) : NULL;
}

/* Ends C.  WHY is told to Lisp; NULL when Lisp asked for it.  */
static void
conn_end (Conn *c, const char *why)
{
  uint64_t handle = c->handle;

  if (c->closed)
    return;
  conn_ref (c);
  c->closed = TRUE;
  g_cancellable_cancel (c->cancellable);
  /* Shut down, not closed: the read in progress has its descriptor in the
     main context's poll set until it is dispatched, and Emacs aborts when
     pselect finds a closed one there.  The last reference, which is that
     read's, closes it.  */
  if (c->connection != NULL)
    g_socket_shutdown (g_socket_connection_get_socket (c->connection),
                       TRUE, TRUE, NULL);
  g_hash_table_remove (conns, &handle);
  conn_unref (c);
  if (why != NULL)
    cmacs_lattice_deliver_state (handle, "closed", why);
}

/* ---- reading ---- */

static void read_more (Conn *c);

/* Hands over every whole line.  Lisp may close the connection from any of
   them, so C is looked at again after each.  */
static void
deliver_lines (Conn *c)
{
  gsize start = 0;

  while (!c->closed)
    {
      gsize from = MAX (start, c->scanned);
      guint8 *end = from < c->in->len
        ? memchr (c->in->data + from, '\n', c->in->len - from) : NULL;

      if (end == NULL)
        break;
      {
        gsize len = (gsize) (end - (c->in->data + start));

        if (len > 0)
          cmacs_lattice_deliver_line (c->handle,
                                      (const char *) c->in->data + start, len);
        start += len + 1;
        c->scanned = start;
      }
    }
  if (start > 0)
    g_byte_array_remove_range (c->in, 0, (guint) start);
  c->scanned = c->in->len;
}

static void
on_read (GObject *source, GAsyncResult *result, gpointer user_data)
{
  Conn *c = user_data;
  g_autoptr (GError) error = NULL;
  g_autoptr (GBytes) bytes
    = g_input_stream_read_bytes_finish (G_INPUT_STREAM (source), result,
                                        &error);

  if (c->closed)
    ;
  else if (bytes == NULL)
    conn_end (c, error->message);
  else if (g_bytes_get_size (bytes) == 0)
    conn_end (c, "the lattice daemon closed the connection");
  else if (c->in->len + g_bytes_get_size (bytes) > MAX_LINE + READ_SIZE)
    conn_end (c, "the lattice daemon sent a message that is too long");
  else
    {
      gsize size;
      const guint8 *data = g_bytes_get_data (bytes, &size);

      g_byte_array_append (c->in, data, (guint) size);
      deliver_lines (c);
      if (!c->closed)
        read_more (c);
    }
  conn_unref (c);
}

static void
read_more (Conn *c)
{
  GMainContext *context = cmacs_glib_get_context ();

  g_main_context_push_thread_default (context);
  g_input_stream_read_bytes_async
    (g_io_stream_get_input_stream (G_IO_STREAM (c->connection)), READ_SIZE,
     G_PRIORITY_DEFAULT, c->cancellable, on_read, conn_ref (c));
  g_main_context_pop_thread_default (context);
}

/* ---- writing ---- */

static void write_next (Conn *c);

static void
on_written (GObject *source, GAsyncResult *result, gpointer user_data)
{
  Conn *c = user_data;
  g_autoptr (GError) error = NULL;
  gboolean ok = g_output_stream_write_all_finish (G_OUTPUT_STREAM (source),
                                                  result, NULL, &error);
  GByteArray *line = g_queue_pop_head (&c->out);

  c->backlog -= line->len;
  free_line (line);
  c->writing = FALSE;
  if (!c->closed)
    {
      if (ok)
        write_next (c);
      else
        conn_end (c, error->message);
    }
  conn_unref (c);
}

static void
write_next (Conn *c)
{
  GMainContext *context = cmacs_glib_get_context ();
  GByteArray *line = g_queue_peek_head (&c->out);

  if (c->writing || line == NULL)
    return;
  c->writing = TRUE;
  g_main_context_push_thread_default (context);
  g_output_stream_write_all_async
    (g_io_stream_get_output_stream (G_IO_STREAM (c->connection)), line->data,
     line->len, G_PRIORITY_DEFAULT, c->cancellable, on_written, conn_ref (c));
  g_main_context_pop_thread_default (context);
}

bool
cmacs_lattice_send (uint64_t handle, const char *line, size_t len)
{
  Conn *c = lookup (handle);
  GByteArray *copy;

  if (c == NULL || c->connection == NULL || len >= MAX_LINE
      || c->backlog + len > MAX_BACKLOG)
    return false;
  /* sized at once: a growing array would leave copies behind */
  copy = g_byte_array_sized_new ((guint) len + 1);
  g_byte_array_append (copy, (const guint8 *) line, (guint) len);
  g_byte_array_append (copy, (const guint8 *) "\n", 1);
  c->backlog += copy->len;
  g_queue_push_tail (&c->out, copy);
  write_next (c);
  return true;
}

/* ---- connecting ---- */

/* The process that listens belongs to this user.  */
static gboolean
check_peer (GSocketConnection *connection, GError **error)
{
  g_autoptr (GCredentials) peer
    = g_socket_get_credentials (g_socket_connection_get_socket (connection),
                                error);
  uid_t uid;

  if (peer == NULL)
    return FALSE;
  uid = g_credentials_get_unix_user (peer, error);
  if (uid == (uid_t) -1)
    return FALSE;
  if (uid == getuid ())
    return TRUE;
  g_set_error_literal (error, G_IO_ERROR, G_IO_ERROR_PERMISSION_DENIED,
                       "another user's program listens on the lattice socket");
  return FALSE;
}

static void
on_connected (GObject *source, GAsyncResult *result, gpointer user_data)
{
  Conn *c = user_data;
  g_autoptr (GError) error = NULL;
  GSocketConnection *connection
    = g_socket_client_connect_finish (G_SOCKET_CLIENT (source), result,
                                      &error);

  if (c->closed)
    g_clear_object (&connection);
  else if (connection == NULL)
    conn_end (c, error->message);
  else
    {
      c->connection = connection;
      if (!check_peer (connection, &error))
        conn_end (c, error->message);
      else
        {
          cmacs_lattice_deliver_state (c->handle, "open", NULL);
          if (!c->closed)
            read_more (c);
        }
    }
  conn_unref (c);
}

/* A path that cannot be the daemon's: said from the main loop, like every
   other failure.  */
static gboolean
on_refused (gpointer user_data)
{
  Conn *c = user_data;

  conn_end (c, "the lattice socket is not this user's");
  return G_SOURCE_REMOVE;
}

uint64_t
cmacs_lattice_open (const char *path)
{
  GMainContext *context = cmacs_glib_get_context ();
  g_autoptr (GSocketClient) client = NULL;
  g_autoptr (GSocketAddress) address = NULL;
  struct stat info;
  Conn *c;

  if (conns == NULL)
    conns = g_hash_table_new_full (g_int64_hash, g_int64_equal, NULL,
                                   conn_unref);
  c = g_new0 (Conn, 1);
  c->ref = 1;
  c->handle = ++last_handle;
  c->path = g_strdup (path);
  c->cancellable = g_cancellable_new ();
  c->in = g_byte_array_new ();
  g_queue_init (&c->out);
  g_hash_table_insert (conns, &c->handle, c);

  if (lstat (path, &info) == 0
      && (!S_ISSOCK (info.st_mode) || info.st_uid != getuid ()))
    {
      g_autoptr (GSource) idle = g_idle_source_new ();

      g_source_set_callback (idle, on_refused, conn_ref (c), conn_unref);
      g_source_attach (idle, context);
      return c->handle;
    }
  client = g_socket_client_new ();
  address = g_unix_socket_address_new (path);
  g_main_context_push_thread_default (context);
  g_socket_client_connect_async (client, G_SOCKET_CONNECTABLE (address),
                                 c->cancellable, on_connected, conn_ref (c));
  g_main_context_pop_thread_default (context);
  return c->handle;
}

void
cmacs_lattice_close (uint64_t handle)
{
  Conn *c = lookup (handle);

  if (c != NULL)
    conn_end (c, NULL);
}

bool
cmacs_lattice_is_open (uint64_t handle)
{
  Conn *c = lookup (handle);

  return c != NULL && c->connection != NULL;
}

/* The name lattice gives it (lattice_ipc_socket_path): one socket per
   account store, by a hash of the store's directory.  */
char *
cmacs_lattice_default_socket (void)
{
  g_autofree gchar *dir = g_build_filename (g_get_user_data_dir (), "lattice",
                                            NULL);
  g_autofree gchar *full = g_canonicalize_filename (dir, NULL);
  g_autofree gchar *hash
    = g_compute_checksum_for_string (G_CHECKSUM_SHA256, full, -1);
  g_autofree gchar *name = g_strdup_printf ("%.16s.sock", hash);

  return g_build_filename (g_get_user_runtime_dir (), "lattice", name, NULL);
}

/* A call's picture: raw RGBA in a file beside the socket, named by the
   daemon.  Only such a file is read, never one behind a link or of another
   user, whatever name arrives; and it is copied smaller at once, because
   the daemon writes the next one into the same file.  */
unsigned char *
cmacs_lattice_frame_rgb (uint64_t handle, const char *path, int width,
                         int height, int stride, int max_width, int *out_w,
                         int *out_h)
{
  Conn *c = lookup (handle);
  g_autofree gchar *prefix = NULL;
  const unsigned char *in;
  unsigned char *out;
  struct stat info;
  size_t length;
  void *map;
  int fd, w, h, x, y;

  if (c == NULL || width < 1 || width > 16384 || height < 1 || height > 16384
      || stride < width * 4 || stride > 16384 * 4 + 256 || max_width < 1)
    return NULL;
  prefix = g_strconcat (c->path, ".frame-", NULL);
  if (!g_str_has_prefix (path, prefix)
      || strchr (path + strlen (prefix), '/') != NULL)
    return NULL;
  length = (size_t) stride * (size_t) height;
  fd = open (path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
  if (fd < 0)
    return NULL;
  if (fstat (fd, &info) != 0 || !S_ISREG (info.st_mode)
      || info.st_uid != getuid () || (guint64) info.st_size < length)
    {
      close (fd);
      return NULL;
    }
  map = mmap (NULL, length, PROT_READ, MAP_SHARED, fd, 0);
  close (fd);
  if (map == MAP_FAILED)
    return NULL;
  in = map;
  w = MIN (width, max_width);
  h = MAX (1, (int) ((gint64) height * w / width));
  out = g_malloc ((size_t) w * (size_t) h * 3);
  for (y = 0; y < h; y++)
    {
      const unsigned char *row
        = in + (size_t) stride * (size_t) ((gint64) y * height / h);
      unsigned char *to = out + (size_t) y * (size_t) w * 3;

      for (x = 0; x < w; x++, to += 3)
        memcpy (to, row + 4 * (size_t) ((gint64) x * width / w), 3);
    }
  munmap (map, length);
  *out_w = w;
  *out_h = h;
  return out;
}

void
cmacs_lattice_free (char *text)
{
  g_free (text);
}

#endif /* HAVE_CMACS_LATTICE */
