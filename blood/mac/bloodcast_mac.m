#import "mac/bloodcast_abi.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#import <dispatch/dispatch.h>
#import <math.h>
#import <signal.h>
#import <string.h>
#import <unistd.h>

enum {
    BC_MAX_RESULTS = 8,
    BC_PANEL_W = 680,
    BC_HEADER_H = 62,
    BC_ROW_H = 44,
    BC_LIST_PAD = 10,
    BC_FOOTER_H = 34,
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
static volatile int g_should_stop = 0;
static int g_initialized = 0;
static pid_t g_prev_pid = 0;

static EventHandlerRef g_event_handler = NULL;
static EventHotKeyRef g_hotkey_ref = NULL;
static dispatch_source_t g_sigterm_src = nil;
static dispatch_source_t g_sigint_src = nil;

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
static NSTextField *g_badge_label = nil;
static NSView *g_badge_pill = nil;
static NSView *g_footer_dot = nil;
static NSTextField *g_footer_left = nil;
static NSTextField *g_footer_hints = nil;
static NSTextField *g_empty_label = nil;
static NSMutableArray<BloodCastRowView *> *g_row_views = nil;
static NSView *g_tint_view = nil;
static NSView *g_divider_top = nil;
static NSView *g_divider_bottom = nil;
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

static NSImage *bc_icon_for_result(uint8_t kind, NSString *target) {
    if (g_icon_cache == nil) {
        g_icon_cache = [NSMutableDictionary dictionary];
    }
    NSString *key = [NSString stringWithFormat:@"%u:%@", kind, target];
    NSImage *cached = g_icon_cache[key];
    if (cached != nil) {
        return cached;
    }
    NSImage *img = nil;
    if (kind == 0 && target.length > 0) {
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
    NSImage *img = bc_droplet_image(22.0, bc_rgba(224, 72, 86, 1.0));
    [img drawInRect:self.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
}
@end

@interface BloodCastRowView : NSView
@property (nonatomic, assign) uint32_t rowIndex;
@property (nonatomic, strong) NSView *accentBar;
@property (nonatomic, strong) NSView *iconBg;
@property (nonatomic, strong) NSImageView *iconView;
@property (nonatomic, strong) NSTextField *titleLabel;
@property (nonatomic, strong) NSTextField *subLabel;
@property (nonatomic, strong) NSView *keyBadge;
@property (nonatomic, strong) NSTextField *keyLabel;
@end

@implementation BloodCastRowView

- (instancetype)initWithFrame:(NSRect)frame rowIndex:(uint32_t)idx {
    self = [super initWithFrame:frame];
    if (self != nil) {
        self.rowIndex = idx;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 10.0;
        self.layer.masksToBounds = YES;

        self.accentBar = [[NSView alloc] initWithFrame:NSMakeRect(6, 11, 3, 22)];
        self.accentBar.wantsLayer = YES;
        self.accentBar.layer.cornerRadius = 1.5;
        self.accentBar.layer.backgroundColor = bc_rgba(232, 74, 88, 1.0).CGColor;
        self.accentBar.hidden = YES;
        [self addSubview:self.accentBar];

        self.iconBg = [[NSView alloc] initWithFrame:NSMakeRect(16, 9, 26, 26)];
        self.iconBg.wantsLayer = YES;
        self.iconBg.layer.cornerRadius = 6.0;
        self.iconBg.layer.backgroundColor = bc_rgba(215, 56, 70, 0.16).CGColor;
        self.iconBg.hidden = YES;
        [self addSubview:self.iconBg];

        self.iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(16, 9, 26, 26)];
        self.iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
        [self addSubview:self.iconView];

        self.titleLabel = [NSTextField labelWithString:@""];
        self.titleLabel.frame = NSMakeRect(52, 13, 410, 20);
        self.titleLabel.font = [NSFont systemFontOfSize:14.0 weight:NSFontWeightMedium];
        self.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:self.titleLabel];

        self.subLabel = [NSTextField labelWithString:@""];
        self.subLabel.frame = NSMakeRect(468, 14, 115, 16);
        self.subLabel.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightRegular];
        self.subLabel.alignment = NSTextAlignmentRight;
        self.subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:self.subLabel];

