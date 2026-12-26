#ifndef CLARET_ABI_H
#define CLARET_ABI_H

#include <stddef.h>
#include <stdint.h>

enum {
    BC_UI_ABI_VERSION = 10,
};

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
    BC_EV_HIDDEN = 13,
    BC_EV_BACK = 14,
    BC_EV_ACTIONS = 15,
    BC_EV_TAB_BACK = 16,
    BC_EV_HOTKEY = 17,
    BC_EV_COPY_FILE = 18,
    BC_EV_SCROLL = 19,
    BC_EV_FAILED = 20,
};

enum {
    BC_DISMISS_BLUR = 0,
    BC_DISMISS_HOTKEY = 1,
    BC_DISMISS_ESCAPE = 2,
    BC_DISMISS_ACTIVATED = 3,
};

enum {
    BC_CAP_DISMISS_ON_ACTIVATE = 1u << 0,
    BC_CAP_REVEALABLE = 1u << 1,
    BC_CAP_COPYABLE = 1u << 2,
    BC_CAP_QUICKLOOKABLE = 1u << 3,
    BC_CAP_TABBABLE = 1u << 4,
    BC_CAP_RUNNING = 1u << 5,
    BC_CAP_SHOWS_HOTKEY = 1u << 6,
    BC_CAP_FILE = 1u << 7,
};

enum {
    BC_MODE_FILE_SEARCH = 1u << 0,
    BC_MODE_INLINE_FILES = 1u << 1,
    BC_MODE_NEW_USER = 1u << 2,
    BC_MODE_ACTIONS = 1u << 3,
    BC_MODE_BROWSING = 1u << 4,
    BC_MODE_OPENING = 1u << 5,
};

typedef struct {
    uint32_t kind;
    uint32_t query_len;
    uint32_t row_index;
} bc_ui_event_t;

typedef struct {
    uint32_t abi_version;
    void (*apply_config)(
        const uint8_t *hotkey_ptr,
        size_t hotkey_len,
        uint32_t theme_id,
        uint32_t accent_rgb,
        uint32_t has_accent,
        uint32_t bg_rgb,
        uint32_t has_bg,
        const uint8_t *placeholder_ptr,
        size_t placeholder_len,
        uint32_t panel_width,
        uint32_t look
    );
    void (*set_walk_config)(
        uint32_t use_defaults,
        uint64_t walk_sig,
        const uint8_t *folders_ptr,
        size_t folders_len,
        const uint8_t *skips_ptr,
        size_t skips_len
    );
    void (*watch_config)(const uint8_t *dir_ptr, size_t dir_len);
    uint64_t (*config_stamp)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*init)(uint32_t open_immediately);
    int32_t (*wait_event)(uint8_t *query_buf, size_t query_cap, bc_ui_event_t *out_ev);
    void (*clear_results)(void);
    void (*push_result)(
        uint8_t kind,
        uint32_t caps,
        const uint8_t *name_ptr,
        size_t name_len,
        const uint8_t *target_ptr,
        size_t target_len,
        const uint8_t *detail_ptr,
        size_t detail_len,
        const uint8_t *keys_ptr,
        size_t keys_len,
        int64_t mtime
    );
    void (*render_results)(uint32_t mode_flags);
    void (*set_title)(const uint8_t *title_ptr, size_t title_len);
    void (*set_note)(const uint8_t *note_ptr, size_t note_len, uint32_t first, uint32_t total);
    void (*show_notice)(const uint8_t *msg_ptr, size_t msg_len, uint32_t capture);
    int32_t (*try_hotkey)(const uint8_t *spec_ptr, size_t spec_len);
    void (*present_panel)(void);
    void (*hide)(void);
    void (*set_query)(const uint8_t *query_ptr, size_t query_len, uint32_t select_all);
    int32_t (*open_app)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*open_path)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*open_url)(const uint8_t *target_ptr, size_t target_len);
    int32_t (*run_shell_cmd)(const uint8_t *cmd_ptr, size_t cmd_len);
    int32_t (*open_text_file)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*reveal_path)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*quicklook_path)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*copy_text)(const uint8_t *text_ptr, size_t text_len);
    int32_t (*copy_file)(const uint8_t *path_ptr, size_t path_len);
    int32_t (*search_finder)(const uint8_t *query_ptr, size_t query_len);
    int32_t (*run_window_cmd)(const uint8_t *cmd_ptr, size_t cmd_len);
    void (*files_start)(const uint8_t *home_ptr, size_t home_len);
    uint64_t (*files_len)(void);
    uint64_t (*files_copy)(uint8_t *buf_ptr, size_t buf_cap);
    void (*recent_start)(const uint8_t *home_ptr, size_t home_len);
    uint64_t (*recent_copy)(uint8_t *buf_ptr, size_t buf_cap);
    void (*record_usage_async)(
        const uint8_t *frec_path_ptr,
        size_t frec_path_len,
        const uint8_t *qh_path_ptr,
        size_t qh_path_len,
        const uint8_t *id_ptr,
        size_t id_len,
        const uint8_t *norm_q_ptr,
        size_t norm_q_len,
        uint64_t now_ts
    );
    uint32_t (*frecency_pending)(void);
    uint32_t (*persist_errors)(void);
    void (*apps_check_start)(
        const uint8_t *home_ptr,
        size_t home_len,
        const uint8_t *frec_ptr,
        size_t frec_len
    );
    uint64_t (*app_names_copy)(uint8_t *buf_ptr, size_t buf_cap);
    uint64_t (*running_apps_copy)(uint8_t *buf_ptr, size_t buf_cap);
    uint64_t (*apps_for_file_copy)(const uint8_t *path_ptr, size_t path_len, uint8_t *buf_ptr, size_t buf_cap);
    int32_t (*open_with)(const uint8_t *path_ptr, size_t path_len, const uint8_t *app_ptr, size_t app_len);
    int32_t (*quit_app)(const uint8_t *path_ptr, size_t path_len);
    void (*shutdown)(void);
} bc_ui_api_t;

