#import "mac/bloodcast_abi.h"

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

enum {
    BC_MAX_RESULTS = 8,
    BC_HEADER_H = 58,
    BC_ROW_H = 42,
    BC_LIST_PAD = 10,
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
    CGFloat div_r, div_g, div_b, div_a;
    CGFloat txt_pri_r, txt_pri_g, txt_pri_b, txt_pri_a;
    CGFloat txt_sec_r, txt_sec_g, txt_sec_b, txt_sec_a;
    CGFloat txt_mut_r, txt_mut_g, txt_mut_b, txt_mut_a;
    CGFloat txt_path_sel_r, txt_path_sel_g, txt_path_sel_b, txt_path_sel_a;
    CGFloat row_bg_r, row_bg_g, row_bg_b, row_bg_a;
    CGFloat row_bdr_r, row_bdr_g, row_bdr_b, row_bdr_a;
    CGFloat cmd_bg_r, cmd_bg_g, cmd_bg_b, cmd_bg_a;
    CGFloat cmd_tint_r, cmd_tint_g, cmd_tint_b, cmd_tint_a;
    CGFloat cmd_tint_sel_r, cmd_tint_sel_g, cmd_tint_sel_b, cmd_tint_sel_a;
    CGFloat hint_r, hint_g, hint_b, hint_a;
} bc_theme_t;

static CGFloat g_panel_w = 640.0;
static bc_theme_t g_theme;
static int g_theme_ready = 0;
static char g_cfg_hotkey[64] = "";
static char g_active_hotkey[64] = "__unset__";
static int g_hotkey_is_fallback = 0;
static char g_cfg_placeholder[80] = "BloodCast";

static int g_walk_use_defaults = 1;
static uint64_t g_walk_sig = 0;
static char g_walk_folders_buf[8192] = "";
static char g_walk_skips_buf[4096] = "";

static dispatch_source_t g_cfg_watch_src = nil;
static dispatch_source_t g_cfg_file_watch_src = nil;
static ino_t g_cfg_file_ino = 0;
static dev_t g_cfg_file_dev = 0;
static char g_cfg_watch_dir[4096] = "";
static volatile int g_config_changed_flag = 0;
static uint64_t g_cfg_debounce_gen = 0;

static uint8_t g_result_kinds[BC_MAX_RESULTS];
static int64_t g_result_scores[BC_MAX_RESULTS];
static NSMutableArray<NSString *> *g_result_names = nil;
static NSMutableArray<NSString *> *g_result_targets = nil;
static uint32_t g_result_count = 0;
static int32_t g_selected = 0;

static bc_queued_ev_t g_ev_q[BC_EV_Q_CAP];
static uint32_t g_ev_head = 0;
static uint32_t g_ev_tail = 0;
static uint32_t g_ev_count = 0;
static volatile int g_files_ready_flag = 0;
static volatile int g_recent_ready_flag = 0;
static volatile int g_apps_refresh_flag = 0;
static atomic_int g_should_stop = 0;
static int g_initialized = 0;
static pid_t g_prev_pid = 0;
static uint64_t g_launch_gen = 0;

static pthread_mutex_t g_files_mu = PTHREAD_MUTEX_INITIALIZER;
static dispatch_group_t g_files_group = nil;
static uint8_t *g_files_blob = NULL;
static size_t g_files_blob_len = 0;
static int g_files_scanning = 0;
static int g_files_rescan_queued = 0;
static char g_files_home[4096];
static uint8_t *g_recent_blob = NULL;
static size_t g_recent_blob_len = 0;
static int g_recent_scanning = 0;
static int g_recent_rescan_queued = 0;
static char g_recent_home[4096];

static pthread_mutex_t g_frec_mu = PTHREAD_MUTEX_INITIALIZER;
static dispatch_queue_t g_frec_queue = nil;
static dispatch_group_t g_frec_group = nil;
static atomic_int g_frec_pending = 0;
static atomic_uint_fast64_t g_frec_seq = 0;

static pthread_mutex_t g_apps_mu = PTHREAD_MUTEX_INITIALIZER;
static int g_apps_checking = 0;
static int g_apps_stamp_init = 0;
static uint64_t g_last_apps_stamp = 0;
static uint64_t g_last_frec_stamp = 0;
static uint64_t g_own_frec_stamp = 0;

static EventHandlerRef g_event_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;
static dispatch_source_t g_sigterm_src = nil;
static dispatch_source_t g_sigint_src = nil;
static dispatch_queue_t g_ql_queue = nil;
static NSTask *g_ql_task = nil;

static NSString *g_current_query = @"";
static NSString *g_hotkey_label = @"";
static NSMutableDictionary<NSString *, NSImage *> *g_icon_cache = nil;
static NSStatusItem *g_status_item = nil;
static NSMenuItem *g_open_menu_item = nil;

@interface BloodCastPanel : NSPanel
@end

@class BloodCastDelegate;
@class BloodCastRowView;
@class BloodCastDropletView;

static BloodCastPanel *g_panel = nil;
static BloodCastDelegate *g_delegate = nil;
static NSVisualEffectView *g_vev = nil;
static BloodCastDropletView *g_droplet_view = nil;
static NSTextField *g_search_field = nil;
static NSTextField *g_empty_label = nil;
static NSMutableArray<BloodCastRowView *> *g_row_views = nil;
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
    return [g_current_query hasPrefix:@">"] ? 1 : 0;
}

static int bc_can_deliver_apps_refresh(void) {
    return (g_panel == nil || !g_panel.isVisible) ? 1 : 0;
}

static void bc_wake_if_deferred_ready(void) {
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

static void bc_dismiss_panel_visual(void) {
    if (g_panel != nil && g_panel.isVisible) {
        [g_panel orderOut:nil];
        [CATransaction flush];
    }
    bc_wake_if_deferred_ready();
}

static void bc_hide_app_if_panel_hidden(void) {
    if (g_panel != nil && !g_panel.isVisible && [NSApp isActive]) {
        [NSApp hide:nil];
    }
}

static int bc_should_dismiss_on_activate(uint32_t idx) {
    if (idx >= g_result_count || idx >= (uint32_t)g_result_targets.count) {
        return 1;
    }
    if (g_result_kinds[idx] == 1 && [g_result_targets[idx] isEqualToString:@"search files"]) {
        return 0;
    }
    return 1;
}

static void bc_trigger_activate(uint32_t idx) {
    if (idx >= g_result_count) {
        return;
    }
    if (bc_should_dismiss_on_activate(idx)) {
        bc_dismiss_panel_visual();
    }
    bc_emit_event(BC_EV_ACTIVATE, idx);
}

static void bc_trigger_path_action(uint32_t ev, uint32_t idx) {
    if (idx >= g_result_count) {
        return;
    }
    uint8_t k = g_result_kinds[idx];
    BOOL dismiss = (k == 0 || k == 2 || k == 3);
    if (!dismiss && ev == BC_EV_COPY_PATH && k == 1 &&
        idx < (uint32_t)g_result_targets.count &&
        [g_result_targets[idx] hasPrefix:@"open:"]) {
        dismiss = YES;
    }
    if (dismiss) {
        bc_dismiss_panel_visual();
    }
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
    t->div_r = r;
    t->div_g = g;
    t->div_b = b;
    t->div_a = t->is_light ? 0.16 : 0.22;
    t->row_bg_r = r;
    t->row_bg_g = g;
    t->row_bg_b = b;
    t->row_bg_a = t->is_light ? 0.14 : 0.22;
    t->row_bdr_r = r;
    t->row_bdr_g = g;
    t->row_bdr_b = b;
    t->row_bdr_a = t->is_light ? 0.36 : 0.44;
    t->cmd_bg_r = r;
    t->cmd_bg_g = g;
    t->cmd_bg_b = b;
    t->cmd_bg_a = t->is_light ? 0.12 : 0.16;
    if (t->is_light) {
        t->cmd_tint_r = bc_clamp_ch(r * 0.85);
        t->cmd_tint_g = bc_clamp_ch(g * 0.85);
        t->cmd_tint_b = bc_clamp_ch(b * 0.85);
        t->cmd_tint_a = 0.92;
        t->cmd_tint_sel_r = bc_clamp_ch(r * 0.72);
        t->cmd_tint_sel_g = bc_clamp_ch(g * 0.72);
        t->cmd_tint_sel_b = bc_clamp_ch(b * 0.72);
        t->cmd_tint_sel_a = 1.0;
        t->hint_r = bc_clamp_ch(r * 0.78);
        t->hint_g = bc_clamp_ch(g * 0.78);
        t->hint_b = bc_clamp_ch(b * 0.78);
        t->hint_a = 0.78;
    } else {
        t->cmd_tint_r = bc_clamp_ch(r * 0.85 + 38.0);
        t->cmd_tint_g = bc_clamp_ch(g * 0.85 + 38.0);
        t->cmd_tint_b = bc_clamp_ch(b * 0.85 + 38.0);
        t->cmd_tint_a = 0.90;
        t->cmd_tint_sel_r = bc_clamp_ch(r * 0.70 + 82.0);
        t->cmd_tint_sel_g = bc_clamp_ch(g * 0.70 + 82.0);
        t->cmd_tint_sel_b = bc_clamp_ch(b * 0.70 + 82.0);
        t->cmd_tint_sel_a = 1.0;
        t->hint_r = bc_clamp_ch(r * 0.72 + 74.0);
        t->hint_g = bc_clamp_ch(g * 0.72 + 74.0);
        t->hint_b = bc_clamp_ch(b * 0.72 + 74.0);
        t->hint_a = 0.72;
    }
}

static void bc_theme_apply_text(bc_theme_t *t) {
    if (t->is_light) {
        t->txt_pri_r = 22.0; t->txt_pri_g = 22.0; t->txt_pri_b = 26.0; t->txt_pri_a = 1.0;
        t->txt_sec_r = 46.0; t->txt_sec_g = 46.0; t->txt_sec_b = 54.0; t->txt_sec_a = 0.92;
        t->txt_mut_r = 104.0; t->txt_mut_g = 104.0; t->txt_mut_b = 114.0; t->txt_mut_a = 0.62;
        t->txt_path_sel_r = 68.0; t->txt_path_sel_g = 68.0; t->txt_path_sel_b = 78.0; t->txt_path_sel_a = 0.78;
    } else {
        t->txt_pri_r = 248.0; t->txt_pri_g = 248.0; t->txt_pri_b = 250.0; t->txt_pri_a = 1.0;
        t->txt_sec_r = 230.0; t->txt_sec_g = 232.0; t->txt_sec_b = 236.0; t->txt_sec_a = 0.92;
        t->txt_mut_r = 186.0; t->txt_mut_g = 190.0; t->txt_mut_b = 198.0; t->txt_mut_a = 0.52;
        t->txt_path_sel_r = 216.0; t->txt_path_sel_g = 220.0; t->txt_path_sel_b = 228.0; t->txt_path_sel_a = 0.74;
    }
}

static void bc_compute_theme(uint32_t theme_id, uint32_t accent_rgb, uint32_t has_accent, uint32_t bg_rgb, uint32_t has_bg) {
    bc_theme_t t;
    memset(&t, 0, sizeof(t));
    if (theme_id == 0 && !has_accent && !has_bg) {
        t.is_light = 0;
        t.bg_top_r = 44.0; t.bg_top_g = 14.0; t.bg_top_b = 19.0; t.bg_top_a = 0.84;
        t.bg_bot_r = 20.0; t.bg_bot_g = 10.0; t.bg_bot_b = 12.0; t.bg_bot_a = 0.90;
        t.acc_r = 224.0; t.acc_g = 72.0; t.acc_b = 86.0;
        t.border_r = 220.0; t.border_g = 62.0; t.border_b = 74.0; t.border_a = 0.36;
        t.sheen_r = 236.0; t.sheen_g = 74.0; t.sheen_b = 88.0; t.sheen_a = 0.55;
        t.div_r = 218.0; t.div_g = 60.0; t.div_b = 74.0; t.div_a = 0.22;
        t.txt_pri_r = 250.0; t.txt_pri_g = 240.0; t.txt_pri_b = 240.0; t.txt_pri_a = 1.0;
        t.txt_sec_r = 236.0; t.txt_sec_g = 222.0; t.txt_sec_b = 224.0; t.txt_sec_a = 0.92;
        t.txt_mut_r = 214.0; t.txt_mut_g = 174.0; t.txt_mut_b = 178.0; t.txt_mut_a = 0.50;
        t.txt_path_sel_r = 232.0; t.txt_path_sel_g = 194.0; t.txt_path_sel_b = 198.0; t.txt_path_sel_a = 0.72;
        t.row_bg_r = 196.0; t.row_bg_g = 40.0; t.row_bg_b = 56.0; t.row_bg_a = 0.25;
        t.row_bdr_r = 232.0; t.row_bdr_g = 76.0; t.row_bdr_b = 90.0; t.row_bdr_a = 0.44;
        t.cmd_bg_r = 215.0; t.cmd_bg_g = 56.0; t.cmd_bg_b = 70.0; t.cmd_bg_a = 0.16;
        t.cmd_tint_r = 226.0; t.cmd_tint_g = 118.0; t.cmd_tint_b = 128.0; t.cmd_tint_a = 0.90;
        t.cmd_tint_sel_r = 255.0; t.cmd_tint_sel_g = 168.0; t.cmd_tint_sel_b = 176.0; t.cmd_tint_sel_a = 1.0;
        t.hint_r = 238.0; t.hint_g = 168.0; t.hint_b = 174.0; t.hint_a = 0.72;
        g_theme = t;
        g_theme_ready = 1;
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
}

static void bc_ensure_theme(void) {
    if (!g_theme_ready) {
        bc_compute_theme(0, 0, 0, 0, 0);
    }
}

static NSImage *bc_droplet_image(CGFloat size, NSColor *fillColor) {
    NSImage *img = [[NSImage alloc] initWithSize:NSMakeSize(size, size)];
    [img lockFocus];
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
        [bc_rgba(255, 200, 205, 0.35) setFill];
        [glint fill];
    }
    [img unlockFocus];
    return img;
}

static NSString *bc_symbol_for_cmd(NSString *target) {
    if ([target isEqualToString:@"open config"]) return @"slider.horizontal.3";
    if ([target isEqualToString:@"reload config"]) return @"arrow.clockwise";
    if ([target hasPrefix:@"open:"]) {
        NSString *rest = [target substringFromIndex:5];
        if ([rest containsString:@"://"]) return @"globe";
        return @"folder";
    }
    if ([target hasPrefix:@"shell:"]) return @"terminal";
    if ([target containsString:@"search files"]) return @"folder.badge.magnifyingglass";
    if ([target containsString:@"left half"]) return @"rectangle.lefthalf.filled";
    if ([target containsString:@"right half"]) return @"rectangle.righthalf.filled";
    if ([target containsString:@"top half"]) return @"rectangle.tophalf.filled";
    if ([target containsString:@"bottom half"]) return @"rectangle.bottomhalf.filled";
    if ([target containsString:@"maximize"]) return @"arrow.up.left.and.arrow.down.right";
    if ([target containsString:@"center"]) return @"rectangle.center.inset.filled";
    if ([target containsString:@"display"]) return @"display.2";
    if ([target containsString:@"close"]) return @"xmark.rectangle";
    if ([target containsString:@"kill"]) return @"bolt.slash.circle";
    return @"macwindow";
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
        return [@"iCloud Drive" stringByAppendingString:[parent substringFromIndex:icloud.length]];
    }
    if ([parent isEqualToString:home]) {
        return @"~";
    }
    if ([parent hasPrefix:[home stringByAppendingString:@"/"]]) {
        return [@"~" stringByAppendingString:[parent substringFromIndex:home.length]];
    }
    return parent;
}

