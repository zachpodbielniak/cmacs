/* cmacs-bacon.c — Bacon shell integration
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * Links against libbacon-1.0.  Instantiates BaconShell with its module
 * manager.  I/O is handled through comint-mode on the elisp side.
 */

#include <config.h>

#ifdef HAVE_CMACS_BACON

#include "lisp.h"
#include "epaths.h"
#include "cmacs-bacon.h"
#include "cmacs-glib-loop.h"
#include "cmacs-bacon-ipc.h"
#include <bacon.h>
#include <gmodule.h>
#include <unistd.h>
#include <stdio.h>
#include <fcntl.h>
#include <signal.h>
#include <pthread.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include "cmacs-eval-dispatch.h"

/* Persistent shell instance. */
static BaconShell *cmacs_bacon_shell = NULL;

/* Active IPC handler for the bacon child socketpair. */
static CmacsBaconIpc *cmacs_bacon_ipc = NULL;

/* The child's end of that socketpair, held open in this process until
   the child has inherited it.  -1 when none is outstanding.  */
static int cmacs_bacon_ipc_child_fd = -1;

/* Drop this process's copy of the child's end.  While the parent also
   holds it, the child's exit never reads as EOF on the parent side --
   the parent is itself a live peer -- so the IPC source outlived every
   shell, and each `bacon' start leaked one descriptor.  */
static void
cmacs_bacon_ipc_close_child_fd (void)
{
  if (cmacs_bacon_ipc_child_fd >= 0)
    {
      close (cmacs_bacon_ipc_child_fd);
      cmacs_bacon_ipc_child_fd = -1;
    }
}

/* ── Direct dispatch for in-process cmacsgi ─────────────────────────── */

/* Mirror the CmacsApiDirectDispatch layout from cmacs-api.h so we
   can populate it without a build-time dependency on the API lib. */
typedef struct
{
  gchar    *(*eval)       (const gchar *expression, GError **error);
  void      (*find_file)  (const gchar *path);
  void      (*message)    (const gchar *text);
  gboolean  (*gi_require) (const gchar *ns, const gchar *ver,
                           GError **error);
  gchar    *(*gi_call)    (const gchar *ns, const gchar *func,
                           const gchar *const *args, gint n_args,
                           GError **error);
  gchar   **(*gi_list_functions) (const gchar *ns);
} CmacsBaconDispatch;

static const CmacsBaconDispatch cmacs_bacon_dispatch = {
  cmacs_dispatch_eval,
  cmacs_dispatch_find_file,
  cmacs_dispatch_message,
  cmacs_dispatch_gi_require,
  cmacs_dispatch_gi_call,
  cmacs_dispatch_gi_list_functions
};

static gboolean cmacs_bacon_dispatch_registered = FALSE;
static GModule *cmacs_bacon_api_module = NULL;

/* Locate libcmacs-api.so at runtime.  Try the installed path first
 * (from epaths.h), then fall back to the source tree for development. */
static gchar *
cmacs_bacon_api_find_so (void)
{
  gchar *installed = g_build_filename (PATH_CMACS_API,
                                       "libcmacs-api.so", NULL);
  if (g_file_test (installed, G_FILE_TEST_EXISTS))
    return installed;
  g_free (installed);

  return g_strconcat (CMACS_SRCDIR, "/../cmacs/api/libcmacs-api.so",
                      NULL);
}

static void
cmacs_bacon_register_dispatch (void)
{
  if (!cmacs_bacon_dispatch_registered)
    {
      gchar *path = cmacs_bacon_api_find_so ();
      cmacs_bacon_api_module = g_module_open (path, G_MODULE_BIND_LAZY);
      g_free (path);

      if (cmacs_bacon_api_module != NULL)
        {
          typedef void (*SetDispatchFunc) (const void *);
          SetDispatchFunc setter = NULL;

          if (g_module_symbol (cmacs_bacon_api_module,
                               "cmacs_api_set_direct_dispatch",
                               (gpointer *) &setter))
            setter (&cmacs_bacon_dispatch);
        }

      cmacs_bacon_dispatch_registered = TRUE;
    }
}

/* ──────────────────────────────────────────────────────────────────── */
/* A shell inside the editor's own process                             */
/* ──────────────────────────────────────────────────────────────────── */

/* Builtins that mean "this shell's process" mean the editor here, and
   under --gowl the editor is the desktop session.  `exec' replaced it,
   `trap' took over its signal handlers and ran shell code from them, and
   `kill $$' ended it.  The in-process shell gets these stand-ins, which
   refuse that and leave the rest to the real builtin.  In a forked
   child -- a subshell, a background job, a pipeline stage -- the real
   one runs: that process is the shell's own.  `--bacon' is a shell of
   its own and keeps the originals.  */
#define CMACS_TYPE_BACON_HOST_COMMAND (cmacs_bacon_host_command_get_type ())
G_DECLARE_FINAL_TYPE (CmacsBaconHostCommand, cmacs_bacon_host_command,
                      CMACS, BACON_HOST_COMMAND, BaconCommand)

struct _CmacsBaconHostCommand
{
  BaconCommand parent_instance;
  BaconCommand *real;
  pid_t host;
};

G_DEFINE_FINAL_TYPE (CmacsBaconHostCommand, cmacs_bacon_host_command,
                     BACON_TYPE_COMMAND)

