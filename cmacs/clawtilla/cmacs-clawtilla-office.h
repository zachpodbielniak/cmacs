/* Clawtilla fleet client for CMacs -- the drawn office in a libregnum view.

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

#ifndef CMACS_CLAWTILLA_OFFICE_H
#define CMACS_CLAWTILLA_OFFICE_H

#include <stdint.h>
#include <glib.h>
#include <gmodule.h>

#include "cmacs-libregnum-guest.h"

/* The drawn office, hosted in a view as a guest.

   cmacs-clawtilla-office.c sees clawtilla and libregnum and never
   lisp.h; cmacs-clawtilla-office-defuns.c the reverse.  */

typedef struct CmacsClawtOffice CmacsClawtOffice;

extern const CmacsLibregnumGuest cmacs_clawt_office_guest;

/* Somebody in the office was clicked.  Called from the render path, so
   the handler must not run Lisp: it defers.  */
typedef void (*CmacsClawtOfficeClicked) (gpointer token, const char *agent);

/* An office following the daemon HANDLE is connected to, drawing WORLD or
   the configured one.  NULL with *ERROR (freed by the caller) when there
   is no such connection.  */
extern CmacsClawtOffice *cmacs_clawt_office_new (uint64_t handle,
                                                 const char *world,
                                                 CmacsClawtOfficeClicked clicked,
                                                 gpointer token,
                                                 char **error);

/* A key a camera binding uses, held for as long as a key repeat lasts. */
extern bool cmacs_clawt_office_key (CmacsClawtOffice *self, unsigned key,
                                    bool shift);
extern bool cmacs_clawt_office_dismiss (CmacsClawtOffice *self);
extern void cmacs_clawt_office_set_mode (CmacsClawtOffice *self, bool three_d);
extern bool cmacs_clawt_office_mode_3d (CmacsClawtOffice *self);
extern bool cmacs_clawt_office_has_3d (CmacsClawtOffice *self);
extern bool cmacs_clawt_office_set_zoom (CmacsClawtOffice *self,
                                         const char *nick);
extern bool cmacs_clawt_office_set_usage (CmacsClawtOffice *self,
                                          const char *nick);
extern void cmacs_clawt_office_focus (CmacsClawtOffice *self, const char *id);
extern unsigned cmacs_clawt_office_people (CmacsClawtOffice *self);
/* What the scene is saying, or NULL.  */
extern const char *cmacs_clawt_office_status (CmacsClawtOffice *self);
/* True while anybody is moving or anything is still loading.  */
extern bool cmacs_clawt_office_moving (CmacsClawtOffice *self);
extern uint64_t cmacs_clawt_office_frames (CmacsClawtOffice *self);

/* Where world adapters may be loaded from; NULL for nowhere.  */
extern void cmacs_clawt_office_set_adapter_dir (const char *dir);
extern GModule *cmacs_clawt_office_module_open (const gchar *path,
                                                GModuleFlags flags);

#endif /* CMACS_CLAWTILLA_OFFICE_H */
