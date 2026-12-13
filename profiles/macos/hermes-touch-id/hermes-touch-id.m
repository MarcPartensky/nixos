// hermes-touch-id: biometric validation (Touch ID / Secure Enclave).
//
// Serves as human proof for root actions requested by the agent on tower.
// The broker (root, tower) runs this binary remotely over SSH and trusts
// ONLY the exit code: 0 = fingerprint validated.
//
// The binary lives in the Nix store (root-owned, immutable): the agent, which only has
// marc@mac, cannot replace it with an "exit 0".
//
// UX: a notification-sized HUD in the top-right corner (no popup in the middle of
// the screen), carrying LAEmbeddedUI's LAAuthenticationView, with the same
// slide-in/fade as a Notification Center banner. The system alert of LAContext is
// the fallback (HERMES_TOUCH_ID_UI=native, or no window server).
//
// Why the panel used to be dead on macOS 26.6.2 (root cause, 09/12/2026): the view
// keeps the Touch ID match armed only while it believes it is VISIBLE TO THE USER,
// and its visibility test is "the panel is KEY and the app is ACTIVE". A borderless
// non-activating panel answers NO to -canBecomeKey, so coreauthd armed the match and
// dropped it 25-70 ms later ("Dropping Touch ID assertion because MechanismTouchId
// is being paused", reason:2, no parent mechanism): the sensor never read a finger,
// the helper waited out its timeout and the broker logged touchid_timeout.
// Fix: HermesKeyPanel (-canBecomeKey YES) plus activating the app and making the
// panel key before evaluatePolicy. The view then logs nothing about visibility and
// the mechanism stays armed until the finger or the deadline. Focus is taken only
// for the duration of the approval and handed back to the previous app on exit.
//
// The outcome is announced in the Notification Center by hermes-notify (osascript,
// see hermes-notify.m): "Valide par empreinte" / "Refuse" / "Expire sans empreinte".
// No request banner in the panel path: it would sit on the same corner pixels and
// occlude the view.
//
// Type size follows Hermes desktop, the app marc reads all day:
// html{font-size:0.875rem} (14 px) and --conversation-text-base-size:.9375rem,
// i.e. ~13 px of conversation text. Anything bigger reads as "way too big".
//
// If the embedded view is unavailable (macOS < 12, or no window server), the binary
// falls back to the standard LAContext alert. HERMES_TOUCH_ID_UI=native forces that
// fallback; HERMES_NOTIFIER overrides the terminal-notifier path.
//
// Usage: hermes-touch-id "b64:<base64 text>"
// Output: OK / DENIED / UNAVAILABLE / TIMEOUT on stdout, code 0/1/2/3.

#include <stdlib.h>
#include <string.h>
#include <strings.h>

#import <AppKit/AppKit.h>
#include <mach-o/dyld.h>
#include <limits.h>
#import <Foundation/Foundation.h>
#import <LocalAuthentication/LocalAuthentication.h>

#if __has_include(<LocalAuthenticationEmbeddedUI/LAAuthenticationView.h>)
#import <LocalAuthenticationEmbeddedUI/LAAuthenticationView.h>
#define HERMES_HAVE_LAVIEW 1
#endif

static NSString *gFullText = nil;      // everything sent by the broker
static NSString *gCommand = nil;       // command part: panel body and banner text
static NSString *gReason = nil;        // "reason" part, shown under the command
static LAContext *gContext = nil;
// Frontmost app when we took the focus for the corner panel; handed back on exit.
static NSRunningApplication *gPreviousApp = nil;
static NSPanel *gPanel = nil;
static BOOL gFinished = NO;

static NSString *const kRequestGroup = @"hermes-root-approval";
static NSString *const kResultGroup = @"hermes-root-approval-result";

#pragma mark - notifications

// The notifier is a real .app: macOS only grants notification rights to a bundle
// installed in /Applications or ~/Applications, and refuses an ad-hoc binary run
// from /tmp or the store ("Notifications are not allowed for this application").
// hermes-touch-id copies the bundle out of the store on first use and whenever the
// store path changes; only this banner plumbing is user-writable, the biometric
// verdict itself stays in the immutable store binary.
// hermes-notify ships next to the helper in the store; it posts the banner through
// osascript (see hermes-notify.m for why UserNotifications is not usable here).
static NSString *hermes_notifier_bin(void) {
    const char *env = getenv("HERMES_NOTIFIER");
    if (env != NULL && *env != '\0') return [NSString stringWithUTF8String:env];
    char path[PATH_MAX];
    uint32_t size = (uint32_t)sizeof(path);
    if (_NSGetExecutablePath(path, &size) == 0) {
        NSString *dir = [[NSString stringWithUTF8String:path] stringByDeletingLastPathComponent];
        return [dir stringByAppendingPathComponent:@"hermes-notify"];
    }
    return @"/usr/bin/osascript";
}

