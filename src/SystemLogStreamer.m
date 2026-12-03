#import "SystemLogStreamer.h"
#import "Logger.h"
#include <signal.h>

@implementation SCSystemLogStreamer {
    BOOL _debug;
    NSTask *_task;
    dispatch_queue_t _parseQueue;
    NSMutableData *_stdoutBuffer; // _parseQueue only
    NSMutableData *_stderrBuffer; // _parseQueue only
    BOOL _skipToNewline[2];       // _parseQueue only; [isStderr]: discarding the tail of an oversized line
    BOOL _stopping;               // atomic via @synchronized(self)
}

- (instancetype)initWithDebugLevel:(BOOL)debug {
    if ((self = [super init])) {
        _debug = debug;
        _parseQueue = dispatch_queue_create("screencap.syslog", DISPATCH_QUEUE_SERIAL);
        _stdoutBuffer = [NSMutableData data];
        _stderrBuffer = [NSMutableData data];
        _predicate = @"process == \"iOSScreenCaptureAssistant\" OR process == \"usbmuxd\" OR subsystem BEGINSWITH \"com.apple.cmio\"";
    }
    return self;
}

- (BOOL)start:(NSError **)error {
    if (_task) return YES;
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/log"];
    task.arguments = @[ @"stream", @"--style", @"ndjson", @"--level", _debug ? @"debug" : @"info",
                        @"--predicate", _predicate ];
    NSPipe *outPipe = [NSPipe pipe], *errPipe = [NSPipe pipe];
    task.standardOutput = outPipe;
    task.standardError = errPipe;
    task.standardInput = [NSFileHandle fileHandleWithNullDevice];

    __weak typeof(self) weakSelf = self;
    for (NSPipe *p in @[ outPipe, errPipe ]) {
        BOOL isStderr = p == errPipe;
        p.fileHandleForReading.readabilityHandler = ^(NSFileHandle *h) {
            NSData *d = h.availableData;
            typeof(self) s = weakSelf;
            if (d.length == 0) { // EOF: process a final line that has no trailing newline
                h.readabilityHandler = nil;
                if (s) dispatch_async(s->_parseQueue, ^{ [s consumeEOF:isStderr]; });
                return;
            }
            if (s) dispatch_async(s->_parseQueue, ^{ [s consume:d isStderr:isStderr]; });
        };
    }
    task.terminationHandler = ^(NSTask *t) {
        typeof(self) s = weakSelf;
        BOOL stopping = NO;
        if (s) { @synchronized (s) { stopping = s->_stopping; } s->_running = NO; }
        NSString *why = t.terminationReason == NSTaskTerminationReasonUncaughtSignal ? @"signal" : @"exit status";
        if (stopping) SCLogInfo(@"sys", @"log stream stopped (%@ %d)", why, t.terminationStatus);
        else SCLogError(@"sys", @"log stream exited unexpectedly (%@ %d); continuing without system logs", why, t.terminationStatus);
    };

    NSError *err = nil;
    if (![task launchAndReturnError:&err]) {
        SCLogError(@"sys", @"failed to start /usr/bin/log stream: %@; continuing without system logs", err.localizedDescription);
        outPipe.fileHandleForReading.readabilityHandler = nil;
        errPipe.fileHandleForReading.readabilityHandler = nil;
        if (error) *error = err;
        return NO;
    }
    _task = task;
    _running = YES;
    SCLogInfo(@"sys", @"started log stream pid=%d level=%@ predicate: %@", task.processIdentifier, _debug ? @"debug" : @"info", _predicate);
    return YES;
}

