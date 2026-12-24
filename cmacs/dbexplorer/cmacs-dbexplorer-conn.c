/* cmacs-dbexplorer-conn.c --- database explorer model layer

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

/* Model half: this file sees orm-glib and glib, and must never include
   lisp.h.  See cmacs/dbexplorer/cmacs-dbexplorer.h for why.  */

#include <config.h>

#ifdef HAVE_CMACS_DBEXPLORER

#include "cmacs-dbexplorer.h"
#include "cmacs-glib-loop.h"

/* orm.h sets and clears the ORM_INSIDE guard itself, so it is the one
   orm-glib header a consumer includes. */
#include <orm.h>

#include <string.h>

/* ------------------------------------------------------------------ */
/* The connection                                                      */
/* ------------------------------------------------------------------ */

struct _CmacsDbxConn
{
  OrmEngine     *engine;
  OrmConnection *connection;
  OrmInspector  *inspector;      /* built on the first introspection */
  GCancellable  *cancellable;    /* cancels everything in flight at close */
  gchar         *url;            /* already redacted; the secret is not kept */
  gchar         *dialect;
  gint           tag;            /* the integer handle Lisp holds */
  gboolean       read_only;
  gint           tx_depth;       /* explicit transactions this layer opened */
  gint           batches;        /* edit batches being applied right now */
  gulong         state_handler;
};

static const CmacsDbxStreamSink *dbx_stream_sink;
static void (*dbx_state_sink) (int tag, const char *state);

void
cmacs_dbx_set_stream_sink (const CmacsDbxStreamSink *sink)
{
  dbx_stream_sink = sink;
}

const CmacsDbxStreamSink *
cmacs_dbx_stream_sink (void)
{
  return dbx_stream_sink;
}

void
cmacs_dbx_set_state_sink (void (*fn) (int tag, const char *state))
{
  dbx_state_sink = fn;
}

void
cmacs_dbx_emit_state (CmacsDbxConn *conn, const char *state)
{
  if (dbx_state_sink != NULL && conn != NULL && conn->tag >= 0)
    dbx_state_sink (conn->tag, state);
}

/* ------------------------------------------------------------------ */
/* Small conversions                                                   */
/* ------------------------------------------------------------------ */

const char *
cmacs_dbx_value_type_name (int value_type)
{
  switch ((OrmValueType) value_type)
    {
    case ORM_VALUE_INTEGER:  return "integer";
    case ORM_VALUE_FLOAT:    return "float";
    case ORM_VALUE_STRING:   return "string";
    case ORM_VALUE_BLOB:     return "blob";
    case ORM_VALUE_BOOLEAN:  return "boolean";
    case ORM_VALUE_DATETIME: return "datetime";
    case ORM_VALUE_NULL:
    default:                 return "unknown";
    }
}

static const char *
dbx_state_name (OrmConnectionState state)
{
  switch (state)
    {
    case ORM_CONNECTION_CONNECTING: return "connecting";
    case ORM_CONNECTION_IDLE:       return "open";
    case ORM_CONNECTION_BUSY:       return "busy";
    case ORM_CONNECTION_CLOSED:
    default:                        return "closed";
    }
}

void
cmacs_dbx_params_free (CmacsDbxParam *params, int n_params)
{
  int i;

  if (params == NULL)
    return;
  for (i = 0; i < n_params; i++)
    g_free (params[i].text);
  g_free (params);
}

void
cmacs_dbx_page_free (CmacsDbxPage *page)
{
  int row, col;

  if (page == NULL)
    return;

  if (page->cells != NULL)
    {
      for (row = 0; row < page->n_rows; row++)
        {
          if (page->cells[row] == NULL)
            continue;
          for (col = 0; col < page->n_columns; col++)
            g_free (page->cells[row][col]);
          g_free (page->cells[row]);
        }
      g_free (page->cells);
    }

  if (page->columns != NULL)
    {
      for (col = 0; col < page->n_columns; col++)
        {
          g_free (page->columns[col].name);
          g_free (page->columns[col].type_name);
        }
      g_free (page->columns);
    }

  g_free (page->blob_sizes);
  g_free (page);
}

static void
dbx_binding_array_free (CmacsDbxBinding *bindings, int n)
{
  int i;

  if (bindings == NULL)
    return;
  for (i = 0; i < n; i++)
    {
      g_free (bindings[i].name);
      g_free (bindings[i].value.text);
    }
  g_free (bindings);
}

