#import "mac/bc_internal.h"

enum {
    BC_MAX_RESULTS = 8,
    BC_HEADER_H = 66,
    BC_FOOTER_H = 32,
    BC_ROW_H = 42,
    BC_LIST_PAD = 10,
    BC_EDGE = 26,
    BC_TEXT_X = 62,
    BC_CARET_GAP = 2,
    BC_LABEL_INSET = 2,
    BC_EV_Q_CAP = 64,
    BC_WAKE_SUBTYPE = 0x4243,
    BC_WAKE_DATA1 = 0x4243574B,
};

typedef struct {
    uint32_t kind;
    uint32_t row_index;
} bc_queued_ev_t;

typedef struct {
    int is_light;
    CGFloat bg_top_r, bg_top_g, bg_top_b, bg_top_a;
    CGFloat bg_bot_r, bg_bot_g, bg_bot_b, bg_bot_a;
    CGFloat acc_r, acc_g, acc_b;
    CGFloat border_r, border_g, border_b, border_a;
    CGFloat sheen_r, sheen_g, sheen_b, sheen_a;
    CGFloat txt_pri_r, txt_pri_g, txt_pri_b, txt_pri_a;
    CGFloat txt_sec_r, txt_sec_g, txt_sec_b, txt_sec_a;
    CGFloat txt_mut_r, txt_mut_g, txt_mut_b, txt_mut_a;
    CGFloat txt_path_sel_r, txt_path_sel_g, txt_path_sel_b, txt_path_sel_a;
    CGFloat row_bg_r, row_bg_g, row_bg_b, row_bg_a;
    CGFloat cmd_tint_sel_r, cmd_tint_sel_g, cmd_tint_sel_b, cmd_tint_sel_a;
} bc_theme_t;

static CGFloat g_panel_w = 640.0;
static bc_theme_t g_theme;
static int g_theme_ready = 0;
static uint32_t g_theme_gen = 1u;
static char g_cfg_hotkey[64] = "";
static char g_active_hotkey[64] = "__unset__";
static int g_hotkey_is_fallback = 0;
static char g_cfg_placeholder[80] = "Search apps and files";
static uint32_t g_mode_flags = 0u;
static int g_capture = 0;
static char g_picked_hotkey[64] = "";
static char g_failure[256] = "";
static uint32_t g_look = 0;
static NSString *g_title = @"";
static NSImage *g_title_icon = nil;
static int g_pending_select_all = 0;
static CGFloat g_laid_out_w = 0.0;
static CGFloat g_laid_out_h = 0.0;
static id g_outside_click_monitor = nil;

static dispatch_source_t g_cfg_watch_src = nil;
static dispatch_source_t g_cfg_file_watch_src = nil;
static ino_t g_cfg_file_ino = 0;
static dev_t g_cfg_file_dev = 0;
static char g_cfg_watch_dir[4096] = "";
static volatile int g_config_changed_flag = 0;
static uint64_t g_cfg_debounce_gen = 0;

static uint8_t g_result_kinds[BC_MAX_RESULTS];
static uint32_t g_result_caps[BC_MAX_RESULTS];
static NSString *g_result_dates[BC_MAX_RESULTS];
static uint32_t g_first = 0;
static uint32_t g_total = 0;
static CGFloat g_wheel = 0.0;
static BOOL g_announce = NO;
static NSView *g_scroll_thumb = nil;
static NSMutableArray<NSString *> *g_result_names = nil;
static NSMutableArray<NSString *> *g_result_targets = nil;
static NSMutableArray<NSString *> *g_result_details = nil;
static uint32_t g_result_count = 0;
static int32_t g_selected = 0;

static bc_queued_ev_t g_ev_q[BC_EV_Q_CAP];
static uint32_t g_ev_head = 0;
static uint32_t g_ev_tail = 0;
static uint32_t g_ev_count = 0;
volatile int g_files_ready_flag = 0;
volatile int g_recent_ready_flag = 0;
volatile int g_apps_refresh_flag = 0;
static int g_apps_delivered = 0;
atomic_int g_should_stop = 0;
static int g_initialized = 0;
pid_t g_prev_pid = 0;
uint64_t g_launch_gen = 0;

static EventHandlerRef g_event_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;
static dispatch_source_t g_sigterm_src = nil;
static dispatch_source_t g_sigint_src = nil;

static NSString *g_current_query = @"";
static NSString *g_hotkey_label = @"";
static NSUndoManager *g_undo_manager = nil;
static NSMutableDictionary<NSString *, NSImage *> *g_icon_cache = nil;
static NSStatusItem *g_status_item = nil;
static NSMenuItem *g_open_menu_item = nil;

@interface ClaretPanel : NSPanel
@end

@class ClaretDelegate;
@class ClaretRowView;
@class ClaretDropletView;

static ClaretPanel *g_panel = nil;
static ClaretDelegate *g_delegate = nil;
static NSVisualEffectView *g_vev = nil;
static ClaretDropletView *g_droplet_view = nil;
static NSTextField *g_search_field = nil;
static NSTextField *g_empty_label = nil;
static NSTextField *g_hint_label = nil;
static NSTextField *g_keys_label = nil;
static NSTextField *g_opens_label = nil;
static NSTextField *g_heading = nil;
static NSTextField *g_legend = nil;
static CGFloat g_heading_h = 0.0;
static NSString *g_note = @"";
static NSView *g_divider_bottom = nil;
static NSMutableArray<NSString *> *g_result_keys = nil;
static NSMutableArray<ClaretRowView *> *g_row_views = nil;
static NSView *g_tint_view = nil;
static NSView *g_divider_top = nil;
static CAGradientLayer *g_bg_gradient = nil;
static CAGradientLayer *g_top_sheen = nil;

static size_t bc_utf8_truncate_len(const char *s, size_t len, size_t cap) {
    if (len <= cap) {
        return len;
    }
    size_t n = cap;
    while (n > 0 && (((unsigned char)s[n]) & 0xC0) == 0x80) {
        n--;
    }
    if (n > 0) {
        unsigned char lead = (unsigned char)s[n - 1];
        size_t need = 1;
        if ((lead & 0x80) == 0) need = 1;
        else if ((lead & 0xE0) == 0xC0) need = 2;
        else if ((lead & 0xF0) == 0xE0) need = 3;
        else if ((lead & 0xF8) == 0xF0) need = 4;
        if (need > 1 && (n - 1) + need > cap) {
            n--;
        }
    }
    return n;
}

static void bc_wake_app(void) {
    @autoreleasepool {
        NSEvent *wake = [NSEvent otherEventWithType:NSEventTypeApplicationDefined
                                           location:NSZeroPoint
                                      modifierFlags:0
                                          timestamp:0
                                       windowNumber:0
                                            context:nil
                                            subtype:BC_WAKE_SUBTYPE
                                              data1:BC_WAKE_DATA1
                                              data2:0];
        if (wake != nil) {
            [NSApp postEvent:wake atStart:YES];
        }
    }
}

static int bc_can_deliver_bg_ready(void) {
    if (g_panel == nil || !g_panel.isVisible) {
        return 1;
    }
    return (g_mode_flags & (BC_MODE_FILE_SEARCH | BC_MODE_INLINE_FILES)) != 0u ? 1 : 0;
}

static int bc_can_deliver_apps_refresh(void) {
    return (g_panel == nil || !g_panel.isVisible || !g_apps_delivered) ? 1 : 0;
}

void bc_wake_if_deferred_ready(void) {
    if ((bc_can_deliver_bg_ready() && (g_files_ready_flag || g_recent_ready_flag)) ||
        (bc_can_deliver_apps_refresh() && g_apps_refresh_flag)) {
        bc_wake_app();
    }
}

static void bc_emit_event(uint32_t ev, uint32_t row_idx) {
    if (ev == BC_EV_QUERY && g_ev_count > 0) {
        uint32_t last = (g_ev_tail + BC_EV_Q_CAP - 1u) % BC_EV_Q_CAP;
        if (g_ev_q[last].kind == BC_EV_QUERY) {
            g_ev_q[last].row_index = row_idx;
            bc_wake_app();
            return;
        }
    }
    if (g_ev_count >= BC_EV_Q_CAP) {
        if (ev == BC_EV_QUERY) {
            bc_wake_app();
            return;
        }
        g_ev_head = (g_ev_head + 1u) % BC_EV_Q_CAP;
        g_ev_count--;
    }
    g_ev_q[g_ev_tail].kind = ev;
    g_ev_q[g_ev_tail].row_index = row_idx;
    g_ev_tail = (g_ev_tail + 1u) % BC_EV_Q_CAP;
    g_ev_count++;
    bc_wake_app();
}

static void bc_stop_outside_click_watch(void) {
    if (g_outside_click_monitor != nil) {
        [NSEvent removeMonitor:g_outside_click_monitor];
        g_outside_click_monitor = nil;
    }
}

static void bc_register_configured_hotkey(int force);

static void bc_set_capture(int on) {
    if (g_capture == on) {
        return;
    }
    g_capture = on;
    if (!on) {
        bc_register_configured_hotkey(1);
    } else if (g_hotkey_ref != NULL) {
        UnregisterEventHotKey(g_hotkey_ref);
        g_hotkey_ref = NULL;
    }
}

static void bc_dismiss_panel_visual(uint32_t reason, int emit_hidden) {
    bc_stop_outside_click_watch();
    bc_set_capture(0);
    if (g_panel != nil && g_panel.isVisible) {
        [g_panel orderOut:nil];
        if (emit_hidden) {
            bc_emit_event(BC_EV_HIDDEN, reason);
        }
    }
    bc_wake_if_deferred_ready();
}

static void bc_start_outside_click_watch(void) {
    bc_stop_outside_click_watch();
    g_outside_click_monitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskLeftMouseDown | NSEventMaskRightMouseDown | NSEventMaskOtherMouseDown)
                                                                     handler:^(NSEvent *ev) {
        (void)ev;
        bc_dismiss_panel_visual(BC_DISMISS_BLUR, 1);
    }];
}

void bc_hide_app_if_panel_hidden(void) {
    if (g_panel != nil && !g_panel.isVisible && [NSApp isActive]) {
        [NSApp hide:nil];
    }
}

void bc_fail(uint64_t gen, NSString *message) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gen != g_launch_gen || g_panel == nil || g_panel.isVisible) {
            bc_hide_app_if_panel_hidden();
            return;
        }
        const char *text = message.UTF8String;
        size_t n = bc_utf8_truncate_len(text, strlen(text), sizeof(g_failure) - 1);
        memcpy(g_failure, text, n);
        g_failure[n] = '\0';
        bc_emit_event(BC_EV_FAILED, 0);
    });
}

static void bc_trigger_activate(uint32_t idx) {
    if (idx >= g_result_count) {
        return;
    }
    if ((g_result_caps[idx] & BC_CAP_DISMISS_ON_ACTIVATE) != 0u) {
        bc_dismiss_panel_visual(BC_DISMISS_ACTIVATED, 0);
    }
    bc_emit_event(BC_EV_ACTIVATE, idx);
}

static void bc_trigger_path_action(uint32_t ev, uint32_t idx) {
    if (idx >= g_result_count) {
        return;
    }
    uint32_t cap = g_result_caps[idx];
    uint32_t need = 0u;
    if (ev == BC_EV_REVEAL) need = BC_CAP_REVEALABLE;
    else if (ev == BC_EV_COPY_PATH) need = BC_CAP_COPYABLE;
    else if (ev == BC_EV_QUICKLOOK) need = BC_CAP_QUICKLOOKABLE;
    else if (ev == BC_EV_COPY_FILE) need = BC_CAP_FILE;
    if (need == 0u || (cap & need) == 0u) {
        return;
    }
    bc_dismiss_panel_visual(BC_DISMISS_ACTIVATED, 0);
    bc_emit_event(ev, idx);
}

static NSColor *bc_rgba(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
}

static CGFloat bc_clamp_ch(CGFloat v) {
    if (v < 0.0) return 0.0;
    if (v > 255.0) return 255.0;
    return v;
}

static void bc_theme_apply_accent(bc_theme_t *t, CGFloat r, CGFloat g, CGFloat b) {
    t->acc_r = r;
    t->acc_g = g;
    t->acc_b = b;
    t->border_r = r;
    t->border_g = g;
    t->border_b = b;
    t->border_a = t->is_light ? 0.28 : 0.36;
    t->sheen_r = r;
    t->sheen_g = g;
    t->sheen_b = b;
    t->sheen_a = t->is_light ? 0.35 : 0.55;
    t->row_bg_r = r;
    t->row_bg_g = g;
    t->row_bg_b = b;
    t->row_bg_a = t->is_light ? 0.14 : 0.22;
    if (t->is_light) {
        t->cmd_tint_sel_r = bc_clamp_ch(r * 0.72);
        t->cmd_tint_sel_g = bc_clamp_ch(g * 0.72);
        t->cmd_tint_sel_b = bc_clamp_ch(b * 0.72);
        t->cmd_tint_sel_a = 1.0;
    } else {
        t->cmd_tint_sel_r = bc_clamp_ch(r * 0.70 + 82.0);
        t->cmd_tint_sel_g = bc_clamp_ch(g * 0.70 + 82.0);
        t->cmd_tint_sel_b = bc_clamp_ch(b * 0.70 + 82.0);
        t->cmd_tint_sel_a = 1.0;
    }
}

