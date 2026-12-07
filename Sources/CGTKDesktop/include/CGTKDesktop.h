#pragma once
typedef void (*SMEvent)(const char *action, const char *const *values, int count);
int sm_run(int background, int smoke, SMEvent event);
void sm_idle(void (*run)(void *), void *context);
// All calls below run on the GTK owner thread.
void sm_open(void);
void sm_show_debug(void);
void sm_quit(void);
void sm_status(const char *summary, int stale);
void sm_reset(int page);
void sm_row(int page, const char *heading, const char *detail);
void sm_button(int page, const char *label, const char *action);
void sm_form(const char *title, const char *detail, const char *action, const char *submit);
void sm_field(const char *label, const char *value, int secret, const char *choices);
void sm_present_form(void);
void sm_close_form(void);
void sm_copy(const char *text);
void sm_notify(const char *title, const char *body, const char *session, int prompt);
void sm_smoke_complete(void);
int sm_smoke_prompt(int verify);