void
cmacs_dbx_edit_ops_free (CmacsDbxEditOp *ops, int n_ops)
{
  int i;

  if (ops == NULL)
    return;
  for (i = 0; i < n_ops; i++)
    {
      g_free (ops[i].schema);
      g_free (ops[i].table);
      dbx_binding_array_free (ops[i].set, ops[i].n_set);
      dbx_binding_array_free (ops[i].where, ops[i].n_where);
    }
  g_free (ops);
}

/* ------------------------------------------------------------------ */
/* The read-only classifier                                            */
/* ------------------------------------------------------------------ */

/* The second line of defence.  The first is the database itself, put in
   a read-only state around every statement that has to be a read (see
   "Read-only enforcement" in cmacs-dbexplorer-query.c).  This half
   refuses early, with a message that says why, and covers what a
   read-only transaction does not: MySQL's INTO OUTFILE, and a statement
   hidden behind another one.

   It tokenizes the WHOLE text by the rules of the dialect that will run
   it, because the dialects disagree about where a string ends, and a
   scanner that thinks it is still inside a literal does not see the
   DELETE after it.  Anything it cannot tokenize with certainty makes the
   statement a write: a refused SELECT is a nuisance and a table is
   not.  */

typedef enum
{
  DBX_SQL_SQLITE   = 1 << 0,
  DBX_SQL_POSTGRES = 1 << 1,
  DBX_SQL_MYSQL    = 1 << 2,
  DBX_SQL_ANY      = DBX_SQL_SQLITE | DBX_SQL_POSTGRES | DBX_SQL_MYSQL
} DbxSqlDialect;

typedef enum
{
  DBX_TOK_END,          /* nothing left */
  DBX_TOK_WORD,         /* a bare word or number */
  DBX_TOK_QUOTED,       /* a string literal or a quoted identifier */
  DBX_TOK_PUNCT,        /* one byte of anything else */
  DBX_TOK_BAD           /* cannot be tokenized with certainty */
} DbxTokenType;

typedef struct
{
  DbxTokenType  type;
  const char   *start;
  gsize         len;
} DbxToken;

static DbxSqlDialect
dbx_sql_dialect (const char *name)
{
  if (name == NULL)
    return DBX_SQL_ANY;
  if (g_ascii_strncasecmp (name, "sqlite", 6) == 0)
    return DBX_SQL_SQLITE;
  if (g_ascii_strncasecmp (name, "postgres", 8) == 0)
    return DBX_SQL_POSTGRES;
  if (g_ascii_strncasecmp (name, "mysql", 5) == 0
      || g_ascii_strncasecmp (name, "mariadb", 7) == 0)
    return DBX_SQL_MYSQL;
  return DBX_SQL_ANY;
}

/* Non-ASCII bytes are identifier characters in all three dialects.  */
static gboolean
dbx_word_byte (char c)
{
  return g_ascii_isalnum (c) || c == '_' || ((guchar) c) >= 0x80;
}

/* Skip whitespace and comments from *P onwards.  FALSE when a comment is
   one this cannot be sure of: unterminated, or MySQL's executable kind,
   whose contents the server runs.  */
static gboolean
dbx_skip_blanks (const char **p, DbxSqlDialect dialect)
{
  const char *s = *p;

  for (;;)
    {
      while (*s != '\0' && g_ascii_isspace (*s))
        s++;

      /* MySQL wants a blank after the two dashes: `1--1' is arithmetic
         there, and calling it a comment would hide the rest of the
         line. */
      if ((s[0] == '-' && s[1] == '-'
           && (dialect != DBX_SQL_MYSQL
               || s[2] == '\0' || g_ascii_isspace (s[2])
               || g_ascii_iscntrl (s[2])))
          || (s[0] == '#' && dialect == DBX_SQL_MYSQL))
        {
          /* PostgreSQL also ends the line at a bare carriage return. */
          while (*s != '\0' && *s != '\n'
                 && !(*s == '\r' && dialect == DBX_SQL_POSTGRES))
            s++;
          continue;
        }

      if (s[0] == '/' && s[1] == '*')
        {
          int depth = 1;

          s += 2;
          if (dialect == DBX_SQL_MYSQL
              && (*s == '!' || ((*s == 'M' || *s == 'm') && s[1] == '!')))
            return FALSE;

          while (depth > 0)
            {
              if (*s == '\0')
                return FALSE;
              if (s[0] == '*' && s[1] == '/')
                {
                  depth--;
                  s += 2;
                }
              /* Only PostgreSQL nests them. */
              else if (dialect == DBX_SQL_POSTGRES
                       && s[0] == '/' && s[1] == '*')
                {
                  depth++;
                  s += 2;
                }
              else
                s++;
            }
          continue;
        }

      break;
    }

  *p = s;
  return TRUE;
}