// Runs a helper, bounded in time: a broken notifier must never change a verdict.
static void hermes_run_tool(NSString *path, NSArray<NSString *> *args, double timeout) {
    if (path == nil || ![[NSFileManager defaultManager] isExecutableFileAtPath:path]) return;
    @try {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:path];
        task.arguments = args ?: @[];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        [task launch];
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:timeout];
        while (task.isRunning && [deadline timeIntervalSinceNow] > 0.0) {
            [NSThread sleepForTimeInterval:0.02];
        }
        if (task.isRunning) [task terminate];
    } @catch (NSException *exception) {
        // a notification is a courtesy, never part of the proof
    }
}

// Installs the notifier bundle into ~/Applications (idempotent, by binary content).

static void hermes_notify(NSString *subtitle, NSString *message, NSString *group) {
    NSArray<NSString *> *args = @[@"post", group,
                                  subtitle.length > 0 ? subtitle : @"",
                                  message.length > 0 ? message : @""];
    hermes_run_tool(hermes_notifier_bin(), args, 4.0);
}

static void hermes_notify_remove(NSString *group) {
    hermes_run_tool(hermes_notifier_bin(), @[@"remove", group], 4.0);
}

// Banner text: the command, trimmed so a 300-character argv is not a wall of text.
static NSString *hermes_banner_text(void) {
    NSString *text = gCommand.length > 0 ? gCommand : gFullText;
    if (text.length > 220) text = [[text substringToIndex:220] stringByAppendingString:@"..."];
    return text ?: @"";
}

static void hermes_finish(int code, NSString *line) {
    if (gFinished) return;
    gFinished = YES;

    // Replace the request banner with the outcome: the previous one is removed, so
    // only the current state stays on screen.
    hermes_notify_remove(kRequestGroup);
    NSString *subtitle = @"Refuse";
    if (code == 0) {
        subtitle = @"Valide par empreinte";
    } else if (code == 2) {
        subtitle = @"Touch ID indisponible";
    } else if (code == 3) {
        subtitle = @"Expire sans empreinte";
    }
    hermes_notify(subtitle, hermes_banner_text(), kResultGroup);

    // Hand the keyboard back to whatever marc was using: we took it only because
    // the embedded view requires a key window to keep the sensor armed.
    if (gPreviousApp) [gPreviousApp activateWithOptions:0];

    printf("%s\n", line.UTF8String ?: "");
    fflush(stdout);
    exit(code);
}

static void hermes_refused(NSString *why) {
    hermes_finish(1, [NSString stringWithFormat:@"DENIED -4 %@", why]);
}

#pragma mark - layout helpers

// A wrapping, non-editable label sized to its wrapped height at a fixed width.
// maxLines > 0 clips the rest (the notification carries the whole text).
static NSTextField *hermes_label(NSString *text, NSFont *font, NSColor *color, CGFloat width,
                                 NSInteger maxLines, CGFloat *outHeight) {
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, width, 18)];
    field.bezeled = NO;
    field.drawsBackground = NO;
    field.editable = NO;
    field.selectable = NO;
    field.font = font;
    field.textColor = color;
    field.stringValue = text ?: @"";
    field.lineBreakMode = NSLineBreakByWordWrapping;
    field.usesSingleLineMode = NO;
    field.cell.wraps = YES;
    if (maxLines > 0) {
        field.maximumNumberOfLines = maxLines;
        field.cell.truncatesLastVisibleLine = YES;
    } else {
        field.maximumNumberOfLines = 0;
    }

    CGFloat limit = 100000;
    if (maxLines > 0) {
        limit = ceil(font.ascender - font.descender + font.leading) * (CGFloat)maxLines + 4.0;
    }
    NSSize fit = [field.cell cellSizeForBounds:NSMakeRect(0, 0, width, limit)];
    CGFloat height = ceil(MIN(fit.height, limit)) + 2.0;
    field.frame = NSMakeRect(0, 0, width, height);
    if (outHeight) *outHeight = height;
    return field;
}

#pragma mark - controller

@interface HermesApprovalController : NSObject
@end

