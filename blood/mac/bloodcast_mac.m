#import "mac/bloodcast_abi.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <dirent.h>
#import <fcntl.h>
#import <math.h>
#import <pthread.h>
#import <signal.h>
#import <stdatomic.h>
#import <string.h>
#import <strings.h>
#import <sys/stat.h>
#import <unistd.h>

#ifndef O_NOFOLLOW_ANY
#define O_NOFOLLOW_ANY 0x20000000
#endif

enum {
    BC_MAX_RESULTS = 8,
    BC_PANEL_W = 640,
    BC_HEADER_H = 58,
    BC_ROW_H = 42,
    BC_LIST_PAD = 10,
};

static uint8_t g_result_kinds[BC_MAX_RESULTS];
static int64_t g_result_scores[BC_MAX_RESULTS];
static NSMutableArray<NSString *> *g_result_names = nil;
static NSMutableArray<NSString *> *g_result_targets = nil;
static uint32_t g_result_count = 0;
static int32_t g_selected = 0;

static volatile uint32_t g_pending_event = BC_EV_QUIT;
static volatile int g_has_pending_event = 0;
static volatile uint32_t g_pending_row = 0;
static volatile int g_files_ready_flag = 0;
static volatile int g_recent_ready_flag = 0;
static atomic_int g_should_stop = 0;
static int g_initialized = 0;
static pid_t g_prev_pid = 0;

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

static EventHandlerRef g_event_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;
static dispatch_source_t g_sigterm_src = nil;
static dispatch_source_t g_sigint_src = nil;
static NSTask *g_ql_task = nil;

static NSString *g_current_query = @"";
static NSString *g_hotkey_label = @"";
static NSMutableDictionary<NSString *, NSImage *> *g_icon_cache = nil;
static NSStatusItem *g_status_item = nil;

@interface BloodCastPanel : NSPanel
@end

@class BloodCastDelegate;
@class BloodCastRowView;
@class BloodCastDropletView;

static BloodCastPanel *g_panel = nil;
static BloodCastDelegate *g_delegate = nil;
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
                                            subtype:0
                                              data1:0
                                              data2:0];
        if (wake != nil) {
            [NSApp postEvent:wake atStart:YES];
        }
    }
}

static void bc_emit_event(uint32_t ev, uint32_t row_idx) {
    g_pending_event = ev;
    g_pending_row = row_idx;
    g_has_pending_event = 1;
    bc_wake_app();
}

