#import "mac/bc_internal.h"
#import <Quartz/Quartz.h>

@interface ClaretQuickLookController : NSObject <QLPreviewPanelDataSource, QLPreviewPanelDelegate>
@property (nonatomic, strong) NSURL *url;
@end

static ClaretQuickLookController *g_ql_controller = nil;
static id g_ql_close_obs = nil;
static id g_ql_key_monitor = nil;
static uint64_t g_ql_open_gen = 0;
static uint64_t g_ql_shown_ns = 0;

static void bc_ql_stop_key_monitor(void) {
    if (g_ql_key_monitor != nil) {
        [NSEvent removeMonitor:g_ql_key_monitor];
        g_ql_key_monitor = nil;
    }
}

static void bc_ql_dismiss_panel(void) {
    g_ql_open_gen++;
    bc_ql_stop_key_monitor();
    if ([QLPreviewPanel sharedPreviewPanelExists]) {
        QLPreviewPanel *ql = [QLPreviewPanel sharedPreviewPanel];
        if (ql.isVisible) {
            [ql orderOut:nil];
        }
    }
    bc_hide_app_if_panel_hidden();
}

static void bc_ql_start_key_monitor(void) {
    if (g_ql_key_monitor != nil) {
        return;
    }
    g_ql_key_monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *ev) {
        if ([QLPreviewPanel sharedPreviewPanelExists]) {
            QLPreviewPanel *panel = [QLPreviewPanel sharedPreviewPanel];
            if (panel.isVisible && ev.window == panel) {
                unsigned short kc = ev.keyCode;
                NSEventModifierFlags mods = ev.modifierFlags & (
                    NSEventModifierFlagCommand |
                    NSEventModifierFlagShift |
                    NSEventModifierFlagControl |
                    NSEventModifierFlagOption
                );
                if (kc == 49 || kc == 53) {
                    bc_ql_dismiss_panel();
                    return nil;
                }
                if (mods == NSEventModifierFlagCommand && ev.charactersIgnoringModifiers.length == 1) {
                    unichar ch = [ev.charactersIgnoringModifiers characterAtIndex:0];
                    if (ch == 'w' || ch == 'W' || ch == 'y' || ch == 'Y') {
                        bc_ql_dismiss_panel();
                        return nil;
                    }
                }
            }
        }
        return ev;
    }];
}

@implementation ClaretQuickLookController

- (NSInteger)numberOfPreviewItemsInPreviewPanel:(QLPreviewPanel *)panel {
    (void)panel;
    return self.url != nil ? 1 : 0;
}

- (id<QLPreviewItem>)previewPanel:(QLPreviewPanel *)panel previewItemAtIndex:(NSInteger)index {
    (void)panel;
    (void)index;
    return self.url;
}

- (BOOL)previewPanel:(QLPreviewPanel *)panel handleEvent:(NSEvent *)event {
    (void)panel;
    if (event.type == NSEventTypeKeyDown) {
        unsigned short kc = event.keyCode;
        NSEventModifierFlags mods = event.modifierFlags & (
            NSEventModifierFlagCommand |
            NSEventModifierFlagShift |
            NSEventModifierFlagControl |
            NSEventModifierFlagOption
        );
        if (kc == 49 || kc == 53) {
            bc_ql_dismiss_panel();
            return YES;
        }
        if (mods == NSEventModifierFlagCommand && event.charactersIgnoringModifiers.length == 1) {
            unichar ch = [event.charactersIgnoringModifiers characterAtIndex:0];
            if (ch == 'w' || ch == 'W' || ch == 'y' || ch == 'Y') {
                bc_ql_dismiss_panel();
                return YES;
            }
        }
    }
    return NO;
}

@end

BOOL bc_ql_accepts_panel(id panel) {
    (void)panel;
    return g_ql_controller != nil && g_ql_controller.url != nil;
}