static NSImage *bc_icon_for_result(uint8_t kind, NSString *target) {
    if (g_icon_cache == nil) {
        g_icon_cache = [NSMutableDictionary dictionary];
    }
    NSString *key = nil;
    if (kind == 2 && target.length > 0) {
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
    if (img == nil) {
        NSString *sym = bc_symbol_for_cmd(target);
        if (@available(macOS 11.0, *)) {
            NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.0 weight:NSFontWeightMedium];
            img = [[NSImage imageWithSystemSymbolName:sym accessibilityDescription:nil] imageWithSymbolConfiguration:cfg];
        }
        if (img == nil) {
            img = bc_droplet_image(20.0, bc_rgba(226, 92, 104, 1.0));
        }
    }
    if (img != nil) {
        g_icon_cache[key] = img;
    }
    return img;
}

@interface BloodCastDropletView : NSView
@end

@implementation BloodCastDropletView
- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    bc_ensure_theme();
    NSImage *img = bc_droplet_image(20.0, bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0));
    [img drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
}
@end

@interface BloodCastRowView : NSView
@property (nonatomic, assign) uint32_t rowIndex;
@property (nonatomic, strong) NSView *accentBar;
@property (nonatomic, strong) NSView *iconBg;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *pathLabel;
@property (nonatomic, strong) NSTextField *returnHint;
@end

@implementation BloodCastRowView

- (instancetype)initWithFrame:(NSRect)frame rowIndex:(uint32_t)idx {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.rowIndex = idx;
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

        self.titleLabel = [NSTextField labelWithString:@""];
        self.titleLabel.frame = NSMakeRect(52, 12, 520, 20);
        self.titleLabel.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightMedium];
        self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:self.titleLabel];

        self.pathLabel = [NSTextField labelWithString:@""];
        self.pathLabel.frame = NSMakeRect(348, 13, 256, 17);
        self.pathLabel.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightRegular];
        self.pathLabel.textColor = bc_rgba(214, 174, 178, 0.56);
        self.pathLabel.alignment = NSTextAlignmentRight;
        self.pathLabel.lineBreakMode = NSLineBreakByTruncatingHead;
        self.pathLabel.hidden = YES;
        [self addSubview:self.pathLabel];

        self.returnHint = [NSTextField labelWithString:@"↩"];
        self.returnHint.frame = NSMakeRect(584, 13, 24, 16);
        self.returnHint.font = [NSFont systemFontOfSize:12.0 weight:NSFontWeightMedium];
        self.returnHint.textColor = bc_rgba(238, 168, 174, 0.72);
        self.returnHint.alignment = NSTextAlignmentRight;
        self.returnHint.hidden = YES;
        [self addSubview:self.returnHint];
    }
    return self;
}

- (void)applySelected:(BOOL)selected kind:(uint8_t)kind {
    bc_ensure_theme();
    BOOL isCmd = (kind == 1);
    BOOL hasPath = (kind == 2 || kind == 3);
    CGFloat rowW = self.bounds.size.width > 100.0 ? self.bounds.size.width : (g_panel_w - 20.0);
    self.accentBar.layer.backgroundColor = bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0).CGColor;
    self.iconBg.layer.backgroundColor = bc_rgba(g_theme.cmd_bg_r, g_theme.cmd_bg_g, g_theme.cmd_bg_b, g_theme.cmd_bg_a).CGColor;
    self.returnHint.textColor = bc_rgba(g_theme.hint_r, g_theme.hint_g, g_theme.hint_b, g_theme.hint_a);
    self.returnHint.frame = NSMakeRect(rowW - 36.0, 13, 24, 16);
    if (selected) {
        self.layer.backgroundColor = bc_rgba(g_theme.row_bg_r, g_theme.row_bg_g, g_theme.row_bg_b, g_theme.row_bg_a).CGColor;
        self.layer.borderColor = bc_rgba(g_theme.row_bdr_r, g_theme.row_bdr_g, g_theme.row_bdr_b, g_theme.row_bdr_a).CGColor;
        self.layer.borderWidth = 1.0;
        self.accentBar.hidden = NO;
        self.titleLabel.textColor = bc_rgba(g_theme.txt_pri_r, g_theme.txt_pri_g, g_theme.txt_pri_b, g_theme.txt_pri_a);
        self.pathLabel.textColor = bc_rgba(g_theme.txt_path_sel_r, g_theme.txt_path_sel_g, g_theme.txt_path_sel_b, g_theme.txt_path_sel_a);
        self.returnHint.hidden = NO;
    } else {
        self.layer.backgroundColor = NSColor.clearColor.CGColor;
        self.layer.borderWidth = 0.0;
        self.accentBar.hidden = YES;
        self.titleLabel.textColor = bc_rgba(g_theme.txt_sec_r, g_theme.txt_sec_g, g_theme.txt_sec_b, g_theme.txt_sec_a);
        self.pathLabel.textColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, g_theme.txt_mut_a);
        self.returnHint.hidden = YES;
    }
    if (hasPath) {
        CGFloat avail = rowW - 64.0;
        CGFloat titleW = floor(avail * 0.52);
        CGFloat pathX = 52.0 + titleW + 8.0;
        CGFloat rightPad = selected ? 38.0 : 14.0;
        CGFloat pathW = rowW - pathX - rightPad;
        if (pathW < 80.0) pathW = 80.0;
        self.titleLabel.frame = NSMakeRect(52, 12, titleW, 20);
        self.pathLabel.frame = NSMakeRect(pathX, 13, pathW, 17);
        self.pathLabel.hidden = NO;
    } else {
        CGFloat titleW = rowW - 96.0;
        if (titleW < 160.0) titleW = 160.0;
        self.titleLabel.frame = NSMakeRect(52, 12, titleW, 20);
        self.pathLabel.hidden = YES;
    }
    self.iconBg.hidden = !isCmd;
    if (isCmd) {
        self.iconView.frame = NSMakeRect(20, 12, 18, 18);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = selected
                ? bc_rgba(g_theme.cmd_tint_sel_r, g_theme.cmd_tint_sel_g, g_theme.cmd_tint_sel_b, g_theme.cmd_tint_sel_a)
                : bc_rgba(g_theme.cmd_tint_r, g_theme.cmd_tint_g, g_theme.cmd_tint_b, g_theme.cmd_tint_a);
        }
    } else {
        self.iconView.frame = NSMakeRect(16, 8, 26, 26);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = nil;
        }
    }
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    if (self.rowIndex < g_result_count) {
        g_selected = (int32_t)self.rowIndex;
        bc_trigger_activate(self.rowIndex);
    }
}

@end

static void bc_refresh_selection_visuals(void) {
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        BloodCastRowView *rv = g_row_views[i];
        if (i < g_result_count) {
            [rv applySelected:((int32_t)i == g_selected) kind:g_result_kinds[i]];
        }
    }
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
    [g_panel setFrame:NSMakeRect(x, y, pw, totalH) display:YES];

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

    CGFloat headerY = totalH - BC_HEADER_H;
    g_search_field.frame = NSMakeRect(48, headerY + 13, pw - 68, 30);
    g_divider_top.frame = NSMakeRect(16, headerY, pw - 32, 1);

    if (g_droplet_view != nil) {
        g_droplet_view.frame = NSMakeRect(18, headerY + 19, 20, 20);
    }

    CGFloat listTop = headerY - BC_LIST_PAD;
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        BloodCastRowView *rv = g_row_views[i];
        if (i < g_result_count) {
            CGFloat ry = listTop - (CGFloat)(i + 1) * BC_ROW_H;
            rv.frame = NSMakeRect(10, ry, pw - 20, BC_ROW_H);
            rv.hidden = NO;
        } else {
            rv.hidden = YES;
        }
    }
    g_empty_label.frame = NSMakeRect(20, 18, pw - 40, 22);
    bc_refresh_selection_visuals();
}

static void bc_capture_prev_app(void) {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t self_pid = getpid();
    if (front != nil && front.processIdentifier > 0 && front.processIdentifier != self_pid) {
        g_prev_pid = front.processIdentifier;
    } else {
        g_prev_pid = 0;
    }
}

static void bc_show_panel(void) {
    if (g_panel == nil) {
        return;
    }
    bc_capture_prev_app();
    g_current_query = @"";
    g_search_field.stringValue = @"";
    g_selected = 0;
    bc_position_panel_for_height(g_panel.frame.size.height);
    [NSApp activateIgnoringOtherApps:YES];
    [g_panel makeKeyAndOrderFront:nil];
    [g_panel makeFirstResponder:g_search_field];
    NSText *editor = [g_panel fieldEditor:YES forObject:g_search_field];
    if ([editor isKindOfClass:[NSTextView class]]) {
        bc_ensure_theme();
        [(NSTextView *)editor setInsertionPointColor:bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0)];
    }
    bc_emit_event(BC_EV_SHOW, 0);
}

static void bc_toggle_panel(void) {
    if (g_panel == nil) {
        return;
    }
    if (g_panel.isVisible) {
        bc_dismiss_panel_visual();
        [NSApp hide:nil];
    } else {
        bc_show_panel();
    }
}

@implementation BloodCastPanel

