#import "Logger.h"
#include <errno.h>
#include <fcntl.h>
#include <os/lock.h>
#include <poll.h>
#include <stdio.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static const NSUInteger kMaxPendingUILines = 6000;
static BOOL SCWriteAll(int fd, const void *buf, size_t len);
static BOOL SCWriteAllWaiting(int fd, const void *buf, size_t len);
static const NSUInteger kMaxStderrBacklog = 256 * 1024; // bytes; beyond this stderr lines are dropped

@implementation SCLogger {
    dispatch_queue_t _queue;          // serialises formatting + file writes
    int _fd;                          // log file (O_APPEND, flock'ed); only touched on _queue after open
    NSDateFormatter *_formatter;      // only touched on _queue
    double _timelineOrigin;           // guarded by @synchronized(self)
    double _lastTimeline;
    NSMutableSet<NSString *> *_timelineOnce;

    // UI sink: guarded by _uiLock (never held while calling out), so the main
    // thread never waits for _queue.
    os_unfair_lock _uiLock;
    NSMutableArray<NSString *> *_pendingUI;
    BOOL _uiFlushScheduled;
    void (^_uiSink)(NSArray<NSString *> *);

    // stderr: bounded backlog drained by a dedicated thread; guarded by _errCond.
    NSCondition *_errCond;
    NSMutableData *_errBacklog;
    BOOL _errWriting, _errDead;
    NSUInteger _errDropped;
}
@synthesize logFilePath = _logFilePath;

+ (instancetype)shared {
    static SCLogger *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [SCLogger new]; });
    return s;
}

+ (NSUInteger)maxLogFiles { return 10; }

- (instancetype)init {
    if ((self = [super init])) {
        _queue = dispatch_queue_create("screencap.logger", DISPATCH_QUEUE_SERIAL);
        _fd = -1;
        _uiLock = OS_UNFAIR_LOCK_INIT;
        _errCond = [NSCondition new];
        _errBacklog = [NSMutableData data];
        NSThread *t = [[NSThread alloc] initWithTarget:self selector:@selector(stderrWriterLoop) object:nil];
        t.name = @"screencap.logger.stderr";
        [t start];
        _formatter = [NSDateFormatter new];
        _formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        _formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss.SSS";
        _pendingUI = [NSMutableArray array];
        _minimumLevel = SCLogLevelInfo;
        _timelineOrigin = _lastTimeline = SCNow();
        _timelineOnce = [NSMutableSet set];
    }
    return self;
}

+ (NSString *)logDirectory {
    NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
    return [[lib stringByAppendingPathComponent:@"Logs"] stringByAppendingPathComponent:@"screencap"];
}

+ (BOOL)parseLevel:(NSString *)s into:(SCLogLevel *)outLevel {
    NSDictionary *map = @{ @"debug": @(SCLogLevelDebug), @"info": @(SCLogLevelInfo),
                           @"warn": @(SCLogLevelWarn), @"warning": @(SCLogLevelWarn),
                           @"error": @(SCLogLevelError) };
    NSNumber *n = map[s.lowercaseString];
    if (!n) return NO;
    *outLevel = (SCLogLevel)n.integerValue;
    return YES;
}

+ (NSString *)nameForLevel:(SCLogLevel)level {
    switch (level) {
        case SCLogLevelDebug: return @"DEBUG";
        case SCLogLevelInfo:  return @"INFO";
        case SCLogLevelWarn:  return @"WARN";
        case SCLogLevelError: return @"ERROR";
    }
    return @"?";
}

- (BOOL)openLogFile:(NSError **)error {
    NSString *dir = [SCLogger logDirectory];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:error]) return NO;

    // UTC so names sort chronologically across DST / time-zone changes. O_EXCL (with a
    // numeric suffix on collision) so instances started in the same millisecond never
    // share a file; the flock marks the file as in use for -pruneLogDirectory.
    NSDateFormatter *f = [NSDateFormatter new];
    f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    f.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
    f.dateFormat = @"yyyyMMdd-HHmmss-SSS'Z'";
    NSString *stamp = [f stringFromDate:NSDate.date], *path = nil;
    int fd = -1;
    for (int n = 0; n < 100 && fd < 0; n++) {
        path = [dir stringByAppendingPathComponent:n ? [NSString stringWithFormat:@"screencap-%@-%d.log", stamp, n]
                                                     : [NSString stringWithFormat:@"screencap-%@.log", stamp]];
        fd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT | O_EXCL | O_CLOEXEC, 0644);
        if (fd < 0 && errno != EEXIST) break;
    }
    if (fd < 0) {
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:errno
                                            userInfo:@{ NSFilePathErrorKey: path ?: dir }];
        return NO;
    }
    flock(fd, LOCK_EX | LOCK_NB); // fresh file: cannot be contended
    dispatch_sync(_queue, ^{
        if (self->_fd >= 0) close(self->_fd);
        self->_fd = fd;
    });
    @synchronized (self) { _logFilePath = [path copy]; }
    [self pruneLogDirectory:dir keep:SCLogger.maxLogFiles];
    return YES;
}

