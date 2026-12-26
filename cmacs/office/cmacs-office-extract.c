/* cmacs-office-extract.c --- text extraction for documents and decks.
 *
 * Copyright (C) 2026 Zach Podbielniak
 * SPDX-License-Identifier: AGPL-3.0-or-later
 *
 * See cmacs-office-extract.h for the block model and the anchor
 * scheme.  Two families, two kinds, one flat output shape. */

#include <config.h>

#ifdef HAVE_CMACS_OFFICE

#include "cmacs-office-extract.h"
#include "cmacs-office-xml.h"

#include <string.h>

/* OOXML namespaces. */
#define NS_W \
  "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
/* Slide text lives in DrawingML `a:t' elements, but it is matched by
   local name rather than by namespace -- the collector walks whatever
   is inside a shape, and the drawing namespace never needs naming. */
#define NS_P \
  "http://schemas.openxmlformats.org/presentationml/2006/main"

/* OpenDocument namespaces. */
#define NS_ODF_OFFICE "urn:oasis:names:tc:opendocument:xmlns:office:1.0"
#define NS_ODF_TEXT   "urn:oasis:names:tc:opendocument:xmlns:text:1.0"
#define NS_ODF_DRAW   "urn:oasis:names:tc:opendocument:xmlns:drawing:1.0"

#define REL_SLIDE_SUFFIX "/slide"

void
cmacs_office_block_free (CmacsOfficeBlock *block)
{
  if (block == NULL)
    return;
  g_free (block->part);
  g_free (block->id);
  g_free (block->style);
  g_free (block->shape);
  g_free (block->text);
  g_free (block);
}

static GPtrArray *
blocks_new (void)
{
  return g_ptr_array_new_with_free_func ((GDestroyNotify) cmacs_office_block_free);
}

/* ------------------------------------------------------------------ */
/* Text collection                                                     */
/* ------------------------------------------------------------------ */

/* One node that contributed text, and the bytes of the collected string
   that are its own.  Editing works on these, so that what it replaces is
   by construction what reading showed. */
typedef struct
{
  xmlNode *node;
  gsize start, end;
} TextLeaf;

/* What counts as text.
 *
 * KEEP names the elements whose character data counts (w:t for OOXML,
 * NULL for ODF where the text is inline).  SKIP names subtrees to step
 * over entirely, and SKIP_NS a namespace to step over likewise --
 * tracked deletions, comment bodies, properties and drawings, which are
 * in the XML but are not part of the paragraph as displayed.  Extracting
 * them would produce a projection that silently disagrees with Word
 * and LibreOffice. */
typedef struct
{
  const gchar *keep;
  const gchar *const *skip;
  const gchar *skip_ns;
} TextRules;

static gboolean
text_skipped (xmlNode *n, const TextRules *rules)
{
  guint i;

  if (rules->skip_ns != NULL && cmacs_office_xml_is (n, NULL, rules->skip_ns))
    return TRUE;
  for (i = 0; rules->skip != NULL && rules->skip[i] != NULL; i++)
    if (g_strcmp0 ((const gchar *) n->name, rules->skip[i]) == 0)
      return TRUE;
  return FALSE;
}

/* The break N makes in its paragraph, or 0 for none.  A page or column
   break is not one: it moves the text and is no part of it. */
static gchar
text_break (xmlNode *n)
{
  const gchar *name = (const gchar *) n->name;
  gchar *type;
  gboolean line;

  if (g_strcmp0 (name, "tab") == 0)
    return '\t';
  if (g_strcmp0 (name, "line-break") == 0)
    return '\n';
  if (g_strcmp0 (name, "br") != 0)
    return 0;

  type = cmacs_office_xml_attr (n, "type");
  line = g_strcmp0 (type, "page") != 0 && g_strcmp0 (type, "column") != 0;
  g_free (type);
  return line ? '\n' : 0;
}

/* How many spaces a text:s stands for. */
static gsize
odf_spaces (xmlNode *n)
{
  gchar *c = cmacs_office_xml_attr (n, "c");
  gint64 count = c != NULL ? g_ascii_strtoll (c, NULL, 10) : 1;

  g_free (c);
  return (gsize) CLAMP (count, 1, 4096);
}

/* Gather the text a reader would actually see under NODE into OUT, and,
   when LEAVES is not NULL, where each piece of it came from. */
static void
collect_text (xmlNode *node, const TextRules *rules, GString *out,
              GArray *leaves)
{
  xmlNode *n;

  for (n = node ? node->children : NULL; n != NULL; n = n->next)
    {
      TextLeaf leaf = { n, out->len, 0 };
      gchar brk;

      if (n->type == XML_TEXT_NODE || n->type == XML_CDATA_SECTION_NODE)
        {
          /* Only meaningful when there is no `keep' filter: with one,
             text is taken from the keep elements alone. */
          if (rules->keep == NULL && n->content != NULL)
            {
              g_string_append (out, (const gchar *) n->content);
              /* White space in ODF text is a space; a tab or a line
                 break is an element. */
              g_strdelimit (out->str + leaf.start, "\t\r\n", ' ');
            }
        }
      else if (n->type != XML_ELEMENT_NODE || text_skipped (n, rules))
        continue;
      else if (rules->keep != NULL
               && g_strcmp0 ((const gchar *) n->name, rules->keep) == 0)
        {
          gchar *t = cmacs_office_xml_text (n);

          g_string_append (out, t);
          g_free (t);
        }
      /* A tab is a visible break between fields in both families; a
         line break inside a paragraph likewise.  Without these, table
         rows and multi-line paragraphs collapse into one run-on. */
      else if ((brk = text_break (n)) != 0)
        g_string_append_c (out, brk);
      else if (rules->keep == NULL && cmacs_office_xml_is (n, "s", NS_ODF_TEXT))
        {
          gsize k = odf_spaces (n);

          while (k-- > 0)
            g_string_append_c (out, ' ');
        }
      else
        {
          collect_text (n, rules, out, leaves);
          continue;
        }

      leaf.end = out->len;
      if (leaves != NULL)
        g_array_append_val (leaves, leaf);
    }
}

static gchar *
text_of (xmlNode *node, const TextRules *rules)
{
  GString *s = g_string_new (NULL);

  collect_text (node, rules, s, NULL);
  return g_string_free (s, FALSE);
}

/* ------------------------------------------------------------------ */
/* Reading a part                                                      */
/* ------------------------------------------------------------------ */

static xmlDoc *
read_xml (CmacsOfficePackage *pkg, const gchar *part, GError **error)
{
  CmacsOfficeZip *zip = cmacs_office_package_zip (pkg);
  guint8 *bytes;
  gsize len = 0;
  xmlDoc *doc;

  bytes = cmacs_office_zip_read_part (zip, part, &len, error);
  if (bytes == NULL)
    return NULL;

  doc = cmacs_office_xml_parse (bytes, len, part, error);
  g_free (bytes);
  return doc;
}

/* ------------------------------------------------------------------ */
/* Traversal                                                           */
/* ------------------------------------------------------------------ */

/* Extraction and editing MUST agree on what the Nth block is, or an
   edit lands on the wrong paragraph.  The only way to guarantee that
   is for both to use one traversal, so the walkers below take a
   visitor rather than being duplicated per caller. */
typedef void (*BlockFn) (xmlNode *node, const gchar *part, gint index,
                         gpointer user);

