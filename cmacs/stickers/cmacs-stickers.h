/* cmacs-stickers.h -- per-file entry points of the stickers subsystem.

Copyright (C) 2026  Zach Podbielniak

This file is part of cmacs.

cmacs is free software: you can redistribute it and/or modify it
under the terms of the GNU Affero General Public License as published
by the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

cmacs is distributed in the hope that it will be useful, but WITHOUT
ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
FITNESS FOR A PARTICULAR PURPOSE.  See the GNU Affero General Public
License for more details.

You should have received a copy of the GNU Affero General Public
License along with cmacs.  If not, see <https://www.gnu.org/licenses/>.  */

/* The subsystem's top-level syms_of_cmacs_stickers is declared in
   src/lisp.h; the per-file ones are declared here, and only here
   (AGENTS.md: one header each, or -Wredundant-decls). */

#ifndef CMACS_STICKERS_H
#define CMACS_STICKERS_H

/* The emoji index (cmacs-emoji-defuns.c), called from
   syms_of_cmacs_stickers. */
extern void syms_of_cmacs_stickers_emoji (void);

#endif /* CMACS_STICKERS_H */
