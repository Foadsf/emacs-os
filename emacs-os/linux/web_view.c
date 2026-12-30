/* The web windows of Emacs OS on Linux, drawn by WebKitGTK.

   web_start.c starts this in the `run' directory of a profile and opens
   windows through the socket there.  A window lives as long as its connection,
   and the other way round.  Everything that the pages store stays in the
   profile.  */

#include <gio/gunixsocketaddress.h>
#include <gtk/gtk.h>
#include <string.h>
#include <webkit2/webkit2.h>

static WebKitWebContext *context;
static GHashTable *windows;	/* GtkWindow -> its connection, or NULL for a popup */
static guint ending;
static gboolean debug;

static gboolean
end (gpointer data)
{
  gtk_main_quit ();
  return G_SOURCE_REMOVE;
}

static void
on_destroy (GtkWidget *window, gpointer data)
{
  GSocketConnection *connection = g_hash_table_lookup (windows, window);
  g_hash_table_remove (windows, window);
  if (debug)
    g_printerr ("windows %u\n", g_hash_table_size (windows));
  if (connection)
    {
      /* `on_read' sees this too and frees its part.  */
      g_socket_shutdown (g_socket_connection_get_socket (connection), TRUE, TRUE, NULL);
      g_object_unref (connection);
    }
  /* The next page often follows a sign-in; keep its cookies a little.  */
  if (g_hash_table_size (windows) == 0 && !ending)
    ending = g_timeout_add_seconds (60, end, NULL);
}

/* The title names the host first: in a sign-in that is what matters.  */
static void
show_title (WebKitWebView *view, GParamSpec *spec, GtkWindow *window)
{
  const char *uri = webkit_web_view_get_uri (view), *title = webkit_web_view_get_title (view);
  GUri *u = uri ? g_uri_parse (uri, G_URI_FLAGS_NONE, NULL) : NULL;
  const char *host = u ? g_uri_get_host (u) : NULL;
  const char *fallback = g_object_get_data (G_OBJECT (window), "title");
  char *text = (host && *host
		? g_strdup_printf ("%s \u2014 %s", host, title && *title ? title : fallback ? fallback : "")
		: g_strdup (fallback ? fallback : "Emacs OS"));
  gtk_window_set_title (window, text);
  if (debug)
    g_printerr ("title %s\n", text);
  g_free (text);
  if (u)
    g_uri_unref (u);
}

static void
show_message (WebKitWebView *view, const char *uri, const char *text)
{
  char *u = g_markup_escape_text (uri ? uri : "", -1), *t = g_markup_escape_text (text, -1);
  char *html = g_strdup_printf ("<!doctype html><meta charset=utf-8><title>%s</title><body style='font:16px sans-serif;"
				"margin:12vh auto;max-width:34em;color:#ddd;background:#0d1420'><h2>%s</h2><p>%s</p>", t, t, u);
  webkit_web_view_load_alternate_html (view, html, uri ? uri : "about:blank", NULL);
  g_free (html);
  g_free (t);
  g_free (u);
}

static gboolean
on_failed (WebKitWebView *view, WebKitLoadEvent event, const char *uri, GError *error, gpointer data)
{
  if (g_error_matches (error, WEBKIT_NETWORK_ERROR, WEBKIT_NETWORK_ERROR_CANCELLED)
      || g_error_matches (error, G_IO_ERROR, G_IO_ERROR_CANCELLED)
      || error->domain == WEBKIT_POLICY_ERROR)
    return FALSE;
  show_message (view, uri, error->message);
  return TRUE;
}

static gboolean
on_tls_failed (WebKitWebView *view, const char *uri, GTlsCertificate *certificate, GTlsCertificateFlags errors, gpointer data)
{
  show_message (view, uri, "The certificate of this site is not valid, so it was not opened");
  return TRUE;
}

static void
on_crash (WebKitWebView *view, WebKitWebProcessTerminationReason reason, gpointer data)
{
  show_message (view, webkit_web_view_get_uri (view), "This page stopped. Press F5 to load it again");
}

/* Pages may not start programs of the host with addresses such as msteams:  */
static gboolean
on_policy (WebKitWebView *view, WebKitPolicyDecision *decision, WebKitPolicyDecisionType type, gpointer data)
{
  static const char *const known[] = { "https:", "http:", "about:", "data:", "blob:" };
  if (type == WEBKIT_POLICY_DECISION_TYPE_RESPONSE)
    return FALSE;
  WebKitNavigationAction *action
    = webkit_navigation_policy_decision_get_navigation_action (WEBKIT_NAVIGATION_POLICY_DECISION (decision));
  const char *uri = webkit_uri_request_get_uri (webkit_navigation_action_get_request (action));
  for (gsize i = 0; i < G_N_ELEMENTS (known); i++)
    if (uri && g_ascii_strncasecmp (uri, known[i], strlen (known[i])) == 0)
      return FALSE;
  webkit_policy_decision_ignore (decision);
  return TRUE;
}

