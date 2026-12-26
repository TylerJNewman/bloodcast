#import "mac/bc_internal.h"

const char *const BC_APP_DIRS[] = {
    "/Applications",
    "/System/Applications",
    "/System/Applications/Utilities",
    "/Applications/Utilities",
    NULL
};

static NSString *const BC_FINDER_PATH = @"/System/Library/CoreServices/Finder.app";
static const NSUInteger BC_MAX_APP_NAMES = 7;
static const int64_t BC_FOCUS_SETTLE_NS = 250 * (int64_t)NSEC_PER_MSEC;
static const int64_t BC_RUNNING_DEBOUNCE_NS = 60 * (int64_t)NSEC_PER_MSEC;

static pthread_mutex_t g_names_mu = PTHREAD_MUTEX_INITIALIZER;
static NSData *g_names_blob = nil;
static NSDictionary<NSString *, NSString *> *g_path_by_bundle_id = nil;
static NSSet<NSString *> *g_known_paths = nil;
static NSMutableDictionary<NSString *, NSArray *> *g_name_cache = nil;

static NSMutableArray<NSNumber *> *g_mru_pids = nil;
static NSMutableArray *g_app_observers = nil;
static dispatch_queue_t g_running_queue = nil;
static NSArray<NSArray *> *g_running_apps = nil;
static uint64_t g_running_gen = 0;

static NSString *bc_clean_app_name(id raw) {
    if (![raw isKindOfClass:[NSString class]]) {
        return nil;
    }
    NSString *s = [(NSString *)raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s.lowercaseString hasSuffix:@".app"]) {
        s = [s substringToIndex:s.length - 4];
    }
    if (s.length == 0 || s.length > 128 ||
        [s rangeOfCharacterFromSet:[NSCharacterSet controlCharacterSet]].location != NSNotFound) {
        return nil;
    }
    return s;
}

static void bc_add_app_name(NSMutableArray<NSString *> *names, id raw) {
    NSString *s = bc_clean_app_name(raw);
    if (s == nil || names.count >= BC_MAX_APP_NAMES) {
        return;
    }
    for (NSString *have in names) {
        if ([have caseInsensitiveCompare:s] == NSOrderedSame) {
            return;
        }
    }
    [names addObject:s];
}

static NSArray *bc_describe_app(NSFileManager *fm, NSString *path) {
    struct stat st;
    NSString *plist = [path stringByAppendingPathComponent:@"Contents/Info.plist"];
    NSNumber *stamp = stat(plist.fileSystemRepresentation, &st) == 0
        ? @((int64_t)st.st_mtimespec.tv_sec * 1000000000LL + st.st_mtimespec.tv_nsec)
        : @0;
    NSArray *cached = g_name_cache[path];
    if (cached != nil && [cached[0] isEqual:stamp]) {
        return cached;
    }
    NSDictionary *info = CFBridgingRelease(CFBundleCopyInfoDictionaryInDirectory((__bridge CFURLRef)[NSURL fileURLWithPath:path isDirectory:YES]));
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    bc_add_app_name(names, [fm displayNameAtPath:path]);
    bc_add_app_name(names, path.lastPathComponent);
    bc_add_app_name(names, info[@"CFBundleDisplayName"]);
    bc_add_app_name(names, info[@"CFBundleName"]);
    id alternates = info[@"CFBundleAlternateNames"];
    if ([alternates isKindOfClass:[NSArray class]]) {
        for (id alt in (NSArray *)alternates) {
            bc_add_app_name(names, alt);
        }
    }
    id bundle_id = info[@"CFBundleIdentifier"];
    NSArray *entry = @[stamp, [bundle_id isKindOfClass:[NSString class]] ? bundle_id : @"", names];
    g_name_cache[path] = entry;
    return entry;
}