/* Step over the quoted run that starts at *P and ends at CLOSE, where a
   doubled CLOSE stands for itself.

   ESCAPES says a backslash certainly escapes.  Without it a backslash
   right before the closing quote depends on a server setting
   (standard_conforming_strings, NO_BACKSLASH_ESCAPES), so BACKSLASH_BAD
   makes that a refusal rather than a guess.  */
static gboolean
dbx_skip_quoted (const char **p, char close, gboolean escapes,
                 gboolean backslash_bad)
{
  const char *s = *p + 1;

  for (; *s != '\0'; s++)
    {
      if (*s == '\\' && escapes)
        {
          if (s[1] == '\0')
            return FALSE;
          s++;
          continue;
        }
      if (*s == '\\' && backslash_bad && s[1] == close)
        return FALSE;
      if (*s == close)
        {
          if (s[1] != close)
            {
              *p = s + 1;
              return TRUE;
            }
          s++;
        }
    }

  return FALSE;
}

/* Step over a PostgreSQL dollar-quoted string at *P.  FALSE, with *P
   alone, when there is none; TRUE with *P NULL when it never ends.  */
static gboolean
dbx_skip_dollar_quoted (const char **p)
{
  const char *s = *p + 1;
  const char *close;
  g_autofree gchar *delimiter = NULL;

  if (g_ascii_isdigit (*s))
    return FALSE;
  while (dbx_word_byte (*s))
    s++;
  if (*s != '$')
    return FALSE;
  s++;

  delimiter = g_strndup (*p, (gsize) (s - *p));
  close = strstr (s, delimiter);
  *p = close != NULL ? close + strlen (delimiter) : NULL;
  return TRUE;
}

/* Read the next token of SQL at *P under exactly one DIALECT.  */
static DbxToken
dbx_next_token (const char **p, DbxSqlDialect dialect)
{
  DbxToken token = { DBX_TOK_BAD, NULL, 0 };
  const char *s;

  if (!dbx_skip_blanks (p, dialect))
    return token;

  s = token.start = *p;

  if (*s == '\0')
    {
      token.type = DBX_TOK_END;
      return token;
    }

  if (*s == '\'' || *s == '"' || (*s == '`' && dialect != DBX_SQL_POSTGRES))
    {
      if (!dbx_skip_quoted (&s, *s, FALSE,
                            dialect != DBX_SQL_SQLITE && *s != '`'))
        return token;
      token.type = DBX_TOK_QUOTED;
    }
  /* SQLite takes SQL Server's [name], and a quote inside one is an
     ordinary character.  Missing that is how "SELECT 1 AS [']; DELETE
     ... --']" reads as one statement. */
  else if (*s == '[' && dialect == DBX_SQL_SQLITE)
    {
      s = strchr (s, ']');
      if (s == NULL)
        return token;
      s++;
      token.type = DBX_TOK_QUOTED;
    }
  else if (*s == '$' && dialect == DBX_SQL_POSTGRES
           && dbx_skip_dollar_quoted (&s))
    {
      if (s == NULL)
        return token;
      token.type = DBX_TOK_QUOTED;
    }
  /* SQLite's $name(...) variable takes any bytes at all between the
     parens. */
  else if (dialect == DBX_SQL_SQLITE && strchr ("$@#:", *s) != NULL
           && dbx_word_byte (s[1]))
    {
      s++;
      while (dbx_word_byte (*s) || *s == '$' || *s == ':')
        s++;
      if (*s == '(')
        return token;
      token.type = DBX_TOK_PUNCT;
    }
  else if (dbx_word_byte (*s))
    {
      while (dbx_word_byte (*s) || *s == '$')
        s++;
      /* `1$a$' was a number and then a dollar quote until PostgreSQL 15,
         and is an error since. */
      if (dialect == DBX_SQL_POSTGRES && g_ascii_isdigit (*token.start)
          && memchr (token.start, '$', (gsize) (s - token.start)) != NULL)
        return token;
      if (dialect == DBX_SQL_POSTGRES && s - token.start == 1
          && (*token.start == 'e' || *token.start == 'E') && *s == '\'')
        {
          if (!dbx_skip_quoted (&s, '\'', TRUE, FALSE))
            return token;
          token.type = DBX_TOK_QUOTED;
        }
      else
        token.type = DBX_TOK_WORD;
    }
  else
    {
      s++;
      token.type = DBX_TOK_PUNCT;
    }

  token.len = (gsize) (s - token.start);
  *p = s;
  return token;
}

static gboolean
dbx_token_is (const DbxToken *token, const char *word)
{
  return token->type == DBX_TOK_WORD && strlen (word) == token->len
    && g_ascii_strncasecmp (token->start, word, token->len) == 0;
}

