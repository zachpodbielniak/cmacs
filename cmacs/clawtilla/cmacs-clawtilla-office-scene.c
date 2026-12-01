/* Clawtilla fleet client for CMacs -- the office scene, compiled from clawtilla.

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

#include <config.h>

#ifdef HAVE_CMACS_CLAWTILLA_OFFICE

#include <stdbool.h>
#include <gmodule.h>

#include "cmacs-clawtilla-office.h"

/* The scene loads a world adapter -- native code -- whose NAME comes from
   the world the daemon describes, out of the user's data directory or
   clawtilla's plugin directory, and does not check the name again on
   this side.  A daemon on another machine is not something this process
   should take the name of a library from.  So the one call that loads is
   replaced: a module opens only from the directory the user set, and
   none is set by default.  */
#define g_module_open(path, flags) cmacs_clawt_office_module_open (path, flags)

/* Where an installed clawtilla keeps its plugins; not a place this
   process loads from (see above), and it must be defined to compile.  */
#ifndef CLAWT_PLUGIN_DIR
# define CLAWT_PLUGIN_DIR "/nonexistent/clawtilla/plugins"
#endif

#include "office-scene.c"

#endif /* HAVE_CMACS_CLAWTILLA_OFFICE */
