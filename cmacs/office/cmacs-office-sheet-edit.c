/* cmacs-office-sheet-edit.c --- writing one cell back into a sheet.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * The write half of the spreadsheet model.  See cmacs-office-sheet.h
 * for why the edit is surgical rather than a regeneration.
 *
 * The hard part is not writing the value; it is FINDING the cell.
 * Neither format stores a dense grid:
 *
 *   OOXML  rows and cells are sparse and carry their own addresses, so
 *          a missing one has to be inserted in the right position for
 *          the file to stay ordered.
 *
 *   ODF    rows and cells are RUN-LENGTH ENCODED.  One <table-cell>
 *          with number-columns-repeated="500" is five hundred cells,
 *          and editing the third of them means splitting that run into
 *          three -- two before, the edited one, the rest after.  Get
 *          this wrong and every column to the right shifts.
 *
 * Only the sheet's own part is touched -- except that an .xlsx with
 * formulas is also marked to be recalculated, see
 * xlsx_recalculate_on_load. */

#include <config.h>

#ifdef HAVE_CMACS_OFFICE

#include "cmacs-office-sheet.h"
#include "cmacs-office-extract.h"
#include "cmacs-office-xml.h"

#include <libxml/parser.h>
#include <math.h>
#include <string.h>

#define NS_S \
  "http://schemas.openxmlformats.org/spreadsheetml/2006/main"
#define NS_ODF_OFFICE "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
#define NS_ODF_TABLE  "urn:oasis:names:tc:opendocument:xmlns:table:1.0"
#define NS_ODF_TEXT   "urn:oasis:names:tc:opendocument:xmlns:text:1.0"

/* ------------------------------------------------------------------ */
/* Shared                                                              */
/* ------------------------------------------------------------------ */

/* Does TEXT look like a number to a spreadsheet?  This decides whether
   the value is stored as a number or as text, which is the difference
   between a cell that sums and one that does not.

   Only a plain decimal number counts.  strtod also takes "nan", "inf"
   and hexadecimal, which neither file format allows as a number: a
   spreadsheet program refuses the file, or reads something else. */
static gboolean
looks_numeric (const gchar *text)
{
  const gchar *p = text;
  gboolean digits = FALSE;

  if (p == NULL)
    return FALSE;

  if (*p == '+' || *p == '-')
    p++;
  for (; g_ascii_isdigit (*p); p++)
    digits = TRUE;
  if (*p == '.')
    for (p++; g_ascii_isdigit (*p); p++)
      digits = TRUE;
  if (!digits)
    return FALSE;

  if (*p == 'e' || *p == 'E')
    {
      p++;
      if (*p == '+' || *p == '-')
        p++;
      if (!g_ascii_isdigit (*p))
        return FALSE;
      while (g_ascii_isdigit (*p))
        p++;
    }

  return *p == '\0' && isfinite (g_ascii_strtod (text, NULL));
}

/* Re-serialise DOC and queue it as PART's new content.  Nothing is
   written to the file here -- the zip layer holds it until save, which
   is what keeps every untouched part byte-identical. */
static gboolean
queue_doc (CmacsOfficePackage *pkg, const gchar *part, xmlDoc *doc,
           GError **error)
{
  xmlChar *buf = NULL;
  int len = 0;
  gboolean ok;

  /* Format 0: no gratuitous re-indenting.  Whitespace is significant
     in these parts, and reflowing them would turn a one-cell edit into
     a whole-part rewrite in any diff. */
  xmlDocDumpFormatMemoryEnc (doc, &buf, &len, "UTF-8", 0);
  if (buf == NULL || len <= 0)
    {
      if (buf != NULL)
        xmlFree (buf);
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_WRITE,
                   "could not serialise %s", part);
      return FALSE;
    }

  ok = cmacs_office_zip_set_part (cmacs_office_package_zip (pkg), part,
                                  (const guint8 *) buf, (gsize) len, error);
  xmlFree (buf);
  return ok;
}

static xmlDoc *
load_part (CmacsOfficePackage *pkg, const gchar *part, GError **error)
{
  CmacsOfficeZip *zip = cmacs_office_package_zip (pkg);
  guint64 size = 0;
  guint8 *bytes;
  gsize len = 0;
  xmlDoc *doc;

  if (cmacs_office_zip_part_size (zip, part, &size, NULL)
      && size > CMACS_OFFICE_SHEET_MAX_DOM)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR,
                   CMACS_OFFICE_ZIP_ERROR_TOO_LARGE,
                   "%s is %" G_GUINT64_FORMAT " bytes; editing needs the part "
                   "in memory and the limit is %" G_GUINT64_FORMAT,
                   part, size, CMACS_OFFICE_SHEET_MAX_DOM);
      return NULL;
    }

  bytes = cmacs_office_zip_read_part (zip, part, &len, error);
  if (bytes == NULL)
    return NULL;

  doc = cmacs_office_xml_parse (bytes, len, part, error);
  g_free (bytes);
  return doc;
}

