/* Core C primitives and portable runtime helpers for Emacs OS.

Copyright (C) 2026 Free Software Foundation, Inc.

This file is part of Emacs OS, a fork of GNU Emacs.

GNU Emacs is free software: you can redistribute it and/or modify
it under the terms of the GNU General Public License as published by
the Free Software Foundation, either version 3 of the License, or (at
your option) any later version.

GNU Emacs is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
GNU General Public License for more details.  */

#include <config.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#include "lisp.h"
#include "coding.h"

#define EMACS_OS_VERSION_STRING "0.3.0"

DEFUN ("emacs-os-version", Femacs_os_version, Semacs_os_version, 0, 0, 0,
       doc: /* Return the Emacs OS distribution version string.  */)
  (void)
{
  return build_string (EMACS_OS_VERSION_STRING);
}

DEFUN ("emacs-os-runtime-info", Femacs_os_runtime_info, Semacs_os_runtime_info,
       0, 0, 0,
       doc: /* Return an alist describing Emacs OS compile-time and portable runtime state.  */)
  (void)
{
  const char *root = getenv ("EMACS_OS_ROOT");
  const char *data = getenv ("EMACS_OS_DATA");
  const char *daemon = getenv ("EMACS_OS_DAEMON_BIN");

  Lisp_Object res = Qnil;
  res = Fcons (Fcons (intern_c_string ("version"),
                      build_string (EMACS_OS_VERSION_STRING)), res);
  res = Fcons (Fcons (intern_c_string ("portable-root"),
                      root ? build_string (root) : Qnil), res);
  res = Fcons (Fcons (intern_c_string ("data-dir"),
                      data ? build_string (data) : Qnil), res);
  res = Fcons (Fcons (intern_c_string ("daemon-bin"),
                      daemon ? build_string (daemon) : Qnil), res);
#ifdef HAVE_WINDOW_SYSTEM
  res = Fcons (Fcons (intern_c_string ("gui-compiled"), Qt), res);
#else
  res = Fcons (Fcons (intern_c_string ("gui-compiled"), Qnil), res);
#endif
#ifdef HAVE_XWIDGETS
  res = Fcons (Fcons (intern_c_string ("xwidgets-compiled"), Qt), res);
#else
  res = Fcons (Fcons (intern_c_string ("xwidgets-compiled"), Qnil), res);
#endif
#ifdef HAVE_SQLITE3
  res = Fcons (Fcons (intern_c_string ("sqlite-compiled"), Qt), res);
#else
  res = Fcons (Fcons (intern_c_string ("sqlite-compiled"), Qnil), res);
#endif
#ifdef HAVE_TREE_SITTER
  res = Fcons (Fcons (intern_c_string ("treesit-compiled"), Qt), res);
#else
  res = Fcons (Fcons (intern_c_string ("treesit-compiled"), Qnil), res);
#endif
#ifdef HAVE_NATIVE_COMP
  res = Fcons (Fcons (intern_c_string ("native-comp-compiled"), Qt), res);
#else
  res = Fcons (Fcons (intern_c_string ("native-comp-compiled"), Qnil), res);
#endif
  return Fnreverse (res);
}

void
syms_of_emacs_os (void)
{
  defsubr (&Semacs_os_version);
  defsubr (&Semacs_os_runtime_info);
}