        self.keyBadge = [[NSView alloc] initWithFrame:NSMakeRect(594, 12, 54, 20)];
        self.keyBadge.wantsLayer = YES;
        self.keyBadge.layer.cornerRadius = 5.0;
        [self addSubview:self.keyBadge];

        self.keyLabel = [NSTextField labelWithString:@""];
        self.keyLabel.frame = NSMakeRect(0, 2, 54, 16);
        self.keyLabel.font = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightMedium];
        self.keyLabel.alignment = NSTextAlignmentCenter;
        [self.keyBadge addSubview:self.keyLabel];
    }
    return self;
}

- (void)applySelected:(BOOL)selected isCommand:(BOOL)isCmd {
    if (selected) {
        self.layer.backgroundColor = bc_rgba(196, 40, 56, 0.25).CGColor;
        self.layer.borderColor = bc_rgba(232, 76, 90, 0.44).CGColor;
        self.layer.borderWidth = 1.0;
        self.accentBar.hidden = NO;
        self.titleLabel.textColor = bc_rgba(255, 246, 246, 1.0);
        self.subLabel.textColor = bc_rgba(230, 190, 194, 0.72);
        self.keyBadge.layer.backgroundColor = bc_rgba(226, 68, 82, 0.26).CGColor;
        self.keyLabel.textColor = bc_rgba(255, 224, 228, 0.96);
        self.keyLabel.stringValue = [NSString stringWithFormat:@"↩ ⌘%u", self.rowIndex + 1];
    } else {
        self.layer.backgroundColor = NSColor.clearColor.CGColor;
        self.layer.borderWidth = 0.0;
        self.accentBar.hidden = YES;
        self.titleLabel.textColor = bc_rgba(236, 222, 224, 0.92);
        self.subLabel.textColor = bc_rgba(198, 168, 172, 0.46);
        self.keyBadge.layer.backgroundColor = bc_rgba(210, 62, 76, 0.10).CGColor;
        self.keyLabel.textColor = bc_rgba(218, 178, 182, 0.56);
        self.keyLabel.stringValue = [NSString stringWithFormat:@"⌘%u", self.rowIndex + 1];
    }
    self.iconBg.hidden = !isCmd;
    if (isCmd) {
        self.iconView.frame = NSMakeRect(20, 13, 18, 18);
        if (@available(macOS 11.0, *)) {
            self.iconView.contentTintColor = selected ? bc_rgba(255, 168, 176, 1.0) : bc_rgba(226, 118, 128, 0.90);
        }
    } else {
        self.iconView.frame = NSMakeRect(16, 9, 26, 26);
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
            [rv applySelected:((int32_t)i == g_selected) isCommand:(g_result_kinds[i] != 0)];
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
    g_search_field.frame = NSMakeRect(50, headerY + 15, 496, 30);
    g_badge_pill.frame = NSMakeRect(BC_PANEL_W - 116, headerY + 20, 96, 22);
    g_divider_top.frame = NSMakeRect(16, headerY, BC_PANEL_W - 32, 1);

    if (g_droplet_view != nil) {
        g_droplet_view.frame = NSMakeRect(19, headerY + 20, 22, 22);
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
    g_empty_label.frame = NSMakeRect(20, BC_FOOTER_H + 18, BC_PANEL_W - 40, 22);
    g_divider_bottom.frame = NSMakeRect(16, BC_FOOTER_H, BC_PANEL_W - 32, 1);
    g_footer_left.frame = NSMakeRect(30, 9, 300, 16);
    if (g_footer_dot != nil) {
        g_footer_dot.frame = NSMakeRect(18, 14, 6, 6);
    }
    if (g_footer_hints != nil) {
        g_footer_hints.frame = NSMakeRect(BC_PANEL_W - 332, 9, 314, 16);
    }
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
        if (ch == 'q' || ch == 'Q') {
            g_should_stop = 1;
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
    g_should_stop = 1;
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
            g_should_stop = 1;
            bc_emit_event(BC_EV_QUIT, 0);
        });
        dispatch_resume(src);
    }
    return src;
}

