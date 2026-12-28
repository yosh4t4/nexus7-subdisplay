// The menu bar icon. Its menu turns the display on and off (subdisplay.sh start / stop).
// The display itself runs in a second instance of this app, started with --serial.
#import "control.h"
#import "resolution.h"
#import "run.h"
#import "touch.h"
#import <sys/sysctl.h>

static BOOL isDisplay(pid_t pid) {
  int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid}; size_t n = 0; if (sysctl(mib, 3, NULL, &n, NULL, 0) || !n) return NO;
  NSMutableData *d = [NSMutableData dataWithLength:n]; if (sysctl(mib, 3, d.mutableBytes, &n, NULL, 0)) return NO;
  return memmem(d.bytes, n, "\0--serial", 10) != NULL;
}
static BOOL running(BOOL display) {
  for (NSRunningApplication *a in [NSRunningApplication runningApplicationsWithBundleIdentifier:NSBundle.mainBundle.bundleIdentifier])
    if (a.processIdentifier != getpid() && !a.terminated && isDisplay(a.processIdentifier) == display) return YES;
  return NO;
}
void openControl(void) {
  if (running(NO)) return;
  NSWorkspaceOpenConfiguration *c = [NSWorkspaceOpenConfiguration configuration]; c.createsNewApplicationInstance = YES; c.activates = NO;
  [NSWorkspace.sharedWorkspace openApplicationAtURL:NSBundle.mainBundle.bundleURL configuration:c completionHandler:nil];
}

// A Mac display with a tablet in front of it, like the app icon; the tablet is filled while the display is on.
NSImage *barIcon(BOOL on) {
  NSImage *i = [NSImage imageWithSize:NSMakeSize(22, 16) flipped:NO drawingHandler:^BOOL(NSRect r) {
    NSBezierPath *(^box)(CGFloat, CGFloat, CGFloat, CGFloat, CGFloat) = ^(CGFloat x, CGFloat y, CGFloat w, CGFloat h, CGFloat c) { return [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(x, y, w, h) xRadius:c yRadius:c]; };
    [NSColor.blackColor set];
    NSBezierPath *mac = box(1.7, 4.7, 15.6, 10.1, 1.8); mac.lineWidth = 1.4; [mac stroke];
    [box(4.6, 1, 6.2, 1.4, .7) fill]; NSRectFill(NSMakeRect(6.8, 2, 1.8, 2.5));
    NSGraphicsContext.currentContext.compositingOperation = NSCompositingOperationClear; [box(11.6, -.4, 10.4, 12.4, 2.6) fill];  // a gap around the tablet
    NSGraphicsContext.currentContext.compositingOperation = NSCompositingOperationSourceOver;
    if (on) [box(13, 1, 7.6, 9.6, 1.7) fill]; else { NSBezierPath *t = box(13.7, 1.7, 6.2, 8.2, 1.3); t.lineWidth = 1.4; [t stroke]; }
    return YES;
  }];
  i.template = YES; i.accessibilityDescription = @"Android端末の拡張画面"; return i;
}

@interface Control () <NSMenuDelegate>
@end
@implementation Control { NSStatusItem *_item; dispatch_source_t _term; BOOL _busy, _turningOn, _ending; NSString *_devices; NSMenuItem *_toggle; }

- (void)applicationDidFinishLaunching:(NSNotification *)n {
  if (running(NO)) exit(0);  // one icon is enough
  _item = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
  NSMenu *m = [NSMenu new]; m.autoenablesItems = NO; m.delegate = self; _item.menu = m;
  signal(SIGTERM, SIG_IGN); _term = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
  dispatch_source_set_event_handler(_term, ^{ [NSApp terminate:nil]; }); dispatch_resume(_term);
  [self refresh];
  [NSRunLoop.mainRunLoop addTimer:[NSTimer timerWithTimeInterval:1 target:self selector:@selector(refresh) userInfo:nil repeats:YES] forMode:NSRunLoopCommonModes];  // also while the menu is open
}

