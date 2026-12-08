#ifndef SLURM_MONITOR_LINUX_SYSTEM_EVENTS_H
#define SLURM_MONITOR_LINUX_SYSTEM_EVENTS_H

typedef struct SMLinuxSystemEvents SMLinuxSystemEvents;
typedef void (*SMSystemEventCallback)(void *context);

/* Owns a private GLib context. The callback runs on its worker thread. */
SMLinuxSystemEvents *sm_linux_system_events_start(SMSystemEventCallback callback, void *context);
void sm_linux_system_events_set_inhibition(SMLinuxSystemEvents *events, int requested);
/* Releases the inhibitor and joins the worker before returning. */
void sm_linux_system_events_stop(SMLinuxSystemEvents *events);

#endif