static void bc_theme_apply_text(bc_theme_t *t) {
    if (t->is_light) {
        t->txt_pri_r = 22.0; t->txt_pri_g = 22.0; t->txt_pri_b = 26.0; t->txt_pri_a = 1.0;
        t->txt_sec_r = 46.0; t->txt_sec_g = 46.0; t->txt_sec_b = 54.0; t->txt_sec_a = 0.92;
        t->txt_mut_r = 104.0; t->txt_mut_g = 104.0; t->txt_mut_b = 114.0; t->txt_mut_a = 1.0;
        t->txt_path_sel_r = 68.0; t->txt_path_sel_g = 68.0; t->txt_path_sel_b = 78.0; t->txt_path_sel_a = 0.88;
    } else {
        t->txt_pri_r = 248.0; t->txt_pri_g = 248.0; t->txt_pri_b = 250.0; t->txt_pri_a = 1.0;
        t->txt_sec_r = 230.0; t->txt_sec_g = 232.0; t->txt_sec_b = 236.0; t->txt_sec_a = 0.92;
        t->txt_mut_r = 186.0; t->txt_mut_g = 190.0; t->txt_mut_b = 198.0; t->txt_mut_a = 0.68;
        t->txt_path_sel_r = 216.0; t->txt_path_sel_g = 220.0; t->txt_path_sel_b = 228.0; t->txt_path_sel_a = 0.86;
    }
}

typedef struct {
    const char *symbol;
    CGFloat r, g, b;
} bc_look_t;

static const bc_look_t BC_LOOKS[10] = {
    { "drop", 224, 72, 86 },
    { "drop", 72, 156, 248 },
    { "rain", 54, 198, 208 },
    { "sun.max.fill", 250, 204, 72 },
    { "hexagon.fill", 240, 154, 48 },
    { "leaf.fill", 88, 196, 124 },
    { "flame.fill", 255, 116, 66 },
    { "moon.fill", 154, 150, 255 },
    { "blossom", 255, 138, 180 },
    { "pearl", 214, 218, 232 },
};

static void bc_compute_theme(uint32_t theme_id, uint32_t accent_rgb, uint32_t has_accent, uint32_t bg_rgb, uint32_t has_bg) {
    bc_theme_t t;
    memset(&t, 0, sizeof(t));
    const bc_look_t *look = &BC_LOOKS[g_look];
    if (theme_id == 0 && g_look == 0 && !has_accent && !has_bg) {
        t.is_light = 0;
        t.bg_top_r = 44.0; t.bg_top_g = 14.0; t.bg_top_b = 19.0; t.bg_top_a = 0.84;
        t.bg_bot_r = 20.0; t.bg_bot_g = 10.0; t.bg_bot_b = 12.0; t.bg_bot_a = 0.90;
        t.acc_r = 224.0; t.acc_g = 72.0; t.acc_b = 86.0;
        t.border_r = 220.0; t.border_g = 62.0; t.border_b = 74.0; t.border_a = 0.36;
        t.sheen_r = 236.0; t.sheen_g = 74.0; t.sheen_b = 88.0; t.sheen_a = 0.55;
        t.txt_pri_r = 250.0; t.txt_pri_g = 240.0; t.txt_pri_b = 240.0; t.txt_pri_a = 1.0;
        t.txt_sec_r = 236.0; t.txt_sec_g = 222.0; t.txt_sec_b = 224.0; t.txt_sec_a = 0.92;
        t.txt_mut_r = 214.0; t.txt_mut_g = 174.0; t.txt_mut_b = 178.0; t.txt_mut_a = 0.68;
        t.txt_path_sel_r = 232.0; t.txt_path_sel_g = 194.0; t.txt_path_sel_b = 198.0; t.txt_path_sel_a = 0.86;
        t.row_bg_r = 196.0; t.row_bg_g = 40.0; t.row_bg_b = 56.0; t.row_bg_a = 0.25;
        t.cmd_tint_sel_r = 255.0; t.cmd_tint_sel_g = 168.0; t.cmd_tint_sel_b = 176.0; t.cmd_tint_sel_a = 1.0;
        g_theme = t;
        g_theme_ready = 1;
        g_theme_gen++;
        return;
    }

    CGFloat ar = 224.0, ag = 72.0, ab = 86.0;
    if (theme_id == 1) {
        t.is_light = 0;
        t.bg_top_r = 34.0; t.bg_top_g = 36.0; t.bg_top_b = 40.0; t.bg_top_a = 0.86;
        t.bg_bot_r = 20.0; t.bg_bot_g = 22.0; t.bg_bot_b = 26.0; t.bg_bot_a = 0.92;
        ar = 148.0; ag = 163.0; ab = 184.0;
    } else if (theme_id == 2) {
        t.is_light = 0;
        t.bg_top_r = 18.0; t.bg_top_g = 26.0; t.bg_top_b = 44.0; t.bg_top_a = 0.86;
        t.bg_bot_r = 11.0; t.bg_bot_g = 15.0; t.bg_bot_b = 26.0; t.bg_bot_a = 0.92;
        ar = 96.0; ag = 165.0; ab = 250.0;
    } else if (theme_id == 3) {
        t.is_light = 0;
        t.bg_top_r = 42.0; t.bg_top_g = 28.0; t.bg_top_b = 16.0; t.bg_top_a = 0.86;
        t.bg_bot_r = 22.0; t.bg_bot_g = 15.0; t.bg_bot_b = 10.0; t.bg_bot_a = 0.92;
        ar = 245.0; ag = 158.0; ab = 11.0;
    } else if (theme_id == 4) {
        t.is_light = 0;
        t.bg_top_r = 16.0; t.bg_top_g = 36.0; t.bg_top_b = 28.0; t.bg_top_a = 0.86;
        t.bg_bot_r = 10.0; t.bg_bot_g = 20.0; t.bg_bot_b = 16.0; t.bg_bot_a = 0.92;
        ar = 52.0; ag = 211.0; ab = 153.0;
    } else if (theme_id == 5) {
        t.is_light = 1;
        t.bg_top_r = 250.0; t.bg_top_g = 248.0; t.bg_top_b = 248.0; t.bg_top_a = 0.88;
        t.bg_bot_r = 236.0; t.bg_bot_g = 234.0; t.bg_bot_b = 238.0; t.bg_bot_a = 0.94;
        ar = 212.0; ag = 54.0; ab = 68.0;
    } else {
        t.is_light = 0;
        t.bg_top_r = 44.0; t.bg_top_g = 14.0; t.bg_top_b = 19.0; t.bg_top_a = 0.84;
        t.bg_bot_r = 20.0; t.bg_bot_g = 10.0; t.bg_bot_b = 12.0; t.bg_bot_a = 0.90;
        ar = 224.0; ag = 72.0; ab = 86.0;
    }

    if (g_look != 0) {
        CGFloat mul = t.is_light ? 0.8 : 1.0;
        ar = look->r * mul;
        ag = look->g * mul;
        ab = look->b * mul;
        if (theme_id == 0) {
            t.bg_top_r = 12.0 + ar * 0.125; t.bg_top_g = 12.0 + ag * 0.125; t.bg_top_b = 12.0 + ab * 0.125; t.bg_top_a = 0.86;
            t.bg_bot_r = 8.0 + ar * 0.045; t.bg_bot_g = 8.0 + ag * 0.045; t.bg_bot_b = 8.0 + ab * 0.045; t.bg_bot_a = 0.92;
        }
    }
    if (has_bg) {
        CGFloat br = (CGFloat)((bg_rgb >> 16) & 0xFFu);
        CGFloat bg = (CGFloat)((bg_rgb >> 8) & 0xFFu);
        CGFloat bb = (CGFloat)(bg_rgb & 0xFFu);
        CGFloat lum = 0.299 * br + 0.587 * bg + 0.114 * bb;
        t.is_light = (lum > 160.0) ? 1 : 0;
        t.bg_top_r = br; t.bg_top_g = bg; t.bg_top_b = bb; t.bg_top_a = t.is_light ? 0.88 : 0.86;
        CGFloat dark_mul = t.is_light ? 0.92 : 0.55;
        t.bg_bot_r = br * dark_mul; t.bg_bot_g = bg * dark_mul; t.bg_bot_b = bb * dark_mul; t.bg_bot_a = t.is_light ? 0.94 : 0.92;
    }
    if (has_accent) {
        ar = (CGFloat)((accent_rgb >> 16) & 0xFFu);
        ag = (CGFloat)((accent_rgb >> 8) & 0xFFu);
        ab = (CGFloat)(accent_rgb & 0xFFu);
    }
    bc_theme_apply_text(&t);
    bc_theme_apply_accent(&t, ar, ag, ab);
    g_theme = t;
    g_theme_ready = 1;
    g_theme_gen++;
}

static void bc_ensure_theme(void) {
    if (!g_theme_ready) {
        bc_compute_theme(0, 0, 0, 0, 0);
    }
}

static void bc_draw_drop(CGFloat size, NSColor *fillColor) {
    NSBezierPath *drop = [NSBezierPath bezierPath];
    CGFloat cx = size * 0.5;
    CGFloat topY = size * 0.90;
    CGFloat botY = size * 0.14;
    CGFloat rx = size * 0.30;
    CGFloat midY = size * 0.40;
    [drop moveToPoint:NSMakePoint(cx, topY)];
    [drop curveToPoint:NSMakePoint(cx + rx, midY)
         controlPoint1:NSMakePoint(cx + rx * 0.45, size * 0.68)
         controlPoint2:NSMakePoint(cx + rx, size * 0.54)];
    [drop curveToPoint:NSMakePoint(cx, botY)
         controlPoint1:NSMakePoint(cx + rx, botY + size * 0.05)
         controlPoint2:NSMakePoint(cx + rx * 0.52, botY)];
    [drop curveToPoint:NSMakePoint(cx - rx, midY)
         controlPoint1:NSMakePoint(cx - rx * 0.52, botY)
         controlPoint2:NSMakePoint(cx - rx, botY + size * 0.05)];
    [drop curveToPoint:NSMakePoint(cx, topY)
         controlPoint1:NSMakePoint(cx - rx, size * 0.54)
         controlPoint2:NSMakePoint(cx - rx * 0.45, size * 0.68)];
    [drop closePath];
    [fillColor setFill];
    [drop fill];

    if (fillColor != [NSColor blackColor]) {
        NSBezierPath *glint = [NSBezierPath bezierPathWithOvalInRect:NSMakeRect(cx - rx * 0.48, midY + size * 0.02, size * 0.11, size * 0.20)];
        [bc_rgba(255, 225, 228, 0.35) setFill];
        [glint fill];
    }
}

static void bc_draw_drop_at(CGFloat x, CGFloat y, CGFloat size, NSColor *color) {
    [NSGraphicsContext saveGraphicsState];
    NSAffineTransform *move = [NSAffineTransform transform];
    [move translateXBy:x yBy:y];
    [move concat];
    bc_draw_drop(size, color);
    [NSGraphicsContext restoreGraphicsState];
}

static NSImage *bc_look_image(uint32_t look, CGFloat size, NSColor *color) {
    NSString *symbol = [NSString stringWithUTF8String:BC_LOOKS[look < 10u ? look : 0u].symbol];
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
    [img lockFocus];
    [color setFill];
    if ([symbol isEqualToString:@"drop"]) {
        bc_draw_drop(size, color);
    } else if ([symbol isEqualToString:@"rain"]) {
        bc_draw_drop_at(size * -0.06, size * 0.30, size * 0.62, color);
        bc_draw_drop_at(size * 0.42, size * 0.36, size * 0.62, color);
        bc_draw_drop_at(size * 0.16, size * -0.05, size * 0.70, color);
    } else if ([symbol isEqualToString:@"blossom"]) {
        CGFloat petal = size * 0.38;
        for (int i = 0; i < 5; i++) {
            CGFloat a = M_PI_2 + (CGFloat)i * 2.0 * M_PI / 5.0;
            CGFloat x = size * (0.5 + 0.235 * cos(a)), y = size * (0.48 + 0.235 * sin(a));
            [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(x - petal * 0.5, y - petal * 0.5, petal, petal)] fill];
        }
        [bc_rgba(255, 236, 190, 1.0) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(size * 0.40, size * 0.38, size * 0.20, size * 0.20)] fill];
    } else if ([symbol isEqualToString:@"pearl"]) {
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(size * 0.16, size * 0.16, size * 0.68, size * 0.68)] fill];
        [bc_rgba(255, 255, 255, 0.85) setFill];
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(size * 0.30, size * 0.54, size * 0.18, size * 0.16)] fill];
    } else {
        NSImageSymbolConfiguration *cfg = [[NSImageSymbolConfiguration configurationWithPointSize:size * 0.78 weight:NSFontWeightSemibold]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithPaletteColors:@[ color ]]];
        NSImage *glyph = [[NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        CGFloat scale = MIN(1.0, size * 0.94 / MAX(glyph.size.width, glyph.size.height));
        NSSize fit = NSMakeSize(glyph.size.width * scale, glyph.size.height * scale);
        [glyph drawInRect:NSMakeRect((size - fit.width) * 0.5, (size - fit.height) * 0.5, fit.width, fit.height)];
    }
    [img unlockFocus];
    return img;
}

static NSString *bc_symbol_for_icon_id(uint32_t icon_id) {
    static NSString *const SYMS[32] = {
        @"macwindow",
        @"slider.horizontal.3",
        @"arrow.clockwise",
        @"globe",
        @"folder",
        @"terminal",
        @"folder.badge.magnifyingglass",
        @"rectangle.lefthalf.filled",
        @"rectangle.righthalf.filled",
        @"rectangle.tophalf.filled",
        @"rectangle.bottomhalf.filled",
        @"arrow.up.left.and.arrow.down.right",
        @"rectangle.center.inset.filled",
        @"display.2",
        @"xmark.rectangle",
        @"bolt.slash.circle",
        @"arrow.up.forward.app",
        @"folder",
        @"eye",
        @"doc.on.doc",
        @"chevron.right",
        @"keyboard",
        @"questionmark.circle",
        @"magnifyingglass",
        @"arrow.left.arrow.right",
        @"ellipsis.circle",
        @"doc.text.magnifyingglass",
        @"text.quote",
        @"moon.zzz",
        @"display",
        @"circle.lefthalf.filled",
        @"paintpalette",
    };
    return SYMS[icon_id < 32u ? icon_id : 0u];
}