static gboolean
dbx_token_punct (const DbxToken *token, char c)
{
  return token->type == DBX_TOK_PUNCT && token->len == 1
    && *token->start == c;
}

/* Tokenize all of SQL, dropping one trailing semicolon.  NULL when any
   part of it cannot be tokenized, or when there is a second statement:
   the drivers' unparameterised path hands the text to sqlite3_exec and
   PQexec, which run every statement in it.  The array always ends with a
   DBX_TOK_END.  */
static GArray *
dbx_tokenize (const char *sql, DbxSqlDialect dialect)
{
  g_autoptr(GArray) tokens = g_array_new (FALSE, FALSE, sizeof (DbxToken));
  gboolean ended = FALSE;
  DbxToken token;

  do
    {
      token = dbx_next_token (&sql, dialect);
      if (token.type == DBX_TOK_BAD)
        return NULL;
      if (dbx_token_punct (&token, ';'))
        {
          ended = TRUE;
          continue;
        }
      if (ended && token.type != DBX_TOK_END)
        return NULL;
      g_array_append_val (tokens, token);
    }
  while (token.type != DBX_TOK_END);

  return g_steal_pointer (&tokens);
}

/* Step from the open paren at I to just past its match.  0 when there is
   none.  */
static guint
dbx_skip_parens (GArray *tokens, guint i)
{
  int depth = 0;

  for (; i < tokens->len; i++)
    {
      const DbxToken *token = &g_array_index (tokens, DbxToken, i);

      if (dbx_token_punct (token, '('))
        depth++;
      else if (dbx_token_punct (token, ')') && --depth == 0)
        return i + 1;
    }
  return 0;
}

/* Whether the WITH statement whose tokens after WITH start at I reads.

   A common table expression is a prefix: `WITH x AS (...) SELECT' reads
   and `WITH x AS (...) DELETE FROM y' writes, and the word after the
   last definition is what tells them apart.  A definition's own body can
   write too -- PostgreSQL executes `WITH t AS (DELETE FROM x RETURNING
   *) SELECT ...' -- so any of the DML words before the final SELECT is a
   write.  An unquoted column actually named `delete' costs a refused
   query.  */
static gboolean
dbx_with_is_read_only (GArray *tokens, guint i)
{
  static const char *const dml[] =
    { "INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", NULL };
  int depth = 0;
  gboolean after_paren = FALSE;

  for (; i < tokens->len; i++)
    {
      const DbxToken *token = &g_array_index (tokens, DbxToken, i);
      int k;

      if (token->type == DBX_TOK_END)
        return FALSE;

      for (k = 0; dml[k] != NULL; k++)
        if (dbx_token_is (token, dml[k]))
          return FALSE;

      if (dbx_token_punct (token, '('))
        depth++;
      else if (dbx_token_punct (token, ')'))
        {
          if (--depth < 0)
            return FALSE;
          after_paren = depth == 0;
          continue;
        }
      else if (depth == 0)
        {
          /* Only right after a definition's close paren is this the
             statement: `WITH values AS (...) DELETE' names a table
             expression `values'. */
          if (dbx_token_is (token, "SELECT") || dbx_token_is (token, "VALUES"))
            return after_paren;
          /* After a close paren: the AS that follows a column list, the
             comma before the next definition, or the statement. */
          if (after_paren && !dbx_token_is (token, "AS")
              && !dbx_token_punct (token, ','))
            return FALSE;
        }
      after_paren = FALSE;
    }

  return FALSE;
}

/* The pragmas that report rather than configure even though they take an
   argument.  SQLite spells "read this" and "set this" identically --
   `PRAGMA foreign_keys(1)' is a setter and `PRAGMA table_info(t)' is a
   query -- so an argument list on its own cannot be classified, and the
   introspection ones are named here rather than guessed at.  */
static const char *const dbx_read_only_pragmas[] =
{
  "collation_list", "compile_options", "database_list", "foreign_key_check",
  "foreign_key_list", "function_list", "index_info", "index_list",
  "index_xinfo", "integrity_check", "module_list", "pragma_list",
  "quick_check", "table_info", "table_list", "table_xinfo",
  NULL
};

/* The pragmas that do something without being given an argument.  */
static const char *const dbx_acting_pragmas[] =
{
  "incremental_vacuum", "optimize", "shrink_memory", "wal_checkpoint",
  NULL
};

/* Whether the PRAGMA whose tokens after PRAGMA start at I only reads.

   A bare `PRAGMA journal_mode' reports and `PRAGMA journal_mode = WAL'
   sets, so an `=' is decisive.  A parenthesised pragma is a read only
   when it is one of the introspection pragmas above.  Everything else --
   a trailing token this does not understand, a name it has not heard
   of -- is a write.  */
