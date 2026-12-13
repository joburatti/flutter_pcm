#pragma once

#include <glib-object.h>

G_BEGIN_DECLS

// Keeps the computer from going to sleep by itself, without keeping the
// screensaver from starting: through the XDG desktop portal (GNOME, KDE and
// others, also in a sandbox), or else a sleep inhibitor from systemd-logind.
// Requests are asynchronous, and failures are only logged.
G_DECLARE_FINAL_TYPE(SleepInhibitor, sleep_inhibitor, SLEEP, INHIBITOR,
                     GObject)

// app_name says who inhibits, where the system lists inhibitors
SleepInhibitor *sleep_inhibitor_new(const gchar *app_name);

void sleep_inhibitor_set_active(SleepInhibitor *self, gboolean active);

G_END_DECLS