static NSString *bc_display_parent_path(NSString *target) {
    if (target == nil || target.length == 0) {
        return @"";
    }
    NSString *parent = [target stringByDeletingLastPathComponent];
    if (parent.length == 0) {
        return @"";
    }
    NSString *home = NSHomeDirectory();
    NSString *icloud = [home stringByAppendingPathComponent:@"Library/Mobile Documents/com~apple~CloudDocs"];
    if ([parent isEqualToString:icloud]) {
        return @"iCloud Drive";
    }
    if ([parent hasPrefix:[icloud stringByAppendingString:@"/"]]) {
        return [@"iCloud Drive" stringByAppendingString:[[parent substringFromIndex:icloud.length] stringByReplacingOccurrencesOfString:@"/" withString:@" › "]];
    }
    if ([parent isEqualToString:home]) {
        return @"Home";
    }
    if ([parent hasPrefix:[home stringByAppendingString:@"/"]]) {
        return [[parent substringFromIndex:home.length + 1] stringByReplacingOccurrencesOfString:@"/" withString:@" › "];
    }
    return parent;
}

static NSString *bc_date_words(int64_t secs) {
    static NSDateFormatter *near = nil, *this_year = nil, *older = nil;
    if (near == nil) {
        near = [[NSDateFormatter alloc] init];
        near.dateStyle = NSDateFormatterMediumStyle;
        near.timeStyle = NSDateFormatterNoStyle;
        near.doesRelativeDateFormatting = YES;
        this_year = [[NSDateFormatter alloc] init];
        [this_year setLocalizedDateFormatFromTemplate:@"MMMd"];
        older = [[NSDateFormatter alloc] init];
        [older setLocalizedDateFormatFromTemplate:@"MMMdy"];
    }
    NSDate *d = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)secs];
    NSCalendar *cal = [NSCalendar currentCalendar];
    if ([cal isDateInToday:d] || [cal isDateInYesterday:d]) {
        return [near stringFromDate:d];
    }
    BOOL same_year = [cal isDate:d equalToDate:[NSDate date] toUnitGranularity:NSCalendarUnitYear];
    return [(same_year ? this_year : older) stringFromDate:d];
}

static BOOL bc_is_opening(void) {
    return (g_mode_flags & BC_MODE_OPENING) != 0u && g_result_count > 0;
}

static NSString *bc_row_detail(uint32_t i) {
    if (bc_is_opening() && (int32_t)i == g_selected) {
        return g_result_keys[i];
    }
    if (g_result_kinds[i] != 2 && g_result_kinds[i] != 3) {
        return g_result_details[i];
    }
    if ((g_mode_flags & BC_MODE_BROWSING) != 0u) {
        return @"";
    }
    NSString *path = bc_display_parent_path(g_result_targets[i]);
    return g_result_dates[i] != nil
        ? [NSString stringWithFormat:@"%@  ·  %@", path, g_result_dates[i]]
        : path;
}

static NSImage *bc_icon_for_result(uint8_t kind, uint32_t caps, NSString *target) {
    if (g_icon_cache == nil) {
        g_icon_cache = [NSMutableDictionary dictionary];
    }
    uint32_t icon_id = (caps >> 8) & 0x1Fu;
    uint32_t look = (caps >> 16) & 0xFu;
    NSString *key = nil;
    if (kind == 1) {
        key = [NSString stringWithFormat:@"cmd:%u:%u", icon_id, look];
    } else if (kind == 2 && target.length > 0) {
        NSString *ext = target.pathExtension.lowercaseString;
        if ([ext isEqualToString:@"app"] || [ext isEqualToString:@"icns"]) {
            key = [NSString stringWithFormat:@"2:%@", target];
        } else if (ext.length > 0) {
            key = [NSString stringWithFormat:@"ext:%@", ext];
        } else {
            key = @"ext:__plain__";
        }
    } else if (kind == 3 && target.length > 0) {
        NSString *home = NSHomeDirectory();
        NSString *parent = [target stringByDeletingLastPathComponent];
        if ([parent isEqualToString:home] || [target isEqualToString:@"/Applications"]) {
            key = [NSString stringWithFormat:@"3:%@", target];
        } else {
            key = @"3:__folder__";
        }
    } else {
        key = [NSString stringWithFormat:@"%u:%@", kind, target];
    }
    NSImage *cached = g_icon_cache[key];
    if (cached != nil) {
        return cached;
    }
    NSImage *img = nil;
    if ((kind == 0 || kind == 2 || kind == 3) && target.length > 0) {
        img = [[NSWorkspace sharedWorkspace] iconForFile:target];
    }
    if (look > 0u && look <= 10u) {
        const bc_look_t *l = &BC_LOOKS[look - 1u];
        img = bc_look_image(look - 1u, 18.0, bc_rgba(l->r, l->g, l->b, 1.0));
    }
    if (img == nil) {
        NSString *sym = bc_symbol_for_icon_id(icon_id);
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.0 weight:NSFontWeightMedium];
            img = [[NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        }
        if (img == nil) {
            img = bc_look_image(0, 20.0, bc_rgba(226, 92, 104, 1.0));
        }
    }
    if (img != nil) {
        g_icon_cache[key] = img;
    }
    return img;
}

static NSFont *bc_search_font(void) {
    NSFont *f = [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular];
    NSFontDescriptor *open = [f.fontDescriptor fontDescriptorByAddingAttributes:@{ (__bridge NSString *)kCTFontOpticalSizeAttribute: @17.0 }];
    return [NSFont fontWithDescriptor:open size:20.0] ?: f;
}

static NSRect bc_label_frame(NSTextField *label, CGFloat x, CGFloat midY, CGFloat w) {
    CGFloat h = ceil(label.intrinsicContentSize.height);
    return NSMakeRect(x - BC_LABEL_INSET, floor((midY - h * 0.5) * 2.0) * 0.5, w, h);
}

static CGFloat bc_label_width(NSTextField *label) {
    return ceil(label.intrinsicContentSize.width) + 2.0 * BC_LABEL_INSET;
}

@interface ClaretDropletView : NSView
@end

@implementation ClaretDropletView
- (BOOL)isAccessibilityElement {
    return (g_mode_flags & BC_MODE_BROWSING) != 0u;
}

- (NSAccessibilityRole)accessibilityRole {
    return NSAccessibilityButtonRole;
}

- (NSString *)accessibilityLabel {
    return @"Go up one folder";
}

- (BOOL)accessibilityPerformPress {
    if ((g_mode_flags & BC_MODE_BROWSING) == 0u) {
        return NO;
    }
    bc_emit_event(BC_EV_TAB_BACK, 0);
    return YES;
}

- (void)mouseDown:(NSEvent *)event {
    if (![self accessibilityPerformPress]) {
        [super mouseDown:event];
    }
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    bc_ensure_theme();
    if ((g_mode_flags & BC_MODE_BROWSING) != 0u) {
        NSBezierPath *arrow = [NSBezierPath bezierPath];
        [arrow moveToPoint:NSMakePoint(12.0, 4.0)];
        [arrow lineToPoint:NSMakePoint(6.0, 10.0)];
        [arrow lineToPoint:NSMakePoint(12.0, 16.0)];
        arrow.lineWidth = 2.0;
        arrow.lineCapStyle = NSLineCapStyleRound;
        arrow.lineJoinStyle = NSLineJoinStyleRound;
        [bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0) setStroke];
        [arrow stroke];
        return;
    }
    NSImage *img = g_title.length > 0 && g_title_icon != nil
        ? g_title_icon
        : bc_look_image(g_look, 20.0, bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0));
    [img drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
}
@end

@interface ClaretRowView : NSView
@property (nonatomic, assign) uint32_t rowIndex;
@property (nonatomic, assign) int lastSelected;
@property (nonatomic, assign) uint8_t lastKind;
@property (nonatomic, assign) CGFloat lastRowW;
@property (nonatomic, assign) uint32_t lastThemeGen;
@property (nonatomic, strong) NSView *accentBar;
@property (nonatomic, strong) NSView *iconBg;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *pathLabel;
@property (nonatomic, strong) NSView *runningDot;
@end

@implementation ClaretRowView

- (instancetype)initWithFrame:(NSRect)frame rowIndex:(uint32_t)idx {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.rowIndex = idx;
        self.lastSelected = -1;
        self.lastKind = 255;
        self.lastRowW = -1.0;
        self.lastThemeGen = 0u;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 10.0;
        self.layer.masksToBounds = YES;

        self.accentBar = [[NSView alloc] initWithFrame:NSMakeRect(6, 10, 3, 22)];
        self.accentBar.wantsLayer = YES;
        self.accentBar.layer.cornerRadius = 1.5;
        self.accentBar.layer.backgroundColor = bc_rgba(232, 74, 88, 1.0).CGColor;
        self.accentBar.hidden = YES;
        [self addSubview:self.accentBar];

        self.iconBg = [[NSView alloc] initWithFrame:NSMakeRect(16, 8, 26, 26)];
        self.iconBg.wantsLayer = YES;
        self.iconBg.layer.cornerRadius = 6.0;
        self.iconBg.layer.backgroundColor = bc_rgba(215, 56, 70, 0.16).CGColor;
        self.iconBg.hidden = YES;
        [self addSubview:self.iconBg];

        self.iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(16, 8, 26, 26)];
        self.iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
        [self addSubview:self.iconView];

        self.runningDot = [[NSView alloc] initWithFrame:NSMakeRect(27, 4, 4, 4)];
        self.runningDot.wantsLayer = YES;
        self.runningDot.layer.cornerRadius = 2.0;
        self.runningDot.hidden = YES;
        [self addSubview:self.runningDot];

        self.titleLabel = [NSTextField labelWithString:@""];
        self.titleLabel.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightMedium];
        self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:self.titleLabel];

        self.pathLabel = [NSTextField labelWithString:@""];
        self.pathLabel.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightRegular];
        self.pathLabel.textColor = bc_rgba(214, 174, 178, 0.56);
        self.pathLabel.alignment = NSTextAlignmentRight;
        self.pathLabel.lineBreakMode = NSLineBreakByTruncatingHead;
        self.pathLabel.hidden = YES;
        [self addSubview:self.pathLabel];
    }
    return self;
}

- (void)applySelected:(BOOL)selected kind:(uint8_t)kind {
    bc_ensure_theme();
    CGFloat rowW = self.bounds.size.width > 100.0 ? self.bounds.size.width : (g_panel_w - 20.0);
    int selInt = selected ? 1 : 0;
    if (self.lastSelected == selInt && self.lastKind == kind &&
        self.lastRowW == rowW && self.lastThemeGen == g_theme_gen) {
        return;
    }
    self.lastSelected = selInt;
    self.lastKind = kind;
    self.lastRowW = rowW;
    self.lastThemeGen = g_theme_gen;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    BOOL isCmd = (kind == 1);
    BOOL hasPath = (kind == 2 || kind == 3);
    self.titleLabel.font = [NSFont systemFontOfSize:14.0 weight:selected ? NSFontWeightMedium : NSFontWeightRegular];
    self.titleLabel.lineBreakMode = hasPath ? NSLineBreakByTruncatingMiddle : NSLineBreakByTruncatingTail;
    CGFloat detailW = !hasPath && self.pathLabel.stringValue.length > 0 ? bc_label_width(self.pathLabel) : 0.0;
    self.accentBar.layer.backgroundColor = bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0).CGColor;
    self.runningDot.layer.backgroundColor = bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0).CGColor;
    self.iconBg.layer.backgroundColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, 0.12).CGColor;
    if (selected) {
        self.layer.backgroundColor = bc_rgba(g_theme.row_bg_r, g_theme.row_bg_g, g_theme.row_bg_b, g_theme.row_bg_a).CGColor;
        self.accentBar.hidden = NO;
        self.titleLabel.textColor = bc_rgba(g_theme.txt_pri_r, g_theme.txt_pri_g, g_theme.txt_pri_b, g_theme.txt_pri_a);
        self.pathLabel.textColor = bc_rgba(g_theme.txt_path_sel_r, g_theme.txt_path_sel_g, g_theme.txt_path_sel_b, g_theme.txt_path_sel_a);
    } else {
        self.layer.backgroundColor = NSColor.clearColor.CGColor;
        self.accentBar.hidden = YES;
        self.titleLabel.textColor = bc_rgba(g_theme.txt_sec_r, g_theme.txt_sec_g, g_theme.txt_sec_b, g_theme.txt_sec_a);
        self.pathLabel.textColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, g_theme.txt_mut_a);
    }
    CGFloat textX = BC_TEXT_X - BC_LIST_PAD, right = rowW - (BC_EDGE - BC_LIST_PAD) + BC_LABEL_INSET;
    CGFloat titleW = right - textX;
    self.pathLabel.hidden = !hasPath && detailW == 0.0;
    if (hasPath) {
        CGFloat room = titleW - 12.0;
        detailW = MIN(bc_label_width(self.pathLabel), floor(room * 0.4));
        titleW = MIN(bc_label_width(self.titleLabel), room - detailW);
        detailW = room - titleW;
    } else if (detailW > 0.0) {
        titleW -= detailW + 8.0;
    }
    self.titleLabel.frame = bc_label_frame(self.titleLabel, textX, BC_ROW_H * 0.5, titleW);
    CGFloat baseline = self.titleLabel.frame.origin.y + round((self.pathLabel.font.descender - self.titleLabel.font.descender) * 2.0) * 0.5 - 0.5;
    self.pathLabel.frame = NSMakeRect(right - detailW, baseline, detailW, ceil(self.pathLabel.intrinsicContentSize.height));
    self.iconBg.hidden = !isCmd;
    if (isCmd) {
        self.iconView.frame = NSMakeRect(20, 12, 18, 18);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = selected
                ? bc_rgba(g_theme.cmd_tint_sel_r, g_theme.cmd_tint_sel_g, g_theme.cmd_tint_sel_b, g_theme.cmd_tint_sel_a)
                : bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, 0.85);
        }
    } else {
        self.iconView.frame = NSMakeRect(16, 8, 26, 26);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = nil;
        }
    }
    [CATransaction commit];
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (self.rowIndex < g_result_count) {
        g_selected = (int32_t)self.rowIndex;
        bc_trigger_activate(self.rowIndex);
    }
}

