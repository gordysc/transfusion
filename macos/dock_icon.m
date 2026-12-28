#import <AppKit/AppKit.h>

// Replaces the generic "exec" Dock icon macOS gives executables outside an app bundle.
void transfusion_set_dock_icon(const uint8_t *path, size_t len) {
    NSString *file = [[NSString alloc] initWithBytes:path length:len encoding:NSUTF8StringEncoding];
    NSImage *image = file ? [[NSImage alloc] initWithContentsOfFile:file] : nil;
    if (image) NSApplication.sharedApplication.applicationIconImage = image;
}