typedef struct
{
  GPtrArray *out;          /* collecting: where blocks accumulate */
  const gchar *want_id;    /* finding: the id to match, or NULL */
  gint want_index;         /* finding: the ordinal to match */
  xmlNode *found;          /* finding: the hit */
  const gchar *id_attr;    /* which attribute carries the id */
} BlockCtx;

/* Match by id when the file supplied one, else by ordinal.  Preferring
   the id is what makes an anchor survive edits made above it. */
static void
find_block (xmlNode *node, const gchar *part, gint index, gpointer user)
{
  BlockCtx *ctx = user;

  (void) part;
  if (ctx->found != NULL)
    return;

  if (ctx->want_id != NULL)
    {
      gchar *id = cmacs_office_xml_attr (node, ctx->id_attr);
      gboolean hit = (id != NULL && g_strcmp0 (id, ctx->want_id) == 0);

      g_free (id);
      if (hit)
        {
          ctx->found = node;
          return;
        }
    }
  else if (index == ctx->want_index)
    ctx->found = node;
}

/* ------------------------------------------------------------------ */
/* Word processing: .docx                                              */
/* ------------------------------------------------------------------ */

/* Word records a heading as a paragraph style named "Heading 3" or
   "Heading3" (and localised builds vary further).  There is no
   structural marker, so the style name is all there is to go on. */
static gint
docx_heading_level (const gchar *style)
{
  const gchar *digits;

  if (style == NULL)
    return 0;
  if (!g_str_has_prefix (style, "Heading") && !g_str_has_prefix (style, "heading"))
    return 0;

  digits = style + strlen ("Heading");
  while (*digits == ' ')
    digits++;
  if (*digits >= '1' && *digits <= '9' && digits[1] == '\0')
    return *digits - '0';

  return 0;
}

/* Deleted runs and comment/footnote bodies are present in the XML but
   are not the document's visible text; a tab stop in the properties is
   not a tab; `rt' is the reading printed over a word; and `Fallback' says
   again, for older programs, what is beside it.  The paragraphs of a text
   box are blocks of their own. */
static const gchar *const docx_skip[] = {
  "del", "moveFrom", "pPr", "rt", "Fallback", "txbxContent", NULL
};
static const TextRules docx_text = { "t", docx_skip, NULL };

static void
docx_paragraph (xmlNode *p, const gchar *part, gint index, gpointer user)
{
  BlockCtx *ctx = user;
  GPtrArray *out = ctx->out;
  CmacsOfficeBlock *b;
  xmlNode *ppr;

  b = g_new0 (CmacsOfficeBlock, 1);

  b->part = g_strdup (part);
  b->index = index;
  b->id = cmacs_office_xml_attr (p, "paraId");   /* w14:paraId */
  b->text = text_of (p, &docx_text);

  ppr = cmacs_office_xml_child (p, "pPr", NS_W);
  if (ppr != NULL)
    {
      xmlNode *style = cmacs_office_xml_child (ppr, "pStyle", NS_W);

      if (style != NULL)
        b->style = cmacs_office_xml_attr (style, "val");
    }
  b->level = docx_heading_level (b->style);

  g_ptr_array_add (out, b);
}

static void docx_walk (xmlNode *node, const gchar *part, gint *index,
                       BlockFn fn, gpointer user);

/* Visit the text boxes inside the paragraph, or whatever else, NODE. */
static void
docx_text_boxes (xmlNode *node, const gchar *part, gint *index, BlockFn fn,
                 gpointer user)
{
  xmlNode *n;

  for (n = cmacs_office_xml_first (node, NULL, NULL);
       n != NULL;
       n = cmacs_office_xml_next (n, NULL, NULL))
    if (cmacs_office_xml_is (n, "txbxContent", NS_W))
      docx_walk (n, part, index, fn, user);
    else if (g_strcmp0 ((const gchar *) n->name, "Fallback") != 0)
      docx_text_boxes (n, part, index, fn, user);
}

/* Paragraphs nest inside tables, so the body is walked recursively
   rather than one level deep.  The ordinal is shared across the whole
   part, which is what makes it usable as an anchor. */
static void
docx_walk (xmlNode *node, const gchar *part, gint *index, BlockFn fn,
           gpointer user)
{
  xmlNode *n;

  for (n = cmacs_office_xml_first (node, NULL, NULL);
       n != NULL;
       n = cmacs_office_xml_next (n, NULL, NULL))
    {
      if (cmacs_office_xml_is (n, "p", NS_W))
        {
          fn (n, part, *index, user);
          (*index)++;
          docx_text_boxes (n, part, index, fn, user);
        }
      else if (cmacs_office_xml_is (n, "tbl", NS_W)
               || cmacs_office_xml_is (n, "tr", NS_W)
               || cmacs_office_xml_is (n, "tc", NS_W)
               || cmacs_office_xml_is (n, "sdt", NS_W)
               || cmacs_office_xml_is (n, "sdtContent", NS_W))
        docx_walk (n, part, index, fn, user);
    }
}