static gboolean
dbx_pragma_is_read_only (GArray *tokens, guint i)
{
  const DbxToken *name = &g_array_index (tokens, DbxToken, i);
  const DbxToken *next;
  gboolean argument;
  int k;

  /* A schema-qualified pragma (`PRAGMA main.journal_mode') is still the
     same pragma; step over the qualifier and judge the rest. */
  while (name->type == DBX_TOK_WORD
         && dbx_token_punct (&g_array_index (tokens, DbxToken, i + 1), '.'))
    {
      i += 2;
      name = &g_array_index (tokens, DbxToken, i);
    }
  if (name->type != DBX_TOK_WORD)
    return FALSE;

  next = &g_array_index (tokens, DbxToken, i + 1);
  argument = dbx_token_punct (next, '(');
  if (!argument && next->type != DBX_TOK_END)
    return FALSE;

  if (!argument)
    {
      for (k = 0; dbx_acting_pragmas[k] != NULL; k++)
        if (dbx_token_is (name, dbx_acting_pragmas[k]))
          return FALSE;
      return TRUE;
    }

  for (k = 0; dbx_read_only_pragmas[k] != NULL; k++)
    if (dbx_token_is (name, dbx_read_only_pragmas[k]))
      return TRUE;
  return FALSE;
}

/* EXPLAIN is only as read-only as the statement under it: on PostgreSQL,
   EXPLAIN ANALYZE DELETE *runs* the DELETE.  Step over the options --
   bare keywords, the parenthesised (ANALYZE, BUFFERS) form, MySQL's
   FORMAT=json -- to the statement.  */
static guint
dbx_skip_explain_options (GArray *tokens, guint i)
{
  for (;;)
    {
      const DbxToken *token = &g_array_index (tokens, DbxToken, i);

      if (dbx_token_punct (token, '('))
        {
          i = dbx_skip_parens (tokens, i);
          if (i == 0)
            return tokens->len - 1;
        }
      else if (dbx_token_is (token, "ANALYZE")
               || dbx_token_is (token, "VERBOSE")
               || dbx_token_is (token, "QUERY")
               || dbx_token_is (token, "PLAN"))
        i++;
      else if (dbx_token_is (token, "FORMAT")
               && dbx_token_punct (&g_array_index (tokens, DbxToken, i + 1),
                                   '=')
               && i + 3 < tokens->len)
        i += 3;
      else
        return i;
    }
}

static gboolean
dbx_sql_reads (const char *sql, DbxSqlDialect dialect)
{
  g_autoptr(GArray) tokens = dbx_tokenize (sql, dialect);
  const DbxToken *first;
  guint i = 0;
  guint k;

  if (tokens == NULL)
    return FALSE;

  first = &g_array_index (tokens, DbxToken, 0);
  while (dbx_token_is (first, "EXPLAIN"))
    {
      i = dbx_skip_explain_options (tokens, i + 1);
      first = &g_array_index (tokens, DbxToken, i);
    }

  if (dbx_token_is (first, "PRAGMA"))
    return dbx_pragma_is_read_only (tokens, i + 1);

  /* The allowlist.  Everything not on it is a write, which is the only
     ordering that is safe as the SQL dialects grow new statements: a new
     keyword nobody here has heard of is refused rather than waved
     through. */
  if (!(dbx_token_is (first, "SELECT") || dbx_token_is (first, "VALUES")
        || dbx_token_is (first, "SHOW") || dbx_token_is (first, "WITH")))
    return FALSE;

  /* SELECT ... INTO creates a table on PostgreSQL and writes a file on
     MySQL.  The word is reserved in all three, so nothing else is spelled
     this way outside quotes. */
  for (k = i; k < tokens->len; k++)
    if (dbx_token_is (&g_array_index (tokens, DbxToken, k), "INTO"))
      return FALSE;

  if (dbx_token_is (first, "WITH"))
    return dbx_with_is_read_only (tokens, i + 1);

  return TRUE;
}

int
cmacs_dbx_sql_is_read_only (const char *sql, const char *dialect)
{
  static const DbxSqlDialect each[] =
    { DBX_SQL_SQLITE, DBX_SQL_POSTGRES, DBX_SQL_MYSQL };
  DbxSqlDialect which = dbx_sql_dialect (dialect);
  gsize i;

  if (sql == NULL)
    return 0;

  /* A backend this has never heard of: it must read as a read by
     everybody's rules. */
  for (i = 0; i < G_N_ELEMENTS (each); i++)
    if ((which & each[i]) != 0 && !dbx_sql_reads (sql, each[i]))
      return 0;
  return 1;
}