- (BOOL)canBecomeKeyWindow {
    return YES;
}

- (BOOL)canBecomeMainWindow {
    return YES;
}

- (void)keyDown:(NSEvent *)event {
    unsigned short kc = event.keyCode;
    if (kc == 36 || kc == 76) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_trigger_activate((uint32_t)g_selected);
        }
        return;
    }
    if (kc == 53) {
        if (g_search_field != nil && g_search_field.stringValue.length > 0) {
            g_search_field.stringValue = @"";
            g_current_query = @"";
            g_selected = 0;
            bc_emit_event(BC_EV_QUERY, 0);
        } else {
            bc_dismiss_panel_visual();
            [NSApp hide:nil];
        }
        return;
    }
    if (kc == 125) {
        if (g_result_count > 0) {
            g_selected = (g_selected + 1) % (int32_t)g_result_count;
            bc_refresh_selection_visuals();
        }
        return;
    }
    if (kc == 126) {
        if (g_result_count > 0) {
            g_selected = (g_selected - 1 + (int32_t)g_result_count) % (int32_t)g_result_count;
            bc_refresh_selection_visuals();
        }
        return;
    }
    if (kc == 48) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_emit_event(BC_EV_TAB, (uint32_t)g_selected);
        }
        return;
    }
    if (g_search_field != nil) {
        [self makeFirstResponder:g_search_field];
    }
    [super keyDown:event];
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSString *chars = event.charactersIgnoringModifiers;
    if (mods == NSEventModifierFlagCommand && (event.keyCode == 36 || event.keyCode == 76)) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_trigger_path_action(BC_EV_REVEAL, (uint32_t)g_selected);
            return YES;
        }
    }
    if (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch == 'o' || ch == 'O') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
                bc_trigger_path_action(BC_EV_REVEAL, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'c' || ch == 'C') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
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
                        [ed copy:self];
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
            bc_dismiss_panel_visual();
            bc_emit_event(BC_EV_OPEN_CONFIG, 0);
            return YES;
        }
        if (ch == 'y' || ch == 'Y') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
                bc_trigger_path_action(BC_EV_QUICKLOOK, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'q' || ch == 'Q') {
            atomic_store(&g_should_stop, 1);
            bc_emit_event(BC_EV_QUIT, 0);
            return YES;
        }
    }
    if (mods == NSEventModifierFlagControl && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch == 'n' || ch == 'N') {
            if (g_result_count > 0) {
                g_selected = (g_selected + 1) % (int32_t)g_result_count;
                bc_refresh_selection_visuals();
            }
            return YES;
        }
        if (ch == 'p' || ch == 'P') {
            if (g_result_count > 0) {
                g_selected = (g_selected - 1 + (int32_t)g_result_count) % (int32_t)g_result_count;
                bc_refresh_selection_visuals();
            }
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

@end

@interface BloodCastDelegate : NSObject <NSApplicationDelegate, NSWindowDelegate, NSTextFieldDelegate>
@end

@implementation BloodCastDelegate

- (void)windowDidResignKey:(NSNotification *)notification {
    (void)notification;
    bc_dismiss_panel_visual();
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
    (void)sender;
    (void)flag;
    bc_show_panel();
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
        if (g_result_count > 0) {
            g_selected = (g_selected + 1) % (int32_t)g_result_count;
            bc_refresh_selection_visuals();
        }
        return YES;
    }
    if (commandSelector == @selector(moveUp:)) {
        if (g_result_count > 0) {
            g_selected = (g_selected - 1 + (int32_t)g_result_count) % (int32_t)g_result_count;
            bc_refresh_selection_visuals();
        }
        return YES;
    }
    if (commandSelector == @selector(insertNewline:) ||
        commandSelector == @selector(insertLineBreak:) ||
        commandSelector == @selector(insertNewlineIgnoringFieldEditor:)) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_trigger_activate((uint32_t)g_selected);
        }
        return YES;
    }
    if (commandSelector == @selector(insertTab:)) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_emit_event(BC_EV_TAB, (uint32_t)g_selected);
        }
        return YES;
    }
    if (commandSelector == @selector(cancelOperation:)) {
        if (g_search_field.stringValue.length > 0) {
            g_search_field.stringValue = @"";
            g_current_query = @"";
            g_selected = 0;
            bc_emit_event(BC_EV_QUERY, 0);
        } else {
            bc_dismiss_panel_visual();
            [NSApp hide:nil];
        }
        return YES;
    }
    return NO;
}

- (void)menuOpen:(id)sender {
    (void)sender;
    bc_show_panel();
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
        NSImage *icon = bc_droplet_image(16.0, bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0));
        icon.template = NO;
        g_status_item.button.image = icon;
        g_status_item.button.toolTip = [NSString stringWithFormat:@"BloodCast%@", suffix];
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
        g_divider_top.layer.backgroundColor = bc_rgba(g_theme.div_r, g_theme.div_g, g_theme.div_b, g_theme.div_a).CGColor;
    }
    if (g_search_field != nil) {
        g_search_field.textColor = bc_rgba(g_theme.txt_pri_r, g_theme.txt_pri_g, g_theme.txt_pri_b, g_theme.txt_pri_a);
        NSString *ph = [NSString stringWithUTF8String:g_cfg_placeholder] ?: @"BloodCast";
        g_search_field.placeholderAttributedString = [[NSAttributedString alloc]
            initWithString:ph
                attributes:@{
                    NSForegroundColorAttributeName: bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, g_theme.is_light ? 0.55 : 0.44),
                    NSFontAttributeName: [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular],
                }];
        NSText *editor = g_search_field.currentEditor;
        if ([editor isKindOfClass:[NSTextView class]]) {
            [(NSTextView *)editor setInsertionPointColor:bc_rgba(g_theme.acc_r, g_theme.acc_g, g_theme.acc_b, 1.0)];
        }
    }
    if (g_empty_label != nil) {
        g_empty_label.textColor = bc_rgba(g_theme.txt_mut_r, g_theme.txt_mut_g, g_theme.txt_mut_b, g_theme.txt_mut_a);
    }
    if (g_droplet_view != nil) {
        [g_droplet_view setNeedsDisplay:YES];
    }
    bc_position_panel_for_height(g_panel.frame.size.height);
    bc_update_status_bar_visuals();
}

static int bc_lookup_keycode(const char *k, UInt32 *out_code, NSString **out_label) {
    static const struct { const char *name; UInt32 code; const char *label; } map[] = {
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
    for (int i = 0; map[i].name != NULL; i++) {
        if (strcmp(k, map[i].name) == 0) {
            *out_code = map[i].code;
            *out_label = [NSString stringWithUTF8String:map[i].label];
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
        OSStatus reg = RegisterEventHotKey(kVK_Space, cmdKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
        if (reg == noErr) {
            g_hotkey_label = @"⌘Space";
        } else {
            fprintf(stderr, "bloodcast: Cmd+Space unavailable (status=%d); falling back to Option+Space\n", (int)reg);
            reg = RegisterEventHotKey(kVK_Space, optionKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
            if (reg == noErr) {
                g_hotkey_label = @"⌥Space";
                g_hotkey_is_fallback = 1;
            } else {
                g_hotkey_label = @"";
                fprintf(stderr, "bloodcast: Option+Space unavailable too (status=%d); use menu bar icon\n", (int)reg);
            }
        }
        bc_update_status_bar_visuals();
        return;
    }
    UInt32 code = 0, mods = 0;
    NSString *lbl = @"";
    if (bc_parse_hotkey_spec(g_cfg_hotkey, &code, &mods, &lbl) != 0) {
        fprintf(stderr, "bloodcast: invalid hotkey '%s'; use menu bar icon\n", g_cfg_hotkey);
        g_hotkey_label = @"";
        bc_update_status_bar_visuals();
        return;
    }
    OSStatus reg = RegisterEventHotKey(code, mods, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
    if (reg == noErr) {
        g_hotkey_label = lbl;
    } else {
        g_hotkey_label = @"";
        fprintf(stderr, "bloodcast: hotkey '%s' unavailable (status=%d); use menu bar icon\n", g_cfg_hotkey, (int)reg);
    }
    bc_update_status_bar_visuals();
}

static void bc_build_panel(void) {
    bc_ensure_theme();
    CGFloat initH = BC_HEADER_H + BC_LIST_PAD * 2 + BC_ROW_H * BC_MAX_RESULTS;
    g_panel = [[BloodCastPanel alloc] initWithContentRect:NSMakeRect(0, 0, g_panel_w, initH)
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

    g_droplet_view = [[BloodCastDropletView alloc] initWithFrame:NSMakeRect(18, initH - 39, 20, 20)];
    [vev addSubview:g_droplet_view];

    g_search_field = [[NSTextField alloc] initWithFrame:NSMakeRect(48, initH - 45, g_panel_w - 68, 30)];
    g_search_field.bordered = NO;
    g_search_field.drawsBackground = NO;
    g_search_field.focusRingType = NSFocusRingTypeNone;
    g_search_field.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular];
    g_search_field.delegate = g_delegate;
    [vev addSubview:g_search_field];

    g_divider_top = [[NSView alloc] initWithFrame:NSMakeRect(16, initH - BC_HEADER_H, g_panel_w - 32, 1)];
    g_divider_top.wantsLayer = YES;
    [vev addSubview:g_divider_top];

    g_row_views = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        BloodCastRowView *rv = [[BloodCastRowView alloc] initWithFrame:NSMakeRect(10, 0, g_panel_w - 20, BC_ROW_H) rowIndex:i];
        rv.hidden = YES;
        [vev addSubview:rv];
        [g_row_views addObject:rv];
    }

    g_empty_label = [NSTextField labelWithString:@"No matches"];
    g_empty_label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    g_empty_label.alignment = NSTextAlignmentCenter;
    g_empty_label.hidden = YES;
    [vev addSubview:g_empty_label];

    g_panel.contentView = vev;
    bc_apply_theme_to_views();
}

static void bc_setup_status_bar(void) {
    g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"BloodCast"];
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
    uint32_t panel_width
) {
    @autoreleasepool {
        size_t hlen = hotkey_ptr != NULL ? hotkey_len : 0;
        if (hlen >= sizeof(g_cfg_hotkey)) hlen = sizeof(g_cfg_hotkey) - 1;
        if (hlen > 0) memcpy(g_cfg_hotkey, hotkey_ptr, hlen);
        g_cfg_hotkey[hlen] = '\0';

        size_t plen = placeholder_ptr != NULL ? placeholder_len : 0;
        if (plen == 0) {
            strcpy(g_cfg_placeholder, "BloodCast");
        } else {
            plen = bc_utf8_truncate_len((const char *)placeholder_ptr, plen, sizeof(g_cfg_placeholder) - 1);
            memcpy(g_cfg_placeholder, placeholder_ptr, plen);
            g_cfg_placeholder[plen] = '\0';
        }

        uint32_t pw = panel_width;
        if (pw < 480) pw = 480;
        if (pw > 960) pw = 960;
        g_panel_w = (CGFloat)pw;

        bc_compute_theme(theme_id, accent_rgb, has_accent, bg_rgb, has_bg);
        if (g_initialized) {
            bc_apply_theme_to_views();
            bc_register_configured_hotkey(0);
        }
    }
}

void bc_ui_set_walk_config(
    uint32_t use_defaults,
    uint64_t walk_sig,
    const uint8_t *folders_ptr,
    size_t folders_len,
    const uint8_t *skips_ptr,
    size_t skips_len
) {
    pthread_mutex_lock(&g_files_mu);
    g_walk_use_defaults = (use_defaults != 0) ? 1 : 0;
    g_walk_sig = walk_sig;
    size_t flen = (folders_ptr != NULL) ? folders_len : 0;
    if (flen >= sizeof(g_walk_folders_buf)) flen = sizeof(g_walk_folders_buf) - 1;
    if (flen > 0) memcpy(g_walk_folders_buf, folders_ptr, flen);
    g_walk_folders_buf[flen] = '\0';

    size_t slen = (skips_ptr != NULL) ? skips_len : 0;
    if (slen >= sizeof(g_walk_skips_buf)) slen = sizeof(g_walk_skips_buf) - 1;
    if (slen > 0) memcpy(g_walk_skips_buf, skips_ptr, slen);
    g_walk_skips_buf[slen] = '\0';
    pthread_mutex_unlock(&g_files_mu);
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
    @autoreleasepool {
        g_result_names = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        g_result_targets = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_delegate = [[BloodCastDelegate alloc] init];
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

        bc_setup_status_bar();
        bc_register_configured_hotkey(1);

        g_sigterm_src = bc_install_signal(SIGTERM);
        g_sigint_src = bc_install_signal(SIGINT);
        g_initialized = 1;

        if (open_immediately != 0) {
            bc_show_panel();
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
        }
        if (query_buf != NULL && query_cap > 0) {
            const char *utf8 = [g_current_query UTF8String] ?: "";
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
    }
}

void bc_ui_push_result(
    uint8_t kind,
    const uint8_t *name_ptr,
    size_t name_len,
    const uint8_t *target_ptr,
    size_t target_len,
    int64_t score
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
        g_result_scores[g_result_count] = score;
        [g_result_names addObject:name];
        [g_result_targets addObject:target];
        g_result_count++;
    }
}

void bc_ui_render_results(void) {
    @autoreleasepool {
        if (g_selected >= (int32_t)g_result_count) {
            g_selected = 0;
        }
        for (uint32_t i = 0; i < g_result_count; i++) {
            BloodCastRowView *rv = g_row_views[i];
            rv.titleLabel.stringValue = g_result_names[i];
            rv.iconView.image = bc_icon_for_result(g_result_kinds[i], g_result_targets[i]);
            if (g_result_kinds[i] == 2 || g_result_kinds[i] == 3) {
                rv.pathLabel.stringValue = bc_display_parent_path(g_result_targets[i]);
            } else {
                rv.pathLabel.stringValue = @"";
            }
        }
        bc_refresh_selection_visuals();

        CGFloat listH = g_result_count > 0 ? ((CGFloat)g_result_count * BC_ROW_H + BC_LIST_PAD * 2) : 56.0;
        g_empty_label.hidden = (g_result_count > 0);
        bc_position_panel_for_height(BC_HEADER_H + listH);
    }
}

void bc_ui_hide(void) {
    @autoreleasepool {
        bc_dismiss_panel_visual();
        uint64_t gen = g_launch_gen;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (gen == g_launch_gen) {
                bc_hide_app_if_panel_hidden();
            }
        });
    }
}

void bc_ui_set_query(const uint8_t *query_ptr, size_t query_len) {
    @autoreleasepool {
        NSString *q = (query_ptr != NULL && query_len > 0)
            ? ([[NSString alloc] initWithBytes:query_ptr length:query_len encoding:NSUTF8StringEncoding] ?: @"")
            : @"";
        g_current_query = q;
        g_selected = 0;
        if (g_search_field != nil) {
            g_search_field.stringValue = q;
            NSText *editor = g_search_field.currentEditor ?: [g_panel fieldEditor:YES forObject:g_search_field];
            if (editor != nil) {
                editor.string = q;
                editor.selectedRange = NSMakeRange(q.length, 0);
            }
        }
        bc_wake_if_deferred_ready();
    }
}

int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                cfg.activates = YES;
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                                      configuration:cfg
                                                  completionHandler:^(NSRunningApplication *app, NSError *err) {
                    if (err != nil || app == nil) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    } else {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    }
                }];
            }
        });
    }
    return 0;
}