static gboolean
extract_docx (CmacsOfficePackage *pkg, GPtrArray *out, GError **error)
{
  const gchar *part = cmacs_office_package_main_part (pkg);
  xmlDoc *doc;
  xmlNode *body;
  gint index = 0;

  if (part == NULL)
    return TRUE;

  doc = read_xml (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  body = cmacs_office_xml_child (cmacs_office_xml_root (doc), "body", NS_W);
  {
    BlockCtx ctx = { out, NULL, -1, NULL, "paraId" };

    docx_walk (body, part, &index, docx_paragraph, &ctx);
  }

  xmlFreeDoc (doc);
  return TRUE;
}

/* ------------------------------------------------------------------ */
/* Word processing: .odt                                               */
/* ------------------------------------------------------------------ */

/* Annotations carry their own paragraphs, and tracked deletions live
   under text:tracked-changes; neither is visible body text. */
static const gchar *const odf_skip[] = {
  "annotation", "tracked-changes", "note-body", NULL
};
static const TextRules odf_text = { NULL, odf_skip, NULL };

/* In a paragraph, a note is only its number, which the paragraph does not
   say; `ruby-text' is the reading printed over a word; and a drawing says
   what it says in paragraphs of its own, which are blocks of their own. */
static const gchar *const odt_skip[] = {
  "annotation", "tracked-changes", "note", "ruby-text", NULL
};
static const TextRules odt_text = { NULL, odt_skip, NS_ODF_DRAW };

gchar *
cmacs_office_extract_odf_paragraph (xmlNode *p)
{
  return text_of (p, &odt_text);
}

static void
odf_paragraph_1 (xmlNode *p, const gchar *part, gint index, gboolean heading,
                 GPtrArray *out)
{
  CmacsOfficeBlock *b = g_new0 (CmacsOfficeBlock, 1);

  b->part = g_strdup (part);
  b->index = index;
  /* ODF gives paragraphs an id only when something references them, so
     this is often absent -- which is exactly why index exists. */
  b->id = cmacs_office_xml_attr (p, "id");
  b->style = cmacs_office_xml_attr (p, "style-name");
  b->text = text_of (p, &odt_text);

  if (heading)
    {
      gchar *lvl = cmacs_office_xml_attr (p, "outline-level");

      b->level = lvl ? (gint) g_ascii_strtoll (lvl, NULL, 10) : 1;
      if (b->level < 1)
        b->level = 1;
      g_free (lvl);
    }

  g_ptr_array_add (out, b);
}

/* The visitor signature carries no heading flag, so it is recovered
   from the element itself -- text:h is a heading, text:p is not. */
static void
odf_paragraph (xmlNode *p, const gchar *part, gint index, gpointer user)
{
  BlockCtx *ctx = user;

  odf_paragraph_1 (p, part, index,
                   cmacs_office_xml_is (p, "h", NS_ODF_TEXT), ctx->out);
}

static void
odf_walk (xmlNode *node, const gchar *part, gint *index, BlockFn fn,
          gpointer user)
{
  xmlNode *n;

  for (n = cmacs_office_xml_first (node, NULL, NULL);
       n != NULL;
       n = cmacs_office_xml_next (n, NULL, NULL))
    {
      if (cmacs_office_xml_is (n, "h", NS_ODF_TEXT)
          || cmacs_office_xml_is (n, "p", NS_ODF_TEXT))
        {
          fn (n, part, *index, user);
          (*index)++;
          odf_walk (n, part, index, fn, user);
        }
      /* A text box may be anchored to the page, to a paragraph, or in
         the middle of a line of formatted text. */
      else if (cmacs_office_xml_is (n, NULL, NS_ODF_DRAW)
               || cmacs_office_xml_is (n, "span", NS_ODF_TEXT)
               || cmacs_office_xml_is (n, "a", NS_ODF_TEXT)
               || cmacs_office_xml_is (n, "list", NS_ODF_TEXT)
               || cmacs_office_xml_is (n, "list-header", NS_ODF_TEXT)
               || cmacs_office_xml_is (n, "list-item", NS_ODF_TEXT)
               || cmacs_office_xml_is (n, "section", NS_ODF_TEXT)
               || g_strcmp0 ((const gchar *) n->name, "table") == 0
               || g_strcmp0 ((const gchar *) n->name, "table-header-rows") == 0
               || g_strcmp0 ((const gchar *) n->name, "table-row-group") == 0
               || g_strcmp0 ((const gchar *) n->name, "table-rows") == 0
               || g_strcmp0 ((const gchar *) n->name, "table-row") == 0
               || g_strcmp0 ((const gchar *) n->name, "table-cell") == 0)
        odf_walk (n, part, index, fn, user);
    }
}

static gboolean
extract_odt (CmacsOfficePackage *pkg, GPtrArray *out, GError **error)
{
  const gchar *part = cmacs_office_package_main_part (pkg);
  xmlDoc *doc;
  xmlNode *body, *text;
  gint index = 0;

  if (part == NULL)
    return TRUE;

  doc = read_xml (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  body = cmacs_office_xml_child (cmacs_office_xml_root (doc),
                                 "body", NS_ODF_OFFICE);
  text = cmacs_office_xml_child (body, "text", NS_ODF_OFFICE);
  {
    BlockCtx ctx = { out, NULL, -1, NULL, "id" };

    odf_walk (text, part, &index, odf_paragraph, &ctx);
  }

  xmlFreeDoc (doc);
  return TRUE;
}

/* ------------------------------------------------------------------ */
/* Presentations: .pptx                                                */
/* ------------------------------------------------------------------ */

/* Slide order lives in presentation.xml as a list of relationship ids;
   the parts themselves are named by those relationships.  Walking
   ppt/slides/ in filename order would get slide10 before slide2. */
static GPtrArray *
pptx_slide_parts (CmacsOfficePackage *pkg, GError **error)
{
  const gchar *main_part = cmacs_office_package_main_part (pkg);
  GPtrArray *parts = g_ptr_array_new_with_free_func (g_free);
  GPtrArray *rels;
  xmlDoc *doc;
  xmlNode *lst, *n;
  GHashTable *by_id;
  guint i;

  if (main_part == NULL)
    return parts;

  rels = cmacs_office_package_rels (pkg, main_part, error);
  if (rels == NULL)
    {
      g_ptr_array_unref (parts);
      return NULL;
    }

  by_id = g_hash_table_new (g_str_hash, g_str_equal);
  for (i = 0; i < rels->len; i++)
    {
      CmacsOfficeRel *r = g_ptr_array_index (rels, i);

      if (r->id != NULL && r->target != NULL && !r->external
          && r->type != NULL && g_str_has_suffix (r->type, REL_SLIDE_SUFFIX))
        g_hash_table_insert (by_id, r->id, r->target);
    }

  doc = read_xml (pkg, main_part, error);
  if (doc == NULL)
    {
      g_hash_table_destroy (by_id);
      g_ptr_array_unref (rels);
      g_ptr_array_unref (parts);
      return NULL;
    }

  lst = cmacs_office_xml_child (cmacs_office_xml_root (doc), "sldIdLst", NS_P);
  for (n = cmacs_office_xml_first (lst, "sldId", NS_P);
       n != NULL;
       n = cmacs_office_xml_next (n, "sldId", NS_P))
    {
      /* MUST be namespace-qualified.  <p:sldId id="256" r:id="rId3"/>
         carries two attributes with local name "id"; the unprefixed one
         is the slide's own number and names no part at all. */
      gchar *rid = cmacs_office_xml_attr_ns (n, "id",
                                             CMACS_OFFICE_NS_DOC_RELATIONSHIPS);
      const gchar *target;

      target = rid ? g_hash_table_lookup (by_id, rid) : NULL;
      if (target != NULL)
        g_ptr_array_add (parts, g_strdup (target));
      g_free (rid);
    }

  xmlFreeDoc (doc);
  g_hash_table_destroy (by_id);
  g_ptr_array_unref (rels);

  return parts;
}

/* As in a paragraph of a document: tab stops are not tabs. */
static const gchar *const pptx_skip[] = {
  "pPr", "lstStyle", "Fallback", NULL
};
static const TextRules pptx_text = { "t", pptx_skip, NULL };

typedef void (*ShapeFn) (xmlNode *shape, gint index, gchar *text,
                         gpointer user);

/* Visit every text-bearing shape under NODE in document order, into
   groups.  TEXT is handed to the callback, which owns it.  Extraction and
   editing share this walk: indices that disagreed would edit the wrong
   shape. */
static void
pptx_walk_shapes (xmlNode *node, gint *index, ShapeFn fn, gpointer user)
{
  xmlNode *n;

  for (n = cmacs_office_xml_first (node, NULL, NULL);
       n != NULL;
       n = cmacs_office_xml_next (n, NULL, NULL))
    {
      if (cmacs_office_xml_is (n, "sp", NS_P)
          || cmacs_office_xml_is (n, "graphicFrame", NS_P)
          || cmacs_office_xml_is (n, "pic", NS_P))
        {
          gchar *text = text_of (n, &pptx_text);

          if (*text != '\0')
            fn (n, (*index)++, text, user);
          else
            g_free (text);
        }
      else if (cmacs_office_xml_is (n, "grpSp", NS_P)
               || cmacs_office_xml_is (n, "spTree", NS_P))
        pptx_walk_shapes (n, index, fn, user);
    }
}

/* What a collecting walk fills in, for both presentation formats. */
typedef struct
{
  GPtrArray *out;
  const gchar *part;
  gint slide;
} ShapeCollect;

static void
pptx_collect (xmlNode *shape, gint index, gchar *text, gpointer user)
{
  ShapeCollect *c = user;
  CmacsOfficeBlock *b = g_new0 (CmacsOfficeBlock, 1);
  xmlNode *nv = cmacs_office_xml_find (shape, "cNvPr", NS_P);

  b->part = g_strdup (c->part);
  b->slide = c->slide;
  b->index = index;
  b->text = text;               /* takes ownership */
  if (nv != NULL)
    {
      b->shape = cmacs_office_xml_attr (nv, "name");
      b->id = cmacs_office_xml_attr (nv, "id");
    }
  g_ptr_array_add (c->out, b);
}

typedef struct
{
  gint want;
  xmlNode *found;
} ShapeFind;

static void
shape_find (xmlNode *shape, gint index, gchar *text, gpointer user)
{
  ShapeFind *f = user;

  g_free (text);
  if (f->found == NULL && index == f->want)
    f->found = shape;
}

static gboolean
extract_pptx (CmacsOfficePackage *pkg, GPtrArray *out, GError **error)
{
  GPtrArray *parts;
  guint i;

  parts = pptx_slide_parts (pkg, error);
  if (parts == NULL)
    return FALSE;

  for (i = 0; i < parts->len; i++)
    {
      const gchar *part = g_ptr_array_index (parts, i);
      xmlDoc *doc = read_xml (pkg, part, NULL);
      xmlNode *tree;
      gint index = 0;
      ShapeCollect ctx;

      if (doc == NULL)
        continue;               /* a damaged slide should not lose the deck */

      tree = cmacs_office_xml_find (cmacs_office_xml_root (doc),
                                    "spTree", NS_P);
      ctx.out = out;
      ctx.part = part;
      ctx.slide = (gint) i + 1;
      pptx_walk_shapes (tree, &index, pptx_collect, &ctx);
      xmlFreeDoc (doc);
    }

  g_ptr_array_unref (parts);
  return TRUE;
}

/* ------------------------------------------------------------------ */
/* Presentations: .odp                                                 */
/* ------------------------------------------------------------------ */

/* Which children of a draw:page can hold text.
 *
 * NOT just draw:frame.  LibreOffice writes a plain text box as
 * draw:frame, but anything that came from PowerPoint arrives as
 * draw:custom-shape -- so a reader that only knew about frames would
 * silently return nothing for half the decks in the world.
 *
 * presentation:notes is deliberately excluded: speaker notes are a
 * separate surface, and folding them into the slide's text would put
 * words on the slide that nobody put there. */
static gboolean
odp_is_shape (xmlNode *n)
{
  static const gchar *const shapes[] = {
    "frame", "custom-shape", "text-box", "rect", "ellipse",
    "polygon", "path", "line", "connector", "caption", NULL
  };
  guint i;

  if (n == NULL || n->type != XML_ELEMENT_NODE)
    return FALSE;
  for (i = 0; shapes[i] != NULL; i++)
    if (g_strcmp0 ((const gchar *) n->name, shapes[i]) == 0)
      return TRUE;
  return FALSE;
}

/* Visit every text-bearing shape of PAGE in document order.  TEXT is
   handed to the callback, which owns it. */
static void
odp_walk_shapes (xmlNode *page, gint *index, ShapeFn fn, gpointer user)
{
  xmlNode *n;

  for (n = cmacs_office_xml_first (page, NULL, NULL);
       n != NULL;
       n = cmacs_office_xml_next (n, NULL, NULL))
    {
      gchar *text;

      /* Speaker notes hang off the page too; step over them entirely. */
      if (g_strcmp0 ((const gchar *) n->name, "notes") == 0)
        continue;

      /* A group is a container, not a shape. */
      if (g_strcmp0 ((const gchar *) n->name, "g") == 0)
        {
          odp_walk_shapes (n, index, fn, user);
          continue;
        }

      if (!odp_is_shape (n))
        continue;

      text = text_of (n, &odf_text);
      if (*text == '\0')
        {
          g_free (text);
          continue;
        }
      fn (n, (*index)++, text, user);
    }
}

static void
odp_collect (xmlNode *shape, gint index, gchar *text, gpointer user)
{
  ShapeCollect *c = user;
  CmacsOfficeBlock *b = g_new0 (CmacsOfficeBlock, 1);

  b->part = g_strdup (c->part);
  b->slide = c->slide;
  b->index = index;
  b->shape = cmacs_office_xml_attr (shape, "name");
  b->id = cmacs_office_xml_attr (shape, "id");
  b->text = text;               /* takes ownership */
  g_ptr_array_add (c->out, b);
}

static gboolean
extract_odp (CmacsOfficePackage *pkg, GPtrArray *out, GError **error)
{
  const gchar *part = cmacs_office_package_main_part (pkg);
  xmlDoc *doc;
  xmlNode *body, *pres, *page;
  gint slide = 0;

  if (part == NULL)
    return TRUE;

  doc = read_xml (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  body = cmacs_office_xml_child (cmacs_office_xml_root (doc),
                                 "body", NS_ODF_OFFICE);
  pres = cmacs_office_xml_child (body, "presentation", NS_ODF_OFFICE);

  for (page = cmacs_office_xml_first (pres, "page", NS_ODF_DRAW);
       page != NULL;
       page = cmacs_office_xml_next (page, "page", NS_ODF_DRAW))
    {
      gint index = 0;
      ShapeCollect ctx;

      slide++;
      ctx.out = out;
      ctx.part = part;
      ctx.slide = slide;
      odp_walk_shapes (page, &index, odp_collect, &ctx);
    }

  xmlFreeDoc (doc);
  return TRUE;
}

/* ------------------------------------------------------------------ */
/* Entry points                                                        */
/* ------------------------------------------------------------------ */

GPtrArray *
cmacs_office_extract_text (CmacsOfficePackage *pkg, GError **error)
{
  GPtrArray *out;
  gboolean ok;

  g_return_val_if_fail (pkg != NULL, NULL);

  out = blocks_new ();
  ok = (cmacs_office_package_family (pkg) == CMACS_OFFICE_FAMILY_ODF)
    ? extract_odt (pkg, out, error)
    : extract_docx (pkg, out, error);

  if (!ok)
    {
      g_ptr_array_unref (out);
      return NULL;
    }
  return out;
}

GPtrArray *
cmacs_office_extract_slides (CmacsOfficePackage *pkg, GError **error)
{
  GPtrArray *out;
  gboolean ok;

  g_return_val_if_fail (pkg != NULL, NULL);

  out = blocks_new ();
  ok = (cmacs_office_package_family (pkg) == CMACS_OFFICE_FAMILY_ODF)
    ? extract_odp (pkg, out, error)
    : extract_pptx (pkg, out, error);

  if (!ok)
    {
      g_ptr_array_unref (out);
      return NULL;
    }
  return out;
}

/* ------------------------------------------------------------------ */
/* Editing                                                             */
/* ------------------------------------------------------------------ */

/* Replacing a paragraph's text.
 *
 * A paragraph also holds what plain text cannot say: pictures, the ends of
 * a comment, footnote references, fields, bookmarks, links.  So its
 * content is not thrown away and written anew.  The new text is compared
 * with the old, and only the words that differ are changed, in the nodes
 * they came from; everything else stays, and stays where it was. */

static void
set_raw_text (xmlNode *n, const gchar *text)
{
  if (n->type == XML_ELEMENT_NODE)
    {
      while (n->children != NULL)
        {
          xmlNode *kid = n->children;

          xmlUnlinkNode (kid);
          xmlFreeNode (kid);
        }
      if (*text != '\0')
        xmlNodeAddContent (n, (const xmlChar *) text);
      /* Without this, Word discards leading and trailing spaces. */
      xmlNodeSetSpacePreserve (n, 1);
    }
  else
    xmlNodeSetContent (n, (const xmlChar *) text);
}

/* Whether a leaf holds characters, rather than being a tab or a break. */
static gboolean
leaf_is_text (const TextLeaf *leaf)
{
  return leaf->node->type != XML_ELEMENT_NODE
    || cmacs_office_xml_is (leaf->node, "t", NS_W);
}

/* The change a run makes to the nesting of fields: a field is a run that
   begins it, its code, its result, and a run that ends it. */
static gint
docx_field_step (xmlNode *run)
{
  xmlNode *f;
  gint step = 0;

  if (!cmacs_office_xml_is (run, "r", NS_W))
    return 0;
  for (f = cmacs_office_xml_first (run, "fldChar", NS_W); f != NULL;
       f = cmacs_office_xml_next (f, "fldChar", NS_W))
    {
      gchar *type = cmacs_office_xml_attr (f, "fldCharType");

      if (g_strcmp0 (type, "begin") == 0)
        step++;
      else if (g_strcmp0 (type, "end") == 0)
        step--;
      g_free (type);
    }
  return step;
}

/* The node to put new text beside so that it is part of the paragraph P
   and not of a link or a field: N itself, or whatever N is inside.
   *PLAIN says that N was not inside anything.  For a field spelled out in
   runs the answer is its last run, or its first when BEFORE. */
static xmlNode *
paragraph_level (xmlNode *p, xmlNode *n, gboolean odf, gboolean before,
                 gboolean *plain)
{
  xmlNode *top = n, *a, *begin = NULL;
  gint depth = 0;

  *plain = TRUE;
  if (odf)
    {
      for (a = n->parent; a != NULL && a != p; a = a->parent)
        if (!cmacs_office_xml_is (a, "span", NS_ODF_TEXT))
          {
            top = a;
            *plain = FALSE;
          }
      return top;
    }

  while (top->parent != NULL && top->parent != p)
    top = top->parent;
  if (!cmacs_office_xml_is (top, "r", NS_W))
    {
      *plain = FALSE;
      return top;
    }

  for (a = p->children; a != NULL && a != top; a = a->next)
    {
      gint step = docx_field_step (a);

      if (depth == 0 && step > 0)
        begin = a;
      depth = MAX (depth + step, 0);
    }
  if (depth == 0)
    return top;

  *plain = FALSE;
  if (before)
    return begin;
  for (a = top; a != NULL; a = a->next)
    {
      depth += docx_field_step (a);
      if (depth <= 0)
        return a;
    }
  return top;                   /* it ends in a later paragraph */
}

/* Remove N, and then what it leaves empty around it.  A link with no text
   is nothing to click on, and a run with only properties is nothing. */
static void
remove_leaf (xmlNode *p, xmlNode *n, gboolean odf)
{
  while (n != NULL && n != p)
    {
      xmlNode *parent = n->parent, *kid;

      xmlUnlinkNode (n);
      xmlFreeNode (n);

      if (parent == p)
        return;
      if (odf)
        {
          if (parent->children != NULL
              || !(cmacs_office_xml_is (parent, "span", NS_ODF_TEXT)
                   || cmacs_office_xml_is (parent, "a", NS_ODF_TEXT)))
            return;
        }
      else
        {
          if (!(cmacs_office_xml_is (parent, "r", NS_W)
                || cmacs_office_xml_is (parent, "hyperlink", NS_W)
                || cmacs_office_xml_is (parent, "ins", NS_W)
                || cmacs_office_xml_is (parent, "smartTag", NS_W)))
            return;
          for (kid = parent->children; kid != NULL; kid = kid->next)
            if (kid->type == XML_ELEMENT_NODE
                && !cmacs_office_xml_is (kid, "rPr", NS_W))
              return;
        }
      n = parent;
    }
}

/* A new, empty place for text: a node beside REF, or P's last. */
static xmlNode *
new_text_node (xmlNode *p, xmlNode *ref, gboolean before, xmlNode *rpr,
               gboolean odf)
{
  xmlNode *fresh = odf ? xmlNewDocText (p->doc, (const xmlChar *) "")
    : xmlNewDocNode (p->doc, p->ns, (const xmlChar *) "r", NULL);
  xmlNode *t = NULL;

  if (!odf)
    {
      if (rpr != NULL)
        xmlAddChild (fresh, xmlDocCopyNode (rpr, p->doc, 1));
      t = xmlNewChild (fresh, p->ns, (const xmlChar *) "t", NULL);
    }
  if (ref == NULL)
    fresh = xmlAddChild (p, fresh);
  else if (before)
    fresh = xmlAddPrevSibling (ref, fresh);
  else
    fresh = xmlAddNextSibling (ref, fresh);
  return odf ? fresh : t;
}

/* Where text goes between the leaves BEFORE and AFTER, either of which may
   be NULL, when neither is text that can simply take it: beside the leaf
   if both are in the same link, field or paragraph, else outside what the
   leaf is in.  *AT is where in the node. */
static xmlNode *
place_text (xmlNode *p, const TextLeaf *before, const TextLeaf *after,
            gboolean odf, gsize *at)
{
  const TextLeaf *leaf = before != NULL ? before : after;
  xmlNode *top, *t;
  gboolean plain, unused;

  *at = 0;
  if (leaf == NULL)
    return new_text_node (p, NULL, FALSE, NULL, odf);

  top = paragraph_level (p, leaf->node, odf, before == NULL, &plain);
  if (!plain
      && (before == NULL || after == NULL
          || paragraph_level (p, after->node, odf, FALSE, &unused) != top))
    return new_text_node (p, top, before == NULL,
                          !odf && leaf->node->parent->parent == p
                          ? cmacs_office_xml_child (leaf->node->parent, "rPr",
                                                    NS_W)
                          : NULL,
                          odf);

  if (before != NULL && leaf_is_text (before))
    {
      *at = before->end - before->start;
      return before->node;
    }
  t = odf ? xmlNewDocText (p->doc, (const xmlChar *) "")
    : xmlNewDocNode (p->doc, p->ns, (const xmlChar *) "t", NULL);
  return before != NULL ? xmlAddNextSibling (leaf->node, t)
    : xmlAddPrevSibling (leaf->node, t);
}

/* Put INS into the text node T at byte AT.  What a run of characters
   cannot hold becomes an element: a tab, a line break and, in ODF, a
   space that would otherwise be folded into the one before it.  FULL is
   the paragraph's whole new text and FROM where INS starts in it. */
static void
insert_text (xmlNode *p, xmlNode *t, gsize at, const gchar *ins,
             const gchar *full, gsize from, gboolean odf)
{
  gchar *have = cmacs_office_xml_text (t);
  GString *seg = g_string_new_len (have, (gssize) at);
  gchar *rest = g_strconcat (ins, odf ? g_strdelimit (have + at, "\t\r\n", ' ')
                             : have + at, NULL);
  GPtrArray *pieces = g_ptr_array_new ();
  gsize special = odf ? strlen (rest) : strlen (ins);
  gboolean first = TRUE;
  gsize i;

  for (i = 0; ; i++)
    {
      gchar c = rest[i];
      const gchar *name = NULL;

      if (i < special && c == '\t')
        name = "tab";
      else if (i < special && c == '\n')
        name = odf ? "line-break" : "br";
      else if (odf && c == ' '
               && (from + i == 0 || g_ascii_isspace (full[from + i - 1])
                   || full[from + i + 1] == '\0'))
        name = "s";

      if (name == NULL && c != '\0')
        {
          g_string_append_c (seg, c);
          continue;
        }

      if (first)
        set_raw_text (t, seg->str);
      else if (seg->len > 0)
        {
          xmlNode *more = odf
            ? xmlNewDocText (p->doc, (const xmlChar *) "")
            : xmlNewDocNode (p->doc, t->ns, (const xmlChar *) "t", NULL);

          set_raw_text (more, seg->str);
          g_ptr_array_add (pieces, more);
        }
      first = FALSE;
      g_string_truncate (seg, 0);
      if (name == NULL)
        break;
      g_ptr_array_add (pieces, xmlNewDocNode (p->doc, p->ns,
                                              (const xmlChar *) name, NULL));
    }

  /* Last first, each right after T: libxml2 joins a text node to the one
     that follows it, and in this order that is what should follow. */
  for (i = pieces->len; i > 0; i--)
    xmlAddNextSibling (t, g_ptr_array_index (pieces, i - 1));

  g_ptr_array_free (pieces, TRUE);
  g_string_free (seg, TRUE);
  g_free (rest);
  g_free (have);
}

static void
set_spaces (xmlNode *s, gsize count)
{
  gchar num[32];

  g_snprintf (num, sizeof num, "%" G_GSIZE_FORMAT, count);
  xmlSetNsProp (s, s->ns, (const xmlChar *) "c", (const xmlChar *) num);
}

/* See that no text:s of P has byte AT of the text in its middle: one that
   does becomes two. */
static void
split_spaces (xmlNode *p, gsize at)
{
  GString *text = g_string_new (NULL);
  GArray *leaves = g_array_new (FALSE, FALSE, sizeof (TextLeaf));
  guint i;

  collect_text (p, &odt_text, text, leaves);
  for (i = 0; i < leaves->len; i++)
    {
      const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);

      if (!leaf_is_text (leaf) && leaf->start < at && at < leaf->end)
        {
          xmlNode *rest = xmlCopyNode (leaf->node, 1);

          set_spaces (leaf->node, at - leaf->start);
          set_spaces (rest, leaf->end - at);
          xmlAddNextSibling (leaf->node, rest);
          break;
        }
    }
  g_array_free (leaves, TRUE);
  g_string_free (text, TRUE);
}

/* Replace bytes FROM to TO of the text of P with INS. */
static void
change_text (xmlNode *p, gsize from, gsize to, const gchar *ins, gboolean odf)
{
  GString *old = g_string_new (NULL);
  GArray *leaves = g_array_new (FALSE, FALSE, sizeof (TextLeaf));
  gsize at = 0;
  xmlNode *target = NULL;
  gchar *full;
  gint ranked = 0;
  guint i;

  if (odf)
    {
      split_spaces (p, from);
      split_spaces (p, to);
    }
  collect_text (p, odf ? &odt_text : &docx_text, old, leaves);
  full = g_strdup_printf ("%.*s%s%s", (int) from, old->str, ins,
                          old->str + to);

  /* Where the new text goes: into text it replaces a part of, else onto
     the end of what it follows, else before what it precedes.  Text that
     is directly in the paragraph is preferred to text in a link or a
     field, which would make the new text part of the link, or have it
     overwritten when the field is next worked out. */
  for (i = 0; i < leaves->len; i++)
    {
      const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);
      gboolean plain, in;
      gint rank;

      if (!leaf_is_text (leaf) || leaf->end == leaf->start)
        continue;
      paragraph_level (p, leaf->node, odf, FALSE, &plain);
      in = from < to ? (leaf->start < to && leaf->end > from)
        : (leaf->start < from && leaf->end > from);
      if (in)
        rank = plain ? 5 : 4;
      else if (plain && leaf->end == from)
        rank = 3;
      else if (plain && leaf->start == to)
        rank = 2;
      else
        continue;
      if (rank > ranked)
        {
          ranked = rank;
          target = leaf->node;
          at = MIN (MAX (from, leaf->start), leaf->end) - leaf->start;
        }
    }

  if (target == NULL && *ins != '\0')
    {
      const TextLeaf *before = NULL, *after = NULL;

      for (i = 0; i < leaves->len; i++)
        {
          const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);

          if (leaf->start == leaf->end)
            continue;
          if (leaf->end <= from)
            before = leaf;
          else if (after == NULL)
            after = leaf;
        }
      target = place_text (p, before, after, odf, &at);
    }

  /* Take the old text out ... */
  for (i = 0; i < leaves->len; i++)
    {
      const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);
      gsize a = MAX (from, leaf->start), b = MIN (to, leaf->end);

      if (a < b && leaf_is_text (leaf))
        {
          gchar *have = cmacs_office_xml_text (leaf->node);
          gchar *kept = g_strdup_printf ("%.*s%s", (int) (a - leaf->start),
                                         have, have + (b - leaf->start));

          set_raw_text (leaf->node, kept);
          g_free (kept);
          g_free (have);
        }
    }

  /* ... put the new in ... */
  if (target != NULL)
    insert_text (p, target, at, ins, full, from, odf);

  /* ... and clear away what is left with nothing in it.  TARGET is one of
     the leaves, or new, and then not empty. */
  for (i = 0; i < leaves->len; i++)
    {
      const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);

      if (leaf_is_text (leaf))
        {
          gchar *have = cmacs_office_xml_text (leaf->node);
          gboolean empty = *have == '\0' && leaf->end > leaf->start;

          g_free (have);
          if (empty)
            remove_leaf (p, leaf->node, odf);
        }
      else if (from <= leaf->start && to >= leaf->end)
        remove_leaf (p, leaf->node, odf);
    }

  /* In ODF a space right after another is no space, unless it is spelled
     out; what follows the change may begin with one that has just come to
     stand there. */
  at = from + strlen (ins);
  if (odf && at > 0 && full[at] == ' ' && g_ascii_isspace (full[at - 1]))
    {
      g_string_truncate (old, 0);
      g_array_set_size (leaves, 0);
      collect_text (p, &odt_text, old, leaves);
      for (i = 0; i < leaves->len; i++)
        {
          const TextLeaf *leaf = &g_array_index (leaves, TextLeaf, i);

          if (leaf->start == at && leaf->end > at && leaf_is_text (leaf))
            {
              insert_text (p, leaf->node, 0, "", full, at, TRUE);
              break;
            }
        }
    }

  g_free (full);
  g_array_free (leaves, TRUE);
  g_string_free (old, TRUE);
}

