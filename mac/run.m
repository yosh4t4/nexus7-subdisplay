#import "run.h"
#import <Security/Security.h>
#import <crt_externs.h>
#import <dlfcn.h>
#import <spawn.h>
#import <sys/wait.h>

int runDisclaimed(NSString *path, NSArray<NSString *> *args, int outFd) {
  // macOS lets a child use the permissions of the app that started it, unless the app gives up responsibility for it.
  // The call is private (Chromium and LLDB use it too). Without it nothing is started, so the permission never leaks.
  int (*disclaim)(posix_spawnattr_t *, int) = dlsym(RTLD_DEFAULT, "responsibility_spawnattrs_setdisclaim");
  if (!disclaim) return -1;
  posix_spawnattr_t at; posix_spawn_file_actions_t fa; posix_spawnattr_init(&at); posix_spawn_file_actions_init(&fa);
  sigset_t def, none; sigfillset(&def); sigdelset(&def, SIGKILL); sigdelset(&def, SIGSTOP); sigemptyset(&none);
  posix_spawnattr_setsigdefault(&at, &def); posix_spawnattr_setsigmask(&at, &none);
  posix_spawnattr_setflags(&at, POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK);
  posix_spawn_file_actions_addopen(&fa, 0, "/dev/null", O_RDONLY, 0);
  posix_spawn_file_actions_adddup2(&fa, outFd, 1); posix_spawn_file_actions_adddup2(&fa, outFd, 2);
  const char **argv = calloc(args.count + 2, sizeof *argv); argv[0] = path.fileSystemRepresentation;
  for (NSUInteger i = 0; i < args.count; i++) argv[i + 1] = args[i].UTF8String;
  pid_t pid = 0; int st = -1, r = disclaim(&at, 1);
  if (!r) r = posix_spawn(&pid, argv[0], &fa, &at, (char *const *)argv, *_NSGetEnviron());
  free(argv); posix_spawnattr_destroy(&at); posix_spawn_file_actions_destroy(&fa);
  if (r) return -1;
  while (waitpid(pid, &st, 0) < 0) if (errno != EINTR) return -1;
  return WIFEXITED(st) ? WEXITSTATUS(st) : -1;
}

BOOL isGoogleAdb(NSString *path) {
  SecStaticCodeRef code = NULL; SecRequirementRef req = NULL; OSStatus s = errSecParam;
  if (!SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path], kSecCSDefaultFlags, &code) &&
      !SecRequirementCreateWithString(CFSTR("identifier adb and anchor apple generic and certificate leaf[subject.OU] = EQHXZ8M8AV"), kSecCSDefaultFlags, &req))
    s = SecStaticCodeCheckValidity(code, kSecCSStrictValidate | kSecCSCheckAllArchitectures, req);
  if (code) CFRelease(code); if (req) CFRelease(req);
  return s == errSecSuccess;
}
