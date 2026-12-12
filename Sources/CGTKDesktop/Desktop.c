#include "CGTKDesktop.h"
#include <adwaita.h>

void tray_start(GDBusConnection *bus);
void tray_stop(void);
void tray_status(const char *summary, gboolean stale);
static AdwApplication *app;
static GtkWindow *window, *form;
static GtkStack *dashboard_stack;
static GtkBox *pages[5], *row_buttons[5], *fields;
static GPtrArray *entries;
static GHashTable *job_rows, *expanded_jobs;
static char *form_action;
static SMEvent emit;
static gboolean hidden, testing, smoked, jobs_smoked;
static const char *titles[] = {"Overview","Clusters","Jobs","Debug","Settings"};

typedef struct { void (*run)(void *); void *context; } Idle;
static gboolean deliver(gpointer data) {
    Idle *idle = data;
    idle->run(idle->context);
    return G_SOURCE_REMOVE;
}
void sm_idle(void (*run)(void *), void *context) {
    Idle *idle = g_new(Idle, 1);
    *idle = (Idle){run, context};
    GSource *source = g_idle_source_new();
    g_source_set_callback(source, deliver, idle, g_free);
    g_source_attach(source, g_main_context_default());
    g_source_unref(source);
}
void sm_open(void) { if (window) gtk_window_present(window); }
void sm_show_debug(void) {
    if (!window) return;
    gtk_stack_set_visible_child_name(dashboard_stack,"Debug");
    sm_open();
}
void sm_quit(void) { if (app) g_application_quit(G_APPLICATION(app)); }
void sm_status(const char *text, int stale) { tray_status(text, stale); }
void sm_copy(const char *text) {
    gdk_clipboard_set_text(gtk_widget_get_clipboard(GTK_WIDGET(window)), text);
}
static GtkWidget *label(const char *text, const char *style) {
    GtkWidget *w = gtk_label_new(text);
    gtk_label_set_wrap(GTK_LABEL(w), TRUE);
    gtk_label_set_xalign(GTK_LABEL(w), 0);
    gtk_label_set_selectable(GTK_LABEL(w), TRUE);
    if (style) gtk_widget_add_css_class(w, style);
    return w;
}
static void margins(GtkWidget *w, int n) {
    gtk_widget_set_margin_start(w,n); gtk_widget_set_margin_end(w,n);
    gtk_widget_set_margin_top(w,n); gtk_widget_set_margin_bottom(w,n);
}
void sm_reset(int page) {
    GtkWidget *child;
    while ((child = gtk_widget_get_first_child(GTK_WIDGET(pages[page]))))
        gtk_box_remove(pages[page], child);
}
void sm_row(int page, const char *heading, const char *detail) {
    GtkBox *box = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL, 6));
    gtk_widget_add_css_class(GTK_WIDGET(box), "card");
    GtkBox *content = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL, 6));
    margins(GTK_WIDGET(content), 12);
    gtk_box_append(box, GTK_WIDGET(content));
    gtk_box_append(content, label(heading, "heading"));
    if (*detail) gtk_box_append(content, label(detail, NULL));
    row_buttons[page] = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL, 4));
    gtk_box_append(content, GTK_WIDGET(row_buttons[page]));
    gtk_box_append(pages[page], GTK_WIDGET(box));
}
static void clicked(GtkButton *b, gpointer data) { emit(data, NULL, 0); }
static GtkWidget *action_button(const char *text, const char *action) {
    GtkWidget *button = gtk_button_new_with_label(text);
    if (action) {
        g_object_set_data_full(G_OBJECT(button), "action", g_strdup(action), g_free);
        g_signal_connect(button, "clicked", G_CALLBACK(clicked),
            g_object_get_data(G_OBJECT(button), "action"));
    } else {
        gtk_widget_set_sensitive(button, FALSE);
    }
    return button;
}

void sm_button(int page, const char *text, const char *action) {
    GtkWidget *button = action_button(text, action);
    gtk_widget_set_halign(button, GTK_ALIGN_START);
    gtk_box_append(row_buttons[page], button);
}

