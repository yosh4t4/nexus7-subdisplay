// SubDisplay: virtual display -> ScreenCaptureKit -> H.264 (VideoToolbox) -> adb forward -> Android.
#import <AppKit/AppKit.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <arpa/inet.h>
#import <dlfcn.h>
#import <netinet/tcp.h>
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import "CGVirtualDisplay.h"
#import "h264_poc.h"
#import "control.h"
#import "resolution.h"
#import "run.h"
#import "touch.h"

enum { T_CONFIG = 1, T_FRAME = 2, T_PING = 3, T_BYE = 4 };               // Mac -> tablet
enum { R_HELLO = 1, R_PONG = 2, R_RELEASED = 3, R_RENDERED = 4, R_BYE = 5, R_TOUCH = 6 }; // tablet -> Mac
enum { PROTOCOL = 2 };  // sent with R_HELLO, together with the size of the tablet's window (a) and its dpi and number of tiles (b)
#pragma pack(push, 1)
typedef struct { uint32_t len; uint8_t type, tile, key, pad; uint32_t seq; } MsgHdr;     // big endian
typedef struct { uint32_t type, seq; uint64_t a, b; } Rec;                              // big endian
#pragma pack(pop)

static uint64_t nowNs(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static uint64_t machToNs(uint64_t t) {
  static mach_timebase_info_data_t tb; if (!tb.denom) mach_timebase_info(&tb);
  return (uint64_t)((__uint128_t)t * tb.numer / tb.denom);
}
static void say(NSString *f, ...) {
  va_list ap; va_start(ap, f); NSString *s = [[NSString alloc] initWithFormat:f arguments:ap]; va_end(ap);
  static NSDateFormatter *df; static dispatch_once_t once;
  dispatch_once(&once, ^{ df = [NSDateFormatter new]; df.dateFormat = @"HH:mm:ss.SSS"; });
  @synchronized(df) { printf("%s %s\n", [df stringFromDate:NSDate.date].UTF8String, s.UTF8String); fflush(stdout); }
}

#define RING 1024
#define REFINE 6
typedef struct { uint32_t seq; uint64_t cap, enc0, enc1; } Trace;

@interface App : NSObject <NSApplicationDelegate, SCStreamDelegate, SCStreamOutput>
@end
@implementation App {
  NSString *_adb, *_serial; BOOL _pattern, _portrait; int _tiles, _outW, _outH, _fps, _mbps, _maxInflight, _screenW, _screenH; NSString *_mode, *_model;
  CGVirtualDisplay *_vd; SCStream *_stream;
  dispatch_queue_t _work, _send; dispatch_source_t _pingTimer, _patTimer; NSMutableArray *_signals;
  int _modeGen, _capGen, _hidden, _calm; NSString *_shown; uint64_t _modeT0; int _fd, _port; BOOL _live; atomic_bool _quitting; atomic_int _epoch; atomic_bool _closed;
  H264Ctx _ctx[2]; BOOL _noPoc; VTCompressionSessionRef _enc[2]; CVPixelBufferPoolRef _pool;
  CVPixelBufferRef _pending, _last; uint64_t _pendingCap, _lastSent; int _refine; BOOL _needKey;
  uint32_t _seq, _acked; Trace _tr[RING];
  int64_t _off; uint64_t _bestRtt; NSMutableArray<NSNumber *> *_lat, *_latEnc, *_latNet, *_latDec, *_gaps; uint64_t _prevRender;
  int _rendered, _captured, _dropped; _Atomic uint64_t _bytes; uint64_t _statT0; uint32_t _firstReal;
  Touch *_touch;
}

- (NSString *)arg:(NSString *)k def:(NSString *)d {
  NSArray *a = NSProcessInfo.processInfo.arguments; NSUInteger i = [a indexOfObject:k];
  return (i == NSNotFound || i + 1 >= a.count) ? d : a[i + 1];
}
- (NSString *)adb:(NSArray *)args status:(int *)st {
  int p[2]; if (pipe(p)) { if (st) *st = -1; return @""; }
  int in = p[0], out = p[1]; __block int r = -1; NSArray *all = [@[@"-s", _serial] arrayByAddingObjectsFromArray:args]; dispatch_semaphore_t done = dispatch_semaphore_create(0);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ r = runDisclaimed(self->_adb, all, out); close(out); dispatch_semaphore_signal(done); });
  NSData *d = [[[NSFileHandle alloc] initWithFileDescriptor:in closeOnDealloc:YES] readDataToEndOfFile];
  dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER); if (st) *st = r;
  return [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (void)applicationDidFinishLaunching:(NSNotification *)n {
  NSArray *a = NSProcessInfo.processInfo.arguments;
  _adb = [self arg:@"--adb" def:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Android/sdk/platform-tools/adb"]];
  _serial = [self arg:@"--serial" def:@""]; _pattern = [a containsObject:@"--pattern"];
  int lng = _tiles == 2 ? 1920 : 1728, sht = _tiles == 2 ? 1200 : 1080; _outW = _portrait ? sht : lng; _outH = _portrait ? lng : sht;  // the decoder takes at most 1920x1088 (or rotated)
  _fps = MAX(10, MIN(60, [self arg:@"--fps" def:@"60"].intValue)); 
  _noPoc = [a containsObject:@"--no-poc-rewrite"];
  _maxInflight = MAX(1, MIN(8, [self arg:@"--inflight" def:@"3"].intValue));
  _mode = [self arg:@"--mode" def:nil]; _fd = -1; _port = 0; _touch = [Touch new]; _touch.test = [a containsObject:@"--touch-test"];
  _work = dispatch_queue_create("work", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
  _send = dispatch_queue_create("send", dispatch_queue_attr_make_with_qos_class(NULL, QOS_CLASS_USER_INTERACTIVE, 0));
  [self resetStats];
  signal(SIGPIPE, SIG_IGN); _signals = [NSMutableArray new];
  for (NSNumber *s in @[@SIGTERM, @SIGINT, @SIGHUP]) {
    signal(s.intValue, SIG_IGN);
    dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, s.intValue, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{ [self quit:@"signal"]; }); dispatch_resume(src); [_signals addObject:src];
  }
  if (!isGoogleAdb(_adb)) { say(@"%@ はGoogleの署名が付いたadbではないため、使いません", _adb); say(@"stopping: adb is not signed by Google"); exit(1); }
  if (!_pattern && !CGPreflightScreenCaptureAccess()) {
    say(@"PERMISSION screen recording is not granted; asking macOS to show the prompt");
    CGRequestScreenCaptureAccess(); dispatch_after(dispatch_time(0, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{ [self quit:@"needs screen recording permission"]; }); return;
  }
  openControl();
  [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:@selector(chosen) name:RESOLUTION_CHANGED object:nil suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ [self connectLoop]; });
}
// Opening the app while the display is on may reach this instance.
- (BOOL)applicationShouldHandleReopen:(NSApplication *)a hasVisibleWindows:(BOOL)v { if (!_quitting) openControl(); return NO; }

#pragma mark virtual display
// The tablet reports the size of its window at every connection. Folding or turning it reconnects with another size,
// and the same display then gets new modes, so windows can stay on it.
- (BOOL)useScreen:(int)w height:(int)h dpi:(int)dpi tiles:(int)tiles {
  if (_quitting) return NO;
  w &= ~3; h &= ~3; if (w < 320 || h < 320 || w > 8192 || h > 8192) { say(@"unusable screen size %dx%d", w, h); return NO; }
  if (_vd && w == _screenW && h == _screenH) return YES;
  _capGen++; SCStream *old = _stream; _stream = nil; [old stopCaptureWithCompletionHandler:^(NSError *e) {}];
  int t = [self arg:@"--tiles" def:nil].intValue; double scale = MAX(.25, MIN(1, [self arg:@"--scale" def:@"1"].doubleValue));
  dispatch_sync(_work, ^{
    self->_screenW = w; self->_screenH = h; self->_portrait = h > w; self->_tiles = t == 1 || t == 2 ? t : tiles == 1 ? 1 : 2;
    self->_outW = (int)(w * scale) & ~3; self->_outH = (int)(h * scale) & ~3;
    self->_mbps = [self arg:@"--mbps" def:nil].intValue ?: (int)lround(20.0 * self->_outW * self->_outH / (1920 * 1200)); self->_mbps = MAX(2, MIN(60, self->_mbps));
    if (self->_pool) { CVPixelBufferPoolRelease(self->_pool); self->_pool = NULL; }
    if (self->_pending) { CVPixelBufferRelease(self->_pending); self->_pending = NULL; } if (self->_last) { CVPixelBufferRelease(self->_last); self->_last = NULL; }
  });
  _shown = nil; _hidden = _calm = 0;  // changes from here on are not the user's
  CGVirtualDisplaySettings *s = [NSClassFromString(@"CGVirtualDisplaySettings") new]; s.hiDPI = 1; NSMutableArray *modes = [NSMutableArray new];
  NSUserDefaults *u = NSUserDefaults.standardUserDefaults; [u setObject:_serial forKey:SHOWN_KEY]; [u setObject:[NSString stringWithFormat:@"%dx%d", w, h] forKey:screenKey(_serial)];  // for the menu
  NSUInteger std = 0; NSMutableArray<NSValue *> *sizes = [resolutions(w, h, &std) mutableCopy]; NSValue *first = sizes[std]; [sizes removeObjectAtIndex:std]; [sizes insertObject:first atIndex:0];
  for (NSValue *v in sizes) [modes addObject:[[NSClassFromString(@"CGVirtualDisplayMode") alloc] initWithWidth:v.sizeValue.width height:v.sizeValue.height refreshRate:60]];
  s.modes = modes; BOOL ok = _vd && [_vd applySettings:s];
  if (!ok) { _vd = nil; ok = [self makeDisplay:dpi] && [_vd applySettings:s] && _vd.displayID; }
  if (!ok) { _vd = nil; say(@"virtual display failed"); return NO; }
  say(@"virtual display id=%u screen %dx%d %d dpi, picture %dx%d in %d, %d Mbps", _vd.displayID, w, h, dpi, _outW, _outH, _tiles, _mbps);
  int gen = ++_modeGen; dispatch_after(dispatch_time(0, NSEC_PER_SEC), dispatch_get_main_queue(), ^{ if (gen == self->_modeGen || !self->_shown) [self pickMode]; });
  return YES;
}
- (BOOL)makeDisplay:(int)dpi {
  if (!NSClassFromString(@"CGVirtualDisplay")) { say(@"CGVirtualDisplay is not available"); return NO; }
  uint32_t id32 = 2166136261u; for (const char *c = _serial.UTF8String; *c; c++) id32 = (id32 ^ (uint8_t)*c) * 16777619u;
  CGVirtualDisplayDescriptor *d = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
  d.queue = dispatch_get_main_queue(); d.name = _model.length ? _model : @"Android"; d.maxPixelsWide = d.maxPixelsHigh = MAX(5120, 2 * MAX(_screenW, _screenH));  // room for the other side of a foldable
  dpi = dpi >= 60 && dpi <= 800 ? dpi : 200; d.sizeInMillimeters = CGSizeMake(_screenW * 25.4 / dpi, _screenH * 25.4 / dpi);
  // macOS remembers the position by these numbers: one set for each device and orientation.
  d.vendorID = VENDOR; d.productID = 0x1000 | (id32 >> 16 & 0x7fe) | _portrait; d.serialNum = id32;
  d.terminationHandler = ^(id a, id b) { say(@"virtual display terminated by the system"); };
  _vd = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:d]; return _vd != nil;
}
- (NSString *)currentMode {  // "points wide x points high x pixels wide"
  CGDisplayModeRef m = CGDisplayCopyDisplayMode(_vd.displayID); if (!m) return nil;
  NSString *s = [NSString stringWithFormat:@"%zux%zux%zu", CGDisplayModeGetWidth(m), CGDisplayModeGetHeight(m), CGDisplayModeGetPixelWidth(m)]; CGDisplayModeRelease(m); return s;
}
// The resolution is remembered for each device and screen size, which includes the orientation; macOS loses it when switching between them.
- (NSString *)wantedMode {
  NSUInteger std = 0; NSSize z = resolutions(_screenW, _screenH, &std)[std].sizeValue;
  return _mode ?: savedMode(_serial, _screenW, _screenH) ?: [NSString stringWithFormat:@"%.0fx%.0f", z.width, z.height];
}
- (void)remember { [NSUserDefaults.standardUserDefaults setObject:_shown forKey:modeKey(_serial, _screenW, _screenH)]; }
- (void)applyMode:(NSString *)want {
  NSArray *p = [want componentsSeparatedByString:@"x"]; size_t w = [p[0] intValue], h = p.count > 1 ? [p[1] intValue] : 0; BOOL ok = NO;
  size_t px = p.count > 2 ? [p[2] intValue] : w < _screenW ? 2 * w : w;
  NSArray *ms = CFBridgingRelease(CGDisplayCopyAllDisplayModes(_vd.displayID, (__bridge CFDictionaryRef)@{(__bridge id)kCGDisplayShowDuplicateLowResolutionModes: @YES}));
  for (id o in ms) { CGDisplayModeRef m = (__bridge CGDisplayModeRef)o; CGDisplayConfigRef cf;
    if (CGDisplayModeGetWidth(m) != w || CGDisplayModeGetHeight(m) != h || CGDisplayModeGetPixelWidth(m) != px || !CGDisplayModeIsUsableForDesktopGUI(m)) continue;
    if (!CGBeginDisplayConfiguration(&cf)) { CGConfigureDisplayWithDisplayMode(cf, _vd.displayID, m, NULL); ok = !CGCompleteDisplayConfiguration(cf, kCGConfigurePermanently); } break; }
  say(@"mode %@: %@", want, ok ? @"set" : @"FAILED");
}
// Turning the display off in the Mac's Screen Mirroring menu makes macOS hide it at every later start as well. The user has
// just turned it on here, so show it again. Control Center may hide it once more right after that: go on until it stays.
- (BOOL)showHidden {
  CGDirectDisplayID all[32]; uint32_t n = 0; CGGetOnlineDisplayList(32, all, &n);
  for (uint32_t i = 0; i < n; i++) if (all[i] == _vd.displayID) return !_hidden || ++_calm >= 2;
  if (_hidden >= 8) { say(@"macOS keeps the display hidden; turn it on in the Screen Mirroring menu"); return YES; }
  if (!_hidden++) say(@"macOS hides the display, showing it again"); _calm = 0;
  static CGError (*set)(CGDisplayConfigRef, CGDirectDisplayID, bool); CGDisplayConfigRef cf;  // private
  if (!set) set = dlsym(dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY), "SLSConfigureDisplayIndependentOutput");
  if (set && !CGBeginDisplayConfiguration(&cf)) { if (set(cf, _vd.displayID, false)) CGCancelDisplayConfiguration(cf); else CGCompleteDisplayConfiguration(cf, kCGConfigurePermanently); }
  return NO;
}
- (void)pickMode {
  if (!_vd || _quitting) return;
  if (![self showHidden]) { int gen = _modeGen; dispatch_after(dispatch_time(0, NSEC_PER_SEC * 7 / 10), dispatch_get_main_queue(), ^{ if (gen == self->_modeGen) [self pickMode]; }); return; }
  [self applyMode:[self wantedMode]]; _shown = [self currentMode]; _modeT0 = nowNs();
  static BOOL watching; if (!watching) { watching = YES; CGDisplayRegisterReconfigurationCallback(reconfigured, (__bridge void *)self); }
  [self recapture];
}
// The user picked another resolution in the menu. Before the first pickMode there is nothing to do: it reads the choice itself.
- (void)chosen {
  if (!_vd || !_shown || _quitting) return;
  _mode = nil; NSString *want = [self wantedMode]; if ([_shown isEqual:want]) return;
  [self applyMode:want]; _shown = [self currentMode]; _modeT0 = nowNs(); [self remember];  // what it is now, also if that failed
  int gen = ++_capGen; dispatch_after(dispatch_time(0, NSEC_PER_SEC * 3 / 10), dispatch_get_main_queue(), ^{ if (gen == self->_capGen) [self recapture]; });  // once the display has settled
}
// The user picked another resolution in Display settings: remember it and restart the capture at the new size.
static void reconfigured(CGDirectDisplayID d, CGDisplayChangeSummaryFlags f, void *u) {
  App *a = (__bridge App *)u; if ((f & kCGDisplayBeginConfigurationFlag) || !a->_vd || !a->_shown || d != a->_vd.displayID) return;
  int gen = ++a->_modeGen;
  dispatch_after(dispatch_time(0, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    if (gen != a->_modeGen || !a->_vd || !a->_shown || a->_quitting) return; NSString *now = [a currentMode]; if (!now || [now isEqual:a->_shown]) return;
    if (nowNs() - a->_modeT0 < 4 * NSEC_PER_SEC) { [a applyMode:a->_shown]; return; }  // macOS restoring something older, not the user
    a->_shown = now; [a remember]; say(@"display is now %@", now); [a recapture];
  });
}

