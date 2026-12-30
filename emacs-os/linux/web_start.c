/* Start the web window of Emacs OS on Linux with the bundled libraries.

   One static program under three names, so that it runs on every distribution:

   bin/emacs-os-webview URL PROFILE X,Y,W,H TITLE
       Open a window and live as long as it does; killing this program closes
       the window.  All windows of a PROFILE belong to one server, which this
       starts when there is none, so that they share cookies.
   bin/emacs-os-webview --quit PROFILE
       End the server of PROFILE.
   lib/web/exec/WebKitWebProcess, lib/web/exec/WebKitNetworkProcess
       WebKit starts these.  They run the program of the same name in
       lib/web/real.  Web pages run in WebKitWebProcess, which gets neither the
       files of the user nor the network, as far as the kernel can do that.  */

#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

static char root[PATH_MAX];

static void
fail (const char *what)
{
  fprintf (stderr, "emacs-os-webview: %s: %s\n", what, strerror (errno));
  _exit (1);
}

static char *
under_root (const char *name)
{
  char *path;
  if (asprintf (&path, "%s/%s", root, name) < 0)
    fail ("memory");
  return path;
}

/* Set ROOT, the directory that holds bin and lib, from the path of this
   program, which is LEVELS below it.  */
static void
find_root (int levels)
{
  ssize_t n = readlink ("/proc/self/exe", root, sizeof root - 1);
  if (n < 0)
    fail ("/proc/self/exe");
  root[n] = 0;
  while (levels-- > 0)
    {
      char *slash = strrchr (root, '/');
      if (!slash)
	fail (root);
      *slash = 0;
    }
}

/* Become PROGRAM with the arguments ARGV[1]..., through the bundled loader.  */
static void
run_bundled (char *program, char **argv)
{
  char *lib = under_root ("lib"), *loader = NULL, *path;
  DIR *d = opendir (lib);
  for (struct dirent *e; d && (e = readdir (d));)
    if (!strncmp (e->d_name, "ld-linux", 8))
      {
	if (asprintf (&loader, "%s/%s", lib, e->d_name) < 0)
	  fail ("memory");
	break;
      }
  if (!loader)
    fail ("the loader is missing");
  closedir (d);
  if (asprintf (&path, "%s/web:%s", lib, lib) < 0)
    fail ("memory");

  int argc = 0;
  while (argv[argc])
    argc++;
  char **a = calloc (argc + 8, sizeof *a);
  int i = 0;
  a[i++] = loader;
  a[i++] = "--inhibit-cache";
  a[i++] = "--library-path";
  a[i++] = path;
  a[i++] = "--argv0";
  a[i++] = program;
  a[i++] = program;
  for (int k = 1; k < argc; k++)
    a[i++] = argv[k];
  execv (loader, a);
  fail (loader);
}

/* Confinement of web pages.  The kernel headers of the build system may be
   older than the kernel this runs on, so the interface is written out.  */

struct ll_ruleset { uint64_t fs, net, scoped; };
struct ll_path { uint64_t access; int32_t fd; } __attribute__ ((packed));

enum
{
  LL_EXECUTE = 1 << 0, LL_WRITE_FILE = 1 << 1, LL_READ_FILE = 1 << 2, LL_READ_DIR = 1 << 3,
  LL_FS_V1 = (1 << 13) - 1, LL_REFER = 1 << 13, LL_TRUNCATE = 1 << 14, LL_IOCTL_DEV = 1 << 15,
  LL_FILE_ONLY = LL_EXECUTE | LL_WRITE_FILE | LL_READ_FILE | LL_TRUNCATE | LL_IOCTL_DEV,
  LL_NET_TCP = 3, LL_SCOPE_SIGNAL = 2
};

static uint64_t ll_handled;

static void
allow (int rules, const char *path, uint64_t access)
{
  struct stat st;
  struct ll_path p = { access & ll_handled, open (path, O_PATH | O_CLOEXEC) };
  if (p.fd < 0)
    return;
  if (fstat (p.fd, &st) == 0 && !S_ISDIR (st.st_mode))
    p.access &= LL_FILE_ONLY;
  syscall (445, rules, 1, &p, 0);
  close (p.fd);
}

