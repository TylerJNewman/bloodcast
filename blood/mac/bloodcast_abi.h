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
};

typedef struct {
    uint32_t kind;
    uint32_t query_len;
    uint32_t row_index;
} bc_ui_event_t;

uint32_t bc_is_app_bundle(void);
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
void bc_ui_render_results(uint64_t elapsed_ns, uint64_t total_items, uint32_t is_search);
void bc_ui_hide(void);
int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len);
int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len);
void bc_ui_shutdown(void);

#endif
