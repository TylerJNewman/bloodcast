#include <Carbon/Carbon.h>
#define bc_ui_api bc_ui_api_real
#define RegisterEventHotKey probe_register_hotkey
static OSStatus probe_register_hotkey(UInt32 c, UInt32 m, EventHotKeyID i, EventTargetRef t, OptionBits o, EventHotKeyRef *r) {
    (void)c; (void)m; (void)i; (void)t; (void)o;
    *r = NULL;
    return noErr;
}
#import <AppKit/AppKit.h>
#define NSHomeDirectory() (@(getenv("HOME")))
#include "../../blood/mac/bc_panel.m"
#undef bc_ui_api
#include <sys/socket.h>
#include <sys/un.h>

static NSMutableArray<NSString *> *p_log;
static uint64_t p_t0;
static double p_open_ms = -1;
static double p_type_ms = -1;

static void p_note(NSString *op, const uint8_t *p, size_t n) {
    NSString *s = p ? [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] : @"";
    [p_log addObject:[NSString stringWithFormat:@"%@:%@", op, s ?: @"?"]];
}
#define STUB(n) static int32_t p_##n(const uint8_t *p, size_t l) { p_note(@#n, p, l); return 0; }
STUB(open_app) STUB(open_path) STUB(open_url) STUB(run_shell_cmd) STUB(open_text_file)
STUB(reveal_path) STUB(quicklook_path) STUB(copy_text) STUB(copy_file) STUB(search_finder) STUB(run_window_cmd) STUB(quit_app)
static int32_t p_open_with(const uint8_t *p, size_t l, const uint8_t *a, size_t al) { p_note(@"open_with", p, l); p_note(@"with_app", a, al); return 0; }

static double p_ms(void) { return (double)(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) - p_t0) / 1e6; }
static void p_render(uint32_t f) { bc_ui_render_results(f); [g_panel displayIfNeeded]; [CATransaction flush]; p_type_ms = p_ms(); }
static void p_present(void) {
    bc_ui_present_panel();
    p_open_ms = p_ms();
    dispatch_async(dispatch_get_main_queue(), ^{ bc_stop_outside_click_watch(); });
}

@implementation ClaretPanel (Probe)
- (void)makeKeyAndOrderFront:(id)s { (void)s; self.alphaValue = 0; self.ignoresMouseEvents = YES; [self orderFrontRegardless]; }
@end