/* What running SQL does to the connection's transaction: 1 when it
   leaves one open, 0 when it ends one, -1 when it does neither.

   A person can type BEGIN into the workbench, and wrapping an agent's
   read in a transaction of its own would then end theirs.  Text this
   cannot tokenize is judged by the words it could read, and a BEGIN
   anywhere counts: thinking a transaction is open when it is not costs
   an unnecessary savepoint.  */
int
cmacs_dbx_sql_transaction_effect (const char *sql, const char *dialect)
{
  DbxSqlDialect which = dbx_sql_dialect (dialect);
  gboolean leading = TRUE;
  int effect = -1;
  DbxToken token;

  if (sql == NULL)
    return -1;
  if (which == DBX_SQL_ANY)
    which = DBX_SQL_POSTGRES;

  for (;;)
    {
      token = dbx_next_token (&sql, which);
      if (token.type == DBX_TOK_BAD || token.type == DBX_TOK_END)
        return effect;
      if (dbx_token_punct (&token, ';'))
        {
          leading = TRUE;
          continue;
        }
      if (leading)
        {
          if (dbx_token_is (&token, "BEGIN") || dbx_token_is (&token, "START")
              || dbx_token_is (&token, "SAVEPOINT"))
            effect = 1;
          else if (dbx_token_is (&token, "COMMIT")
                   || dbx_token_is (&token, "END")
                   || dbx_token_is (&token, "ABORT"))
            effect = 0;
          else if (dbx_token_is (&token, "ROLLBACK"))
            {
              const char *peek = sql;
              DbxToken next = dbx_next_token (&peek, which);

              if (dbx_token_is (&next, "WORK")
                  || dbx_token_is (&next, "TRANSACTION"))
                next = dbx_next_token (&peek, which);
              /* ROLLBACK TO a savepoint leaves the transaction open. */
              if (!dbx_token_is (&next, "TO"))
                effect = 0;
            }
        }
      /* MySQL without autocommit always has a transaction open. */
      if (which == DBX_SQL_MYSQL && dbx_token_is (&token, "AUTOCOMMIT"))
        effect = 1;
      leading = FALSE;
    }
}

/* ------------------------------------------------------------------ */
/* URLs                                                                */
/* ------------------------------------------------------------------ */

char *
cmacs_dbx_redact_url (const char *url)
{
  const char *scheme_end;
  const char *authority;
  const char *at;
  const char *colon;

  if (url == NULL)
    return NULL;

  scheme_end = strstr (url, "://");
  if (scheme_end == NULL)
    return g_strdup (url);

  authority = scheme_end + 3;

  /* The last `@' before the first `/' of the path ends the userinfo; a
     password is allowed to contain one, and taking the first would leave
     half of it on screen. */
  {
    const char *path = strchr (authority, '/');
    const char *scan = authority;

    at = NULL;
    for (; *scan != '\0' && (path == NULL || scan < path); scan++)
      if (*scan == '@')
        at = scan;
  }

  if (at == NULL)
    return g_strdup (url);

  colon = memchr (authority, ':', (gsize) (at - authority));
  if (colon == NULL)
    return g_strdup (url);

  return g_strdup_printf ("%.*s***%s",
                          (int) (colon - url) + 1, url, at);
}

/* ------------------------------------------------------------------ */
/* Opening                                                             */
/* ------------------------------------------------------------------ */

typedef struct
{
  CmacsDbxConn      *conn;
  CmacsDbxConnectCb  cb;
  guint64            token;
} CmacsDbxConnectJob;

static void
dbx_on_state_changed (OrmConnection *connection, guint old_state,
                      guint new_state, gpointer user_data)
{
  CmacsDbxConn *conn = user_data;

  (void) connection;
  (void) old_state;
  cmacs_dbx_emit_state (conn, dbx_state_name ((OrmConnectionState) new_state));
}

static void
dbx_conn_free (CmacsDbxConn *conn)
{
  if (conn == NULL)
    return;

  if (conn->connection != NULL && conn->state_handler != 0)
    g_signal_handler_disconnect (conn->connection, conn->state_handler);
  g_clear_object (&conn->inspector);
  g_clear_object (&conn->connection);
  g_clear_object (&conn->engine);
  g_clear_object (&conn->cancellable);
  g_free (conn->url);
  g_free (conn->dialect);
  g_free (conn);
}

/* Have SQLite itself refuse writes on CONN, or allow them again.  This
   holds whatever the classifier made of a statement.  The other backends
   have no per-session switch a SELECT cannot turn off again, so there
   every statement of a read-only connection runs in a read-only
   transaction instead; see cmacs-dbexplorer-query.c.  */
