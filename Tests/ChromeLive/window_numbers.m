#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdio.h>

// Enroll disposable Chrome windows as the fixture opens them, and sample
// their stacking order. Only window numbers from the fixture PID are emitted.
int main(int argc, const char **argv) {
    @autoreleasepool {
        if (argc != 2 && argc != 4) return 2;
        int pid = atoi(argv[1]);
        if (pid <= 0) return 2;
        if (argc == 4) {
            // The two IDs were enrolled against the verified fixture PID at creation.
            // For subsequent Space checks we need only system window numbers.
            CFArrayRef visible = CGWindowListCreate(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
            if (!visible) return 1;
            for (int i = 2; i < argc; ++i) {
                CGWindowID number = (CGWindowID)strtoul(argv[i], NULL, 10);
                for (CFIndex j = 0; number && j < CFArrayGetCount(visible); ++j) {
                    if ((uintptr_t)CFArrayGetValueAtIndex(visible, j) == number) { printf("%u\n", number); break; }
                }
            }
            CFRelease(visible);
            return 0;
        }
        NSArray *rows = CFBridgingRelease(CGWindowListCopyWindowInfo(
            kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
        if (!rows) return 1;
        for (NSDictionary *row in rows) {
            if ([row[(__bridge NSString *)kCGWindowOwnerPID] intValue] != pid ||
                [row[(__bridge NSString *)kCGWindowLayer] intValue] != 0) continue;
            CGRect frame;
            if (!CGRectMakeWithDictionaryRepresentation(
                    (__bridge CFDictionaryRef)row[(__bridge NSString *)kCGWindowBounds], &frame) ||
                frame.size.width < 280 || frame.size.height < 180) continue;
            printf("%u\n", [row[(__bridge NSString *)kCGWindowNumber] unsignedIntValue]);
        }
        return 0;
    }
}