/* ------------------------------------------------------------------ */
/* OOXML                                                               */
/* ------------------------------------------------------------------ */

/* Find <row r="ROW">, creating it in address order if absent. */
static xmlNode *
xlsx_row (xmlNode *data, gint row)
{
  xmlNode *n, *prev = NULL, *fresh;
  gint have = 0;
  gchar num[32];

  for (n = cmacs_office_xml_first (data, "row", NS_S);
       n != NULL;
       n = cmacs_office_xml_next (n, "row", NS_S))
    {
      gchar *r = cmacs_office_xml_attr (n, "r");

      /* The number is optional: a row without one follows the last. */
      have = (r != NULL && *r != '\0')
        ? (gint) g_ascii_strtoll (r, NULL, 10) : have + 1;
      g_free (r);
      if (have == row)
        return n;
      if (have > row)
        break;                  /* insert before this one */
      prev = n;
    }

  fresh = xmlNewNode (data->ns, (const xmlChar *) "row");
  g_snprintf (num, sizeof num, "%d", row);
  xmlSetProp (fresh, (const xmlChar *) "r", (const xmlChar *) num);

  if (prev != NULL)
    xmlAddNextSibling (prev, fresh);
  else if (n != NULL)
    xmlAddPrevSibling (n, fresh);
  else
    xmlAddChild (data, fresh);

  return fresh;
}

/* Find <c r="REF">, creating it in column order if absent. */
static xmlNode *
xlsx_cell (xmlNode *row, gint col, const gchar *ref)
{
  xmlNode *n, *prev = NULL, *fresh;
  gint have = 0;

  for (n = cmacs_office_xml_first (row, "c", NS_S);
       n != NULL;
       n = cmacs_office_xml_next (n, "c", NS_S))
    {
      gchar *r = cmacs_office_xml_attr (n, "r");
      gint have_col = 0;

      /* So is a cell's address: one without it is the next column.  The
         reader counts the same way. */
      if (r != NULL && cmacs_office_sheet_parse (r, NULL, &have_col))
        have = have_col;
      else
        have++;
      g_free (r);

      if (have == col)
        return n;
      if (have > col)
        break;
      prev = n;
    }

  fresh = xmlNewNode (row->ns, (const xmlChar *) "c");
  xmlSetProp (fresh, (const xmlChar *) "r", (const xmlChar *) ref);

  if (prev != NULL)
    xmlAddNextSibling (prev, fresh);
  else if (n != NULL)
    xmlAddPrevSibling (n, fresh);
  else
    xmlAddChild (row, fresh);

  return fresh;
}

static void
xlsx_clear_value (xmlNode *cell)
{
  const gchar *const kill[] = { "v", "f", "is", NULL };
  guint i;

  for (i = 0; kill[i] != NULL; i++)
    {
      xmlNode *n = cmacs_office_xml_child (cell, kill[i], NS_S);

      while (n != NULL)
        {
          xmlNode *next = cmacs_office_xml_next (n, kill[i], NS_S);

          xmlUnlinkNode (n);
          xmlFreeNode (n);
          n = next;
        }
    }
  xmlUnsetProp (cell, (const xmlChar *) "t");
}

/* The size of an .xlsx sheet. */
#define SHEET_COLS 16384
#define SHEET_ROWS 1048576

/* Can C be part of a name in a formula? */
static gboolean
formula_name_char (gchar c)
{
  return g_ascii_isalnum (c) || c == '_' || c == '.' || c == '\\'
    || (guchar) c >= 0x80;
}

/* Read one half of a reference at P: `$'? letters, `$'? digits, where
   either part may be missing (A:A and 1:1 are whole columns and rows).
   Returns the first character after it, or NULL if P holds neither. */
static const gchar *
formula_ref (const gchar *p, gboolean *abs_col, gint *col,
             gboolean *abs_row, gint *row)
{
  const gchar *start = p, *q;
  gboolean dollar;

  *abs_col = *abs_row = FALSE;
  *col = *row = 0;

  dollar = (*p == '$');
  for (q = p + dollar; g_ascii_isalpha (*q) && q - p - dollar < 3; q++)
    *col = *col * 26 + (g_ascii_toupper (*q) - 'A' + 1);
  if (q > p + dollar)
    {
      *abs_col = dollar;
      p = q;
    }

  dollar = (*p == '$');
  for (q = p + dollar; g_ascii_isdigit (*q) && q - p - dollar < 7; q++)
    *row = *row * 10 + (*q - '0');
  if (q > p + dollar)
    {
      *abs_row = dollar;
      p = q;
    }

  return p == start ? NULL : p;
}