static NSColor *bc_rgba(CGFloat r, CGFloat g, CGFloat b, CGFloat a) {
    return [NSColor colorWithSRGBRed:r / 255.0 green:g / 255.0 blue:b / 255.0 alpha:a];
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
    NSImage *img = bc_droplet_image(20.0, bc_rgba(224, 72, 86, 1.0));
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
    BOOL isCmd = (kind == 1);
    BOOL hasPath = (kind == 2 || kind == 3);
    if (selected) {
        self.layer.backgroundColor = bc_rgba(196, 40, 56, 0.25).CGColor;
        self.layer.borderColor = bc_rgba(232, 76, 90, 0.44).CGColor;
        self.layer.borderWidth = 1.0;
        self.accentBar.hidden = NO;
        self.titleLabel.textColor = bc_rgba(255, 246, 246, 1.0);
        self.pathLabel.textColor = bc_rgba(232, 194, 198, 0.72);
        self.returnHint.hidden = NO;
    } else {
        self.layer.backgroundColor = NSColor.clearColor.CGColor;
        self.layer.borderWidth = 0.0;
        self.accentBar.hidden = YES;
        self.titleLabel.textColor = bc_rgba(236, 222, 224, 0.92);
        self.pathLabel.textColor = bc_rgba(210, 172, 176, 0.50);
        self.returnHint.hidden = YES;
    }
    if (hasPath) {
        self.titleLabel.frame = NSMakeRect(52, 12, 290, 20);
        self.pathLabel.frame = selected ? NSMakeRect(348, 13, 232, 17) : NSMakeRect(348, 13, 256, 17);
        self.pathLabel.hidden = NO;
    } else {
        self.titleLabel.frame = NSMakeRect(52, 12, 520, 20);
        self.pathLabel.hidden = YES;
    }
    self.iconBg.hidden = !isCmd;
    if (isCmd) {
        self.iconView.frame = NSMakeRect(20, 12, 18, 18);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = selected ? bc_rgba(255, 168, 176, 1.0) : bc_rgba(226, 118, 128, 0.90);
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
        bc_emit_event(BC_EV_ACTIVATE, self.rowIndex);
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
    CGFloat x = floor(vf.origin.x + (vf.size.width - BC_PANEL_W) * 0.5);
    CGFloat topAnchor = vf.origin.y + vf.size.height * 0.80;
    CGFloat y = floor(topAnchor - totalH);
    if (y < vf.origin.y + 40.0) {
        y = vf.origin.y + 40.0;
    }
    [g_panel setFrame:NSMakeRect(x, y, BC_PANEL_W, totalH) display:YES];

    NSView *cv = g_panel.contentView;
    if (g_tint_view != nil) {
        g_tint_view.frame = cv.bounds;
    }
    if (g_bg_gradient != nil) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        g_bg_gradient.frame = cv.bounds;
        if (g_top_sheen != nil) {
            g_top_sheen.frame = NSMakeRect(24, totalH - 1.5, BC_PANEL_W - 48, 1.5);
        }
        [CATransaction commit];
    }

    CGFloat headerY = totalH - BC_HEADER_H;
    g_search_field.frame = NSMakeRect(48, headerY + 13, BC_PANEL_W - 68, 30);
    g_divider_top.frame = NSMakeRect(16, headerY, BC_PANEL_W - 32, 1);

    if (g_droplet_view != nil) {
        g_droplet_view.frame = NSMakeRect(18, headerY + 19, 20, 20);
    }

    CGFloat listTop = headerY - BC_LIST_PAD;
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        BloodCastRowView *rv = g_row_views[i];
        if (i < g_result_count) {
            CGFloat ry = listTop - (CGFloat)(i + 1) * BC_ROW_H;
            rv.frame = NSMakeRect(10, ry, BC_PANEL_W - 20, BC_ROW_H);
            rv.hidden = NO;
        } else {
            rv.hidden = YES;
        }
    }
    g_empty_label.frame = NSMakeRect(20, 18, BC_PANEL_W - 40, 22);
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
        [(NSTextView *)editor setInsertionPointColor:bc_rgba(235, 78, 92, 1.0)];
    }
    bc_emit_event(BC_EV_SHOW, 0);
}