static void
dbx_conn_apply_read_only (CmacsDbxConn *conn)
{
  GMainContext *context;

  if (conn->connection == NULL
      || dbx_sql_dialect (conn->dialect) != DBX_SQL_SQLITE)
    return;

  context = cmacs_glib_get_context ();
  if (context != NULL)
    g_main_context_push_thread_default (context);
  /* Queued ahead of anything issued after this returns, because a
     connection runs its statements in order.  No callback: a pragma that
     sets a flag cannot fail on an open database. */
  orm_connection_execute_async (conn->connection,
                                conn->read_only ? "PRAGMA query_only = ON"
                                : "PRAGMA query_only = OFF",
                                NULL, NULL, NULL, NULL);
  if (context != NULL)
    g_main_context_pop_thread_default (context);
}

static void
dbx_on_connected (GObject *source, GAsyncResult *result, gpointer user_data)
{
  CmacsDbxConnectJob *job = user_data;
  CmacsDbxConn *conn = job->conn;
  GError *err = NULL;
  OrmConnection *connection;

  connection = orm_engine_connect_finish (ORM_ENGINE (source), result, &err);
  if (connection == NULL)
    {
      job->cb (job->token, NULL, NULL,
               err && err->message ? err->message : "cannot open the database");
      g_clear_error (&err);
      dbx_conn_free (conn);
      g_free (job);
      return;
    }

  conn->connection = connection;
  conn->state_handler =
    g_signal_connect (connection, "state-changed",
                      G_CALLBACK (dbx_on_state_changed), conn);

  if (conn->read_only)
    dbx_conn_apply_read_only (conn);

  job->cb (job->token, conn, conn->dialect, NULL);
  g_free (job);
}

void
cmacs_dbx_connect_async (const char *url, int read_only,
                         CmacsDbxConnectCb cb, guint64 token)
{
  CmacsDbxConn *conn;
  CmacsDbxConnectJob *job;
  OrmEngine *engine;
  GError *err = NULL;
  GMainContext *context;

  if (cb == NULL)
    return;

  if (url == NULL || *url == '\0')
    {
      cb (token, NULL, NULL, "no database URL");
      return;
    }

  /* Building the engine parses the URL and resolves the driver, which is
     bounded work with no I/O in it; only the handshake is worth being
     asynchronous about, and that is what connect_async covers. */
  engine = orm_engine_new (url, &err);
  if (engine == NULL)
    {
      cb (token, NULL, NULL,
          err && err->message ? err->message : "cannot use that database URL");
      g_clear_error (&err);
      return;
    }

  conn = g_new0 (CmacsDbxConn, 1);
  conn->engine = engine;
  conn->cancellable = g_cancellable_new ();
  conn->url = cmacs_dbx_redact_url (url);
  conn->dialect = g_strdup (orm_dialect_get_name (orm_engine_get_dialect (engine)));
  conn->read_only = read_only ? TRUE : FALSE;
  conn->tag = -1;

  job = g_new0 (CmacsDbxConnectJob, 1);
  job->conn = conn;
  job->cb = cb;
  job->token = token;

  /* The connection adopts whatever context is thread-default when it is
     asked for, and every GTask it later creates completes on the same
     one.  cmacs's GMainContext is a private context driven from Emacs's
     pselect, NOT the global default -- so without this push the replies
     would attach to a context nothing iterates in a batch Emacs and the
     callbacks would simply never arrive.  The push is around one
     non-reentrant call, which is what keeps it clear of the reentrancy
     that made cmacs-glib-loop stop holding it across dispatch. */
  context = cmacs_glib_get_context ();
  if (context != NULL)
    g_main_context_push_thread_default (context);
  orm_engine_connect_async (engine, conn->cancellable, dbx_on_connected, job);
  if (context != NULL)
    g_main_context_pop_thread_default (context);
}

/* Closing releases the database, not the handle object.

   The object becomes a tombstone: its orm-glib half is dropped, its own
   fields stay.  That is deliberate, and it is the only thing that makes
   closing safe.  A close cancels what is in flight, but a cancelled
   asynchronous operation still completes -- later, from the main loop,
   with a pointer to this object in its closure -- and there is no moment
   at which every one of them is known to have done so.  Freeing here
   would hand those completions a dangling pointer; leaving the shell
   behind makes them find a closed connection instead, which every path
   already knows how to report.  The cost is a few dozen bytes per
   connection ever opened, against a class of crash that only shows up
   under load.  */