void sm_jobs_begin(void) {
    g_clear_pointer(&expanded_jobs, g_hash_table_unref);
    expanded_jobs = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    if (job_rows) {
        GHashTableIter iter;
        gpointer key, row;
        g_hash_table_iter_init(&iter, job_rows);
        while (g_hash_table_iter_next(&iter, &key, &row)) {
            if (adw_expander_row_get_expanded(ADW_EXPANDER_ROW(row)))
                g_hash_table_add(expanded_jobs, g_strdup(key));
        }
        g_hash_table_remove_all(job_rows);
    } else {
        job_rows = g_hash_table_new_full(g_str_hash, g_str_equal, g_free, NULL);
    }
    sm_reset(2);
}

void *sm_jobs_group(const char *title, const char *description) {
    GtkWidget *group = adw_preferences_group_new();
    adw_preferences_group_set_title(ADW_PREFERENCES_GROUP(group), title);
    adw_preferences_group_set_description(ADW_PREFERENCES_GROUP(group), description);
    gtk_box_append(pages[2], group);
    return group;
}

void *sm_jobs_row(void *group, const char *key, const char *title,
        const char *summary, const char *badge, const char *tone, double progress,
        const char *details) {
    GtkWidget *row = adw_expander_row_new();
    AdwExpanderRow *expander = ADW_EXPANDER_ROW(row);
    adw_preferences_row_set_use_markup(ADW_PREFERENCES_ROW(row), FALSE);
    adw_preferences_row_set_title(ADW_PREFERENCES_ROW(row), title);
    adw_expander_row_set_subtitle(expander, summary);
    adw_expander_row_set_title_lines(expander, 1);
    adw_expander_row_set_subtitle_lines(expander, 0);

    GtkWidget *state = label(badge, "job-state-pill");
    gtk_label_set_selectable(GTK_LABEL(state), FALSE);
    gtk_widget_add_css_class(state, tone);
    gtk_widget_set_valign(state, GTK_ALIGN_CENTER);
    adw_expander_row_add_prefix(expander, state);

    if (progress >= 0) {
        GtkWidget *bar = gtk_progress_bar_new();
        gtk_widget_set_size_request(bar, 55, -1);
        gtk_widget_set_valign(bar, GTK_ALIGN_CENTER);
        gtk_progress_bar_set_fraction(GTK_PROGRESS_BAR(bar), progress);
        adw_expander_row_add_suffix(expander, bar);
    }

    GtkWidget *actions = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    gtk_widget_set_valign(actions, GTK_ALIGN_CENTER);
    adw_expander_row_add_suffix(expander, actions);
    g_object_set_data(G_OBJECT(row), "job-actions", actions);

    GtkWidget *detail_row = gtk_list_box_row_new();
    gtk_list_box_row_set_activatable(GTK_LIST_BOX_ROW(detail_row), FALSE);
    gtk_list_box_row_set_selectable(GTK_LIST_BOX_ROW(detail_row), FALSE);
    GtkWidget *detail = label(details, NULL);
    margins(detail, 12);
    gtk_list_box_row_set_child(GTK_LIST_BOX_ROW(detail_row), detail);
    adw_expander_row_add_row(expander, detail_row);
    adw_expander_row_set_expanded(expander, g_hash_table_contains(expanded_jobs, key));
    adw_preferences_group_add(ADW_PREFERENCES_GROUP(group), row);
    g_hash_table_insert(job_rows, g_strdup(key), row);
    return row;
}

void sm_jobs_action(void *row, const char *title, const char *action) {
    GtkBox *actions = g_object_get_data(G_OBJECT(row), "job-actions");
    gtk_box_append(actions, action_button(title, action));
}

void *sm_jobs_move_menu(void *row, const char *hint) {
    GtkWidget *button = gtk_menu_button_new();
    gtk_menu_button_set_label(GTK_MENU_BUTTON(button), "Move to…");
    GtkBox *actions = g_object_get_data(G_OBJECT(row), "job-actions");
    gtk_box_append(actions, button);
    if (*hint) {
        gtk_widget_set_sensitive(button, FALSE);
        gtk_widget_set_tooltip_text(button, hint);
        return NULL;
    }
    GtkWidget *popover = gtk_popover_new();
    GtkWidget *choices = gtk_box_new(GTK_ORIENTATION_VERTICAL, 4);
    margins(choices, 6);
    gtk_popover_set_child(GTK_POPOVER(popover), choices);
    gtk_menu_button_set_popover(GTK_MENU_BUTTON(button), popover);
    return popover;
}

