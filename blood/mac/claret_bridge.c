#include "mac/claret_abi.h"

#include <dlfcn.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static void *g_ui_handle = NULL;
static const bc_ui_api_t *g_api = NULL;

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

uint32_t bc_is_app_bundle(void) {
    char exe[PATH_MAX];
    if (bc_get_exe_path(exe, sizeof(exe)) != 0) {
        return 0;
    }
    return strstr(exe, ".app/Contents/MacOS/") != NULL ? 1u : 0u;
}

static int bc_load_ui_dylib(void) {
    if (g_api != NULL) {
        return 0;
    }
    char exe[PATH_MAX];
    char path[PATH_MAX];
    const char *env_path = getenv("CLARET_UI_DYLIB");
    if (env_path != NULL && env_path[0] != '\0') {
        g_ui_handle = dlopen(env_path, RTLD_NOW | RTLD_LOCAL);
    }
    if (g_ui_handle == NULL && bc_get_exe_path(exe, sizeof(exe)) == 0) {
        char *slash = strrchr(exe, '/');
        if (slash != NULL) {
            *slash = '\0';
            if (snprintf(path, sizeof(path), "%s/libclaret_ui.dylib", exe) < (int)sizeof(path)) {
                g_ui_handle = dlopen(path, RTLD_NOW | RTLD_LOCAL);
            }
        }
    }
    if (g_ui_handle == NULL) {
        g_ui_handle = dlopen("@executable_path/libclaret_ui.dylib", RTLD_NOW | RTLD_LOCAL);
    }
    if (g_ui_handle == NULL) {
        fprintf(stderr, "claret: failed to load libclaret_ui.dylib: %s\n", dlerror());
        return -1;
    }

    bc_ui_api_fn_t getter = (bc_ui_api_fn_t)dlsym(g_ui_handle, "bc_ui_api");
    const bc_ui_api_t *api = getter != NULL ? getter(BC_UI_ABI_VERSION) : NULL;
    if (api == NULL || api->abi_version != BC_UI_ABI_VERSION) {
        fprintf(stderr, "claret: libclaret_ui.dylib ABI mismatch (expected %u)\n", BC_UI_ABI_VERSION);
        dlclose(g_ui_handle);
        g_ui_handle = NULL;
        return -2;
    }
    g_api = api;
    return 0;
}

void bc_ui_apply_config(
    const uint8_t *hotkey_ptr, size_t hotkey_len,
    uint32_t theme_id, uint32_t accent_rgb, uint32_t has_accent,
    uint32_t bg_rgb, uint32_t has_bg,
    const uint8_t *placeholder_ptr, size_t placeholder_len, uint32_t panel_width, uint32_t look
) {
    if (bc_load_ui_dylib() != 0) return;
    g_api->apply_config(hotkey_ptr, hotkey_len, theme_id, accent_rgb, has_accent, bg_rgb, has_bg, placeholder_ptr, placeholder_len, panel_width, look);
}

void bc_ui_set_walk_config(
    uint32_t use_defaults, uint64_t walk_sig,
    const uint8_t *folders_ptr, size_t folders_len,
    const uint8_t *skips_ptr, size_t skips_len
) {
    if (bc_load_ui_dylib() != 0) return;
    g_api->set_walk_config(use_defaults, walk_sig, folders_ptr, folders_len, skips_ptr, skips_len);
}

void bc_ui_watch_config(const uint8_t *dir_ptr, size_t dir_len) {
    if (bc_load_ui_dylib() != 0) return;
    g_api->watch_config(dir_ptr, dir_len);
}

uint64_t bc_ui_config_stamp(const uint8_t *path_ptr, size_t path_len) {
    if (bc_load_ui_dylib() != 0) return 0;
    return g_api->config_stamp(path_ptr, path_len);
}

int32_t bc_ui_init(uint32_t open_immediately) {
    int rc = bc_load_ui_dylib();
    if (rc != 0) return rc;
    return g_api->init(open_immediately);
}

int32_t bc_ui_wait_event(uint8_t *query_buf, size_t query_cap, bc_ui_event_t *out_ev) {
    if (g_api == NULL) return -1;
    return g_api->wait_event(query_buf, query_cap, out_ev);
}

void bc_ui_clear_results(void) {
    if (g_api != NULL) g_api->clear_results();
}

void bc_ui_push_result(
    uint8_t kind, uint32_t caps,
    const uint8_t *name_ptr, size_t name_len,
    const uint8_t *target_ptr, size_t target_len,
    const uint8_t *detail_ptr, size_t detail_len,
    const uint8_t *keys_ptr, size_t keys_len, int64_t mtime
) {
    if (g_api != NULL) g_api->push_result(kind, caps, name_ptr, name_len, target_ptr, target_len, detail_ptr, detail_len, keys_ptr, keys_len, mtime);
}

void bc_ui_render_results(uint32_t mode_flags) {
    if (g_api != NULL) g_api->render_results(mode_flags);
}

void bc_ui_set_note(const uint8_t *note_ptr, size_t note_len, uint32_t first, uint32_t total) {
    if (g_api != NULL) g_api->set_note(note_ptr, note_len, first, total);
}

void bc_ui_set_title(const uint8_t *title_ptr, size_t title_len) {
    if (g_api != NULL) g_api->set_title(title_ptr, title_len);
}