/* Why running ARGV in the process HOST would harm it, or NULL.  */
static const gchar *
cmacs_bacon_host_refusal (const gchar *name, gint argc, gchar **argv,
                          pid_t host)
{
  gint i;

  if (g_str_equal (name, "exec"))
    return argc >= 2 ? "would replace the editor" : NULL;

  if (g_str_equal (name, "trap"))
    {
      if (argc < 3 || g_str_equal (argv[1], "-p")
          || g_str_equal (argv[1], "-l"))
        return NULL;
      /* EXIT is no signal: the shell runs that action itself.  */
      for (i = 2; i < argc; i++)
        if (g_ascii_strcasecmp (argv[i], "EXIT") != 0
            && g_ascii_strcasecmp (argv[i], "SIGEXIT") != 0)
          return "the signal handlers are the editor's";
      return NULL;
    }

  if (g_str_equal (name, "kill"))
    for (i = 1; i < argc; i++)
      {
        gchar *end;
        gint64 pid;

        /* A first argument with a dash is the signal.  */
        if (i == 1 && argv[i][0] == '-')
          continue;
        pid = g_ascii_strtoll (argv[i], &end, 10);
        if (end != argv[i] && *end == '\0'
            && (pid == (gint64) host || pid == -1
                || pid == - (gint64) getpgrp ()))
          return "that process is the editor";
      }
  return NULL;
}

static gint
cmacs_bacon_host_command_run (BaconCommand *cmd, gint argc, gchar **argv,
                              gpointer shell, GError **error)
{
  CmacsBaconHostCommand *self = CMACS_BACON_HOST_COMMAND (cmd);
  const gchar *name = bacon_command_get_name (self->real);
  const gchar *why = NULL;

  /* A subshell may `exec' and `trap' as it likes, but $$ is still the
     editor there.  */
  if (getpid () == self->host || g_str_equal (name, "kill"))
    why = cmacs_bacon_host_refusal (name, argc, argv, self->host);
  if (why == NULL)
    return bacon_command_run (self->real, argc, argv, shell, error);

  g_set_error (error, BACON_ERROR, BACON_ERROR_EXEC,
               "%s: refused inside the editor: %s", name, why);
  /* Nothing after an `exec' is meant to run.  */
  if (g_str_equal (name, "exec") && shell != NULL)
    bacon_shell_quit (BACON_SHELL (shell));
  return 126;
}

static const gchar *
cmacs_bacon_host_command_get_name (BaconCommand *cmd)
{
  return bacon_command_get_name (CMACS_BACON_HOST_COMMAND (cmd)->real);
}

static const gchar *
cmacs_bacon_host_command_get_usage (BaconCommand *cmd)
{
  return bacon_command_get_usage (CMACS_BACON_HOST_COMMAND (cmd)->real);
}

static const gchar *
cmacs_bacon_host_command_get_help (BaconCommand *cmd)
{
  return bacon_command_get_help (CMACS_BACON_HOST_COMMAND (cmd)->real);
}

static void
cmacs_bacon_host_command_finalize (GObject *object)
{
  g_clear_object (&CMACS_BACON_HOST_COMMAND (object)->real);
  G_OBJECT_CLASS (cmacs_bacon_host_command_parent_class)->finalize (object);
}

static void
cmacs_bacon_host_command_class_init (CmacsBaconHostCommandClass *klass)
{
  BaconCommandClass *command_class = BACON_COMMAND_CLASS (klass);

  G_OBJECT_CLASS (klass)->finalize = cmacs_bacon_host_command_finalize;
  command_class->run = cmacs_bacon_host_command_run;
  command_class->get_name = cmacs_bacon_host_command_get_name;
  command_class->get_usage = cmacs_bacon_host_command_get_usage;
  command_class->get_help = cmacs_bacon_host_command_get_help;
}

static void
cmacs_bacon_host_command_init (CmacsBaconHostCommand *self)
{
  self->host = getpid ();
}

/* Put the stand-ins in place of SHELL's own builtins.  */
static void
cmacs_bacon_protect_host (BaconShell *shell)
{
  static const gchar *const names[] = { "exec", "trap", "kill" };
  gsize i;

  for (i = 0; i < G_N_ELEMENTS (names); i++)
    {
      BaconCommand *real = bacon_shell_get_builtin (shell, names[i]);
      CmacsBaconHostCommand *command;

      if (real == NULL)
        continue;
      command = g_object_new (CMACS_TYPE_BACON_HOST_COMMAND, NULL);
      command->real = g_object_ref (real);
      bacon_shell_register_builtin (shell, names[i],
                                    BACON_COMMAND (command));
      g_object_unref (command);
    }
}

/* The working directory and the umask belong to the process, so `cd' and
   `umask' in the shell changed the editor's: `umask 0' made every file
   Emacs saved from then on world-writable.  Each entry into the shell
   puts the shell's own in place and puts the editor's back after.  */
static gchar *cmacs_bacon_cwd = NULL;
static mode_t cmacs_bacon_umask;
static bool cmacs_bacon_entered = false;

/* A job or a subshell of this shell starts as a copy of Emacs, with its
   signal handlers.  `sleep 9 & kill %1' can hit the copy before it has
   let go of them, and then Emacs's own shutdown ran in it: on locks other
   threads held, so it hung for good, and on the descriptors it shares
   with the editor, which under --gowl is the desktop session.  So nothing
   is delivered while the shell forks, and what the copy gets is what an
   exec would have left: no handler at all.

   Only for a fork on the thread that is in the shell, while it is.  */