static void p_text(NSView *v, NSMutableArray *out) {
    if (v.hidden) return;
    if ([v isKindOfClass:NSTextField.class]) {
        NSTextField *t = (NSTextField *)v;
        NSString *s = t.stringValue.length ? t.stringValue : (t.placeholderAttributedString.string ?: t.placeholderString);
        if (s.length) [out addObject:s];
    } else if ([v isKindOfClass:NSButton.class]) {
        [out addObject:((NSButton *)v).title ?: @""];
    }
    for (NSView *c in v.subviews) p_text(c, out);
}
static NSDictionary *p_state(void) {
    NSMutableArray *text = [NSMutableArray array], *rows = [NSMutableArray array], *ax = [NSMutableArray array];
    for (NSWindow *w in NSApp.windows) if (w.isVisible && w.contentView && w.frame.size.width > 200) p_text(w.contentView, text);
    for (uint32_t i = 0; i < g_result_count; i++) {
        [rows addObject:@{@"kind": @(g_result_kinds[i]), @"name": g_result_names[i], @"target": g_result_targets[i]}];
        ClaretRowView *r = g_row_views[i];
        [ax addObject:@{@"element": @(r.isAccessibilityElement), @"label": r.accessibilityLabel ?: @"", @"role": r.accessibilityRole ?: @""}];
    }
    NSArray *log = [p_log copy];
    [p_log removeAllObjects];
    return @{@"visible": @(g_panel.isVisible), @"query": g_search_field.stringValue ?: @"", @"selected": @(g_selected), @"rows": rows,
             @"text": text, @"ax": ax, @"did": log, @"hotkey": g_hotkey_label ?: @"", @"stopping": @(atomic_load(&g_should_stop) != 0),
             @"open_ms": @(p_open_ms), @"type_ms": @(p_type_ms)};
}
static void p_key(unsigned short code, NSEventModifierFlags f, NSString *ch) {
    NSEvent *e = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:f timestamp:NSProcessInfo.processInfo.systemUptime
        windowNumber:g_panel.windowNumber context:nil characters:ch charactersIgnoringModifiers:ch isARepeat:NO keyCode:code];
    if ((f & (NSEventModifierFlagCommand | NSEventModifierFlagControl)) && [g_panel performKeyEquivalent:e]) return;
    [g_panel sendEvent:e];
}
static void p_shot(NSString *path) {
    NSView *v = g_panel.contentView;
    NSBitmapImageRep *b = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:(NSInteger)(v.bounds.size.width * 2) pixelsHigh:(NSInteger)(v.bounds.size.height * 2)
        bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    b.size = v.bounds.size;
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:b];
    [[b representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
}
static void p_do(NSDictionary *c) {
    NSString *op = c[@"op"];
    p_t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if ([op isEqual:@"open"]) bc_request_show_panel();
    else if ([op isEqual:@"toggle"]) bc_toggle_panel();
    else if ([op isEqual:@"open_missing"]) { bc_ui_hide(); const char *m = "/nowhere/Gone.app"; bc_ui_open_app((const uint8_t *)m, strlen(m)); }
    else if ([op isEqual:@"shell"]) { bc_ui_hide(); const char *m = [c[@"cmd"] UTF8String]; bc_ui_run_shell_cmd((const uint8_t *)m, strlen(m)); }
    else if ([op isEqual:@"system_uses"]) p_note(bc_system_uses_hotkey((UInt32)[c[@"code"] intValue], (UInt32)[c[@"mods"] intValue]) ? @"taken" : @"free", NULL, 0);
    else if ([op isEqual:@"type"]) {
        NSText *ed = bc_focus_search_editor(nil, NO, YES, NO);
        [(NSTextView *)ed insertText:c[@"text"] replacementRange:NSMakeRange(0, ed.string.length)];
    } else if ([op isEqual:@"key"]) p_key([c[@"code"] unsignedShortValue], [c[@"mods"] unsignedIntegerValue], c[@"ch"] ?: @"");
    else if ([op isEqual:@"click"]) {
        ClaretRowView *r = g_row_views[[c[@"row"] unsignedIntegerValue]];
        NSEvent *e = [NSEvent mouseEventWithType:NSEventTypeLeftMouseDown location:[r convertPoint:NSMakePoint(60, 20) toView:nil] modifierFlags:0
            timestamp:0 windowNumber:g_panel.windowNumber context:nil eventNumber:0 clickCount:1 pressure:1];
        [r mouseDown:e];
    } else if ([op isEqual:@"shot"]) p_shot(c[@"path"]);
}
static dispatch_source_t p_src;
static void p_listen(void) {
    static struct sockaddr_un a = { .sun_family = AF_UNIX };
    strlcpy(a.sun_path, getenv("CLARET_PROBE"), sizeof a.sun_path);
    unlink(a.sun_path);
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    bind(fd, (struct sockaddr *)&a, sizeof a);
    listen(fd, 8);
    p_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(p_src, ^{
        int c = accept(fd, NULL, NULL);
        static char buf[65536];
        ssize_t n = recv(c, buf, sizeof buf, 0);
        if (n > 0) {
            NSDictionary *cmd = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:buf length:(NSUInteger)n] options:0 error:nil];
            p_do(cmd);
            bc_stop_outside_click_watch();
            NSData *d = [NSJSONSerialization dataWithJSONObject:p_state() options:0 error:nil];
            size_t off = 0;
            while (off < d.length) { ssize_t w = send(c, (const char *)d.bytes + off, d.length - off, 0); if (w <= 0) break; off += (size_t)w; }
        }
        close(c);
        bc_wake_app();
    });
    dispatch_resume(p_src);
}
static int32_t p_init(uint32_t open) {
    p_log = [NSMutableArray array];
    p_t0 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    int32_t rc = bc_ui_init(open);
    if (g_status_item) g_status_item.visible = NO;
    p_listen();
    return rc;
}
const bc_ui_api_t *bc_ui_api(uint32_t v);
const bc_ui_api_t *bc_ui_api(uint32_t v) {
    static bc_ui_api_t t;
    const bc_ui_api_t *r = bc_ui_api_real(v);
    if (r == NULL) return NULL;
    t = *r;
#define SET(n) t.n = p_##n;
    SET(open_app) SET(open_path) SET(open_url) SET(run_shell_cmd) SET(open_text_file) SET(reveal_path) SET(quicklook_path) SET(copy_text) SET(copy_file) SET(search_finder) SET(run_window_cmd) SET(quit_app) SET(open_with)
    t.init = p_init;
    t.render_results = p_render;
    t.present_panel = p_present;
    return &t;
}