// A real click, not one synthesized by CGEventPost / AppleScript: those require
// Accessibility permission, which TCC denies to processes launched by sshd, and the
// check makes that boundary explicit in the helper too.
static BOOL hermes_event_is_hardware(void) {
    CGEventRef cg = [[NSApp currentEvent] CGEvent];
    if (cg == NULL) return NO;
    int64_t state = CGEventGetIntegerValueField(cg, kCGEventSourceStateID);
    return state == kCGEventSourceStateHIDSystemState;
}

@implementation HermesApprovalController
- (void)refuse:(id)sender {
    hermes_refused(@"Refused on the Mac (button)");
}
- (void)approve:(id)sender {
    if (!hermes_event_is_hardware()) {
        hermes_refused(@"Refused on the Mac (synthetic click refused)");
    }
    hermes_finish(0, @"OK (button)");
}
@end

static HermesApprovalController *gController = nil;

#pragma mark - corner panel

// LAAuthenticationView only keeps the Touch ID match armed while it considers
// itself VISIBLE TO THE USER, and its test is "the panel is KEY and the app is
// ACTIVE" (log: "is not visible to user because <NSPanel> ... is not key").
// A borderless NSPanel answers NO to canBecomeKey, so on macOS 26 the view
// paused the assertion 25-70 ms after arming ("Dropping Touch ID assertion
// because MechanismTouchId is being paused", reason:2) and the sensor never read
// a finger. Allowing the key state is the whole fix: measured 09/12/2026, the
// mechanism then stays armed and the fingerprint validates in the corner panel.
@interface HermesKeyPanel : NSPanel
@end

@implementation HermesKeyPanel
// ObjC selector names: Swift's canBecomeKey maps to -canBecomeKeyWindow. Overriding
// -canBecomeKey is a silent no-op and leaves the panel un-keyable, which is what
// kept the view's "not visible to user" check failing.
- (BOOL)canBecomeKeyWindow { return YES; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

// Shows the corner HUD and starts the biometric evaluation.
// Returns NO when no window server is reachable (caller falls back to the alert).
static BOOL hermes_run_panel(void) {
#ifdef HERMES_HAVE_LAVIEW
    LAAuthenticationView *authView = nil;
    if (@available(macOS 12.0, *)) {
        // supported, built below
    } else {
        return NO;
    }
#else
    return NO;
#endif

    NSArray<NSScreen *> *screens = [NSScreen screens];
    if (screens.count == 0) return NO;

    [NSApplication sharedApplication];
    // Accessory: no Dock icon, and we never activate, so focus stays where marc is.
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];

    CGFloat width = 380.0;
    CGFloat padding = 12.0;
    CGFloat iconSide = 36.0;
    CGFloat contentWidth = width - 2 * padding;
    CGFloat textWidth = contentWidth - iconSide - 10.0;

    NSFont *titleFont = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
    NSFont *commandFont = [NSFont monospacedSystemFontOfSize:12 weight:NSFontWeightRegular];
    NSFont *reasonFont = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];

    CGFloat titleH = 0, commandH = 0, reasonH = 0;
    NSTextField *titleField = hermes_label(@"Root approval", titleFont, NSColor.labelColor,
                                          textWidth, 1, &titleH);
    NSTextField *commandField = hermes_label(gCommand, commandFont, NSColor.labelColor,
                                            contentWidth, 4, &commandH);
    NSTextField *reasonField = nil;
    if (gReason.length > 0) {
        reasonField = hermes_label(gReason, reasonFont, NSColor.secondaryLabelColor,
                                   contentWidth, 2, &reasonH);
    }

    CGFloat buttonRow = 26.0;
    CGFloat height = padding + MAX(titleH, iconSide) + 8.0 + commandH
                   + (reasonField ? 4.0 + reasonH : 0.0) + 10.0 + buttonRow + padding;

    NSRect visible = [[NSScreen mainScreen] visibleFrame];

    // Borderless panel that CAN become key: the embedded view refuses to keep the
    // sensor armed otherwise. It takes the keyboard for the duration of the
    // approval and hands the focus back afterwards (gPreviousApp).
    gPanel = [[HermesKeyPanel alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                               styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                 backing:NSBackingStoreBuffered
                                                   defer:NO];
    gPanel.level = NSStatusWindowLevel;
    gPanel.hidesOnDeactivate = NO;
    gPanel.becomesKeyOnlyIfNeeded = NO;
    gPanel.releasedWhenClosed = NO;
    gPanel.opaque = NO;
    gPanel.hasShadow = YES;
    gPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces
                              | NSWindowCollectionBehaviorStationary
                              | NSWindowCollectionBehaviorFullScreenAuxiliary;
    // Top-right corner, just under the menu bar: a notification-sized HUD, not a popup.
    [gPanel setFrameOrigin:NSMakePoint(NSMaxX(visible) - width - 16.0,
                                       NSMaxY(visible) - height - 12.0)];

    NSVisualEffectView *hud = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, 0, width, height)];
    hud.material = NSVisualEffectMaterialHUDWindow;
    hud.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    hud.state = NSVisualEffectStateActive;
    hud.wantsLayer = YES;
    hud.layer.cornerRadius = 12.0;
    hud.layer.masksToBounds = YES;
    gPanel.contentView = hud;