static __thread int cmacs_bacon_in_shell;
static __thread bool cmacs_bacon_fork_held;
static __thread sigset_t cmacs_bacon_fork_mask;

static void
cmacs_bacon_fork_prepare (void)
{
  sigset_t all;

  if (cmacs_bacon_in_shell == 0)
    return;
  sigfillset (&all);
  cmacs_bacon_fork_held
    = pthread_sigmask (SIG_SETMASK, &all, &cmacs_bacon_fork_mask) == 0;
}

static void
cmacs_bacon_fork_parent (void)
{
  if (!cmacs_bacon_fork_held)
    return;
  cmacs_bacon_fork_held = false;
  pthread_sigmask (SIG_SETMASK, &cmacs_bacon_fork_mask, NULL);
}

static void
cmacs_bacon_fork_child (void)
{
  int sig;

  if (!cmacs_bacon_fork_held)
    return;
  cmacs_bacon_fork_held = false;
  /* Async-signal-safe calls only: see bacon's own rule for a child.  */
  for (sig = 1; sig < NSIG; sig++)
    {
      struct sigaction now;

      if (sigaction (sig, NULL, &now) == 0
          && ((now.sa_flags & SA_SIGINFO) != 0
              || (now.sa_handler != SIG_DFL && now.sa_handler != SIG_IGN)))
        {
          memset (&now, 0, sizeof now);
          sigemptyset (&now.sa_mask);
          now.sa_handler = SIG_DFL;
          sigaction (sig, &now, NULL);
        }
    }
  pthread_sigmask (SIG_SETMASK, &cmacs_bacon_fork_mask, NULL);
}

typedef struct
{
  int cwd_fd;
  int saved_in;
  mode_t mask;
} CmacsBaconHostState;

static void
cmacs_bacon_enter (CmacsBaconHostState *host)
{
  static bool watched = false;
  int devnull;

  if (!watched)
    watched = pthread_atfork (cmacs_bacon_fork_prepare,
                              cmacs_bacon_fork_parent,
                              cmacs_bacon_fork_child) == 0;
  cmacs_bacon_in_shell++;

  host->cwd_fd = open (".", O_PATH | O_DIRECTORY | O_CLOEXEC);
  host->mask = umask (077);
  umask (cmacs_bacon_entered ? cmacs_bacon_umask : host->mask);
  if (cmacs_bacon_cwd != NULL && chdir (cmacs_bacon_cwd) != 0)
    g_clear_pointer (&cmacs_bacon_cwd, g_free);

  /* Redirect stdin away from the tty so bacon's pipeline code
     sees isatty(STDIN_FILENO)==false and skips tcsetpgrp/setpgid
     job control, which would steal the terminal from Emacs. */
  host->saved_in = fcntl (STDIN_FILENO, F_DUPFD_CLOEXEC, 3);
  devnull = open ("/dev/null", O_RDONLY | O_CLOEXEC);
  if (devnull >= 0)
    {
      dup2 (devnull, STDIN_FILENO);
      if (devnull != STDIN_FILENO)
        close (devnull);
    }
}

static void
cmacs_bacon_leave (CmacsBaconHostState *host)
{
  cmacs_bacon_in_shell--;
  if (host->saved_in >= 0)
    {
      dup2 (host->saved_in, STDIN_FILENO);
      close (host->saved_in);
    }
  g_free (cmacs_bacon_cwd);
  cmacs_bacon_cwd = g_get_current_dir ();
  cmacs_bacon_umask = umask (host->mask);
  cmacs_bacon_entered = true;
  if (host->cwd_fd >= 0)
    {
      if (fchdir (host->cwd_fd) != 0)
        g_warning ("cmacs-bacon: cannot return to the editor's directory");
      close (host->cwd_fd);
    }
}

/* ──────────────────────────────────────────────────────────────────── */
/* Startup helpers (replicate main.c's post-construction init)         */
/* ──────────────────────────────────────────────────────────────────── */

/* Source an RC file if it exists. */
static void
cmacs_bacon_source_rc (BaconShell *shell, const gchar *path)
{
  if (g_file_test (path, G_FILE_TEST_IS_REGULAR))
    bacon_shell_source_file (shell, path, NULL);
}

/* Source interactive RC files (~/.baconrc). */
static void
cmacs_bacon_source_interactive_rc (BaconShell *shell)
{
  gchar *path = g_build_filename (g_get_home_dir (), ".baconrc", NULL);
  cmacs_bacon_source_rc (shell, path);
  g_free (path);
}

