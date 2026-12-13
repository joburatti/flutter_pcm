#include "sleep_inhibitor.h"

#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <unistd.h>

namespace {

constexpr char kReason[] = "Playing audio";

constexpr char kPortalName[] = "org.freedesktop.portal.Desktop";

// org.freedesktop.portal.Inhibit flags. Not idle (8), which would also keep
// the screensaver from starting.
constexpr guint32 kPortalInhibitSuspend = 4;

} // namespace

struct _SleepInhibitor {
  GObject parent_instance;

  gchar *app_name;

  // Kept open: the portal drops a caller's requests when its connection
  // closes, and the inhibitor its backend was creating then leaks
  GDBusConnection *session_bus;

  gboolean active;
  // A request is in flight. When it ends, the latest `active` applies.
  gboolean pending;
  // Numbers the portal requests' tokens, which name their Request objects
  guint portal_serial;
  guint portal_response_subscription;

  // What is held, if anything: the portal's Request object, which holds the
  // inhibitor until it's closed, or logind's inhibitor file descriptor
  gchar *portal_request;
  gint logind_fd;
};

G_DEFINE_TYPE(SleepInhibitor, sleep_inhibitor, G_TYPE_OBJECT)

static void release(SleepInhibitor *self) {
  if (self->portal_request != nullptr) {
    g_dbus_connection_call(self->session_bus, kPortalName,
                           self->portal_request,
                           "org.freedesktop.portal.Request", "Close", nullptr,
                           nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
                           nullptr, nullptr);
    g_clear_pointer(&self->portal_request, g_free);
  }
  if (self->logind_fd >= 0) {
    close(self->logind_fd);
    self->logind_fd = -1;
  }
}

static void request_done(SleepInhibitor *self) {
  self->pending = FALSE;
  if (!self->active) {
    release(self);
  }
}

static void logind_inhibit_cb(GObject *source, GAsyncResult *result,
                              gpointer user_data) {
  g_autoptr(SleepInhibitor) self = SLEEP_INHIBITOR(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GUnixFDList) fds = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_with_unix_fd_list_finish(
      G_DBUS_CONNECTION(source), &fds, result, &error);
  if (reply != nullptr) {
    gint32 index;
    g_variant_get(reply, "(h)", &index);
    self->logind_fd = g_unix_fd_list_get(fds, index, &error);
  }
  if (self->logind_fd < 0) {
    g_warning("flutter_pcm: can't keep the computer from going to sleep: %s",
              error->message);
  }
  request_done(self);
}

static void inhibit_with_logind(SleepInhibitor *self) {
  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) bus =
      g_bus_get_sync(G_BUS_TYPE_SYSTEM, nullptr, &error);
  if (bus == nullptr) {
    g_warning("flutter_pcm: can't keep the computer from going to sleep: %s",
              error->message);
    request_done(self);
    return;
  }
  // A block inhibitor: logind refuses to sleep, also for its own IdleAction,
  // until the descriptor is closed
  g_dbus_connection_call_with_unix_fd_list(
      bus, "org.freedesktop.login1", "/org/freedesktop/login1",
      "org.freedesktop.login1.Manager", "Inhibit",
      g_variant_new("(ssss)", "sleep", self->app_name, kReason, "block"),
      G_VARIANT_TYPE("(h)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr,
      logind_inhibit_cb, g_object_ref(self));
}

static void portal_unsubscribe(SleepInhibitor *self) {
  if (self->portal_response_subscription != 0) {
    g_dbus_connection_signal_unsubscribe(self->session_bus,
                                         self->portal_response_subscription);
    self->portal_response_subscription = 0;
  }
}

