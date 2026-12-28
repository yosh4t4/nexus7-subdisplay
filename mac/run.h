#import <Foundation/Foundation.h>
// Runs a program and waits. The child does not inherit this app's screen recording permission. Returns its exit status, or -1.
int runDisclaimed(NSString *path, NSArray<NSString *> *args, int outFd);
// YES if the file is an adb signed by Google.
BOOL isGoogleAdb(NSString *path);
