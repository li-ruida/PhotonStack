// Capture only our own Tk content views, without reading the system screen.
#import <AppKit/AppKit.h>

int isolateWorkspace(void) {
    return NSApp.activationPolicy == NSApplicationActivationPolicyProhibited ||
           [NSApp setActivationPolicy:NSApplicationActivationPolicyProhibited];
}

int saveWindow(const char *title, const char *path) {
    @autoreleasepool {
        NSString *name = [NSString stringWithUTF8String:title];
        for (NSWindow *window in NSApp.windows) {
            if (![window.title isEqualToString:name]) continue;
            NSView *view = window.contentView;
            NSBitmapImageRep *bitmap = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
            if (!bitmap) return 2;
            [view cacheDisplayInRect:view.bounds toBitmapImageRep:bitmap];
            NSData *data = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            return [data writeToFile:[NSString stringWithUTF8String:path]
                             options:NSDataWritingWithoutOverwriting error:NULL] ? 0 : 3;
        }
    }
    return 1;
}