- (BOOL)isAccessibilityElement {
    return YES;
}

- (NSAccessibilityRole)accessibilityRole {
    return NSAccessibilityButtonRole;
}

- (NSArray *)accessibilityChildren {
    return @[];
}

- (NSString *)accessibilityLabel {
    static NSString *const KINDS[4] = { @"app", @"command", @"file", @"folder" };
    NSString *where = self.pathLabel.stringValue;
    NSString *label = [NSString stringWithFormat:@"%@, %@", self.titleLabel.stringValue, KINDS[self.lastKind < 4 ? self.lastKind : 0]];
    if (self.rowIndex < g_result_count && (g_result_caps[self.rowIndex] & BC_CAP_RUNNING) != 0u) {
        label = [label stringByAppendingString:@", running"];
    }
    return where.length > 0 ? [NSString stringWithFormat:@"%@, %@", label, where] : label;
}

- (BOOL)accessibilityPerformPress {
    if (self.rowIndex >= g_result_count) {
        return NO;
    }
    [self mouseDown:[[NSEvent alloc] init]];
    return YES;
}

@end

static BOOL bc_has_query_text(void);

static NSString *bc_hotkey_words(void) {
    NSString *s = g_hotkey_label;
    NSArray<NSString *> *words = @[ @"⌃", @"Control ", @"⌥", @"Option ", @"⇧", @"Shift ", @"⌘", @"Command " ];
    for (NSUInteger i = 0; i < words.count; i += 2) {
        s = [s stringByReplacingOccurrencesOfString:words[i] withString:words[i + 1]];
    }
    return s;
}

static BOOL bc_is_welcome(void) {
    return bc_is_opening() && (g_mode_flags & BC_MODE_NEW_USER) != 0u;
}

static NSAttributedString *bc_legend_text(void) {
    NSMutableParagraphStyle *right = [[NSMutableParagraphStyle alloc] init];
    right.alignment = NSTextAlignmentRight;
    NSMutableAttributedString *s = [[NSMutableAttributedString alloc]
        initWithString:@"●  Running"
            attributes:@{ NSParagraphStyleAttributeName: right, NSFontAttributeName: g_keys_label.font, NSForegroundColorAttributeName: g_keys_label.textColor }];
    [s addAttributes:@{
        NSFontAttributeName: [NSFont systemFontOfSize:4.7],
        NSBaselineOffsetAttributeName: @2.5,
        NSForegroundColorAttributeName: bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0),
    } range:NSMakeRange(0, 1)];
    return s;
}

static void bc_layout_footer(void) {
    BOOL picked = g_selected >= 0 && (uint32_t)g_selected < g_result_count;
    if (g_capture) {
        g_keys_label.stringValue = @"Esc to cancel";
    } else {
        NSString *none = bc_has_query_text() ? @"Return to search in Finder  ·  Esc to clear" : @"Esc to close";
        g_keys_label.stringValue = bc_is_opening() ? @"" : picked ? g_result_keys[(NSUInteger)g_selected] : (g_result_count == 0 ? none : @"");
    }
    CGFloat midY = BC_FOOTER_H * 0.5, right = g_panel_w - BC_EDGE + 2.0 * BC_LABEL_INSET;
    CGFloat w = bc_label_width(g_keys_label);
    g_keys_label.frame = bc_label_frame(g_keys_label, right - w, midY, w);
    BOOL welcome = bc_is_welcome();
    if (g_heading_h > 0.0) {
        g_legend.attributedStringValue = bc_legend_text();
    }
    g_opens_label.hidden = !welcome || g_hotkey_label.length == 0;
    if (!g_opens_label.hidden) {
        g_opens_label.stringValue = [bc_hotkey_words() stringByAppendingString:@" opens Claret"];
        CGFloat ow = bc_label_width(g_opens_label);
        g_opens_label.frame = bc_label_frame(g_opens_label, right - ow, midY, ow);
    }
    g_hint_label.stringValue = bc_is_opening() ? @"Type “help” for tips" : g_note;
    CGFloat hw = bc_label_width(g_hint_label);
    g_hint_label.frame = bc_label_frame(g_hint_label, BC_EDGE, midY, hw);
    g_hint_label.hidden = g_capture || g_hint_label.stringValue.length == 0 || hw + w + 60.0 > g_panel_w;
}

static void bc_refresh_selection_visuals(void) {
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        ClaretRowView *rv = g_row_views[i];
        if (i < g_result_count) {
            NSString *detail = bc_row_detail(i);
            if (![rv.pathLabel.stringValue isEqualToString:detail]) {
                rv.pathLabel.stringValue = detail;
                rv.lastSelected = -1;
            }
            [rv applySelected:((int32_t)i == g_selected) kind:g_result_kinds[i]];
        }
    }
    bc_layout_footer();
}

static BOOL bc_scroll_to(int64_t first) {
    int64_t last = (int64_t)g_total - (int64_t)g_result_count;
    first = MAX(0, MIN(first, last));
    if (last <= 0 || first == (int64_t)g_first) {
        return NO;
    }
    g_first = (uint32_t)first;
    bc_emit_event(BC_EV_SCROLL, g_first);
    return YES;
}

static void bc_announce_selection(void) {
    if ([NSWorkspace sharedWorkspace].isVoiceOverEnabled) {
        NSAccessibilityPostNotificationWithUserInfo(g_panel, NSAccessibilityAnnouncementRequestedNotification, @{
            NSAccessibilityAnnouncementKey: g_row_views[(NSUInteger)g_selected].accessibilityLabel,
            NSAccessibilityPriorityKey: @(NSAccessibilityPriorityHigh),
        });
    }
}

static void bc_move_selection(int32_t by) {
    if (g_result_count == 0) {
        return;
    }
    int32_t n = (int32_t)g_result_count;
    int32_t to = g_selected + by;
    if (to < 0 || to >= n) {
        BOOL down = to >= n;
        if (bc_scroll_to((int64_t)g_first + by)) {
            g_announce = YES;
            return;
        }
        g_selected = down ? 0 : n - 1;
        if (bc_scroll_to(down ? 0 : (int64_t)g_total)) {
            g_announce = YES;
            return;
        }
    } else {
        g_selected = to;
    }
    bc_refresh_selection_visuals();
    bc_announce_selection();
}

static BOOL bc_has_selection(void) {
    return g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count;
}

static void bc_apply_placeholder(void) {
    NSString *ph = g_title.length > 0 ? g_title : ([NSString stringWithUTF8String:g_cfg_placeholder] ?: @"");
    NSMutableParagraphStyle *room = [[NSMutableParagraphStyle alloc] init];
    room.firstLineHeadIndent = BC_CARET_GAP;
    room.lineBreakMode = NSLineBreakByTruncatingTail;
    g_search_field.placeholderAttributedString = [[NSAttributedString alloc]
        initWithString:ph
            attributes:@{
                NSForegroundColorAttributeName: g_title.length > 0
                    ? bc_rgba(g_theme.txt_pri_r, g_theme.txt_pri_g, g_theme.txt_pri_b, g_theme.txt_pri_a)
                    : bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, 1.0),
                NSFontAttributeName: g_title.length > 0 ? [NSFont systemFontOfSize:17.0 weight:NSFontWeightSemibold] : g_search_field.font,
                NSBaselineOffsetAttributeName: g_title.length > 0 ? @-1.0 : @0.0,
                NSParagraphStyleAttributeName: room,
            }];
}

static void bc_position_panel_for_height(CGFloat totalH) {
    NSPoint mouse = [NSEvent mouseLocation];
    NSScreen *targetScreen = [NSScreen mainScreen];
    for (NSScreen *s in [NSScreen screens]) {
        if (NSPointInRect(mouse, s.frame)) {
            targetScreen = s;
            break;
        }
    }
    if (targetScreen == nil) {
        return;
    }
    NSRect vf = targetScreen.visibleFrame;
    CGFloat pw = g_panel_w;
    CGFloat x = floor(vf.origin.x + (vf.size.width - pw) * 0.5);
    CGFloat topAnchor = vf.origin.y + vf.size.height * 0.80;
    CGFloat y = floor(topAnchor - totalH);
    if (y < vf.origin.y + 40.0) {
        y = vf.origin.y + 40.0;
    }
    NSRect targetFrame = NSMakeRect(x, y, pw, totalH);
    if (!NSEqualRects(g_panel.frame, targetFrame)) {
        [g_panel setFrame:targetFrame display:NO];
    }

    CGFloat headerY = totalH - BC_HEADER_H;
    if (pw != g_laid_out_w || totalH != g_laid_out_h) {
        g_laid_out_w = pw;
        g_laid_out_h = totalH;
        NSView *cv = g_panel.contentView;
        if (g_tint_view != nil) {
            g_tint_view.frame = cv.bounds;
        }
        if (g_bg_gradient != nil) {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];
            g_bg_gradient.frame = cv.bounds;
            if (g_top_sheen != nil) {
                g_top_sheen.frame = NSMakeRect(24, totalH - 1.5, pw - 48, 1.5);
            }
            [CATransaction commit];
        }
        g_search_field.frame = bc_label_frame(g_search_field, BC_TEXT_X - 1.0, headerY + BC_HEADER_H * 0.5, pw - BC_TEXT_X - BC_EDGE + 2.0 * BC_LABEL_INSET);
        g_divider_top.frame = NSMakeRect(BC_EDGE, headerY, pw - 2 * BC_EDGE, 1);
        if (g_droplet_view != nil) {
            g_droplet_view.frame = NSMakeRect(BC_EDGE + 3, headerY + (BC_HEADER_H - 20) * 0.5, 20, 20);
        }
        g_empty_label.frame = NSMakeRect(20, 15 + BC_FOOTER_H, pw - 40, 22);
        g_divider_bottom.frame = NSMakeRect(BC_EDGE, BC_FOOTER_H, pw - 2 * BC_EDGE, 1);
    }

    CGFloat listTop = headerY - BC_LIST_PAD - g_heading_h;
    g_heading.hidden = g_legend.hidden = g_heading_h == 0.0;
    g_heading.frame = bc_label_frame(g_heading, BC_EDGE, listTop + 13.0, 200);
    g_legend.frame = bc_label_frame(g_legend, pw - BC_EDGE - 100.0 + 2.0 * BC_LABEL_INSET, listTop + 13.0, 100);
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        ClaretRowView *rv = g_row_views[i];
        if (i < g_result_count) {
            CGFloat ry = listTop - (CGFloat)(i + 1) * BC_ROW_H;
            NSRect rf = NSMakeRect(10, ry, pw - 20, BC_ROW_H);
            if (!NSEqualRects(rv.frame, rf)) {
                rv.frame = rf;
            }
            rv.hidden = NO;
        } else {
            rv.hidden = YES;
        }
    }
    bc_refresh_selection_visuals();
}

static void bc_capture_prev_app(void) {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t self_pid = getpid();
    if (front != nil && front.processIdentifier > 0 && front.processIdentifier != self_pid) {
        g_prev_pid = front.processIdentifier;
    }
}

static NSText *bc_focus_search_editor(NSString *text, BOOL update_text, BOOL select_all, BOOL clear_undo) {
    if (g_panel == nil || g_search_field == nil) {
        return nil;
    }
    NSString *q = text ?: @"";
    if (!g_panel.isVisible) {
        if (update_text) {
            g_search_field.stringValue = q;
        }
        return nil;
    }
    if (g_search_field.currentEditor == nil) {
        if (update_text) {
            g_search_field.stringValue = q;
        }
        [g_panel makeFirstResponder:g_search_field];
    } else {
        if (g_panel.firstResponder != g_search_field.currentEditor) {
            [g_panel makeFirstResponder:g_search_field];
        }
        if (update_text && g_search_field.currentEditor != nil) {
            g_search_field.currentEditor.string = q;
        }
    }
    NSText *editor = g_search_field.currentEditor;
    if (editor == nil) {
        [g_panel makeFirstResponder:g_search_field];
        editor = g_search_field.currentEditor;
    }
    if (editor != nil) {
        if (update_text && ![editor.string isEqualToString:q]) {
            editor.string = q;
        }
        if ([editor isKindOfClass:[NSTextView class]]) {
            NSTextView *tv = (NSTextView *)editor;
            bc_ensure_theme();
            [tv setInsertionPointColor:bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0)];
            tv.allowsUndo = YES;
            if (clear_undo && g_undo_manager != nil) {
                [g_undo_manager removeAllActions];
            }
        }
        if (select_all && editor.string.length > 0) {
            [editor selectAll:nil];
        } else {
            editor.selectedRange = NSMakeRange(editor.string.length, 0);
        }
    }
    return editor;
}