- (void)stop {
    NSTask *task;
    @synchronized (self) { task = _task; _task = nil; _stopping = YES; }
    if (!task) return;
    if (task.isRunning) {
        [task terminate]; // SIGTERM
        for (int i = 0; i < 200 && task.isRunning; i++) usleep(10 * 1000);
        if (task.isRunning) {
            SCLogWarn(@"sys", @"log stream did not exit after SIGTERM; sending SIGKILL");
            kill(task.processIdentifier, SIGKILL);
            for (int i = 0; i < 100 && task.isRunning; i++) usleep(10 * 1000);
        }
    }
    // The readability handlers see EOF once the child is gone and parse any final
    // unterminated line; give them a moment, then detach whatever is left.
    for (int i = 0; i < 20 && (((NSPipe *)task.standardOutput).fileHandleForReading.readabilityHandler ||
                               ((NSPipe *)task.standardError).fileHandleForReading.readabilityHandler); i++)
        usleep(10 * 1000);
    ((NSPipe *)task.standardOutput).fileHandleForReading.readabilityHandler = nil;
    ((NSPipe *)task.standardError).fileHandleForReading.readabilityHandler = nil;
    dispatch_sync(_parseQueue, ^{});
    _running = NO;
}

- (void)stopWithCompletion:(void (^)(void))done {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self stop];
        if (done) dispatch_async(dispatch_get_main_queue(), done);
    });
}

- (void)dealloc { [self stop]; }

#pragma mark Parsing (on _parseQueue)

static const NSUInteger kMaxLineBytes = 4 * 1024 * 1024;

- (void)consume:(NSData *)data isStderr:(BOOL)isStderr {
    NSMutableData *buf = isStderr ? _stderrBuffer : _stdoutBuffer;
    const char *in = data.bytes;
    NSUInteger inLen = data.length;
    if (_skipToNewline[isStderr]) { // still inside a line we already dropped as oversized
        const char *nl = memchr(in, '\n', inLen);
        if (!nl) return;
        _skipToNewline[isStderr] = NO;
        NSUInteger skip = (NSUInteger)(nl - in) + 1;
        in += skip; inLen -= skip;
    }
    [buf appendBytes:in length:inLen];
    const char *bytes = buf.bytes;
    NSUInteger len = buf.length, start = 0;
    for (NSUInteger i = 0; i < len; i++) {
        if (bytes[i] != '\n') continue;
        [self emitLine:[NSData dataWithBytes:bytes + start length:i - start] isStderr:isStderr];
        start = i + 1;
    }
    [buf replaceBytesInRange:NSMakeRange(0, start) withBytes:NULL length:0];
    if (buf.length > kMaxLineBytes) { // runaway line: drop it, and the rest of it up to the next newline
        SCLogWarn(@"sys", @"dropping oversized log stream line (>%lu bytes so far)", (unsigned long)buf.length);
        buf.length = 0;
        _skipToNewline[isStderr] = YES;
    }
}

- (void)consumeEOF:(BOOL)isStderr {
    NSMutableData *buf = isStderr ? _stderrBuffer : _stdoutBuffer;
    if (buf.length && !_skipToNewline[isStderr]) [self emitLine:[buf copy] isStderr:isStderr];
    buf.length = 0;
    _skipToNewline[isStderr] = NO;
}

- (void)emitLine:(NSData *)line isStderr:(BOOL)isStderr {
    if (line.length == 0) return;
    if (isStderr) SCLogWarn(@"sys", @"log stream stderr: %@", SCLenientUTF8(line));
    else [self handleLine:line];
}

/// Decodes UTF-8, replacing invalid byte sequences with U+FFFD instead of failing.
static NSString *SCLenientUTF8(NSData *data) {
    NSString *s = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (s) return s;
    NSMutableData *fixed = [NSMutableData dataWithCapacity:data.length + 16];
    const uint8_t *p = data.bytes;
    NSUInteger n = data.length, i = 0;
    static const uint8_t kReplacement[] = { 0xEF, 0xBF, 0xBD };
    while (i < n) {
        uint8_t c = p[i];
        NSUInteger need = c < 0x80 ? 0 : (c >= 0xC2 && c <= 0xDF) ? 1 : (c >= 0xE0 && c <= 0xEF) ? 2 : (c >= 0xF0 && c <= 0xF4) ? 3 : NSNotFound;
        BOOL ok = need != NSNotFound && i + need < n; // continuation bytes must be present
        if (ok && need) {
            for (NSUInteger k = 1; ok && k <= need; k++) if ((p[i + k] & 0xC0) != 0x80) ok = NO;
            // reject overlongs / surrogates / > U+10FFFF
            if (ok && need == 2 && ((c == 0xE0 && p[i + 1] < 0xA0) || (c == 0xED && p[i + 1] > 0x9F))) ok = NO;
            if (ok && need == 3 && ((c == 0xF0 && p[i + 1] < 0x90) || (c == 0xF4 && p[i + 1] > 0x8F))) ok = NO;
        }
        if (ok) { [fixed appendBytes:p + i length:need + 1]; i += need + 1; }
        else { [fixed appendBytes:kReplacement length:sizeof kReplacement]; i++; }
    }
    return [[NSString alloc] initWithData:fixed encoding:NSUTF8StringEncoding] ?: @"<undecodable>";
}