static void
formula_put_ref (GString *out, gboolean abs_col, gint col,
                 gboolean abs_row, gint row)
{
  if (col > 0)
    {
      gchar *ref = cmacs_office_sheet_ref (1, col);

      if (abs_col)
        g_string_append_c (out, '$');
      g_string_append_len (out, ref, (gssize) strlen (ref) - 1);
      g_free (ref);
    }
  if (row > 0)
    {
      if (abs_row)
        g_string_append_c (out, '$');
      g_string_append_printf (out, "%d", row);
    }
}

/* Move a reference by D cells.  Past the edge of the sheet it comes in
   again at the other side, as it does for a shared formula. */
static gint
formula_shift (gint at, gint d, gint max)
{
  gint n = (at - 1 + d) % max;

  return (n < 0 ? n + max : n) + 1;
}

/* FORMULA as it reads DROW rows down and DCOL columns right of the cell
   it was written for: relative references move, absolute ones, names,
   functions, strings and sheet names do not.  Transfer full. */
static gchar *
formula_translate (const gchar *formula, gint drow, gint dcol)
{
  GString *out = g_string_new (NULL);
  const gchar *p = formula;

  while (*p != '\0')
    {
      const gchar *end;

      /* A string, or a quoted sheet name.  A doubled quote inside reads
         as the end of one and the start of the next, which copies the
         same. */
      if (*p == '"' || *p == '\'')
        {
          end = strchr (p + 1, *p);
          end = end != NULL ? end + 1 : p + strlen (p);
        }
      /* [Column] of a table, or [1] of another workbook. */
      else if (*p == '[')
        {
          gint depth = 0;

          for (end = p; *end != '\0'; end++)
            if (*end == '[')
              depth++;
            else if (*end == ']' && --depth == 0)
              {
                end++;
                break;
              }
        }
      else if (*p == '$' || formula_name_char (*p))
        {
          gboolean ac, ar, ac2 = FALSE, ar2 = FALSE;
          gint col, row, col2 = 0, row2 = 0;
          const gchar *q = formula_ref (p, &ac, &col, &ar, &row);
          const gchar *colon = NULL;
          gboolean ref;

          /* Whole columns and rows only exist as ranges. */
          if (q != NULL && *q == ':' && (col == 0 || row == 0))
            {
              colon = q;
              q = formula_ref (q + 1, &ac2, &col2, &ar2, &row2);
              if (q != NULL
                  && ((col == 0) != (col2 == 0) || (row == 0) != (row2 == 0)))
                q = NULL;
            }
          /* What is past the last column or row is a name: XYZ123. */
          ref = (q != NULL && MAX (col, col2) <= SHEET_COLS
                 && MAX (row, row2) <= SHEET_ROWS
                 && *q != '(' && *q != '!' && *q != '$'
                 && !formula_name_char (*q)
                 && (colon != NULL || (col > 0 && row > 0)));

          if (ref)
            {
              if (col > 0 && !ac)
                col = formula_shift (col, dcol, SHEET_COLS);
              if (row > 0 && !ar)
                row = formula_shift (row, drow, SHEET_ROWS);
              formula_put_ref (out, ac, col, ar, row);
              if (colon != NULL)
                {
                  if (col2 > 0 && !ac2)
                    col2 = formula_shift (col2, dcol, SHEET_COLS);
                  if (row2 > 0 && !ar2)
                    row2 = formula_shift (row2, drow, SHEET_ROWS);
                  g_string_append_c (out, ':');
                  formula_put_ref (out, ac2, col2, ar2, row2);
                }
              p = q;
              continue;
            }

          for (end = p + 1; *end == '$' || formula_name_char (*end); end++)
            ;
        }
      else
        end = p + 1;

      g_string_append_len (out, p, end - p);
      p = end;
    }

  return g_string_free (out, FALSE);
}

/* CELL, at ROW and COL, is about to lose its formula.  If that is the one
   a group of cells shares -- only the first of them has it written out;
   the others name the group -- write it into each of the others first,
   as it reads there.  Without it they have no formula at all. */