static void
confine (void)
{
  uint64_t read_only = LL_EXECUTE | LL_READ_FILE | LL_READ_DIR;
  if (prctl (PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0))
    return;
  int abi = syscall (444, NULL, 0, 1);
  if (abi < 1)
    return;			/* Linux before 5.13, or switched off.  */
  ll_handled = (LL_FS_V1 | (abi >= 2 ? LL_REFER : 0) | (abi >= 3 ? LL_TRUNCATE : 0)
		| (abi >= 5 ? LL_IOCTL_DEV : 0));
  struct ll_ruleset r = { ll_handled, abi >= 4 ? LL_NET_TCP : 0, abi >= 6 ? LL_SCOPE_SIGNAL : 0 };
  int rules = syscall (444, &r, abi >= 6 ? 24 : abi >= 4 ? 16 : 8, 0);
  if (rules < 0)
    return;

  /* The programs and libraries, fonts, time zones and the like.  */
  static const char *const system[] = {
    "/usr/share", "/usr/local/share", "/etc/fonts", "/etc/localtime", "/etc/timezone", "/etc/nsswitch.conf",
    "/etc/passwd", "/etc/group", "/etc/machine-id", "/etc/hosts", "/etc/resolv.conf", "/etc/gtk-3.0",
    "/var/cache/fontconfig", "/proc", "/sys", "/nix/store", "/gnu/store"
  };
  static const char *const home[] = {
    ".fonts", ".local/share/fonts", ".config/fontconfig", ".cache/fontconfig"
  };
  allow (rules, root, read_only);
  for (size_t i = 0; i < sizeof system / sizeof *system; i++)
    allow (rules, system[i], read_only);
  const char *h = getenv ("HOME");
  for (size_t i = 0; h && i < sizeof home / sizeof *home; i++)
    {
      char p[PATH_MAX];
      snprintf (p, sizeof p, "%s/%s", h, home[i]);
      allow (rules, p, read_only);
    }
  allow (rules, "/dev", LL_READ_FILE | LL_WRITE_FILE | LL_READ_DIR | LL_IOCTL_DEV);
  allow (rules, "/dev/shm", ll_handled & ~LL_EXECUTE);
  allow (rules, ".", read_only);	/* the links that `prepare' makes */
  syscall (446, rules, 0);
  close (rules);
}

/* The window.  */

static void
link_to (const char *target, const char *name)
{
  char now[PATH_MAX];
  ssize_t n = readlink (name, now, sizeof now - 1);
  if (n > 0 && (now[n] = 0, !strcmp (now, target)))
    return;
  unlink (name);
  if (symlink (target, name))
    fail (name);
}

/* Go to a directory of PROFILE in which the names exist that the packager
   writes into the libraries: `lib' and `ca.crt'.  Return a lock on it, so that
   two windows that open at once do not start two servers.  */
static int
prepare (const char *profile)
{
  static const char *const authorities[] = {
    "/etc/ssl/certs/ca-certificates.crt", "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
    "/etc/pki/tls/certs/ca-bundle.crt", "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem"
  };
  mkdir (profile, 0700);
  if (chdir (profile))
    fail (profile);
  chmod (".", 0700);		/* It may be in /tmp.  */
  mkdir ("run", 0700);
  if (chdir ("run"))
    fail ("run");
  int lock = open ("lock", O_RDWR | O_CREAT | O_CLOEXEC, 0600);
  if (lock >= 0)
    flock (lock, LOCK_EX);
  link_to (under_root ("lib"), "lib");
  const char *ca = under_root ("lib/web/ca-certificates.crt");
  for (size_t i = 0; i < sizeof authorities / sizeof *authorities; i++)
    {
      struct stat st;
      if (stat (authorities[i], &st) == 0 && st.st_size > 1000 && access (authorities[i], R_OK) == 0)
	{
	  ca = authorities[i];
	  break;
	}
    }
  link_to (ca, "ca.crt");
  return lock;
}

/* Connect to the server of the profile, whose `run' directory is current:
   the path of a socket must be short.  */