/* Import aliases from bash if source_bashrc=true in config. */
static void
cmacs_bacon_import_bashrc_aliases (BaconShell *shell)
{
  BaconConfig *config;
  gchar *output = NULL;
  gchar **lines, **iter;
  gint status;
  gchar *child_argv[6];
  GSpawnFlags flags;

  config = bacon_shell_get_config (shell);
  if (!bacon_config_get_bool (config, "source_bashrc"))
    return;

  child_argv[0] = (gchar *)"bash";
  child_argv[1] = (gchar *)"--login";
  child_argv[2] = (gchar *)"-i";
  child_argv[3] = (gchar *)"-c";
  child_argv[4] = (gchar *)"alias -p";
  child_argv[5] = NULL;

  flags = G_SPAWN_SEARCH_PATH | G_SPAWN_CHILD_INHERITS_STDIN
          | G_SPAWN_STDERR_TO_DEV_NULL;

  if (!g_spawn_sync (NULL, child_argv, NULL, flags,
                     NULL, NULL, &output, NULL, &status, NULL))
    return;

  if (output == NULL)
    return;

  lines = g_strsplit (output, "\n", -1);
  g_free (output);

  for (iter = lines; *iter != NULL; iter++)
    {
      const gchar *line = *iter;
      const gchar *eq;
      gchar *name, *value;
      GError *qerr = NULL;

      if (!g_str_has_prefix (line, "alias "))
        continue;

      line += 6;
      eq = strchr (line, '=');
      if (eq == NULL)
        continue;

      name = g_strndup (line, (gsize)(eq - line));
      value = g_shell_unquote (eq + 1, &qerr);
      if (value == NULL)
        {
          g_clear_error (&qerr);
          value = g_strdup (eq + 1);
        }

      bacon_shell_set_alias (shell, name, value);
      g_free (name);
      g_free (value);
    }

  g_strfreev (lines);
}

/* Load *.so from DIR into MM, skipping any file name in SEEN (a set
   of basenames) and adding the rest to it.  */
static void
cmacs_bacon_load_module_dir (BaconModuleManager *mm, const gchar *dir,
                             GHashTable *seen)
{
  GDir *d;
  const gchar *name;

  if (dir == NULL || !g_file_test (dir, G_FILE_TEST_IS_DIR))
    return;
  d = g_dir_open (dir, 0, NULL);
  if (d == NULL)
    return;

  while ((name = g_dir_read_name (d)) != NULL)
    {
      gchar *path;
      GError *error = NULL;

      if (!g_str_has_suffix (name, ".so")
          || g_hash_table_contains (seen, name))
        continue;
      g_hash_table_add (seen, g_strdup (name));

      path = g_build_filename (dir, name, NULL);
      if (bacon_module_manager_load_module (mm, path, &error) == NULL)
        {
          g_warning ("cmacs-bacon: failed to load '%s': %s",
                     path, error != NULL ? error->message : "?");
          g_clear_error (&error);
        }
      g_free (path);
    }
  g_dir_close (d);
}

/* Tell bacon which program runs a copy of a shell.  In a process with
   threads it starts that one for `$( )', a part of a pipeline or a job,
   since a mere fork may wait for ever on a lock another thread held, and
   it takes only one of its own version.  cmacs builds one and installs it
   beside the modules; without it bacon tries the one on PATH.  A shell
   the host gave commands of its own, as `bacon-start' does, is still
   forked: they exist in this process only.  */
static void
cmacs_bacon_name_program (void)
{
  const gchar *places[2] = { NULL, NULL };
  gsize i;

#ifdef BACON_DEV_MODULE_DIR
  places[0] = BACON_DEV_MODULE_DIR "/../bacon";
#endif
#ifdef BACON_MODULEDIR
  places[1] = BACON_MODULEDIR "/bacon";
#endif
  for (i = 0; i < G_N_ELEMENTS (places); i++)
    if (places[i] != NULL
        && g_file_test (places[i], G_FILE_TEST_IS_EXECUTABLE))
      {
        bacon_shell_set_program (places[i]);
        return;
      }
}

/* Load the standard module set into MM, most specific directory first:
   the dev build, the installed modules, cmacs's own, $CMACS_MODULE_DIR.

   Each file name loads ONCE, from the first directory that has it.
   The dev and installed directories normally hold the same modules
   (any machine where deps/bacon was both built and installed), and a
   second copy of a module re-registers its GType: the registration
   fails, leaves that module's g_once half-entered, and the next
   get_type call waits on it forever -- `bacon-start' hung.  */
static void
cmacs_bacon_load_standard_modules (BaconModuleManager *mm)
{
  GHashTable *seen = g_hash_table_new_full (g_str_hash, g_str_equal,
                                            g_free, NULL);

#ifdef BACON_DEV_MODULE_DIR
  cmacs_bacon_load_module_dir (mm, BACON_DEV_MODULE_DIR, seen);
#endif
#ifdef BACON_MODULEDIR
  cmacs_bacon_load_module_dir (mm, BACON_MODULEDIR, seen);
#endif
#ifdef CMACS_BACON_MODULE_DIR
  cmacs_bacon_load_module_dir (mm, CMACS_BACON_MODULE_DIR, seen);
#endif
  cmacs_bacon_load_module_dir (mm, g_getenv ("CMACS_MODULE_DIR"), seen);
  g_hash_table_unref (seen);
  cmacs_bacon_name_program ();
}

/* ──────────────────────────────────────────────────────────────────── */
/* DEFUN primitives                                                    */
/* ──────────────────────────────────────────────────────────────────── */