#pragma mark capture
- (void)recapture {  // at the display's present size; a newer call replaces one still under way
  if (_pattern) return; int gen = ++_capGen; SCStream *old = _stream; _stream = nil; if (!old) { [self startCapture:0 gen:gen]; return; }
  [old stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_async(dispatch_get_main_queue(), ^{ [self startCapture:0 gen:gen]; }); }];
}
- (void)startCapture:(int)attempt gen:(int)gen {
  [SCShareableContent getShareableContentExcludingDesktopWindows:NO onScreenWindowsOnly:NO completionHandler:^(SCShareableContent *c, NSError *e) {
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self->_vd || self->_quitting || gen != self->_capGen) return;
      SCDisplay *disp = nil; for (SCDisplay *d in c.displays) if (d.displayID == self->_vd.displayID) disp = d;
      if (!disp) { if (attempt < 20) dispatch_after(dispatch_time(0, NSEC_PER_SEC / 4), dispatch_get_main_queue(), ^{ [self startCapture:attempt + 1 gen:gen]; });
        else { say(@"capture: display not found %@", e); [self quit:@"capture failed"]; } return; }
      SCStreamConfiguration *cfg = [SCStreamConfiguration new];
      cfg.width = self->_outW; cfg.height = self->_outH; cfg.scalesToFit = YES; cfg.preservesAspectRatio = NO; cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
      cfg.colorMatrix = kCGDisplayStreamYCbCrMatrix_ITU_R_709_2; cfg.colorSpaceName = kCGColorSpaceSRGB;
      cfg.minimumFrameInterval = self->_fps >= 60 ? kCMTimeZero : CMTimeMake(1, self->_fps); cfg.queueDepth = 5; cfg.showsCursor = YES;
      SCContentFilter *f = [[SCContentFilter alloc] initWithDisplay:disp excludingWindows:@[]];
      self->_stream = [[SCStream alloc] initWithFilter:f configuration:cfg delegate:self]; NSError *err = nil;
      [self->_stream addStreamOutput:self type:SCStreamOutputTypeScreen sampleHandlerQueue:self->_work error:&err];
      [self->_stream startCaptureWithCompletionHandler:^(NSError *e2) {
        if (e2) dispatch_async(dispatch_get_main_queue(), ^{ if (gen == self->_capGen) { say(@"capture start failed: %@", e2); [self quit:@"capture failed"]; } });
        else say(@"capture started %dx%d", self->_outW, self->_outH); }];
    }); }];
}
- (void)stream:(SCStream *)s didStopWithError:(NSError *)e {
  if (s != _stream || _quitting) return;
  say(@"capture stopped: %@", e.localizedDescription); dispatch_async(dispatch_get_main_queue(), ^{ [self quit:@"capture stopped"]; });
}
- (void)stream:(SCStream *)s didOutputSampleBuffer:(CMSampleBufferRef)sb ofType:(SCStreamOutputType)t {
  CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sb); if (!pb) return;
  NSDictionary *at = [(__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false) firstObject];
  if ([at[SCStreamFrameInfoStatus] intValue] != SCFrameStatusComplete) return;
  uint64_t dt = [at[SCStreamFrameInfoDisplayTime] unsignedLongLongValue];
  [self offer:pb cap:dt ? machToNs(dt) : nowNs()];
}

