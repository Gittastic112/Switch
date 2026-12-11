#import <AppKit/AppKit.h>
#import <errno.h>
#import <fcntl.h>
#import <sys/stat.h>
#import <unistd.h>

// Anchor writes to a direct, owner-private trial directory under the user's temp root.
static int openTrialDirectory(NSArray<NSString *> *args) {
    NSUInteger index = [args indexOfObject:@"--live-dir"];
    if (index == NSNotFound || index + 1 >= args.count) return -1;
    NSString *path = args[index + 1];
    if (![path isAbsolutePath]) return -1;
    NSString *name = path.lastPathComponent;
    NSString *prefix = @"SwitchTrial-";
    if (![name hasPrefix:prefix]) return -1;
    NSString *suffix = [name substringFromIndex:prefix.length];
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:suffix];
    if (!uuid || [uuid.UUIDString caseInsensitiveCompare:suffix] != NSOrderedSame) return -1;

    NSString *root = NSFileManager.defaultManager.temporaryDirectory.URLByResolvingSymlinksInPath.path;
    NSString *parent = path.stringByDeletingLastPathComponent.stringByResolvingSymlinksInPath;
    if (![parent isEqualToString:root]) return -1;
    const int flags = O_DIRECTORY | O_NOFOLLOW | O_RDONLY | O_CLOEXEC;
    int rootFD = open(root.fileSystemRepresentation, flags);
    if (rootFD < 0) return -1;
    int fd = openat(rootFD, name.fileSystemRepresentation, flags);
    close(rootFD);
    if (fd < 0) return -1;
    struct stat status;
    if (fstat(fd, &status) == 0 && status.st_uid == getuid() && (status.st_mode & 0777) == 0700) return fd;
    close(fd);
    return -1;
}

static BOOL writeAll(int fd, NSData *data) {
    const unsigned char *bytes = data.bytes;
    size_t left = data.length;
    while (left > 0) {
        ssize_t written = write(fd, bytes, left);
        if (written < 0 && errno == EINTR) continue;
        if (written <= 0) return NO;
        bytes += written;
        left -= (size_t)written;
    }
    return YES;
}

@interface FixtureApplication : NSApplication
@end

@implementation FixtureApplication
// These bundles create their windows in code and have no document controller or nib.
- (NSArray *)accessibilityWindows {
    NSMutableArray *result = [NSMutableArray array];
    for (NSWindow *window in self.windows) {
        if ([window.identifier hasPrefix:@"SwitchFixture."]) [result addObject:window];
    }
    return result;
}

- (id)accessibilityFocusedWindow { return self.keyWindow; }
- (id)accessibilityMainWindow { return self.mainWindow; }
@end

@interface Fixture : NSObject <NSApplicationDelegate>
- (instancetype)initWithDirectory:(int)directory group:(NSString *)group;
@end

@implementation Fixture {
    int _dir, _journal;
    NSString *_group, *_stateName, *_pendingName;
    NSMapTable<NSWindow *, NSString *> *_labels;
    NSString *_lastState;
    NSInteger _sequence;
    NSTimer *_timer;
}