DEFUN ("bacon-start", Fbacon_start, Sbacon_start, 0, 0, 0,
       doc: /* Create and start a BaconShell instance.
Loads config, sources RC files, and imports bash aliases.
Returns non-nil on success. */)
  (void)
{
  if (cmacs_bacon_shell != NULL)
    return Qt; /* Already running. */

  cmacs_bacon_shell = bacon_shell_new (BACON_FLAG_INTERACTIVE);
  if (cmacs_bacon_shell == NULL)
    xsignal1 (Qbacon_error, build_string ("Failed to create BaconShell"));

  /* Register direct dispatch so in-process cmacsgi commands use
     DIRECT transport (zero IPC overhead, same address space). */
  cmacs_bacon_register_dispatch ();

  /* Register default builtins (cd, echo, exit, etc.). */
  bacon_shell_register_default_builtins (cmacs_bacon_shell);
  cmacs_bacon_protect_host (cmacs_bacon_shell);

  /* Load modules (including cmacsgi) from standard directories,
     mirroring cmacs_bacon_main() for the standalone --bacon case. */
  {
    BaconModuleManager *mm
      = bacon_shell_get_module_manager (cmacs_bacon_shell);
    cmacs_bacon_load_standard_modules (mm);
    bacon_module_manager_activate_all (mm);
    bacon_module_manager_dispatch_startup (mm, cmacs_bacon_shell);
  }

  /* Source RC files and import bash aliases. */
  {
    CmacsBaconHostState host;

    cmacs_bacon_enter (&host);
    cmacs_bacon_source_interactive_rc (cmacs_bacon_shell);
    cmacs_bacon_leave (&host);
  }
  cmacs_bacon_import_bashrc_aliases (cmacs_bacon_shell);

  return Qt;
}

DEFUN ("bacon-get-prompt", Fbacon_get_prompt, Sbacon_get_prompt, 0, 0, 0,
       doc: /* Return the configured prompt format string from bacon config.
Returns nil if no shell is running or prompt is empty. */)
  (void)
{
  BaconConfig *config;
  const gchar *fmt;

  if (cmacs_bacon_shell == NULL)
    return Qnil;

  config = bacon_shell_get_config (cmacs_bacon_shell);
  if (config == NULL)
    return Qnil;

  fmt = bacon_config_get_prompt_format (config);
  if (fmt == NULL || fmt[0] == '\0')
    return Qnil;

  return build_string (fmt);
}

DEFUN ("bacon-stop", Fbacon_stop, Sbacon_stop, 0, 0, 0,
       doc: /* Destroy the BaconShell instance. */)
  (void)
{
  if (cmacs_bacon_shell != NULL)
    {
      bacon_shell_quit (cmacs_bacon_shell);
      g_clear_object (&cmacs_bacon_shell);
      g_clear_pointer (&cmacs_bacon_cwd, g_free);
      cmacs_bacon_entered = false;
    }
  return Qnil;
}

/* Redirect stdout/stderr to a temp file, execute a bacon command,
   restore the original fds, and return a cons of (EXIT-CODE . OUTPUT).
   Uses tmpfile() to avoid pipe-buffer deadlocks with forked children. */
static Lisp_Object
bacon_eval_capturing (BaconShell *shell, const char *string)
{
  /* STRING may point into a Lisp string, and a command can run Lisp,
     whose GC moves string data.  */
  g_autofree char *text = NULL;
  FILE *tmp;
  int tmpfd, saved_out, saved_err;
  CmacsBaconHostState host;
  off_t size;
  char *buf;
  gint rc;
  Lisp_Object output;

  tmp = tmpfile ();
  if (tmp == NULL)
    xsignal1 (Qbacon_error, build_string ("Failed to create capture file"));

  /* What is waiting in stdio's buffers is not this command's output, and
     would be written to wherever the descriptors point by then.  */
  fflush (stdout);
  fflush (stderr);

  tmpfd = fileno (tmp);
  saved_out = dup (STDOUT_FILENO);
  saved_err = dup (STDERR_FILENO);

  cmacs_bacon_enter (&host);
  dup2 (tmpfd, STDOUT_FILENO);
  dup2 (tmpfd, STDERR_FILENO);

  text = g_strdup (string);
  rc = bacon_shell_execute_line (shell, text);

  /* Flush any libc-buffered output before reading. */
  fflush (stdout);
  fflush (stderr);

  /* Restore original fds. */
  dup2 (saved_out, STDOUT_FILENO);
  dup2 (saved_err, STDERR_FILENO);
  close (saved_out);
  close (saved_err);
  cmacs_bacon_leave (&host);

  /* Read captured output. */
  size = lseek (tmpfd, 0, SEEK_END);
  if (size > 0)
    {
      lseek (tmpfd, 0, SEEK_SET);
      buf = xmalloc (size + 1);
      read (tmpfd, buf, size);
      buf[size] = '\0';
      output = make_string (buf, size);
      xfree (buf);
    }
  else
    output = empty_unibyte_string;

  fclose (tmp);
  return Fcons (make_fixnum (rc), output);
}

DEFUN ("bacon-eval", Fbacon_eval, Sbacon_eval, 1, 1, 0,
       doc: /* Execute COMMAND string in the bacon shell.
Returns a cons (EXIT-CODE . OUTPUT) where OUTPUT is the captured
stdout and stderr as a string. */)
  (Lisp_Object command)
{
  CHECK_STRING (command);

  if (cmacs_bacon_shell == NULL)
    Fbacon_start ();

  return bacon_eval_capturing (cmacs_bacon_shell, SSDATA (command));
}