#pragma mark frame scheduling (work queue)
- (void)offer:(CVPixelBufferRef)pb cap:(uint64_t)cap {
  if (CVPixelBufferGetWidth(pb) != _outW || CVPixelBufferGetHeight(pb) != _outH) return;  // from before the screen changed
  _captured++; if (_pending) { _dropped++; CVPixelBufferRelease(_pending); }
  _pending = CVPixelBufferRetain(pb); _pendingCap = cap; _refine = REFINE; [self pump];
}
- (void)pump {
  if (!_live || !_pending || (int32_t)(_seq - _acked) >= _maxInflight) return;
  if (_last) CVPixelBufferRelease(_last); _last = _pending; _pending = NULL;
  [self encode:_last cap:_pendingCap];
}
- (int)tileW { return _portrait ? _outW : _outW / _tiles; }
- (int)tileH { return _portrait ? _outH / _tiles : _outH; }
- (void)encode:(CVPixelBufferRef)src cap:(uint64_t)cap {
  uint32_t seq = ++_seq; _lastSent = nowNs(); Trace *t = &_tr[seq % RING]; *t = (Trace){seq, cap, _lastSent, 0};
  NSDictionary *fp = _needKey ? @{(__bridge id)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES} : nil; _needKey = NO;
  int tw = [self tileW]; size_t H = [self tileH]; int ep = _epoch;
  if (_tiles > 1) CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
  for (int i = 0; i < _tiles; i++) {
    CVPixelBufferRef pb = NULL;
    if (_tiles == 1) pb = CVPixelBufferRetain(src);
    else {
      if (CVPixelBufferPoolCreatePixelBuffer(NULL, _pool, &pb)) { say(@"pool failed"); break; }
      CVPixelBufferLockBaseAddress(pb, 0);
      for (int p = 0; p < 2; p++) {
        uint8_t *d = CVPixelBufferGetBaseAddressOfPlane(pb, p); const uint8_t *s = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(src, p);
        size_t ds = CVPixelBufferGetBytesPerRowOfPlane(pb, p), ss = CVPixelBufferGetBytesPerRowOfPlane(src, p);
        s += _portrait ? i * (H / (p + 1)) * ss : (size_t)(i * tw);  // stacked in portrait, side by side in landscape
        for (size_t y = 0; y < H / (p + 1); y++) memcpy(d + y * ds, s + y * ss, tw);
      }
      CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    OSStatus st = VTCompressionSessionEncodeFrameWithOutputHandler(_enc[i], pb, CMTimeMake(seq, 60), CMTimeMake(1, 60), (__bridge CFDictionaryRef)fp, NULL,
      ^(OSStatus s, VTEncodeInfoFlags fl, CMSampleBufferRef out) {
        if (s || !out) { say(@"encode error %d flags %u seq %u", (int)s, fl, seq); return; }
        t->enc1 = nowNs(); [self ship:out tile:i seq:seq epoch:ep]; });
    if (st) say(@"encode submit %d", (int)st);
    CVPixelBufferRelease(pb);
  }
  if (_tiles > 1) CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
}
- (void)ship:(CMSampleBufferRef)sb tile:(int)tile seq:(uint32_t)seq epoch:(int)ep {
  NSArray *at = (__bridge NSArray *)CMSampleBufferGetSampleAttachmentsArray(sb, false);
  BOOL key = ![at.firstObject[(__bridge id)kCMSampleAttachmentKey_NotSync] boolValue];
  static const uint8_t sc[4] = {0, 0, 0, 1}; NSMutableData *d = [NSMutableData dataWithLength:sizeof(MsgHdr)];
  H264Ctx *c = &_ctx[tile];
  if (key) {
    CMFormatDescriptionRef f = CMSampleBufferGetFormatDescription(sb); const uint8_t *sp, *pp; size_t sl, pl; uint8_t buf[1024]; memset(c, 0, sizeof *c);
    if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, 0, &sp, &sl, NULL, NULL) || CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, 1, &pp, &pl, NULL, NULL) || sl > 400) { say(@"no parameter sets"); return; }
    size_t nl = (!_noPoc && pps_parse(c, pp, pl)) ? sps_rewrite(c, sp, sl, buf) : 0; c->ok = nl > 0;
    if (!nl) { memcpy(buf, sp, sl); nl = sl; if (!_noPoc) say(@"tile %d: POC rewrite not possible, expect more latency", tile); }
    [d appendBytes:sc length:4]; [d appendBytes:buf length:nl]; [d appendBytes:sc length:4]; [d appendBytes:pp length:pl];
    NSMutableString *hx = [NSMutableString new]; for (size_t k = 0; k < nl; k++) [hx appendFormat:@"%02x", buf[k]]; say(@"tile %d SPS %@", tile, hx);
  }
  CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb); size_t len = CMBlockBufferGetDataLength(bb);
  NSMutableData *raw = [NSMutableData dataWithLength:len], *tmp = [NSMutableData dataWithLength:2 * len + 16]; CMBlockBufferCopyDataBytes(bb, 0, len, raw.mutableBytes);
  const uint8_t *rp = raw.bytes;
  for (size_t o = 0; o + 4 <= len;) {
    uint32_t nl; memcpy(&nl, rp + o, 4); nl = ntohl(nl); o += 4; if (!nl || o + nl > len) break; int nt = rp[o] & 31;
    size_t k = 0; if (c->ok && (nt == 1 || nt == 5)) { k = slice_rewrite(c, rp + o, nl, tmp.mutableBytes); if (!k) say(@"seq %u tile %d: slice rewrite failed", seq, tile); }
    [d appendBytes:sc length:4]; [d appendBytes:k ? tmp.bytes : rp + o length:k ?: nl]; o += nl;
  }
  // A trailing access unit delimiter lets the decoder finish this frame without waiting for the next one.
  static const uint8_t aud[6] = {0, 0, 0, 1, 9, 0xf0}; [d appendBytes:aud length:6];
  uint8_t *b = d.mutableBytes;
  MsgHdr h = {htonl((uint32_t)(d.length - sizeof h)), T_FRAME, tile, key, 0, htonl(seq)}; memcpy(b, &h, sizeof h);
  _bytes += d.length; dispatch_async(_send, ^{ if (ep == self->_epoch) [self writeAll:d]; });
}
- (BOOL)writeAll:(NSData *)d {
  const uint8_t *p = d.bytes; size_t n = d.length; int fd = _fd; if (fd < 0) return NO;
  while (n) { ssize_t k = write(fd, p, n); if (k <= 0) { if (k < 0 && errno == EINTR) continue; shutdown(fd, SHUT_RDWR); return NO; } p += k; n -= k; }
  return YES;
}
- (void)sendType:(uint8_t)type seq:(uint32_t)seq body:(NSData *)body {
  MsgHdr h = {htonl((uint32_t)body.length), type, 0, 0, 0, htonl(seq)}; NSMutableData *d = [NSMutableData dataWithBytes:&h length:sizeof h]; if (body) [d appendData:body];
  dispatch_async(_send, ^{ [self writeAll:d]; });
}