static void bc_toggle_panel(void) {
    if (g_panel == nil) {
        return;
    }
    if (g_panel.isVisible) {
        [g_panel orderOut:nil];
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

- (BOOL)performKeyEquivalent:(NSEvent *)event {
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSString *chars = event.charactersIgnoringModifiers;
    if (mods == NSEventModifierFlagCommand && (event.keyCode == 36 || event.keyCode == 76)) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_emit_event(BC_EV_REVEAL, (uint32_t)g_selected);
            return YES;
        }
    }
    if (mods == (NSEventModifierFlagCommand | NSEventModifierFlagShift) && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch == 'o' || ch == 'O') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
                bc_emit_event(BC_EV_REVEAL, (uint32_t)g_selected);
                return YES;
            }
        }
        if (ch == 'c' || ch == 'C') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
                bc_emit_event(BC_EV_COPY_PATH, (uint32_t)g_selected);
                return YES;
            }
        }
    }
    if (mods == NSEventModifierFlagCommand && chars.length == 1) {
        unichar ch = [chars characterAtIndex:0];
        if (ch >= '1' && ch <= '8') {
            uint32_t idx = (uint32_t)(ch - '1');
            if (idx < g_result_count) {
                g_selected = (int32_t)idx;
                bc_refresh_selection_visuals();
                bc_emit_event(BC_EV_ACTIVATE, idx);
                return YES;
            }
        }
        if (ch == 'r' || ch == 'R') {
            bc_emit_event(BC_EV_REFRESH, 0);
            return YES;
        }
        if (ch == 'y' || ch == 'Y') {
            if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
                bc_emit_event(BC_EV_QUICKLOOK, (uint32_t)g_selected);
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
    if (g_panel != nil && g_panel.isVisible) {
        [g_panel orderOut:nil];
    }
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
    if (commandSelector == @selector(insertNewline:)) {
        if (g_result_count > 0 && g_selected >= 0 && (uint32_t)g_selected < g_result_count) {
            bc_emit_event(BC_EV_ACTIVATE, (uint32_t)g_selected);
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
            [g_panel orderOut:nil];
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

static void bc_build_panel(void) {
    CGFloat initH = BC_HEADER_H + BC_LIST_PAD * 2 + BC_ROW_H * BC_MAX_RESULTS;
    g_panel = [[BloodCastPanel alloc] initWithContentRect:NSMakeRect(0, 0, BC_PANEL_W, initH)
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
    g_panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    g_panel.delegate = g_delegate;

    NSVisualEffectView *vev = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, BC_PANEL_W, initH)];
    vev.material = NSVisualEffectMaterialHUDWindow;
    vev.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    vev.state = NSVisualEffectStateActive;
    vev.wantsLayer = YES;
    vev.layer.cornerRadius = 16.0;
    vev.layer.masksToBounds = YES;
    vev.layer.borderWidth = 1.0;
    vev.layer.borderColor = bc_rgba(220, 62, 74, 0.36).CGColor;

    g_tint_view = [[NSView alloc] initWithFrame:vev.bounds];
    g_tint_view.wantsLayer = YES;
    [vev addSubview:g_tint_view];

    g_bg_gradient = [CAGradientLayer layer];
    g_bg_gradient.frame = g_tint_view.bounds;
    g_bg_gradient.colors = @[
        (__bridge id)bc_rgba(44, 14, 19, 0.84).CGColor,
        (__bridge id)bc_rgba(20, 10, 12, 0.90).CGColor,
    ];
    g_bg_gradient.startPoint = CGPointMake(0.5, 1.0);
    g_bg_gradient.endPoint = CGPointMake(0.5, 0.0);
    [g_tint_view.layer addSublayer:g_bg_gradient];

    g_top_sheen = [CAGradientLayer layer];
    g_top_sheen.frame = NSMakeRect(24, initH - 1.5, BC_PANEL_W - 48, 1.5);
    g_top_sheen.colors = @[
        (__bridge id)bc_rgba(236, 74, 88, 0.0).CGColor,
        (__bridge id)bc_rgba(236, 74, 88, 0.55).CGColor,
        (__bridge id)bc_rgba(236, 74, 88, 0.0).CGColor,
    ];
    g_top_sheen.startPoint = CGPointMake(0.0, 0.5);
    g_top_sheen.endPoint = CGPointMake(1.0, 0.5);
    [g_tint_view.layer addSublayer:g_top_sheen];

    g_droplet_view = [[BloodCastDropletView alloc] initWithFrame:NSMakeRect(18, initH - 39, 20, 20)];
    [vev addSubview:g_droplet_view];

    g_search_field = [[NSTextField alloc] initWithFrame:NSMakeRect(48, initH - 45, BC_PANEL_W - 68, 30)];
    g_search_field.bordered = NO;
    g_search_field.drawsBackground = NO;
    g_search_field.focusRingType = NSFocusRingTypeNone;
    g_search_field.font = [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular];
    g_search_field.textColor = bc_rgba(250, 240, 240, 1.0);
    g_search_field.placeholderAttributedString = [[NSAttributedString alloc]
        initWithString:@"BloodCast"
            attributes:@{
                NSForegroundColorAttributeName: bc_rgba(224, 174, 178, 0.42),
                NSFontAttributeName: [NSFont systemFontOfSize:20.0 weight:NSFontWeightRegular],
            }];
    g_search_field.delegate = g_delegate;
    [vev addSubview:g_search_field];

    g_divider_top = [[NSView alloc] initWithFrame:NSMakeRect(16, initH - BC_HEADER_H, BC_PANEL_W - 32, 1)];
    g_divider_top.wantsLayer = YES;
    g_divider_top.layer.backgroundColor = bc_rgba(218, 60, 74, 0.22).CGColor;
    [vev addSubview:g_divider_top];

    g_row_views = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
    for (uint32_t i = 0; i < BC_MAX_RESULTS; i++) {
        BloodCastRowView *rv = [[BloodCastRowView alloc] initWithFrame:NSMakeRect(10, 0, BC_PANEL_W - 20, BC_ROW_H) rowIndex:i];
        rv.hidden = YES;
        [vev addSubview:rv];
        [g_row_views addObject:rv];
    }

    g_empty_label = [NSTextField labelWithString:@"No matches"];
    g_empty_label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    g_empty_label.textColor = bc_rgba(214, 174, 178, 0.50);
    g_empty_label.alignment = NSTextAlignmentCenter;
    g_empty_label.hidden = YES;
    [vev addSubview:g_empty_label];

    g_panel.contentView = vev;
    bc_position_panel_for_height(initH);
}

static void bc_setup_status_bar(void) {
    g_status_item = [[NSStatusBar systemStatusBar] statusItemWithLength:NSSquareStatusItemLength];
    NSString *suffix = g_hotkey_label.length > 0 ? [NSString stringWithFormat:@" (%@)", g_hotkey_label] : @"";
    if (g_status_item.button != nil) {
        NSImage *icon = bc_droplet_image(16.0, bc_rgba(224, 68, 82, 1.0));
        icon.template = NO;
        g_status_item.button.image = icon;
        g_status_item.button.toolTip = [NSString stringWithFormat:@"BloodCast%@", suffix];
    }
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@"BloodCast"];
    NSString *openTitle = [NSString stringWithFormat:@"Open%@", suffix];
    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:openTitle action:@selector(menuOpen:) keyEquivalent:@""];
    openItem.target = g_delegate;
    [menu addItem:openItem];

    NSMenuItem *refItem = [[NSMenuItem alloc] initWithTitle:@"Refresh" action:@selector(menuRefresh:) keyEquivalent:@""];
    refItem.target = g_delegate;
    [menu addItem:refItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit" action:@selector(menuQuit:) keyEquivalent:@""];
    quitItem.target = g_delegate;
    [menu addItem:quitItem];

    g_status_item.menu = menu;
}

uint32_t bc_is_app_bundle(void) {
    @autoreleasepool {
        NSString *p = [[NSBundle mainBundle] bundlePath];
        return (p != nil && [p hasSuffix:@".app"]) ? 1u : 0u;
    }
}

static void bc_setup_edit_menu(void) {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@"BloodCast"];
    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:nil keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [mainMenu addItem:editItem];
    [NSApp setMainMenu:mainMenu];
}

int32_t bc_ui_init(uint32_t open_immediately) {
    if (g_initialized) {
        return 0;
    }
    @autoreleasepool {
        g_result_names = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        g_result_targets = [NSMutableArray arrayWithCapacity:BC_MAX_RESULTS];
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];
        g_delegate = [[BloodCastDelegate alloc] init];
        app.delegate = g_delegate;
        [app finishLaunching];

        bc_setup_edit_menu();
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

        EventHotKeyID hk_id;
        hk_id.signature = 'BCST';
        hk_id.id = 1;
        OSStatus reg = RegisterEventHotKey(kVK_Space, cmdKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
        if (reg == noErr) {
            g_hotkey_label = @"⌘Space";
        } else {
            fprintf(stderr, "bloodcast: Cmd+Space unavailable (status=%d); falling back to Option+Space\n", (int)reg);
            reg = RegisterEventHotKey(kVK_Space, optionKey, hk_id, GetApplicationEventTarget(), 0, &g_hotkey_ref);
            if (reg == noErr) {
                g_hotkey_label = @"⌥Space";
            } else {
                g_hotkey_label = @"";
                fprintf(stderr, "bloodcast: Option+Space unavailable too (status=%d); use menu bar icon\n", (int)reg);
            }
        }

        bc_setup_status_bar();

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
    while (!atomic_load(&g_should_stop) && !g_has_pending_event && !g_files_ready_flag && !g_recent_ready_flag) {
        @autoreleasepool {
            NSEvent *ev = [NSApp nextEventMatchingMask:NSEventMaskAny
                                             untilDate:[NSDate distantFuture]
                                                inMode:NSDefaultRunLoopMode
                                               dequeue:YES];
            if (ev != nil && ev.type != NSEventTypeApplicationDefined) {
                [NSApp sendEvent:ev];
            }
        }
    }
    if (atomic_load(&g_should_stop)) {
        out_ev->kind = BC_EV_QUIT;
        return 0;
    }
    @autoreleasepool {
        if (g_has_pending_event) {
            out_ev->kind = g_pending_event;
            out_ev->row_index = g_pending_row;
            g_has_pending_event = 0;
        } else if (g_recent_ready_flag) {
            out_ev->kind = BC_EV_RECENT_READY;
            out_ev->row_index = 0;
            g_recent_ready_flag = 0;
        } else {
            out_ev->kind = BC_EV_FILES_READY;
            out_ev->row_index = 0;
            g_files_ready_flag = 0;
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
        if (g_panel != nil && g_panel.isVisible) {
            [g_panel orderOut:nil];
        }
        [NSApp hide:nil];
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
    }
}

int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"] || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg completionHandler:nil];
    }
    return 0;
}

int32_t bc_ui_open_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"] || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        BOOL ok = [[NSWorkspace sharedWorkspace] openURL:url];
        return ok ? 0 : -3;
    }
}