static void
xlsx_unshare_formula (xmlNode *data, xmlNode *cell, gint row, gint col)
{
  xmlNode *f = cmacs_office_xml_child (cell, "f", NS_S);
  gchar *type = cmacs_office_xml_attr (f, "t");
  gchar *si = cmacs_office_xml_attr (f, "si");
  gchar *master = cmacs_office_xml_text (f);
  xmlNode *r, *c;
  gint at_row = 0;

  if (g_strcmp0 (type, "shared") == 0 && si != NULL && *master != '\0')
    for (r = cmacs_office_xml_first (data, "row", NS_S);
         r != NULL;
         r = cmacs_office_xml_next (r, "row", NS_S))
      {
        gchar *num = cmacs_office_xml_attr (r, "r");
        gint at_col = 0;

        at_row = (num != NULL && *num != '\0')
          ? (gint) g_ascii_strtoll (num, NULL, 10) : at_row + 1;
        g_free (num);

        for (c = cmacs_office_xml_first (r, "c", NS_S);
             c != NULL;
             c = cmacs_office_xml_next (c, "c", NS_S))
          {
            xmlNode *g = cmacs_office_xml_child (c, "f", NS_S);
            gchar *ref = cmacs_office_xml_attr (c, "r");
            gchar *g_type, *g_si;

            if (ref == NULL
                || !cmacs_office_sheet_parse (ref, NULL, &at_col))
              at_col++;
            g_free (ref);
            if (g == NULL || g == f)
              continue;

            g_type = cmacs_office_xml_attr (g, "t");
            g_si = cmacs_office_xml_attr (g, "si");
            if (g_strcmp0 (g_type, "shared") == 0 && g_strcmp0 (g_si, si) == 0)
              {
                gchar *own = cmacs_office_xml_text (g);

                /* One that is written out as well keeps its own. */
                if (*own == '\0')
                  {
                    gchar *text = formula_translate (master, at_row - row,
                                                     at_col - col);

                    xmlNodeAddContent (g, (const xmlChar *) text);
                    g_free (text);
                  }
                g_free (own);
                xmlUnsetProp (g, (const xmlChar *) "t");
                xmlUnsetProp (g, (const xmlChar *) "si");
                xmlUnsetProp (g, (const xmlChar *) "ref");
              }
            g_free (g_type);
            g_free (g_si);
          }
      }

  g_free (type);
  g_free (si);
  g_free (master);
}

/* Whether (ROW, COL) lies under a merge that starts at another cell.  Its
   value would be kept in the file and never shown. */
static gboolean
xlsx_under_merge (xmlNode *root, gint row, gint col)
{
  xmlNode *merges = cmacs_office_xml_child (root, "mergeCells", NS_S);
  xmlNode *m;
  gboolean under = FALSE;

  if (merges == NULL)
    return FALSE;
  for (m = cmacs_office_xml_first (merges, "mergeCell", NS_S);
       m != NULL && !under;
       m = cmacs_office_xml_next (m, "mergeCell", NS_S))
    {
      gchar *ref = cmacs_office_xml_attr (m, "ref");
      gchar **ends = g_strsplit (ref != NULL ? ref : "", ":", 2);
      gint r1, c1, r2, c2;

      if (g_strv_length (ends) == 2
          && cmacs_office_sheet_parse (ends[0], &r1, &c1)
          && cmacs_office_sheet_parse (ends[1], &r2, &c2))
        under = (row >= r1 && row <= r2 && col >= c1 && col <= c2
                 && !(row == r1 && col == c1));
      g_strfreev (ends);
      g_free (ref);
    }
  return under;
}

/* Remove from PART every child of the root whose ATTR ends in SUFFIX.  The
   part is queued only when there was one. */
static gboolean
drop_entries (CmacsOfficePackage *pkg, const gchar *part, const gchar *attr,
              const gchar *suffix, GError **error)
{
  xmlDoc *doc = load_part (pkg, part, error);
  xmlNode *n, *next;
  gboolean found = FALSE, ok = TRUE;

  if (doc == NULL)
    return FALSE;
  for (n = cmacs_office_xml_first (cmacs_office_xml_root (doc), NULL, NULL);
       n != NULL; n = next)
    {
      gchar *v = cmacs_office_xml_attr (n, attr);

      next = cmacs_office_xml_next (n, NULL, NULL);
      if (v != NULL && g_str_has_suffix (v, suffix))
        {
          xmlUnlinkNode (n);
          xmlFreeNode (n);
          found = TRUE;
        }
      g_free (v);
    }
  if (found)
    ok = queue_doc (pkg, part, doc, error);
  xmlFreeDoc (doc);
  return ok;
}

/* The part that lists the workbook's formula cells, or NULL. */
static gchar *
xlsx_calc_chain (CmacsOfficePackage *pkg)
{
  GPtrArray *rels =
    cmacs_office_package_rels (pkg, cmacs_office_package_main_part (pkg),
                               NULL);
  gchar *part = NULL;
  guint i;

  for (i = 0; rels != NULL && i < rels->len && part == NULL; i++)
    {
      CmacsOfficeRel *r = g_ptr_array_index (rels, i);

      if (!r->external && r->type != NULL
          && g_str_has_suffix (r->type, "/calcChain"))
        part = g_strdup (r->target);
    }
  if (rels != NULL)
    g_ptr_array_unref (rels);
  return part;
}

