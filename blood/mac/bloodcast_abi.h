#ifndef BLOODCAST_ABI_H
#define BLOODCAST_ABI_H

#include <stddef.h>
#include <stdint.h>

enum {
    BC_EV_QUIT = 0,
    BC_EV_QUERY = 1,
    BC_EV_ACTIVATE = 2,
    BC_EV_REFRESH = 3,
    BC_EV_SHOW = 4,
    BC_EV_REVEAL = 5,
    BC_EV_COPY_PATH = 6,
    BC_EV_TAB = 7,
    BC_EV_FILES_READY = 8,
    BC_EV_QUICKLOOK = 9,
    BC_EV_RECENT_READY = 10,
    BC_EV_CONFIG_CHANGED = 11,
    BC_EV_OPEN_CONFIG = 12,
};

typedef struct {
    uint32_t kind;
    uint32_t query_len;
    uint32_t row_index;
} bc_ui_event_t;

uint32_t bc_is_app_bundle(void);
void bc_ui_apply_config(
    const uint8_t *hotkey_ptr,
    size_t hotkey_len,
    uint32_t theme_id,
    uint32_t accent_rgb,
    uint32_t has_accent,
    uint32_t bg_rgb,
    uint32_t has_bg,
    const uint8_t *placeholder_ptr,
    size_t placeholder_len,
    uint32_t panel_width
);
void bc_ui_set_walk_config(
    uint32_t use_defaults,
    uint64_t walk_sig,
    const uint8_t *folders_ptr,
    size_t folders_len,
    const uint8_t *skips_ptr,
    size_t skips_len
);
void bc_ui_watch_config(const uint8_t *dir_ptr, size_t dir_len);
uint64_t bc_ui_config_stamp(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_init(uint32_t open_immediately);
int32_t bc_ui_wait_event(
    uint8_t *query_buf,
    size_t query_cap,
    bc_ui_event_t *out_ev
);
void bc_ui_clear_results(void);
void bc_ui_push_result(
    uint8_t kind,
    const uint8_t *name_ptr,
    size_t name_len,
    const uint8_t *target_ptr,
    size_t target_len,
    int64_t score
);
void bc_ui_render_results(void);
void bc_ui_hide(void);
void bc_ui_set_query(const uint8_t *query_ptr, size_t query_len);
int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_open_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_open_url(const uint8_t *target_ptr, size_t target_len);
int32_t bc_ui_run_shell_cmd(const uint8_t *cmd_ptr, size_t cmd_len);
int32_t bc_ui_open_text_file(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_reveal_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_quicklook_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_copy_text(const uint8_t *text_ptr, size_t text_len);
int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len);
void bc_ui_files_start(const uint8_t *home_ptr, size_t home_len);
uint64_t bc_ui_files_len(void);
uint64_t bc_ui_files_copy(uint8_t *buf_ptr, size_t buf_cap);
void bc_ui_recent_start(const uint8_t *home_ptr, size_t home_len);
uint64_t bc_ui_recent_copy(uint8_t *buf_ptr, size_t buf_cap);
void bc_ui_record_frecency_async(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *id_ptr,
    size_t id_len,
    uint64_t now_ts
);
void bc_ui_record_query_history_async(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *query_ptr,
    size_t query_len,
    const uint8_t *id_ptr,
    size_t id_len,
    uint64_t now_ts
);
void bc_ui_set_resume_secs(uint32_t secs);
uint32_t bc_ui_frecency_pending(void);
void bc_ui_apps_check_start(
    const uint8_t *home_ptr,
    size_t home_len,
    const uint8_t *frec_ptr,
    size_t frec_len
);
void bc_ui_shutdown(void);

#endif