static BOOL bc_has_query_text(void) {
    if (g_current_query.length > 0) {
        return YES;
    }
    if (g_search_field == nil) {
        return NO;
    }
    NSText *ed = g_search_field.currentEditor;
    if (ed != nil && ed.string.length > 0) {
        return YES;
    }
    return g_search_field.stringValue.length > 0;
}

static void bc_clear_search_field(void) {
    g_current_query = @"";
    g_selected = 0;
    if (g_search_field != nil && g_panel != nil && g_panel.isVisible) {
        NSText *ed = bc_focus_search_editor(nil, NO, NO, NO);
        if ([ed isKindOfClass:[NSTextView class]]) {
            NSTextView *tv = (NSTextView *)ed;
            NSRange all = NSMakeRange(0, tv.string.length);
            if (all.length > 0) {
                if ([tv shouldChangeTextInRange:all replacementString:@""]) {
                    [tv replaceCharactersInRange:all withString:@""];
                    [tv didChangeText];
                } else {
                    tv.string = @"";
                }
            }
            tv.selectedRange = NSMakeRange(0, 0);
        } else if (ed != nil) {
            ed.string = @"";
            ed.selectedRange = NSMakeRange(0, 0);
        } else {
            g_search_field.stringValue = @"";
        }
    } else if (g_search_field != nil) {
        g_search_field.stringValue = @"";
    }
    bc_emit_event(BC_EV_QUERY, 0);
}

static void bc_return_pressed(void) {
    if (bc_has_selection()) {
        bc_trigger_activate((uint32_t)g_selected);
    } else if (g_result_count == 0 && !g_capture && bc_has_query_text()) {
        bc_emit_event(BC_EV_ACTIVATE, UINT32_MAX);
    }
}

static void bc_escape(void) {
    if (g_capture || (g_mode_flags & BC_MODE_ACTIONS) != 0u) {
        bc_emit_event(BC_EV_BACK, 0);
    } else if (bc_has_query_text()) {
        bc_clear_search_field();
    } else {
        bc_dismiss_panel_visual(BC_DISMISS_ESCAPE, 1);
    }
}

static void bc_request_show_panel(void) {
    if (g_panel == nil) {
        return;
    }
    bc_ql_close_if_visible();
    bc_capture_prev_app();
    bc_emit_event(BC_EV_SHOW, 0);
}

void bc_ui_present_panel(void) {
    if (g_panel == nil) {
        return;
    }
    @autoreleasepool {
        bc_position_panel_for_height(g_panel.frame.size.height);
        [g_panel makeKeyAndOrderFront:nil];
        bc_focus_search_editor(nil, NO, g_pending_select_all != 0, YES);
        g_pending_select_all = 0;
        [g_panel displayIfNeeded];
        [CATransaction flush];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (g_panel != nil && g_panel.isVisible) {
                bc_start_outside_click_watch();
            }
        });
    }
}

static void bc_toggle_panel(void) {
    if (g_panel == nil) {
        return;
    }
    if (g_panel.isVisible) {
        bc_dismiss_panel_visual(BC_DISMISS_HOTKEY, 1);
    } else {
        bc_request_show_panel();
    }
}

static const struct { const char *name; UInt32 code; const char *label; } BC_KEYS[] = {
    { "space", kVK_Space, "Space" },
    { "return", kVK_Return, "↩" },
    { "tab", kVK_Tab, "⇥" },
    { "escape", kVK_Escape, "⎋" },
    { "a", kVK_ANSI_A, "A" }, { "b", kVK_ANSI_B, "B" }, { "c", kVK_ANSI_C, "C" },
    { "d", kVK_ANSI_D, "D" }, { "e", kVK_ANSI_E, "E" }, { "f", kVK_ANSI_F, "F" },
    { "g", kVK_ANSI_G, "G" }, { "h", kVK_ANSI_H, "H" }, { "i", kVK_ANSI_I, "I" },
    { "j", kVK_ANSI_J, "J" }, { "k", kVK_ANSI_K, "K" }, { "l", kVK_ANSI_L, "L" },
    { "m", kVK_ANSI_M, "M" }, { "n", kVK_ANSI_N, "N" }, { "o", kVK_ANSI_O, "O" },
    { "p", kVK_ANSI_P, "P" }, { "q", kVK_ANSI_Q, "Q" }, { "r", kVK_ANSI_R, "R" },
    { "s", kVK_ANSI_S, "S" }, { "t", kVK_ANSI_T, "T" }, { "u", kVK_ANSI_U, "U" },
    { "v", kVK_ANSI_V, "V" }, { "w", kVK_ANSI_W, "W" }, { "x", kVK_ANSI_X, "X" },
    { "y", kVK_ANSI_Y, "Y" }, { "z", kVK_ANSI_Z, "Z" },
    { "0", kVK_ANSI_0, "0" }, { "1", kVK_ANSI_1, "1" }, { "2", kVK_ANSI_2, "2" },
    { "3", kVK_ANSI_3, "3" }, { "4", kVK_ANSI_4, "4" }, { "5", kVK_ANSI_5, "5" },
    { "6", kVK_ANSI_6, "6" }, { "7", kVK_ANSI_7, "7" }, { "8", kVK_ANSI_8, "8" },
    { "9", kVK_ANSI_9, "9" },
    { "f1", kVK_F1, "F1" }, { "f2", kVK_F2, "F2" }, { "f3", kVK_F3, "F3" },
    { "f4", kVK_F4, "F4" }, { "f5", kVK_F5, "F5" }, { "f6", kVK_F6, "F6" },
    { "f7", kVK_F7, "F7" }, { "f8", kVK_F8, "F8" }, { "f9", kVK_F9, "F9" },
    { "f10", kVK_F10, "F10" }, { "f11", kVK_F11, "F11" }, { "f12", kVK_F12, "F12" },
    { "/", kVK_ANSI_Slash, "/" }, { ".", kVK_ANSI_Period, "." }, { ",", kVK_ANSI_Comma, "," },
    { ";", kVK_ANSI_Semicolon, ";" }, { "'", kVK_ANSI_Quote, "'" },
    { "[", kVK_ANSI_LeftBracket, "[" }, { "]", kVK_ANSI_RightBracket, "]" },
    { "\\", kVK_ANSI_Backslash, "\\" }, { "-", kVK_ANSI_Minus, "-" },
    { "=", kVK_ANSI_Equal, "=" }, { "`", kVK_ANSI_Grave, "`" },
    { NULL, 0, NULL }
};

static void bc_capture_key(NSEvent *event) {
    NSEventModifierFlags m = event.modifierFlags;
    NSEventModifierFlags any = NSEventModifierFlagCommand | NSEventModifierFlagOption | NSEventModifierFlagControl | NSEventModifierFlagShift;
    if (event.isARepeat) {
        return;
    }
    if (event.keyCode == kVK_Escape && (m & any) == 0) {
        bc_escape();
        return;
    }
    const char *key = "";
    for (int i = 0; BC_KEYS[i].name != NULL; i++) {
        if (BC_KEYS[i].code == event.keyCode) {
            key = BC_KEYS[i].name;
            break;
        }
    }
    snprintf(g_picked_hotkey, sizeof(g_picked_hotkey), "%s%s%s%s%s",
             (m & NSEventModifierFlagControl) ? "ctrl+" : "",
             (m & NSEventModifierFlagOption) ? "opt+" : "",
             (m & NSEventModifierFlagShift) ? "shift+" : "",
             (m & NSEventModifierFlagCommand) ? "cmd+" : "",
             key);
    bc_emit_event(BC_EV_HOTKEY, 0);
}

@implementation ClaretPanel

- (BOOL)canBecomeKeyWindow {
    return YES;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}

- (void)scrollWheel:(NSEvent *)event {
    g_wheel += event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * BC_ROW_H;
    int64_t steps = (int64_t)(g_wheel / BC_ROW_H);
    if (steps != 0) {
        g_wheel -= (CGFloat)steps * BC_ROW_H;
        bc_scroll_to((int64_t)g_first - steps);
    }
}

- (void)sendEvent:(NSEvent *)event {
    if (g_capture && event.type == NSEventTypeKeyDown) {
        bc_capture_key(event);
        return;
    }
    [super sendEvent:event];
}