void bc_ql_begin_panel(id panel) {
    if ([panel isKindOfClass:[QLPreviewPanel class]] && g_ql_controller != nil) {
        QLPreviewPanel *ql = (QLPreviewPanel *)panel;
        ql.dataSource = g_ql_controller;
        ql.delegate = g_ql_controller;
    }
}

void bc_ql_end_panel(id panel) {
    (void)panel;
    bc_ql_stop_key_monitor();
    dispatch_async(dispatch_get_main_queue(), ^{
        bc_hide_app_if_panel_hidden();
    });
}

void bc_ql_close_if_visible(void) {
    g_ql_open_gen++;
    bc_ql_stop_key_monitor();
    if ([QLPreviewPanel sharedPreviewPanelExists]) {
        QLPreviewPanel *ql = [QLPreviewPanel sharedPreviewPanel];
        if (ql.isVisible) {
            [ql orderOut:nil];
        }
    }
}

void bc_ql_handle_resign_active(void) {
    if (![QLPreviewPanel sharedPreviewPanelExists]) {
        return;
    }
    QLPreviewPanel *ql = [QLPreviewPanel sharedPreviewPanel];
    if (!ql.isVisible) {
        return;
    }
    uint64_t now_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (now_ns > g_ql_shown_ns && (now_ns - g_ql_shown_ns) > 300ULL * NSEC_PER_MSEC) {
        g_ql_open_gen++;
        bc_ql_stop_key_monitor();
        [ql orderOut:nil];
    }
}

static NSString *bc_short_name(NSString *path) {
    NSString *name = path.lastPathComponent;
    return [name.pathExtension isEqualToString:@"app"] ? name.stringByDeletingPathExtension : name;
}

static NSString *bc_gone(NSString *path) {
    return [NSString stringWithFormat:@"%@ is no longer there. It may have been moved or deleted.", bc_short_name(path)];
}