/* Take calcChain.xml out of the package.  Excel calls a file damaged when
   the chain names a cell that has no formula, and writes a new one when
   there is none. */
static gboolean
xlsx_drop_calc_chain (CmacsOfficePackage *pkg, const gchar *chain,
                      GError **error)
{
  gchar *rels =
    cmacs_office_package_rels_part (cmacs_office_package_main_part (pkg));
  gchar *name = g_strconcat ("/", chain, NULL);
  gboolean ok = drop_entries (pkg, rels, "Type", "/calcChain", error)
    && drop_entries (pkg, "[Content_Types].xml", "PartName", name, error);

  if (ok && cmacs_office_zip_has_part (cmacs_office_package_zip (pkg), chain))
    ok = cmacs_office_zip_delete_part (cmacs_office_package_zip (pkg), chain,
                                       error);
  g_free (name);
  g_free (rels);
  return ok;
}

/* Whether the XML in TEXT has an <f> element, under any prefix. */
static gboolean
xml_has_formula (const gchar *text)
{
  const gchar *p = text;

  while ((p = strchr (p, '<')) != NULL)
    {
      const gchar *q = ++p;

      while (g_ascii_isalnum (*q) || *q == '_' || *q == '-' || *q == '.')
        q++;
      if (*q == ':')
        p = q + 1;
      if (*p == 'f' && (p[1] == '>' || p[1] == '/' || g_ascii_isspace (p[1])))
        return TRUE;
    }
  return FALSE;
}

/* Whether any sheet but EXCEPT has a formula.  A sheet that cannot be read
   might: a recalculation that was not needed costs nothing. */
static gboolean
xlsx_other_formulas (CmacsOfficePackage *pkg, const gchar *except)
{
  CmacsOfficeZip *zip = cmacs_office_package_zip (pkg);
  GPtrArray *rels =
    cmacs_office_package_rels (pkg, cmacs_office_package_main_part (pkg),
                               NULL);
  gboolean found = FALSE;
  guint i;

  for (i = 0; rels != NULL && i < rels->len && !found; i++)
    {
      CmacsOfficeRel *r = g_ptr_array_index (rels, i);
      guint64 size = 0;
      guint8 *bytes;

      if (r->external || r->type == NULL
          || !g_str_has_suffix (r->type, "/worksheet")
          || g_strcmp0 (r->target, except) == 0)
        continue;
      if (cmacs_office_zip_part_size (zip, r->target, &size, NULL)
          && size > CMACS_OFFICE_SHEET_MAX_DOM)
        {
          found = TRUE;
          break;
        }
      bytes = cmacs_office_zip_read_part (zip, r->target, NULL, NULL);
      found = bytes == NULL || xml_has_formula ((const gchar *) bytes);
      g_free (bytes);
    }
  if (rels != NULL)
    g_ptr_array_unref (rels);
  return found;
}

/* Have the workbook worked out afresh when it is next opened, if it has
   formulas.  What the file stores as their results was right before this
   edit, and a program that trusts it shows sums of what is not there. */
static gboolean
xlsx_recalculate_on_load (CmacsOfficePackage *pkg, const gchar *sheet,
                          gboolean has_formula, GError **error)
{
  const gchar *before[] = { "definedNames", "externalReferences",
                            "functionGroups", "sheets", NULL };
  const gchar *part = cmacs_office_package_main_part (pkg);
  xmlDoc *doc = load_part (pkg, part, error);
  xmlNode *root, *calc;
  gchar *v;
  gboolean set, ok = TRUE;
  guint i;

  if (doc == NULL)
    return FALSE;
  root = cmacs_office_xml_root (doc);
  calc = cmacs_office_xml_child (root, "calcPr", NS_S);
  v = cmacs_office_xml_attr (calc, "fullCalcOnLoad");
  set = g_strcmp0 (v, "1") == 0 || g_strcmp0 (v, "true") == 0;
  g_free (v);

  if (!set && (has_formula || xlsx_other_formulas (pkg, sheet)))
    {
      if (calc == NULL)
        {
          xmlNode *at = NULL;

          /* The order of a workbook's children is fixed. */
          for (i = 0; before[i] != NULL && at == NULL; i++)
            at = cmacs_office_xml_child (root, before[i], NS_S);
          calc = xmlNewDocNode (doc, root->ns, (const xmlChar *) "calcPr",
                                NULL);
          if (at != NULL)
            xmlAddNextSibling (at, calc);
          else
            xmlAddChild (root, calc);
        }
      xmlSetProp (calc, (const xmlChar *) "fullCalcOnLoad",
                  (const xmlChar *) "1");
      ok = queue_doc (pkg, part, doc, error);
    }
  xmlFreeDoc (doc);
  return ok;
}

