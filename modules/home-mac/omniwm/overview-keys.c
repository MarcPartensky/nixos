// Cmd+J / Cmd+K -> Down / Up, only while the OmniWM Overview is on screen.
//
// OmniWM's own Overview shortcuts walk through every window of a row before
// changing row; its bare arrow keys jump straight to the aligned window of the
// next row, as niri does, but cannot be rebound. This turns one into the other.
//
// Started by OmniWM itself (init.luau), so macOS checks OmniWM's own
// Accessibility grant: no permission of its own, and it leaves with OmniWM.
// Only J and K are looked at; every other key goes through untouched.
#include <ApplicationServices/ApplicationServices.h>
#include <fcntl.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <unistd.h>

enum { KEY_J = 38, KEY_K = 40, KEY_DOWN = 125, KEY_UP = 126, KEYS = 128 };

static CFMachPortRef tap;
static bool rewritten[KEYS]; // keys whose key-down was translated

static bool number(CFDictionaryRef window, CFStringRef key, int *value) {
  CFNumberRef ref = CFDictionaryGetValue(window, key);
  return ref && CFNumberGetValue(ref, kCFNumberIntType, value);
}

// The Overview is the OmniWM window at screen-saver level that covers a whole
// display, menu bar included (the workspace slide leaves the menu bar out).
static bool overview_open(void) {
  const int level = (int)CGWindowLevelForKey(kCGScreenSaverWindowLevelKey);
  const int parent = (int)getppid();
  CGDirectDisplayID displays[16];
  uint32_t count = 0;
  if (CGGetActiveDisplayList(16, displays, &count) != kCGErrorSuccess) return false;
  CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  if (!windows) return false;
  bool open = false;
  for (CFIndex i = 0; i < CFArrayGetCount(windows) && !open; i++) {
    CFDictionaryRef window = CFArrayGetValueAtIndex(windows, i);
    CFDictionaryRef bounds = CFDictionaryGetValue(window, kCGWindowBounds);
    int layer = 0, pid = 0;
    CGRect frame;
    if (!number(window, kCGWindowOwnerPID, &pid) || pid != parent) continue;
    if (!number(window, kCGWindowLayer, &layer) || layer != level) continue;
    if (!bounds || !CGRectMakeWithDictionaryRepresentation(bounds, &frame)) continue;
    for (uint32_t d = 0; d < count && !open; d++)
      open = CGRectEqualToRect(CGRectIntegral(frame), CGRectIntegral(CGDisplayBounds(displays[d])));
  }
  CFRelease(windows);
  return open;
}

static CGEventRef on_event(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *info) {
  (void)proxy;
  (void)info;
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    CGEventTapEnable(tap, true);
    return event;
  }
  const int64_t key = CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
  if (key != KEY_J && key != KEY_K) return event;
  if (type == kCGEventKeyDown) {
    const CGEventFlags all = kCGEventFlagMaskCommand | kCGEventFlagMaskShift | kCGEventFlagMaskAlternate |
                             kCGEventFlagMaskControl;
    rewritten[key] = (CGEventGetFlags(event) & all) == kCGEventFlagMaskCommand && overview_open();
    if (!rewritten[key]) return event;
  } else {
    if (!rewritten[key]) return event;
    rewritten[key] = false;
  }
  CGEventSetIntegerValueField(event, kCGKeyboardEventKeycode, key == KEY_J ? KEY_DOWN : KEY_UP);
  // What a real arrow key carries: no Command, but the keypad and fn bits.
  CGEventSetFlags(event, kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
  return event;
}

static void leave_with_omniwm(CFRunLoopTimerRef timer, void *info) {
  (void)timer;
  (void)info;
  if (getppid() == 1) exit(0);
}

// One instance: a config reload starts a new one, which takes over from the old.
static bool take_over(void) {
  char path[1024], text[32] = "";
  const char *tmp = getenv("TMPDIR");
  snprintf(path, sizeof path, "%s/omniwm-overview-keys.lock", tmp ? tmp : "/tmp");
  int file = open(path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0600);
  if (file < 0) return false;
  if (flock(file, LOCK_EX | LOCK_NB) != 0) {
    if (read(file, text, sizeof text - 1) > 0) {
      pid_t old = (pid_t)atoi(text);
      if (old > 1) kill(old, SIGTERM);
    }
    bool ours = false;
    for (int i = 0; i < 40 && !ours; i++) {
      usleep(50000);
      ours = flock(file, LOCK_EX | LOCK_NB) == 0;
    }
    if (!ours) return false;
  }
  snprintf(text, sizeof text, "%d", (int)getpid());
  return ftruncate(file, 0) == 0 && pwrite(file, text, strlen(text), 0) > 0;
}

int main(void) {
  if (!take_over()) return 1;
  tap = CGEventTapCreate(kCGSessionEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault,
                         CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp), on_event, NULL);
  if (!tap) return 2; // OmniWM has no Accessibility permission
  CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(NULL, tap, 0);
  CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
  CFRunLoopTimerRef timer =
      CFRunLoopTimerCreate(NULL, CFAbsoluteTimeGetCurrent() + 5, 5, 0, 0, leave_with_omniwm, NULL);
  CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopCommonModes);
  CFRunLoopRun();
  return 0;
}