typedef const bc_ui_api_t *(*bc_ui_api_fn_t)(uint32_t expected_version);

const bc_ui_api_t *bc_ui_api(uint32_t expected_version);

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
    uint32_t panel_width,
    uint32_t look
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
int32_t bc_ui_wait_event(uint8_t *query_buf, size_t query_cap, bc_ui_event_t *out_ev);
void bc_ui_clear_results(void);
void bc_ui_push_result(
    uint8_t kind,
    uint32_t caps,
    const uint8_t *name_ptr,
    size_t name_len,
    const uint8_t *target_ptr,
    size_t target_len,
    const uint8_t *detail_ptr,
    size_t detail_len,
    const uint8_t *keys_ptr,
    size_t keys_len,
    int64_t mtime
);
void bc_ui_render_results(uint32_t mode_flags);
void bc_ui_set_title(const uint8_t *title_ptr, size_t title_len);
void bc_ui_set_note(const uint8_t *note_ptr, size_t note_len, uint32_t first, uint32_t total);
void bc_ui_show_notice(const uint8_t *msg_ptr, size_t msg_len, uint32_t capture);
int32_t bc_ui_try_hotkey(const uint8_t *spec_ptr, size_t spec_len);
void bc_ui_present_panel(void);
void bc_ui_hide(void);
void bc_ui_set_query(const uint8_t *query_ptr, size_t query_len, uint32_t select_all);
int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_open_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_open_url(const uint8_t *target_ptr, size_t target_len);
int32_t bc_ui_run_shell_cmd(const uint8_t *cmd_ptr, size_t cmd_len);
int32_t bc_ui_open_text_file(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_reveal_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_quicklook_path(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_copy_text(const uint8_t *text_ptr, size_t text_len);
int32_t bc_ui_copy_file(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_search_finder(const uint8_t *query_ptr, size_t query_len);
int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len);
void bc_ui_files_start(const uint8_t *home_ptr, size_t home_len);
uint64_t bc_ui_files_len(void);
uint64_t bc_ui_files_copy(uint8_t *buf_ptr, size_t buf_cap);
void bc_ui_recent_start(const uint8_t *home_ptr, size_t home_len);
uint64_t bc_ui_recent_copy(uint8_t *buf_ptr, size_t buf_cap);
void bc_ui_record_usage_async(
    const uint8_t *frec_path_ptr,
    size_t frec_path_len,
    const uint8_t *qh_path_ptr,
    size_t qh_path_len,
    const uint8_t *id_ptr,
    size_t id_len,
    const uint8_t *norm_q_ptr,
    size_t norm_q_len,
    uint64_t now_ts
);
uint32_t bc_ui_frecency_pending(void);
uint32_t bc_ui_persist_errors(void);
void bc_ui_apps_check_start(
    const uint8_t *home_ptr,
    size_t home_len,
    const uint8_t *frec_ptr,
    size_t frec_len
);
uint64_t bc_ui_app_names_copy(uint8_t *buf_ptr, size_t buf_cap);
uint64_t bc_ui_running_apps_copy(uint8_t *buf_ptr, size_t buf_cap);
uint64_t bc_ui_apps_for_file_copy(const uint8_t *path_ptr, size_t path_len, uint8_t *buf_ptr, size_t buf_cap);
int32_t bc_ui_open_with(const uint8_t *path_ptr, size_t path_len, const uint8_t *app_ptr, size_t app_len);
int32_t bc_ui_quit_app(const uint8_t *path_ptr, size_t path_len);
void bc_ui_shutdown(void);

#endif