static gboolean
xlsx_set (CmacsOfficePackage *pkg, const gchar *part, gint row, gint col,
          const gchar *text, const gchar *formula, GError **error)
{
  xmlDoc *doc;
  xmlNode *root, *data, *r, *c;
  gchar *ref, *chain;
  gboolean ok, chained;

  doc = load_part (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  root = cmacs_office_xml_root (doc);
  data = cmacs_office_xml_child (root, "sheetData", NS_S);
  if (data == NULL)
    data = xmlAddChild (root, xmlNewNode (root->ns,
                                          (const xmlChar *) "sheetData"));

  ref = cmacs_office_sheet_ref (row, col);
  if (xlsx_under_merge (root, row, col))
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "%s is covered by a merged cell; set the cell the merge "
                   "starts at", ref);
      g_free (ref);
      xmlFreeDoc (doc);
      return FALSE;
    }
  r = xlsx_row (data, row);
  c = xlsx_cell (r, col, ref);
  g_free (ref);

  /* Attributes other than the value -- notably `s', the style index --
     survive, because only the value children are replaced. */
  chained = cmacs_office_xml_child (c, "f", NS_S) != NULL
    || (formula != NULL && *formula != '\0');
  xlsx_unshare_formula (data, c, row, col);
  xlsx_clear_value (c);

  if (formula != NULL && *formula != '\0')
    xmlNewTextChild (c, c->ns, (const xmlChar *) "f",
                     (const xmlChar *) formula);

  if (text != NULL && *text != '\0')
    {
      if (looks_numeric (text))
        xmlNewTextChild (c, c->ns, (const xmlChar *) "v",
                         (const xmlChar *) text);
      else
        {
          /* An inline string rather than a shared-string index: it
             avoids rewriting sharedStrings.xml, which would touch a
             second part and put every other cell's index at risk for
             the sake of one edit. */
          xmlNode *is;

          xmlSetProp (c, (const xmlChar *) "t", (const xmlChar *) "inlineStr");
          is = xmlNewChild (c, c->ns, (const xmlChar *) "is", NULL);
          xmlNewTextChild (is, c->ns, (const xmlChar *) "t",
                           (const xmlChar *) text);
        }
    }

  /* These before the sheet: on their own they change no value, so if the
     last of the three fails there is nothing to take back. */
  chain = xlsx_calc_chain (pkg);
  ok = xlsx_recalculate_on_load (pkg, part,
                                 chain != NULL
                                 || cmacs_office_xml_find (data, "f", NS_S),
                                 error)
    && (chain == NULL || !chained || xlsx_drop_calc_chain (pkg, chain, error))
    && queue_doc (pkg, part, doc, error);
  g_free (chain);
  xmlFreeDoc (doc);
  return ok;
}

/* ------------------------------------------------------------------ */
/* OpenDocument                                                        */
/* ------------------------------------------------------------------ */

static void
set_repeat (xmlNode *n, const gchar *attr, gint value, xmlNs *ns)
{
  if (value <= 1)
    xmlUnsetNsProp (n, ns, (const xmlChar *) attr);
  else
    {
      gchar num[32];

      g_snprintf (num, sizeof num, "%d", value);
      xmlSetNsProp (n, ns, (const xmlChar *) attr, (const xmlChar *) num);
    }
}

/* Split a run of repeated siblings so that the INDEX-th one (0-based
   within the run) stands alone, and return it.
 *
 * A run of N identical elements becomes up to three: the `before'
 * copies, the single one the caller will edit, and the `after' copies.
 * Copies are deep clones, so whatever styling the run carried is kept
 * on all of them. */
static xmlNode *
split_run (xmlNode *node, const gchar *attr, gint index, xmlNs *ns)
{
  gint total = cmacs_office_ods_repeat (node, attr);
  gint after;

  if (total <= 1)
    return node;

  if (index > 0)
    {
      xmlNode *before = xmlCopyNode (node, 1);

      set_repeat (before, attr, index, ns);
      xmlAddPrevSibling (node, before);
    }

  after = total - index - 1;
  if (after > 0)
    {
      xmlNode *rest = xmlCopyNode (node, 1);

      set_repeat (rest, attr, after, ns);
      xmlAddNextSibling (node, rest);
    }

  set_repeat (node, attr, 1, ns);
  return node;
}

/* A new empty NAME element standing for COUNT of them. */
static xmlNode *
ods_blank (const gchar *name, const gchar *attr, gint64 count, xmlNs *ns)
{
  xmlNode *n = xmlNewNode (ns, (const xmlChar *) name);

  set_repeat (n, attr, (gint) count, ns);
  return n;
}