/// Parses one ndjson event leniently: invalid UTF-8 and lone UTF-16 surrogate escapes
/// (which NSJSONSerialization rejects) are replaced with U+FFFD instead of losing the event.
static NSDictionary *SCParseEvent(NSData *line) {
    if (((const char *)line.bytes)[0] != '{') return nil;
    id ev = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
    if (!ev) {
        static NSRegularExpression *loneSurrogate;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            loneSurrogate = [NSRegularExpression regularExpressionWithPattern:
                @"\\\\u[dD][89abAB][0-9a-fA-F]{2}(?!\\\\u[dD][c-fC-F][0-9a-fA-F]{2})|(?<!\\\\u[dD][89abAB][0-9a-fA-F]{2})\\\\u[dD][c-fC-F][0-9a-fA-F]{2}"
                                                                      options:0 error:nil];
        });
        NSMutableString *s = [SCLenientUTF8(line) mutableCopy];
        [loneSurrogate replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"\\\\ufffd"];
        ev = [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
    }
    return [ev isKindOfClass:NSDictionary.class] ? ev : nil;
}

- (void)handleLine:(NSData *)line {
    if (!self.receivedFirstLine) {
        _receivedFirstLine = YES;
        SCLogInfo(@"sys", @"log stream produced its first line");
    }
    NSDictionary *ev = SCParseEvent(line);
    if (!ev) {
        SCLogInfo(@"sys", @"log stream: %@", SCLenientUTF8(line));
        return;
    }
    _eventCount++;

    NSString *proc = [ev[@"processImagePath"] isKindOfClass:NSString.class] ? [ev[@"processImagePath"] lastPathComponent] : @"?";
    NSString *msg = [ev[@"eventMessage"] isKindOfClass:NSString.class] ? ev[@"eventMessage"] : @"";
    NSString *type = [ev[@"messageType"] isKindOfClass:NSString.class] ? ev[@"messageType"] : @"";
    NSString *eventType = [ev[@"eventType"] isKindOfClass:NSString.class] ? ev[@"eventType"] : @"";
    NSString *subsystem = [ev[@"subsystem"] isKindOfClass:NSString.class] ? ev[@"subsystem"] : @"";
    NSString *category = [ev[@"category"] isKindOfClass:NSString.class] ? ev[@"category"] : @"";
    NSString *ts = [ev[@"timestamp"] isKindOfClass:NSString.class] ? ev[@"timestamp"] : @"";
    // "2026-12-03 03:08:59.890870-0500" -> "03:08:59.890870"
    NSString *shortTS = ts.length >= 26 ? [ts substringWithRange:NSMakeRange(11, 15)] : ts;

    SCLogLevel level = SCLogLevelInfo;
    if ([type isEqualToString:@"Fault"]) level = SCLogLevelError;
    else if ([type isEqualToString:@"Error"]) level = SCLogLevelWarn;
    else if ([type isEqualToString:@"Debug"]) level = SCLogLevelDebug;

    NSMutableString *ctx = [NSMutableString string];
    if (subsystem.length) [ctx appendFormat:@" {%@%@%@}", subsystem, category.length ? @":" : @"", category];
    if (eventType.length && ![eventType isEqualToString:@"logEvent"]) [ctx appendFormat:@" <%@>", eventType];
    NSString *watch = self.watchFor;
    if (watch && [msg containsString:watch]) _sawWatchedEvent = YES;
    NSString *tag = [@"sys:" stringByAppendingString:proc];
    SCLOG_(level, tag, @"(%@ pid %@ %@)%@ %@", shortTS, ev[@"processID"] ?: @"?", type.length ? type : @"-", ctx, msg);
}

@end