DEFUN ("bacon-eval-c", Fbacon_eval_c, Sbacon_eval_c, 1, 1, 0,
       doc: /* Execute a C code block in the bacon shell via crispy.
Returns a cons (EXIT-CODE . OUTPUT). */)
  (Lisp_Object code)
{
  CHECK_STRING (code);

  if (cmacs_bacon_shell == NULL)
    Fbacon_start ();

  /* Route through the same capture mechanism — crispy output
     goes to stdout just like any other command. */
  {
    gchar *wrapped = g_strdup_printf ("{ %s }", SSDATA (code));
    Lisp_Object result = bacon_eval_capturing (cmacs_bacon_shell, wrapped);
    g_free (wrapped);
    return result;
  }
}

/* A completion in progress: the names found, each once.  */
typedef struct
{
  const gchar *prefix;
  GHashTable *names;
} CmacsBaconComplete;

static void
cmacs_bacon_complete_add (gpointer key, gpointer value, gpointer data)
{
  CmacsBaconComplete *found = data;

  (void) value;
  if (g_str_has_prefix ((const gchar *) key, found->prefix))
    g_hash_table_add (found->names, g_strdup ((const gchar *) key));
}

DEFUN ("bacon-complete", Fbacon_complete, Sbacon_complete, 1, 1, 0,
       doc: /* Return completion candidates for PREFIX from the bacon shell.
They are the commands whose name starts with PREFIX -- builtins, aliases
and programs on the shell's PATH -- as a sorted list of strings.  */)
  (Lisp_Object prefix)
{
  CmacsBaconComplete found;
  GPtrArray *programs;
  GList *sorted, *l;
  Lisp_Object result = Qnil;
  guint i;

  CHECK_STRING (prefix);

  if (cmacs_bacon_shell == NULL)
    return Qnil;

  found.prefix = SSDATA (prefix);
  found.names = g_hash_table_new_full (g_str_hash, g_str_equal, g_free, NULL);
  bacon_shell_foreach_builtin (cmacs_bacon_shell, cmacs_bacon_complete_add,
                               &found);
  bacon_shell_foreach_alias (cmacs_bacon_shell, cmacs_bacon_complete_add,
                             &found);
  programs = bacon_shell_list_path_commands (cmacs_bacon_shell);
  for (i = 0; programs != NULL && i < programs->len; i++)
    if (g_ptr_array_index (programs, i) != NULL)
      cmacs_bacon_complete_add (g_ptr_array_index (programs, i), NULL,
                                &found);

  sorted = g_list_sort (g_hash_table_get_keys (found.names),
                        (GCompareFunc) strcmp);
  for (l = g_list_last (sorted); l != NULL; l = l->prev)
    result = Fcons (build_string ((const gchar *) l->data), result);
  g_list_free (sorted);
  g_hash_table_unref (found.names);
  return result;
}

DEFUN ("bacon-environment", Fbacon_environment, Sbacon_environment,
       0, 0, 0,
       doc: /* Return the bacon shell environment as an alist.
Each element is (NAME . VALUE): the variables the shell exports, and
"?", the exit status of its last command.  */)
  (void)
{
  gchar **vars, **iter;
  Lisp_Object result = Qnil;

  if (cmacs_bacon_shell == NULL)
    return Qnil;

  vars = bacon_environment_get_environ
    (bacon_shell_get_environment (cmacs_bacon_shell));
  for (iter = vars; iter != NULL && *iter != NULL; iter++)
    {
      const gchar *eq = strchr (*iter, '=');

      if (eq != NULL)
        result = Fcons (Fcons (make_string (*iter, eq - *iter),
                               build_string (eq + 1)),
                        result);
    }
  g_strfreev (vars);

  {
    gint last_rc = bacon_shell_get_last_exit_code (cmacs_bacon_shell);
    g_autofree gchar *rc_str = g_strdup_printf ("%d", last_rc);
    result = Fcons (Fcons (build_string ("?"), build_string (rc_str)),
                    result);
  }

  return result;
}

DEFUN ("bacon-source", Fbacon_source, Sbacon_source, 1, 1, 0,
       doc: /* Source FILE in the bacon shell (like `source` or `.`).
Returns non-nil on success. */)
  (Lisp_Object file)
{
  GError *err = NULL;
  gboolean ok;

  CHECK_STRING (file);

  if (cmacs_bacon_shell == NULL)
    Fbacon_start ();

  {
    CmacsBaconHostState host;
    /* The script can run Lisp, whose GC moves string data.  */
    g_autofree gchar *path = g_strdup (SSDATA (file));

    cmacs_bacon_enter (&host);
    ok = bacon_shell_source_file (cmacs_bacon_shell, path, &err);
    cmacs_bacon_leave (&host);
  }

  if (!ok)
    {
      Lisp_Object msg = build_string (err->message);
      g_error_free (err);
      xsignal1 (Qbacon_error, msg);
    }

  return Qt;
}

DEFUN ("bacon-alias", Fbacon_alias, Sbacon_alias, 1, 2, 0,
       doc: /* Get or set a bacon shell alias.
With one arg, return the alias value for NAME.
With two args, set alias NAME to VALUE. */)
  (Lisp_Object name, Lisp_Object value)
{
  CHECK_STRING (name);

  if (cmacs_bacon_shell == NULL)
    Fbacon_start ();

  if (NILP (value))
    {
      const gchar *val = bacon_shell_get_alias (cmacs_bacon_shell,
                                                SSDATA (name));
      return val ? build_string (val) : Qnil;
    }
  else
    {
      CHECK_STRING (value);
      bacon_shell_set_alias (cmacs_bacon_shell, SSDATA (name),
                             SSDATA (value));
      return value;
    }
}