static gboolean
on_key (GtkWidget *window, GdkEventKey *key, WebKitWebView *view)
{
  guint mods = key->state & gtk_accelerator_get_default_mod_mask ();
  double zoom = webkit_web_view_get_zoom_level (view);
  if (key->keyval == GDK_KEY_F5 || (mods == GDK_CONTROL_MASK && key->keyval == GDK_KEY_r))
    webkit_web_view_reload (view);
  else if (mods == GDK_MOD1_MASK && key->keyval == GDK_KEY_Left)
    webkit_web_view_go_back (view);
  else if (mods == GDK_MOD1_MASK && key->keyval == GDK_KEY_Right)
    webkit_web_view_go_forward (view);
  else if (mods == GDK_CONTROL_MASK && key->keyval == GDK_KEY_w)
    gtk_window_close (GTK_WINDOW (window));
  else if ((mods & GDK_CONTROL_MASK) && (key->keyval == GDK_KEY_plus || key->keyval == GDK_KEY_equal))
    webkit_web_view_set_zoom_level (view, MIN (zoom * 1.1, 4));
  else if (mods == GDK_CONTROL_MASK && key->keyval == GDK_KEY_minus)
    webkit_web_view_set_zoom_level (view, MAX (zoom / 1.1, 0.3));
  else if (mods == GDK_CONTROL_MASK && key->keyval == GDK_KEY_0)
    webkit_web_view_set_zoom_level (view, 1);
  else
    return FALSE;
  return TRUE;
}

static WebKitWebView *open_window (WebKitWebView *related, const char *title, int x, int y, int w, int h);

static void
on_ready (WebKitWebView *view, GtkWidget *window)
{
  GdkRectangle g;
  webkit_window_properties_get_geometry (webkit_web_view_get_window_properties (view), &g);
  if (g.width > 100 && g.height > 100)
    gtk_window_resize (GTK_WINDOW (window), g.width, g.height);
  gtk_widget_show_all (window);
}

static GtkWidget *
on_create (WebKitWebView *view, WebKitNavigationAction *action, GtkWidget *window)
{
  WebKitWebView *popup = open_window (view, NULL, -1, -1, 620, 720);
  GtkWidget *w = gtk_widget_get_toplevel (GTK_WIDGET (popup));
  gtk_window_set_transient_for (GTK_WINDOW (w), GTK_WINDOW (window));
  gtk_window_set_destroy_with_parent (GTK_WINDOW (w), TRUE);
  g_signal_connect (popup, "ready-to-show", G_CALLBACK (on_ready), w);
  return GTK_WIDGET (popup);
}

static WebKitWebView *
open_window (WebKitWebView *related, const char *title, int x, int y, int w, int h)
{
  GtkWidget *window = gtk_window_new (GTK_WINDOW_TOPLEVEL);
  GtkWidget *view = (related ? webkit_web_view_new_with_related_view (related)
		     : webkit_web_view_new_with_context (context));
  WebKitSettings *settings = webkit_web_view_get_settings (WEBKIT_WEB_VIEW (view));
  webkit_settings_set_hardware_acceleration_policy (settings, WEBKIT_HARDWARE_ACCELERATION_POLICY_NEVER);
  webkit_settings_set_enable_webgl (settings, FALSE);
  if (ending)
    g_source_remove (ending);
  ending = 0;
  g_hash_table_insert (windows, window, NULL);
  g_object_set_data_full (G_OBJECT (window), "title", g_strdup (title), g_free);
  gtk_window_set_default_size (GTK_WINDOW (window), w, h);
  if (x >= 0 && y >= 0)
    gtk_window_move (GTK_WINDOW (window), x, y);
  gtk_container_add (GTK_CONTAINER (window), view);
  g_signal_connect (window, "destroy", G_CALLBACK (on_destroy), NULL);
  g_signal_connect (window, "key-press-event", G_CALLBACK (on_key), view);
  g_signal_connect (view, "notify::title", G_CALLBACK (show_title), window);
  g_signal_connect (view, "notify::uri", G_CALLBACK (show_title), window);
  g_signal_connect (view, "load-failed", G_CALLBACK (on_failed), NULL);
  g_signal_connect (view, "load-failed-with-tls-errors", G_CALLBACK (on_tls_failed), NULL);
  g_signal_connect (view, "web-process-terminated", G_CALLBACK (on_crash), NULL);
  g_signal_connect (view, "decide-policy", G_CALLBACK (on_policy), NULL);
  g_signal_connect (view, "create", G_CALLBACK (on_create), window);
  g_signal_connect_swapped (view, "close", G_CALLBACK (gtk_widget_destroy), window);
  show_title (WEBKIT_WEB_VIEW (view), NULL, GTK_WINDOW (window));
  return WEBKIT_WEB_VIEW (view);
}