#pragma mark encoder
- (BOOL)makeEncoders {
  int tw = [self tileW], th = [self tileH];
  for (int i = 0; i < 2; i++) if (_enc[i]) { VTCompressionSessionInvalidate(_enc[i]); CFRelease(_enc[i]); _enc[i] = NULL; }
  if (_tiles > 1 && !_pool) CVPixelBufferPoolCreate(NULL, NULL, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
      (id)kCVPixelBufferWidthKey: @(tw), (id)kCVPixelBufferHeightKey: @(th), (id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &_pool);
  for (int i = 0; i < _tiles; i++) {
    NSDictionary *spec = @{(id)kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: @YES, (id)kVTVideoEncoderSpecification_EnableLowLatencyRateControl: @YES};
    OSStatus s = VTCompressionSessionCreate(NULL, tw, th, kCMVideoCodecType_H264, (__bridge CFDictionaryRef)spec, NULL, NULL, NULL, NULL, &_enc[i]);
    if (s) { say(@"encoder create %d", (int)s); return NO; }
    NSDictionary *props = @{(id)kVTCompressionPropertyKey_RealTime: @YES, (id)kVTCompressionPropertyKey_AllowFrameReordering: @NO,
      (id)kVTCompressionPropertyKey_ReferenceBufferCount: @1,  // the tablet's decoder holds back as many frames as the stream declares
      (id)kVTCompressionPropertyKey_ProfileLevel: [NSProcessInfo.processInfo.arguments containsObject:@"--baseline"] ? (id)kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel : (id)kVTProfileLevel_H264_High_AutoLevel, (id)kVTCompressionPropertyKey_AverageBitRate: @(_mbps * 1000000 / _tiles),
      (id)kVTCompressionPropertyKey_ExpectedFrameRate: @(_fps), (id)kVTCompressionPropertyKey_MaxKeyFrameInterval: @(1000000), (id)kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality: @YES,
      (id)kVTCompressionPropertyKey_ColorPrimaries: (id)kCVImageBufferColorPrimaries_ITU_R_709_2, (id)kVTCompressionPropertyKey_TransferFunction: (id)kCVImageBufferTransferFunction_ITU_R_709_2,
      (id)kVTCompressionPropertyKey_YCbCrMatrix: (id)kCVImageBufferYCbCrMatrix_ITU_R_709_2};
    for (id k in props) { OSStatus r = VTSessionSetProperty(_enc[i], (__bridge CFStringRef)k, (__bridge CFTypeRef)props[k]); if (r && !i) say(@"note: encoder ignores %@ (%d)", k, (int)r); }
    VTCompressionSessionPrepareToEncodeFrames(_enc[i]);
  }
  return YES;
}

#pragma mark connection
- (void)connectLoop {
  NSCharacterSet *odd = [NSCharacterSet characterSetWithCharactersInString:@" ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-+()._"].invertedSet; int got;
  NSString *model = [[[self adb:@[@"shell", @"getprop", @"ro.product.model"] status:&got] componentsSeparatedByCharactersInSet:odd] componentsJoinedByString:@""]; _model = got ? nil : [model substringToIndex:MIN(40, model.length)];
  uint64_t lastOk = nowNs();
  while (!_quitting && !_closed) {
    if (nowNs() - lastOk > 15 * NSEC_PER_SEC) { dispatch_async(dispatch_get_main_queue(), ^{ [self quit:@"tablet not reachable for 15 s"]; }); return; }
    int st; if (_port) { [self adb:@[@"forward", @"--remove", [NSString stringWithFormat:@"tcp:%d", _port]] status:&st]; _port = 0; }
    NSString *o = [self adb:@[@"forward", @"tcp:0", @"localabstract:local.subdisplay"] status:&st];
    if (st) { say(@"adb forward: %@", o); sleep(1); continue; }
    _port = o.intValue; if (_quitting) return;
    o = [self adb:@[@"shell", @"am", @"start", @"-n", @"local.subdisplay/.MainActivity"] status:&st];
    if (st || [o containsString:@"Error"]) { say(@"am start: %@", o); sleep(1); continue; }
    for (int i = 0; i < 25 && !_quitting; i++) {
      if ([self session]) { lastOk = nowNs(); break; }
      usleep(200000);
    }
  }
}
static BOOL readAll(int fd, void *b, size_t n) { uint8_t *p = b; while (n) { ssize_t k = read(fd, p, n); if (k <= 0) { if (k < 0 && errno == EINTR) continue; return NO; } p += k; n -= k; } return YES; }
- (BOOL)session {  // returns YES if a handshake happened
  int fd = socket(AF_INET, SOCK_STREAM, 0), one = 1; struct sockaddr_in sa = {.sin_family = AF_INET, .sin_port = htons(_port), .sin_addr.s_addr = htonl(INADDR_LOOPBACK)};
  struct timeval tv = {3, 0}; setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof tv); setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof one);
  int sb = 256 * 1024; setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sb, sizeof sb);
  Rec r; if (connect(fd, (void *)&sa, sizeof sa) || !readAll(fd, &r, sizeof r) || ntohl(r.type) != R_HELLO) { close(fd); return NO; }
  int w = (int)(ntohll(r.a) >> 32), h = (int)ntohll(r.a), dpi = (int)(ntohll(r.b) >> 32), tiles = (int)ntohll(r.b); __block BOOL ok = ntohl(r.seq) == PROTOCOL;
  if (!ok) say(@"the app on the tablet is another version"); else dispatch_sync(dispatch_get_main_queue(), ^{ ok = [self useScreen:w height:h dpi:dpi tiles:tiles]; });
  if (!ok) { close(fd); dispatch_async(dispatch_get_main_queue(), ^{ [self quit:@"no display"]; }); return YES; }
  say(@"tablet connected");
  dispatch_sync(_work, ^{
    ok = [self makeEncoders]; self->_fd = fd; self->_seq = self->_acked = 0; self->_needKey = YES; self->_bestRtt = UINT64_MAX; self->_epoch++;
    NSString *c = [NSString stringWithFormat:@"%d %d %d %d", self->_tiles, [self tileW], [self tileH], self->_portrait];
    [self sendType:T_CONFIG seq:0 body:[c dataUsingEncoding:NSUTF8StringEncoding]]; self->_live = ok;
    if (!self->_pending && self->_last) { self->_pending = self->_last; self->_last = NULL; self->_pendingCap = nowNs(); } [self pump]; });
  if (!ok) { close(fd); _fd = -1; dispatch_async(dispatch_get_main_queue(), ^{ [self quit:@"encoder failed"]; }); return YES; }
  dispatch_async(dispatch_get_main_queue(), ^{ [self startTimers]; });
  BOOL bye = NO;
  while (readAll(fd, &r, sizeof r)) {
    uint64_t t = nowNs(); uint32_t type = ntohl(r.type), seq = ntohl(r.seq); uint64_t a = ntohll(r.a), b = ntohll(r.b);
    if (type == R_BYE) { bye = YES; self->_closed = YES; break; }
    if (type == R_TOUCH) { dispatch_async(dispatch_get_main_queue(), ^{ if (!self->_quitting && self->_vd) [self->_touch action:seq at:a by:b display:self->_vd.displayID]; }); continue; }
    dispatch_async(_work, ^{ [self record:type seq:seq a:a b:b at:t]; });
  }
  dispatch_async(dispatch_get_main_queue(), ^{ [self->_touch lift]; });  // the finger may still have been down
  dispatch_sync(_work, ^{ self->_live = NO; self->_epoch++; }); shutdown(fd, SHUT_RDWR); dispatch_sync(_send, ^{ self->_fd = -1; close(fd); });
  say(@"tablet disconnected%@", bye ? @" (closed on tablet)" : @"");
  if (bye) dispatch_async(dispatch_get_main_queue(), ^{ [self quit:@"closed on tablet"]; });
  return YES;
}
- (void)record:(uint32_t)type seq:(uint32_t)seq a:(uint64_t)a b:(uint64_t)b at:(uint64_t)t {
  if (type == R_PONG) { uint64_t rtt = t - a; if (rtt < _bestRtt) { _bestRtt = rtt; _off = (int64_t)b - (int64_t)(a + rtt / 2); } return; }
  if (type == R_RELEASED) { if ((int32_t)(seq - _acked) > 0) _acked = seq; [self pump]; return; }
  if (type == R_RENDERED) {  // a = received, b = shown (tablet clock)
    Trace *tr = &_tr[seq % RING]; if (tr->seq != seq || !tr->cap) return; uint64_t shown = b - _off, recv = a - _off;
    _rendered++; if (_prevRender) [_gaps addObject:@((shown - _prevRender) / 1e6)]; _prevRender = shown;
    [_lat addObject:@((double)(int64_t)(shown - tr->cap) / 1e6)]; [_latEnc addObject:@((double)(int64_t)(tr->enc1 - tr->cap) / 1e6)];
    [_latNet addObject:@((double)(int64_t)(recv - tr->enc1) / 1e6)]; [_latDec addObject:@((double)(int64_t)(shown - recv) / 1e6)];
  }
}
- (void)resetStats { _lat = [NSMutableArray new]; _latEnc = [NSMutableArray new]; _latNet = [NSMutableArray new]; _latDec = [NSMutableArray new]; _gaps = [NSMutableArray new]; _rendered = _captured = _dropped = 0; _bytes = 0; _statT0 = nowNs(); }
static double pct(NSArray *a, double p) { if (!a.count) return 0; NSArray *s = [a sortedArrayUsingSelector:@selector(compare:)]; return [s[MIN(s.count - 1, (NSUInteger)(p * s.count))] doubleValue]; }
- (void)startTimers {
  if (_pingTimer) return;
  _pingTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _work); dispatch_source_set_timer(_pingTimer, dispatch_time(0, 0), NSEC_PER_SEC / 200, NSEC_PER_MSEC);
  __block int n = 0;
  dispatch_source_set_event_handler(_pingTimer, ^{
    if (!self->_live) return; uint64_t now = nowNs(); n++;
    // The decoder always keeps one frame back, so push the last one out with a repeat; later repeats sharpen the static image.
    if (self->_refine > 0 && !self->_pending && self->_last && now - self->_lastSent > (self->_refine == REFINE ? 12 : 40) * NSEC_PER_MSEC && (int32_t)(self->_seq - self->_acked) < self->_maxInflight) { self->_refine--; [self encode:self->_last cap:0]; }
    if (n % 50 == 0) { uint64_t be = htonll(now); [self sendType:T_PING seq:0 body:[NSData dataWithBytes:&be length:8]]; }
    if (now - self->_statT0 > 5 * NSEC_PER_SEC) {
      double s = (now - self->_statT0) / 1e9;
      if (self->_rendered) say(@"STAT shown=%.1ffps captured=%.1ffps dropped=%d %.1fMbps latency ms p50=%.1f p95=%.1f max=%.1f | encode p50=%.1f usb p50=%.1f decode+show p50=%.1f | gap p95=%.1f rtt=%.1f",
        self->_rendered / s, self->_captured / s, self->_dropped, self->_bytes * 8 / s / 1e6, pct(self->_lat, .5), pct(self->_lat, .95), pct(self->_lat, 1), pct(self->_latEnc, .5), pct(self->_latNet, .5), pct(self->_latDec, .5), pct(self->_gaps, .95), self->_bestRtt / 1e6);
      [self resetStats];
    }
  });
  dispatch_resume(_pingTimer);
  if (_pattern) {
    _patTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, DISPATCH_TIMER_STRICT, 0, _work); dispatch_source_set_timer(_patTimer, dispatch_time(0, 0), NSEC_PER_SEC / _fps, 0);
    __block int k = 0; dispatch_source_set_event_handler(_patTimer, ^{ [self patternFrame:k++]; }); dispatch_resume(_patTimer);
  }
}
- (void)patternFrame:(int)k {  // grid + noise block + moving bar across the seam
  CVPixelBufferRef pb = NULL; CVPixelBufferCreate(NULL, _outW, _outH, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, (__bridge CFDictionaryRef)@{(id)kCVPixelBufferIOSurfacePropertiesKey: @{}}, &pb); if (!pb) return;
  CVPixelBufferLockBaseAddress(pb, 0); uint8_t *y = CVPixelBufferGetBaseAddressOfPlane(pb, 0), *c = CVPixelBufferGetBaseAddressOfPlane(pb, 1); size_t ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
  int bar = (k * 16) % _outW;
  for (int j = 0; j < _outH; j++) for (int i = 0; i < _outW; i++) { int v = (i % 64 == 0 || j % 64 == 0) ? 200 : 60; if ((j + i) % 256 == 0) v = 230; if (i < 2 || j < 2 || i >= _outW - 2 || j >= _outH - 2) v = 235; if (i >= bar && i < bar + 40) v = 235; y[j * ys + i] = v; }
  for (int j = 0; j < _outH / 2; j++) for (int i = 0; i < _outW / 2; i++) { c[j * cs + 2 * i] = 128 + (j / 75 % 2 ? 40 : -20); c[j * cs + 2 * i + 1] = 128 + (i / 120 % 2 ? 30 : -30); }
  CVPixelBufferUnlockBaseAddress(pb, 0); [self offer:pb cap:nowNs()]; CVPixelBufferRelease(pb);
}

