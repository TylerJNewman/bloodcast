#ifndef CLARET_INTERNAL_H
#define CLARET_INTERNAL_H

#import "mac/claret_abi.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <dirent.h>
#import <errno.h>
#import <fcntl.h>
#import <math.h>
#import <pthread.h>
#import <signal.h>
#import <stdatomic.h>
#import <string.h>
#import <strings.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef O_NOFOLLOW_ANY
#define O_NOFOLLOW_ANY 0x20000000
#endif

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} bc_blob_t;

extern atomic_int g_should_stop;
extern volatile int g_files_ready_flag;
extern volatile int g_recent_ready_flag;
extern volatile int g_apps_refresh_flag;
extern pid_t g_prev_pid;
extern uint64_t g_launch_gen;

extern pthread_mutex_t g_files_mu;
extern dispatch_group_t g_files_group;

void bc_wake_if_deferred_ready(void);
void bc_hide_app_if_panel_hidden(void);
void bc_fail(uint64_t gen, NSString *message);
int bc_blob_reserve(bc_blob_t *b, size_t extra);
int bc_write_file_atomic(
    const char *path,
    const uint8_t *hdr,
    size_t hdr_len,
    const uint8_t *body,
    size_t body_len
);

void bc_actions_shutdown(void);
BOOL bc_ql_accepts_panel(id panel);
void bc_ql_begin_panel(id panel);
void bc_ql_end_panel(id panel);
void bc_ql_close_if_visible(void);
void bc_ql_handle_resign_active(void);
extern const char *const BC_APP_DIRS[];
int bc_apps_refresh_names(const char *home);
void bc_apps_track_start(void);
void bc_apps_shutdown(void);
void bc_walker_shutdown(void);
void bc_frecency_shutdown(void);

#endif