/* A request: words that end with a null byte.  */

typedef struct { GSocketConnection *connection; GString *text; GtkWidget *window; char buffer[4096]; } Client;

static void read_more (Client *c);

static void
handle (Client *c)
{
  const char *word[4], *p = c->text->str, *last = p + c->text->len;
  int n = 0;
  while (n < 4 && p < last)
    {
      const char *stop = memchr (p, 0, last - p);
      if (!stop)
	return;
      word[n++] = p;
      p = stop + 1;
    }
  if (n >= 1 && !strcmp (word[0], "quit"))
    gtk_main_quit ();
  else if (n == 4 && !c->window)
    {
      int x = -1, y = -1, w = 1120, h = 760;
      sscanf (word[2], "%d,%d,%d,%d", &x, &y, &w, &h);
      WebKitWebView *view = open_window (NULL, word[3], x, y, MAX (w, 320), MAX (h, 320));
      c->window = gtk_widget_get_toplevel (GTK_WIDGET (view));
      g_hash_table_insert (windows, c->window, g_object_ref (c->connection));
      g_object_add_weak_pointer (G_OBJECT (c->window), (gpointer *) &c->window);
      webkit_web_view_load_uri (view, word[1]);
      gtk_widget_show_all (c->window);
      gtk_window_present (GTK_WINDOW (c->window));
    }
}

static void
on_read (GObject *stream, GAsyncResult *result, gpointer data)
{
  Client *c = data;
  gssize n = g_input_stream_read_finish (G_INPUT_STREAM (stream), result, NULL);
  if (n > 0 && c->text->len < 1 << 20)
    {
      g_string_append_len (c->text, c->buffer, n);
      handle (c);
      read_more (c);
      return;
    }
  if (c->window)
    {
      GtkWidget *w = c->window;
      g_object_remove_weak_pointer (G_OBJECT (w), (gpointer *) &c->window);
      gtk_widget_destroy (w);
    }
  g_object_unref (c->connection);
  g_string_free (c->text, TRUE);
  g_free (c);
}

static void
read_more (Client *c)
{
  g_input_stream_read_async (g_io_stream_get_input_stream (G_IO_STREAM (c->connection)), c->buffer, sizeof c->buffer,
			     G_PRIORITY_DEFAULT, NULL, on_read, c);
}

static gboolean
on_incoming (GSocketService *service, GSocketConnection *connection, GObject *source, gpointer data)
{
  Client *c = g_new0 (Client, 1);
  c->connection = g_object_ref (connection);
  c->text = g_string_new (NULL);
  read_more (c);
  return TRUE;
}

/* The profile of a workspace is deleted when its user signs out.  */
static gboolean
check_profile (gpointer data)
{
  if (!g_file_test ("socket", G_FILE_TEST_EXISTS))
    gtk_main_quit ();
  return G_SOURCE_CONTINUE;
}

int
main (int argc, char **argv)
{
  GError *error = NULL;
  gtk_init (&argc, &argv);
  g_set_prgname ("emacs-os");
  debug = g_getenv ("EMACS_OS_WEB_DEBUG") != NULL;
  windows = g_hash_table_new_full (NULL, NULL, NULL, NULL);

  char *run = g_get_current_dir (), *profile = g_path_get_dirname (run);
  char *data = g_build_filename (profile, "data", NULL), *cache = g_build_filename (profile, "cache", NULL);
  char *cookies = g_build_filename (profile, "cookies.sqlite", NULL);
  WebKitWebsiteDataManager *manager
    = webkit_website_data_manager_new ("base-data-directory", data, "base-cache-directory", cache, NULL);
  webkit_cookie_manager_set_persistent_storage (webkit_website_data_manager_get_cookie_manager (manager), cookies,
						WEBKIT_COOKIE_PERSISTENT_STORAGE_SQLITE);
  context = webkit_web_context_new_with_website_data_manager (manager);
  g_object_set (gtk_settings_get_default (), "gtk-application-prefer-dark-theme", TRUE, NULL);

  unlink ("socket");
  GSocketService *service = g_socket_service_new ();
  GSocketAddress *address = g_unix_socket_address_new ("socket");
  if (!g_socket_listener_add_address (G_SOCKET_LISTENER (service), address, G_SOCKET_TYPE_STREAM, G_SOCKET_PROTOCOL_DEFAULT,
				      NULL, NULL, &error))
    g_error ("%s", error->message);
  g_signal_connect (service, "incoming", G_CALLBACK (on_incoming), NULL);
  ending = g_timeout_add_seconds (60, end, NULL);
  g_timeout_add_seconds (2, check_profile, NULL);
  gtk_main ();
  unlink ("socket");
  return 0;
}