void
cmacs_dbx_conn_close (CmacsDbxConn *conn)
{
  if (conn == NULL || conn->connection == NULL)
    return;

  /* A stream holds its connection busy until it is drained, so closing
     one out from under a half-read result would block here rather than
     return.  Cancel first, then close. */
  cmacs_dbx_cancel_streams_for (conn);
  g_cancellable_cancel (conn->cancellable);

  if (conn->state_handler != 0)
    {
      g_signal_handler_disconnect (conn->connection, conn->state_handler);
      conn->state_handler = 0;
    }

  orm_connection_close (conn->connection);
  g_clear_object (&conn->inspector);
  g_clear_object (&conn->connection);
  g_clear_object (&conn->engine);
  conn->tx_depth = 0;

  /* Reported before the tag is dropped, so this last event still names
     the handle Lisp was holding; afterwards the object emits nothing,
     which is what stops a completion arriving late from announcing a
     state change on a handle that has since been reissued. */
  cmacs_dbx_emit_state (conn, "closed");
  conn->tag = -1;
}

/* ------------------------------------------------------------------ */
/* Accessors                                                           */
/* ------------------------------------------------------------------ */

const char *
cmacs_dbx_conn_dialect (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->dialect : NULL;
}

const char *
cmacs_dbx_conn_url (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->url : NULL;
}

const char *
cmacs_dbx_conn_state (CmacsDbxConn *conn)
{
  if (conn == NULL || conn->connection == NULL)
    return "closed";
  return dbx_state_name (orm_connection_get_state (conn->connection));
}

int
cmacs_dbx_conn_read_only (CmacsDbxConn *conn)
{
  return (conn != NULL && conn->read_only) ? 1 : 0;
}

void
cmacs_dbx_conn_set_read_only (CmacsDbxConn *conn, int flag)
{
  gboolean read_only = flag ? TRUE : FALSE;

  if (conn == NULL || conn->read_only == read_only)
    return;
  conn->read_only = read_only;
  dbx_conn_apply_read_only (conn);
}

int
cmacs_dbx_conn_tx_depth (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->tx_depth : 0;
}

void
cmacs_dbx_conn_set_tx_depth (CmacsDbxConn *conn, int depth)
{
  if (conn != NULL)
    conn->tx_depth = depth < 0 ? 0 : depth;
}

void
cmacs_dbx_conn_adjust_batches (CmacsDbxConn *conn, int delta)
{
  if (conn != NULL)
    conn->batches = MAX (0, conn->batches + delta);
}

int
cmacs_dbx_conn_batches (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->batches : 0;
}

int
cmacs_dbx_conn_tag (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->tag : -1;
}

void
cmacs_dbx_conn_set_tag (CmacsDbxConn *conn, int tag)
{
  if (conn != NULL)
    conn->tag = tag;
}

void *
cmacs_dbx_conn_orm (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->connection : NULL;
}

void *
cmacs_dbx_conn_cancellable (CmacsDbxConn *conn)
{
  return conn != NULL ? conn->cancellable : NULL;
}

void *
cmacs_dbx_conn_inspector (CmacsDbxConn *conn, char **error)
{
  GError *err = NULL;

  if (error != NULL)
    *error = NULL;
  if (conn == NULL || conn->connection == NULL)
    {
      if (error != NULL)
        *error = g_strdup ("the connection is closed");
      return NULL;
    }

  /* Built once and kept: an inspector owns no state beyond its
     connection, and rebuilding it per expansion of a tree node would run
     the backend's capability probe every time. */
  if (conn->inspector == NULL)
    {
      conn->inspector = orm_inspector_new (conn->connection, &err);
      if (conn->inspector == NULL && error != NULL)
        *error = g_strdup (err && err->message
                           ? err->message
                           : "this backend cannot be introspected");
      g_clear_error (&err);
    }

  return conn->inspector;
}

char *
cmacs_dbx_quote_identifier (CmacsDbxConn *conn, const char *name)
{
  OrmDialect *dialect;

  if (name == NULL)
    name = "";

  /* The dialect doubles the quote character it uses, so a name carrying
     one comes back quoted rather than escaping into the statement.  That
     is the whole reason identifiers go through here and never through a
     printf. */
  if (conn != NULL && conn->engine != NULL)
    {
      dialect = orm_engine_get_dialect (conn->engine);
      if (dialect != NULL)
        return orm_dialect_quote_identifier (dialect, name);
    }

  /* No engine to ask -- fall back on SQL's own double quoting, with any
     embedded quote doubled, which is what every dialect here does for
     the standard form. */
  {
    g_auto(GStrv) parts = g_strsplit (name, "\"", -1);
    g_autofree gchar *inner = g_strjoinv ("\"\"", parts);

    return g_strdup_printf ("\"%s\"", inner);
  }
}

#endif /* HAVE_CMACS_DBEXPLORER */
