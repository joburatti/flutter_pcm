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

// How long to wait for a portal's Response before trying logind. It comes
// at once: inhibiting asks the user nothing.
constexpr guint kPortalResponseTimeoutSeconds = 10;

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

  // What is held, if anything: the portal's Request object, which holds the
  // inhibitor until it's closed, or logind's inhibitor file descriptor
  gchar *portal_request;
  gint logind_fd;
};

G_DEFINE_TYPE(SleepInhibitor, sleep_inhibitor, G_TYPE_OBJECT)

static void portal_close(GDBusConnection *bus, const gchar *request_path) {
  g_dbus_connection_call(bus, kPortalName, request_path,
                         "org.freedesktop.portal.Request", "Close", nullptr,
                         nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr,
                         nullptr);
}

static void release(SleepInhibitor *self) {
  if (self->portal_request != nullptr) {
    portal_close(self->session_bus, self->portal_request);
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

// One portal Inhibit request, from the call until its Response. It can
// outlive the inhibitor's interest: if the portal answers after a timeout,
// the inhibitor it created is closed then. Reference counted (GRcBox): the
// call, the Response subscription and the timeout each hold one.
struct PortalRequest {
  // Until the inhibitor stops waiting for this request
  SleepInhibitor *self;
  GDBusConnection *bus;
  gchar *path;
  guint subscription;
  guint timeout;
};

static void portal_request_clear(gpointer data) {
  auto request = static_cast<PortalRequest *>(data);
  g_clear_object(&request->self);
  g_object_unref(request->bus);
  g_free(request->path);
}

static PortalRequest *portal_request_acquire(PortalRequest *request) {
  return static_cast<PortalRequest *>(g_rc_box_acquire(request));
}

static void portal_request_release(gpointer request) {
  g_rc_box_release_full(request, portal_request_clear);
}

static void portal_response_cb(GDBusConnection *connection,
                               const gchar *sender_name,
                               const gchar *object_path,
                               const gchar *interface_name,
                               const gchar *signal_name, GVariant *parameters,
                               gpointer user_data);

static void portal_subscribe(PortalRequest *request) {
  request->subscription = g_dbus_connection_signal_subscribe(
      request->bus, kPortalName, "org.freedesktop.portal.Request", "Response",
      request->path, nullptr, G_DBUS_SIGNAL_FLAGS_NONE, portal_response_cb,
      portal_request_acquire(request), portal_request_release);
}

static void portal_unsubscribe(PortalRequest *request) {
  if (request->subscription != 0) {
    g_dbus_connection_signal_unsubscribe(request->bus, request->subscription);
    request->subscription = 0;
  }
}

static void portal_clear_timeout(PortalRequest *request) {
  if (request->timeout != 0) {
    g_source_remove(request->timeout);
    request->timeout = 0;
  }
}

// The inhibitor stops waiting and tries logind. The request still closes
// what the portal creates, if its Response comes after all.
static void portal_give_up(PortalRequest *request) {
  portal_clear_timeout(request);
  g_autoptr(SleepInhibitor) self =
      static_cast<SleepInhibitor *>(g_steal_pointer(&request->self));
  if (self != nullptr) {
    inhibit_with_logind(self);
  }
}

static gboolean portal_timeout_cb(gpointer user_data) {
  auto request = static_cast<PortalRequest *>(user_data);
  request->timeout = 0;
  g_debug("flutter_pcm: no answer from the portal, trying logind");
  portal_give_up(request);
  return G_SOURCE_REMOVE;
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
  auto request =
      portal_request_acquire(static_cast<PortalRequest *>(user_data));
  guint32 response;
  g_autoptr(GVariant) results = nullptr;
  g_variant_get(parameters, "(u@a{sv})", &response, &results);

  portal_unsubscribe(request);
  portal_clear_timeout(request);
  g_autoptr(SleepInhibitor) self =
      static_cast<SleepInhibitor *>(g_steal_pointer(&request->self));
  if (self == nullptr) {
    // Given up on: nothing waits for this inhibitor
    if (response == 0) {
      portal_close(request->bus, object_path);
    }
  } else if (response == 0) {
    self->portal_request = g_strdup(object_path);
    request_done(self);
  } else {
    g_debug("flutter_pcm: the portal refused to inhibit sleep (%u), trying "
            "logind",
            response);
    inhibit_with_logind(self);
  }
  portal_request_release(request);
}

static gboolean is_timeout(const GError *error) {
  return g_error_matches(error, G_IO_ERROR, G_IO_ERROR_TIMED_OUT) ||
         g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_TIMEOUT) ||
         g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_TIMED_OUT) ||
         g_error_matches(error, G_DBUS_ERROR, G_DBUS_ERROR_NO_REPLY);
}