DEFUN ("bacon-running-p", Fbacon_running_p, Sbacon_running_p, 0, 0, 0,
       doc: /* Return non-nil if the bacon shell is running. */)
  (void)
{
  return cmacs_bacon_shell != NULL ? Qt : Qnil;
}

/* ──────────────────────────────────────────────────────────────────── */
/* Socketpair IPC for forked bacon child                               */
/* ──────────────────────────────────────────────────────────────────── */

DEFUN ("bacon-ipc-start", Fbacon_ipc_start, Sbacon_ipc_start, 0, 0, 0,
       doc: /* Create a socketpair for CMacs ↔ bacon IPC.
Sets up the parent-side IPC handler on the CMacs GMainContext.
Returns the child-side fd number (an integer) which should be passed
to the bacon child process via the CMACS_IPC_FD environment variable.
The child fd has FD_CLOEXEC cleared so it survives exec.  */)
  (void)
{
  int fds[2];
  int flags;
  GMainContext *ctx;

  /* Destroy any previous IPC session, and the child fd of one whose
     child was never spawned. */
  if (cmacs_bacon_ipc != NULL)
    {
      cmacs_bacon_ipc_destroy (cmacs_bacon_ipc);
      cmacs_bacon_ipc = NULL;
    }
  cmacs_bacon_ipc_close_child_fd ();

  if (socketpair (AF_UNIX, SOCK_STREAM, 0, fds) < 0)
    xsignal1 (Qbacon_error,
              build_string ("Failed to create socketpair for bacon IPC"));

  /* Set FD_CLOEXEC on parent fd (fds[0]) so it stays private. */
  flags = fcntl (fds[0], F_GETFD);
  if (flags >= 0)
    fcntl (fds[0], F_SETFD, flags | FD_CLOEXEC);

  /* Clear FD_CLOEXEC on child fd (fds[1]) so it survives vterm's exec. */
  flags = fcntl (fds[1], F_GETFD);
  if (flags >= 0)
    fcntl (fds[1], F_SETFD, flags & ~FD_CLOEXEC);

  ctx = cmacs_glib_get_context ();
  if (ctx == NULL)
    {
      close (fds[0]);
      close (fds[1]);
      xsignal1 (Qbacon_error,
                build_string ("CMacs GLib context not initialized"));
    }

  cmacs_bacon_ipc = cmacs_bacon_ipc_new (fds[0], ctx);
  cmacs_bacon_ipc_child_fd = fds[1];

  return make_fixnum (fds[1]);
}

DEFUN ("bacon-ipc-release-child-fd", Fbacon_ipc_release_child_fd,
       Sbacon_ipc_release_child_fd, 0, 0, 0,
       doc: /* Close this process's copy of the bacon child's IPC fd.
Call once the child has been spawned and has inherited the descriptor
`bacon-ipc-start' returned.  Until then the parent must keep it open, or
there is nothing for the child to inherit; after that the parent's copy
only keeps the connection from ever reading as closed.  Returns t if a
descriptor was closed, nil if none was outstanding.  */)
  (void)
{
  if (cmacs_bacon_ipc_child_fd < 0)
    return Qnil;
  cmacs_bacon_ipc_close_child_fd ();
  return Qt;
}

DEFUN ("bacon-ipc-stop", Fbacon_ipc_stop, Sbacon_ipc_stop, 0, 0, 0,
       doc: /* Shut down the bacon IPC handler. */)
  (void)
{
  if (cmacs_bacon_ipc != NULL)
    {
      cmacs_bacon_ipc_destroy (cmacs_bacon_ipc);
      cmacs_bacon_ipc = NULL;
    }
  cmacs_bacon_ipc_close_child_fd ();
  return Qnil;
}

/* ──────────────────────────────────────────────────────────────────── */
/* cmacs --bacon: standalone shell mode (child side of fork)           */
/* ──────────────────────────────────────────────────────────────────── */

/* Called from main() in emacs.c when --bacon is detected.
   This replaces deps/bacon/src/main.c for the embedded case.

   Arguments after --bacon select a batch mode:

     emacs --bacon                 interactive shell (REPL) on a tty;
                                   with piped stdin, execute it quietly
     emacs --bacon -c CMD          execute one command, exit with status
     emacs --bacon SCRIPT          source a script file, then exit

   Never returns. */