static void bc_build_panel(void) {
    CGFloat initH = BC_HEADER_H + BC_LIST_PAD * 2 + BC_ROW_H * BC_MAX_RESULTS + BC_FOOTER_H;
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
    vev.layer.cornerRadius = 18.0;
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

    g_droplet_view = [[BloodCastDropletView alloc] initWithFrame:NSMakeRect(19, initH - 42, 22, 22)];
    [vev addSubview:g_droplet_view];

    g_search_field = [[NSTextField alloc] initWithFrame:NSMakeRect(50, initH - 47, 496, 30)];
    g_search_field.bordered = NO;
    g_search_field.drawsBackground = NO;
    g_search_field.focusRingType = NSFocusRingTypeNone;
    g_search_field.font = [NSFont systemFontOfSize:21.0 weight:NSFontWeightRegular];
    g_search_field.textColor = bc_rgba(250, 240, 240, 1.0);
    g_search_field.placeholderAttributedString = [[NSAttributedString alloc]
        initWithString:@"BloodCast"
            attributes:@{
                NSForegroundColorAttributeName: bc_rgba(224, 174, 178, 0.42),
                NSFontAttributeName: [NSFont systemFontOfSize:21.0 weight:NSFontWeightRegular],
            }];
    g_search_field.delegate = g_delegate;
    [vev addSubview:g_search_field];

    g_badge_pill = [[NSView alloc] initWithFrame:NSMakeRect(BC_PANEL_W - 116, initH - 42, 96, 22)];
    g_badge_pill.wantsLayer = YES;
    g_badge_pill.layer.cornerRadius = 6.0;
    g_badge_pill.layer.backgroundColor = bc_rgba(218, 56, 70, 0.14).CGColor;
    g_badge_pill.layer.borderColor = bc_rgba(228, 72, 86, 0.30).CGColor;
    g_badge_pill.layer.borderWidth = 1.0;
    [vev addSubview:g_badge_pill];

    g_badge_label = [NSTextField labelWithString:@"BloodCast"];
    g_badge_label.frame = NSMakeRect(0, 3, 96, 16);
    g_badge_label.font = [NSFont monospacedSystemFontOfSize:11.0 weight:NSFontWeightSemibold];
    g_badge_label.textColor = bc_rgba(238, 126, 136, 0.88);
    g_badge_label.alignment = NSTextAlignmentCenter;
    [g_badge_pill addSubview:g_badge_label];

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

    g_empty_label = [NSTextField labelWithString:@"No matching apps or commands"];
    g_empty_label.font = [NSFont systemFontOfSize:13.0 weight:NSFontWeightRegular];
    g_empty_label.textColor = bc_rgba(214, 174, 178, 0.55);
    g_empty_label.alignment = NSTextAlignmentCenter;
    g_empty_label.hidden = YES;
    [vev addSubview:g_empty_label];

    g_divider_bottom = [[NSView alloc] initWithFrame:NSMakeRect(16, BC_FOOTER_H, BC_PANEL_W - 32, 1)];
    g_divider_bottom.wantsLayer = YES;
    g_divider_bottom.layer.backgroundColor = bc_rgba(218, 60, 74, 0.16).CGColor;
    [vev addSubview:g_divider_bottom];

    g_footer_dot = [[NSView alloc] initWithFrame:NSMakeRect(18, 14, 6, 6)];
    g_footer_dot.wantsLayer = YES;
    g_footer_dot.layer.cornerRadius = 3.0;
    g_footer_dot.layer.backgroundColor = bc_rgba(226, 70, 84, 0.92).CGColor;
    [vev addSubview:g_footer_dot];

    g_footer_left = [NSTextField labelWithString:@"BloodCast"];
    g_footer_left.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightMedium];
    g_footer_left.textColor = bc_rgba(218, 182, 186, 0.66);
    [vev addSubview:g_footer_left];

    g_footer_hints = [NSTextField labelWithString:@"↩ Open   ↑↓ Move   ⌘1-8 Jump   ⎋ Esc"];
    g_footer_hints.font = [NSFont systemFontOfSize:11.0 weight:NSFontWeightRegular];
    g_footer_hints.textColor = bc_rgba(206, 168, 172, 0.48);
    g_footer_hints.alignment = NSTextAlignmentRight;
    [vev addSubview:g_footer_hints];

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
    NSString *openTitle = [NSString stringWithFormat:@"Open BloodCast%@", suffix];
    NSMenuItem *openItem = [[NSMenuItem alloc] initWithTitle:openTitle action:@selector(menuOpen:) keyEquivalent:@""];
    openItem.target = g_delegate;
    [menu addItem:openItem];

    NSMenuItem *refItem = [[NSMenuItem alloc] initWithTitle:@"Refresh Apps" action:@selector(menuRefresh:) keyEquivalent:@""];
    refItem.target = g_delegate;
    [menu addItem:refItem];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *quitItem = [[NSMenuItem alloc] initWithTitle:@"Quit BloodCast" action:@selector(menuQuit:) keyEquivalent:@""];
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
    if (g_should_stop) {
        return 0;
    }
    while (!g_should_stop && !g_has_pending_event) {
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
    if (g_should_stop) {
        out_ev->kind = BC_EV_QUIT;
        return 0;
    }
    @autoreleasepool {
        out_ev->kind = g_pending_event;
        out_ev->row_index = g_pending_row;
        g_has_pending_event = 0;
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

void bc_ui_render_results(uint64_t elapsed_ns, uint64_t total_items, uint32_t is_search) {
    @autoreleasepool {
        if (g_selected >= (int32_t)g_result_count) {
            g_selected = 0;
        }
        for (uint32_t i = 0; i < g_result_count; i++) {
            BloodCastRowView *rv = g_row_views[i];
            NSString *name = g_result_names[i];
            NSString *target = g_result_targets[i];
            rv.titleLabel.stringValue = name;
            if (g_result_kinds[i] == 0) {
                rv.subLabel.stringValue = @"Application";
            } else if (g_result_kinds[i] == 1) {
                rv.subLabel.stringValue = @"Command";
            } else {
                rv.subLabel.stringValue = @"File";
            }
            rv.iconView.image = bc_icon_for_result(g_result_kinds[i], target);
        }
        bc_refresh_selection_visuals();

        if (is_search != 0) {
            double us = (double)elapsed_ns / 1000.0;
            g_badge_label.stringValue = [NSString stringWithFormat:@"%.1f µs", us];
            g_footer_left.stringValue = [NSString stringWithFormat:@"BloodCast · %u of %llu", g_result_count, (unsigned long long)total_items];
        } else {
            g_badge_label.stringValue = @"BloodCast";
            g_footer_left.stringValue = [NSString stringWithFormat:@"BloodCast · %llu items", (unsigned long long)total_items];
        }

        CGFloat listH = g_result_count > 0 ? ((CGFloat)g_result_count * BC_ROW_H + BC_LIST_PAD * 2) : 58.0;
        g_empty_label.hidden = (g_result_count > 0);
        CGFloat totalH = BC_HEADER_H + listH + BC_FOOTER_H;
        bc_position_panel_for_height(totalH);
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

int32_t bc_ui_open_app(const uint8_t *path_ptr, size_t path_len) {
    if (path_ptr == NULL || path_len == 0) {
        return -1;
    }
    @autoreleasepool {
        NSString *path = [[NSString alloc] initWithBytes:path_ptr length:path_len encoding:NSUTF8StringEncoding];
        if (path == nil || path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return -2;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        NSWorkspaceOpenConfiguration *cfg = [NSWorkspaceOpenConfiguration configuration];
        cfg.activates = YES;
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:url configuration:cfg completionHandler:nil];
    }
    return 0;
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

void bc_ui_shutdown(void) {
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
    g_initialized = 0;
}