/* A stretch of a string, in bytes. */
typedef struct
{
  gsize start, end;
} Span;

static gboolean
word_char (gchar c)
{
  return g_ascii_isalnum (c) || (guchar) c >= 0x80;
}

/* The words of TEXT, as Spans. */
static GArray *
words_of (const gchar *text)
{
  GArray *out = g_array_new (FALSE, FALSE, sizeof (Span));
  gsize i = 0;

  while (text[i] != '\0')
    {
      Span w;

      while (text[i] != '\0' && !word_char (text[i]))
        i++;
      if (text[i] == '\0')
        break;
      w.start = i;
      while (word_char (text[i]))
        i++;
      w.end = i;
      g_array_append_val (out, w);
    }
  return out;
}

static gboolean
same_word (const gchar *a, const Span *wa, const gchar *b, const Span *wb)
{
  return wa->end - wa->start == wb->end - wb->start
    && memcmp (a + wa->start, b + wb->start, wa->end - wa->start) == 0;
}

/* Paragraphs whose word counts multiply to more than this are compared
   from the ends inwards only. */
#define MAX_WORD_PAIRS (4 * 1024 * 1024)

/* Pair the words OLD and TEXT have in common, in order: the longest such
   list.  Returns the spans in OLD, and those in TEXT in *THERE. */