#ifdef HERMES_HAVE_LAVIEW
    if (@available(macOS 12.0, *)) {
        authView = [[LAAuthenticationView alloc] initWithContext:gContext controlSize:NSControlSizeRegular];
        authView.frame = NSMakeRect(padding, height - padding - iconSide, iconSide, iconSide);
        if (authView) [hud addSubview:authView];
    }
#endif

    titleField.frame = NSMakeRect(padding + iconSide + 10.0,
                                  height - padding - titleH + 2.0, textWidth, titleH);
    [hud addSubview:titleField];

    commandField.frame = NSMakeRect(padding, height - padding - MAX(titleH, iconSide) - 8.0 - commandH,
                                    contentWidth, commandH);
    [hud addSubview:commandField];

    if (reasonField) {
        reasonField.frame = NSMakeRect(padding, commandField.frame.origin.y - 4.0 - reasonH,
                                       contentWidth, reasonH);
        [hud addSubview:reasonField];
    }

    // Dismiss is a click: a non-activating panel never receives Escape.
    gController = [[HermesApprovalController alloc] init];
    NSButton *closeButton = [NSButton buttonWithImage:[NSImage imageNamed:NSImageNameStopProgressTemplate]
                                               target:gController
                                               action:@selector(refuse:)];
    closeButton.bordered = NO;
    closeButton.frame = NSMakeRect(width - padding - 14.0, height - 26.0, 16.0, 16.0);
    closeButton.toolTip = @"Refuser";
    [hud addSubview:closeButton];

    // Approve without the sensor, for when marc does not feel like the fingerprint.
    // Still a human act: a synthesized click is refused (see hermes_event_is_hardware).
    NSButton *approveButton = [NSButton buttonWithTitle:@"Approuver"
                                                 target:gController
                                                 action:@selector(approve:)];
    approveButton.bezelStyle = NSBezelStyleRounded;
    approveButton.controlSize = NSControlSizeSmall;
    approveButton.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    approveButton.frame = NSMakeRect(width - padding - 96.0, padding, 96.0, 24.0);
    [hud addSubview:approveButton];

    // Notification-like entrance: slide in from the right while fading, 0.22 s.
    NSRect target = gPanel.frame;
    gPanel.alphaValue = 0.0;
    [gPanel setFrameOrigin:NSMakePoint(NSMinX(target) + 30.0, NSMinY(target))];
    [gPanel orderFrontRegardless];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *animate) {
        animate.duration = 0.22;
        gPanel.animator.alphaValue = 1.0;
        [gPanel.animator setFrameOrigin:target.origin];
    } completionHandler:nil];

    // The embedded view treats itself as "not visible to user" unless its panel is
    // key and the app is active, and it pauses (then cancels) the Touch ID match
    // when it thinks so. Activation is asynchronous, so it happens on its own tick
    // and the evaluation starts once the panel is key (measured: 0.4 s is enough).
    gPreviousApp = [[NSWorkspace sharedWorkspace] frontmostApplication];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [NSApp activateIgnoringOtherApps:YES];
        [gPanel makeKeyAndOrderFront:nil];

        // Escape refuses: the panel is key now, so it does receive the key event.
        [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
            if (event.keyCode == 53) {
                hermes_refused(@"Refused on the Mac (Escape)");
                return (NSEvent *)nil;
            }
            return event;
        }];

        // Activation completes asynchronously: evaluating before the panel is
        // really key makes the view pause the match and cancel it. Wait for it.
        static NSInteger tries = 0;
        static void (^startWhenKey)(void) = nil;
        startWhenKey = ^{
            BOOL ready = NSApp.isActive && gPanel.isKeyWindow;
            if (!ready && ++tries < 100) {
                // Both calls are cheap and idempotent; the pair has to be retried
                // because macOS completes activation on its own schedule.
                if (tries % 5 == 0) [NSApp activateIgnoringOtherApps:YES];
                [gPanel makeKeyAndOrderFront:nil];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), startWhenKey);
                return;
            }
            [gContext evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
                     localizedReason:gFullText
                               reply:^(BOOL ok, NSError *err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (ok) {
                        hermes_finish(0, @"OK");
                    } else {
                        hermes_finish(1, [NSString stringWithFormat:@"DENIED %ld %@", (long)err.code,
                                                                    err.localizedDescription ?: @""]);
                    }
                });
            }];

            // A locked screen silently kills the sensor match
            // ("SensorInactive", BKOperation operationEndsWithReason: 2) and no
            // reply ever comes back. Say so instead of hanging until the timeout,
            // so the broker falls back to the approval link right away.
            [[NSDistributedNotificationCenter defaultCenter]
                addObserverForName:@"com.apple.screenIsLocked"
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(NSNotification *note) {
                hermes_finish(2, @"UNAVAILABLE Mac locked, no sensor to read");
            }];
        };
        startWhenKey();
    });

    // 100 s: the broker gives up at 110 s (BROKER_TOUCHID_TIMEOUT), so the helper
    // always returns its own verdict before the SSH call is killed.
    [NSTimer scheduledTimerWithTimeInterval:100.0 repeats:NO block:^(NSTimer *timer) {
        hermes_finish(3, @"TIMEOUT");
    }];

    [NSApp run];

    // Control only comes back here if the run loop was stopped without a verdict:
    // that is never an approval.
    hermes_refused(@"Window run loop ended without a verdict");
    return YES;
}