- (void)keyDown:(NSEvent *)event {
    unsigned short kc = event.keyCode;
    if (kc == 36 || kc == 76) {
        bc_return_pressed();
        return;
    }
    if (kc == 53) {
        bc_escape();
        return;
    }
    if (kc == 125) {
        bc_move_selection(1);
        return;
    }
    if (kc == 126) {
        bc_move_selection(-1);
        return;
    }
    if (kc == 48 && (event.modifierFlags & NSEventModifierFlagShift) != 0) {
        bc_emit_event(BC_EV_TAB_BACK, 0);
        return;
    }
    if (kc == 48) {
        if (bc_has_selection()) {
            bc_emit_event(BC_EV_TAB, (uint32_t)g_selected);
        }
        return;
    }
    NSText *ed = bc_focus_search_editor(nil, NO, NO, NO);
    if (ed != nil) {
        [ed keyDown:event];
        return;
    }
    [super keyDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    if (g_capture) {
        bc_capture_key(event);
        return YES;
    }
    NSEventModifierFlags mods = event.modifierFlags & (
        NSEventModifierFlagCommand |
        NSEventModifierFlagShift |
        NSEventModifierFlagControl |
        NSEventModifierFlagOption
    );
    NSString *chars = event.charactersIgnoringModifiers;
    if (mods == NSEventModifierFlagCommand && (event.keyCode == 36 || event.keyCode == 76)) {
        if (bc_has_selection()) {
            bc_trigger_path_action(BC_EV_REVEAL, (uint32_t)g_selected);
            return YES;
        }
    }
    if (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch == 'o' || ch == 'O') {
            if (bc_has_selection()) {
                bc_trigger_path_action(BC_EV_REVEAL, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'c' || ch == 'C') {
            if (bc_has_selection()) {
                bc_trigger_path_action(BC_EV_COPY_PATH, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'z' || ch == 'Z') {
            if (g_search_field != nil) {
                NSText *ed = [g_search_field currentEditor];
                if (ed == nil) {
                    [self makeFirstResponder:g_search_field];
                    ed = [g_search_field currentEditor];
                }
                if ([ed isKindOfClass:[NSTextView class]]) {
                    [[(NSTextView *)ed undoManager] redo];
                }
            }
            return YES;
        }
    }
    if (mods == NSEventModifierFlagCommand && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch >= '1' && ch <= '8') {
            uint32_t idx = (uint32_t)(ch - '1');
            if (idx < g_result_count) {
                g_selected = (int32_t)idx;
                bc_refresh_selection_visuals();
                bc_trigger_activate(idx);
                return YES;
            }
        }
        if (ch == 'c' || ch == 'C' || ch == 'v' || ch == 'V' || ch == 'x' || ch == 'X' || ch == 'a' || ch == 'A' || ch == 'z' || ch == 'Z') {
            if (g_search_field != nil) {
                NSText *ed = [g_search_field currentEditor];
                if (ed == nil) {
                    [self makeFirstResponder:g_search_field];
                    ed = [g_search_field currentEditor];
                }
                if (ed != nil) {
                    if (ch == 'c' || ch == 'C') {
                        if (ed.selectedRange.length == 0 && bc_has_selection()) {
                            bc_trigger_path_action(BC_EV_COPY_FILE, (uint32_t)g_selected);
                        } else {
                            [ed copy:self];
                        }
                    } else if (ch == 'v' || ch == 'V') {
                        [ed paste:self];
                    } else if (ch == 'x' || ch == 'X') {
                        [ed cut:self];
                    } else if (ch == 'a' || ch == 'A') {
                        [ed selectAll:self];
                    } else if ([ed isKindOfClass:[NSTextView class]]) {
                        [[(NSTextView *)ed undoManager] undo];
                    }
                }
            }
            return YES;
        }
        if (ch == 'r' || ch == 'R') {
            bc_emit_event(BC_EV_REFRESH, 0);
            return YES;
        }
        if (ch == ',') {
            bc_dismiss_panel_visual(BC_DISMISS_ACTIVATED, 0);
            bc_emit_event(BC_EV_OPEN_CONFIG, 0);
            return YES;
        }
        if (ch == 'y' || ch == 'Y') {
            if (bc_has_selection()) {
                bc_trigger_path_action(BC_EV_QUICKLOOK, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'k' || ch == 'K') {
            if ((g_mode_flags & BC_MODE_ACTIONS) != 0u) {
                bc_emit_event(BC_EV_BACK, 0);
            } else if (bc_has_selection()) {
                uint32_t at = (uint32_t)g_selected;
                g_title_icon = g_result_kinds[at] == 1 ? nil : bc_icon_for_result(g_result_kinds[at], g_result_caps[at], g_result_targets[at]);
                bc_emit_event(BC_EV_ACTIONS, (uint32_t)g_selected);
            }
            return YES;
        }
        if (ch == 'w' || ch == 'W' || ch == 'q' || ch == 'Q') {
            bc_dismiss_panel_visual(BC_DISMISS_HOTKEY, 1);
            return YES;
        }
    }
    if (mods == NSEventModifierFlagControl && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch == 'n' || ch == 'N') {
            bc_move_selection(1);
            return YES;
        }
        if (ch == 'p' || ch == 'P') {
            bc_move_selection(-1);
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

@end

@interface ClaretDelegate : NSResponder <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>
@end

@implementation ClaretDelegate

- (BOOL)acceptsPreviewPanelControl:(id)panel {
    return bc_ql_accepts_panel(panel);
}

- (void)beginPreviewPanelControl:(id)panel {
    bc_ql_begin_panel(panel);
}

- (void)endPreviewPanelControl:(id)panel {
    bc_ql_end_panel(panel);
}

- (void)applicationDidResignActive:(NSNotification *)notification {
    (void)notification;
    bc_ql_handle_resign_active();
}

- (NSUndoManager *)windowWillReturnUndoManager:(NSWindow *)window {
    (void)window;
    if (g_undo_manager == nil) {
        g_undo_manager = [[NSUndoManager alloc] init];
    }
    return g_undo_manager;
}

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_panel != nil && g_panel.isVisible && !g_panel.isKeyWindow) {
            bc_dismiss_panel_visual(BC_DISMISS_BLUR, 1);
        }
    });
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    bc_request_show_panel();
    return YES;
}

- (void)controlTextDidChange:(NSNotification *)obj {
    (void)obj;
    g_current_query = g_search_field.stringValue ?: @"";
    g_selected = 0;
    bc_emit_event(BC_EV_QUERY, 0);
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)commandSelector {
    (void)control;
    (void)textView;
    if (commandSelector == @selector(moveDown:)) {
        bc_move_selection(1);
        return YES;
    }
    if (commandSelector == @selector(moveUp:)) {
        bc_move_selection(-1);
        return YES;
    }
    if (commandSelector == @selector(insertNewline:) ||
        commandSelector == @selector(insertLineBreak:) ||
        commandSelector == @selector(insertNewlineIgnoringFieldEditor:)) {
        bc_return_pressed();
        return YES;
    }
    if (commandSelector == @selector(insertTab:)) {
        if (bc_has_selection()) {
            bc_emit_event(BC_EV_TAB, (uint32_t)g_selected);
        }
        return YES;
    }
    if (commandSelector == @selector(insertBacktab:)) {
        bc_emit_event(BC_EV_TAB_BACK, 0);
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        bc_escape();
        return YES;
    }
    return NO;
}

- (void)menuOpen:(id)sender {
    (void)sender;
    bc_request_show_panel();
}

- (void)menuRefresh:(id)sender {
    (void)sender;
    bc_emit_event(BC_EV_REFRESH, 0);
}

- (void)menuEditConfig:(id)sender {
    (void)sender;
    bc_emit_event(BC_EV_OPEN_CONFIG, 0);
}

- (void)menuQuit:(id)sender {
    (void)sender;
    atomic_store(&g_should_stop, 1);
    bc_emit_event(BC_EV_QUIT, 0);
}

@end

static OSStatus bc_hotkey_handler(EventHandlerCallRef next_handler, EventRef event, void *user_data) {
    (void)next_handler;
    (void)user_data;
    EventHotKeyID hk_id;
    OSStatus st = GetEventParameter(
        event,
        kEventParamDirectObject,
        typeEventHotKeyID,
        NULL,
        sizeof(hk_id),
        NULL,
        &hk_id
    );
    if (st == noErr && hk_id.signature == 'BCST') {
        bc_toggle_panel();
    }
    return noErr;
}

static dispatch_source_t bc_install_signal(int sig) {
    signal(sig, SIG_IGN);
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_SIGNAL,
        (uintptr_t)sig,
        0,
        dispatch_get_main_queue()
    );
    if (src != nil) {
        dispatch_source_set_event_handler(src, ^{
            atomic_store(&g_should_stop, 1);
            bc_emit_event(BC_EV_QUIT, 0);
        });
        dispatch_resume(src);
    }
    return src;
}

static void bc_update_status_bar_visuals(void) {
    if (g_status_item == nil) return;
    bc_ensure_theme();
    NSString *suffix = g_hotkey_label.length > 0 ? [NSString stringWithFormat:@" (%@)", g_hotkey_label] : @"";
    if (g_status_item.button != nil) {
        NSImage *icon = bc_look_image(g_look, 16.0, bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0));
        icon.template = NO;
        g_status_item.button.image = icon;
        g_status_item.button.toolTip = [NSString stringWithFormat:@"Claret%@", suffix];
    }
    if (g_open_menu_item != nil) {
        g_open_menu_item.title = [NSString stringWithFormat:@"Open%@", suffix];
    }
}

static void bc_apply_theme_to_views(void) {
    if (g_panel == nil) return;
    bc_ensure_theme();
    g_panel.appearance = [NSAppearance appearanceNamed:(g_theme.is_light ? NSAppearanceNameAqua : NSAppearanceNameDarkAqua)];
    if (g_vev != nil) {
        g_vev.material = g_theme.is_light ? NSVisualEffectMaterialPopover : NSVisualEffectMaterialHUDWindow;
        g_vev.layer.borderColor = bc_rgba(g_theme.border_r, g_theme.border_g, g_theme.border_b, g_theme.border_a).CGColor;
    }
    if (g_bg_gradient != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_bg_gradient.colors = @[
            (__bridge id)bc_rgba(g_theme.bg_top_r, g_theme.bg_top_g, g_theme.bg_top_b, g_theme.bg_top_a).CGColor,
            (__bridge id)bc_rgba(g_theme.bg_bot_r, g_theme.bg_bot_g, g_theme.bg_bot_b, g_theme.bg_bot_a).CGColor,
        ];
        if (g_top_sheen != nil) {
            g_top_sheen.colors = @[
                (__bridge id)bc_rgba(g_theme.sheen_r, g_theme.sheen_g, g_theme.sheen_b, 0.0).CGColor,
                (__bridge id)bc_rgba(g_theme.sheen_r, g_theme.sheen_g, g_theme.sheen_b, g_theme.sheen_a).CGColor,
                (__bridge id)bc_rgba(g_theme.sheen_r, g_theme.sheen_g, g_theme.sheen_b, 0.0).CGColor,
            ];
        }
        [CATransaction commit];
    }
    if (g_divider_top != nil) {
        g_divider_bottom.layer.backgroundColor =
        g_divider_top.layer.backgroundColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, 0.16).CGColor;
        g_scroll_thumb.layer.backgroundColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, 0.5).CGColor;
    }
    if (g_search_field != nil) {
        g_search_field.textColor = bc_rgba(g_theme.txt_pri_r, g_theme.txt_pri_g, g_theme.txt_pri_b, g_theme.txt_pri_a);
        bc_apply_placeholder();
        NSText *editor = g_search_field.currentEditor;
        if ([editor isKindOfClass:[NSTextView class]]) {
            [(NSTextView *)editor setInsertionPointColor:bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0)];
        }
    }
    if (g_empty_label != nil) {
        g_empty_label.textColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, g_theme.txt_mut_a);
    }
    if (g_hint_label != nil) {
        g_hint_label.textColor = g_empty_label.textColor;
        g_keys_label.textColor = g_empty_label.textColor;
        g_opens_label.textColor = g_empty_label.textColor;
        g_heading.textColor = g_empty_label.textColor;
        bc_layout_footer();
    }
    if (g_droplet_view != nil) {
        [g_droplet_view setNeedsDisplay:YES];
    }
    bc_position_panel_for_height(g_panel.frame.size.height);
    bc_update_status_bar_visuals();
}

static int bc_lookup_keycode(const char *k, UInt32 *out_code, NSString **out_label) {
    for (int i = 0; BC_KEYS[i].name != NULL; i++) {
        if (strcmp(k, BC_KEYS[i].name) == 0) {
            *out_code = BC_KEYS[i].code;
            *out_label = [NSString stringWithUTF8String:BC_KEYS[i].label];
            return 0;
        }
    }
    return -1;
}

static int bc_parse_hotkey_spec(const char *spec, UInt32 *out_code, UInt32 *out_mods, NSString **out_label) {
    char copy[64];
    if (spec == NULL || spec[0] == '\0' || strlen(spec) >= sizeof(copy)) return -1;
    strcpy(copy, spec);
    UInt32 mods = 0;
    UInt32 code = 0;
    NSString *key_label = nil;
    char *saveptr = NULL;
    for (char *tok = strtok_r(copy, "+", &saveptr); tok != NULL; tok = strtok_r(NULL, "+", &saveptr)) {
        if (strcmp(tok, "cmd") == 0) mods |= cmdKey;
        else if (strcmp(tok, "opt") == 0) mods |= optionKey;
        else if (strcmp(tok, "ctrl") == 0) mods |= controlKey;
        else if (strcmp(tok, "shift") == 0) mods |= shiftKey;
        else {
            if (key_label != nil || bc_lookup_keycode(tok, &code, &key_label) != 0) return -1;
        }
    }
    if (mods == 0 || key_label == nil) return -1;
    NSMutableString *lbl = [NSMutableString string];
    if (mods & controlKey) [lbl appendString:@"⌃"];
    if (mods & optionKey) [lbl appendString:@"⌥"];
    if (mods & shiftKey) [lbl appendString:@"⇧"];
    if (mods & cmdKey) [lbl appendString:@"⌘"];
    [lbl appendString:key_label];
    *out_code = code;
    *out_mods = mods;
    *out_label = lbl;
    return 0;
}

static BOOL bc_system_uses_hotkey(UInt32 code, UInt32 mods) {
    CFArrayRef raw = NULL;
    if (CopySymbolicHotKeys(&raw) != noErr || raw == NULL) {
        return NO;
    }
    for (NSDictionary *key in (__bridge_transfer NSArray *)raw) {
        if ([key[(__bridge NSString *)kHISymbolicHotKeyEnabled] boolValue] &&
            [key[(__bridge NSString *)kHISymbolicHotKeyCode] unsignedIntValue] == code &&
            [key[(__bridge NSString *)kHISymbolicHotKeyModifiers] unsignedIntValue] == mods) {
            return YES;
        }
    }
    return NO;
}