static GArray *
common_words (const gchar *old, const gchar *text, GArray **there)
{
  GArray *a = words_of (old), *b = words_of (text);
  GArray *here = g_array_new (FALSE, FALSE, sizeof (Span));
  gsize n = a->len, m = b->len, i, j;
  guint32 *best = NULL;

  *there = g_array_new (FALSE, FALSE, sizeof (Span));
  if (n > 0 && m > 0 && n <= MAX_WORD_PAIRS / m)
    best = g_try_new0 (guint32, (n + 1) * (m + 1));
  if (best != NULL)
    {
#define BEST(i, j) best[(i) * (m + 1) + (j)]
#define WORD(x, i) (&g_array_index (x, Span, i))
      for (i = n; i-- > 0;)
        for (j = m; j-- > 0;)
          BEST (i, j) = same_word (old, WORD (a, i), text, WORD (b, j))
            ? BEST (i + 1, j + 1) + 1
            : MAX (BEST (i + 1, j), BEST (i, j + 1));
      for (i = j = 0; i < n && j < m;)
        if (same_word (old, WORD (a, i), text, WORD (b, j)))
          {
            g_array_append_vals (here, WORD (a, i++), 1);
            g_array_append_vals (*there, WORD (b, j++), 1);
          }
        else if (BEST (i + 1, j) >= BEST (i, j + 1))
          i++;
        else
          j++;
#undef WORD
#undef BEST
      g_free (best);
    }
  g_array_free (a, TRUE);
  g_array_free (b, TRUE);
  return here;
}