static int
connect_server (void)
{
  struct sockaddr_un a = { .sun_family = AF_UNIX, .sun_path = "socket" };
  int s = socket (AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  if (s >= 0 && connect (s, (struct sockaddr *) &a, sizeof a) == 0)
    return s;
  if (s >= 0)
    close (s);
  return -1;
}

static void
start_server (void)
{
  pid_t child = fork ();
  if (child < 0)
    fail ("fork");
  if (child > 0)
    {
      waitpid (child, NULL, 0);
      return;
    }
  if (setsid () < 0 || fork () != 0)
    _exit (0);
  int null = open ("/dev/null", O_RDWR);
  dup2 (null, 0);
  dup2 (null, 1);
  const char *log = getenv ("EMACS_OS_WEB_DEBUG");	/* the name of a file */
  dup2 (log ? open (log, O_WRONLY | O_CREAT | O_APPEND, 0600) : null, 2);

  /* Plug-ins of the host are built for other libraries than the bundled ones.  */
  setenv ("GDK_PIXBUF_MODULE_FILE", "/dev/null", 1);
  setenv ("GTK_IM_MODULE_FILE", "/dev/null", 1);
  setenv ("GTK_PATH", "/nonexistent", 1);
  setenv ("GIO_MODULE_DIR", under_root ("lib/web/gio"), 1);
  setenv ("GIO_USE_VFS", "local", 1);
  setenv ("GSETTINGS_BACKEND", "memory", 1);
  setenv ("GSETTINGS_SCHEMA_DIR", under_root ("share/glib-2.0/schemas"), 1);
  setenv ("GST_PLUGIN_SYSTEM_PATH_1_0", under_root ("lib/web/gst"), 1);
  setenv ("GST_REGISTRY_FORK", "no", 1);
  unsetenv ("LD_LIBRARY_PATH");
  unsetenv ("LD_PRELOAD");
  /* Draw without the graphics card, whose driver belongs to the host.  */
  setenv ("WEBKIT_DISABLE_COMPOSITING_MODE", "1", 1);
  setenv ("WEBKIT_DISABLE_DMABUF_RENDERER", "1", 1);

  char *argv[] = { "", NULL };
  run_bundled (under_root ("lib/web/real/emacs-os-webview"), argv);
}

static void
send_all (int s, const char *text)
{
  for (size_t n = strlen (text) + 1; n;)
    {
      ssize_t k = send (s, text, n, MSG_NOSIGNAL);
      if (k <= 0)
	fail ("send");
      text += k;
      n -= k;
    }
}

int
main (int argc, char **argv)
{
  const char *name = strrchr (argv[0], '/') ? strrchr (argv[0], '/') + 1 : argv[0];
  if (!strncmp (name, "WebKit", 6))
    {
      char *program;
      find_root (4);
      if (strcmp (name, "WebKitNetworkProcess"))
	confine ();
      if (asprintf (&program, "%s/lib/web/real/%s", root, name) < 0)
	fail ("memory");
      run_bundled (program, argv);
    }

  find_root (2);
  if (argc == 3 && !strcmp (argv[1], "--quit"))
    {
      char dir[PATH_MAX];
      snprintf (dir, sizeof dir, "%s/run", argv[2]);
      int s = chdir (dir) ? -1 : connect_server ();
      if (s >= 0)
	{
	  char c;
	  send_all (s, "quit");
	  shutdown (s, SHUT_WR);
	  struct pollfd p = { s, POLLIN, 0 };
	  if (poll (&p, 1, 3000) > 0)
	    while (read (s, &c, 1) > 0)
	      ;
	}
      return 0;
    }
  if (argc != 5)
    {
      fprintf (stderr, "usage: emacs-os-webview URL PROFILE X,Y,W,H TITLE\n");
      return 2;
    }

  pid_t parent = getppid ();
  int lock = prepare (argv[2]);
  int s = connect_server ();
  if (s < 0)
    {
      start_server ();
      for (int i = 0; s < 0 && i < 300; i++)
	{
	  usleep (100000);
	  s = connect_server ();
	}
    }
  if (s < 0)
    fail ("the web window did not start");
  close (lock);
  send_all (s, "open");
  send_all (s, argv[1]);
  send_all (s, argv[3]);
  send_all (s, argv[4]);

  /* The server ends the connection when the window is closed.  */
  while (1)
    {
      char c;
      struct pollfd p = { s, POLLIN, 0 };
      int n = poll (&p, 1, 1000);
      if (n > 0 && read (s, &c, 1) <= 0)
	return 0;
      if (getppid () != parent)
	return 0;		/* The service has ended.  */
    }
}