/// Deletes the oldest screencap-*.log files beyond `keep`, skipping any file another
/// running instance still holds an flock on (its session log must not be lost).
- (void)pruneLogDirectory:(NSString *)dir keep:(NSUInteger)keep {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *names = [[fm contentsOfDirectoryAtPath:dir error:nil] filteredArrayUsingPredicate:
                      [NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'screencap-' AND SELF ENDSWITH '.log'"]];
    // Oldest first. Names from builds before the UTC switch (local time, no 'Z') are always
    // older than every UTC name, but east of UTC they would sort after the first UTC names
    // of the changeover day; so order legacy names before UTC names, each group by name.
    BOOL (^isUTC)(NSString *) = ^BOOL(NSString *n) {
        return [n rangeOfString:@"^screencap-[0-9]{8}-[0-9]{6}-[0-9]{3}Z(-[0-9]+)?\\.log$"
                        options:NSRegularExpressionSearch].location != NSNotFound;
    };
    names = [names sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        BOOL ua = isUTC(a), ub = isUTC(b);
        if (ua != ub) return ua ? NSOrderedDescending : NSOrderedAscending;
        return [a compare:b options:NSNumericSearch];
    }];
    for (NSUInteger i = 0; names.count > keep && i < names.count - keep; i++) {
        NSString *p = [dir stringByAppendingPathComponent:names[i]];
        if ([p isEqualToString:self.logFilePath]) continue;
        int fd = open(p.fileSystemRepresentation, O_RDONLY | O_CLOEXEC);
        if (fd < 0) continue;
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) unlink(p.fileSystemRepresentation); // not in use
        close(fd);
    }
}

- (BOOL)logFileIntact {
    __block struct stat open_st = {0};
    __block BOOL haveFD = NO;
    dispatch_sync(_queue, ^{ haveFD = self->_fd >= 0 && fstat(self->_fd, &open_st) == 0; });
    NSString *path = self.logFilePath;
    struct stat path_st;
    return haveFD && path && stat(path.fileSystemRepresentation, &path_st) == 0 &&
           path_st.st_ino == open_st.st_ino && path_st.st_dev == open_st.st_dev;
}

- (NSString *)logFilePath { @synchronized (self) { return _logFilePath; } }

static NSString *SCSingleLine(NSString *s) {
    if ([s rangeOfCharacterFromSet:NSCharacterSet.newlineCharacterSet].location == NSNotFound) return s;
    NSArray *parts = [s componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    return [[parts filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]]
            componentsJoinedByString:@" ⏎ "];
}

- (void)logLevel:(SCLogLevel)level tag:(NSString *)tag message:(NSString *)message {
    if (level < self.minimumLevel) return;
    [self emitLevel:level tag:tag message:message];
}

- (void)logAlwaysTag:(NSString *)tag message:(NSString *)message {
    [self emitLevel:SCLogLevelInfo tag:tag message:message];
}

- (void)emitLevel:(SCLogLevel)level tag:(NSString *)tag message:(NSString *)message {
    NSDate *now = [NSDate date];
    dispatch_async(_queue, ^{
        NSString *line = [NSString stringWithFormat:@"%@ %-5s [%@] %@\n",
                          [self->_formatter stringFromDate:now], [SCLogger nameForLevel:level].UTF8String,
                          tag ?: @"?", SCSingleLine(message ?: @"")];
        NSData *bytes = [line dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:YES];
        if (self->_fd >= 0) SCWriteAll(self->_fd, bytes.bytes, bytes.length);
        [self enqueueStderr:bytes];
        [self enqueueUILine:[line substringToIndex:line.length - 1]];
    });
}

/// Blocking write of the whole buffer (retries on EINTR / partial writes). Returns NO on error.
static BOOL SCWriteAll(int fd, const void *buf, size_t len) {
    const char *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) { if (errno == EINTR) continue; return NO; }
        p += n; len -= (size_t)n;
    }
    return YES;
}

/// Like SCWriteAll, but for an fd that may be non-blocking (stderr inherited with O_NONBLOCK
/// set on the shared file description): EAGAIN waits in poll() until the reader catches up
/// instead of failing. Fails only on a real error (EPIPE: reader gone, EBADF, EIO, ...).
static BOOL SCWriteAllWaiting(int fd, const void *buf, size_t len) {
    const char *p = buf;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n < 0) {
            if (errno == EINTR) continue;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return NO;
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            int r = poll(&pfd, 1, 1000);
            if (r < 0 && errno != EINTR) return NO;
            if (r > 0 && (pfd.revents & POLLNVAL)) { errno = EBADF; return NO; }
            continue; // writable, timed out (re-check), or POLLERR/POLLHUP (the write reports EPIPE)
        }
        p += n; len -= (size_t)n;
    }
    return YES;
}

