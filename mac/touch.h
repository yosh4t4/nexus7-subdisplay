#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#define TOUCH_KEY @"touch"  // user default, off until it is turned on in the menu
enum { TOUCH_DOWN = 1, TOUCH_MOVE = 2, TOUCH_UP = 3, TOUCH_RIGHT = 4, TOUCH_SCROLL = 5 };
// Turns the tablet's gestures into mouse events on one display. Main thread only.
@interface Touch : NSObject
@property(nonatomic) BOOL test;  // print the events instead of posting them; needs no permission
// at = position, by = scroll distance; each is two 32-bit numbers (x, y) in 1/65535 of the display's width and height.
- (void)action:(uint32_t)action at:(uint64_t)at by:(uint64_t)by display:(CGDirectDisplayID)display;
- (void)lift;  // releases the button if it is still down
@end