/* Whether TEXT can be cut at I without cutting a word, or a character. */
static gboolean
between_words (const gchar *text, gsize i)
{
  return i == 0 || !word_char (text[i - 1]) || !word_char (text[i]);
}

/* Make P read TEXT.  FALSE when it already does.
 *
 * What the two have in common word for word is not touched, so a rewrite
 * that keeps the words around a link or a field keeps that too. */
static gboolean
set_paragraph_text (xmlNode *p, const gchar *text, gboolean odf)
{
  const gchar *full = text != NULL ? text : "";
  gchar *old = text_of (p, odf ? &odt_text : &docx_text);
  GArray *here, *there;
  Span a = { 0, strlen (old) }, b = { 0, strlen (full) };
  guint i;

  if (strcmp (old, full) == 0)
    {
      g_free (old);
      return FALSE;
    }

  /* From the last difference to the first, so that a change does not move
     the ones still to be made. */
  here = common_words (old, full, &there);
  for (i = here->len + 1; i-- > 0;)
    {
      gchar *ins;

      a.start = i > 0 ? g_array_index (here, Span, i - 1).end : 0;
      b.start = i > 0 ? g_array_index (there, Span, i - 1).end : 0;

      while (a.start < a.end && b.start < b.end
             && old[a.start] == full[b.start])
        a.start++, b.start++;
      while (!between_words (old, a.start) || !between_words (full, b.start))
        a.start--, b.start--;
      while (a.end > a.start && b.end > b.start
             && old[a.end - 1] == full[b.end - 1])
        a.end--, b.end--;
      while (!between_words (old, a.end) || !between_words (full, b.end))
        a.end++, b.end++;

      if (a.start < a.end || b.start < b.end)
        {
          ins = g_strndup (full + b.start, b.end - b.start);
          change_text (p, a.start, a.end, ins, odf);
          g_free (ins);
        }
      if (i > 0)
        {
          a.end = g_array_index (here, Span, i - 1).start;
          b.end = g_array_index (there, Span, i - 1).start;
        }
    }

  g_array_free (here, TRUE);
  g_array_free (there, TRUE);
  g_free (old);
  return TRUE;
}