_Noreturn void
cmacs_bacon_main (int argc, char **argv, int bacon_idx)
{
  BaconShell *shell;
  BaconModuleManager *mm;
  const gchar *batch_cmd = NULL;
  const gchar *batch_script = NULL;
  gboolean batch_stdin = FALSE;
  gint i, j;
  int first = bacon_idx + 1;
  int new_argc;
  char **new_argv;

  /* Batch modes: only arguments AFTER --bacon belong to bacon. */
  if (first < argc)
    {
      if (strcmp (argv[first], "-c") == 0)
        {
          if (first + 1 >= argc)
            {
              fprintf (stderr, "cmacs --bacon: -c requires CMD\n");
              exit (1);
            }
          batch_cmd = argv[first + 1];
        }
      else
        batch_script = argv[first];
    }
  else
    /* No arguments and stdin is a pipe: execute the piped input
       without the interactive banner/prompts. */
    batch_stdin = !isatty (STDIN_FILENO);

  /* Strip --bacon from argv. */
  new_argc = argc - 1;
  new_argv = g_new (char *, new_argc + 1);
  for (i = 0, j = 0; i < argc; i++)
    {
      if (i != bacon_idx)
        new_argv[j++] = argv[i];
    }
  new_argv[j] = NULL;

  /* Create the shell; batch modes are non-interactive. */
  shell = bacon_shell_new ((batch_cmd != NULL || batch_script != NULL
                            || batch_stdin)
                           ? BACON_FLAG_NONE
                           : BACON_FLAG_INTERACTIVE);
  if (shell == NULL)
    {
      fprintf (stderr, "cmacs --bacon: failed to create shell\n");
      exit (1);
    }

  /* Register all standard builtins (cd, echo, exit, etc.). */
  bacon_shell_register_default_builtins (shell);

  /* Load modules from standard bacon directories (starship, fzf, git,
     etc.) and from the CMacs-specific cmacsgi module directory. */
  mm = bacon_shell_get_module_manager (shell);
  cmacs_bacon_load_standard_modules (mm);
  bacon_module_manager_activate_all (mm);

  /* Dispatch module startup hooks so module-provided builtins
     (like cmacsgi) are available before RC files run. */
  if (mm != NULL)
    bacon_module_manager_dispatch_startup (mm, shell);

  /* Set up signals for interactive mode.  SIGTTIN/SIGTTOU must be
     ignored or the shell is stopped by SIGTTOU when it calls
     tcsetpgrp() to reclaim the terminal after a foreground child.
     Batch modes never touch the terminal, so leave signals alone. */
  if (batch_cmd == NULL && batch_script == NULL && !batch_stdin)
    {
      struct sigaction sa;
      memset (&sa, 0, sizeof (sa));
      sigemptyset (&sa.sa_mask);
      sa.sa_handler = SIG_IGN;
      sa.sa_flags = 0;
      sigaction (SIGTTIN, &sa, NULL);
      sigaction (SIGTTOU, &sa, NULL);
      sigaction (SIGTSTP, &sa, NULL);
      sigaction (SIGQUIT, &sa, NULL);
    }

  /* Source RC files. */
  {
    gchar *rc_path = g_build_filename (g_get_home_dir (), ".baconrc", NULL);
    if (g_file_test (rc_path, G_FILE_TEST_IS_REGULAR))
      bacon_shell_source_file (shell, rc_path, NULL);
    g_free (rc_path);
  }

  /* Batch: one command, exit with its status. */
  if (batch_cmd != NULL)
    {
      int status = bacon_shell_execute_line (shell, batch_cmd);
      bacon_shell_shutdown (shell);
      g_object_unref (shell);
      g_free (new_argv);
      exit (status < 0 ? 1 : status);
    }

  /* Batch: piped stdin -- execute its lines without banner/prompts.
     bacon_shell_execute_lines handles multi-line { } C blocks. */
  if (batch_stdin)
    {
      GString *all = g_string_new (NULL);
      gchar **lines;
      char buf[4096];
      size_t n;
      int status;

      while ((n = fread (buf, 1, sizeof buf, stdin)) > 0)
        g_string_append_len (all, buf, n);

      lines = g_strsplit (all->str, "\n", -1);
      bacon_shell_execute_lines (shell, lines);
      g_strfreev (lines);
      g_string_free (all, TRUE);
      status = bacon_shell_get_last_exit_code (shell);
      bacon_shell_shutdown (shell);
      g_object_unref (shell);
      g_free (new_argv);
      exit (status < 0 ? 1 : status);
    }

  /* Batch: source a script file, then exit. */
  if (batch_script != NULL)
    {
      GError *err = NULL;
      int status;

      if (bacon_shell_source_file (shell, batch_script, &err))
        status = bacon_shell_get_last_exit_code (shell);
      else
        {
          status = 1;
          fprintf (stderr, "cmacs --bacon: %s\n",
                   err != NULL ? err->message : "failed to source script");
          g_clear_error (&err);
        }
      bacon_shell_shutdown (shell);
      g_object_unref (shell);
      g_free (new_argv);
      exit (status < 0 ? 1 : status);
    }

  /* Run the shell REPL — this blocks until exit. */
  bacon_shell_run (shell);

  g_object_unref (shell);
  g_free (new_argv);
  exit (0);
}

/* ──────────────────────────────────────────────────────────────────── */
/* Init                                                                */
/* ──────────────────────────────────────────────────────────────────── */

void
syms_of_cmacs_bacon (void)
{
  DEFSYM (Qbacon_error, "bacon-error");

  Fput (Qbacon_error, Qerror_conditions,
        Fcons (Qbacon_error, Fcons (Qerror, Qnil)));
  Fput (Qbacon_error, Qerror_message,
        build_string ("Bacon shell error"));

  defsubr (&Sbacon_start);
  defsubr (&Sbacon_stop);
  defsubr (&Sbacon_eval);
  defsubr (&Sbacon_eval_c);
  defsubr (&Sbacon_complete);
  defsubr (&Sbacon_environment);
  defsubr (&Sbacon_source);
  defsubr (&Sbacon_alias);
  defsubr (&Sbacon_running_p);
  defsubr (&Sbacon_get_prompt);
  defsubr (&Sbacon_ipc_start);
  defsubr (&Sbacon_ipc_release_child_fd);
  defsubr (&Sbacon_ipc_stop);
}

#endif /* HAVE_CMACS_BACON */