void sm_jobs_destination(void *menu, const char *title, const char *action) {
    GtkWidget *button = action_button(title, action);
    if (action)
        g_signal_connect_swapped(button, "clicked", G_CALLBACK(gtk_popover_popdown), menu);
    gtk_box_append(GTK_BOX(gtk_popover_get_child(GTK_POPOVER(menu))), button);
}

void sm_close_form(void) {
    if (form) gtk_window_destroy(form);
    form = NULL;
    g_clear_pointer(&entries, g_ptr_array_unref);
    g_clear_pointer(&form_action, g_free);
}
static void user_close(void) {
    char *key = g_strconcat("closed/",form_action,NULL);
    emit(key,NULL,0); g_free(key); sm_close_form();
}
static gboolean cancel_form(GtkWindow *w, gpointer unused) { user_close(); return TRUE; }
static void dismiss(GtkButton *b, gpointer unused) { user_close(); }
static void skip_login(GtkButton *b, gpointer unused) {
    char *key = g_strconcat("skip-login/",form_action,NULL);
    emit(key,NULL,0); g_free(key); sm_close_form();
}
static void submit(GtkButton *b, gpointer unused) {
    const char **values = g_new(const char *, entries->len);
    for (guint i = 0; i < entries->len; i++) {
        GtkWidget *w = g_ptr_array_index(entries,i);
        if (GTK_IS_SWITCH(w)) values[i] = gtk_switch_get_active(GTK_SWITCH(w)) ? "yes" : "no";
        else if (GTK_IS_DROP_DOWN(w)) {
            GtkStringObject *item = GTK_STRING_OBJECT(gtk_drop_down_get_selected_item(GTK_DROP_DOWN(w)));
            values[i] = item ? gtk_string_object_get_string(item) : "";
        } else values[i] = gtk_editable_get_text(GTK_EDITABLE(w));
    }
    emit(form_action, values, entries->len);
    g_free(values);
    sm_close_form();
}
void sm_form(const char *title, const char *detail, const char *action, const char *submit_text) {
    sm_close_form();
    entries = g_ptr_array_new();
    form_action = g_strdup(action);
    form = GTK_WINDOW(gtk_window_new());
    gtk_window_set_title(form,title);
    gtk_window_set_default_size(form,500,420);
    gtk_window_set_transient_for(form,window);
    gtk_window_set_modal(form,TRUE);
    g_signal_connect(form,"close-request",G_CALLBACK(cancel_form),NULL);
    GtkBox *box = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL,10));
    margins(GTK_WIDGET(box),18);
    gtk_window_set_child(form,GTK_WIDGET(box));
    GtkWidget *scroller = gtk_scrolled_window_new();
    gtk_widget_set_vexpand(scroller,TRUE);
    gtk_box_append(box,scroller);
    fields = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL,6));
    gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroller),GTK_WIDGET(fields));
    if (*detail) gtk_box_append(fields,label(detail,NULL));
    GtkBox *buttons = GTK_BOX(gtk_box_new(GTK_ORIENTATION_HORIZONTAL,8));
    gtk_box_append(box,GTK_WIDGET(buttons));
    gboolean login = g_str_has_prefix(action,"login/");
    GtkWidget *cancel = gtk_button_new_with_label(login ? "Stop login" : "Close");
    if (login) {
        GtkWidget *skip = gtk_button_new_with_label("Skip cluster");
        gtk_box_append(buttons,skip);
        g_signal_connect(skip,"clicked",G_CALLBACK(skip_login),NULL);
    }
    gtk_box_append(buttons,cancel);
    g_signal_connect(cancel,"clicked",G_CALLBACK(dismiss),NULL);
    if (*submit_text) {
        GtkWidget *ok = gtk_button_new_with_label(submit_text);
        gtk_widget_add_css_class(ok,"suggested-action");
        gtk_box_append(buttons,ok);
        g_signal_connect(ok,"clicked",G_CALLBACK(submit),NULL);
    }
}
void sm_field(const char *name, const char *value, int secret,const char *choices) {
    GtkWidget *entry;
    gtk_box_append(fields,label(name,NULL));
    if (g_str_equal(choices,"yes\nno")) {
        entry = gtk_switch_new();
        gtk_widget_set_halign(entry,GTK_ALIGN_START);
        gtk_switch_set_active(GTK_SWITCH(entry),g_str_equal(value,"yes"));
    } else if (*choices) {
        gchar **options = g_strsplit(choices,"\n",-1);
        entry = gtk_drop_down_new_from_strings((const char *const *)options);
        for (guint i=0;options[i];i++)
            if (g_str_equal(value,options[i])) gtk_drop_down_set_selected(GTK_DROP_DOWN(entry),i);
        g_strfreev(options);
    } else {
        entry = secret ? gtk_password_entry_new() : gtk_entry_new();
        gtk_editable_set_text(GTK_EDITABLE(entry),value);
    }
    gtk_box_append(fields,entry);
    g_ptr_array_add(entries,entry);
}
void sm_present_form(void) { gtk_window_present(form); }
int sm_smoke_prompt(int verify) {
    if (!testing || !form || !gtk_widget_get_realized(GTK_WIDGET(form)) ||
        !entries || entries->len != 1 || !GTK_IS_PASSWORD_ENTRY(g_ptr_array_index(entries,0))) return 0;
    GtkEditable *input = GTK_EDITABLE(g_ptr_array_index(entries,0));
    if (verify) {
        if (!g_str_equal(gtk_editable_get_text(input),"fixture-only")) return 0;
        static gboolean answered_first;
        if (answered_first) {
            skip_login(NULL,NULL);
        } else {
            answered_first = TRUE;
            submit(NULL,NULL);
        }
    } else {
        gtk_editable_set_text(input,"fixture-only");
        emit("smoke-refresh",NULL,0);
    }
    return 1;
}
static void action(GSimpleAction *a, GVariant *param, gpointer unused) {
    if (!param) { sm_open(); return; }
    const char *key = g_variant_get_string(param,NULL);
    if (g_str_has_prefix(key,"notify/")) emit(key,NULL,0);
    else if (g_str_equal(key,"quit")) sm_quit();
}
void sm_notify(const char *title,const char *body,const char *session,int prompt) {
    if (!window || !g_application_get_dbus_connection(G_APPLICATION(app))) return;
    GNotification *n = g_notification_new(title);
    g_notification_set_body(n,body);
    g_notification_set_default_action(n,"app.open");
    if (prompt && *session) {
        const char *keys[] = {"codex","grokBuild","skip"};
        const char *labels[] = {"Codex","Grok Build","Skip"};
        for (int i=0;i<3;i++) {
            char *value = g_strdup_printf("notify/%s/%s",keys[i],session);
            g_notification_add_button_with_target(n,labels[i],"app.dispatch","s",value);
            g_free(value);
        }
    }
    g_application_send_notification(G_APPLICATION(app), *session ? session : NULL,n);
    g_object_unref(n);
}
void sm_smoke_jobs(const char *key, const char *running_key, int verify) {
    GtkWidget *first = gtk_widget_get_first_child(GTK_WIDGET(pages[2]));
    if (!first || !ADW_IS_PREFERENCES_GROUP(first) || g_hash_table_size(job_rows) != 2) return;
    AdwExpanderRow *row = g_hash_table_lookup(job_rows, key);
    if (!row) return;
    if (!verify) {
        adw_expander_row_set_expanded(row, TRUE);
        return;
    }
    if (!adw_expander_row_get_expanded(row)) return;
    AdwExpanderRow *running = g_hash_table_lookup(job_rows, running_key);
    if (!running || !g_strstr_len(adw_expander_row_get_subtitle(running), -1,
            "Running time: 30m · Remaining time: 30m")) return;
    GtkWidget *actions = g_object_get_data(G_OBJECT(row), "job-actions");
    for (GtkWidget *action = gtk_widget_get_first_child(actions); action;
            action = gtk_widget_get_next_sibling(action)) {
        if (!GTK_IS_MENU_BUTTON(action)) continue;
        GtkPopover *popover = gtk_menu_button_get_popover(GTK_MENU_BUTTON(action));
        if (!popover) continue;
        GtkWidget *choices = gtk_popover_get_child(popover);
        GtkWidget *choice = gtk_widget_get_first_child(choices);
        jobs_smoked = GTK_IS_BUTTON(choice) && !gtk_widget_get_sensitive(choice) &&
            g_strcmp0(gtk_button_get_label(GTK_BUTTON(choice)),
                "narval — no Globus collection configured") == 0;
    }
}

