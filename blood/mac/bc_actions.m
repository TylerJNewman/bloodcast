#import "mac/bc_internal.h"

static dispatch_queue_t g_ql_queue = nil;
static NSTask *g_ql_task = nil;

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

void bc_actions_shutdown(void) {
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
}