int32_t bc_ui_open_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                cfg.activates = YES;
                [[NSWorkspace sharedWorkspace] openURL:url
                                         configuration:cfg
                                     completionHandler:^(NSRunningApplication *app, NSError *err) {
                    if (err != nil || app == nil) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    } else {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    }
                }];
            }
        });
    }
    return 0;
}

int32_t bc_ui_open_url(const uint8_t *target_ptr, size_t target_len) {
    if (target_ptr == NULL || target_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *raw = [[NSString alloc] initWithBytes:target_ptr length:target_len encoding:NSUTF8StringEncoding];
        if (raw == nil || raw.length == 0) {
            return -2;
        }
        BOOL is_file = NO;
        NSString *file_path = nil;
        NSURL *web_url = nil;
        if ([raw isEqualToString:@"~"] || [raw hasPrefix:@"~/"]) {
            NSString *home = NSHomeDirectory();
            file_path = [raw isEqualToString:@"~"] ? home : [home stringByAppendingString:[raw substringFromIndex:1]];
            is_file = YES;
        } else if ([raw hasPrefix:@"/"]) {
            file_path = raw;
            is_file = YES;
        } else {
            web_url = [NSURL URLWithString:raw];
            if (web_url == nil || web_url.scheme.length == 0) {
                return -2;
            }
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSURL *url = web_url;
                if (is_file) {
                    if (![[NSFileManager defaultManager] fileExistsAtPath:file_path]) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                        return;
                    }
                    url = [NSURL fileURLWithPath:file_path];
                }
                NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                cfg.activates = YES;
                [[NSWorkspace sharedWorkspace] openURL:url
                                         configuration:cfg
                                     completionHandler:^(NSRunningApplication *app, NSError *err) {
                    if (err != nil || app == nil) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    } else {
                        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                            bc_hide_app_if_panel_hidden();
                        });
                    }
                }];
            }
        });
    }
    return 0;
}

int32_t bc_ui_run_shell_cmd(const uint8_t *cmd_ptr, size_t cmd_len) {
    if (cmd_ptr == NULL || cmd_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *script = [[NSString alloc] initWithBytes:cmd_ptr length:cmd_len encoding:NSUTF8StringEncoding];
        if (script == nil || script.length == 0) {
            return -2;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSTask *task = [[NSTask alloc] init];
                task.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
                task.arguments = @[@"-c", script];
                NSFileHandle *devNull = [NSFileHandle fileHandleWithNullDevice];
                task.standardInput = devNull;
                task.standardOutput = devNull;
                task.standardError = devNull;
                NSError *err = nil;
                [task launchAndReturnError:&err];
            }
        });
    }
    return 0;
}

int32_t bc_ui_open_text_file(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                NSTask *task = [[NSTask alloc] init];
                task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/open"];
                task.arguments = @[@"-t", path];
                NSFileHandle *devNull = [NSFileHandle fileHandleWithNullDevice];
                task.standardInput = devNull;
                task.standardOutput = devNull;
                task.standardError = devNull;
                NSError *err = nil;
                if (![task launchAndReturnError:&err]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                } else {
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 500 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                }
            }
        });
    }
    return 0;
}

int32_t bc_ui_reveal_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
            }
        });
    }
    return 0;
}

int32_t bc_ui_quicklook_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        if (g_ql_queue == nil) {
            dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
            g_ql_queue = dispatch_queue_create("com.bloodcast.quicklook", attr);
        }
        g_launch_gen++;
        dispatch_async(g_ql_queue, ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                if (g_ql_task != nil && g_ql_task.isRunning) {
                    [g_ql_task terminate];
                }
                g_ql_task = nil;
                NSTask *task = [[NSTask alloc] init];
                task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/qlmanage"];
                task.arguments = @[@"-p", path];
                NSFileHandle *devNull = [NSFileHandle fileHandleWithNullDevice];
                task.standardOutput = devNull;
                task.standardError = devNull;
                NSError *err = nil;
                if ([task launchAndReturnError:&err]) {
                    g_ql_task = task;
                } else {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                }
            }
        });
    }
    return 0;
}

int32_t bc_ui_copy_text(const uint8_t *text_ptr, size_t text_len) {
    if (text_ptr == NULL || text_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:text_ptr length:text_len encoding:NSUTF8StringEncoding];
        if (s == nil) {
            return -2;
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        BOOL ok = [pb setString:s forType:NSPasteboardTypeString];
        return ok ? 0 : -3;
    }
}

typedef struct {
    NSUInteger count;
    CGFloat primary_h;
    NSRect visible[16];
} bc_screens_snap_t;

static int bc_copy_target_app_and_window_pid(pid_t target_pid, AXUIElementRef *out_app, AXUIElementRef *out_win) {
    *out_app = NULL;
    *out_win = NULL;
    if (target_pid <= 0 || target_pid == getpid()) {
        return -2;
    }
    NSRunningApplication *target = [NSRunningApplication runningApplicationWithProcessIdentifier:target_pid];
    if (target == nil || target.terminated) {
        return -2;
    }
    AXUIElementRef app = AXUIElementCreateApplication(target_pid);
    if (app == NULL) {
        return -3;
    }
    AXUIElementSetMessagingTimeout(app, 0.5f);
    CFTypeRef win_ref = NULL;
    AXError err = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &win_ref);
    if (err != kAXErrorSuccess || win_ref == NULL || CFGetTypeID(win_ref) != AXUIElementGetTypeID()) {
        if (win_ref != NULL) { CFRelease(win_ref); win_ref = NULL; }
        err = AXUIElementCopyAttributeValue(app, kAXMainWindowAttribute, &win_ref);
        if (err != kAXErrorSuccess || win_ref == NULL || CFGetTypeID(win_ref) != AXUIElementGetTypeID()) {
            if (win_ref != NULL) CFRelease(win_ref);
            CFRelease(app);
            return -4;
        }
    }
    *out_app = app;
    *out_win = (AXUIElementRef)win_ref;
    return 0;
}

static void bc_set_front_window_bg(pid_t target_pid, bc_screens_snap_t snap, double fx, double fy, double fw, double fh, int move_display) {
    @autoreleasepool {
        AXUIElementRef app = NULL;
        AXUIElementRef win = NULL;
        int rc = bc_copy_target_app_and_window_pid(target_pid, &app, &win);
        if (rc != 0 || snap.count == 0) {
            if (win != NULL) CFRelease(win);
            if (app != NULL) CFRelease(app);
            return;
        }
        AXUIElementSetMessagingTimeout(win, 0.5f);

        CFTypeRef pos_val = NULL;
        CFTypeRef size_val = NULL;
        CGPoint cur_pt = CGPointZero;
        CGSize cur_sz = CGSizeZero;
        if (AXUIElementCopyAttributeValue(win, kAXPositionAttribute, &pos_val) == kAXErrorSuccess && pos_val != NULL) {
            AXValueGetValue((AXValueRef)pos_val, kAXValueTypeCGPoint, &cur_pt);
            CFRelease(pos_val);
        }
        if (AXUIElementCopyAttributeValue(win, kAXSizeAttribute, &size_val) == kAXErrorSuccess && size_val != NULL) {
            AXValueGetValue((AXValueRef)size_val, kAXValueTypeCGSize, &cur_sz);
            CFRelease(size_val);
        }

        CGFloat cx = cur_pt.x + cur_sz.width * 0.5;
        CGFloat cy = cur_pt.y + cur_sz.height * 0.5;
        NSUInteger cur_idx = 0;
        for (NSUInteger i = 0; i < snap.count; i++) {
            NSRect vf = snap.visible[i];
            double sx = vf.origin.x;
            double sy = snap.primary_h - (vf.origin.y + vf.size.height);
            if (cx >= sx && cx <= sx + vf.size.width && cy >= sy && cy <= sy + vf.size.height) {
                cur_idx = i;
                break;
            }
        }

        NSUInteger target_idx = cur_idx;
        if (move_display != 0 && snap.count > 1) {
            if (move_display > 0) {
                target_idx = (cur_idx + 1) % snap.count;
            } else {
                target_idx = (cur_idx + snap.count - 1) % snap.count;
            }
        }

        NSRect vf = snap.visible[target_idx];
        double sx = vf.origin.x;
        double sy = snap.primary_h - (vf.origin.y + vf.size.height);
        double sw = vf.size.width;
        double sh = vf.size.height;

        CGPoint np = CGPointMake(floor(sx + fx * sw), floor(sy + fy * sh));
        CGSize ns = CGSizeMake(floor(fw * sw), floor(fh * sh));
        if (move_display != 0) {
            double w = cur_sz.width > 100.0 ? fmin(cur_sz.width, sw) : sw * 0.7;
            double h = cur_sz.height > 100.0 ? fmin(cur_sz.height, sh) : sh * 0.8;
            np = CGPointMake(floor(sx + (sw - w) * 0.5), floor(sy + (sh - h) * 0.5));
            ns = CGSizeMake(floor(w), floor(h));
        }

        int restore_enhanced = 0;
        CFTypeRef enhanced = NULL;
        if (AXUIElementCopyAttributeValue(app, CFSTR("AXEnhancedUserInterface"), &enhanced) == kAXErrorSuccess && enhanced != NULL) {
            if (enhanced == kCFBooleanTrue) {
                if (AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse) == kAXErrorSuccess) {
                    restore_enhanced = 1;
                }
            }
            CFRelease(enhanced);
        }

        AXValueRef p_ref = AXValueCreate(kAXValueTypeCGPoint, &np);
        AXValueRef s_ref = AXValueCreate(kAXValueTypeCGSize, &ns);
        if (p_ref != NULL && s_ref != NULL) {
            AXUIElementSetAttributeValue(win, kAXPositionAttribute, p_ref);
            AXUIElementSetAttributeValue(win, kAXSizeAttribute, s_ref);
            AXUIElementSetAttributeValue(win, kAXPositionAttribute, p_ref);
        }
        if (restore_enhanced) {
            AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        }
        if (p_ref != NULL) CFRelease(p_ref);
        if (s_ref != NULL) CFRelease(s_ref);
        CFRelease(win);
        CFRelease(app);
    }
}