// Gets the call's reference
static void portal_inhibit_cb(GObject *source, GAsyncResult *result,
                              gpointer user_data) {
  auto request = static_cast<PortalRequest *>(user_data);
  g_autoptr(GError) error = nullptr;
  g_autoptr(GVariant) reply = g_dbus_connection_call_finish(
      G_DBUS_CONNECTION(source), result, &error);
  if (reply == nullptr) {
    if (is_timeout(error)) {
      // The portal may still create the inhibitor: keep listening, to
      // close it
      g_debug("flutter_pcm: the portal is slow to inhibit sleep, trying "
              "logind");
    } else {
      // No portal, or one without the Inhibit interface: no Response comes
      g_debug("flutter_pcm: portal inhibit failed, trying logind: %s",
              error->message);
      portal_unsubscribe(request);
    }
    portal_give_up(request);
  } else if (request->self != nullptr) {
    // Not answered yet. Portals before 0.9 ignore handle_token and return
    // another path; a Response sent before subscribing to it is missed,
    // which the timeout covers.
    const gchar *path;
    g_variant_get(reply, "(&o)", &path);
    if (g_strcmp0(path, request->path) != 0) {
      portal_unsubscribe(request);
      g_free(request->path);
      request->path = g_strdup(path);
      portal_subscribe(request);
    }
    request->timeout = g_timeout_add_seconds_full(
        G_PRIORITY_DEFAULT, kPortalResponseTimeoutSeconds, portal_timeout_cb,
        portal_request_acquire(request), portal_request_release);
  }
  portal_request_release(request);
}

static void inhibit(SleepInhibitor *self) {
  self->pending = TRUE;
  if (self->session_bus == nullptr) {
    inhibit_with_logind(self);
    return;
  }

  // The Request object's path is known in advance, so subscribe to its
  // answer before asking, so as not to miss it
  g_autofree gchar *token =
      g_strdup_printf("flutter_pcm_%u", ++self->portal_serial);
  g_autofree gchar *sender =
      g_strdup(g_dbus_connection_get_unique_name(self->session_bus) + 1);
  g_strdelimit(sender, ".", '_');
  auto request = g_rc_box_new0(PortalRequest);
  request->self = SLEEP_INHIBITOR(g_object_ref(self));
  request->bus = G_DBUS_CONNECTION(g_object_ref(self->session_bus));
  request->path = g_strdup_printf(
      "/org/freedesktop/portal/desktop/request/%s/%s", sender, token);
  portal_subscribe(request);

  GVariantBuilder options;
  g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
  g_variant_builder_add(&options, "{sv}", "reason",
                        g_variant_new_string(kReason));
  g_variant_builder_add(&options, "{sv}", "handle_token",
                        g_variant_new_string(token));
  // The call gets the first reference
  g_dbus_connection_call(
      self->session_bus, kPortalName, "/org/freedesktop/portal/desktop",
      "org.freedesktop.portal.Inhibit", "Inhibit",
      g_variant_new("(sua{sv})", "", kPortalInhibitSuspend, &options),
      G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
      portal_inhibit_cb, request);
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

// Requests in flight hold a reference until the inhibitor stops waiting
// for them, so none is left here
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