int bc_apps_refresh_names(const char *home) {
    @autoreleasepool {
        NSFileManager *fm = [[NSFileManager alloc] init];
        NSMutableArray<NSString *> *dirs = [NSMutableArray array];
        for (int i = 0; BC_APP_DIRS[i] != NULL; i++) {
            [dirs addObject:@(BC_APP_DIRS[i])];
        }
        NSString *home_s = (home != NULL && home[0] != '\0') ? [NSString stringWithUTF8String:home] : nil;
        if (home_s != nil) {
            [dirs addObject:[home_s stringByAppendingPathComponent:@"Applications"]];
        }
        NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithObject:BC_FINDER_PATH];
        for (NSString *dir in dirs) {
            for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                if ([item hasSuffix:@".app"] && ![item hasPrefix:@"."]) {
                    [paths addObject:[dir stringByAppendingPathComponent:item]];
                }
            }
        }
        if (g_name_cache == nil) {
            g_name_cache = [NSMutableDictionary dictionary];
        }
        NSMutableString *out = [NSMutableString string];
        NSMutableDictionary<NSString *, NSString *> *by_id = [NSMutableDictionary dictionary];
        for (NSString *path in paths) {
            if (atomic_load(&g_should_stop)) {
                return 0;
            }
            @autoreleasepool {
                NSArray *entry = bc_describe_app(fm, path);
                NSString *bundle_id = entry[1];
                NSArray<NSString *> *names = entry[2];
                if (bundle_id.length > 0 && by_id[bundle_id] == nil) {
                    by_id[bundle_id] = path;
                }
                if (names.count > 0) {
                    [out appendFormat:@"%@\t%@\n", path, [names componentsJoinedByString:@"\t"]];
                }
            }
        }
        NSData *blob = [out dataUsingEncoding:NSUTF8StringEncoding];
        pthread_mutex_lock(&g_names_mu);
        int changed = (g_names_blob == nil || ![g_names_blob isEqualToData:blob]) ? 1 : 0;
        g_names_blob = blob;
        g_path_by_bundle_id = [by_id copy];
        g_known_paths = [NSSet setWithArray:paths];
        pthread_mutex_unlock(&g_names_mu);
        return changed;
    }
}

static uint64_t bc_copy_data(NSData *data, uint8_t *buf, size_t cap) {
    if (data == nil || buf == NULL || data.length == 0 || data.length > cap) {
        return 0;
    }
    memcpy(buf, data.bytes, data.length);
    return (uint64_t)data.length;
}

uint64_t bc_ui_app_names_copy(uint8_t *buf_ptr, size_t buf_cap) {
    pthread_mutex_lock(&g_names_mu);
    NSData *blob = g_names_blob;
    pthread_mutex_unlock(&g_names_mu);
    return bc_copy_data(blob, buf_ptr, buf_cap);
}

static void bc_note_active_app(NSRunningApplication *app) {
    if (app == nil || app.processIdentifier <= 0 || app.processIdentifier == getpid() || g_mru_pids == nil) {
        return;
    }
    NSNumber *pid = @(app.processIdentifier);
    [g_mru_pids removeObject:pid];
    [g_mru_pids insertObject:pid atIndex:0];
}

static NSArray<NSArray *> *bc_read_running_apps(void) {
    NSMutableArray<NSArray *> *apps = [NSMutableArray array];
    for (NSRunningApplication *app in [NSWorkspace sharedWorkspace].runningApplications) {
        if (app.activationPolicy == NSApplicationActivationPolicyRegular && !app.isTerminated) {
            [apps addObject:@[@(app.processIdentifier), app.bundleURL.path ?: @"", app.bundleIdentifier ?: @""]];
        }
    }
    return apps;
}

static void bc_running_apps_changed(void) {
    if (g_running_queue == nil) {
        return;
    }
    uint64_t gen = ++g_running_gen;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, BC_RUNNING_DEBOUNCE_NS), dispatch_get_main_queue(), ^{
        if (gen != g_running_gen || g_running_queue == nil) {
            return;
        }
        dispatch_async(g_running_queue, ^{
            @autoreleasepool {
                NSArray<NSArray *> *apps = bc_read_running_apps();
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (gen == g_running_gen) {
                        g_running_apps = apps;
                    }
                });
            }
        });
    });
}