static int bc_set_front_window(double fx, double fy, double fw, double fh, int move_display) {
    @autoreleasepool {
        if (!AXIsProcessTrusted()) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            return -1;
        }
        pid_t target_pid = g_prev_pid;
        if (target_pid <= 0 || target_pid == getpid()) {
            return -2;
        }
        NSArray<NSScreen *> *screens = [NSScreen screens];
        if (screens.count == 0) {
            return -5;
        }
        bc_screens_snap_t snap;
        memset(&snap, 0, sizeof(snap));
        snap.primary_h = screens[0].frame.size.height;
        snap.count = screens.count < 16 ? screens.count : 16;
        for (NSUInteger i = 0; i < snap.count; i++) {
            snap.visible[i] = screens[i].visibleFrame;
        }
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            bc_set_front_window_bg(target_pid, snap, fx, fy, fw, fh, move_display);
        });
        return 0;
    }
}

static int bc_close_captured_window_and_mission_control(void) {
    @autoreleasepool {
        if (!AXIsProcessTrusted()) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            return -1;
        }
        pid_t target_pid = g_prev_pid;
        if (target_pid <= 0 || target_pid == getpid()) {
            return -2;
        }
        g_launch_gen++;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                AXUIElementRef app = NULL;
                AXUIElementRef win = NULL;
                int rc = bc_copy_target_app_and_window_pid(target_pid, &app, &win);
                if (rc != 0) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                    return;
                }
                AXUIElementSetMessagingTimeout(win, 0.5f);
                CFTypeRef close_btn = NULL;
                AXError err = AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute, &close_btn);
                int closed = 0;
                if (err == kAXErrorSuccess && close_btn != NULL && CFGetTypeID(close_btn) == AXUIElementGetTypeID()) {
                    AXUIElementSetMessagingTimeout((AXUIElementRef)close_btn, 0.5f);
                    if (AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess) {
                        closed = 1;
                    }
                }
                if (close_btn != NULL) CFRelease(close_btn);
                CFRelease(win);
                CFRelease(app);
                if (closed) {
                    NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"];
                    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
                } else {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        bc_hide_app_if_panel_hidden();
                    });
                }
            }
        });
        return 0;
    }
}

int32_t bc_ui_run_window_cmd(const uint8_t *cmd_ptr, size_t cmd_len) {
    if (cmd_ptr == NULL || cmd_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *cmd = [[NSString alloc] initWithBytes:cmd_ptr length:cmd_len encoding:NSUTF8StringEncoding];
        if (cmd == nil) return -2;
        if ([cmd isEqualToString:@"left half"]) return bc_set_front_window(0.0, 0.0, 0.5, 1.0, 0);
        if ([cmd isEqualToString:@"right half"]) return bc_set_front_window(0.5, 0.0, 0.5, 1.0, 0);
        if ([cmd isEqualToString:@"top half"]) return bc_set_front_window(0.0, 0.0, 1.0, 0.5, 0);
        if ([cmd isEqualToString:@"bottom half"]) return bc_set_front_window(0.0, 0.5, 1.0, 0.5, 0);
        if ([cmd isEqualToString:@"top left"]) return bc_set_front_window(0.0, 0.0, 0.5, 0.5, 0);
        if ([cmd isEqualToString:@"top right"]) return bc_set_front_window(0.5, 0.0, 0.5, 0.5, 0);
        if ([cmd isEqualToString:@"bottom left"]) return bc_set_front_window(0.0, 0.5, 0.5, 0.5, 0);
        if ([cmd isEqualToString:@"bottom right"]) return bc_set_front_window(0.5, 0.5, 0.5, 0.5, 0);
        if ([cmd isEqualToString:@"left third"]) return bc_set_front_window(0.0, 0.0, 1.0 / 3.0, 1.0, 0);
        if ([cmd isEqualToString:@"center third"]) return bc_set_front_window(1.0 / 3.0, 0.0, 1.0 / 3.0, 1.0, 0);
        if ([cmd isEqualToString:@"right third"]) return bc_set_front_window(2.0 / 3.0, 0.0, 1.0 / 3.0, 1.0, 0);
        if ([cmd isEqualToString:@"center two thirds"]) return bc_set_front_window(1.0 / 6.0, 0.0, 2.0 / 3.0, 1.0, 0);
        if ([cmd isEqualToString:@"maximize"]) return bc_set_front_window(0.0, 0.0, 1.0, 1.0, 0);
        if ([cmd isEqualToString:@"center"]) return bc_set_front_window(0.15, 0.10, 0.70, 0.80, 0);
        if ([cmd isEqualToString:@"move to display"]) return bc_set_front_window(0.0, 0.0, 1.0, 1.0, 1);
        if ([cmd isEqualToString:@"move to previous display"]) return bc_set_front_window(0.0, 0.0, 1.0, 1.0, -1);
        if ([cmd isEqualToString:@"close window mission control"]) {
            return bc_close_captured_window_and_mission_control();
        }
        if ([cmd isEqualToString:@"kill process cpu"]) {
            g_launch_gen++;
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool {
                    NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"];
                    NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                    cfg.activates = YES;
                    [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg completionHandler:nil];
                }
            });
            return 0;
        }
    }
    return -10;
}

static const char *BC_SKIP_DIRS[] = {
    "Library", "node_modules", "target", "dist", "build", "Pods",
    "DerivedData", "vendor", "venv", "__pycache__", "Applications",
    "Caches", "Cache", NULL
};

static const char *BC_PKG_EXTS[] = {
    ".app", ".framework", ".bundle", ".plugin", ".kext", ".xcodeproj",
    ".xcworkspace", ".xcassets", ".playground", ".photoslibrary",
    ".musiclibrary", ".tvlibrary", ".lproj", ".noindex", ".pkg", ".rtfd",
    ".pages", ".numbers", ".key", ".appex", ".xpc", NULL
};

static int bc_is_skip_dir_ex(const char *name, const char *const *extra_skips, int n_extra_skips) {
    for (int i = 0; BC_SKIP_DIRS[i] != NULL; i++) {
        if (strcmp(name, BC_SKIP_DIRS[i]) == 0) return 1;
    }
    for (int i = 0; i < n_extra_skips; i++) {
        if (strcmp(name, extra_skips[i]) == 0) return 1;
    }
    return 0;
}

static int bc_split_lines_inplace(char *buf, const char **out, int max_out) {
    int n = 0;
    char *p = buf;
    while (*p != '\0' && n < max_out) {
        char *nl = strchr(p, '\n');
        if (nl != NULL) *nl = '\0';
        if (*p != '\0') {
            out[n++] = p;
        }
        if (nl == NULL) break;
        p = nl + 1;
    }
    return n;
}

static int bc_is_media_library(const char *name, size_t len) {
    static const char *LIBS[] = { ".photoslibrary", ".musiclibrary", ".tvlibrary", NULL };
    for (int i = 0; LIBS[i] != NULL; i++) {
        size_t elen = strlen(LIBS[i]);
        if (len > elen && strcasecmp(name + len - elen, LIBS[i]) == 0) return 1;
    }
    return 0;
}

static int bc_is_pkg_dir(const char *name, size_t len) {
    for (int i = 0; BC_PKG_EXTS[i] != NULL; i++) {
        size_t elen = strlen(BC_PKG_EXTS[i]);
        if (len > elen && strcasecmp(name + len - elen, BC_PKG_EXTS[i]) == 0) return 1;
    }
    return 0;
}

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} bc_blob_t;

static int bc_blob_reserve(bc_blob_t *b, size_t extra) {
    if (b->len + extra <= b->cap) return 0;
    size_t ncap = b->cap == 0 ? 65536 : b->cap * 2;
    while (ncap < b->len + extra) ncap *= 2;
    uint8_t *nd = (uint8_t *)realloc(b->data, ncap);
    if (nd == NULL) return -1;
    b->data = nd;
    b->cap = ncap;
    return 0;
}

static int bc_blob_push_rec(bc_blob_t *b, uint32_t parent, uint8_t depth, uint8_t is_dir, uint64_t mtime, const char *name, uint16_t nlen) {
    if (bc_blob_reserve(b, 16 + (size_t)nlen) != 0) return -1;
    uint8_t *p = b->data + b->len;
    memcpy(p, &parent, 4);
    p[4] = depth;
    p[5] = is_dir;
    memcpy(p + 6, &nlen, 2);
    memcpy(p + 8, &mtime, 8);
    if (nlen > 0) memcpy(p + 16, name, nlen);
    b->len += 16 + (size_t)nlen;
    return 0;
}

typedef struct {
    uint32_t idx;
    int root_fd;
    char *rel;
    uint8_t depth;
    uint8_t max_depth;
    uint8_t stat_depth;
} bc_bfs_item_t;

