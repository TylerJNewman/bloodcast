#include "mac/bloodcast_abi.h"

#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

typedef int32_t (*fn_init_t)(uint32_t);
typedef int32_t (*fn_wait_t)(uint8_t *, size_t, bc_ui_event_t *);
typedef void (*fn_clear_t)(void);
typedef void (*fn_push_t)(uint8_t, const uint8_t *, size_t, const uint8_t *, size_t, int64_t);
typedef void (*fn_render_t)(void);
typedef void (*fn_hide_t)(void);
typedef int32_t (*fn_open_t)(const uint8_t *, size_t);
typedef int32_t (*fn_cmd_t)(const uint8_t *, size_t);
typedef void (*fn_shutdown_t)(void);

static void *g_ui_handle = NULL;
static fn_init_t p_init = NULL;
static fn_wait_t p_wait = NULL;
static fn_clear_t p_clear = NULL;
static fn_push_t p_push = NULL;
static fn_render_t p_render = NULL;
static fn_hide_t p_hide = NULL;
static fn_open_t p_open = NULL;
static fn_cmd_t p_cmd = NULL;
static fn_shutdown_t p_shutdown = NULL;

static int bc_get_exe_path(char *out, size_t cap) {
    uint32_t sz = (uint32_t)cap;
    if (_NSGetExecutablePath(out, &sz) != 0) {
        return -1;
    }
    char resolved[PATH_MAX];
    if (realpath(out, resolved) != NULL && strlen(resolved) < cap) {
        strcpy(out, resolved);
    }
    return 0;
}

static int bc_load_ui_lib(void) {
    if (g_ui_handle != NULL) {
        return 0;
    }
    char exe[PATH_MAX];
    char path[PATH_MAX];
    if (bc_get_exe_path(exe, sizeof(exe)) == 0) {
        char *slash = strrchr(exe, '/');
        if (slash != NULL) {
            *slash = '\0';
            int n = snprintf(path, sizeof(path), "%s/libbloodcast_ui.dylib", exe);
            if (n > 0 && (size_t)n < sizeof(path)) {
                g_ui_handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            }
        }
    }
    if (g_ui_handle == NULL) {
        g_ui_handle = dlopen("@executable_path/libbloodcast_ui.dylib", RTLD_NOW | RTLD_LOCAL);
    }
    if (g_ui_handle == NULL) {
        fprintf(stderr, "bloodcast: failed to load libbloodcast_ui.dylib: %s\n", dlerror());
        return -1;
    }
    p_init = (fn_init_t)dlsym(g_ui_handle, "bc_ui_init");
    p_wait = (fn_wait_t)dlsym(g_ui_handle, "bc_ui_wait_event");
    p_clear = (fn_clear_t)dlsym(g_ui_handle, "bc_ui_clear_results");
    p_push = (fn_push_t)dlsym(g_ui_handle, "bc_ui_push_result");
    p_render = (fn_render_t)dlsym(g_ui_handle, "bc_ui_render_results");
    p_hide = (fn_hide_t)dlsym(g_ui_handle, "bc_ui_hide");
    p_open = (fn_open_t)dlsym(g_ui_handle, "bc_ui_open_app");
    p_cmd = (fn_cmd_t)dlsym(g_ui_handle, "bc_ui_run_window_cmd");
    p_shutdown = (fn_shutdown_t)dlsym(g_ui_handle, "bc_ui_shutdown");
    if (!p_init || !p_wait || !p_clear || !p_push || !p_render || !p_hide || !p_open || !p_cmd || !p_shutdown) {
        fprintf(stderr, "bloodcast: libbloodcast_ui.dylib missing required symbols\n");
        p_init = NULL;
        p_wait = NULL;
        p_clear = NULL;
        p_push = NULL;
        p_render = NULL;
        p_hide = NULL;
        p_open = NULL;
        p_cmd = NULL;
        p_shutdown = NULL;
        dlclose(g_ui_handle);
        g_ui_handle = NULL;
        return -2;
    }
    return 0;
}

uint32_t bc_is_app_bundle(void) {
    char exe[PATH_MAX];
    if (bc_get_exe_path(exe, sizeof(exe)) != 0) {
        return 0;
    }
    return strstr(exe, ".app/Contents/MacOS/") != NULL ? 1u : 0u;
}

int32_t bc_ui_init(uint32_t open_immediately) {
    if (bc_load_ui_lib() != 0) {
        return -1;
    }
    return p_init(open_immediately);
}

int32_t bc_ui_wait_event(uint8_t *query_buf, size_t query_cap, bc_ui_event_t *out_ev) {
    if (!p_wait) return -1;
    return p_wait(query_buf, query_cap, out_ev);
}

void bc_ui_clear_results(void) {
    if (p_clear) p_clear();
}

void bc_ui_push_result(
    uint8_t kind,
    const uint8_t *name_ptr,
    size_t name_len,
    const uint8_t *target_ptr,
    size_t target_len,
    int64_t score
) {
    if (p_push) p_push(kind, name_ptr, name_len, target_ptr, target_len, score);
}

void bc_ui_render_results(void) {
    if (p_render) p_render();
}

void bc_ui_hide(void) {
    if (p_hide) p_hide();
}

int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len) {
    if (!p_open) return -1;
    return p_open(path_ptr, path_len);
}

int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len) {
    if (!p_cmd) return -1;
    return p_cmd(cmd_ptr, cmd_len);
}

void bc_ui_shutdown(void) {
    if (p_shutdown) p_shutdown();
}
