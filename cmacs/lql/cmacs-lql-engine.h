/* cmacs-lql-engine.h --- shared by the LQL files that include <lql.h>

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

SPDX-License-Identifier: AGPL-3.0-or-later

   Never include this beside lisp.h.  */

#ifndef CMACS_LQL_ENGINE_H
#define CMACS_LQL_ENGINE_H

#include <lql.h>

G_BEGIN_DECLS

extern void cmacs_lql_json_append_string (GString *out, const gchar *s);

extern LqlTable *cmacs_lql_table_from_columns (const gchar *columns_json,
                                               GError **error);

extern LqlValue *cmacs_lql_coerce_value (LqlValue *v, LqlValueType type);

G_END_DECLS

#endif /* CMACS_LQL_ENGINE_H */