static void bc_write_files_cache_bg(const char *home, size_t hlen, uint64_t walk_sig, const uint8_t *blob, size_t blob_len) {
    if (home == NULL || hlen == 0 || blob == NULL || blob_len < 4) return;
    char d1[4096], d2[4096], d3[4096], final_p[4096], tmp_p[4096];
    if (snprintf(d1, sizeof(d1), "%.*s/.local", (int)hlen, home) >= (int)sizeof(d1)) return;
    if (snprintf(d2, sizeof(d2), "%.*s/.local/state", (int)hlen, home) >= (int)sizeof(d2)) return;
    if (snprintf(d3, sizeof(d3), "%.*s/.local/state/bloodcast", (int)hlen, home) >= (int)sizeof(d3)) return;
    if (snprintf(final_p, sizeof(final_p), "%s/files.bin", d3) >= (int)sizeof(final_p)) return;
    mkdir(d1, 0700);
    mkdir(d2, 0700);
    mkdir(d3, 0700);
    chmod(d3, 0700);

    int fd = -1;
    pid_t pid = getpid();
    for (int attempt = 0; attempt < 16; attempt++) {
        if (snprintf(tmp_p, sizeof(tmp_p), "%s/files.bin.tmp.%d.%d", d3, (int)pid, attempt) >= (int)sizeof(tmp_p)) return;
        fd = open(tmp_p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
        if (fd >= 0) break;
    }
    if (fd < 0) return;

    uint8_t hdr[16] = { 'B', 'C', 'F', 'I', 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
    memcpy(hdr + 8, &walk_sig, 8);
    int ok = 1;
    ssize_t w0 = write(fd, hdr, 16);
    if (w0 != 16) ok = 0;
    size_t off = 0;
    while (ok && off < blob_len) {
        ssize_t w = write(fd, blob + off, blob_len - off);
        if (w <= 0) { ok = 0; break; }
        off += (size_t)w;
    }
    if (ok && fsync(fd) != 0) ok = 0;
    if (close(fd) != 0) ok = 0;
    if (!ok || rename(tmp_p, final_p) != 0) {
        unlink(tmp_p);
    }
}

static void bc_run_file_walk(const char *home) {
    if (home == NULL || home[0] == '\0') return;

    int use_defaults = 1;
    uint64_t walk_sig = 0;
    char folders_copy[8192];
    char skips_copy[4096];
    pthread_mutex_lock(&g_files_mu);
    use_defaults = g_walk_use_defaults;
    walk_sig = g_walk_sig;
    memcpy(folders_copy, g_walk_folders_buf, sizeof(folders_copy));
    memcpy(skips_copy, g_walk_skips_buf, sizeof(skips_copy));
    pthread_mutex_unlock(&g_files_mu);

    const char *extra_folders[32];
    const char *extra_skips[64];
    int n_extra_folders = bc_split_lines_inplace(folders_copy, extra_folders, 32);
    int n_extra_skips = bc_split_lines_inplace(skips_copy, extra_skips, 64);

    bc_blob_t blob = { NULL, 0, 0 };
    if (bc_blob_reserve(&blob, 262144) != 0) return;
    uint32_t count = 0;
    blob.len = 4;

    size_t q_cap = 4096, q_head = 0, q_tail = 0;
    bc_bfs_item_t *q = (bc_bfs_item_t *)malloc(q_cap * sizeof(bc_bfs_item_t));
    if (q == NULL) {
        free(blob.data);
        return;
    }

    struct { const char *sub; uint8_t max_d; uint8_t stat_d; } roots[] = {
        { "Desktop", 6, 3 },
        { "Downloads", 6, 3 },
        { "Documents", 6, 2 },
        { "Pictures", 5, 2 },
        { "Movies", 5, 2 },
        { "Music", 5, 2 },
        { "Projects", 5, 2 },
        { "Developer", 5, 2 },
        { "code", 4, 0 },
        { "Library/Mobile Documents/com~apple~CloudDocs", 5, 1 },
        { NULL, 0, 0 }
    };

    int root_fds[64];
    int n_root_fds = 0;
    struct { dev_t dev; ino_t ino; } root_ids[64];
    int n_root_ids = 0;
    const uint32_t MAX_ENTRIES = 100000;

    size_t home_len_s = strlen(home);
    while (home_len_s > 1 && home[home_len_s - 1] == '/') {
        home_len_s--;
    }

    int home_fd = -1;
    if (use_defaults) {
        home_fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (home_fd < 0) {
            free(q);
            free(blob.data);
            return;
        }
        root_fds[n_root_fds++] = home_fd;
        struct stat hst;
        if (fstat(home_fd, &hst) == 0 && n_root_ids < 64) {
            root_ids[n_root_ids].dev = hst.st_dev;
            root_ids[n_root_ids].ino = hst.st_ino;
            n_root_ids++;
        }
        if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, home, (uint16_t)home_len_s) != 0) {
            close(home_fd);
            free(q);
            free(blob.data);
            return;
        }
        count = 1;
        char *home_rel = strdup("");
        if (home_rel != NULL) {
            q[q_tail++] = (bc_bfs_item_t){ 0u, home_fd, home_rel, 0, 1, 0 };
        }

        for (int r = 0; roots[r].sub != NULL && count < MAX_ENTRIES && n_root_fds < 64; r++) {
            int is_direct_child = (strchr(roots[r].sub, '/') == NULL);
            if (is_direct_child && bc_is_skip_dir_ex(roots[r].sub, extra_skips, n_extra_skips)) continue;
            char full[4096];
            int n = snprintf(full, sizeof(full), "%.*s/%s", (int)home_len_s, home, roots[r].sub);
            if (n <= 0 || (size_t)n >= sizeof(full)) continue;
            int rfd = openat(home_fd, roots[r].sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
            if (rfd < 0) continue;
            struct stat rst;
            if (fstat(rfd, &rst) == 0) {
                int dup_id = 0;
                for (int ri = 0; ri < n_root_ids; ri++) {
                    if (root_ids[ri].dev == rst.st_dev && root_ids[ri].ino == rst.st_ino) { dup_id = 1; break; }
                }
                if (dup_id) { close(rfd); continue; }
                if (n_root_ids < 64) {
                    root_ids[n_root_ids].dev = rst.st_dev;
                    root_ids[n_root_ids].ino = rst.st_ino;
                    n_root_ids++;
                }
            }
            root_fds[n_root_fds++] = rfd;

            uint32_t root_idx = count;
            if (is_direct_child) {
                if (bc_blob_push_rec(&blob, 0u, 1, 1, 0, roots[r].sub, (uint16_t)strlen(roots[r].sub)) != 0) break;
            } else {
                if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, full, (uint16_t)n) != 0) break;
            }
            count++;
            if (q_tail == q_cap) {
                size_t ncap = q_cap * 2;
                bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
                if (nq == NULL) break;
                q = nq;
                q_cap = ncap;
            }
            char *rrel = strdup("");
            if (rrel == NULL) break;
            q[q_tail++] = (bc_bfs_item_t){ root_idx, rfd, rrel, is_direct_child ? 1 : 0, roots[r].max_d, roots[r].stat_d };
        }
    }

    int extra_roots_added = 0;
    for (int ef = 0; ef < n_extra_folders && count < MAX_ENTRIES && n_root_fds < 64; ef++) {
        const char *spec = extra_folders[ef];
        char full[4096];
        int n = 0;
        if (spec[0] == '~' && spec[1] == '\0') {
            n = snprintf(full, sizeof(full), "%.*s", (int)home_len_s, home);
        } else if (spec[0] == '~' && spec[1] == '/') {
            n = snprintf(full, sizeof(full), "%.*s/%s", (int)home_len_s, home, spec + 2);
        } else if (spec[0] == '/') {
            n = snprintf(full, sizeof(full), "%s", spec);
        } else {
            continue;
        }
        if (n <= 0 || (size_t)n >= sizeof(full)) continue;
        while (n > 1 && full[n - 1] == '/') full[--n] = '\0';

        int direct_under_home = 0;
        const char *sub_name = NULL;
        if (use_defaults && home_fd >= 0 && (size_t)n > home_len_s + 1 &&
            strncmp(full, home, home_len_s) == 0 && full[home_len_s] == '/' &&
            strchr(full + home_len_s + 1, '/') == NULL) {
            direct_under_home = 1;
            sub_name = full + home_len_s + 1;
        }

        int rfd = direct_under_home
            ? openat(home_fd, sub_name, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            : open(full, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        if (rfd < 0) continue;
        struct stat rst;
        if (fstat(rfd, &rst) == 0) {
            int dup_id = 0;
            for (int ri = 0; ri < n_root_ids; ri++) {
                if (root_ids[ri].dev == rst.st_dev && root_ids[ri].ino == rst.st_ino) { dup_id = 1; break; }
            }
            if (dup_id) { close(rfd); continue; }
            if (n_root_ids < 64) {
                root_ids[n_root_ids].dev = rst.st_dev;
                root_ids[n_root_ids].ino = rst.st_ino;
                n_root_ids++;
            }
        }
        root_fds[n_root_fds++] = rfd;
        extra_roots_added = 1;

        uint32_t root_idx = count;
        if (direct_under_home) {
            if (bc_blob_push_rec(&blob, 0u, 1, 1, 0, sub_name, (uint16_t)strlen(sub_name)) != 0) break;
        } else {
            if (bc_blob_push_rec(&blob, 0xFFFFFFFFu, 0, 1, 0, full, (uint16_t)n) != 0) break;
        }
        count++;
        if (q_tail == q_cap) {
            size_t ncap = q_cap * 2;
            bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
            if (nq == NULL) break;
            q = nq;
            q_cap = ncap;
        }
        char *rrel = strdup("");
        if (rrel == NULL) break;
        q[q_tail++] = (bc_bfs_item_t){ root_idx, rfd, rrel, direct_under_home ? 1 : 0, 5, 2 };
    }

    while (q_head < q_tail && count < MAX_ENTRIES && !atomic_load(&g_should_stop)) {
        bc_bfs_item_t cur = q[q_head++];
        int dfd = cur.rel[0] == '\0'
            ? fcntl(cur.root_fd, F_DUPFD_CLOEXEC, 0)
            : openat(cur.root_fd, cur.rel, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (dfd < 0) {
            free(cur.rel);
            continue;
        }
        DIR *dir = fdopendir(dfd);
        if (dir == NULL) {
            close(dfd);
            free(cur.rel);
            continue;
        }
        struct dirent *de;
        while ((de = readdir(dir)) != NULL && count < MAX_ENTRIES && !atomic_load(&g_should_stop)) {
            const char *nm = de->d_name;
            size_t nlen = de->d_namlen;
            if (nlen == 0 || nm[0] == '.' || nlen > 1024) continue;
            if (cur.depth == 0 && cur.max_depth == 1) {
                if (strcmp(nm, "Desktop") == 0 || strcmp(nm, "Downloads") == 0 ||
                    strcmp(nm, "Documents") == 0 || strcmp(nm, "Pictures") == 0 ||
                    strcmp(nm, "Movies") == 0 || strcmp(nm, "Music") == 0 ||
                    strcmp(nm, "Projects") == 0 || strcmp(nm, "Developer") == 0 ||
                    strcmp(nm, "code") == 0 || strcmp(nm, "Library") == 0 ||
                    strcmp(nm, "Applications") == 0) {
                    continue;
                }
            }
            int has_ctrl = 0;
            for (size_t ci = 0; ci < nlen; ci++) {
                uint8_t c = (uint8_t)nm[ci];
                if (c < 32 || c == 127) { has_ctrl = 1; break; }
            }
            if (has_ctrl) continue;

            uint8_t is_dir = 0;
            uint64_t mtime = 0;
            int have_st = 0;
            struct stat st;
            if (de->d_type == DT_DIR) {
                is_dir = 1;
            } else if (de->d_type == DT_UNKNOWN) {
                if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                    have_st = 1;
                    is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                    if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
                }
            }
            if (is_dir && bc_is_skip_dir_ex(nm, extra_skips, n_extra_skips)) continue;
            if (is_dir && extra_roots_added) {
                if (!have_st && fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                    have_st = 1;
                    if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
                }
                if (have_st) {
                    int is_other_root = 0;
                    for (int ri = 0; ri < n_root_ids; ri++) {
                        if (root_ids[ri].dev == st.st_dev && root_ids[ri].ino == st.st_ino) {
                            is_other_root = 1;
                            break;
                        }
                    }
                    if (is_other_root) continue;
                }
            }

            int is_pkg = (is_dir && bc_is_pkg_dir(nm, nlen));
            if (mtime == 0 && cur.depth < cur.stat_depth && !bc_is_media_library(nm, nlen)) {
                struct stat st;
                if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0 && st.st_mtime > 0) {
                    mtime = (uint64_t)st.st_mtime;
                }
            }
            if (bc_is_media_library(nm, nlen)) {
                mtime = 0;
            }

            uint8_t stored_dir = (is_dir && !is_pkg) ? 1 : 0;
            uint32_t entry_idx = count;
            if (bc_blob_push_rec(&blob, cur.idx, (uint8_t)(cur.depth + 1), stored_dir, mtime, nm, (uint16_t)nlen) != 0) {
                break;
            }
            count++;

            if (stored_dir && (uint8_t)(cur.depth + 1) < cur.max_depth) {
                size_t rlen = strlen(cur.rel);
                size_t next_len = rlen == 0 ? nlen : rlen + 1 + nlen;
                if (next_len < 3800) {
                    char *nrel = (char *)malloc(next_len + 1);
                    if (nrel != NULL) {
                        if (rlen == 0) {
                            memcpy(nrel, nm, nlen + 1);
                        } else {
                            memcpy(nrel, cur.rel, rlen);
                            nrel[rlen] = '/';
                            memcpy(nrel + rlen + 1, nm, nlen + 1);
                        }
                        if (q_tail == q_cap) {
                            size_t ncap = q_cap * 2;
                            bc_bfs_item_t *nq = (bc_bfs_item_t *)realloc(q, ncap * sizeof(bc_bfs_item_t));
                            if (nq == NULL) {
                                free(nrel);
                                break;
                            }
                            q = nq;
                            q_cap = ncap;
                        }
                        q[q_tail++] = (bc_bfs_item_t){ entry_idx, cur.root_fd, nrel, (uint8_t)(cur.depth + 1), cur.max_depth, cur.stat_depth };
                    }
                }
            }
        }
        closedir(dir);
        free(cur.rel);
    }

    while (q_head < q_tail) {
        free(q[q_head++].rel);
    }
    free(q);
    for (int i = 0; i < n_root_fds; i++) {
        close(root_fds[i]);
    }

    if (atomic_load(&g_should_stop)) {
        free(blob.data);
        return;
    }
    memcpy(blob.data, &count, 4);
    bc_write_files_cache_bg(home, home_len_s, walk_sig, blob.data, blob.len);

    int published = 0;
    pthread_mutex_lock(&g_files_mu);
    if (!atomic_load(&g_should_stop)) {
        free(g_files_blob);
        g_files_blob = blob.data;
        g_files_blob_len = blob.len;
        published = 1;
    }
    pthread_mutex_unlock(&g_files_mu);

    if (!published) {
        free(blob.data);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&g_should_stop)) {
            g_files_ready_flag = 1;
            bc_wake_if_deferred_ready();
        }
    });
}

