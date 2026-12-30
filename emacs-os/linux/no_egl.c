/* A libEGL without a graphics card, for the web window of Emacs OS.

   WebKitGTK ends when there is no EGL display, also when it draws without the
   graphics card.  The driver of the host is built for the libraries of the
   host, so it cannot be used here.  This has a display that starts and offers
   nothing: no configuration, no context, no extension.  */

#include <stddef.h>
#include <stdint.h>
#include <string.h>

enum { SUCCESS = 0x3000, BAD_ALLOC = 0x3003, BAD_CONFIG = 0x3005 };
enum { VENDOR = 0x3053, VERSION = 0x3054, EXTENSIONS = 0x3055, CLIENT_APIS = 0x308D };

static char display;
static __thread int32_t error = SUCCESS;

#define EXPORT __attribute__ ((visibility ("default")))

/* What cannot be had here: the caller gets zero, which stands for "no", and an error.  */
#define NONE(name) EXPORT void *name (void) { error = BAD_ALLOC; return NULL; }

EXPORT void *eglGetDisplay (void *native) { error = SUCCESS; return &display; }
EXPORT void *eglGetPlatformDisplay (uint32_t platform, void *native, const intptr_t *a) { error = SUCCESS; return &display; }
EXPORT void *eglGetPlatformDisplayEXT (uint32_t platform, void *native, const int32_t *a) { error = SUCCESS; return &display; }

EXPORT uint32_t
eglInitialize (void *d, int32_t *major, int32_t *minor)
{
  if (major)
    *major = 1;
  if (minor)
    *minor = 5;
  error = SUCCESS;
  return 1;
}

EXPORT const char *
eglQueryString (void *d, int32_t name)
{
  error = SUCCESS;
  return name == VERSION ? "1.5" : name == VENDOR ? "Emacs OS, no graphics card" : name == CLIENT_APIS ? "OpenGL_ES" : "";
}

EXPORT int32_t
eglGetError (void)
{
  int32_t e = error;
  error = SUCCESS;
  return e;
}

static uint32_t
no_configs (int32_t *count)
{
  if (count)
    *count = 0;
  error = SUCCESS;
  return 1;
}

EXPORT uint32_t eglGetConfigs (void *d, void **configs, int32_t size, int32_t *count) { return no_configs (count); }
EXPORT uint32_t eglChooseConfig (void *d, const int32_t *a, void **configs, int32_t size, int32_t *count) { return no_configs (count); }

EXPORT uint32_t eglTerminate (void *d) { return 1; }
EXPORT uint32_t eglReleaseThread (void) { return 1; }
EXPORT uint32_t eglBindAPI (uint32_t api) { return 1; }
EXPORT uint32_t eglQueryAPI (void) { return 0x30A0; }
EXPORT uint32_t eglSwapInterval (void *d, int32_t n) { return 1; }

/* Letting go of everything works; there is never anything current.  */
EXPORT uint32_t eglMakeCurrent (void *d, void *draw, void *read, void *context) { return context == NULL; }
EXPORT void *eglGetCurrentContext (void) { return NULL; }
EXPORT void *eglGetCurrentSurface (int32_t which) { return NULL; }
EXPORT void *eglGetCurrentDisplay (void) { return NULL; }

NONE (eglGetConfigAttrib)
NONE (eglCreateContext)
NONE (eglDestroyContext)
NONE (eglQueryContext)
NONE (eglCreateWindowSurface)
NONE (eglCreatePlatformWindowSurface)
NONE (eglCreatePixmapSurface)
NONE (eglCreatePlatformPixmapSurface)
NONE (eglCreatePbufferSurface)
NONE (eglCreatePbufferFromClientBuffer)
NONE (eglDestroySurface)
NONE (eglQuerySurface)
NONE (eglSurfaceAttrib)
NONE (eglBindTexImage)
NONE (eglReleaseTexImage)
NONE (eglSwapBuffers)
NONE (eglCopyBuffers)
NONE (eglWaitClient)
NONE (eglWaitGL)
NONE (eglWaitNative)
NONE (eglCreateSync)
NONE (eglDestroySync)
NONE (eglClientWaitSync)
NONE (eglGetSyncAttrib)
NONE (eglWaitSync)
NONE (eglCreateImage)
NONE (eglDestroyImage)

EXPORT void *
eglGetProcAddress (const char *name)
{
  static const struct { const char *name; void *function; } known[] = {
    { "eglGetDisplay", eglGetDisplay }, { "eglGetPlatformDisplay", eglGetPlatformDisplay },
    { "eglGetPlatformDisplayEXT", eglGetPlatformDisplayEXT }, { "eglInitialize", eglInitialize },
    { "eglQueryString", eglQueryString }, { "eglGetError", eglGetError }
  };
  for (size_t i = 0; i < sizeof known / sizeof *known; i++)
    if (!strcmp (name, known[i].name))
      return known[i].function;
  return NULL;
}
