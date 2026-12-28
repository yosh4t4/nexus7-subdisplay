#import <AppKit/AppKit.h>
// The resolutions to choose from, shared by the menu and the display, which run in two processes. The choice itself is kept in the user defaults.
#define SHOWN_KEY @"shown"                               // the serial of the device used last
#define RESOLUTION_CHANGED @"local.subdisplay.resolution"  // the menu tells the running display to read its choice again
enum { VENDOR = 0x4c81 };                                // of the virtual display; macOS remembers its position by this, so never change it
NSArray<NSValue *> *resolutions(int w, int h, NSUInteger *standard);  // in points, from the largest text to the most space
NSString *screenKey(NSString *serial);                   // -> "width x height" of the screen the device had last, in pixels
NSString *modeKey(NSString *serial, int w, int h);       // -> "points wide x points high x pixels wide"
NSString *savedMode(NSString *serial, int w, int h);     // nil if nothing was chosen
