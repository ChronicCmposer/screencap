// Spawns `/usr/bin/log stream --style ndjson` for iOSScreenCaptureAssistant,
// usbmuxd and the com.apple.cmio subsystem, and re-logs each event as
// [sys:<process>]. If `log` fails to start or exits, that is logged and the app
// carries on without system logs.
#import <Foundation/Foundation.h>

@interface SCSystemLogStreamer : NSObject
- (instancetype)initWithDebugLevel:(BOOL)debug;
@property (nonatomic, readonly, copy) NSString *predicate;
@property (atomic, readonly) BOOL receivedFirstLine; // any stdout line, incl. the "Filtering..." header
@property (atomic, readonly) NSUInteger eventCount;  // parsed ndjson events
@property (atomic, readonly) BOOL running;
/// If set, sawWatchedEvent becomes YES once a parsed event's message contains it (self-test).
@property (atomic, copy) NSString *watchFor;
@property (atomic, readonly) BOOL sawWatchedEvent;
- (BOOL)start:(NSError **)error;
/// Terminates the child and waits (up to ~3 s, then SIGKILL) for it to exit; blocks the caller.
- (void)stop;
/// Same as -stop but on a background queue; `done` runs on the main queue.
- (void)stopWithCompletion:(void (^)(void))done;
@end
