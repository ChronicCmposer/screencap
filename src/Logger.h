// Thread-safe logger: every line goes to stderr, the per-launch log file and
// (batched, on the main thread) the on-screen log panel.
//
// No caller ever blocks on stderr: lines are handed to a dedicated writer thread
// through a bounded buffer and dropped (with a count) if stderr is not being read.
// A closed stderr (EPIPE; SIGPIPE must be ignored by the process) just disables
// that sink.
#import <Foundation/Foundation.h>
#include <time.h>

typedef NS_ENUM(NSInteger, SCLogLevel) {
    SCLogLevelDebug = 0,
    SCLogLevelInfo,
    SCLogLevelWarn,
    SCLogLevelError,
};

/// Monotonic seconds (CLOCK_UPTIME_RAW). Use for all durations.
static inline double SCNow(void) { return (double)clock_gettime_nsec_np(CLOCK_UPTIME_RAW) / 1e9; }

@interface SCLogger : NSObject

+ (instancetype)shared;

/// Lines below this level are dropped. Atomic; may be changed from any thread.
@property (atomic) SCLogLevel minimumLevel;
/// Absolute path of the current log file, nil until -openLogFile: succeeds.
@property (atomic, readonly, copy) NSString *logFilePath;
/// Max number of log files kept in the log directory (including the current one).
@property (nonatomic, readonly, class) NSUInteger maxLogFiles;

+ (NSString *)logDirectory;
+ (BOOL)parseLevel:(NSString *)s into:(SCLogLevel *)outLevel;
+ (NSString *)nameForLevel:(SCLogLevel)level;

/// Creates ~/Library/Logs/screencap/screencap-<UTC timestamp>.log (exclusively, holding
/// an flock on it for the life of the process) and prunes old files that no running
/// instance holds.
- (BOOL)openLogFile:(NSError **)error;
/// YES if the open log file still exists at logFilePath (same inode).
- (BOOL)logFileIntact;

- (void)logLevel:(SCLogLevel)level tag:(NSString *)tag message:(NSString *)message;
/// Logs at INFO regardless of minimumLevel (launch banner, self-test result).
- (void)logAlwaysTag:(NSString *)tag message:(NSString *)message;

/// Timeline milestone relative to the timeline origin (set by -resetTimelineOrigin,
/// called right before the CMIO opt-in). With once=YES only the first call per
/// event name is logged.
- (void)timeline:(NSString *)event once:(BOOL)once;
- (void)resetTimelineOrigin;
- (double)secondsSinceTimelineOrigin;

/// Receives batches of formatted lines on the main thread (~10 Hz). Lines logged
/// before the sink was set are delivered on the first batch (capped).
- (void)setUISink:(void (^)(NSArray<NSString *> *lines))sink;

/// Blocks until every queued line has been written to the file, and waits up to
/// ~0.5 s for stderr to drain (never longer, even if stderr is blocked).
- (void)flush;

@end

#define SCLOG_(lvl_, tag_, ...)                                                             \
    do {                                                                                    \
        SCLogger *scl__ = [SCLogger shared];                                                \
        if ((lvl_) >= scl__.minimumLevel)                                                   \
            [scl__ logLevel:(lvl_) tag:(tag_) message:[NSString stringWithFormat:__VA_ARGS__]]; \
    } while (0)

#define SCLogDebug(tag_, ...) SCLOG_(SCLogLevelDebug, tag_, __VA_ARGS__)
#define SCLogInfo(tag_, ...)  SCLOG_(SCLogLevelInfo, tag_, __VA_ARGS__)
#define SCLogWarn(tag_, ...)  SCLOG_(SCLogLevelWarn, tag_, __VA_ARGS__)
#define SCLogError(tag_, ...) SCLOG_(SCLogLevelError, tag_, __VA_ARGS__)
#define SCLogAlways(tag_, ...) [[SCLogger shared] logAlwaysTag:(tag_) message:[NSString stringWithFormat:__VA_ARGS__]]