int32_t bc_ui_reveal_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"] || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[url]];
    }
    return 0;
}

int32_t bc_ui_quicklook_path(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || ![path hasPrefix:@"/"] || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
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
        if (![task launchAndReturnError:&err]) {
            return -3;
        }
        g_ql_task = task;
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

static int bc_copy_target_app_and_window(AXUIElementRef *out_app, AXUIElementRef *out_win) {
    *out_app = NULL;
    *out_win = NULL;
    if (g_prev_pid <= 0 || g_prev_pid == getpid()) {
        return -2;
    }
    NSRunningApplication *target = [NSRunningApplication runningApplicationWithProcessIdentifier:g_prev_pid];
    if (target == nil || target.terminated) {
        return -2;
    }
    AXUIElementRef app = AXUIElementCreateApplication(g_prev_pid);
    if (app == NULL) {
        return -3;
    }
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

static int bc_set_front_window(double fx, double fy, double fw, double fh, int move_display) {
    @autoreleasepool {
        if (!AXIsProcessTrusted()) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            return -1;
        }
        AXUIElementRef app = NULL;
        AXUIElementRef win = NULL;
        int rc = bc_copy_target_app_and_window(&app, &win);
        if (rc != 0) {
            return rc;
        }

        NSArray<NSScreen *> *screens = [NSScreen screens];
        if (screens.count == 0) {
            CFRelease(win);
            CFRelease(app);
            return -5;
        }
        CGFloat primary_h = screens[0].frame.size.height;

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
        for (NSUInteger i = 0; i < screens.count; i++) {
            NSRect vf = screens[i].visibleFrame;
            double sx = vf.origin.x;
            double sy = primary_h - (vf.origin.y + vf.size.height);
            if (cx >= sx && cx <= sx + vf.size.width && cy >= sy && cy <= sy + vf.size.height) {
                cur_idx = i;
                break;
            }
        }

        NSUInteger target_idx = cur_idx;
        if (move_display != 0 && screens.count > 1) {
            if (move_display > 0) {
                target_idx = (cur_idx + 1) % screens.count;
            } else {
                target_idx = (cur_idx + screens.count - 1) % screens.count;
            }
        }

        NSRect vf = screens[target_idx].visibleFrame;
        double sx = vf.origin.x;
        double sy = primary_h - (vf.origin.y + vf.size.height);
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
        int status = 0;
        if (p_ref == NULL || s_ref == NULL) {
            status = -7;
        } else {
            AXError e1 = AXUIElementSetAttributeValue(win, kAXPositionAttribute, p_ref);
            AXError e2 = AXUIElementSetAttributeValue(win, kAXSizeAttribute, s_ref);
            AXError e3 = AXUIElementSetAttributeValue(win, kAXPositionAttribute, p_ref);
            if (e1 != kAXErrorSuccess && e2 != kAXErrorSuccess && e3 != kAXErrorSuccess) {
                status = (int)e3;
            }
        }
        if (restore_enhanced) {
            AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
        }
        if (p_ref != NULL) CFRelease(p_ref);
        if (s_ref != NULL) CFRelease(s_ref);
        CFRelease(win);
        CFRelease(app);
        return status;
    }
}

static int bc_close_captured_window_and_mission_control(void) {
    @autoreleasepool {
        if (!AXIsProcessTrusted()) {
            NSDictionary *opts = @{ (__bridge id)kAXTrustedCheckOptionPrompt: @YES };
            AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
            return -1;
        }
        AXUIElementRef app = NULL;
        AXUIElementRef win = NULL;
        int rc = bc_copy_target_app_and_window(&app, &win);
        if (rc != 0) {
            return rc;
        }
        CFTypeRef close_btn = NULL;
        AXError err = AXUIElementCopyAttributeValue(win, kAXCloseButtonAttribute, &close_btn);
        int closed = 0;
        if (err == kAXErrorSuccess && close_btn != NULL && CFGetTypeID(close_btn) == AXUIElementGetTypeID()) {
            if (AXUIElementPerformAction((AXUIElementRef)close_btn, kAXPressAction) == kAXErrorSuccess) {
                closed = 1;
            }
        }
        if (close_btn != NULL) CFRelease(close_btn);
        CFRelease(win);
        CFRelease(app);
        if (!closed) {
            return -8;
        }
        NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Mission Control.app"];
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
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
            NSURL *url = [NSURL fileURLWithPath:@"/System/Applications/Utilities/Activity Monitor.app"];
            [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:[NSWorkspaceOpenConfiguration configuration] completionHandler:nil];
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

static int bc_is_skip_dir(const char *name) {
    for (int i = 0; BC_SKIP_DIRS[i] != NULL; i++) {
        if (strcmp(name, BC_SKIP_DIRS[i]) == 0) return 1;
    }
    return 0;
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

static void bc_write_files_cache_bg(const char *home, size_t hlen, const uint8_t *blob, size_t blob_len) {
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

    static const uint8_t hdr[8] = { 'B', 'C', 'F', 'I', 1, 0, 0, 0 };
    int ok = 1;
    ssize_t w0 = write(fd, hdr, 8);
    if (w0 != 8) ok = 0;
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

    int root_fds[16];
    int n_root_fds = 0;
    const uint32_t MAX_ENTRIES = 100000;

    size_t home_len_s = strlen(home);
    while (home_len_s > 1 && home[home_len_s - 1] == '/') {
        home_len_s--;
    }
    int home_fd = open(home, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (home_fd < 0) {
        free(q);
        free(blob.data);
        return;
    }
    root_fds[n_root_fds++] = home_fd;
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

    for (int r = 0; roots[r].sub != NULL && count < MAX_ENTRIES; r++) {
        char full[4096];
        int n = snprintf(full, sizeof(full), "%.*s/%s", (int)home_len_s, home, roots[r].sub);
        if (n <= 0 || (size_t)n >= sizeof(full)) continue;
        int rfd = openat(home_fd, roots[r].sub, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC);
        if (rfd < 0) continue;
        root_fds[n_root_fds++] = rfd;

        uint32_t root_idx = count;
        int is_direct_child = (strchr(roots[r].sub, '/') == NULL);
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
            if (de->d_type == DT_DIR) {
                is_dir = 1;
            } else if (de->d_type == DT_UNKNOWN) {
                struct stat st;
                if (fstatat(dirfd(dir), nm, &st, AT_SYMLINK_NOFOLLOW) == 0) {
                    is_dir = S_ISDIR(st.st_mode) ? 1 : 0;
                    if (st.st_mtime > 0) mtime = (uint64_t)st.st_mtime;
                }
            }
            if (is_dir && bc_is_skip_dir(nm)) continue;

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
    bc_write_files_cache_bg(home, home_len_s, blob.data, blob.len);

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
            bc_wake_app();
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

    static const char *SUBS[] = { "Downloads", "Desktop", NULL };
    const uint32_t MAX_PER_DIR = 900;
    for (int s = 0; SUBS[s] != NULL && !atomic_load(&g_should_stop); s++) {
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
            if (is_dir && bc_is_skip_dir(nm)) continue;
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
            bc_wake_app();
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

void bc_ui_shutdown(void) {
    atomic_store(&g_should_stop, 1);
    if (g_ql_task != nil && g_ql_task.isRunning) {
        [g_ql_task terminate];
    }
    g_ql_task = nil;
    if (g_hotkey_ref != NULL) {
        UnregisterEventHotKey(g_hotkey_ref);
        g_hotkey_ref = NULL;
    }
    if (g_event_handler != NULL) {
        RemoveEventHandler(g_event_handler);
        g_event_handler = NULL;
    }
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
    pthread_mutex_lock(&g_files_mu);
    free(g_files_blob);
    g_files_blob = NULL;
    g_files_blob_len = 0;
    free(g_recent_blob);
    g_recent_blob = NULL;
    g_recent_blob_len = 0;
    pthread_mutex_unlock(&g_files_mu);
    g_initialized = 0;
}