static gboolean timeout_smoke(gpointer unused) { sm_quit(); return G_SOURCE_REMOVE; }
void sm_smoke_complete(void) {
    // The unrelated result queued during login is presented after the credential prompt closes.
    smoked = jobs_smoked && form && g_strcmp0(gtk_window_get_title(form),"Synthetic async result") == 0 &&
        window && gtk_widget_get_realized(GTK_WIDGET(window)) &&
        gtk_widget_get_first_child(GTK_WIDGET(pages[0])) != NULL;
    for (int i=1;i<5;i++) smoked = smoked && gtk_widget_get_first_child(GTK_WIDGET(pages[i])) != NULL;
    sm_quit();
}
static void activate(GApplication *application,gpointer unused) {
    if (window) { sm_open(); return; }
    window = GTK_WINDOW(adw_application_window_new(GTK_APPLICATION(app)));
    gtk_window_set_title(window,"Slurm Monitor");
    gtk_window_set_default_size(window,800,600);
    gtk_window_set_hide_on_close(window,TRUE);
    g_application_hold(application);
    GtkCssProvider *job_style = gtk_css_provider_new();
    gtk_css_provider_load_from_string(job_style,
        ".job-state-pill { border-radius: 999px; padding: 3px 7px; "
        "font-weight: bold; background-color: alpha(currentColor, 0.13); }");
    gtk_style_context_add_provider_for_display(gtk_widget_get_display(GTK_WIDGET(window)),
        GTK_STYLE_PROVIDER(job_style), GTK_STYLE_PROVIDER_PRIORITY_APPLICATION);
    g_object_unref(job_style);
    GtkWidget *layout = gtk_box_new(GTK_ORIENTATION_VERTICAL,0);
    adw_application_window_set_content(ADW_APPLICATION_WINDOW(window),layout);
    GtkWidget *header = adw_header_bar_new();
    gtk_box_append(GTK_BOX(layout),header);
    GtkWidget *stack = gtk_stack_new();
    dashboard_stack = GTK_STACK(stack);
    GtkWidget *switcher = gtk_stack_switcher_new();
    gtk_stack_switcher_set_stack(GTK_STACK_SWITCHER(switcher),GTK_STACK(stack));
    adw_header_bar_set_title_widget(ADW_HEADER_BAR(header),switcher);
    gtk_widget_set_vexpand(stack,TRUE);
    gtk_box_append(GTK_BOX(layout),stack);
    for (int i=0;i<5;i++) {
        GtkWidget *scroll = gtk_scrolled_window_new();
        pages[i] = GTK_BOX(gtk_box_new(GTK_ORIENTATION_VERTICAL,8));
        margins(GTK_WIDGET(pages[i]),16);
        gtk_scrolled_window_set_child(GTK_SCROLLED_WINDOW(scroll),GTK_WIDGET(pages[i]));
        gtk_stack_add_titled(GTK_STACK(stack),scroll,titles[i],titles[i]);
    }
    tray_start(g_application_get_dbus_connection(application));
    if (!hidden || testing) sm_open();
    if (testing) g_timeout_add_seconds(8,timeout_smoke,NULL);
    emit("ready",NULL,0);
}
int sm_run(int background,int smoke,SMEvent callback) {
    hidden = background; testing = smoke; emit = callback;
    g_set_prgname("org.slurmmonitor.SlurmMonitor");
    app = adw_application_new("org.slurmmonitor.SlurmMonitor",
        smoke ? G_APPLICATION_NON_UNIQUE : G_APPLICATION_DEFAULT_FLAGS);
    GActionEntry actions[] = {{.name="open",.activate=action},{.name="dispatch",.activate=action,.parameter_type="s"}};
    g_action_map_add_action_entries(G_ACTION_MAP(app),actions,G_N_ELEMENTS(actions),NULL);
    g_signal_connect(app,"activate",G_CALLBACK(activate),NULL);
    int rc = g_application_run(G_APPLICATION(app),0,NULL);
    tray_stop();
    sm_close_form();
    window = NULL;
    g_clear_object(&app);
    g_clear_pointer(&job_rows, g_hash_table_unref);
    g_clear_pointer(&expanded_jobs, g_hash_table_unref);
    return testing && !smoked ? 1 : rc;
}