void bc_ui_files_start(const uint8_t *home_ptr, size_t home_len) {
    if (home_ptr == NULL || home_len == 0 || home_len >= sizeof(g_files_home) || atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    memcpy(g_files_home, home_ptr, home_len);
    g_files_home[home_len] = '\0';
    if (g_files_scanning) {
        g_files_rescan_queued = 1;
        pthread_mutex_unlock(&g_files_mu);
        return;
    }
    g_files_scanning = 1;
    g_files_rescan_queued = 0;
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            if (atomic_load(&g_should_stop)) {
                pthread_mutex_lock(&g_files_mu);
                g_files_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            char local_home[4096];
            pthread_mutex_lock(&g_files_mu);
            memcpy(local_home, g_files_home, sizeof(local_home));
            g_files_rescan_queued = 0;
            pthread_mutex_unlock(&g_files_mu);

            bc_run_file_walk(local_home);

            pthread_mutex_lock(&g_files_mu);
            if (!g_files_rescan_queued || atomic_load(&g_should_stop)) {
                g_files_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            pthread_mutex_unlock(&g_files_mu);
        }
    });
}

uint64_t bc_ui_files_len(void) {
    pthread_mutex_lock(&g_files_mu);
    uint64_t len = (uint64_t)g_files_blob_len;
    pthread_mutex_unlock(&g_files_mu);
    return len;
}

uint64_t bc_ui_files_copy(uint8_t *buf_ptr, size_t buf_cap) {
    if (buf_ptr == NULL || buf_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_files_mu);
    uint64_t copied = 0;
    if (g_files_blob != NULL && g_files_blob_len > 0 && buf_cap >= g_files_blob_len) {
        memcpy(buf_ptr, g_files_blob, g_files_blob_len);
        copied = (uint64_t)g_files_blob_len;
        free(g_files_blob);
        g_files_blob = NULL;
        g_files_blob_len = 0;
    }
    pthread_mutex_unlock(&g_files_mu);
    return copied;
}

static int bc_buf_push_rec(uint8_t *buf, size_t *pos, size_t cap, uint32_t parent, uint8_t depth, uint8_t is_dir, uint64_t mtime, const char *name, uint16_t nlen) {
    if (*pos + 16 + (size_t)nlen > cap) return -1;
    uint8_t *p = buf + *pos;
    memcpy(p, &parent, 4);
    p[4] = depth;
    p[5] = is_dir;
    memcpy(p + 6, &nlen, 2);
    memcpy(p + 8, &mtime, 8);
    if (nlen > 0) memcpy(p + 16, name, nlen);
    *pos += 16 + (size_t)nlen;
    return 0;
}

static uint64_t bc_scan_recent_dirs(const char *home_ptr, size_t home_len, uint8_t *buf_ptr, size_t buf_cap) {
    if (home_ptr == NULL || home_len == 0 || home_len >= 4000 || buf_ptr == NULL || buf_cap < 128) {
        return 0;
    }
    char home[4096];
    memcpy(home, home_ptr, home_len);
    home[home_len] = '\0';
    size_t hlen = home_len;
    while (hlen > 1 && home[hlen - 1] == '/') {
        hlen--;
    }
    home[hlen] = '\0';

    int home_fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (home_fd < 0) {
        return 0;
    }

    size_t pos = 4;
    uint32_t count = 0;
    if (bc_buf_push_rec(buf_ptr, &pos, buf_cap, 0xFFFFFFFFu, 0, 1, 0, home, (uint16_t)hlen) != 0) {
        close(home_fd);
        return 0;
    }
    count = 1;

    char skips_copy[4096];
    pthread_mutex_lock(&g_files_mu);
    memcpy(skips_copy, g_walk_skips_buf, sizeof(skips_copy));
    pthread_mutex_unlock(&g_files_mu);
    const char *extra_skips[64];
    int n_extra_skips = bc_split_lines_inplace(skips_copy, extra_skips, 64);

    static const char *SUBS[] = { "Downloads", "Desktop", NULL };
    const uint32_t MAX_PER_DIR = 900;
    for (int s = 0; SUBS[s] != NULL && !atomic_load(&g_should_stop); s++) {
        if (bc_is_skip_dir_ex(SUBS[s], extra_skips, n_extra_skips)) continue;
        size_t dir_cap = (s == 0) ? (buf_cap / 2) : buf_cap;
        int dfd = openat(home_fd, SUBS[s], O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (dfd < 0) continue;
        DIR *dir = fdopendir(dfd);
        if (dir == NULL) {
            close(dfd);
            continue;
        }
        uint32_t sub_idx = count;
        if (bc_buf_push_rec(buf_ptr, &pos, dir_cap, 0u, 1, 1, 0, SUBS[s], (uint16_t)strlen(SUBS[s])) != 0) {
            closedir(dir);
            continue;
        }
        count++;
        uint32_t dir_added = 0;
        struct dirent *de;
        while ((de = readdir(dir)) != NULL && dir_added < MAX_PER_DIR && !atomic_load(&g_should_stop)) {
            const char *nm = de->d_name;
            size_t nlen = de->d_namlen;
            if (nlen == 0 || nm[0] == '.' || nlen > 1024) continue;
            int has_ctrl = 0;
            for (size_t ci = 0; ci < nlen; ci++) {
                uint8_t c = (uint8_t)nm[ci];
                if (c < 32 || c == 127) { has_ctrl = 1; break; }
            }
            if (has_ctrl) continue;
            uint8_t is_dir = 0;
            uint64_t mtime = 0;
            struct stat st;
            if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
            } else if (de->d_type == DT_DIR) {
                is_dir = 1;
            }
            if (is_dir && bc_is_skip_dir_ex(nm, extra_skips, n_extra_skips)) continue;
            int is_pkg = (is_dir && bc_is_pkg_dir(nm, nlen));
            if (bc_is_media_library(nm, nlen)) mtime = 0;
            uint8_t stored_dir = (is_dir && !is_pkg) ? 1 : 0;
            if (bc_buf_push_rec(buf_ptr, &pos, dir_cap, sub_idx, 2, stored_dir, mtime, nm, (uint16_t)nlen) != 0) {
                break;
            }
            count++;
            dir_added++;
        }
        closedir(dir);
    }
    close(home_fd);
    if (atomic_load(&g_should_stop)) {
        return 0;
    }
    memcpy(buf_ptr, &count, 4);
    return (uint64_t)pos;
}

static void bc_run_recent_snap(const char *home) {
    const size_t CAP = 262144;
    uint8_t *buf = (uint8_t *)malloc(CAP);
    if (buf == NULL) {
        return;
    }
    uint64_t got = bc_scan_recent_dirs(home, strlen(home), buf, CAP);
    if (got < 4 || atomic_load(&g_should_stop)) {
        free(buf);
        return;
    }
    int published = 0;
    pthread_mutex_lock(&g_files_mu);
    if (!atomic_load(&g_should_stop)) {
        free(g_recent_blob);
        g_recent_blob = buf;
        g_recent_blob_len = (size_t)got;
        published = 1;
    }
    pthread_mutex_unlock(&g_files_mu);
    if (!published) {
        free(buf);
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!atomic_load(&g_should_stop)) {
            g_recent_ready_flag = 1;
            bc_wake_if_deferred_ready();
        }
    });
}

void bc_ui_recent_start(const uint8_t *home_ptr, size_t home_len) {
    if (home_ptr == NULL || home_len == 0 || home_len >= sizeof(g_recent_home) || atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    memcpy(g_recent_home, home_ptr, home_len);
    g_recent_home[home_len] = '\0';
    if (g_recent_scanning) {
        g_recent_rescan_queued = 1;
        pthread_mutex_unlock(&g_files_mu);
        return;
    }
    g_recent_scanning = 1;
    g_recent_rescan_queued = 0;
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        for (;;) {
            if (atomic_load(&g_should_stop)) {
                pthread_mutex_lock(&g_files_mu);
                g_recent_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            char local_home[4096];
            pthread_mutex_lock(&g_files_mu);
            memcpy(local_home, g_recent_home, sizeof(local_home));
            g_recent_rescan_queued = 0;
            pthread_mutex_unlock(&g_files_mu);

            bc_run_recent_snap(local_home);

            pthread_mutex_lock(&g_files_mu);
            if (!g_recent_rescan_queued || atomic_load(&g_should_stop)) {
                g_recent_scanning = 0;
                pthread_mutex_unlock(&g_files_mu);
                break;
            }
            pthread_mutex_unlock(&g_files_mu);
        }
    });
}

uint64_t bc_ui_recent_copy(uint8_t *buf_ptr, size_t buf_cap) {
    if (buf_ptr == NULL || buf_cap == 0) {
        return 0;
    }
    pthread_mutex_lock(&g_files_mu);
    uint64_t copied = 0;
    if (g_recent_blob != NULL && g_recent_blob_len > 0 && buf_cap >= g_recent_blob_len) {
        memcpy(buf_ptr, g_recent_blob, g_recent_blob_len);
        copied = (uint64_t)g_recent_blob_len;
        free(g_recent_blob);
        g_recent_blob = NULL;
        g_recent_blob_len = 0;
    }
    pthread_mutex_unlock(&g_files_mu);
    return copied;
}

static uint64_t bc_fnv1a_mix(uint64_t h, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    for (size_t i = 0; i < len; i++) {
        h = (h ^ (uint64_t)p[i]) * 1099511628211ULL;
    }
    return h;
}

static uint64_t bc_stat_stamp(const char *path) {
    if (path == NULL || path[0] == '\0') {
        return 0;
    }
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
    uint64_t h = bc_fnv1a_mix(14695981039346656037ULL, vals, sizeof(vals));
    return h == 0 ? 1ULL : h;
}

static void bc_mkdir_p_parent(const char *path) {
    char dir[4096];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(dir)) return;
    memcpy(dir, path, len + 1);
    char *slash = strrchr(dir, '/');
    if (slash == NULL || slash == dir) return;
    *slash = '\0';
    for (char *p = dir + 1; *p != '\0'; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(dir, 0755);
            *p = '/';
        }
    }
    mkdir(dir, 0700);
}

static int bc_parse_u64_strict(const char *s, size_t len, uint64_t *out) {
    if (len == 0 || len > 20) return -1;
    uint64_t v = 0;
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c < '0' || c > '9') return -1;
        uint64_t d = (uint64_t)(c - '0');
        if (v > (UINT64_MAX - d) / 10ULL) return -1;
        v = v * 10ULL + d;
    }
    *out = v;
    return 0;
}

typedef struct {
    const char *id;
    size_t id_len;
    uint64_t count;
    uint64_t last_ts;
} bc_frec_row_t;