/* Walk to row ROW (1-based), expanding repeats as needed. */
static xmlNode *
ods_row (xmlNode *table, gint row, xmlNs *table_ns)
{
  xmlNode *n, *last = NULL, *fresh;
  gint64 seen = 0;

  for (n = cmacs_office_ods_next_row (table, NULL);
       n != NULL;
       n = cmacs_office_ods_next_row (table, n))
    {
      gint rep = cmacs_office_ods_repeat (n, "number-rows-repeated");

      if (row <= seen + rep)
        return split_run (n, "number-rows-repeated", (gint) (row - seen - 1),
                          table_ns);
      seen += rep;
      last = n;
    }

  /* Past the last row: append, right after the rows -- a table may hold
     other things behind them -- and outside the group the last is in. */
  while (last != NULL && last->parent != table)
    last = last->parent;

  if (seen < row - 1)
    {
      /* One element for the whole gap, with the cell a row must have. */
      fresh = ods_blank ("table-row", "number-rows-repeated",
                         row - 1 - seen, table_ns);
      xmlAddChild (fresh, xmlNewNode (table_ns,
                                      (const xmlChar *) "table-cell"));
      last = last ? xmlAddNextSibling (last, fresh)
                  : xmlAddChild (table, fresh);
    }
  fresh = xmlNewNode (table_ns, (const xmlChar *) "table-row");
  return last ? xmlAddNextSibling (last, fresh) : xmlAddChild (table, fresh);
}

/* Column COL (1-based) of ROW, NULL when it is under a merged cell. */
static xmlNode *
ods_cell (xmlNode *row, gint col, xmlNs *table_ns)
{
  xmlNode *n;
  gint64 seen = 0;

  for (n = cmacs_office_ods_next_cell (row, NULL);
       n != NULL;
       n = cmacs_office_ods_next_cell (row, n))
    {
      gint rep = cmacs_office_ods_repeat (n, "number-columns-repeated");

      if (col <= seen + rep)
        return cmacs_office_ods_cell_covered (n)
          ? NULL
          : split_run (n, "number-columns-repeated", (gint) (col - seen - 1),
                       table_ns);
      seen += rep;
    }

  if (seen < col - 1)
    xmlAddChild (row, ods_blank ("table-cell", "number-columns-repeated",
                                 col - 1 - seen, table_ns));
  return xmlAddChild (row, xmlNewNode (table_ns,
                                       (const xmlChar *) "table-cell"));
}

/* FORMULA as an ODF attribute value.  ODF names the dialect in front of
   the formula; `of:' is OpenFormula, which LibreOffice writes and reads.
   A formula that came from the document brings its own.  Transfer full. */
static gchar *
ods_formula (const gchar *formula)
{
  const gchar *p = formula;

  while (g_ascii_isalnum (*p) || *p == '-' || *p == '_')
    p++;
  if (p > formula && p[0] == ':' && p[1] == '=')
    return g_strdup (formula);

  return g_strconcat ("of:=", *formula == '=' ? formula + 1 : formula, NULL);
}

static xmlNs *
find_ns (xmlNode *node, const gchar *href, const gchar *prefix)
{
  xmlNs *ns = xmlSearchNsByHref (node->doc, node, (const xmlChar *) href);

  if (ns == NULL)
    ns = xmlNewNs (xmlDocGetRootElement (node->doc),
                   (const xmlChar *) href, (const xmlChar *) prefix);
  return ns;
}

/* Make TEXT, a paragraph to a line, what CELL says.  The paragraphs that
   are there are reworded rather than replaced, and what else is in the
   cell -- a comment, a chart, a picture -- is left alone. */
static void
ods_set_text (xmlNode *cell, const gchar *text, xmlNs *text_ns)
{
  gchar **lines = g_strsplit (text != NULL ? text : "", "\n", -1);
  xmlNode *p = cmacs_office_xml_first (cell, "p", NS_ODF_TEXT), *last = NULL;
  guint i = 0;

  while (p != NULL)
    {
      xmlNode *next = cmacs_office_xml_next (p, "p", NS_ODF_TEXT);

      cmacs_office_extract_odf_set_paragraph (p, lines[i] ? lines[i] : "");
      if (lines[i] == NULL && p->children == NULL)
        {
          xmlUnlinkNode (p);
          xmlFreeNode (p);
        }
      else
        last = p;
      if (lines[i] != NULL)
        i++;
      p = next;
    }
  for (; lines[i] != NULL; i++)
    {
      p = xmlNewDocNode (cell->doc, text_ns, (const xmlChar *) "p", NULL);
      last = last ? xmlAddNextSibling (last, p) : xmlAddChild (cell, p);
      cmacs_office_extract_odf_set_paragraph (last, lines[i]);
    }
  g_strfreev (lines);
}