#pragma mark shutdown
- (void)dropForwards {  // by name, so nothing is left even if a reconnect was under way
  int st; NSString *l = [self adb:@[@"forward", @"--list"] status:&st];
  for (NSString *line in [l componentsSeparatedByString:@"\n"]) {
    NSArray *f = [line componentsSeparatedByString:@" "];
    if (f.count == 3 && [f[0] isEqual:_serial] && [f[2] isEqual:@"localabstract:local.subdisplay"]) { [self adb:@[@"forward", @"--remove", f[1]] status:&st]; say(@"adb forward %@ removed (%d)", f[1], st); }
  }
}
- (void)quit:(NSString *)why {
  if (_quitting) return; _quitting = YES; [_touch lift]; say(@"stopping: %@", why);
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    dispatch_semaphore_t s = dispatch_semaphore_create(0);
    if (self->_stream) { [self->_stream stopCaptureWithCompletionHandler:^(NSError *e) { dispatch_semaphore_signal(s); }]; dispatch_semaphore_wait(s, dispatch_time(0, 2 * NSEC_PER_SEC)); }
    if (self->_fd >= 0) { [self sendType:T_BYE seq:0 body:nil]; dispatch_async(self->_send, ^{ dispatch_semaphore_signal(s); }); dispatch_semaphore_wait(s, dispatch_time(0, NSEC_PER_SEC)); usleep(200000); }
    [self dropForwards];
    dispatch_async(dispatch_get_main_queue(), ^{
      self->_vd = nil;
      dispatch_after(dispatch_time(0, NSEC_PER_SEC / 2), dispatch_get_main_queue(), ^{ say(@"stopped"); [NSApp terminate:nil]; });
    });
  });
}
@end

int main(void) { @autoreleasepool {
  NSApplication *a = NSApplication.sharedApplication; static id d;
  BOOL display = [NSProcessInfo.processInfo.arguments containsObject:@"--serial"];  // started by subdisplay.sh; otherwise show the menu bar icon
  d = display ? [App new] : [Control new]; a.delegate = d; [a setActivationPolicy:NSApplicationActivationPolicyAccessory]; [a run];
} }