static void bc_register_configured_hotkey(int force) {
    if (!force && strcmp(g_cfg_hotkey, g_active_hotkey) == 0 && !g_hotkey_is_fallback &&
        (g_hotkey_ref != NULL || strcmp(g_cfg_hotkey, "none") == 0)) {
        return;
    }
    if (g_hotkey_ref != NULL) {
        UnregisterEventHotKey(g_hotkey_ref);
        g_hotkey_ref = NULL;
    }
    g_hotkey_is_fallback = 0;
    strncpy(g_active_hotkey, g_cfg_hotkey, sizeof(g_active_hotkey) - 1);
    g_active_hotkey[sizeof(g_active_hotkey) - 1] = '\0';

    EventHotKeyID hk_id;
    hk_id.signature = 'BCST';
    hk_id.id = 1;

    if (strcmp(g_cfg_hotkey, "none") == 0) {
        g_hotkey_label = @"";
        bc_update_status_bar_visuals();
        return;
    }
    if (g_cfg_hotkey[0] == '\0') {
        OSStatus reg = bc_system_uses_hotkey(kVK_Space, cmdKey)
            ? eventHotKeyExistsErr
            : RegisterEventHotKey(kVK_Space, cmdKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
        if (reg == noErr) {
            g_hotkey_label = @"⌘Space";
        } else {
            fprintf(stderr, "claret: Cmd+Space unavailable (status=%d); falling back to Option+Space\n", (int)reg);
            reg = RegisterEventHotKey(kVK_Space, optionKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
            if (reg == noErr) {
                g_hotkey_label = @"⌥Space";
                g_hotkey_is_fallback = 1;
            } else {
                g_hotkey_label = @"";
                fprintf(stderr, "claret: Option+Space unavailable too (status=%d); use menu bar icon\n", (int)reg);
            }
        }
        bc_update_status_bar_visuals();
        return;
    }
    UInt32 code = 0, mods = 0;
    NSString *lbl = @"";
    if (bc_parse_hotkey_spec(g_cfg_hotkey, &code, &mods, &lbl) != 0) {
        fprintf(stderr, "claret: invalid hotkey '%s'; use menu bar icon\n", g_cfg_hotkey);
        g_hotkey_label = @"";
        bc_update_status_bar_visuals();
        return;
    }
    OSStatus reg = RegisterEventHotKey(code, mods, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
    if (reg == noErr) {
        g_hotkey_label = lbl;
    } else {
        g_hotkey_label = @"";
        fprintf(stderr, "claret: hotkey '%s' unavailable (status=%d); use menu bar icon\n", g_cfg_hotkey, (int)reg);
    }
    bc_update_status_bar_visuals();
}

static void bc_build_panel(void) {
    bc_ensure_theme();
    CGFloat initH = BC_HEADER_H + BC_FOOTER_H + BC_LIST_PAD * 2 + BC_ROW_H * BC_MAX_RESULTS;
    g_panel = [[ClaretPanel alloc] initWithContentRect:NSMakeRect(0, 0, g_panel_w, initH)
                                                styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    g_panel.level = NSPopUpMenuWindowLevel;
    g_panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorTransient;
    g_panel.backgroundColor = NSColor.clearColor;
    g_panel.opaque = NO;
    g_panel.hasShadow = YES;
    g_panel.hidesOnDeactivate = NO;
    g_panel.movableByWindowBackground = YES;
    g_panel.animationBehavior = NSWindowAnimationBehaviorNone;
    g_panel.delegate = g_delegate;

    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, g_panel_w, initH)];
    vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    vev.state = NSVisualEffectStateActive;
    vev.wantsLayer = YES;
    vev.layer.cornerRadius = 16.0;
    vev.layer.masksToBounds = YES;
    vev.layer.borderWidth = 1.0;
    g_vev = vev;

    g_tint_view = [[NSView alloc] initWithFrame:vev.bounds];
    g_tint_view.wantsLayer = YES;
    [vev addSubview:g_tint_view];

    g_bg_gradient = [CAGradientLayer layer];
    g_bg_gradient.frame = g_tint_view.bounds;
    g_bg_gradient.startPoint = CGPointMake(0.5, 1.0);
    g_bg_gradient.endPoint = CGPointMake(0.5, 0.0);
    [g_tint_view.layer addSublayer:g_bg_gradient];

    g_top_sheen = [CAGradientLayer layer];
    g_top_sheen.frame = NSMakeRect(24, initH - 1.5, g_panel_w - 48, 1.5);
    g_top_sheen.startPoint = CGPointMake(0.0, 0.5);
    g_top_sheen.endPoint = CGPointMake(1.0, 0.5);
    [g_tint_view.layer addSublayer:g_top_sheen];

    g_droplet_view = [[ClaretDropletView alloc] initWithFrame:NSMakeRect(18, initH - 39, 20, 20)];
    [vev addSubview:g_droplet_view];

    g_search_field = [[NSTextField alloc] initWithFrame:NSMakeRect(48, initH - 45, g_panel_w - 68, 30)];
    g_search_field.bordered = NO;
    g_search_field.drawsBackground = NO;
    g_search_field.focusRingType = NSFocusRingTypeNone;
    g_search_field.font = bc_search_font();
    g_search_field.cell.wraps = NO;
    g_search_field.cell.scrollable = YES;
    g_search_field.delegate = g_delegate;
    [vev addSubview:g_search_field];

    g_divider_top = [[NSView alloc] initWithFrame:NSMakeRect(16, initH - BC_HEADER_H, g_panel_w - 32, 1)];
    g_divider_top.wantsLayer = YES;
    [vev addSubview:g_divider_top];
    g_divider_bottom = [[NSView alloc] initWithFrame:NSMakeRect(16, BC_FOOTER_H, g_panel_w - 32, 1)];
    g_divider_bottom.wantsLayer = YES;
    [vev addSubview:g_divider_bottom];
    g_scroll_thumb = [[NSView alloc] initWithFrame:NSZeroRect];
    g_scroll_thumb.wantsLayer = YES;
    g_scroll_thumb.layer.cornerRadius = 1.5;
    g_scroll_thumb.hidden = YES;
    [vev addSubview:g_scroll_thumb];

    g_row_views = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        ClaretRowView *rv = [[ClaretRowView alloc] initWithFrame:NSMakeRect(10, 0, g_panel_w - 20, BC_ROW_H) rowIndex:i];
        rv.hidden = YES;
        [vev addSubview:rv];
        [g_row_views addObject:rv];
    }

    g_hint_label = [NSTextField labelWithString:@""];
    g_hint_label.font = [NSFont monospacedDigitSystemFontOfSize:12.0 weight:NSFontWeightRegular];
    g_hint_label.hidden = YES;
    [vev addSubview:g_hint_label];
    g_keys_label = [NSTextField labelWithString:@""];
    g_keys_label.font = g_hint_label.font;
    [vev addSubview:g_keys_label];
    g_opens_label = [NSTextField labelWithString:@""];
    g_opens_label.font = g_hint_label.font;
    g_opens_label.hidden = YES;
    [vev addSubview:g_opens_label];
    g_heading = [NSTextField labelWithString:@"Recent apps"];
    g_heading.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
    g_heading.hidden = YES;
    [vev addSubview:g_heading];
    g_legend = [NSTextField labelWithString:@""];
    g_legend.alignment = NSTextAlignmentRight;
    g_legend.hidden = YES;
    [vev addSubview:g_legend];

    g_empty_label = [NSTextField labelWithString:@""];
    g_empty_label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    g_empty_label.alignment = NSTextAlignmentCenter;
    g_empty_label.hidden = YES;
    [vev addSubview:g_empty_label];

    g_panel.contentView = vev;
    bc_apply_theme_to_views();
    [g_panel setAlphaValue:0.0];
    [g_panel orderFrontRegardless];
    [g_panel orderOut:nil];
    [g_panel setAlphaValue:1.0];
}

static void bc_setup_status_bar(void) {
    g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Claret"];
    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:@"Open" action:@selector(menuOpen:) keyEquivalent:@""];
    openItem.target = g_delegate;
    g_open_menu_item = openItem;
    [menu addItem:openItem];

    NSMenuItem *refItem = [[NSMenuItem alloc] initWithTitle:@"Refresh" action:@selector(menuRefresh:) keyEquivalent:@""];
    refItem.target = g_delegate;
    [menu addItem:refItem];

    NSMenuItem *cfgItem = [[NSMenuItem alloc] initWithTitle:@"Edit Config…" action:@selector(menuEditConfig:) keyEquivalent:@","];
    cfgItem.target = g_delegate;
    [menu addItem:cfgItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(menuQuit:) keyEquivalent:@""];
    quitItem.target = g_delegate;
    [menu addItem:quitItem];

    g_status_item.menu = menu;
    bc_update_status_bar_visuals();
}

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
) {
    @autoreleasepool {
        size_t hlen = hotkey_ptr != NULL ? hotkey_len : 0;
        if (hlen >= sizeof(g_cfg_hotkey)) hlen = sizeof(g_cfg_hotkey) - 1;
        if (hlen > 0) memcpy(g_cfg_hotkey, hotkey_ptr, hlen);
        g_cfg_hotkey[hlen] = '\0';

        size_t plen = placeholder_ptr != NULL ? placeholder_len : 0;
        if (plen == 0) {
            strcpy(g_cfg_placeholder, "Search apps and files");
        } else {
            plen = bc_utf8_truncate_len((const char *)placeholder_ptr, plen, sizeof(g_cfg_placeholder) - 1);
            memcpy(g_cfg_placeholder, placeholder_ptr, plen);
            g_cfg_placeholder[plen] = '\0';
        }

        uint32_t pw = panel_width;
        if (pw < 480) pw = 480;
        if (pw > 960) pw = 960;
        g_panel_w = (CGFloat)pw;

        g_look = look < 10u ? look : 0u;
        bc_compute_theme(theme_id, accent_rgb, has_accent, bg_rgb, has_bg);
        if (g_initialized) {
            bc_apply_theme_to_views();
            bc_register_configured_hotkey(0);
        }
    }
}

static void bc_arm_config_file_watch(void);

static void bc_schedule_config_changed(void) {
    uint64_t gen = ++g_cfg_debounce_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (gen == g_cfg_debounce_gen && !atomic_load(&g_should_stop)) {
            bc_arm_config_file_watch();
            g_config_changed_flag = 1;
            bc_wake_app();
        }
    });
}

static void bc_arm_config_file_watch(void) {
    if (g_cfg_watch_dir[0] == '\0' || atomic_load(&g_should_stop)) {
        return;
    }
    char file_path[4096];
    int n = snprintf(file_path, sizeof(file_path), "%s/config.tsv", g_cfg_watch_dir);
    if (n <= 0 || (size_t)n >= sizeof(file_path)) {
        return;
    }
    struct stat st;
    if (stat(file_path, &st) != 0) {
        if (g_cfg_file_watch_src != nil) {
            dispatch_source_cancel(g_cfg_file_watch_src);
            g_cfg_file_watch_src = nil;
        }
        g_cfg_file_ino = 0;
        g_cfg_file_dev = 0;
        return;
    }
    if (g_cfg_file_watch_src != nil && g_cfg_file_ino == st.st_ino && g_cfg_file_dev == st.st_dev) {
        return;
    }
    int ffd = open(file_path, O_EVTONLY | O_CLOEXEC);
    if (ffd < 0) {
        return;
    }
    if (g_cfg_file_watch_src != nil) {
        dispatch_source_cancel(g_cfg_file_watch_src);
        g_cfg_file_watch_src = nil;
    }
    dispatch_source_t fsrc = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)ffd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_EXTEND | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE,
        dispatch_get_main_queue()
    );
    if (fsrc == nil) {
        close(ffd);
        g_cfg_file_ino = 0;
        g_cfg_file_dev = 0;
        return;
    }
    g_cfg_file_ino = st.st_ino;
    g_cfg_file_dev = st.st_dev;
    dispatch_source_set_event_handler(fsrc, ^{
        unsigned long flags = dispatch_source_get_data(fsrc);
        if (flags & (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME)) {
            if (g_cfg_file_watch_src == fsrc) {
                dispatch_source_cancel(fsrc);
                g_cfg_file_watch_src = nil;
                g_cfg_file_ino = 0;
                g_cfg_file_dev = 0;
            }
        }
        bc_schedule_config_changed();
    });
    dispatch_source_set_cancel_handler(fsrc, ^{
        close(ffd);
    });
    g_cfg_file_watch_src = fsrc;
    dispatch_resume(fsrc);
}

void bc_ui_watch_config(const uint8_t *dir_ptr, size_t dir_len) {
    if (dir_ptr == NULL || dir_len == 0 || dir_len >= sizeof(g_cfg_watch_dir) || atomic_load(&g_should_stop)) {
        return;
    }
    char dir[4096];
    memcpy(dir, dir_ptr, dir_len);
    dir[dir_len] = '\0';
    if (g_cfg_watch_src != nil && strcmp(g_cfg_watch_dir, dir) == 0) {
        bc_arm_config_file_watch();
        return;
    }
    int fd = open(dir, O_EVTONLY | O_CLOEXEC);
    if (fd < 0) {
        return;
    }
    if (g_cfg_watch_src != nil) {
        dispatch_source_cancel(g_cfg_watch_src);
        g_cfg_watch_src = nil;
    }
    if (g_cfg_file_watch_src != nil) {
        dispatch_source_cancel(g_cfg_file_watch_src);
        g_cfg_file_watch_src = nil;
        g_cfg_file_ino = 0;
        g_cfg_file_dev = 0;
    }
    memcpy(g_cfg_watch_dir, dir, dir_len + 1);
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_VNODE,
        (uintptr_t)fd,
        DISPATCH_VNODE_WRITE | DISPATCH_VNODE_RENAME | DISPATCH_VNODE_DELETE | DISPATCH_VNODE_ATTRIB | DISPATCH_VNODE_EXTEND,
        dispatch_get_main_queue()
    );
    if (src == nil) {
        close(fd);
        g_cfg_watch_dir[0] = '\0';
        return;
    }
    dispatch_source_set_event_handler(src, ^{
        unsigned long flags = dispatch_source_get_data(src);
        if (flags & (DISPATCH_VNODE_DELETE | DISPATCH_VNODE_RENAME)) {
            if (g_cfg_watch_src == src) {
                dispatch_source_cancel(src);
                g_cfg_watch_src = nil;
                g_cfg_watch_dir[0] = '\0';
            }
        }
        bc_schedule_config_changed();
    });
    dispatch_source_set_cancel_handler(src, ^{
        close(fd);
    });
    g_cfg_watch_src = src;
    dispatch_resume(src);
    bc_arm_config_file_watch();
}

uint64_t bc_ui_config_stamp(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0 || path_len >= 4096) {
        return 0;
    }
    char path[4096];
    memcpy(path, path_ptr, path_len);
    path[path_len] = '\0';
    struct stat st;
    if (stat(path, &st) != 0) {
        return 0;
    }
    uint64_t vals[4] = {
        (uint64_t)st.st_mtimespec.tv_sec,
        (uint64_t)st.st_mtimespec.tv_nsec,
        (uint64_t)st.st_size,
        (uint64_t)st.st_ino,
    };
    uint64_t h = 14695981039346656037ULL;
    const uint8_t *p = (const uint8_t *)vals;
    for (size_t i = 0; i < sizeof(vals); i++) {
        h = (h ^ (uint64_t)p[i]) * 1099511628211ULL;
    }
    return h == 0 ? 1ULL : h;
}

uint32_t bc_is_app_bundle(void) {
    @autoreleasepool {
        NSString *p = [[NSBundle mainBundle] bundlePath];
        return (p != nil && [p hasSuffix:@".app"]) ? 1u : 0u;
    }
}

int32_t bc_ui_init(uint32_t open_immediately) {
    if (g_initialized) {
        return 0;
    }
    atomic_store(&g_should_stop, 0);
    g_ev_head = 0;
    g_ev_tail = 0;
    g_ev_count = 0;
    g_files_ready_flag = 0;
    g_recent_ready_flag = 0;
    g_apps_refresh_flag = 0;
    g_apps_delivered = 0;
    @autoreleasepool {
        g_result_names = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        g_result_targets = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        g_result_details = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        g_result_keys = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_delegate = [[ClaretDelegate alloc] init];
        app.delegate = g_delegate;
        [app finishLaunching];

        bc_build_panel();

        EventTypeSpec spec;
        spec.eventClass = kEventClassKeyboard;
        spec.eventKind = kEventHotKeyPressed;
        OSStatus st = InstallEventHandler(
            GetApplicationEventTarget(),
            bc_hotkey_handler,
            1,
            &spec,
            NULL,
            &g_event_handler
        );
        if (st != noErr) {
            return (int32_t)st;
        }

        bc_apps_track_start();
        bc_setup_status_bar();
        bc_register_configured_hotkey(1);

        g_sigterm_src = bc_install_signal(SIGTERM);
        g_sigint_src = bc_install_signal(SIGINT);
        g_initialized = 1;

        if (open_immediately != 0) {
            bc_request_show_panel();
        }
    }
    return 0;
}