- (void)menuNeedsUpdate:(NSMenu *)m {
  [m removeAllItems]; [m addItemWithTitle:[self state] action:nil keyEquivalent:@""].enabled = NO; [m addItem:NSMenuItem.separatorItem];
  NSMenuItem *t = [m addItemWithTitle:running(YES) ? @"拡張画面をオフにする" : @"拡張画面をオンにする" action:@selector(toggle) keyEquivalent:@""]; t.target = self; t.enabled = !_busy; _toggle = t;
  [self showDevices]; [self findDevices];
  [self addResolutions];
  BOOL touch = [NSUserDefaults.standardUserDefaults boolForKey:TOUCH_KEY], can = AXIsProcessTrusted();
  NSMenuItem *u = [m addItemWithTitle:touch && !can ? @"タッチ操作(許可が必要です)…" : @"タッチ操作" action:@selector(toggleTouch) keyEquivalent:@""]; u.target = self; u.state = touch && can ? NSControlStateValueOn : NSControlStateValueOff;
  [m addItem:NSMenuItem.separatorItem]; [m addItemWithTitle:@"アプリを終了" action:@selector(terminate:) keyEquivalent:@"q"].target = NSApp;
}

// Only one device can be used at a time. With several attached they are listed below the on/off item, and the checked one is used.
// _devices has a line for each: serial, name and "*" if checked. Asking adb may take a moment, so the menu opens with the last answer.
- (void)findDevices { [self script:@[@"devices"] then:^(int st, NSString *out) { if (!st) { self->_devices = out; [self showDevices]; } }]; }
- (void)showDevices {
  NSMenu *m = _item.menu; for (NSMenuItem *i in m.itemArray) if (i.action == @selector(useDevice:)) [m removeItem:i];
  NSMutableArray<NSArray *> *all = [NSMutableArray new]; NSCountedSet *names = [NSCountedSet new];
  for (NSString *l in [_devices componentsSeparatedByString:@"\n"]) { NSArray *f = [l componentsSeparatedByString:@"\t"]; if (f.count == 3) { [all addObject:f]; [names addObject:f[1]]; } }
  NSInteger at = [m indexOfItem:_toggle]; if (all.count < 2 || at < 0) return;
  for (NSArray *f in all) {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:[names countForObject:f[1]] > 1 ? [NSString stringWithFormat:@"%@(%@)", f[1], f[0]] : f[1] action:@selector(useDevice:) keyEquivalent:@""];
    i.target = self; i.representedObject = f[0]; i.indentationLevel = 1; i.state = [f[2] isEqual:@"*"]; i.enabled = !_busy && !running(YES); [m insertItem:i atIndex:++at];
  }
}