#pragma mark stderr sink

- (void)enqueueStderr:(NSData *)bytes {
    [_errCond lock];
    if (!_errDead) {
        if (_errBacklog.length + bytes.length > kMaxStderrBacklog) {
            _errDropped++; // stderr is not being read (pipe full, terminal paused): drop, never block
        } else {
            if (_errDropped) {
                [_errBacklog appendData:[[NSString stringWithFormat:@"[screencap: %lu line(s) dropped from stderr because it was not being read; see the log file]\n",
                                          (unsigned long)_errDropped] dataUsingEncoding:NSUTF8StringEncoding]];
                _errDropped = 0;
            }
            [_errBacklog appendData:bytes];
            [_errCond signal];
        }
    }
    [_errCond unlock];
}

- (void)stderrWriterLoop {
    for (;;) {
        @autoreleasepool {
            [_errCond lock];
            while (_errBacklog.length == 0) [_errCond wait];
            NSData *chunk = [_errBacklog copy];
            _errBacklog.length = 0;
            _errWriting = YES;
            [_errCond unlock];

            // May block (or wait in poll on a non-blocking stderr); only this thread waits.
            BOOL ok = SCWriteAllWaiting(STDERR_FILENO, chunk.bytes, chunk.length);
            int e = errno;

            [_errCond lock];
            _errWriting = NO;
            if (!ok && !_errDead) {
                _errDead = YES; // EPIPE (reader gone) or another real error (never EAGAIN): stop using stderr
                dispatch_async(_queue, ^{
                    NSString *msg = [NSString stringWithFormat:@"%@ WARN  [app] stderr closed (%s); continuing with log panel + file only\n",
                                     [self->_formatter stringFromDate:NSDate.date], strerror(e)];
                    NSData *d = [msg dataUsingEncoding:NSUTF8StringEncoding];
                    if (self->_fd >= 0) SCWriteAll(self->_fd, d.bytes, d.length);
                });
            }
            if (_errDead) _errBacklog.length = 0;
            [_errCond broadcast];
            [_errCond unlock];
        }
    }
}

#pragma mark UI sink

- (void)enqueueUILine:(NSString *)line {
    os_unfair_lock_lock(&_uiLock);
    [_pendingUI addObject:line];
    if (_pendingUI.count > kMaxPendingUILines)
        [_pendingUI removeObjectsInRange:NSMakeRange(0, _pendingUI.count - kMaxPendingUILines)];
    BOOL schedule = _uiSink && !_uiFlushScheduled;
    if (schedule) _uiFlushScheduled = YES;
    os_unfair_lock_unlock(&_uiLock);
    if (schedule) [self scheduleUIFlush];
}

- (void)scheduleUIFlush {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&self->_uiLock);
        NSArray *lines = [self->_pendingUI copy];
        [self->_pendingUI removeAllObjects];
        self->_uiFlushScheduled = NO;
        void (^sink)(NSArray<NSString *> *) = self->_uiSink;
        os_unfair_lock_unlock(&self->_uiLock);
        if (sink && lines.count) sink(lines);
    });
}

- (void)setUISink:(void (^)(NSArray<NSString *> *))sink {
    os_unfair_lock_lock(&_uiLock);
    _uiSink = [sink copy];
    BOOL schedule = _uiSink && !_uiFlushScheduled && _pendingUI.count;
    if (schedule) _uiFlushScheduled = YES;
    os_unfair_lock_unlock(&_uiLock);
    if (schedule) [self scheduleUIFlush];
}

- (void)resetTimelineOrigin {
    @synchronized (self) { _timelineOrigin = _lastTimeline = SCNow(); [_timelineOnce removeAllObjects]; }
}

- (double)secondsSinceTimelineOrigin {
    @synchronized (self) { return SCNow() - _timelineOrigin; }
}

- (void)timeline:(NSString *)event once:(BOOL)once {
    double now = SCNow(), since, delta;
    @synchronized (self) {
        if (once) {
            if ([_timelineOnce containsObject:event]) return;
            [_timelineOnce addObject:event];
        }
        since = now - _timelineOrigin;
        delta = now - _lastTimeline;
        _lastTimeline = now;
    }
    SCLogInfo(@"timeline", @"+%.3fs %@ (%.3fs after previous milestone)", since, event, delta);
}

- (void)flush {
    dispatch_sync(_queue, ^{}); // file writes are unbuffered write(2)s; draining the queue suffices
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.5];
    [_errCond lock];
    while (!_errDead && (_errBacklog.length || _errWriting) && [_errCond waitUntilDate:deadline]) {}
    [_errCond unlock];
}

@end