static gboolean
queue_part (CmacsOfficePackage *pkg, const gchar *part, xmlDoc *doc,
            GError **error)
{
  gsize len = 0;
  guint8 *bytes = cmacs_office_xml_serialize (doc, &len, error);
  gboolean ok;

  if (bytes == NULL)
    return FALSE;

  ok = cmacs_office_zip_set_part (cmacs_office_package_zip (pkg), part,
                                  bytes, len, error);
  g_free (bytes);
  return ok;
}

gboolean
cmacs_office_extract_set_block (CmacsOfficePackage *pkg, const gchar *id,
                                gint index, const gchar *text, GError **error)
{
  const gchar *part = cmacs_office_package_main_part (pkg);
  gboolean odf = (cmacs_office_package_family (pkg) == CMACS_OFFICE_FAMILY_ODF);
  CmacsOfficeKind kind = cmacs_office_package_kind (pkg);
  BlockCtx ctx = { NULL, id, index, NULL, odf ? "id" : "paraId" };
  xmlDoc *doc;
  xmlNode *container;
  gint walked = 0;
  guint64 size = 0;
  gboolean ok;

  g_return_val_if_fail (pkg != NULL, FALSE);

  if (kind != CMACS_OFFICE_KIND_TEXT)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "this document is not a word processing document");
      return FALSE;
    }
  if (part == NULL)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "the document body could not be located");
      return FALSE;
    }

  /* Editing needs the whole part as a tree; refuse before inflating
     rather than after, the same way the spreadsheet editor does. */
  if (cmacs_office_zip_part_size (cmacs_office_package_zip (pkg), part,
                                  &size, NULL)
      && size > CMACS_OFFICE_MAX_EDIT_DOM)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR,
                   CMACS_OFFICE_ZIP_ERROR_TOO_LARGE,
                   "%s is %" G_GUINT64_FORMAT " bytes; editing needs the part "
                   "in memory and the limit is %" G_GUINT64_FORMAT,
                   part, size, CMACS_OFFICE_MAX_EDIT_DOM);
      return FALSE;
    }

  doc = read_xml (pkg, part, error);
  if (doc == NULL)
    return FALSE;

  if (odf)
    {
      xmlNode *body = cmacs_office_xml_child (cmacs_office_xml_root (doc),
                                              "body", NS_ODF_OFFICE);

      container = cmacs_office_xml_child (body, "text", NS_ODF_OFFICE);
      odf_walk (container, part, &walked, find_block, &ctx);
    }
  else
    {
      container = cmacs_office_xml_child (cmacs_office_xml_root (doc),
                                          "body", NS_W);
      docx_walk (container, part, &walked, find_block, &ctx);
    }

  /* An id that no longer resolves falls back to the ordinal, which is
     the whole reason both are recorded. */
  if (ctx.found == NULL && id != NULL && index >= 0)
    {
      ctx.want_id = NULL;
      walked = 0;
      if (odf)
        odf_walk (container, part, &walked, find_block, &ctx);
      else
        docx_walk (container, part, &walked, find_block, &ctx);
    }

  if (ctx.found == NULL)
    {
      xmlFreeDoc (doc);
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "no block with id %s or index %d",
                   id ? id : "(none)", index);
      return FALSE;
    }

  /* Text that is already there leaves nothing to write, and the part as
     it was. */
  if (!set_paragraph_text (ctx.found, text, odf))
    {
      xmlFreeDoc (doc);
      return TRUE;
    }

  ok = queue_part (pkg, part, doc, error);
  xmlFreeDoc (doc);
  return ok;
}

void
cmacs_office_extract_odf_set_paragraph (xmlNode *p, const gchar *text)
{
  set_paragraph_text (p, text, TRUE);
}

/* Replace a shape's text body with one run carrying TEXT.  FALSE when
 * the shape has no one text body to replace: a table's text is one body
 * per cell, and putting TEXT into the first of them would be an edit
 * nobody asked for.
 *
 * PresentationML nests text two levels deeper than WordprocessingML --
 * shape, txBody, paragraph, run -- so the first paragraph is reused and
 * the rest are dropped, which is what "the shape now says this" means. */