- (instancetype)initWithDirectory:(int)directory group:(NSString *)group {
    self = [super init];
    if (!self) return nil;
    _dir = directory;
    _group = [group copy];
    _stateName = [group stringByAppendingString:@".json"];
    _pendingName = [NSString stringWithFormat:@".%@-%d.pending", group, getpid()];
    _labels = [NSMapTable strongToStrongObjectsMapTable];
    NSString *journal = [group stringByAppendingString:@".events.jsonl"];
    _journal = openat(_dir, journal.fileSystemRepresentation,
                      O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (_journal < 0) return nil;
    return self;
}

- (void)addWindow:(NSString *)label at:(NSPoint)point {
    NSRect frame = NSMakeRect(point.x, point.y, 290, 140);
    NSWindow *window = [[NSWindow alloc] initWithContentRect:frame
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                  NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:NO];
    window.identifier = [@"SwitchFixture." stringByAppendingString:label];
    window.title = [@"Switch test window " stringByAppendingString:label];
    window.releasedWhenClosed = NO;
    NSTextField *text = [NSTextField labelWithString:label];
    text.font = [NSFont boldSystemFontOfSize:46];
    text.alignment = NSTextAlignmentCenter;
    text.frame = NSMakeRect(0, 48, 290, 64);
    text.autoresizingMask = NSViewWidthSizable;
    [window.contentView addSubview:text];
    NSTextField *caption = [NSTextField labelWithString:@"Temporary window for the Switch live test"];
    caption.font = [NSFont systemFontOfSize:12];
    caption.alignment = NSTextAlignmentCenter;
    caption.frame = NSMakeRect(0, 27, 290, 20);
    caption.autoresizingMask = NSViewWidthSizable;
    [window.contentView addSubview:caption];
    [_labels setObject:label forKey:window];
    [window makeKeyAndOrderFront:nil];
}

- (void)record {
    BOOL active = NSApp.isActive;
    NSWindow *window = NSApp.keyWindow;
    NSString *key = active && window ? [_labels objectForKey:window] : nil;
    NSString *fingerprint = [NSString stringWithFormat:@"%d/%@", active, key ?: @""];
    if ([_lastState isEqualToString:fingerprint]) return;
    // Inspect the local AppKit objects, independently of Switch's client-side AX queries.
    NSArray *exported = NSApp.accessibilityWindows;
    NSMutableDictionary *roles = [NSMutableDictionary dictionary];
    for (NSWindow *ownWindow in _labels.keyEnumerator) {
        roles[[_labels objectForKey:ownWindow]] = @{
            @"role": ownWindow.accessibilityRole ?: (id)NSNull.null,
            @"subrole": ownWindow.accessibilitySubrole ?: (id)NSNull.null
        };
    }
    NSDictionary *entry = @{@"active": @(active), @"key": key ?: (id)NSNull.null,
        @"sequence": @(_sequence + 1), @"time": @(NSDate.date.timeIntervalSince1970), @"pid": @(getpid()),
        @"accessibilityWindowCount": exported ? @(exported.count) : (id)NSNull.null, @"ownWindowRoles": roles};
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:entry options:0 error:NULL] mutableCopy];
    if (!line) return;
    [line appendBytes:"\n" length:1];
    int pending = openat(_dir, _pendingName.fileSystemRepresentation,
                         O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0600);
    if (pending < 0) return;
    BOOL wrote = writeAll(pending, line);
    close(pending);
    if (!wrote || renameat(_dir, _pendingName.fileSystemRepresentation, _dir,
                          _stateName.fileSystemRepresentation) != 0) {
        unlinkat(_dir, _pendingName.fileSystemRepresentation, 0);
        return;
    }
    if (!writeAll(_journal, line)) { [NSApp terminate:nil]; return; }
    _lastState = fingerprint;
    ++_sequence;
}

- (void)observeFocus:(NSNotification *)note { [self record]; }

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    NSRect screen = (NSScreen.mainScreen ?: NSScreen.screens.firstObject).visibleFrame;
    CGFloat x = NSMinX(screen) + 70;
    CGFloat y = MAX(NSMinY(screen) + 80, NSMaxY(screen) - 275);
    if ([_group isEqualToString:@"A"]) {
        [self addWindow:@"A2" at:NSMakePoint(x + 55, y - 105)];
        [self addWindow:@"A1" at:NSMakePoint(x, y)];
    } else {
        [self addWindow:@"B1" at:NSMakePoint(MIN(x + 345, NSMaxX(screen) - 300), y - 55)];
    }
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    for (NSString *name in @[NSWindowDidBecomeKeyNotification, NSWindowDidResignKeyNotification,
                              NSApplicationDidBecomeActiveNotification, NSApplicationDidResignActiveNotification]) {
        [center addObserver:self selector:@selector(observeFocus:) name:name object:nil];
    }
    [self record];
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.10 repeats:YES block:^(NSTimer *timer) {
        struct stat status;
        if (fstatat(self->_dir, "stop-fixtures", &status, AT_SYMLINK_NOFOLLOW) == 0 &&
            S_ISREG(status.st_mode) && status.st_uid == getuid()) {
            [NSApp terminate:nil];
        } else {
            [self record];
        }
    }];
}

- (void)applicationWillTerminate:(NSNotification *)note {
    [_timer invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
    close(_journal);
}
@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        int directory = openTrialDirectory(NSProcessInfo.processInfo.arguments);
        if (directory < 0) return 64;
        NSString *bundle = NSBundle.mainBundle.bundleIdentifier;
        NSString *group = [bundle isEqualToString:@"local.macproductivity.SwitchFixtureA"] ? @"A" :
                          [bundle isEqualToString:@"local.macproductivity.SwitchFixtureB"] ? @"B" : nil;
        if (!group) { close(directory); return 64; }
        NSApplication *app = FixtureApplication.sharedApplication;
        if (![app isKindOfClass:FixtureApplication.class]) { close(directory); return 66; }
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        Fixture * __attribute__((objc_precise_lifetime)) fixture = [[Fixture alloc] initWithDirectory:directory group:group];
        if (!fixture) { close(directory); return 65; }
        app.delegate = fixture;
        [app run];
        close(directory);
        return 0;
    }
}