static NSString *bc_would_not(NSString *path, NSString *verb) {
    return [NSString stringWithFormat:@"%@ would not %@.", bc_short_name(path), verb];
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    bc_fail(gen, bc_gone(path));
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                cfg.activates = YES;
                [[NSWorkspace sharedWorkspace] openApplicationAtURL:url
                                                      configuration:cfg
                                                  completionHandler:^(NSRunningApplication *app, NSError *err) {
                    if (err != nil || app == nil) {
                        bc_fail(gen, bc_would_not(path, @"open"));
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    bc_fail(gen, bc_gone(path));
                    return;
                }
                NSURL *url = [NSURL fileURLWithPath:path];
                NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
                cfg.activates = YES;
                [[NSWorkspace sharedWorkspace] openURL:url
                                         configuration:cfg
                                     completionHandler:^(NSRunningApplication *app, NSError *err) {
                    if (err != nil || app == nil) {
                        bc_fail(gen, bc_would_not(path, @"open"));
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSURL *url = web_url;
                if (is_file) {
                    if (![[NSFileManager defaultManager] fileExistsAtPath:file_path]) {
                        bc_fail(gen, bc_gone(file_path));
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
                        bc_fail(gen, is_file ? bc_would_not(file_path, @"open") : @"That link could not be opened.");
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
        uint64_t gen = ++g_launch_gen;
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
                NSDate *began = [NSDate date];
                BOOL needs_permission = [script containsString:@"System Events"];
                NSString *asks = needs_permission
                    ? @"To do that, allow Claret under Privacy & Security, Automation."
                    : @"That command did not work.";
                if (![task launchAndReturnError:&err]) {
                    bc_fail(gen, asks);
                    return;
                }
                [task waitUntilExit];
                if (task.terminationStatus != 0 && (needs_permission || -began.timeIntervalSinceNow < 5.0)) {
                    bc_fail(gen, asks);
                }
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    bc_fail(gen, bc_gone(path));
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
                    bc_fail(gen, bc_would_not(path, @"open"));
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
                    bc_fail(gen, bc_gone(path));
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
        uint64_t gen = ++g_launch_gen;
        uint64_t my_gen = ++g_ql_open_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                BOOL exists = [[NSFileManager defaultManager] fileExistsAtPath:path];
                dispatch_async(dispatch_get_main_queue(), ^{
                    @autoreleasepool {
                        if (atomic_load(&g_should_stop) || my_gen != g_ql_open_gen) {
                            return;
                        }
                        if (!exists) {
                            bc_fail(gen, bc_gone(path));
                            return;
                        }
                        if (g_ql_controller == nil) {
                            g_ql_controller = [[ClaretQuickLookController alloc] init];
                        }
                        g_ql_controller.url = [NSURL fileURLWithPath:path];
                        QLPreviewPanel *ql = [QLPreviewPanel sharedPreviewPanel];
                        if (ql == nil) {
                            bc_hide_app_if_panel_hidden();
                            return;
                        }
                        if (g_ql_close_obs == nil) {
                            g_ql_close_obs = [[NSNotificationCenter defaultCenter]
                                addObserverForName:NSWindowWillCloseNotification
                                            object:ql
                                             queue:[NSOperationQueue mainQueue]
                                        usingBlock:^(NSNotification *note) {
                                (void)note;
                                bc_ql_stop_key_monitor();
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    bc_hide_app_if_panel_hidden();
                                });
                            }];
                        }
                        ql.hidesOnDeactivate = NO;
                        ql.dataSource = g_ql_controller;
                        ql.delegate = g_ql_controller;
                        [ql updateController];
                        [ql reloadData];
                        bc_ql_start_key_monitor();
                        g_ql_shown_ns = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                        [NSApp activateIgnoringOtherApps:YES];
#pragma clang diagnostic pop
                        [ql makeKeyAndOrderFront:nil];
                        bc_wake_if_deferred_ready();
                    }
                });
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

static NSString *bc_path_arg(const uint8_t *ptr, size_t len) {
    NSString *s = ptr != NULL && len > 0 ? [[NSString alloc] initWithBytes:ptr length:len encoding:NSUTF8StringEncoding] : nil;
    return [s hasPrefix:@"/"] ? s : nil;
}

uint64_t bc_ui_apps_for_file_copy(const uint8_t *path_ptr, size_t path_len, uint8_t *buf_ptr, size_t buf_cap) {
    @autoreleasepool {
        NSString *path = bc_path_arg(path_ptr, path_len);
        if (path == nil || buf_ptr == NULL) {
            return 0;
        }
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        NSURL *file = [NSURL fileURLWithPath:path];
        NSMutableOrderedSet<NSString *> *apps = [NSMutableOrderedSet orderedSet];
        NSURL *usual = [ws URLForApplicationToOpenURL:file];
        if (usual.path != nil) {
            [apps addObject:usual.path];
        }
        for (NSURL *u in [ws URLsForApplicationsToOpenURL:file]) {
            if (u.path != nil) {
                [apps addObject:u.path];
            }
        }
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (NSString *app in apps) {
            if (lines.count == 8) {
                break;
            }
            if ([app rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location == NSNotFound) {
                [lines addObject:app];
            }
        }
        NSData *d = [[lines componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
        if (d.length == 0 || d.length > buf_cap) {
            return 0;
        }
        memcpy(buf_ptr, d.bytes, d.length);
        return (uint64_t)d.length;
    }
}

int32_t bc_ui_open_with(const uint8_t *path_ptr, size_t path_len, const uint8_t *app_ptr, size_t app_len) {
    @autoreleasepool {
        NSString *path = bc_path_arg(path_ptr, path_len);
        NSString *app = bc_path_arg(app_ptr, app_len);
        if (path == nil || app == nil) {
            return -1;
        }
        uint64_t gen = ++g_launch_gen;
        [[NSWorkspace sharedWorkspace] openURLs:@[ [NSURL fileURLWithPath:path] ]
                           withApplicationAtURL:[NSURL fileURLWithPath:app]
                                  configuration:[NSWorkspaceOpenConfiguration configuration]
                              completionHandler:^(NSRunningApplication *opened, NSError *err) {
            (void)opened;
            if (err != nil) {
                bc_fail(gen, bc_would_not(path, @"open"));
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                bc_hide_app_if_panel_hidden();
            });
        }];
        return 0;
    }
}

int32_t bc_ui_quit_app(const uint8_t *path_ptr, size_t path_len) {
    @autoreleasepool {
        NSString *path = bc_path_arg(path_ptr, path_len);
        NSString *bundle_id = path != nil ? [NSBundle bundleWithPath:path].bundleIdentifier : nil;
        if (bundle_id == nil) {
            return -1;
        }
        BOOL asked = NO;
        for (NSRunningApplication *app in [NSRunningApplication runningApplicationsWithBundleIdentifier:bundle_id]) {
            asked = [app terminate] || asked;
        }
        if (!asked) {
            bc_fail(++g_launch_gen, bc_would_not(path, @"quit"));
        }
        return asked ? 0 : -2;
    }
}

int32_t bc_ui_copy_file(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"]) {
            return -2;
        }
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        return [pb writeObjects:@[ [NSURL fileURLWithPath:path] ]] ? 0 : -3;
    }
}

int32_t bc_ui_search_finder(const uint8_t *query_ptr, size_t query_len) {
    if (query_ptr == NULL || query_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *q = [[NSString alloc] initWithBytes:query_ptr length:query_len encoding:NSUTF8StringEncoding];
        BOOL ok = q != nil && [[NSWorkspace sharedWorkspace] showSearchResultsForQueryString:q];
        if (!ok) {
            bc_fail(++g_launch_gen, @"Finder could not start that search.");
        }
        return ok ? 0 : -2;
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

static void bc_set_front_window_bg(uint64_t gen, pid_t target_pid, bc_screens_snap_t snap, double fx, double fy, double fw, double fh, int move_display) {
    @autoreleasepool {
        AXUIElementRef app = NULL;
        AXUIElementRef win = NULL;
        int rc = bc_copy_target_app_and_window_pid(target_pid, &app, &win);
        if (rc != 0 || snap.count == 0) {
            if (win != NULL) CFRelease(win);
            if (app != NULL) CFRelease(app);
            bc_fail(gen, @"There is no window to move.");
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
            AXError sized = AXUIElementSetAttributeValue(win, kAXSizeAttribute, s_ref);
            if (sized != kAXErrorSuccess && sized != kAXErrorCannotComplete && move_display == 0) {
                bc_fail(gen, @"This window can't be resized.");
            }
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
            bc_fail(++g_launch_gen, @"There is no window to move.");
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
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            bc_set_front_window_bg(gen, target_pid, snap, fx, fy, fw, fh, move_display);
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
            bc_fail(++g_launch_gen, @"There is no window to close.");
            return -2;
        }
        uint64_t gen = ++g_launch_gen;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                AXUIElementRef app = NULL;
                AXUIElementRef win = NULL;
                int rc = bc_copy_target_app_and_window_pid(target_pid, &app, &win);
                if (rc != 0) {
                    bc_fail(gen, @"There is no window to close.");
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
                    bc_fail(gen, @"This window can't be closed.");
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

void bc_actions_shutdown(void) {
    g_ql_open_gen++;
    bc_ql_stop_key_monitor();
    if (g_ql_close_obs != nil) {
        [[NSNotificationCenter defaultCenter] removeObserver:g_ql_close_obs];
        g_ql_close_obs = nil;
    }
    if ([QLPreviewPanel sharedPreviewPanelExists]) {
        QLPreviewPanel *ql = [QLPreviewPanel sharedPreviewPanel];
        if (ql.isVisible) {
            [ql orderOut:nil];
        }
        ql.dataSource = nil;
        ql.delegate = nil;
    }
    if (g_ql_controller != nil) {
        g_ql_controller.url = nil;
        g_ql_controller = nil;
    }
}
