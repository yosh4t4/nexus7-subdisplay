// Touches from the tablet -> mouse events. Only clicks, drags and scrolling, only inside the virtual display, and never keys.
#import "touch.h"
#import <AppKit/AppKit.h>

@implementation Touch { CGEventSourceRef _src; BOOL _down, _told; CGPoint _at, _lastDown; int64_t _clicks; NSTimeInterval _lastTime; double _restX, _restY; }

- (BOOL)allowed {
  if (_test) return YES;
  if (![NSUserDefaults.standardUserDefaults boolForKey:TOUCH_KEY]) return NO;
  if (AXIsProcessTrusted()) return YES;  // CGPreflightPostEventAccess keeps its first answer until the app restarts
  if (!_told) { _told = YES; printf("touch: the accessibility permission is missing\n"); fflush(stdout); }
  return NO;
}
- (void)post:(CGEventRef)e {
  if (!e) return; CGPoint p = CGEventGetLocation(e);
  if (_test) { printf("touch-test type=%d at %.1f,%.1f\n", CGEventGetType(e), p.x, p.y); fflush(stdout); } else CGEventPost(kCGHIDEventTap, e);
  CFRelease(e);
}
- (void)mouse:(CGEventType)t button:(CGMouseButton)b clicks:(int64_t)n {
  CGEventRef e = CGEventCreateMouseEvent(_src, t, _at, b); if (e) CGEventSetIntegerValueField(e, kCGMouseEventClickState, n); [self post:e];
}
- (void)action:(uint32_t)action at:(uint64_t)at by:(uint64_t)by display:(CGDirectDisplayID)display {
  BOOL starts = action == TOUCH_DOWN || action == TOUCH_RIGHT || action == TOUCH_SCROLL;
  if (starts ? ![self allowed] : !_down) return;
  CGRect r = CGDisplayBounds(display); if (r.size.width < 2 || r.size.height < 2) return;
  if (!_src) { _src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState); if (_src) CGEventSourceSetLocalEventsSuppressionInterval(_src, 0); }  // do not freeze the real mouse
  double x = MIN((uint32_t)(at >> 32), 65535u) / 65535.0, y = MIN((uint32_t)at, 65535u) / 65535.0;
  CGPoint p = CGPointMake(r.origin.x + MIN(x * r.size.width, r.size.width - 1), r.origin.y + MIN(y * r.size.height, r.size.height - 1));
  if (starts) { [self lift]; _at = p; if (action != TOUCH_SCROLL) [self mouse:kCGEventMouseMoved button:kCGMouseButtonLeft clicks:0]; }
  _at = p;
  switch (action) {
    case TOUCH_DOWN: {
      NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
      _clicks = now - _lastTime < NSEvent.doubleClickInterval && hypot(p.x - _lastDown.x, p.y - _lastDown.y) < 24 ? _clicks + 1 : 1;
      _lastTime = now; _lastDown = p; _down = YES; [self mouse:kCGEventLeftMouseDown button:kCGMouseButtonLeft clicks:_clicks]; break;
    }
    case TOUCH_MOVE: [self mouse:kCGEventLeftMouseDragged button:kCGMouseButtonLeft clicks:_clicks]; break;
    case TOUCH_UP: [self lift]; break;
    case TOUCH_RIGHT:
      [self mouse:kCGEventRightMouseDown button:kCGMouseButtonRight clicks:1]; [self mouse:kCGEventRightMouseUp button:kCGMouseButtonRight clicks:1]; break;
    case TOUCH_SCROLL: {  // the content follows the fingers
      double dx = MAX(-1, MIN(1, (int32_t)(by >> 32) / 65535.0)) * r.size.width + _restX, dy = MAX(-1, MIN(1, (int32_t)by / 65535.0)) * r.size.height + _restY;
      int ix = (int)dx, iy = (int)dy; _restX = dx - ix; _restY = dy - iy; if (!ix && !iy) return;
      CGEventRef e = CGEventCreateScrollWheelEvent(_src, kCGScrollEventUnitPixel, 2, iy, ix); if (e) CGEventSetLocation(e, p);
      if (hypot(p.x - [self cursor].x, p.y - [self cursor].y) > 1) [self mouse:kCGEventMouseMoved button:kCGMouseButtonLeft clicks:0];  // scrolling goes to the window under the pointer
      [self post:e]; break;
    }
  }
}
- (CGPoint)cursor { CGEventRef e = CGEventCreate(NULL); CGPoint p = e ? CGEventGetLocation(e) : CGPointZero; if (e) CFRelease(e); return p; }
- (void)lift { if (_down) { _down = NO; [self mouse:kCGEventLeftMouseUp button:kCGMouseButtonLeft clicks:_clicks]; } }
@end
