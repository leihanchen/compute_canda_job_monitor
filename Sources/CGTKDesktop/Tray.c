#include "CGTKDesktop.h"
#include <gio/gio.h>
#include <libdbusmenu-glib/server.h>
#include <libdbusmenu-glib/menuitem.h>
#include <unistd.h>

static GDBusConnection *connection;
static GDBusNodeInfo *interface;
static guint object_id, watcher;
static DbusmenuServer *menu;
static DbusmenuMenuitem *status_item;
static char *summary;
static gboolean attention;
#define ITEM "/StatusNotifierItem"
static const char xml[] =
    "<node><interface name='org.kde.StatusNotifierItem'>"
    "<method name='Activate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<method name='SecondaryActivate'><arg type='i' direction='in'/><arg type='i' direction='in'/></method>"
    "<property name='Category' type='s' access='read'/><property name='Id' type='s' access='read'/>"
    "<property name='Title' type='s' access='read'/><property name='Status' type='s' access='read'/>"
    "<property name='IconName' type='s' access='read'/><property name='Menu' type='o' access='read'/>"
    "<property name='ItemIsMenu' type='b' access='read'/><property name='AttentionIconName' type='s' access='read'/>"
    "<property name='XAyatanaLabel' type='s' access='read'/><signal name='NewTitle'/>"
    "<signal name='NewStatus'><arg type='s'/></signal><signal name='XAyatanaNewLabel'><arg type='s'/><arg type='s'/></signal>"
    "</interface></node>";
static void call(GDBusConnection *bus,const gchar *sender,const gchar *path,const gchar *iface,
                 const gchar *method,GVariant *params,GDBusMethodInvocation *reply,gpointer data) {
    sm_open();
    g_dbus_method_invocation_return_value(reply,NULL);
}
static GVariant *get(GDBusConnection *bus,const gchar *sender,const gchar *path,const gchar *iface,
                     const gchar *key,GError **error,gpointer data) {
    if (g_str_equal(key,"Menu")) return g_variant_new_object_path("/MenuBar");
    if (g_str_equal(key,"ItemIsMenu")) return g_variant_new_boolean(FALSE);
    const char *value = "utilities-system-monitor-symbolic";
    if (g_str_equal(key,"Id")) value = "slurm-monitor";
    else if (g_str_equal(key,"Category")) value = "SystemServices";
    else if (g_str_equal(key,"Status")) value = attention ? "NeedsAttention" : "Active";
    else if (g_str_equal(key,"Title") || g_str_equal(key,"XAyatanaLabel")) value = summary ? summary : "Slurm Monitor";
    return g_variant_new_string(value);
}
static const GDBusInterfaceVTable vtable = {.method_call=call,.get_property=get};
static void appeared(GDBusConnection *bus,const gchar *name,const gchar *owner,gpointer data) {
    g_dbus_connection_call(bus,owner,"/StatusNotifierWatcher","org.kde.StatusNotifierWatcher",
        "RegisterStatusNotifierItem",g_variant_new("(s)",ITEM),NULL,G_DBUS_CALL_FLAGS_NONE,3000,NULL,NULL,NULL);
}
static void selected(DbusmenuMenuitem *item,guint timestamp,gpointer command) {
    if (GPOINTER_TO_INT(command)) sm_quit(); else sm_open();
}
static DbusmenuMenuitem *add(DbusmenuMenuitem *root,const char *label) {
    DbusmenuMenuitem *child = dbusmenu_menuitem_new();
    dbusmenu_menuitem_property_set(child,DBUSMENU_MENUITEM_PROP_LABEL,label);
    dbusmenu_menuitem_child_append(root,child);
    g_object_unref(child); // root retains it
    return child;
}
void tray_start(GDBusConnection *bus) {
    if (!bus) return;
    connection = bus;
    interface = g_dbus_node_info_new_for_xml(xml,NULL);
    object_id = g_dbus_connection_register_object(bus,ITEM,interface->interfaces[0],&vtable,NULL,NULL,NULL);
    menu = dbusmenu_server_new("/MenuBar");
    DbusmenuMenuitem *root = dbusmenu_menuitem_new();
    status_item = add(root,"Slurm Monitor");
    dbusmenu_menuitem_property_set_bool(status_item,DBUSMENU_MENUITEM_PROP_ENABLED,FALSE);
    g_signal_connect(add(root,"Open Dashboard"),DBUSMENU_MENUITEM_SIGNAL_ITEM_ACTIVATED,G_CALLBACK(selected),NULL);
    g_signal_connect(add(root,"Quit"),DBUSMENU_MENUITEM_SIGNAL_ITEM_ACTIVATED,G_CALLBACK(selected),GINT_TO_POINTER(1));
    dbusmenu_server_set_root(menu,root);
    g_object_unref(root);
    watcher = g_bus_watch_name_on_connection(bus,"org.kde.StatusNotifierWatcher",G_BUS_NAME_WATCHER_FLAGS_NONE,appeared,NULL,NULL,NULL);
}
void tray_status(const char *text,gboolean stale) {
    if (!connection || (g_strcmp0(text,summary)==0 && stale==attention)) return;
    g_free(summary); summary = g_strdup(text); attention=stale;
    dbusmenu_menuitem_property_set(status_item,DBUSMENU_MENUITEM_PROP_LABEL,text);
    const char *iface="org.kde.StatusNotifierItem";
    g_dbus_connection_emit_signal(connection,NULL,ITEM,iface,"NewTitle",NULL,NULL);
    g_dbus_connection_emit_signal(connection,NULL,ITEM,iface,"NewStatus",g_variant_new("(s)",stale?"NeedsAttention":"Active"),NULL);
    g_dbus_connection_emit_signal(connection,NULL,ITEM,iface,"XAyatanaNewLabel",g_variant_new("(ss)",text,""),NULL);
}
void tray_stop(void) {
    if (watcher) g_bus_unwatch_name(watcher);
    if (object_id) g_dbus_connection_unregister_object(connection,object_id);
    g_clear_pointer(&interface,g_dbus_node_info_unref);
    g_clear_object(&menu);
    g_clear_pointer(&summary,g_free);
    connection=NULL;
}