int32_t bc_ui_wait_event(
    uint8_t *query_buf,
    size_t query_cap,
    bc_ui_event_t *out_ev
) {
    if (out_ev == NULL) {
        return -1;
    }
    out_ev->kind = BC_EV_QUIT;
    out_ev->query_len = 0;
    out_ev->row_index = 0;
    if (atomic_load(&g_should_stop)) {
        return 0;
    }
    while (!atomic_load(&g_should_stop) &&
           g_ev_count == 0 &&
           !g_config_changed_flag &&
           !(bc_can_deliver_bg_ready() && (g_files_ready_flag || g_recent_ready_flag)) &&
           !(bc_can_deliver_apps_refresh() && g_apps_refresh_flag)) {
        @autoreleasepool {
            NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:[NSDate distantFuture]
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            if (ev != nil) {
                BOOL is_wake = (ev.type == NSEventTypeApplicationDefined &&
                                ev.subtype == BC_WAKE_SUBTYPE &&
                                ev.data1 == BC_WAKE_DATA1);
                if (!is_wake) {
                    [NSApp sendEvent:ev];
                }
            }
        }
    }
    if (atomic_load(&g_should_stop)) {
        out_ev->kind = BC_EV_QUIT;
        return 0;
    }
    @autoreleasepool {
        if (g_ev_count > 0) {
            out_ev->kind = g_ev_q[g_ev_head].kind;
            out_ev->row_index = g_ev_q[g_ev_head].row_index;
            g_ev_head = (g_ev_head + 1u) % BC_EV_Q_CAP;
            g_ev_count--;
        } else if (g_config_changed_flag) {
            out_ev->kind = BC_EV_CONFIG_CHANGED;
            out_ev->row_index = 0;
            g_config_changed_flag = 0;
        } else if (bc_can_deliver_bg_ready() && g_recent_ready_flag) {
            out_ev->kind = BC_EV_RECENT_READY;
            out_ev->row_index = 0;
            g_recent_ready_flag = 0;
        } else if (bc_can_deliver_bg_ready() && g_files_ready_flag) {
            out_ev->kind = BC_EV_FILES_READY;
            out_ev->row_index = 0;
            g_files_ready_flag = 0;
        } else {
            out_ev->kind = BC_EV_REFRESH;
            out_ev->row_index = 1;
            g_apps_refresh_flag = 0;
            g_apps_delivered = 1;
        }
        if (query_buf != NULL && query_cap > 0) {
            const char *utf8 = out_ev->kind == BC_EV_HOTKEY ? g_picked_hotkey : out_ev->kind == BC_EV_FAILED ? g_failure : ([g_current_query UTF8String] ?: "");
            size_t len = bc_utf8_truncate_len(utf8, strlen(utf8), query_cap);
            if (len > 0) {
                memcpy(query_buf, utf8, len);
            }
            out_ev->query_len = (uint32_t)len;
        }
    }
    return 0;
}

void bc_ui_clear_results(void) {
    @autoreleasepool {
        g_result_count = 0;
        [g_result_names removeAllObjects];
        [g_result_targets removeAllObjects];
        [g_result_details removeAllObjects];
        [g_result_keys removeAllObjects];
    }
}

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
) {
    if (g_result_count >= BC_MAX_RESULTS) {
        return;
    }
    @autoreleasepool {
        NSString *name = (name_ptr != NULL && name_len > 0)
            ? ([[NSString alloc] initWithBytes:name_ptr length:name_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        NSString *target = (target_ptr != NULL && target_len > 0)
            ? ([[NSString alloc] initWithBytes:target_ptr length:target_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        g_result_kinds[g_result_count] = kind;
        g_result_caps[g_result_count] = caps;
        g_result_dates[g_result_count] = kind == 2 && mtime > 0 ? bc_date_words(mtime) : nil;
        [g_result_names addObject:name];
        [g_result_targets addObject:target];
        NSString *detail = (caps & BC_CAP_SHOWS_HOTKEY) != 0u && g_hotkey_label.length > 0 ? [@"Currently " stringByAppendingString:bc_hotkey_words()] : @"";
        if (detail_ptr != NULL && detail_len > 0) {
            detail = [[NSString alloc] initWithBytes:detail_ptr length:detail_len encoding:NSUTF8StringEncoding] ?: @"";
        }
        [g_result_details addObject:detail];
        [g_result_keys addObject:(keys_ptr != NULL ? [[NSString alloc] initWithBytes:keys_ptr length:keys_len encoding:NSUTF8StringEncoding] : nil) ?: @""];
        g_result_count++;
    }
}

void bc_ui_render_results(uint32_t mode_flags) {
    @autoreleasepool {
        bc_set_capture(0);
        g_mode_flags = mode_flags;
        if (g_selected >= (int32_t)g_result_count) {
            g_selected = 0;
        }
        for (uint32_t i = 0; i < g_result_count; i++) {
            ClaretRowView *rv = g_row_views[i];
            NSString *nm = g_result_names[i];
            if (![rv.titleLabel.stringValue isEqualToString:nm]) {
                rv.titleLabel.stringValue = nm;
                rv.lastSelected = -1;
            }
            rv.runningDot.hidden = (g_result_caps[i] & BC_CAP_RUNNING) == 0;
            NSImage *icon = bc_icon_for_result(g_result_kinds[i], g_result_caps[i], g_result_targets[i]);
            if (rv.iconView.image != icon) {
                rv.iconView.image = icon;
            }
        }
        bc_refresh_selection_visuals();

        CGFloat listH = g_result_count > 0 ? ((CGFloat)g_result_count * BC_ROW_H + BC_LIST_PAD * 2) : 56.0;
        g_empty_label.hidden = (g_result_count > 0);
        if (g_result_count == 0) {
            g_empty_label.stringValue = (g_mode_flags & BC_MODE_FILE_SEARCH) != 0u
                ? @"No files match. Check the spelling, or type just part of the name."
                : @"Nothing found. Check the spelling, or type just part of the name.";
        }
        g_heading_h = bc_is_welcome() && (g_result_caps[0] & BC_CAP_RUNNING) != 0u ? 22.0 : 0.0;
        bc_position_panel_for_height(BC_HEADER_H + BC_FOOTER_H + listH + g_heading_h);
        [g_droplet_view setNeedsDisplay:YES];
        g_scroll_thumb.hidden = g_total <= g_result_count;
        if (!g_scroll_thumb.hidden) {
            CGFloat track = (CGFloat)g_result_count * BC_ROW_H;
            CGFloat h = MAX(28.0, track * (CGFloat)g_result_count / (CGFloat)g_total);
            CGFloat down = (track - h) * (CGFloat)g_first / (CGFloat)(g_total - g_result_count);
            g_scroll_thumb.frame = NSMakeRect(g_panel_w - 7.0, BC_FOOTER_H + BC_LIST_PAD + track - h - down, 3.0, h);
        }
        if (g_announce) {
            g_announce = NO;
            bc_announce_selection();
        }
        bc_layout_footer();
    }
}

void bc_ui_set_note(const uint8_t *note_ptr, size_t note_len, uint32_t first, uint32_t total) {
    g_first = first;
    g_total = total;
    @autoreleasepool {
        g_note = (note_ptr != NULL && note_len > 0)
            ? ([[NSString alloc] initWithBytes:note_ptr length:note_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
    }
}

void bc_ui_set_title(const uint8_t *title_ptr, size_t title_len) {
    @autoreleasepool {
        NSString *t = (title_ptr != NULL && title_len > 0)
            ? ([[NSString alloc] initWithBytes:title_ptr length:title_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        if (![t isEqualToString:g_title]) {
            g_title = t;
            bc_apply_placeholder();
            [g_droplet_view setNeedsDisplay:YES];
        }
    }
}

void bc_ui_show_notice(const uint8_t *msg_ptr, size_t msg_len, uint32_t capture) {
    @autoreleasepool {
        bc_ui_clear_results();
        bc_ui_render_results(0u);
        g_empty_label.stringValue = [[NSString alloc] initWithBytes:msg_ptr length:msg_len encoding:NSUTF8StringEncoding] ?: @"";
        bc_set_capture(capture != 0u ? 1 : 0);
        bc_layout_footer();
    }
}

int32_t bc_ui_try_hotkey(const uint8_t *spec_ptr, size_t spec_len) {
    if (spec_ptr == NULL || spec_len == 0 || spec_len >= sizeof(g_cfg_hotkey)) {
        return -1;
    }
    @autoreleasepool {
        char old[sizeof(g_cfg_hotkey)];
        strcpy(old, g_cfg_hotkey);
        memcpy(g_cfg_hotkey, spec_ptr, spec_len);
        g_cfg_hotkey[spec_len] = '\0';
        UInt32 code = 0, mods = 0;
        NSString *label = nil;
        BOOL taken = bc_parse_hotkey_spec(g_cfg_hotkey, &code, &mods, &label) == 0 && bc_system_uses_hotkey(code, mods);
        if (!taken) {
            bc_register_configured_hotkey(1);
        }
        if (!taken && g_hotkey_label.length > 0) {
            return 0;
        }
        strcpy(g_cfg_hotkey, old);
        return -1;
    }
}

void bc_ui_hide(void) {
    @autoreleasepool {
        bc_dismiss_panel_visual(BC_DISMISS_ACTIVATED, 0);
    }
}

void bc_ui_set_query(const uint8_t *query_ptr, size_t query_len, uint32_t select_all) {
    @autoreleasepool {
        NSString *q = (query_ptr != NULL && query_len > 0)
            ? ([[NSString alloc] initWithBytes:query_ptr length:query_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        g_current_query = q;
        g_selected = 0;
        g_pending_select_all = (select_all != 0u) ? 1 : 0;
        if (g_search_field != nil) {
            if (g_panel != nil && g_panel.isVisible) {
                bc_focus_search_editor(q, YES, select_all != 0u, NO);
                g_pending_select_all = 0;
            } else {
                g_search_field.stringValue = q;
            }
        }
        bc_wake_if_deferred_ready();
    }
}

void bc_ui_shutdown(void) {
    atomic_store(&g_should_stop, 1);
    bc_stop_outside_click_watch();
    bc_actions_shutdown();
    bc_apps_shutdown();
    if (g_hotkey_ref != NULL) {
        UnregisterEventHotKey(g_hotkey_ref);
        g_hotkey_ref = NULL;
    }
    if (g_event_handler != NULL) {
        RemoveEventHandler(g_event_handler);
        g_event_handler = NULL;
    }
    if (g_cfg_file_watch_src != nil) {
        dispatch_source_cancel(g_cfg_file_watch_src);
        g_cfg_file_watch_src = nil;
        g_cfg_file_ino = 0;
        g_cfg_file_dev = 0;
    }
    if (g_cfg_watch_src != nil) {
        dispatch_source_cancel(g_cfg_watch_src);
        g_cfg_watch_src = nil;
        g_cfg_watch_dir[0] = '\0';
    }
    strcpy(g_active_hotkey, "__unset__");
    g_hotkey_is_fallback = 0;
    if (g_sigterm_src != nil) {
        dispatch_source_cancel(g_sigterm_src);
        g_sigterm_src = nil;
    }
    if (g_sigint_src != nil) {
        dispatch_source_cancel(g_sigint_src);
        g_sigint_src = nil;
    }
    bc_walker_shutdown();
    bc_frecency_shutdown();
    g_launch_gen = 0;
    g_ev_head = 0;
    g_ev_tail = 0;
    g_ev_count = 0;
    g_mode_flags = 0u;
    g_pending_select_all = 0;
    g_laid_out_w = 0.0;
    g_laid_out_h = 0.0;
    g_files_ready_flag = 0;
    g_recent_ready_flag = 0;
    g_apps_refresh_flag = 0;
    g_initialized = 0;
}

static const bc_ui_api_t G_UI_API = {
    .abi_version = BC_UI_ABI_VERSION,
    .apply_config = bc_ui_apply_config,
    .set_walk_config = bc_ui_set_walk_config,
    .watch_config = bc_ui_watch_config,
    .config_stamp = bc_ui_config_stamp,
    .init = bc_ui_init,
    .wait_event = bc_ui_wait_event,
    .clear_results = bc_ui_clear_results,
    .push_result = bc_ui_push_result,
    .render_results = bc_ui_render_results,
    .set_title = bc_ui_set_title,
    .set_note = bc_ui_set_note,
    .show_notice = bc_ui_show_notice,
    .try_hotkey = bc_ui_try_hotkey,
    .present_panel = bc_ui_present_panel,
    .hide = bc_ui_hide,
    .set_query = bc_ui_set_query,
    .open_app = bc_ui_open_app,
    .open_path = bc_ui_open_path,
    .open_url = bc_ui_open_url,
    .run_shell_cmd = bc_ui_run_shell_cmd,
    .open_text_file = bc_ui_open_text_file,
    .reveal_path = bc_ui_reveal_path,
    .quicklook_path = bc_ui_quicklook_path,
    .copy_text = bc_ui_copy_text,
    .copy_file = bc_ui_copy_file,
    .search_finder = bc_ui_search_finder,
    .run_window_cmd = bc_ui_run_window_cmd,
    .files_start = bc_ui_files_start,
    .files_len = bc_ui_files_len,
    .files_copy = bc_ui_files_copy,
    .recent_start = bc_ui_recent_start,
    .recent_copy = bc_ui_recent_copy,
    .record_usage_async = bc_ui_record_usage_async,
    .frecency_pending = bc_ui_frecency_pending,
    .persist_errors = bc_ui_persist_errors,
    .apps_check_start = bc_ui_apps_check_start,
    .app_names_copy = bc_ui_app_names_copy,
    .running_apps_copy = bc_ui_running_apps_copy,
    .apps_for_file_copy = bc_ui_apps_for_file_copy,
    .open_with = bc_ui_open_with,
    .quit_app = bc_ui_quit_app,
    .shutdown = bc_ui_shutdown,
};

const bc_ui_api_t *bc_ui_api(uint32_t expected_version) {
    if (expected_version != BC_UI_ABI_VERSION) {
        return NULL;
    }
    return &G_UI_API;
}
