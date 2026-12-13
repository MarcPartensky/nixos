// hermes-notify: posts the Hermes banners through osascript.
//
// Why not UNUserNotificationCenter: macOS only grants notification rights to a
// bundle that LaunchServices registered AND that the user allowed, and it records
// a permanent Denied for a bundle id that asks without a live UI. Our helper is
// spawned by sshd, so every attempt landed in Denied and the banners never
// appeared (usernoted: "ineligible ... authorizationStatus: Denied"). An ad-hoc
// signed bundle cannot recover from that without root or Full Disk Access.
// `osascript -e 'display notification ...'` posts through the already-authorized
// script host instead: a normal banner, with title and subtitle, no permission
// dance, no bundle to copy, sign and register.
//
// Usage:
//   hermes-notify post   <identifier> [subtitle] [message]
//   hermes-notify remove <identifier>            (banners self-dismiss: no-op)
// Exit: 0 posted, 1 osascript failed, 64 bad usage.

#import <Foundation/Foundation.h>

// AppleScript string literal: backslash and double quote are the only escapes.
static NSString *hermes_escaped(NSString *text) {
    NSMutableString *out = [NSMutableString stringWithCapacity:text.length + 8];
    for (NSUInteger i = 0; i < text.length; i++) {
        unichar c = [text characterAtIndex:i];
        if (c == '\\' || c == '"') [out appendString:@"\\"];
        [out appendFormat:@"%C", c];
    }
    return out;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSString *command = argc > 1 ? [NSString stringWithUTF8String:argv[1]] : @"";
        if ([command isEqualToString:@"remove"]) return 0;
        if (![command isEqualToString:@"post"] || argc < 3) {
            fprintf(stderr, "usage: hermes-notify post <identifier> [subtitle] [message]\n"
                            "       hermes-notify remove <identifier>\n");
            return 64;
        }

        NSString *subtitle = (argc > 3) ? [NSString stringWithUTF8String:argv[3]] : @"";
        NSString *message = (argc > 4) ? [NSString stringWithUTF8String:argv[4]] : @"";
        if (message.length == 0) message = subtitle;

        NSMutableString *script = [NSMutableString stringWithString:@"display notification \""];
        [script appendString:hermes_escaped(message)];
        [script appendString:@"\" with title \"Hermes\""];
        if (subtitle.length > 0 && ![subtitle isEqualToString:message]) {
            [script appendString:@" subtitle \""];
            [script appendString:hermes_escaped(subtitle)];
            [script appendString:@"\""];
        }

        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/osascript"];
        task.arguments = @[@"-e", script];
        task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
        task.standardError = [NSFileHandle fileHandleWithNullDevice];
        NSError *launchError = nil;
        if (![task launchAndReturnError:&launchError]) {
            fprintf(stderr, "osascript failed to start: %s\n",
                    launchError.localizedDescription.UTF8String ?: "");
            return 1;
        }
        [task waitUntilExit];
        return task.terminationStatus == 0 ? 0 : 1;
    }
}