// The portal's backend has answered: 0 if it holds the inhibitor. Only then
// can the request be closed; closing it earlier fails, and leaks the
// inhibitor.
static void portal_response_cb(GDBusConnection *connection,
                               const gchar *sender_name,
                               const gchar *object_path,
                               const gchar *interface_name,
                               const gchar *signal_name, GVariant *parameters,
                               gpointer user_data) {
  // Unsubscribing drops the subscription's reference
  g_autoptr(SleepInhibitor) self =
      SLEEP_INHIBITOR(g_object_ref(SLEEP_INHIBITOR(user_data)));
  guint32 response;
  g_autoptr(GVariant) results = nullptr;
  g_variant_get(parameters, "(u@a{sv})", &response, &results);

  portal_unsubscribe(self);
  if (response == 0) {
    self->portal_request = g_strdup(object_path);
    request_done(self);
  } else {
    g_debug("flutter_pcm: the portal refused to inhibit sleep (%u), trying "
            "logind",
            response);
    inhibit_with_logind(self);
  }
}

static void portal_inhibit_cb(GObject *source, GAsyncResult *result,
                              gpointer user_data) {
  g_autoptr(SleepInhibitor) self = SLEEP_INHIBITOR(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  // On success the Response signal follows
  if (reply == nullptr) {
    // No portal, or one without the Inhibit interface
    g_debug("flutter_pcm: portal inhibit failed, trying logind: %s",
            error->message);
    portal_unsubscribe(self);
    inhibit_with_logind(self);
  }
}

static void inhibit(SleepInhibitor *self) {
  self->pending = TRUE;
  if (self->session_bus == nullptr) {
    inhibit_with_logind(self);
    return;
  }

  // The Request object's path is known in advance (portals since 0.9 use
  // handle_token), so subscribe to its answer before asking, so as not to
  // miss it. Nothing times out: see CLAUDE.md.
  g_autofree gchar *token =
      g_strdup_printf("flutter_pcm_%u", ++self->portal_serial);
  g_autofree gchar *sender =
      g_strdup(g_dbus_connection_get_unique_name(self->session_bus) + 1);
  g_strdelimit(sender, ".", '_');
  g_autofree gchar *request_path = g_strdup_printf(
      "/org/freedesktop/portal/desktop/request/%s/%s", sender, token);
  self->portal_response_subscription = g_dbus_connection_signal_subscribe(
      self->session_bus, kPortalName, "org.freedesktop.portal.Request",
      "Response", request_path, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
      portal_response_cb, g_object_ref(self), g_object_unref);

  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&options, "{sv}", "reason",
                        g_variant_new_string(kReason));
  g_variant_builder_add(&options, "{sv}", "handle_token",
                        g_variant_new_string(token));
  g_dbus_connection_call(
      self->session_bus, kPortalName, "/org/freedesktop/portal/desktop",
      "org.freedesktop.portal.Inhibit", "Inhibit",
      g_variant_new("(sua{sv})", "", kPortalInhibitSuspend, &options),
      G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
      portal_inhibit_cb, g_object_ref(self));
}

void sleep_inhibitor_set_active(SleepInhibitor *self, gboolean active) {
  if (self->active == active) {
    return;
  }
  self->active = active;
  if (self->pending) {
    return;
  }
  if (active) {
    inhibit(self);
  } else {
    release(self);
  }
}

// Requests in flight hold a reference, so none is left here
static void sleep_inhibitor_finalize(GObject *object) {
  SleepInhibitor *self = SLEEP_INHIBITOR(object);
  release(self);
  g_clear_object(&self->session_bus);
  g_free(self->app_name);
  G_OBJECT_CLASS(sleep_inhibitor_parent_class)->finalize(object);
}

static void sleep_inhibitor_class_init(SleepInhibitorClass *klass) {
  G_OBJECT_CLASS(klass)->finalize = sleep_inhibitor_finalize;
}

static void sleep_inhibitor_init(SleepInhibitor *self) {
  self->logind_fd = -1;
  g_autoptr(GError) error = nullptr;
  self->session_bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (self->session_bus == nullptr) {
    g_debug("flutter_pcm: no session bus: %s", error->message);
  }
}

SleepInhibitor *sleep_inhibitor_new(const gchar *app_name) {
  SleepInhibitor *self =
      SLEEP_INHIBITOR(g_object_new(sleep_inhibitor_get_type(), nullptr));
  self->app_name = g_strdup(app_name);
  return self;
}