static void bc_write_frecency_bg(const char *path, const char *id, size_t id_len, uint64_t now_ts) {
    bc_mkdir_p_parent(path);
    char lock_p[4096];
    if (snprintf(lock_p, sizeof(lock_p), "%s.lock", path) >= (int)sizeof(lock_p)) {
        return;
    }
    int lock_fd = open(lock_p, O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (lock_fd < 0) {
        return;
    }
    int lrc;
    do {
        lrc = flock(lock_fd, LOCK_EX);
    } while (lrc != 0 && errno == EINTR);
    if (lrc != 0) {
        close(lock_fd);
        return;
    }

    char *raw = NULL;
    size_t raw_len = 0;
    int read_ok = 1;
    int rfd = open(path, O_RDONLY | O_CLOEXEC);
    if (rfd >= 0) {
        size_t cap = 4096;
        raw = (char *)malloc(cap);
        if (raw == NULL) {
            read_ok = 0;
        } else {
            for (;;) {
                if (raw_len + 4096 > cap) {
                    if (cap >= 16 * 1024 * 1024) { read_ok = 0; break; }
                    size_t ncap = cap * 2;
                    char *nr = (char *)realloc(raw, ncap);
                    if (nr == NULL) { read_ok = 0; break; }
                    raw = nr;
                    cap = ncap;
                }
                ssize_t n = read(rfd, raw + raw_len, cap - raw_len);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    read_ok = 0;
                    break;
                }
                if (n == 0) break;
                raw_len += (size_t)n;
            }
        }
        close(rfd);
    } else if (errno != ENOENT) {
        read_ok = 0;
    }

    size_t row_cap = 64;
    size_t row_cnt = 0;
    bc_frec_row_t *rows = (bc_frec_row_t *)malloc(row_cap * sizeof(bc_frec_row_t));
    if (rows == NULL) {
        read_ok = 0;
    }

    int found = 0;
    size_t pos = 0;
    while (read_ok && pos < raw_len) {
        size_t start = pos;
        while (pos < raw_len && raw[pos] != '\n') pos++;
        size_t end = pos;
        if (pos < raw_len && raw[pos] == '\n') pos++;
        if (end > start && raw[end - 1] == '\r') end--;
        if (end == start) continue;

        const char *line = raw + start;
        size_t llen = end - start;
        const char *t1 = (const char *)memchr(line, '\t', llen);
        if (t1 == NULL) { read_ok = 0; break; }
        size_t klen = (size_t)(t1 - line);
        if (klen == 0) { read_ok = 0; break; }
        const char *rest1 = t1 + 1;
        size_t rlen1 = llen - klen - 1;
        const char *t2 = (const char *)memchr(rest1, '\t', rlen1);
        if (t2 == NULL) { read_ok = 0; break; }
        size_t clen = (size_t)(t2 - rest1);
        const char *rest2 = t2 + 1;
        size_t tlen = rlen1 - clen - 1;
        if (memchr(rest2, '\t', tlen) != NULL) { read_ok = 0; break; }

        uint64_t cnt = 0, ts = 0;
        if (bc_parse_u64_strict(rest1, clen, &cnt) != 0 || cnt == 0 ||
            bc_parse_u64_strict(rest2, tlen, &ts) != 0) {
            read_ok = 0;
            break;
        }
        for (size_t j = 0; j < row_cnt; j++) {
            if (rows[j].id_len == klen && memcmp(rows[j].id, line, klen) == 0) {
                read_ok = 0;
                break;
            }
        }
        if (!read_ok) break;
        if (klen == id_len && memcmp(line, id, klen) == 0) {
            if (cnt < 1000000ULL) cnt++;
            if (now_ts > ts) ts = now_ts;
            found = 1;
        }
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_frec_row_t *nr = (bc_frec_row_t *)realloc(rows, ncap * sizeof(bc_frec_row_t));
            if (nr == NULL) { read_ok = 0; break; }
            rows = nr;
            row_cap = ncap;
        }
        rows[row_cnt++] = (bc_frec_row_t){ line, klen, cnt, ts };
    }

    if (read_ok && !found) {
        if (row_cnt == row_cap) {
            size_t ncap = row_cap * 2;
            bc_frec_row_t *nr = (bc_frec_row_t *)realloc(rows, ncap * sizeof(bc_frec_row_t));
            if (nr == NULL) {
                read_ok = 0;
            } else {
                rows = nr;
                row_cap = ncap;
            }
        }
        if (read_ok) {
            rows[row_cnt++] = (bc_frec_row_t){ id, id_len, 1ULL, now_ts };
        }
    }

    bc_blob_t out = { NULL, 0, 0 };
    if (read_ok) {
        for (size_t i = 0; i < row_cnt; i++) {
            char tail[64];
            int tlen = snprintf(tail, sizeof(tail), "\t%llu\t%llu\n",
                                (unsigned long long)rows[i].count,
                                (unsigned long long)rows[i].last_ts);
            if (tlen <= 0 || (size_t)tlen >= sizeof(tail) ||
                bc_blob_reserve(&out, rows[i].id_len + (size_t)tlen) != 0) {
                read_ok = 0;
                break;
            }
            memcpy(out.data + out.len, rows[i].id, rows[i].id_len);
            out.len += rows[i].id_len;
            memcpy(out.data + out.len, tail, (size_t)tlen);
            out.len += (size_t)tlen;
        }
    }

    if (read_ok) {
        char tmp_p[4096];
        int wfd = -1;
        pid_t pid = getpid();
        uint64_t seq = atomic_fetch_add(&g_frec_seq, 1ULL) + 1ULL;
        for (int attempt = 0; attempt < 64; attempt++) {
            if (snprintf(tmp_p, sizeof(tmp_p), "%s.tmp.%d.%llu.%d", path, (int)pid, (unsigned long long)seq, attempt) >= (int)sizeof(tmp_p)) {
                break;
            }
            wfd = open(tmp_p, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
            if (wfd >= 0) break;
            if (errno != EEXIST) break;
        }
        if (wfd >= 0) {
            int ok = 1;
            size_t off = 0;
            while (off < out.len) {
                ssize_t w = write(wfd, out.data + off, out.len - off);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    ok = 0;
                    break;
                }
                if (w == 0) { ok = 0; break; }
                off += (size_t)w;
            }
            if (ok) {
                int src;
                do {
                    src = fsync(wfd);
                } while (src != 0 && errno == EINTR);
                if (src != 0) ok = 0;
            }
            if (close(wfd) != 0) ok = 0;
            if (!ok || rename(tmp_p, path) != 0) {
                unlink(tmp_p);
            } else {
                uint64_t stamp = bc_stat_stamp(path);
                pthread_mutex_lock(&g_apps_mu);
                g_own_frec_stamp = stamp;
                g_last_frec_stamp = stamp;
                pthread_mutex_unlock(&g_apps_mu);
            }
        }
    }

    free(out.data);
    free(rows);
    free(raw);
    do {
        lrc = flock(lock_fd, LOCK_UN);
    } while (lrc != 0 && errno == EINTR);
    close(lock_fd);
}

void bc_ui_record_frecency_async(
    const uint8_t *path_ptr,
    size_t path_len,
    const uint8_t *id_ptr,
    size_t id_len,
    uint64_t now_ts
) {
    if (path_ptr == NULL || path_len == 0 || path_len >= 3900 ||
        id_ptr == NULL || id_len == 0 || id_len >= 4000) {
        return;
    }
    for (size_t i = 0; i < path_len; i++) {
        if (path_ptr[i] == 0) return;
    }
    for (size_t i = 0; i < id_len; i++) {
        uint8_t c = id_ptr[i];
        if (c == 0 || c == '\t' || c == '\n' || c == '\r') return;
    }
    char *path_copy = (char *)malloc(path_len + 1);
    char *id_copy = (char *)malloc(id_len + 1);
    if (path_copy == NULL || id_copy == NULL) {
        free(path_copy);
        free(id_copy);
        return;
    }
    memcpy(path_copy, path_ptr, path_len);
    path_copy[path_len] = '\0';
    memcpy(id_copy, id_ptr, id_len);
    id_copy[id_len] = '\0';

    pthread_mutex_lock(&g_frec_mu);
    if (g_frec_queue == nil) {
        dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
        g_frec_queue = dispatch_queue_create("com.bloodcast.frecency", attr);
    }
    if (g_frec_group == nil) {
        g_frec_group = dispatch_group_create();
    }
    dispatch_queue_t q = g_frec_queue;
    dispatch_group_t grp = g_frec_group;
    pthread_mutex_unlock(&g_frec_mu);

    atomic_fetch_add(&g_frec_pending, 1);
    dispatch_group_async(grp, q, ^{
        bc_write_frecency_bg(path_copy, id_copy, id_len, now_ts);
        free(path_copy);
        free(id_copy);
        atomic_fetch_sub(&g_frec_pending, 1);
    });
}

uint32_t bc_ui_frecency_pending(void) {
    int v = atomic_load(&g_frec_pending);
    return v > 0 ? (uint32_t)v : 0u;
}

static void bc_run_apps_check_bg(const char *home, const char *frec_path) {
    uint64_t apps_h = 14695981039346656037ULL;
    static const char *DIRS[] = {
        "/Applications",
        "/System/Applications",
        "/System/Applications/Utilities",
        "/Applications/Utilities",
        NULL
    };
    for (int i = 0; DIRS[i] != NULL; i++) {
        uint64_t s = bc_stat_stamp(DIRS[i]);
        apps_h = bc_fnv1a_mix(apps_h, &s, sizeof(s));
    }
    if (home != NULL && home[0] != '\0') {
        char user_apps[4096];
        if (snprintf(user_apps, sizeof(user_apps), "%s/Applications", home) < (int)sizeof(user_apps)) {
            uint64_t s = bc_stat_stamp(user_apps);
            apps_h = bc_fnv1a_mix(apps_h, &s, sizeof(s));
        }
    }
    uint64_t frec_s = (frec_path != NULL && frec_path[0] != '\0') ? bc_stat_stamp(frec_path) : 0ULL;

    int changed = 0;
    pthread_mutex_lock(&g_apps_mu);
    if (!g_apps_stamp_init) {
        g_last_apps_stamp = apps_h;
        g_last_frec_stamp = frec_s;
        g_apps_stamp_init = 1;
    } else {
        int apps_changed = (apps_h != g_last_apps_stamp);
        int frec_changed = (atomic_load(&g_frec_pending) == 0 &&
                            frec_s != g_last_frec_stamp &&
                            frec_s != g_own_frec_stamp);
        g_last_apps_stamp = apps_h;
        g_last_frec_stamp = frec_s;
        changed = (apps_changed || frec_changed) ? 1 : 0;
    }
    g_apps_checking = 0;
    pthread_mutex_unlock(&g_apps_mu);

    if (changed && !atomic_load(&g_should_stop)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!atomic_load(&g_should_stop)) {
                g_apps_refresh_flag = 1;
                bc_wake_if_deferred_ready();
            }
        });
    }
}

void bc_ui_apps_check_start(
    const uint8_t *home_ptr,
    size_t home_len,
    const uint8_t *frec_ptr,
    size_t frec_len
) {
    if (atomic_load(&g_should_stop)) {
        return;
    }
    pthread_mutex_lock(&g_apps_mu);
    if (g_apps_checking) {
        pthread_mutex_unlock(&g_apps_mu);
        return;
    }
    g_apps_checking = 1;
    pthread_mutex_unlock(&g_apps_mu);

    pthread_mutex_lock(&g_files_mu);
    if (g_files_group == nil) {
        g_files_group = dispatch_group_create();
    }
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);

    char *home_copy = NULL;
    if (home_ptr != NULL && home_len > 0 && home_len < 3900) {
        home_copy = (char *)malloc(home_len + 1);
        if (home_copy != NULL) {
            memcpy(home_copy, home_ptr, home_len);
            home_copy[home_len] = '\0';
        }
    }
    char *frec_copy = NULL;
    if (frec_ptr != NULL && frec_len > 0 && frec_len < 3900) {
        frec_copy = (char *)malloc(frec_len + 1);
        if (frec_copy != NULL) {
            memcpy(frec_copy, frec_ptr, frec_len);
            frec_copy[frec_len] = '\0';
        }
    }

    dispatch_group_async(grp, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (!atomic_load(&g_should_stop)) {
            bc_run_apps_check_bg(home_copy, frec_copy);
        } else {
            pthread_mutex_lock(&g_apps_mu);
            g_apps_checking = 0;
            pthread_mutex_unlock(&g_apps_mu);
        }
        free(home_copy);
        free(frec_copy);
    });
}

void bc_ui_shutdown(void) {
    atomic_store(&g_should_stop, 1);
    if (g_ql_queue != nil) {
        dispatch_sync(g_ql_queue, ^{
            if (g_ql_task != nil && g_ql_task.isRunning) {
                [g_ql_task terminate];
            }
            g_ql_task = nil;
        });
    } else if (g_ql_task != nil && g_ql_task.isRunning) {
        [g_ql_task terminate];
        g_ql_task = nil;
    }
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
    pthread_mutex_lock(&g_files_mu);
    dispatch_group_t grp = g_files_group;
    pthread_mutex_unlock(&g_files_mu);
    if (grp != nil) {
        dispatch_group_wait(grp, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
    }
    pthread_mutex_lock(&g_frec_mu);
    dispatch_group_t fgrp = g_frec_group;
    pthread_mutex_unlock(&g_frec_mu);
    if (fgrp != nil) {
        dispatch_group_wait(fgrp, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    }
    pthread_mutex_lock(&g_files_mu);
    free(g_files_blob);
    g_files_blob = NULL;
    g_files_blob_len = 0;
    free(g_recent_blob);
    g_recent_blob = NULL;
    g_recent_blob_len = 0;
    pthread_mutex_unlock(&g_files_mu);
    pthread_mutex_lock(&g_apps_mu);
    g_apps_stamp_init = 0;
    g_last_apps_stamp = 0;
    g_last_frec_stamp = 0;
    g_own_frec_stamp = 0;
    pthread_mutex_unlock(&g_apps_mu);
    g_launch_gen = 0;
    g_ev_head = 0;
    g_ev_tail = 0;
    g_ev_count = 0;
    g_files_ready_flag = 0;
    g_recent_ready_flag = 0;
    g_apps_refresh_flag = 0;
    g_initialized = 0;
}