// Like "Larger Text … More Space" in the Mac's Display settings. While the display is on this is its present size, however it was
// chosen. While it is off, the choice is for the next start of the checked device and holds for both orientations.
- (NSString *)deviceForResolution {
  if (!running(YES)) for (NSString *l in [_devices componentsSeparatedByString:@"\n"]) { NSArray *f = [l componentsSeparatedByString:@"\t"]; if (f.count == 3 && [f[2] isEqual:@"*"]) return f[0]; }
  return [NSUserDefaults.standardUserDefaults stringForKey:SHOWN_KEY];
}
- (void)addResolutions {
  NSMenuItem *top = [_item.menu addItemWithTitle:@"解像度" action:nil keyEquivalent:@""]; NSMenu *m = [NSMenu new]; m.autoenablesItems = NO; top.submenu = m;
  NSString *serial = [self deviceForResolution], *screen = serial ? [NSUserDefaults.standardUserDefaults stringForKey:screenKey(serial)] : nil; int w = 0, h = 0;
  if (!screen || sscanf(screen.UTF8String, "%dx%d", &w, &h) != 2 || w < 1 || h < 1) { [m addItemWithTitle:@"この端末で一度オンにすると選べます" action:nil keyEquivalent:@""].enabled = NO; return; }
  NSUInteger std = 0, i = 0; NSArray<NSValue *> *all = resolutions(w, h, &std); int nw = all[std].sizeValue.width, nh = all[std].sizeValue.height; BOOL found = NO;
  NSString *saved = savedMode(serial, w, h); if (saved) sscanf(saved.UTF8String, "%dx%d", &nw, &nh);
  if (running(YES)) {
    CGDirectDisplayID ids[32]; uint32_t n = 0; CGGetOnlineDisplayList(32, ids, &n);
    for (uint32_t k = 0; k < n; k++) if (CGDisplayVendorNumber(ids[k]) == VENDOR) { CGDisplayModeRef c = CGDisplayCopyDisplayMode(ids[k]); if (c) { nw = (int)CGDisplayModeGetWidth(c); nh = (int)CGDisplayModeGetHeight(c); CGDisplayModeRelease(c); } }
  }
  for (NSValue *v in all) {
    NSSize z = v.sizeValue; NSString *size = [NSString stringWithFormat:@"%.0f × %.0f", z.width, z.height], *name = i == std ? @"標準" : i == 0 ? @"文字を拡大" : i == all.count - 1 ? @"スペースを拡大" : nil;
    NSMenuItem *t = [m addItemWithTitle:name ? [NSString stringWithFormat:@"%@(%@)", size, name] : size action:@selector(useResolution:) keyEquivalent:@""];
    t.target = self; t.enabled = !_busy; t.representedObject = @[serial, @(w), @(h), @(i++)]; if (z.width == nw && z.height == nh) { found = YES; t.state = NSControlStateValueOn; }
  }
  if (!found) { NSMenuItem *t = [m addItemWithTitle:[NSString stringWithFormat:@"%d × %d(そのほか)", nw, nh] action:nil keyEquivalent:@""]; t.enabled = NO; t.state = NSControlStateValueOn; }
}
- (void)useResolution:(NSMenuItem *)i {
  NSArray *o = i.representedObject; int w = [o[1] intValue], h = [o[2] intValue]; NSUInteger at = [o[3] unsignedIntegerValue]; BOOL on = running(YES);
  for (int turned = 0; turned <= !on; turned++) {
    int sw = turned ? h : w, sh = turned ? w : h; NSSize z = resolutions(sw, sh, NULL)[at].sizeValue;
    [NSUserDefaults.standardUserDefaults setObject:[NSString stringWithFormat:@"%.0fx%.0f", z.width, z.height] forKey:modeKey(o[0], sw, sh)];
  }
  [NSUserDefaults.standardUserDefaults synchronize];  // the display reads it in another process
  if (on) [NSDistributedNotificationCenter.defaultCenter postNotificationName:RESOLUTION_CHANGED object:nil userInfo:nil deliverImmediately:YES];
}
- (void)useDevice:(NSMenuItem *)i { [self script:@[@"use", i.representedObject] then:^(int st, NSString *out) { [self findDevices]; }]; }
- (void)toggle { if (!_busy && !_ending) [self run:!running(YES) then:^(int st, NSString *out) { [self report:st output:out]; }]; }
// The running display reads the setting at every touch, so nothing needs to be restarted.
- (void)toggleTouch {
  BOOL can = AXIsProcessTrusted(), on = [NSUserDefaults.standardUserDefaults boolForKey:TOUCH_KEY];
  [NSUserDefaults.standardUserDefaults setBool:!(on && can) forKey:TOUCH_KEY]; if (can) return;
  NSAlert *a = [NSAlert new]; a.messageText = @"「アクセシビリティ」の許可が必要です";
  a.informativeText = @"タブレットのタッチでMacをクリックするために使います。設定で「SubDisplay for Android」をオンにしてください。許可がなくても、画面の表示はそのまま使えます。\n\nオンなのに表示されるときは、READMEの「許可が効かなくなったとき」をご覧ください。";
  [a addButtonWithTitle:@"設定を開く"]; [a addButtonWithTitle:@"タッチ操作を使わない"];
  [NSApp activateIgnoringOtherApps:YES];
  if ([a runModal] != NSAlertFirstButtonReturn) { [NSUserDefaults.standardUserDefaults setBool:NO forKey:TOUCH_KEY]; return; }
  AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)@{(__bridge id)kAXTrustedCheckOptionPrompt: @YES});  // adds the app to the list in the settings
  [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]];
}
- (void)run:(BOOL)on then:(void (^)(int, NSString *))then {
  _busy = YES; _turningOn = on; [self refresh];
  [self script:@[on ? @"start" : @"stop"] then:^(int st, NSString *out) { self->_busy = NO; [self refresh]; then(st, out); }];
}
- (void)script:(NSArray<NSString *> *)args then:(void (^)(int, NSString *))then {
  NSString *script = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"subdisplay.sh"];
  // The output goes to a file: a pipe would stay open for as long as an adb server started by the script lives.
  NSString *log = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"subdisplay-%@.txt", NSUUID.UUID.UUIDString]];
  [NSFileManager.defaultManager createFileAtPath:log contents:nil attributes:nil]; NSFileHandle *f = [NSFileHandle fileHandleForWritingAtPath:log];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    int st = runDisclaimed(@"/bin/bash", [@[script] arrayByAddingObjectsFromArray:args], f.fileDescriptor); [f closeFile];
    NSString *out = [NSString stringWithContentsOfFile:log encoding:NSUTF8StringEncoding error:nil] ?: @""; [NSFileManager.defaultManager removeItemAtPath:log error:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ then(st, out); });
  });
}
- (void)report:(int)st output:(NSString *)out {  // subdisplay.sh: 0 ok, 2 needs permission, 3 already running
  if (st == 0 || st == 3 || _ending) return;
  NSAlert *a = [NSAlert new]; BOOL permission = _turningOn && st == 2;
  if (permission) {
    a.messageText = @"「画面収録」の許可が必要です";
    a.informativeText = @"設定で「SubDisplay for Android」をオンにしてから、もう一度メニューバーのアイコンから拡張画面をオンにしてください。\n\nオンなのに表示されるときは、READMEの「許可が効かなくなったとき」をご覧ください。";
    [a addButtonWithTitle:@"設定を開く"]; [a addButtonWithTitle:@"閉じる"];
  } else {
    out = [out stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    a.messageText = _turningOn ? @"拡張画面をオンにできませんでした" : @"拡張画面をオフにできませんでした";
    a.informativeText = out.length > 400 ? [@"…" stringByAppendingString:[out substringFromIndex:out.length - 400]] : out;
  }
  [NSApp activateIgnoringOtherApps:YES];
  if ([a runModal] == NSAlertFirstButtonReturn && permission) [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"]];
}

- (void)refresh {
  if (_ending) return;
  BOOL on = running(YES);
  _item.button.image = barIcon(on);
  _item.button.appearsDisabled = _busy; _item.menu.itemArray.firstObject.title = [self state]; _item.button.accessibilityValue = on ? @"オン" : @"オフ";
}
- (NSString *)state {
  if (_busy) return _turningOn ? @"起動しています…" : @"終了しています…";
  return running(YES) ? [@"拡張画面: オン・" stringByAppendingString:[self performance]] : @"拡張画面: オフ";
}
- (NSString *)performance {  // from the end of the log of the running display
  NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/SubDisplay for Android/subdisplay.log"]; NSFileHandle *f = [NSFileHandle fileHandleForReadingAtPath:path];
  unsigned long long n = [f seekToEndOfFile]; [f seekToFileOffset:n > 8192 ? n - 8192 : 0];
  NSString *s = [[NSString alloc] initWithData:[f readDataToEndOfFile] ?: NSData.data encoding:NSISOLatin1StringEncoding] ?: @""; [f closeFile];
  NSRange up = [s rangeOfString:@"tablet connected" options:NSBackwardsSearch], down = [s rangeOfString:@"tablet disconnected" options:NSBackwardsSearch];
  if (down.location != NSNotFound && (up.location == NSNotFound || up.location < down.location)) return @"接続し直しています…";
  NSRange st = [s rangeOfString:@"STAT shown=" options:NSBackwardsSearch]; NSDate *m = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil].fileModificationDate;
  if (st.location == NSNotFound || -m.timeIntervalSinceNow > 8) return @"画面の変化なし";
  double fps = 0, ms = 0; NSString *l = [s substringFromIndex:st.location]; sscanf(l.UTF8String, "STAT shown=%lf", &fps);
  NSRange p = [l rangeOfString:@"p50="]; if (p.location != NSNotFound) ms = [l substringFromIndex:NSMaxRange(p)].doubleValue;
  return [NSString stringWithFormat:@"%.0f fps・遅延 %.0f ms", fps, ms];
}

// Turns the display off first, since nothing would be left to control it. macOS 27 relaunches an app that ends while its
// menu bar item is still up, so the item goes before the app does.
- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)a {
  if (_ending) return NSTerminateLater;
  void (^end)(void) = ^{
    self->_ending = YES; [NSStatusBar.systemStatusBar removeStatusItem:self->_item]; self->_item = nil;
    dispatch_after(dispatch_time(0, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ exit(0); });
  };
  if (_busy) return NSTerminateCancel;
  if (running(YES)) [self run:NO then:^(int st, NSString *out) { end(); }]; else end();
  return NSTerminateCancel;  // end() exits when everything is down
}
@end