static gboolean
pptx_set_shape_text (xmlNode *sp, const gchar *text)
{
  xmlNode *body = cmacs_office_xml_find (sp, "txBody", NULL);
  xmlNode *para, *kid, *rpr = NULL, *run;

  if (body == NULL || cmacs_office_xml_is (sp, "graphicFrame", NS_P))
    return FALSE;

  para = cmacs_office_xml_first (body, "p", NULL);
  if (para == NULL)
    return FALSE;

  /* Drop every paragraph after the first. */
  {
    xmlNode *extra = cmacs_office_xml_next (para, "p", NULL);

    while (extra != NULL)
      {
        xmlNode *next = cmacs_office_xml_next (extra, "p", NULL);

        xmlUnlinkNode (extra);
        xmlFreeNode (extra);
        extra = next;
      }
  }

  /* Clear the first paragraph, salvaging its run properties so the
     replacement keeps the shape's font rather than reverting. */
  kid = para->children;
  while (kid != NULL)
    {
      xmlNode *next = kid->next;

      if (rpr == NULL && cmacs_office_xml_is (kid, "r", NULL))
        {
          xmlNode *found = cmacs_office_xml_child (kid, "rPr", NULL);

          if (found != NULL)
            rpr = xmlCopyNode (found, 1);
        }
      if (cmacs_office_xml_is (kid, "pPr", NULL))
        {
          kid = next;
          continue;
        }
      xmlUnlinkNode (kid);
      xmlFreeNode (kid);
      kid = next;
    }

  if (text == NULL || *text == '\0')
    {
      if (rpr != NULL)
        xmlFreeNode (rpr);
      return TRUE;
    }

  run = xmlNewChild (para, para->ns, (const xmlChar *) "r", NULL);
  if (rpr != NULL)
    xmlAddChild (run, rpr);
  xmlNewTextChild (run, para->ns, (const xmlChar *) "t",
                   (const xmlChar *) text);
  return TRUE;
}

gboolean
cmacs_office_extract_set_slide_text (CmacsOfficePackage *pkg, gint slide,
                                     gint index, const gchar *text,
                                     GError **error)
{
  gboolean odf = (cmacs_office_package_family (pkg) == CMACS_OFFICE_FAMILY_ODF);
  xmlDoc *doc = NULL;
  gchar *part = NULL;
  xmlNode *target = NULL;
  gboolean ok;

  g_return_val_if_fail (pkg != NULL, FALSE);

  if (cmacs_office_package_kind (pkg) != CMACS_OFFICE_KIND_SLIDES)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "this document is not a presentation");
      return FALSE;
    }
  if (slide < 1 || index < 0)
    {
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_BAD_NAME,
                   "slides are 1-based and shape indices 0-based; got %d/%d",
                   slide, index);
      return FALSE;
    }

  if (odf)
    {
      xmlNode *body, *pres, *page;
      gint n = 0;

      part = g_strdup (cmacs_office_package_main_part (pkg));
      doc = part ? read_xml (pkg, part, error) : NULL;
      if (doc == NULL)
        {
          g_free (part);
          return FALSE;
        }

      body = cmacs_office_xml_child (cmacs_office_xml_root (doc),
                                     "body", NS_ODF_OFFICE);
      pres = cmacs_office_xml_child (body, "presentation", NS_ODF_OFFICE);
      for (page = cmacs_office_xml_first (pres, "page", NS_ODF_DRAW);
           page != NULL;
           page = cmacs_office_xml_next (page, "page", NS_ODF_DRAW))
        if (++n == slide)
          break;

      if (page != NULL)
        {
          /* The SAME walker extraction uses, so shape N here is shape N
             there -- indices that disagreed would edit the wrong box. */
          ShapeFind find = { index, NULL };
          gint k = 0;

          odp_walk_shapes (page, &k, shape_find, &find);
          target = find.found;
        }

      if (target != NULL)
        {
          /* A draw:frame wraps its text in a draw:text-box; a
             draw:custom-shape holds text:p directly. */
          xmlNode *box = cmacs_office_xml_find (target, "text-box", NULL);
          xmlNode *para = cmacs_office_xml_first (box ? box : target,
                                                  "p", NS_ODF_TEXT);

          if (para != NULL)
            {
              xmlNode *extra = cmacs_office_xml_next (para, "p", NS_ODF_TEXT);

              while (extra != NULL)
                {
                  xmlNode *next = cmacs_office_xml_next (extra, "p", NS_ODF_TEXT);

                  xmlUnlinkNode (extra);
                  xmlFreeNode (extra);
                  extra = next;
                }
              set_paragraph_text (para, text, TRUE);
            }
          else
            target = NULL;
        }
    }
  else
    {
      GPtrArray *parts = pptx_slide_parts (pkg, error);
      xmlNode *tree;
      ShapeFind find = { index, NULL };
      gint k = 0;

      if (parts == NULL)
        return FALSE;
      if ((guint) slide > parts->len)
        {
          g_ptr_array_unref (parts);
          g_set_error (error, CMACS_OFFICE_ZIP_ERROR,
                       CMACS_OFFICE_ZIP_ERROR_NO_PART,
                       "no slide %d", slide);
          return FALSE;
        }

      part = g_strdup (g_ptr_array_index (parts, slide - 1));
      g_ptr_array_unref (parts);

      doc = read_xml (pkg, part, error);
      if (doc == NULL)
        {
          g_free (part);
          return FALSE;
        }

      tree = cmacs_office_xml_find (cmacs_office_xml_root (doc), "spTree", NS_P);
      pptx_walk_shapes (tree, &k, shape_find, &find);
      target = find.found;

      if (target != NULL && !pptx_set_shape_text (target, text))
        {
          xmlFreeDoc (doc);
          g_free (part);
          g_set_error (error, CMACS_OFFICE_ZIP_ERROR,
                       CMACS_OFFICE_ZIP_ERROR_NO_PART,
                       "shape %d on slide %d is a table, a chart or a "
                       "picture; its text cannot be replaced as a whole",
                       index, slide);
          return FALSE;
        }
    }

  if (target == NULL)
    {
      if (doc != NULL)
        xmlFreeDoc (doc);
      g_free (part);
      g_set_error (error, CMACS_OFFICE_ZIP_ERROR, CMACS_OFFICE_ZIP_ERROR_NO_PART,
                   "no text shape %d on slide %d", index, slide);
      return FALSE;
    }

  ok = queue_part (pkg, part, doc, error);
  xmlFreeDoc (doc);
  g_free (part);
  return ok;
}

GPtrArray *
cmacs_office_extract (CmacsOfficePackage *pkg, GError **error)
{
  g_return_val_if_fail (pkg != NULL, NULL);

  switch (cmacs_office_package_kind (pkg))
    {
    case CMACS_OFFICE_KIND_TEXT:
      return cmacs_office_extract_text (pkg, error);
    case CMACS_OFFICE_KIND_SLIDES:
      return cmacs_office_extract_slides (pkg, error);
    case CMACS_OFFICE_KIND_SHEET:
    case CMACS_OFFICE_KIND_UNKNOWN:
    default:
      /* Not an error: a spreadsheet extracts through the cell reader,
         and an unrecognised package simply has no blocks. */
      return blocks_new ();
    }
}

#endif /* HAVE_CMACS_OFFICE */
