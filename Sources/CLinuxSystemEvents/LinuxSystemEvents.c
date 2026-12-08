#include "CLinuxSystemEvents.h"
#include <gio/gio.h>
#include <gio/gunixfdlist.h>
#include <unistd.h>

#define LOGIN_NAME "org.freedesktop.login1"
#define LOGIN_PATH "/org/freedesktop/login1"
#define LOGIN_INTERFACE "org.freedesktop.login1.Manager"
#define UPOWER_NAME "org.freedesktop.UPower"
#define UPOWER_PATH "/org/freedesktop/UPower"
#define NM_NAME "org.freedesktop.NetworkManager"
#define NM_PATH "/org/freedesktop/NetworkManager"

struct SMLinuxSystemEvents {
    GMainContext *context;
    GCancellable *cancellable;
    GThread *thread;
    gint inhibit_requested;
    SMSystemEventCallback callback;
    void *callback_context;
};

static void on_wake(GDBusConnection *bus, const gchar *sender, const gchar *path,
                    const gchar *interface, const gchar *signal, GVariant *parameters,
                    gpointer user_data) {
    if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(b)"))) {
        return;
    }
    gboolean entering_sleep;
    g_variant_get(parameters, "(b)", &entering_sleep);
    SMLinuxSystemEvents *events = user_data;
    if (!entering_sleep) {
        events->callback(events->callback_context);
    }
}

static void on_network_change(GDBusConnection *bus, const gchar *sender, const gchar *path,
                              const gchar *interface, const gchar *signal, GVariant *parameters,
                              gpointer user_data) {
    if (!g_variant_is_of_type(parameters, G_VARIANT_TYPE("(sa{sv}as)"))) {
        return;
    }
    SMLinuxSystemEvents *events = user_data;
    GVariant *changes = g_variant_get_child_value(parameters, 1);
    guint connectivity;
    const gchar *primary_connection;
    if (g_variant_lookup(changes, "Connectivity", "u", &connectivity) ||
        g_variant_lookup(changes, "PrimaryConnection", "&o", &primary_connection)) {
        events->callback(events->callback_context);
    }
    g_variant_unref(changes);
}

static gboolean on_external_power(GDBusProxy *upower) {
    if (!upower) {
        return FALSE;
    }
    GVariant *on_battery = g_dbus_proxy_get_cached_property(upower, "OnBattery");
    gboolean on_ac = on_battery && g_variant_is_of_type(on_battery, G_VARIANT_TYPE_BOOLEAN)
        && !g_variant_get_boolean(on_battery);
    g_clear_pointer(&on_battery, g_variant_unref);
    return on_ac;
}

static int request_inhibitor(GDBusProxy *logind, GCancellable *cancellable) {
    GUnixFDList *fds = NULL;
    GVariant *reply = g_dbus_proxy_call_with_unix_fd_list_sync(
        logind, "Inhibit",
        g_variant_new("(ssss)", "sleep", "Slurm Monitor",
                      "Keeping live cluster connections awake on AC power", "block"),
        G_DBUS_CALL_FLAGS_NO_AUTO_START, 2000,
        NULL, &fds, cancellable, NULL);

    int fd = -1;
    if (reply && fds && g_variant_is_of_type(reply, G_VARIANT_TYPE("(h)"))) {
        gint handle;
        g_variant_get(reply, "(h)", &handle);
        fd = g_unix_fd_list_get(fds, handle, NULL);
    }
    g_clear_object(&fds);
    g_clear_pointer(&reply, g_variant_unref);
    return fd;
}

static gpointer monitor_system_bus(gpointer data) {
    SMLinuxSystemEvents *events = data;
    g_main_context_push_thread_default(events->context);

    GDBusConnection *bus = g_bus_get_sync(G_BUS_TYPE_SYSTEM, events->cancellable, NULL);
    if (bus) {
        g_dbus_connection_set_exit_on_close(bus, FALSE);
        guint wake_id = g_dbus_connection_signal_subscribe(
            bus, LOGIN_NAME, LOGIN_INTERFACE, "PrepareForSleep", LOGIN_PATH, NULL,
            G_DBUS_SIGNAL_FLAGS_NONE, on_wake, events, NULL);
        guint network_id = g_dbus_connection_signal_subscribe(
            bus, NM_NAME, "org.freedesktop.DBus.Properties", "PropertiesChanged", NM_PATH, NM_NAME,
            G_DBUS_SIGNAL_FLAGS_NONE, on_network_change, events, NULL);
        GDBusProxy *upower = g_dbus_proxy_new_sync(
            bus, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START, NULL, UPOWER_NAME, UPOWER_PATH,
            UPOWER_NAME, events->cancellable, NULL);
        GDBusProxy *logind = g_dbus_proxy_new_sync(
            bus, G_DBUS_PROXY_FLAGS_DO_NOT_AUTO_START | G_DBUS_PROXY_FLAGS_DO_NOT_LOAD_PROPERTIES,
            NULL, LOGIN_NAME, LOGIN_PATH, LOGIN_INTERFACE, events->cancellable, NULL);
        int inhibitor_fd = -1;
        gchar *inhibitor_owner = NULL;

        while (!g_cancellable_is_cancelled(events->cancellable)) {
            gchar *owner = NULL;
            if (logind && g_atomic_int_get(&events->inhibit_requested)
                && !g_dbus_connection_is_closed(bus) && on_external_power(upower)) {
                owner = g_dbus_proxy_get_name_owner(logind);
            }
            if (g_strcmp0(owner, inhibitor_owner) != 0) {
                if (inhibitor_fd >= 0) {
                    close(inhibitor_fd);
                    inhibitor_fd = -1;
                }
                if (owner) {
                    inhibitor_fd = request_inhibitor(logind, events->cancellable);
                }
                g_free(inhibitor_owner);
                inhibitor_owner = owner;
            } else {
                g_free(owner);
            }
            g_main_context_iteration(events->context, TRUE);
        }
        g_free(inhibitor_owner);

        if (inhibitor_fd >= 0) {
            close(inhibitor_fd);
        }
        g_clear_object(&logind);
        g_clear_object(&upower);
        g_dbus_connection_signal_unsubscribe(bus, network_id);
        g_dbus_connection_signal_unsubscribe(bus, wake_id);
        g_object_unref(bus);
    }

    g_main_context_pop_thread_default(events->context);
    return NULL;
}

SMLinuxSystemEvents *sm_linux_system_events_start(SMSystemEventCallback callback, void *context) {
    SMLinuxSystemEvents *events = g_new0(SMLinuxSystemEvents, 1);
    events->context = g_main_context_new();
    events->cancellable = g_cancellable_new();
    events->callback = callback;
    events->callback_context = context;
    events->thread = g_thread_new("slurm-monitor-system", monitor_system_bus, events);
    return events;
}

void sm_linux_system_events_set_inhibition(SMLinuxSystemEvents *events, int requested) {
    g_atomic_int_set(&events->inhibit_requested, requested != 0);
    g_main_context_wakeup(events->context);
}

void sm_linux_system_events_stop(SMLinuxSystemEvents *events) {
    g_cancellable_cancel(events->cancellable);
    g_main_context_wakeup(events->context);
    g_thread_join(events->thread);
    g_object_unref(events->cancellable);
    g_main_context_unref(events->context);
    g_free(events);
}
