#import "resolution.h"

// The standard one has sharp text (2 pixels per point) unless little would fit. The largest is the screen's own pixels: more would only blur.
NSArray<NSValue *> *resolutions(int w, int h, NSUInteger *standard) {
  static const double steps[3][5] = {{2.5, 2, 1.5, 1.25, 1}, {2, 1.75, 1.5, 1.25, 1}, {1.5, 1.25, 1}}, usual[3] = {2, 1.5, 1};
  int lng = MAX(w, h), sht = MIN(w, h), k = 0; while (k < 2 && (lround(lng / usual[k]) < 1100 || lround(sht / usual[k]) < 600)) k++;
  NSMutableArray *all = [NSMutableArray new];
  for (int i = 0; i < 5 && steps[k][i]; i++) {
    double d = steps[k][i]; NSSize z = NSMakeSize((int)lround(w / d) & ~1, (int)lround(h / d) & ~1);
    if (d != usual[k] && (MAX(z.width, z.height) < 800 || MIN(z.width, z.height) < 480)) continue;  // too small for the Mac's windows
    if (d == usual[k] && standard) *standard = all.count;
    [all addObject:[NSValue valueWithSize:z]];
  }
  return all;
}
NSString *screenKey(NSString *serial) { return [@"screen " stringByAppendingString:serial]; }
NSString *modeKey(NSString *serial, int w, int h) { return [NSString stringWithFormat:@"mode %@ %dx%d", serial, w, h]; }
NSString *savedMode(NSString *serial, int w, int h) {
  NSUserDefaults *u = NSUserDefaults.standardUserDefaults;
  return [u stringForKey:modeKey(serial, w, h)] ?: [u stringForKey:[NSString stringWithFormat:@"mode %dx%d", w, h]];  // the second is from before devices were told apart
}
