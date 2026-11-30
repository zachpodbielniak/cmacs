/* Clawtilla fleet client for CMacs -- the condition model, compiled from clawtilla.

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

#ifdef HAVE_CMACS_CLAWTILLA

/* clawtilla keeps this model with its lrg client and its GTK client
   links it from there, so it is in neither libclawt nor any archive.
   It includes no libregnum header.  Compiled here from the submodule
   rather than copied: a copy is a second client's opinion.

   A wrapper, and not the file itself on the object list, because
   cmacs-symlinks names objects by basename under cmacs/.  */
#include "lrg-condition-model.c"

#endif /* HAVE_CMACS_CLAWTILLA */
