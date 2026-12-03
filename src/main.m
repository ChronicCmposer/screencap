// screencap — view/hear an iPhone over USB (CoreMediaIO screen capture) and log
// every layer of the connection: app, CMIO, USB (IOKit) and system logs.
//
//   screencap                       GUI
//   screencap --selftest            headless checks, exit 0 iff all non-device steps pass
//   screencap --log-level debug     more detail (app + `log stream --level debug`)
#import <Cocoa/Cocoa.h>
#import "AppDelegate.h"
#import "Logger.h"
#import "SelfTest.h"
#include <signal.h>

static void SCUsage(FILE *f) {
    fprintf(f, "usage: screencap [--selftest] [--log-level debug|info|warn|error]\n"
               "  --selftest         run headless checks and exit (0 = pass)\n"
               "  --log-level LEVEL  minimum level for app lines; 'debug' also streams debug-level system logs (default: info)\n"
               "logs: %s/screencap-<UTC timestamp>.log (last %lu kept)\n",
            [SCLogger logDirectory].fileSystemRepresentation, (unsigned long)SCLogger.maxLogFiles);
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        // A closed stderr (`screencap 2>&1 | head`, pager quit) must not kill the process:
        // writes then fail with EPIPE and the logger drops the stderr sink. (NSTask resets
        // signal dispositions, so the `log stream` child still gets the default SIGPIPE.)
        signal(SIGPIPE, SIG_IGN);
        BOOL selftest = NO;
        SCLogLevel level = SCLogLevelInfo;
        NSMutableArray *ignored = [NSMutableArray array];
        for (int i = 1; i < argc; i++) {
            NSString *a = @(argv[i]);
            if ([a isEqualToString:@"--selftest"]) {
                selftest = YES;
            } else if ([a isEqualToString:@"--log-level"] || [a hasPrefix:@"--log-level="]) {
                NSString *v = nil;
                if ([a hasPrefix:@"--log-level="]) v = [a substringFromIndex:12];
                else if (i + 1 < argc) v = @(argv[++i]);
                if (!v || ![SCLogger parseLevel:v into:&level]) {
                    fprintf(stderr, "screencap: invalid --log-level value '%s'\n", v.UTF8String ?: "");
                    SCUsage(stderr);
                    return 2;
                }
            } else if ([a isEqualToString:@"--help"] || [a isEqualToString:@"-h"]) {
                SCUsage(stdout);
                return 0;
            } else if ([a hasPrefix:@"-psn_"]) {
                // Finder/LaunchServices process serial number; ignore.
            } else if ([a hasPrefix:@"-NS"] || [a hasPrefix:@"-Apple"]) {
                if (i + 1 < argc) i++; // user-defaults style "-Key value"
            } else {
                [ignored addObject:a];
            }
        }

        SCLogger *logger = [SCLogger shared];
        logger.minimumLevel = level;
        NSError *err = nil;
        BOOL fileOK = [logger openLogFile:&err];
        if (!fileOK) fprintf(stderr, "screencap: cannot open log file in %s: %s\n",
                             [SCLogger logDirectory].fileSystemRepresentation, err.localizedDescription.UTF8String);
        NSDictionary *info = NSBundle.mainBundle.infoDictionary;
        // Written at every --log-level so each log file identifies its run.
        SCLogAlways(@"app", @"screencap %@ (%@) pid %d on macOS %@; mode=%@ log-level=%@",
                  info[@"CFBundleShortVersionString"] ?: @"?", info[@"CFBundleIdentifier"] ?: @"no bundle",
                  getpid(), NSProcessInfo.processInfo.operatingSystemVersionString,
                  selftest ? @"selftest" : @"gui", [SCLogger nameForLevel:level]);
        SCLogAlways(@"app", @"log file: %@", logger.logFilePath ?: @"<none>");
        if (ignored.count) SCLogWarn(@"app", @"ignoring unknown arguments: %@", [ignored componentsJoinedByString:@" "]);

        if (selftest) return SCRunSelfTest(level);

        NSApplication *app = NSApplication.sharedApplication;
        app.activationPolicy = NSApplicationActivationPolicyRegular;
        SCAppDelegate *delegate = [[SCAppDelegate alloc] initWithLogLevel:level];
        app.delegate = delegate;

        // Ctrl-C / kill from a terminal: terminate cleanly so the `log` child is stopped and the log flushed.
        NSMutableArray *sources = [NSMutableArray array];
        for (NSNumber *sig in @[ @(SIGINT), @(SIGTERM), @(SIGHUP) ]) {
            signal(sig.intValue, SIG_IGN);
            dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig.intValue, 0, dispatch_get_main_queue());
            dispatch_source_set_event_handler(src, ^{
                SCLogInfo(@"app", @"received signal %d; terminating", sig.intValue);
                [NSApp terminate:nil];
            });
            dispatch_resume(src);
            [sources addObject:src];
        }
        [app activateIgnoringOtherApps:YES];
        [app run];
        (void)sources;
    }
    return 0;
}