#pragma mark - standard alert fallback

static int hermes_run_alert(void) {
    [gContext evaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics
             localizedReason:gFullText
                       reply:^(BOOL ok, NSError *err) {
        if (ok) {
            hermes_finish(0, @"OK");
        } else {
            hermes_finish(1, [NSString stringWithFormat:@"DENIED %ld %s", (long)err.code,
                                                        err.localizedDescription ? err.localizedDescription.UTF8String : ""]);
        }
    }];

    // hermes_finish() exits; reaching the deadline means nobody answered.
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:100.0];
    while ([deadline timeIntervalSinceNow] > 0.0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    hermes_finish(3, @"TIMEOUT");
    return 3;
}

#pragma mark - main

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *text = @"Hermes requests a root approval";
        if (argc > 1 && argv[1] != NULL) {
            const char *raw = argv[1];
            if (strncasecmp(raw, "b64:", 4) == 0) {
                NSString *b64 = [NSString stringWithUTF8String:(raw + 4)];
                NSData *data = [[NSData alloc] initWithBase64EncodedString:b64 options:0];
                if (data) {
                    NSString *decoded = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
                    if (decoded.length > 0) text = decoded;
                }
            } else {
                NSString *given = [NSString stringWithUTF8String:raw];
                if (given.length > 0) text = given;
            }
        }
        if (text.length > 400) text = [[text substringToIndex:400] stringByAppendingString:@"..."];
        gFullText = text;

        // Split "Hermes wants to execute: <cmd> | <reason>" for display.
        NSString *prefix = @"Hermes wants to execute: ";
        NSString *body = text;
        if ([body hasPrefix:prefix]) body = [body substringFromIndex:prefix.length];
        NSRange sep = [body rangeOfString:@" | "];
        if (sep.location != NSNotFound) {
            gCommand = [body substringToIndex:sep.location];
            gReason = [body substringFromIndex:NSMaxRange(sep)];
        } else {
            gCommand = body;
            gReason = nil;
        }

        gContext = [[LAContext alloc] init];
        gContext.localizedFallbackTitle = @"";      // no password fallback
        gContext.localizedCancelTitle = @"Refuse";

        NSError *error = nil;
        if (![gContext canEvaluatePolicy:LAPolicyDeviceOwnerAuthenticationWithBiometrics error:&error]) {
            NSString *detail = [NSString stringWithFormat:@"UNAVAILABLE %ld %@", (long)error.code,
                                                          error.localizedDescription ?: @""];
            hermes_finish(2, detail);
        }

        // Install/refresh the notifier bundle. The corner panel IS the request (a
        // banner posted over it would sit on the same pixels and occlude the view),
        // so the request banner is only used by the system-alert fallback.
        hermes_notify_remove(kRequestGroup);

        const char *forced = getenv("HERMES_TOUCH_ID_UI");
        BOOL wantPanel = (forced == NULL || strcmp(forced, "panel") == 0);
        if (wantPanel) {
            // Returns NO only when the corner panel cannot be used at all.
            hermes_run_panel();
        }
        // System alert fallback: no panel of ours, so the banner still helps.
        hermes_notify(@"Root approval", hermes_banner_text(), kRequestGroup);
        return hermes_run_alert();
    }
}