static gboolean
ods_set (CmacsOfficePackage *pkg, const gchar *part, const gchar *sheet,
         gint row, gint col, const gchar *text, const gchar *formula,
         GError **error)
{
  xmlDoc *doc;
  xmlNode *root, *body, *sp, *table = NULL, *r, *c;
  xmlNs *table_ns, *office_ns, *text_ns;
  gboolean ok;

  doc = load_part (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  root = cmacs_office_xml_root (doc);
  body = cmacs_office_xml_child (root, "body", NS_ODF_OFFICE);
  sp = cmacs_office_xml_child (body, "spreadsheet", NS_ODF_OFFICE);

  for (table = cmacs_office_xml_first (sp, "table", NS_ODF_TABLE);
       table != NULL;
       table = cmacs_office_xml_next (table, "table", NS_ODF_TABLE))
    {
      gchar *name = cmacs_office_xml_attr (table, "name");
      gboolean hit = (sheet == NULL || g_strcmp0 (name, sheet) == 0);

      g_free (name);
      if (hit)
        break;
    }

  if (table == NULL)
    {
      xmlFreeDoc (doc);
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "no sheet named %s", sheet ? sheet : "(any)");
      return FALSE;
    }

  table_ns = find_ns (table, NS_ODF_TABLE, "table");
  office_ns = find_ns (table, NS_ODF_OFFICE, "office");
  text_ns = find_ns (table, NS_ODF_TEXT, "text");

  r = ods_row (table, row, table_ns);
  c = ods_cell (r, col, table_ns);
  if (c == NULL)
    {
      gchar *ref = cmacs_office_sheet_ref (row, col);

      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "%s is covered by a merged cell; set the cell the merge "
                   "starts at", ref);
      g_free (ref);
      xmlFreeDoc (doc);
      return FALSE;
    }

  /* Replace the text and the value typing, keeping style attributes. */
  ods_set_text (c, text, text_ns);
  xmlUnsetNsProp (c, office_ns, (const xmlChar *) "value-type");
  xmlUnsetNsProp (c, office_ns, (const xmlChar *) "value");
  xmlUnsetNsProp (c, office_ns, (const xmlChar *) "string-value");
  xmlUnsetNsProp (c, table_ns, (const xmlChar *) "formula");

  if (formula != NULL && *formula != '\0')
    {
      gchar *of = ods_formula (formula);

      xmlSetNsProp (c, table_ns, (const xmlChar *) "formula",
                    (const xmlChar *) of);
      g_free (of);
    }

  if (text != NULL && *text != '\0')
    {
      if (looks_numeric (text))
        {
          xmlSetNsProp (c, office_ns, (const xmlChar *) "value-type",
                        (const xmlChar *) "float");
          xmlSetNsProp (c, office_ns, (const xmlChar *) "value",
                        (const xmlChar *) text);
        }
      else
        xmlSetNsProp (c, office_ns, (const xmlChar *) "value-type",
                      (const xmlChar *) "string");
    }

  ok = queue_doc (pkg, part, doc, error);
  xmlFreeDoc (doc);
  return ok;
}

/* ------------------------------------------------------------------ */
/* Entry point                                                         */
/* ------------------------------------------------------------------ */

gboolean
cmacs_office_sheet_set_cell (CmacsOfficePackage *pkg, const gchar *sheet,
                             gint row, gint col, const gchar *text,
                             const gchar *formula, GError **error)
{
  gchar *part;
  gboolean ok;

  g_return_val_if_fail (pkg != NULL, FALSE);

  if (row < 1 || col < 1)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_BAD_NAME,
                   "cell coordinates are 1-based; got row %d column %d",
                   row, col);
      return FALSE;
    }

  if (cmacs_office_package_kind (pkg) != CMACS_OFFICE_KIND_SHEET)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "this document is not a spreadsheet");
      return FALSE;
    }

  part = cmacs_office_sheet_part (pkg, sheet, error);
  if (part == NULL)
    {
      if (error != NULL && *error == NULL)
        g_set_error (error, CMACS_OFFICE_ZIP_ERROR,
                     CMACS_OFFICE_ZIP_ERROR_NO_PART,
                     "no sheet named %s", sheet ? sheet : "(any)");
      return FALSE;
    }

  ok = (cmacs_office_package_family (pkg) == CMACS_OFFICE_FAMILY_ODF)
    ? ods_set (pkg, part, sheet, row, col, text, formula, error)
    : xlsx_set (pkg, part, row, col, text, formula, error);

  g_free (part);
  return ok;
}

#endif /* HAVE_CMACS_OFFICE */