void bc_apps_track_start(void) {
    if (g_app_observers != nil) {
        return;
    }
    g_app_observers = [NSMutableArray array];
    g_running_queue = dispatch_queue_create("com.tylerjnewman.claret.running-apps",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0));
    g_mru_pids = [NSMutableArray array];
    NSWorkspace *ws = [NSWorkspace sharedWorkspace];
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    for (NSDictionary *w in windows.reverseObjectEnumerator) {
        if ([w[(__bridge NSString *)kCGWindowLayer] intValue] == 0) {
            bc_note_active_app([NSRunningApplication runningApplicationWithProcessIdentifier:[w[(__bridge NSString *)kCGWindowOwnerPID] intValue]]);
        }
    }
    bc_note_active_app(ws.frontmostApplication);
    [g_app_observers addObject:[ws.notificationCenter
        addObserverForName:NSWorkspaceDidActivateApplicationNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, BC_FOCUS_SETTLE_NS), dispatch_get_main_queue(), ^{
            if (app.isActive) {
                bc_note_active_app(app);
            }
        });
        bc_running_apps_changed();
    }]];
    [g_app_observers addObject:[ws.notificationCenter
        addObserverForName:NSWorkspaceDidLaunchApplicationNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        (void)note;
        bc_running_apps_changed();
    }]];
    [g_app_observers addObject:[ws.notificationCenter
        addObserverForName:NSWorkspaceDidTerminateApplicationNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        NSRunningApplication *app = note.userInfo[NSWorkspaceApplicationKey];
        NSNumber *gone = @(app.processIdentifier);
        [g_mru_pids removeObject:gone];
        g_running_apps = [g_running_apps filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSArray *entry, NSDictionary *vars) {
            (void)vars;
            return ![entry[0] isEqual:gone];
        }]];
        bc_running_apps_changed();
    }]];
    bc_running_apps_changed();
}

uint64_t bc_ui_running_apps_copy(uint8_t *buf_ptr, size_t buf_cap) {
    if (g_mru_pids == nil) {
        return 0;
    }
    @autoreleasepool {
        pthread_mutex_lock(&g_names_mu);
        NSDictionary<NSString *, NSString *> *by_id = g_path_by_bundle_id;
        NSSet<NSString *> *known = g_known_paths;
        pthread_mutex_unlock(&g_names_mu);

        NSRunningApplication *front = [NSWorkspace sharedWorkspace].frontmostApplication;
        NSNumber *current = front != nil && front.processIdentifier > 0 && front.processIdentifier != getpid()
            ? @(front.processIdentifier)
            : g_mru_pids.firstObject;
        NSMutableDictionary<NSNumber *, NSArray *> *live = [NSMutableDictionary dictionary];
        NSMutableArray<NSNumber *> *order = [NSMutableArray array];
        if (g_running_apps == nil) {
            g_running_apps = bc_read_running_apps();
        }
        for (NSArray *app in g_running_apps) {
            NSNumber *pid = app[0];
            live[pid] = app;
            if (![g_mru_pids containsObject:pid]) {
                [order addObject:pid];
            }
        }
        NSUInteger seen_count = 0;
        for (NSNumber *pid in g_mru_pids) {
            if (live[pid] != nil) {
                [order insertObject:pid atIndex:seen_count++];
            }
        }
        if (current != nil && live[current] != nil) {
            [order removeObject:current];
            [order insertObject:current atIndex:0];
        }
        NSMutableOrderedSet<NSString *> *paths = [NSMutableOrderedSet orderedSet];
        if (current != nil && live[current] == nil) {
            [paths addObject:@"-"];
        }
        for (NSNumber *pid in order) {
            NSString *path = live[pid][1];
            if (known != nil && ![known containsObject:path]) {
                path = by_id[live[pid][2]];
            }
            if (path != nil || [pid isEqual:current]) {
                [paths addObject:path ?: @"-"];
            }
        }
        NSString *joined = [paths.array componentsJoinedByString:@"\n"];
        return bc_copy_data([joined dataUsingEncoding:NSUTF8StringEncoding], buf_ptr, buf_cap);
    }
}

void bc_apps_shutdown(void) {
    for (id obs in g_app_observers) {
        [[NSWorkspace sharedWorkspace].notificationCenter removeObserver:obs];
    }
    g_app_observers = nil;
    g_running_queue = nil;
    g_running_apps = nil;
    g_mru_pids = nil;
}