void bc_ui_show_notice(const uint8_t *msg_ptr, size_t msg_len, uint32_t capture) {
    if (g_api != NULL) g_api->show_notice(msg_ptr, msg_len, capture);
}

int32_t bc_ui_try_hotkey(const uint8_t *spec_ptr, size_t spec_len) {
    return g_api != NULL ? g_api->try_hotkey(spec_ptr, spec_len) : -1;
}

void bc_ui_present_panel(void) {
    if (g_api != NULL) g_api->present_panel();
}

void bc_ui_hide(void) {
    if (g_api != NULL) g_api->hide();
}

void bc_ui_set_query(const uint8_t *query_ptr, size_t query_len, uint32_t select_all) {
    if (g_api != NULL) g_api->set_query(query_ptr, query_len, select_all);
}

int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->open_app(path_ptr, path_len) : -1;
}

int32_t bc_ui_open_path(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->open_path(path_ptr, path_len) : -1;
}

int32_t bc_ui_open_url(const uint8_t *target_ptr, size_t target_len) {
    return g_api != NULL ? g_api->open_url(target_ptr, target_len) : -1;
}

int32_t bc_ui_run_shell_cmd(const uint8_t *cmd_ptr, size_t cmd_len) {
    return g_api != NULL ? g_api->run_shell_cmd(cmd_ptr, cmd_len) : -1;
}

int32_t bc_ui_open_text_file(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->open_text_file(path_ptr, path_len) : -1;
}

int32_t bc_ui_reveal_path(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->reveal_path(path_ptr, path_len) : -1;
}

int32_t bc_ui_quicklook_path(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->quicklook_path(path_ptr, path_len) : -1;
}

int32_t bc_ui_copy_file(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->copy_file(path_ptr, path_len) : -1;
}

int32_t bc_ui_search_finder(const uint8_t *query_ptr, size_t query_len) {
    return g_api != NULL ? g_api->search_finder(query_ptr, query_len) : -1;
}

int32_t bc_ui_copy_text(const uint8_t *text_ptr, size_t text_len) {
    return g_api != NULL ? g_api->copy_text(text_ptr, text_len) : -1;
}

int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len) {
    return g_api != NULL ? g_api->run_window_cmd(cmd_ptr, cmd_len) : -1;
}

void bc_ui_files_start(const uint8_t *home_ptr, size_t home_len) {
    if (g_api != NULL) g_api->files_start(home_ptr, home_len);
}

uint64_t bc_ui_files_len(void) {
    return g_api != NULL ? g_api->files_len() : 0;
}

uint64_t bc_ui_files_copy(uint8_t *buf_ptr, size_t buf_cap) {
    return g_api != NULL ? g_api->files_copy(buf_ptr, buf_cap) : 0;
}

void bc_ui_recent_start(const uint8_t *home_ptr, size_t home_len) {
    if (g_api != NULL) g_api->recent_start(home_ptr, home_len);
}

uint64_t bc_ui_recent_copy(uint8_t *buf_ptr, size_t buf_cap) {
    return g_api != NULL ? g_api->recent_copy(buf_ptr, buf_cap) : 0;
}

void bc_ui_record_usage_async(
    const uint8_t *frec_path_ptr, size_t frec_path_len,
    const uint8_t *qh_path_ptr, size_t qh_path_len,
    const uint8_t *id_ptr, size_t id_len,
    const uint8_t *norm_q_ptr, size_t norm_q_len,
    uint64_t now_ts
) {
    if (g_api != NULL) {
        g_api->record_usage_async(frec_path_ptr, frec_path_len, qh_path_ptr, qh_path_len, id_ptr, id_len, norm_q_ptr, norm_q_len, now_ts);
    }
}

uint32_t bc_ui_frecency_pending(void) {
    return g_api != NULL ? g_api->frecency_pending() : 0;
}

uint32_t bc_ui_persist_errors(void) {
    return g_api != NULL ? g_api->persist_errors() : 0;
}

void bc_ui_apps_check_start(
    const uint8_t *home_ptr, size_t home_len,
    const uint8_t *frec_ptr, size_t frec_len
) {
    if (g_api != NULL) g_api->apps_check_start(home_ptr, home_len, frec_ptr, frec_len);
}

uint64_t bc_ui_app_names_copy(uint8_t *buf_ptr, size_t buf_cap) {
    return g_api != NULL ? g_api->app_names_copy(buf_ptr, buf_cap) : 0;
}

uint64_t bc_ui_apps_for_file_copy(const uint8_t *path_ptr, size_t path_len, uint8_t *buf_ptr, size_t buf_cap) {
    return g_api != NULL ? g_api->apps_for_file_copy(path_ptr, path_len, buf_ptr, buf_cap) : 0;
}

int32_t bc_ui_open_with(const uint8_t *path_ptr, size_t path_len, const uint8_t *app_ptr, size_t app_len) {
    return g_api != NULL ? g_api->open_with(path_ptr, path_len, app_ptr, app_len) : -1;
}

int32_t bc_ui_quit_app(const uint8_t *path_ptr, size_t path_len) {
    return g_api != NULL ? g_api->quit_app(path_ptr, path_len) : -1;
}

uint64_t bc_ui_running_apps_copy(uint8_t *buf_ptr, size_t buf_cap) {
    return g_api != NULL ? g_api->running_apps_copy(buf_ptr, buf_cap) : 0;
}

void bc_ui_shutdown(void) {
    if (g_api != NULL) g_api->shutdown();
}
