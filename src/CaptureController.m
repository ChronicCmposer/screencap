#import "CaptureController.h"
#import "AudioLevels.h"
#import "Devices.h"
#import "Logger.h"
#import "USBMonitor.h"
#import <IOSurface/IOSurface.h>
#include <math.h>
#include <stdatomic.h>

typedef NS_ENUM(NSInteger, SCAttachState) {
    SCAttachIdle,             // no target device
    SCAttachStarting,         // session being configured / started on _sessionQueue
    SCAttachRunning,
    SCAttachRetryScheduled,   // start failed / runtime error; waiting for backoff
    SCAttachWaitingForDevice, // target disconnected; reattach when it reappears
    SCAttachGaveUp,           // retries exhausted
    SCAttachBlocked,          // target known but camera access not (yet) granted; never attach
};

static NSString *SCStateName(SCAttachState s) {
    switch (s) {
        case SCAttachIdle: return @"idle";
        case SCAttachStarting: return @"starting";
        case SCAttachRunning: return @"running";
        case SCAttachRetryScheduled: return @"retry-scheduled";
        case SCAttachWaitingForDevice: return @"waiting-for-device";
        case SCAttachGaveUp: return @"gave-up";
        case SCAttachBlocked: return @"blocked-on-camera-access";
    }
    return @"?";
}

static const double kStallSeconds = 3.0;
static const double kTickSeconds = 0.1;
static const double kStatsLogInterval = 10.0;
static const double kBasePlayoutDelay = 0.10;   // s between capture PTS (host time) and render time
static const double kMaxPlayoutDelay = 1.0;
static const double kAnchorSettle = 0.5;        // s after (re)anchoring before measuring leads
static const double kReanchorMinInterval = 5.0;
static const NSUInteger kMaxRetries = 3;        // backoff 1 s, 2 s, 4 s
static const double kUSBToCaptureTimeout = 10.0;
static const double kWaitingPollInterval = 2.0;
static const double kReattachStableSeconds = 3.0; // single-device rule: its inputs must be unchanged this long (defects.4 MN1)
static const double kOtherPhoneMinAge = 2.0;      // a capture device connected this long beside the target is another phone (defects.4 M2)
static const double kNoMediaTimeout = 10.0;     // running, but neither video nor audio since start: warn; a failed
                                                // start only if CMIO showed another process holding the device
static const double kCMIOSettleSeconds = 1.0;   // after our own stopRunning, CMIO may still report the device running
                                                // (0.5 s was too short if it lingers 0.75-1.0 s: defects.3 MN4)
static const double kCMIOConfirmSeconds = 0.25; // a settled DeviceIsRunningSomewhere=1 must repeat after this
static const double kCMIOStreakSpacing = 1.9;   // gave-up "in use" streak: count 1s only this far apart (2 s poll, jitter)
static const NSUInteger kMaxCMIORearms = 2;     // CMIO-release re-arms without media flowing in between
static const double kCaptureHoldWithoutCopy = 0.05; // video to be shown later than this is copied out of the capture pool
static const double kDelayExcessTolerance = 0.05; // playout delay this much above what latency needs ...
static const double kDelayExcessSeconds = 10.0;   // ... for this long => re-anchor with the lower delay
static const double kMaxVideoAhead = kMaxPlayoutDelay + 0.5; // never queue video further ahead of the timeline
static void *kKVOContext = &kKVOContext;

typedef struct { double sum, min, max; uint64_t n; } SCWindowStat;
static void SCStatAdd(SCWindowStat *s, double v) {
    if (s->n == 0) { s->min = s->max = v; } else { if (v < s->min) s->min = v; if (v > s->max) s->max = v; }
    s->sum += v; s->n++;
}
static double SCStatAvg(const SCWindowStat *s) { return s->n ? s->sum / (double)s->n : NAN; }

typedef NS_ENUM(NSInteger, SCCameraAccess) { SCCameraAccessUnknown, SCCameraAccessGranted, SCCameraAccessDenied };

@interface SCCaptureController () <AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate>
@end

@implementation SCCaptureController {
    // ---------------- main thread ----------------
    BOOL _started;
    BOOL _stopped;                 // -stopWithCompletion: was called (never restarts)
    SCAttachState _state;
    uint64_t _gen;                 // bumped on every attach / teardown; stale async completions compare against it
    uint64_t _runtimeErrorGen;     // gen for which a runtime error arrived while starting
    NSUInteger _retryAttempt;
    double _disconnectedAt;        // SCNow() when target vanished, 0 otherwise
    double _attachStartedAt;
    SCCameraAccess _cameraAccess;
    double _lastIOSAppear;         // SCNow() when an iOS capture device last became connected
    NSMutableDictionary<NSNumber *, SCUSBDeviceInfo *> *_usbPresent;   // registry ID -> Apple USB device currently attached
    NSSet<NSString *> *_otherUIDsAtDisconnect; // other iOS capture devices connected alongside the target (for at least
                                               // kOtherPhoneMinAge) when it vanished: other phones, never adopted
    NSMutableDictionary<NSString *, NSNumber *> *_iosConnectedSince; // uid -> SCNow() when that capture device became connected
    double _lastIOSUSBChange;      // SCNow() of the last iOS USB arrival/removal  } the single-device rule waits until
    double _lastCaptureListChange; // SCNow() of the last iOS capture-list change  } both are kReattachStableSeconds old
    NSTimer *_reattachTimer;       // re-checks the rule when that stability window ends
    BOOL _usbMonitoringUnavailable; // IOKit USB monitor failed: the USB count is unknown, so the rule can never fire
    NSString *_reattachNote;       // last "not reattaching automatically" reason logged (logged once per change)
    int _attachBusy;               // settled CMIO DeviceIsRunningSomewhere before the attach of _attachBusyGen
    uint64_t _attachBusyGen;
    // While gave-up: settled CMIO DeviceIsRunningSomewhere readings (see checkGaveUpTargetReleased).
    double _gaveUpAt;              // SCNow() when we gave up (settle reference, with our own teardown time)
    BOOL _gaveUpBusySeen;          // last settled reading was 1 (another process held the device)
    NSUInteger _gaveUpBusyStreak;  // settled 1 readings >= kCMIOStreakSpacing apart (for the "in use" warning)
    double _gaveUpLastBusyAt;      // when the last counted 1 was read
    BOOL _gaveUpCheckPending;      // a reading is queued on _sessionQueue
    NSUInteger _cmioRearms;        // gave-up re-arms by a CMIO release since media last flowed / user action
    atomic_int _plainRefreshQueued;  // a coalescable refresh is queued but has not started discovering
    NSMutableArray *_observers;
    CMIOObjectPropertyListenerBlock _cmioListener;
    AudioObjectPropertyListenerBlock _audioListener;
    AVCaptureDevice *_kvoDevice;
    NSTimer *_pollTimer;

    // ---------------- _discoveryQueue ----------------
    // AVCaptureDevice discovery + CMIO lookups can take seconds on a cold system; they run
    // here and the results are applied on the main thread in request order.
    dispatch_queue_t _discoveryQueue;
    NSMutableDictionary<NSString *, NSString *> *_knownDevices; // uid -> plug-in bundle id ("?" unknown)
    NSSet<NSString *> *_cmioUIDsD;

    // ---------------- _sessionQueue ----------------
    dispatch_queue_t _sessionQueue;
    AVCaptureSession *_session;
    AVCaptureDeviceInput *_input;
    AVCaptureVideoDataOutput *_videoOutput;
    AVCaptureAudioDataOutput *_audioOutput;
    NSArray *_sessionObservers;
    double _sLastTeardown;         // SCNow() when we last stopped a session (0 = never)

    // ---------------- _dataQueue ----------------
    dispatch_queue_t _dataQueue;
    dispatch_source_t _tick;
    AVSampleBufferRenderSynchronizer *_sync;
    AVSampleBufferAudioRenderer *_audioRenderer;
    AVSampleBufferVideoRenderer *_videoRenderer;

    BOOL _dActive;
    BOOL _dRunning;                // startRunning returned with the session running
    BOOL _dNoMediaReported;
    uint64_t _dGen;
    double _dArmTime, _dRunningSince;
    CMClockRef _dClock;            // session synchronizationClock (retained) or NULL => assume host clock
    BOOL _dAnchored;
    double _dAnchorTime, _dDelay, _dLastReanchor, _dDelayExcessSince;
    unsigned _dReanchors;
    // video
    BOOL _dFirstVideo, _dVideoStalled;
    double _dLastVideo, _dFpsWindowStart, _dFps, _dVideoLatency, _dVideoLateSince;
    uint64_t _dVideoFrames, _dVideoFramesSec, _dVideoDropsCapture, _dVideoDropsRenderer, _dVideoFramesAtStats;
    uint64_t _dVideoOverQueued;    // enqueued although the renderer said it was not ready (kept for A/V sync)
    uint64_t _dVideoDropsAtFpsWindow;
    double _dDropFps;              // our own drops (capture + renderer-not-ready) per second
    double _dShownFps;             // frames actually displayed per second (renderer metrics), NAN if unknown
    double _dRenderLateDropFps;    // frames the renderer dropped as too late, per second
    NSInteger _dMetricsFrames, _dMetricsDropped; double _dMetricsTime; BOOL _dMetricsPending;
    CMVideoDimensions _dDims;
    FourCharCode _dPixFmt;
    // app-owned copies of video frames held for the playout delay (capture's pool stays free)
    CVPixelBufferPoolRef _dPool;
    CMVideoFormatDescriptionRef _dPoolFD;
    OSType _dPoolFmt; size_t _dPoolW, _dPoolH;
    uint64_t _dVideoCopied, _dVideoCopyFailed;
    NSCountedSet<NSString *> *_dDropReasons; // capture-output drop reasons this session
    // audio
    BOOL _dFirstAudio, _dAudioStalled, _dMeterWarned;
    double _dLastAudio, _dAudioLatency, _dAudioBadSince;
    uint64_t _dAudioBuffers, _dAudioDropsRenderer;
    AudioStreamBasicDescription _dASBD;
    SCLevelAccumulator _dMeterWin, _dStatsWin;
    // sync stats
    SCWindowStat _dALead, _dVLead, _dALat, _dVLat;
    BOOL _dHaveDriftBaseline;
    double _dDriftBaseline, _dDriftBaselineTime;
    double _dLastStatsLog;
}

- (instancetype)init {
    NSAssert(NSThread.isMainThread, @"create on main thread");
    if ((self = [super init])) {
        _sessionQueue = dispatch_queue_create("screencap.session", DISPATCH_QUEUE_SERIAL);
        _discoveryQueue = dispatch_queue_create("screencap.discovery", DISPATCH_QUEUE_SERIAL);
        _attachBusy = -1;
        _dDropReasons = [NSCountedSet set];
        _dShownFps = NAN;
        _dataQueue = dispatch_queue_create("screencap.data", dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _knownDevices = [NSMutableDictionary dictionary];
        _usbPresent = [NSMutableDictionary dictionary];
        _iosConnectedSince = [NSMutableDictionary dictionary];
        _observers = [NSMutableArray array];
        _iosDevices = @[];
        _cmioUIDsD = [NSSet set];
        _volume = 1.0;

        _displayLayer = [AVSampleBufferDisplayLayer new];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _displayLayer.backgroundColor = CGColorGetConstantColor(kCGColorBlack);
        _videoRenderer = _displayLayer.sampleBufferRenderer;
        _audioRenderer = [AVSampleBufferAudioRenderer new]; // audioOutputDeviceUniqueID nil => system default output
        _sync = [AVSampleBufferRenderSynchronizer new];
        // We drive the timeline explicitly with setRate:time:atHostTime:, so don't let it wait for buffering.
        _sync.delaysRateChangeUntilHasSufficientMediaData = NO;
        [_sync addRenderer:_videoRenderer];
        [_sync addRenderer:_audioRenderer];
        _dDelay = kBasePlayoutDelay;
        [self updateStatus];
    }
    return self;
}

- (void)dealloc {
    if (_dClock) CFRelease(_dClock);
    if (_dPool) CVPixelBufferPoolRelease(_dPool);
    if (_dPoolFD) CFRelease(_dPoolFD);
}

#pragma mark - Notifications

/// Registers with queue:nil and hops to main asynchronously. (An observer registered with
/// queue:mainQueue makes the *posting* thread wait for the block; AVCaptureSession posts from
/// _sessionQueue, and the main thread may be blocked in dispatch_sync(_sessionQueue) in -stop.)
- (id)observe:(NSNotificationName)name object:(id)object block:(void (^)(NSNotification *))block {
    return [NSNotificationCenter.defaultCenter addObserverForName:name object:object queue:nil usingBlock:^(NSNotification *n) {
        dispatch_async(dispatch_get_main_queue(), ^{ block(n); });
    }];
}

#pragma mark - Public (main thread)

- (void)start {
    NSAssert(NSThread.isMainThread, @"main thread only");
    if (_started || _stopped) return;
    _started = YES;
    __weak typeof(self) ws = self;
    [_observers addObject:[self observe:AVCaptureDeviceWasConnectedNotification object:nil block:^(NSNotification *n) {
        AVCaptureDevice *d = n.object;
        SCLogInfo(@"cmio", @"AVCaptureDeviceWasConnected: \"%@\" uid=%@", d.localizedName, d.uniqueID);
        [ws refreshDevices:@"device connected" completion:nil];
    }]];
    [_observers addObject:[self observe:AVCaptureDeviceWasDisconnectedNotification object:nil block:^(NSNotification *n) {
        AVCaptureDevice *d = n.object;
        SCLogInfo(@"cmio", @"AVCaptureDeviceWasDisconnected: \"%@\" uid=%@ isConnected=%d isSuspended=%d",
                  d.localizedName, d.uniqueID, d.isConnected, d.isSuspended);
        [ws refreshDevices:@"device disconnected" completion:nil];
    }]];
    [_observers addObject:[self observe:AVSampleBufferAudioRendererWasFlushedAutomaticallyNotification object:_audioRenderer block:^(NSNotification *n) {
        NSValue *t = n.userInfo[AVSampleBufferAudioRendererFlushTimeKey];
        SCLogWarn(@"audio", @"audio renderer was flushed automatically (flush time %.3f) — output route/config change?",
                  t ? CMTimeGetSeconds(t.CMTimeValue) : NAN);
    }]];
    [_observers addObject:[self observe:AVSampleBufferAudioRendererOutputConfigurationDidChangeNotification object:_audioRenderer block:^(NSNotification *n) { (void)n;
        SCLogInfo(@"audio", @"audio renderer output configuration changed; default output now %@",
                  SCDefaultAudioOutputDescription(NULL) ?: @"<unknown>");
    }]];
    [_observers addObject:[self observe:AVSampleBufferVideoRendererDidFailToDecodeNotification object:_videoRenderer block:^(NSNotification *n) {
        SCLogError(@"video", @"video renderer failed to decode: %@", n.userInfo[AVSampleBufferVideoRendererDidFailToDecodeNotificationErrorKey]);
    }]];
    [_observers addObject:[self observe:AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification object:_videoRenderer block:^(NSNotification *n) { (void)n;
        typeof(self) s = ws;
        if (s) SCLogWarn(@"video", @"video renderer requiresFlushToResumeDecoding=%d (flushed on next frame)", s->_videoRenderer.requiresFlushToResumeDecoding);
    }]];
    [_observers addObject:[self observe:AVSampleBufferRenderSynchronizerRateDidChangeNotification object:_sync block:^(NSNotification *n) { (void)n;
        typeof(self) s = ws;
        if (s) SCLogDebug(@"sync", @"synchronizer rate -> %.2f", s->_sync.rate);
    }]];

    // CMIO device list listener: shows CMIO-level appearance before/without AVFoundation.
    // Runs on the discovery queue (CMIO lookups can be slow).
    dispatch_async(_discoveryQueue, ^{
        typeof(self) s = ws;
        if (s) s->_cmioUIDsD = [NSSet setWithArray:[SCCMIODevices() valueForKey:@"uid"] ?: @[]];
    });
    CMIOObjectPropertyAddress addr = { kCMIOHardwarePropertyDevices, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain };
    _cmioListener = ^(UInt32 n, const CMIOObjectPropertyAddress a[]) { (void)n; (void)a; [ws cmioDevicesChangedOnDiscoveryQueue]; };
    OSStatus err = CMIOObjectAddPropertyListenerBlock(kCMIOObjectSystemObject, &addr, _discoveryQueue, _cmioListener);
    if (err != noErr) { SCLogWarn(@"cmio", @"CMIOObjectAddPropertyListenerBlock(devices) failed: %d", (int)err); _cmioListener = nil; }

    // Default output device listener: the audio renderer follows the system default (Q15).
    AudioObjectPropertyAddress aaddr = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    _audioListener = ^(UInt32 n, const AudioObjectPropertyAddress a[]) { (void)n; (void)a;
        SCLogInfo(@"audio", @"system default output changed -> %@ (renderer follows system default)",
                  SCDefaultAudioOutputDescription(NULL) ?: @"<unknown>");
    };
    err = AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &aaddr, dispatch_get_main_queue(), _audioListener);
    if (err != noErr) { SCLogWarn(@"audio", @"AudioObjectAddPropertyListenerBlock(default output) failed: %d", (int)err); _audioListener = nil; }

    // Stats / stall timer on the data queue.
    _tick = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _dataQueue);
    dispatch_source_set_timer(_tick, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kTickSeconds * NSEC_PER_SEC)),
                              (uint64_t)(kTickSeconds * NSEC_PER_SEC), (uint64_t)(0.01 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(_tick, ^{ [ws tick]; });
    dispatch_resume(_tick);

    // Safety net: poll while there's no running target (notifications can be missed). While
    // gave-up, also watch whether another process released the device.
    _pollTimer = [NSTimer scheduledTimerWithTimeInterval:kWaitingPollInterval repeats:YES block:^(NSTimer *t) { (void)t;
        typeof(self) s = ws;
        if (!s) return;
        if (s->_state == SCAttachIdle || s->_state == SCAttachWaitingForDevice || s->_state == SCAttachGaveUp ||
            s->_state == SCAttachBlocked)
            [s refreshDevices:nil completion:nil];
        if (s->_state == SCAttachGaveUp) [s checkGaveUpTargetReleased];
    }];

    [self updateStatus]; // "Loading…" -> "Searching…"
    [self refreshDevices:@"start" completion:nil];
}

- (void)stopWithCompletion:(void (^)(void))done {
    NSAssert(NSThread.isMainThread, @"main thread only");
    _stopped = YES;
    if (!_started) { if (done) dispatch_async(dispatch_get_main_queue(), done); return; }
    _started = NO;
    _gen++;
    _state = SCAttachIdle;
    [_pollTimer invalidate];
    _pollTimer = nil;
    [self cancelReattachRecheck];
    for (id o in _observers) [NSNotificationCenter.defaultCenter removeObserver:o];
    [_observers removeAllObjects];
    if (_cmioListener) {
        CMIOObjectPropertyAddress addr = { kCMIOHardwarePropertyDevices, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain };
        CMIOObjectRemovePropertyListenerBlock(kCMIOObjectSystemObject, &addr, _discoveryQueue, _cmioListener);
        _cmioListener = nil;
    }
    if (_audioListener) {
        AudioObjectPropertyAddress aaddr = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
        AudioObjectRemovePropertyListenerBlock(kAudioObjectSystemObject, &aaddr, dispatch_get_main_queue(), _audioListener);
        _audioListener = nil;
    }
    [self observeDevice:nil];
    if (_tick) { dispatch_source_cancel(_tick); _tick = nil; }
    // stopRunning can block (e.g. while a slow startRunning is still in progress): never on main.
    dispatch_async(_sessionQueue, ^{
        [self teardownOnSessionQueue:@"app stopping"];
        if (done) dispatch_async(dispatch_get_main_queue(), done);
    });
}

- (void)setCameraAccessGranted:(BOOL)granted {
    NSAssert(NSThread.isMainThread, @"main thread only");
    _cameraAccess = granted ? SCCameraAccessGranted : SCCameraAccessDenied;
    if (!granted) {
        if (_state != SCAttachIdle) { _gen++; _state = SCAttachBlocked; [self teardownAsync:@"camera access denied"]; }
        [self updateStatus];
        return;
    }
    if (_state != SCAttachBlocked && _state != SCAttachIdle) return;
    if (_targetUID && _targetPresent) {
        _retryAttempt = 0;
        [self attachTarget:@"camera access granted"];
    } else {
        if (_targetUID) _state = SCAttachWaitingForDevice;
        [self updateStatus];
    }
}

- (void)systemWillSleep {
    SCLogInfo(@"app", @"system will sleep (capture state %@)", SCStateName(_state));
}

- (void)systemDidWake {
    SCLogInfo(@"app", @"system did wake (capture state %@); retry counters reset", SCStateName(_state));
    [[SCLogger shared] timeline:@"system wake" once:NO];
    if (!_started) return;
    _retryAttempt = 0;
    _cmioRearms = 0; // defects.3 MN2: a fresh attach gets fresh CMIO-release re-arms
    __weak typeof(self) ws = self;
    [self refreshDevices:@"system wake" completion:^{
        typeof(self) s = ws;
        if (!s || !s->_targetPresent) return;
        if (s->_state == SCAttachGaveUp || s->_state == SCAttachRetryScheduled) [s attachTarget:@"system wake"];
    }];
}

- (void)selectDeviceWithUniqueID:(NSString *)uid {
    NSAssert(NSThread.isMainThread, @"main thread only");
    if (!uid) return;
    AVCaptureDevice *dev = nil;
    for (AVCaptureDevice *d in _iosDevices) if ([d.uniqueID isEqualToString:uid]) dev = d;
    if ([uid isEqualToString:_targetUID] && _state != SCAttachGaveUp && _state != SCAttachIdle) return;
    SCLogInfo(@"app", @"user selected \"%@\" uid=%@", dev.localizedName ?: _targetName, uid);
    _targetUID = [uid copy];
    if (dev) _targetName = [dev.localizedName copy];
    _retryAttempt = 0;
    _cmioRearms = 0;
    _disconnectedAt = 0;
    _otherUIDsAtDisconnect = nil; _reattachNote = nil;
    [self cancelReattachRecheck];
    _targetPresent = dev != nil;
    if (dev) {
        [self attachTarget:@"user selection"];
    } else {
        _gen++;
        _state = SCAttachWaitingForDevice;
        [self teardownAsync:@"selected device not present"];
        [self updateStatus];
    }
}

- (void)setVolume:(float)volume {
    _volume = volume;
    _audioRenderer.volume = volume;
}

- (void)setMuted:(BOOL)muted {
    _muted = muted;
    _audioRenderer.muted = muted;
    SCLogInfo(@"audio", @"%@", muted ? @"muted" : @"unmuted");
}

#pragma mark - USB correlation (main thread)

- (void)usbDeviceArrived:(SCUSBDeviceInfo *)info initial:(BOOL)initial {
    _usbPresent[@(info.registryID)] = info;
    if (!info.looksLikeIOSDevice) return;
    _lastIOSUSBChange = SCNow();
    __weak typeof(self) ws = self;
    if (!initial) {
        [[SCLogger shared] timeline:[NSString stringWithFormat:@"USB arrival of \"%@\" (location 0x%08x)", info.name, info.locationID] once:NO];
        // The AVCaptureDevice usually follows the USB arrival within a few seconds.
        for (NSNumber *delay in @[ @1.0, @3.0 ])
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [ws refreshDevices:nil completion:nil];
            });
    }
    [self scheduleUSBCheck:info initial:initial after:kUSBToCaptureTimeout];
    [self usbIOSDevicesChanged];
}

- (void)usbMonitoringUnavailable {
    _usbMonitoringUnavailable = YES;
    SCLogWarn(@"app", @"USB monitoring is unavailable, so the single-device reattach rule cannot run: after a disconnect, pick the device in the picker");
    if (_started) [self updateStatus];
}

/// The iOS USB count feeds the single-device reattach rule and the waiting status texts.
- (void)usbIOSDevicesChanged {
    if (!_started) return;
    if (_targetUID && _disconnectedAt > 0) [self refreshDevices:nil completion:nil]; // re-evaluate the rule
    if (_state == SCAttachIdle || _state == SCAttachWaitingForDevice) [self updateStatus];
}

- (NSUInteger)iosUSBCount {
    NSUInteger n = 0;
    for (SCUSBDeviceInfo *u in _usbPresent.allValues) if (u.looksLikeIOSDevice) n++;
    return n;
}

/// An iOS device arrived on USB less than kUSBToCaptureTimeout ago; its capture device may
/// still be on its way (defects.3 MN3).
- (BOOL)iosUSBRecentlyArrived {
    double now = SCNow();
    for (SCUSBDeviceInfo *u in _usbPresent.allValues)
        if (u.looksLikeIOSDevice && now - u.timestamp < kUSBToCaptureTimeout) return YES;
    return NO;
}

/// The "on USB but no capture device" check. USB watching starts before -start (which waits
/// for the CMIO opt-in), so if the controller has not started yet the check is postponed.
- (void)scheduleUSBCheck:(SCUSBDeviceInfo *)info initial:(BOOL)initial after:(double)delay {
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) s = ws;
        if (!s || !s->_usbPresent[@(info.registryID)]) return; // gone again (e.g. re-enumerated)
        if (!s->_started) { if (!s->_stopped) [s scheduleUSBCheck:info initial:initial after:1.0]; return; }
        [s refreshDevices:nil completion:^{ [ws checkUSBDevice:info initial:initial]; }];
    });
}

- (void)usbDeviceRemoved:(SCUSBDeviceInfo *)info {
    [_usbPresent removeObjectForKey:@(info.registryID)];
    if (!info.looksLikeIOSDevice) return;
    _lastIOSUSBChange = SCNow();
    [self usbIOSDevicesChanged];
}

/// The USB serial cannot be matched to the capture device (its uniqueID is a random UUID), so
/// correlate by count: every iOS USB device should have a connected iOS capture device.
- (void)checkUSBDevice:(SCUSBDeviceInfo *)info initial:(BOOL)initial {
    if (!_started || !_usbPresent[@(info.registryID)]) return;
    if (_state == SCAttachIdle || _state == SCAttachWaitingForDevice) [self updateStatus]; // the MN3 "waiting" text times out
    NSUInteger usbIOS = [self iosUSBCount];
    NSUInteger capIOS = _iosDevices.count;
    NSString *appear = _lastIOSAppear > 0 ? [NSString stringWithFormat:@"last iOS capture device connected %+.1fs relative to this USB %@",
                                             _lastIOSAppear - info.timestamp, initial ? @"scan" : @"arrival"] : @"no iOS capture device connected yet";
    if (capIOS >= usbIOS) {
        SCLogInfo(@"usb", @"\"%@\" (location 0x%08x): %lu iOS USB device(s), %lu iOS capture device(s) connected (%@)",
                  info.name, info.locationID, (unsigned long)usbIOS, (unsigned long)capIOS, appear);
        return;
    }
    SCLogWarn(@"usb", @"\"%@\" (location 0x%08x, config %@/%@) has been on USB for %.0fs but only %lu of %lu iOS USB device(s) have an iOS AVCaptureDevice (%@) — "
              @"check: iPhone unlocked and trusted, cable/port, [app] opt-in result, and [sys:iOSScreenCaptureAssistant] / [sys:usbmuxd] lines",
              info.name, info.locationID, info.currentConfiguration ?: @"?", info.numConfigurations ?: @"?", kUSBToCaptureTimeout,
              (unsigned long)capIOS, (unsigned long)usbIOS, appear);
}

#pragma mark - Device list (discovery queue -> main thread)

- (void)cmioDevicesChangedOnDiscoveryQueue {
    NSArray *devs = SCCMIODevices();
    if (!devs) { SCLogDebug(@"cmio", @"CMIO device list could not be read; keeping the previous list"); return; }
    NSSet *now = [NSSet setWithArray:[devs valueForKey:@"uid"]];
    for (NSDictionary *d in devs) {
        if ([_cmioUIDsD containsObject:d[@"uid"]]) continue;
        BOOL ios = [d[@"plugin"] isEqualToString:SCIOSScreenCapturePlugInBundleID];
        SCLogInfo(@"cmio", @"CMIO device added: cmio#%@ \"%@\" uid=%@ plugIn=%@ alive=%@", d[@"id"], d[@"name"], d[@"uid"], d[@"plugin"], d[@"alive"]);
        if (ios) [[SCLogger shared] timeline:[NSString stringWithFormat:@"CMIO iOS screen-capture device \"%@\" appeared", d[@"name"]] once:NO];
    }
    for (NSString *uid in _cmioUIDsD) if (![now containsObject:uid]) SCLogInfo(@"cmio", @"CMIO device removed: uid=%@", uid);
    _cmioUIDsD = now;
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_main_queue(), ^{ [ws refreshDevices:@"CMIO device list changed" completion:nil]; });
}

/// Discovery runs on _discoveryQueue; the result is applied on the main thread, then
/// `completion` (if any) runs there. Refreshes without a completion coalesce.
- (void)refreshDevices:(NSString *)reason completion:(void (^)(void))completion {
    if (!_started) return;
    if (!completion) {
        if (atomic_load(&_plainRefreshQueued)) return; // one is queued and has not started discovering yet
        atomic_store(&_plainRefreshQueued, 1);
    }
    if (reason) SCLogDebug(@"cmio", @"refreshing devices (%@)", reason);
    BOOL plain = completion == nil;
    __weak typeof(self) ws = self;
    dispatch_async(_discoveryQueue, ^{
        typeof(self) s = ws;
        if (!s) return;
        if (plain) atomic_store(&s->_plainRefreshQueued, 0);
        NSArray<AVCaptureDevice *> *ios = [s discoverIOSDevicesOnDiscoveryQueue];
        dispatch_async(dispatch_get_main_queue(), ^{
            [s applyIOSDevices:ios];
            if (completion && s->_started) completion();
        });
    });
}

/// Connected iOS devices, in discovery order. Logs devices seen for the first time.
- (NSArray<AVCaptureDevice *> *)discoverIOSDevicesOnDiscoveryQueue {
    NSArray<AVCaptureDevice *> *all = SCDiscoverAllDevices();
    NSMutableArray<AVCaptureDevice *> *ios = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    for (AVCaptureDevice *d in all) {
        NSString *uid = d.uniqueID;
        [seen addObject:uid];
        NSString *plugin = SCPlugInBundleIDForDevice(d) ?: @"?";
        BOOL isIOS = [plugin isEqualToString:SCIOSScreenCapturePlugInBundleID];
        NSString *known = _knownDevices[uid];
        if (!known || ![known isEqualToString:plugin]) {
            _knownDevices[uid] = plugin;
            if (isIOS) SCLogDeviceDetails(d, @"cmio", @"iOS device appeared");
            else SCLogInfo(@"cmio", @"non-iOS capture device (hidden from picker): %@", SCDeviceSummary(d));
        }
        if (isIOS && d.isConnected) [ios addObject:d];
    }
    for (NSString *uid in _knownDevices.allKeys) {
        if ([seen containsObject:uid]) continue;
        SCLogInfo(@"cmio", @"capture device gone from discovery: uid=%@ plugIn=%@", uid, _knownDevices[uid]);
        [_knownDevices removeObjectForKey:uid];
    }
    return ios;
}

- (void)applyIOSDevices:(NSArray<AVCaptureDevice *> *)ios {
    if (!_started) return;
    BOOL firstList = !_deviceListReady;
    _deviceListReady = YES;
    double now = SCNow();
    NSArray *oldUIDs = [_iosDevices valueForKey:@"uniqueID"];
    NSArray *newUIDs = [ios valueForKey:@"uniqueID"];
    NSMutableArray<AVCaptureDevice *> *newlyConnected = [NSMutableArray array];
    for (AVCaptureDevice *d in ios) if (![oldUIDs containsObject:d.uniqueID]) [newlyConnected addObject:d];
    if (newlyConnected.count) _lastIOSAppear = now;
    for (AVCaptureDevice *d in newlyConnected)
        [[SCLogger shared] timeline:[NSString stringWithFormat:@"iOS AVCaptureDevice \"%@\" connected", d.localizedName] once:NO];
    BOOL listChanged = ![oldUIDs isEqualToArray:newUIDs];
    if (listChanged) _lastCaptureListChange = now;
    for (NSString *uid in _iosConnectedSince.allKeys) if (![newUIDs containsObject:uid]) [_iosConnectedSince removeObjectForKey:uid];
    for (NSString *uid in newUIDs) if (!_iosConnectedSince[uid]) _iosConnectedSince[uid] = @(now);
    _iosDevices = [ios copy];

    AVCaptureDevice *target = nil;
    for (AVCaptureDevice *d in ios) if ([d.uniqueID isEqualToString:_targetUID]) target = d;
    if (!target && _targetUID && _disconnectedAt > 0) target = [self singleDeviceReattachAmong:ios];
    for (AVCaptureDevice *d in newlyConnected)
        if (_targetUID && d != target)
            SCLogInfo(@"app", @"additional iOS device \"%@\" uid=%@ added to picker (not switching from \"%@\")", d.localizedName, d.uniqueID, _targetName);
    BOOL wasPresent = _targetPresent;
    _targetPresent = target != nil;

    if (!_targetUID) {
        // Q7: first launch (no target yet) auto-selects the first iOS device. This is the only
        // automatic choice besides the single-device reattach rule below; once a target exists
        // the app never switches to another device on its own (Q17).
        if (ios.count) {
            AVCaptureDevice *first = ios.firstObject;
            SCLogInfo(@"app", @"auto-selecting first iOS device \"%@\" uid=%@%@", first.localizedName, first.uniqueID,
                      ios.count > 1 ? [NSString stringWithFormat:@" (%lu iOS devices connected; pick another in the picker)", (unsigned long)ios.count] : @"");
            _targetUID = [first.uniqueID copy];
            _targetName = [first.localizedName copy];
            _targetPresent = YES;
            _retryAttempt = 0;
            [self attachTarget:@"auto-select"];
        }
    } else if (wasPresent && !_targetPresent) {
        // Other phones: connected before this list, still connected, and for at least
        // kOtherPhoneMinAge. A uid that appeared moments before the target vanished is most
        // likely the same phone re-enumerating (new uid before the old one goes: defects.4 M2).
        NSMutableSet *others = [NSMutableSet set];
        for (NSString *uid in newUIDs)
            if ([oldUIDs containsObject:uid] && now - _iosConnectedSince[uid].doubleValue >= kOtherPhoneMinAge) [others addObject:uid];
        [self targetDisappearedWithOthers:others];
        // A candidate may already be there (the list just changed, so this normally only arms
        // the stability re-check).
        AVCaptureDevice *candidate = [self singleDeviceReattachAmong:ios];
        if (candidate) { _targetPresent = YES; [self targetReappeared:candidate]; }
    } else if (!wasPresent && _targetPresent) {
        [self targetReappeared:target];
    }
    if (listChanged || (_targetUID && !_targetPresent)) [self updateStatus]; // picker + "pick one" status
    else if (firstList && _state == SCAttachIdle) [self updateStatus]; // "Searching…" -> "No iOS device" (picker too)
}

/// Reattach rule (SPEC Q9/Q17, amended in round 4). iOS capture devices get a random uniqueID,
/// so a new capture device can't be linked back to the target by any identifier. If the
/// target's own uniqueID comes back, it is reattached at once. Otherwise the app adopts a
/// capture device as the target ONLY when, after the target disconnected:
///   - exactly one iOS device is on USB and exactly one iOS capture device is connected,
///   - that capture device was not already connected beside the target (for at least
///     kOtherPhoneMinAge) when the target vanished — such a device is another phone, and
///   - neither the iOS USB devices nor the capture list changed for kReattachStableSeconds
///     (so a passing state during a hub replug can't adopt the other phone; a timer re-checks
///     when the window ends).
/// In every other case it does not guess: the devices are listed in the picker and the status
/// asks the user to pick (-selectDeviceWithUniqueID: always works). Without USB monitoring the
/// USB count is unknown, so it never adopts. Re-evaluated on every device-list or USB change.
/// This function is the first two conditions; -singleDeviceReattachAmong: adds the third.
NSInteger SCSingleDeviceReattachIndex(NSUInteger iosUSBCount, NSArray<NSString *> *captureUIDs, NSSet<NSString *> *otherUIDsAtDisconnect) {
    if (iosUSBCount != 1 || captureUIDs.count != 1) return -1;
    if ([otherUIDsAtDisconnect containsObject:captureUIDs.firstObject]) return -1;
    return 0;
}

/// Seconds the single-device rule must still wait before adopting (0 = it may adopt now).
- (double)reattachStabilityRemaining {
    return fmax(0, kReattachStableSeconds - (SCNow() - fmax(_lastIOSUSBChange, _lastCaptureListChange)));
}

/// The capture device the rule picks now, or nil; logs why not (once per reason), and arms the
/// re-check timer while only the stability window is missing.
- (AVCaptureDevice *)singleDeviceReattachAmong:(NSArray<AVCaptureDevice *> *)ios {
    if (_usbMonitoringUnavailable) return nil;
    NSUInteger usb = [self iosUSBCount];
    NSInteger i = SCSingleDeviceReattachIndex(usb, [ios valueForKey:@"uniqueID"], _otherUIDsAtDisconnect);
    if (i < 0) {
        [self cancelReattachRecheck];
        if (ios.count) {
            NSString *note = [NSString stringWithFormat:@"%lu iOS device(s) on USB, %lu iOS capture device(s) connected%@",
                              (unsigned long)usb, (unsigned long)ios.count,
                              usb == 1 && ios.count == 1 ? @" (it was already connected next to the target, so it is another phone)" : @""];
            if (![note isEqualToString:_reattachNote]) {
                _reattachNote = note;
                SCLogInfo(@"app", @"not reattaching \"%@\" automatically: %@ — the single-device rule needs exactly one of each; pick the phone in the picker",
                          _targetName, note);
            }
        }
        return nil;
    }
    AVCaptureDevice *d = ios[(NSUInteger)i];
    double wait = [self reattachStabilityRemaining];
    if (wait > 0) {
        NSString *note = [NSString stringWithFormat:@"waiting for USB to settle before adopting uid=%@", d.uniqueID];
        if (![note isEqualToString:_reattachNote]) {
            _reattachNote = note;
            SCLogInfo(@"app", @"one iOS device on USB and one iOS capture device \"%@\" uid=%@; adopting it if nothing changes for %.0fs (single-device rule)",
                      d.localizedName, d.uniqueID, kReattachStableSeconds);
        }
        [self scheduleReattachRecheckAfter:wait];
        return nil;
    }
    [self cancelReattachRecheck];
    SCLogWarn(@"app", @"\"%@\" uid=%@ did not reappear; exactly one iOS device is on USB and one iOS capture device \"%@\" uid=%@ is connected "
              @"(unchanged for %.0fs), so it is adopted as the same phone (single-device rule; capture uniqueIDs are random)",
              _targetName, _targetUID, d.localizedName, d.uniqueID, kReattachStableSeconds);
    _targetUID = [d.uniqueID copy];
    return d;
}

/// When the stability window ends, refresh the device list: applying it re-runs the rule, which
/// adopts if nothing changed meanwhile (a change re-arms or cancels this timer).
- (void)scheduleReattachRecheckAfter:(double)delay {
    [_reattachTimer invalidate];
    __weak typeof(self) ws = self;
    _reattachTimer = [NSTimer scheduledTimerWithTimeInterval:delay + 0.05 repeats:NO block:^(NSTimer *t) {
        typeof(self) s = ws;
        if (!s || s->_reattachTimer != t) return;
        s->_reattachTimer = nil;
        if (!s->_started || !s->_targetUID || s->_targetPresent || s->_disconnectedAt <= 0) return;
        [s refreshDevices:@"single-device rule: stability window over" completion:nil];
    }];
}

- (void)cancelReattachRecheck {
    [_reattachTimer invalidate];
    _reattachTimer = nil;
}

- (void)targetDisappearedWithOthers:(NSSet<NSString *> *)others {
    _disconnectedAt = SCNow();
    _otherUIDsAtDisconnect = [others copy];
    _reattachNote = nil;
    [[SCLogger shared] timeline:[NSString stringWithFormat:@"target \"%@\" disconnected", _targetName] once:NO];
    if (_state == SCAttachIdle || _state == SCAttachWaitingForDevice || _state == SCAttachBlocked) { [self updateStatus]; return; }
    SCLogWarn(@"app", @"\"%@\" disconnected while %@; will reattach when it reappears, or when it is the only iOS device on USB",
              _targetName, SCStateName(_state));
    _gen++;
    _state = SCAttachWaitingForDevice;
    [self teardownAsync:@"device disconnected"];
    [self updateStatus];
}

- (void)targetReappeared:(AVCaptureDevice *)device {
    double gap = _disconnectedAt > 0 ? SCNow() - _disconnectedAt : 0;
    _targetName = [device.localizedName copy];
    if (_disconnectedAt > 0) {
        SCLogInfo(@"app", @"\"%@\" reappeared after %.2fs gap; reattaching", _targetName, gap);
        [[SCLogger shared] timeline:[NSString stringWithFormat:@"target \"%@\" reappeared (gap %.2fs)", _targetName, gap] once:NO];
    }
    _disconnectedAt = 0;
    _otherUIDsAtDisconnect = nil; _reattachNote = nil;
    [self cancelReattachRecheck];
    if (_state == SCAttachWaitingForDevice || _state == SCAttachGaveUp || _state == SCAttachRetryScheduled) {
        _retryAttempt = 0;
        _cmioRearms = 0; // defects.3 MN2: a reconnect is a fresh start
        [self attachTarget:@"reattach after reconnect"];
    } else {
        [self updateStatus];
    }
}

/// While gave-up: if CMIO says another process held the device and now released it, try again.
/// One settle rule (shared with the reading before attach, settledRunningSomewhereForUID:): a
/// reading is only taken kCMIOSettleSeconds after our own teardown (and after giving up), and a
/// 1 counts only if it is still 1 kCMIOConfirmSeconds later — so our own lingering session
/// can't look like another process. A 1 -> 0 edge re-arms even if the 1 was seen only once
/// (a release right after giving up is not missed); the "in use" warning needs two 1s at least
/// kCMIOStreakSpacing apart. The reading runs on _sessionQueue, ordered after our teardown.
- (void)checkGaveUpTargetReleased {
    NSString *uid = _targetUID;
    uint64_t gen = _gen;
    double ref = _gaveUpAt;
    if (!uid || _gaveUpCheckPending) return;
    _gaveUpCheckPending = YES;
    __weak typeof(self) ws = self;
    dispatch_async(_sessionQueue, ^{
        typeof(self) s0 = ws;
        if (!s0) return;
        int r = [s0 settledRunningSomewhereForUID:uid notBefore:ref];
        double at = SCNow();
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) s = ws;
            if (!s) return;
            s->_gaveUpCheckPending = NO;
            if (gen != s->_gen || s->_state != SCAttachGaveUp || ![uid isEqualToString:s->_targetUID]) return;
            if (r == 1) {
                if (!s->_gaveUpBusySeen || at - s->_gaveUpLastBusyAt >= kCMIOStreakSpacing) {
                    if (!s->_gaveUpBusySeen) s->_gaveUpBusyStreak = 0;
                    s->_gaveUpLastBusyAt = at;
                    if (++s->_gaveUpBusyStreak == 2)
                        SCLogWarn(@"cmio", @"\"%@\" is in use by another process (CMIO DeviceIsRunningSomewhere=1 on consecutive settled checks, e.g. QuickTime); "
                                  @"will try again when it is released", s->_targetName);
                }
                s->_gaveUpBusySeen = YES;
            } else if (r == 0) {
                BOOL wasBusy = s->_gaveUpBusySeen;
                s->_gaveUpBusySeen = NO; s->_gaveUpBusyStreak = 0;
                if (!wasBusy || !s->_targetPresent) return;
                if (s->_cmioRearms >= kMaxCMIORearms) {
                    SCLogWarn(@"app", @"\"%@\" was released by another process (CMIO DeviceIsRunningSomewhere 1 -> 0), but %lu automatic retries after a "
                              @"release brought no media; not retrying again — reselect or reconnect it", s->_targetName, (unsigned long)s->_cmioRearms);
                    return;
                }
                s->_cmioRearms++;
                SCLogInfo(@"app", @"\"%@\" was released by the other process (CMIO DeviceIsRunningSomewhere 1 -> 0 after settling); trying again", s->_targetName);
                s->_retryAttempt = 0;
                [s attachTarget:@"device released by another process"];
            }
        });
    });
}

/// Logs CMIO DeviceIsRunningSomewhere for the target (AVFoundation's inUseByAnotherApplication
/// stays 0 while e.g. QuickTime holds an iPhone).
- (void)logTargetCMIOUse:(NSString *)when {
    NSString *uid = _targetUID, *name = _targetName;
    if (!uid) return;
    dispatch_async(_discoveryQueue, ^{
        SCLogInfo(@"cmio", @"\"%@\" CMIO DeviceIsRunningSomewhere=%d %@ (1 includes this app's own session)",
                  name, SCCMIORunningSomewhereForUID(uid), when);
    });
}

#pragma mark - Attach state machine (main thread)

- (void)attachTarget:(NSString *)reason {
    if (_cameraAccess != SCCameraAccessGranted) { // waiting for the TCC prompt, or denied: never start a session
        _gen++;
        _state = SCAttachBlocked;
        [self updateStatus];
        return;
    }
    uint64_t gen = ++_gen;
    _state = SCAttachStarting;
    _attachStartedAt = SCNow();
    NSString *uid = _targetUID;
    SCLogInfo(@"capture", @"attaching \"%@\" uid=%@ (%@%@)", _targetName, uid, reason,
              _retryAttempt ? [NSString stringWithFormat:@", retry %lu/%lu", (unsigned long)_retryAttempt, (unsigned long)kMaxRetries] : @"");
    for (AVCaptureDevice *d in _iosDevices) if ([d.uniqueID isEqualToString:uid]) [self observeDevice:d];
    [self updateStatus];
    NSString *name = _targetName;
    dispatch_async(_sessionQueue, ^{
        [self teardownOnSessionQueue:nil];
        int busy = [self settledRunningSomewhereForUID:uid notBefore:0]; // our previous session is torn down: 1 = another process
        SCLOG_(busy == 1 ? SCLogLevelWarn : SCLogLevelInfo, @"cmio", @"\"%@\" CMIO DeviceIsRunningSomewhere=%d before attach%@", name, busy,
               busy == 1 ? @" — another process (e.g. QuickTime) is using it; this session may get no frames" : @"");
        NSError *err = nil;
        BOOL ok = [self startSessionForUID:uid gen:gen error:&err];
        dispatch_async(dispatch_get_main_queue(), ^{ [self attachFinished:ok gen:gen busy:busy error:err]; });
    });
}

- (void)attachFinished:(BOOL)ok gen:(uint64_t)gen busy:(int)busy error:(NSError *)err {
    if (gen != _gen) return; // superseded; a newer teardown/attach is already queued behind it
    _attachBusy = busy; _attachBusyGen = gen;
    if (ok && _runtimeErrorGen == gen) {
        ok = NO;
        err = err ?: [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionNotRunning
                                     userInfo:@{ NSLocalizedDescriptionKey: @"runtime error during start" }];
    }
    if (ok) {
        _state = SCAttachRunning;
        SCLogInfo(@"capture", @"session running for \"%@\" (%.2fs after attach began)", _targetName, SCNow() - _attachStartedAt);
        [[SCLogger shared] timeline:@"capture session running" once:NO];
        [self updateStatus];
    } else {
        SCLogError(@"capture", @"failed to start session for \"%@\": %@ (%@ %ld)", _targetName,
                   err.localizedDescription ?: @"unknown error", err.domain, (long)err.code);
        [self scheduleRetry];
    }
}

- (void)scheduleRetry {
    _retryAttempt++;
    uint64_t lastGen = _gen; // the attach that just failed
    uint64_t gen = ++_gen;
    [self teardownAsync:@"start failed"];
    if (_retryAttempt > kMaxRetries) {
        _state = SCAttachGaveUp;
        SCLogError(@"capture", @"giving up on \"%@\" after %lu retries (1s, 2s, 4s); reselect it, reconnect it, or release it in the other app to try again",
                   _targetName, (unsigned long)kMaxRetries);
        _gaveUpAt = SCNow();
        // defects.3 MN1: if another process held the device just before the last attach, that
        // settled reading counts as the first "1", so a release during the last retry's window
        // (the next settled reading is 0) still re-arms.
        _gaveUpBusySeen = _attachBusyGen == lastGen && _attachBusy == 1;
        _gaveUpBusyStreak = _gaveUpBusySeen ? 1 : 0;
        _gaveUpLastBusyAt = _gaveUpBusySeen ? _attachStartedAt : 0;
        [self updateStatus];
        // First reading: queued behind our teardown and taken once CMIO has settled (our own
        // session isn't counted); the poll timer keeps checking every kWaitingPollInterval.
        [self checkGaveUpTargetReleased];
        return;
    }
    double delay = (double)(1u << (_retryAttempt - 1));
    _state = SCAttachRetryScheduled;
    SCLogWarn(@"capture", @"retry %lu/%lu for \"%@\" in %.0fs", (unsigned long)_retryAttempt, (unsigned long)kMaxRetries, _targetName, delay);
    [self updateStatus];
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        typeof(self) s = ws;
        if (!s || gen != s->_gen || s->_state != SCAttachRetryScheduled) return;
        [s refreshDevices:nil completion:^{
            if (gen != s->_gen || s->_state != SCAttachRetryScheduled) return; // refresh may have changed state
            if (!s->_targetPresent) {
                SCLogWarn(@"capture", @"retry skipped: \"%@\" not present; waiting for it to reappear", s->_targetName);
                s->_state = SCAttachWaitingForDevice;
                [s updateStatus];
                return;
            }
            [s attachTarget:@"retry"];
        }];
    });
}

- (void)handleRuntimeError:(NSError *)error gen:(uint64_t)gen {
    if (gen != _gen) return;
    AVCaptureDevice *d = [AVCaptureDevice deviceWithUniqueID:_targetUID];
    SCLogError(@"capture", @"session runtime error: %@ (%@ %ld) — device isConnected=%d isSuspended=%d state=%@",
               error.localizedDescription, error.domain, (long)error.code, d.isConnected, d.isSuspended, SCStateName(_state));
    if (_state == SCAttachStarting) { _runtimeErrorGen = gen; return; } // attachFinished handles it
    if (_state != SCAttachRunning) return;
    [self retryAfterRefreshForGen:gen];
}

/// Refreshes the device list first (a disconnect moves to waiting instead), then retries.
- (void)retryAfterRefreshForGen:(uint64_t)gen {
    __weak typeof(self) ws = self;
    [self refreshDevices:nil completion:^{
        typeof(self) s = ws;
        if (s && gen == s->_gen && s->_state == SCAttachRunning) [s scheduleRetry];
    }];
}

/// AVCaptureSessionDidStopRunning. Our own teardowns bump _gen first, so a match means the
/// session stopped by itself (no runtime error) while we thought it was running.
- (void)sessionStoppedForGen:(uint64_t)gen {
    if (gen != _gen || _state != SCAttachRunning) return;
    SCLogWarn(@"capture", @"session for \"%@\" stopped running without an error; restarting", _targetName);
    [self logTargetCMIOUse:@"after unexpected stop"];
    [self retryAfterRefreshForGen:gen];
}

/// Running for kNoMediaTimeout without a single video frame or audio sample. A locked or
/// static iPhone sends nothing (Q16: warn only), so the session is kept open and frames
/// appear when the screen changes. Only when CMIO showed another process holding the device
/// before this attach (e.g. QuickTime) is it a failed start that is retried (Q17).
- (void)noMediaForGen:(uint64_t)gen {
    if (gen != _gen || _state != SCAttachRunning) return;
    if (_attachBusyGen == gen && _attachBusy == 1) {
        SCLogError(@"capture", @"session for \"%@\" has been running %.0fs without any video frame or audio sample, and another process "
                   @"held the device before attach (CMIO DeviceIsRunningSomewhere=1); treating as a failed start", _targetName, kNoMediaTimeout);
        [self retryAfterRefreshForGen:gen];
        return;
    }
    SCLogWarn(@"capture", @"session for \"%@\" has been running %.0fs without any video frame or audio sample (CMIO DeviceIsRunningSomewhere=%d "
              @"before attach); keeping it open — a locked or unchanging iPhone screen sends nothing; unlock or touch the phone",
              _targetName, kNoMediaTimeout, _attachBusyGen == gen ? _attachBusy : -1);
}

- (void)videoDimensionsChanged:(CGSize)size {
    if (size.width <= 0 || size.height <= 0 || CGSizeEqualToSize(size, _videoDimensions)) return;
    _videoDimensions = size;
    [self.delegate captureControllerVideoDimensionsDidChange:self];
}

- (void)notifyFirstSampleForGen:(uint64_t)gen {
    if (gen == _gen) _cmioRearms = 0;
    if (gen == _gen && _retryAttempt) {
        SCLogInfo(@"capture", @"media flowing again; retry counter reset");
        _retryAttempt = 0;
    }
}

- (void)updateStatus {
    NSString *name = _targetName ?: @"device";
    if (_cameraAccess == SCCameraAccessDenied) {
        _status = @"Camera access denied — allow screencap in System Settings › Privacy & Security › Camera, then relaunch";
        [self.delegate captureControllerStatusDidChange:self];
        return;
    }
    switch (_state) {
        case SCAttachIdle:
            // Until -start (after the CMIO opt-in, up to ~5 s on a cold system) and its first
            // discovery, "no device" would be wrong: a connected iPhone is just not visible yet.
            _status = !_started && !_stopped ? @"Loading iOS screen-capture support…"
                    : (!_deviceListReady ? @"Searching for iOS devices…" : [self noCaptureDeviceStatus:nil]);
            break;
        case SCAttachStarting: _status = [NSString stringWithFormat:@"Starting “%@”…", name]; break;
        case SCAttachRunning: _status = [NSString stringWithFormat:@"Running: %@", name]; break;
        case SCAttachRetryScheduled: _status = [NSString stringWithFormat:@"Start failed — retry %lu/%lu scheduled", (unsigned long)_retryAttempt, (unsigned long)kMaxRetries]; break;
        case SCAttachWaitingForDevice: _status = [self waitingStatus:name]; break;
        case SCAttachGaveUp: _status = [NSString stringWithFormat:@"Gave up on “%@” — reselect or reconnect", name]; break;
        case SCAttachBlocked: _status = [NSString stringWithFormat:@"Waiting for camera permission to open “%@”…", name]; break;
    }
    [self.delegate captureControllerStatusDidChange:self];
}

/// No iOS capture device is connected. An iOS device on USB usually gets one a few seconds
/// after it reconnects in its screen-capture configuration (defects.3 MN3).
- (NSString *)noCaptureDeviceStatus:(NSString *)disconnectedName {
    NSString *prefix = disconnectedName ? [NSString stringWithFormat:@"“%@” disconnected — ", disconnectedName] : @"";
    if ([self iosUSBCount] == 0)
        return disconnectedName ? [prefix stringByAppendingString:@"waiting to reattach"]
                                : @"No iOS device — connect and unlock an iPhone (tap Trust if asked)";
    if ([self iosUSBRecentlyArrived]) return [prefix stringByAppendingString:@"iOS device on USB — waiting for screen-capture device…"];
    return [prefix stringByAppendingString:@"iOS device on USB but no screen-capture device — unlock it and tap Trust if asked"];
}

/// The target is not connected. Follows the single-device reattach rule (Q9/Q17): with other
/// iOS capture devices present the app does not guess, so the status asks the user to pick.
- (NSString *)waitingStatus:(NSString *)name {
    NSUInteger cap = _iosDevices.count, usb = [self iosUSBCount];
    if (_usbMonitoringUnavailable) // defects.4 MN5: the rule can't run, so reconnecting alone won't help
        return [NSString stringWithFormat:cap ? @"“%@” disconnected — USB monitoring unavailable, so no automatic reattach: pick the device in the picker"
                                              : @"“%@” disconnected — USB monitoring unavailable, so no automatic reattach: reconnect it, then pick it in the picker", name];
    if (cap == 0) return [self noCaptureDeviceStatus:name];
    if (cap > 1 || usb > 1) return [NSString stringWithFormat:@"Several iOS devices connected — pick one (“%@” disconnected)", name];
    if (_reattachTimer) return [NSString stringWithFormat:@"“%@” disconnected — one iOS device on USB; reattaching to it if nothing changes…", name];
    return [NSString stringWithFormat:@"“%@” disconnected — pick a device in the picker, or reconnect it", name];
}

#pragma mark - KVO on the target device

- (void)observeDevice:(AVCaptureDevice *)device {
    if (device == _kvoDevice) return;
    NSArray *keys = @[ @"connected", @"suspended", @"inUseByAnotherApplication" ];
    for (NSString *k in keys) [_kvoDevice removeObserver:self forKeyPath:k context:kKVOContext];
    _kvoDevice = device;
    for (NSString *k in keys) [_kvoDevice addObserver:self forKeyPath:k options:NSKeyValueObservingOptionOld | NSKeyValueObservingOptionNew context:kKVOContext];
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != kKVOContext) { [super observeValueForKeyPath:keyPath ofObject:object change:change context:context]; return; }
    AVCaptureDevice *d = object;
    SCLogInfo(@"cmio", @"\"%@\" %@: %@ -> %@", d.localizedName, keyPath, change[NSKeyValueChangeOldKey], change[NSKeyValueChangeNewKey]);
    BOOL released = [keyPath isEqualToString:@"inUseByAnotherApplication"] && ![change[NSKeyValueChangeNewKey] boolValue];
    BOOL resumed = [keyPath isEqualToString:@"suspended"] && [change[NSKeyValueChangeOldKey] boolValue] && ![change[NSKeyValueChangeNewKey] boolValue];
    if (released || resumed) {
        NSString *uid = d.uniqueID;
        __weak typeof(self) ws = self;
        dispatch_async(dispatch_get_main_queue(), ^{ // KVO may fire on any thread
            typeof(self) s = ws;
            if (!s || s->_state != SCAttachGaveUp || !s->_targetPresent || ![uid isEqualToString:s->_targetUID]) return;
            SCLogInfo(@"app", @"\"%@\" %@; trying again", s->_targetName,
                      released ? @"no longer in use by another application" : @"no longer suspended");
            s->_retryAttempt = 0;
            [s attachTarget:released ? @"device released by another application" : @"device no longer suspended"];
        });
    }
}

#pragma mark - Session (_sessionQueue)

- (void)teardownAsync:(NSString *)why {
    dispatch_async(_sessionQueue, ^{ [self teardownOnSessionQueue:why]; });
}

- (void)teardownOnSessionQueue:(NSString *)why {
    if (_session) {
        SCLogInfo(@"capture", @"stopping session%@", why ? [NSString stringWithFormat:@" (%@)", why] : @"");
        [_session stopRunning];
        _sLastTeardown = SCNow();
        for (id o in _sessionObservers) [NSNotificationCenter.defaultCenter removeObserver:o];
        _sessionObservers = nil;
        [_videoOutput setSampleBufferDelegate:nil queue:NULL];
        [_audioOutput setSampleBufferDelegate:nil queue:NULL];
        _session = nil; _input = nil; _videoOutput = nil; _audioOutput = nil;
    }
    // Any callbacks already queued on _dataQueue run before this; afterwards nothing new arrives.
    dispatch_sync(_dataQueue, ^{ [self disarmData]; });
}

/// Settled CMIO DeviceIsRunningSomewhere (_sessionQueue), before an attach and while gave-up.
/// Right after our own stopRunning CMIO may still report 1, so wait until kCMIOSettleSeconds
/// have passed since our last teardown (and since `notBefore`, e.g. when we gave up), and count
/// 1 only if it is still 1 kCMIOConfirmSeconds later.
- (int)settledRunningSomewhereForUID:(NSString *)uid notBefore:(double)notBefore {
    double ref = MAX(_sLastTeardown, notBefore);
    double since = SCNow() - ref;
    if (ref > 0 && since < kCMIOSettleSeconds) usleep((useconds_t)((kCMIOSettleSeconds - since) * 1e6));
    int r = SCCMIORunningSomewhereForUID(uid);
    if (r == 1) {
        usleep((useconds_t)(kCMIOConfirmSeconds * 1e6));
        r = SCCMIORunningSomewhereForUID(uid);
    }
    return r;
}

- (BOOL)startSessionForUID:(NSString *)uid gen:(uint64_t)gen error:(NSError **)error {
    AVCaptureDevice *device = [AVCaptureDevice deviceWithUniqueID:uid];
    if (!device) {
        *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorDeviceNotConnected
                                 userInfo:@{ NSLocalizedDescriptionKey: @"device not found by uniqueID" }];
        return NO;
    }
    SCLogInfo(@"cmio", @"attach: %@", SCDeviceSummary(device));
    AVCaptureSession *session = [AVCaptureSession new];
    [session beginConfiguration];
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:device error:error];
    if (!input || ![session canAddInput:input]) {
        [session commitConfiguration];
        if (input) *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionConfigurationChanged
                                            userInfo:@{ NSLocalizedDescriptionKey: @"session refused device input" }];
        return NO;
    }
    [session addInput:input];
    NSMutableArray *ports = [NSMutableArray array];
    for (AVCaptureInputPort *p in input.ports) [ports addObject:[NSString stringWithFormat:@"%@%@", p.mediaType, p.enabled ? @"" : @"(disabled)"]];
    SCLogInfo(@"capture", @"input ports: %@", [ports componentsJoinedByString:@", "]);

    AVCaptureVideoDataOutput *vout = [AVCaptureVideoDataOutput new];
    vout.alwaysDiscardsLateVideoFrames = YES;
    [vout setSampleBufferDelegate:self queue:_dataQueue];
    if (![session canAddOutput:vout]) {
        [session commitConfiguration];
        [vout setSampleBufferDelegate:nil queue:NULL];
        *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionConfigurationChanged
                                 userInfo:@{ NSLocalizedDescriptionKey: @"cannot add video data output" }];
        return NO;
    }
    [session addOutput:vout];
    // Ask for a fixed uncompressed format (420v; BGRA if 420v is not offered) instead of the
    // device default, which could be one of Apple's compressed formats (&8v0 …): those can't be
    // rendered predictably or copied plane by plane (copyVideoSampleToOwnPool refuses them).
    NSArray<NSNumber *> *avail = vout.availableVideoCVPixelFormatTypes;
    NSNumber *want = nil;
    for (NSNumber *f in @[ @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange), @(kCVPixelFormatType_32BGRA) ])
        if (!want && [avail containsObject:f]) want = f;
    if (want) {
        vout.videoSettings = @{ (id)kCVPixelBufferPixelFormatTypeKey: want };
        SCLogInfo(@"capture", @"video output pixel format set to %@", SCFourCC(want.unsignedIntValue));
    } else {
        NSMutableArray *names = [NSMutableArray array];
        for (NSNumber *f in avail) [names addObject:SCFourCC(f.unsignedIntValue)];
        SCLogWarn(@"capture", @"video output offers neither 420v nor BGRA (%@); keeping the device default — frames in a format "
                  @"that can't be copied safely are queued without copying", [names componentsJoinedByString:@", "]);
    }

    AVCaptureAudioDataOutput *aout = [AVCaptureAudioDataOutput new];
    [aout setSampleBufferDelegate:self queue:_dataQueue];
    if ([session canAddOutput:aout]) [session addOutput:aout];
    else { SCLogWarn(@"capture", @"cannot add audio data output; continuing video-only"); [aout setSampleBufferDelegate:nil queue:NULL]; aout = nil; }
    [session commitConfiguration];

    for (AVCaptureOutput *o in @[ vout, aout ?: (id)NSNull.null ]) {
        if ((id)o == NSNull.null) continue;
        NSMutableArray *desc = [NSMutableArray array];
        for (AVCaptureConnection *c in o.connections) {
            NSArray *types = [c.inputPorts valueForKey:@"mediaType"];
            [desc addObject:[NSString stringWithFormat:@"[%@ enabled=%d active=%d]", [types componentsJoinedByString:@"+"], c.enabled, c.active]];
        }
        SCLogInfo(@"capture", @"%@ connections: %@", NSStringFromClass(o.class), desc.count ? [desc componentsJoinedByString:@" "] : @"NONE");
    }
    if (vout.connections.count == 0) {
        [vout setSampleBufferDelegate:nil queue:NULL];
        [aout setSampleBufferDelegate:nil queue:NULL];
        *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionConfigurationChanged
                                 userInfo:@{ NSLocalizedDescriptionKey: @"video data output has no connection to the device" }];
        return NO;
    }
    if (aout && aout.connections.count == 0) SCLogWarn(@"capture", @"audio data output has no connection — device delivers no audio port; video only");
    SCLogInfo(@"capture", @"preset=%@ activeFormat=%@", session.sessionPreset,
              device.activeFormat ? SCFormatSummary(device.activeFormat) : @"none");

    __weak typeof(self) ws = self;
    _sessionObservers = @[
        [self observe:AVCaptureSessionRuntimeErrorNotification object:session block:^(NSNotification *n) {
            [ws handleRuntimeError:n.userInfo[AVCaptureSessionErrorKey] gen:gen];
        }],
        [self observe:AVCaptureSessionDidStartRunningNotification object:session block:^(NSNotification *n) { (void)n;
            SCLogInfo(@"capture", @"AVCaptureSessionDidStartRunning");
        }],
        [self observe:AVCaptureSessionDidStopRunningNotification object:session block:^(NSNotification *n) { (void)n;
            SCLogInfo(@"capture", @"AVCaptureSessionDidStopRunning");
            [ws sessionStoppedForGen:gen];
        }],
        [self observe:AVCaptureSessionWasInterruptedNotification object:session block:^(NSNotification *n) {
            SCLogWarn(@"capture", @"session was interrupted: %@", n.userInfo);
        }],
        [self observe:AVCaptureSessionInterruptionEndedNotification object:session block:^(NSNotification *n) { (void)n;
            SCLogInfo(@"capture", @"session interruption ended");
        }],
    ];
    _session = session; _input = input; _videoOutput = vout; _audioOutput = aout;

    CMClockRef clock = session.synchronizationClock;
    dispatch_sync(_dataQueue, ^{ [self armDataWithClock:clock gen:gen]; });

    double t0 = SCNow();
    [session startRunning]; // blocks until running or failed
    SCLogInfo(@"capture", @"startRunning returned after %.2fs, isRunning=%d", SCNow() - t0, session.isRunning);
    if (!session.isRunning) {
        *error = [NSError errorWithDomain:AVFoundationErrorDomain code:AVErrorSessionNotRunning
                                 userInfo:@{ NSLocalizedDescriptionKey: @"session is not running after startRunning" }];
        [self teardownOnSessionQueue:@"start failed"];
        return NO;
    }
    CMClockRef late = !clock ? session.synchronizationClock : NULL;
    dispatch_sync(_dataQueue, ^{
        if (late) [self setDataClock:late];
        [self markRunning]; // stall / no-media timers start now, not before the (possibly slow) startRunning
    });
    return YES;
}

#pragma mark - Data queue

- (void)setDataClock:(CMClockRef)clock {
    if (_dClock) { CFRelease(_dClock); _dClock = NULL; }
    if (clock) _dClock = (CMClockRef)CFRetain(clock);
    SCLogInfo(@"sync", @"capture synchronizationClock: %@", !clock ? @"none (assuming host time clock)" :
              (CFEqual(clock, CMClockGetHostTimeClock()) ? @"host time clock" : @"non-host clock (PTS converted with CMSyncConvertTime)"));
}

- (void)resetRenderers {
    [_sync setRate:0.0 time:kCMTimeZero];
    [_audioRenderer flush];
    [_videoRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
    _dAnchored = NO;
}

- (void)armDataWithClock:(CMClockRef)clock gen:(uint64_t)gen {
    [self resetRenderers];
    [self setDataClock:clock];
    double now = SCNow();
    _dActive = YES; _dGen = gen; _dArmTime = now;
    _dRunning = _dNoMediaReported = NO; _dRunningSince = 0;
    _dDelay = kBasePlayoutDelay; _dLastReanchor = 0; _dReanchors = 0; _dAnchorTime = 0; _dDelayExcessSince = 0;
    _dFirstVideo = _dVideoStalled = NO;
    _dLastVideo = now; _dFpsWindowStart = now; _dFps = 0; _dVideoLatency = NAN; _dVideoLateSince = 0;
    _dVideoFrames = _dVideoFramesSec = _dVideoDropsCapture = _dVideoDropsRenderer = _dVideoFramesAtStats = 0;
    _dVideoOverQueued = _dVideoDropsAtFpsWindow = 0;
    _dShownFps = NAN; _dRenderLateDropFps = 0; _dDropFps = 0;
    _dMetricsFrames = _dMetricsDropped = 0; _dMetricsTime = 0;
    _dDims = (CMVideoDimensions){0, 0}; _dPixFmt = 0;
    _dVideoCopied = _dVideoCopyFailed = 0;
    [_dDropReasons removeAllObjects];
    _dFirstAudio = _dAudioStalled = _dMeterWarned = NO;
    _dLastAudio = 0; _dAudioLatency = NAN; _dAudioBadSince = 0;
    _dAudioBuffers = _dAudioDropsRenderer = 0;
    memset(&_dASBD, 0, sizeof(_dASBD));
    memset(&_dMeterWin, 0, sizeof(_dMeterWin)); memset(&_dStatsWin, 0, sizeof(_dStatsWin));
    [self resetSyncStats];
    _dHaveDriftBaseline = NO;
    _dLastStatsLog = now;
}

- (void)markRunning {
    double now = SCNow();
    _dRunning = YES;
    _dRunningSince = now;
    if (!_dFirstVideo) _dLastVideo = now;
}

- (void)resetSyncStats {
    memset(&_dALead, 0, sizeof(_dALead)); memset(&_dVLead, 0, sizeof(_dVLead));
    memset(&_dALat, 0, sizeof(_dALat)); memset(&_dVLat, 0, sizeof(_dVLat));
}

- (void)disarmData {
    if (_dActive) {
        SCLogInfo(@"capture", @"session ended after %.1fs: %llu video frames (%llu copied to app-owned buffers), %llu audio buffers, "
                  @"%llu capture drops%@, %llu renderer-not-ready drops, %llu frames queued beyond renderer readiness, %u re-anchors",
                  SCNow() - _dArmTime, _dVideoFrames, _dVideoCopied, _dAudioBuffers, _dVideoDropsCapture, [self dropReasonsSummary],
                  _dVideoDropsRenderer + _dAudioDropsRenderer, _dVideoOverQueued, _dReanchors);
    }
    _dActive = NO;
    _dRunning = NO;
    [self resetRenderers];
    [self setDataClockQuiet];
    memset(&_dMeterWin, 0, sizeof(_dMeterWin));
    if (_dPool) { CVPixelBufferPoolRelease(_dPool); _dPool = NULL; } // the renderer was flushed: nothing references it
    if (_dPoolFD) { CFRelease(_dPoolFD); _dPoolFD = NULL; }
}

/// " (reason: n, ...)" for this session's capture-output drops, "" if none.
- (NSString *)dropReasonsSummary {
    if (!_dDropReasons.count) return @"";
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *r in [_dDropReasons.allObjects sortedArrayUsingSelector:@selector(compare:)])
        [parts addObject:[NSString stringWithFormat:@"%@: %lu", r, (unsigned long)[_dDropReasons countForObject:r]]];
    return [NSString stringWithFormat:@" (%@)", [parts componentsJoinedByString:@", "]];
}

- (void)setDataClockQuiet {
    if (_dClock) { CFRelease(_dClock); _dClock = NULL; }
}

/// Seconds between the sample's capture time (mapped to host time) and now.
- (double)arrivalLatencyForPTS:(CMTime)pts {
    CMClockRef host = CMClockGetHostTimeClock();
    CMTime hostPTS = _dClock ? CMSyncConvertTime(pts, _dClock, host) : pts;
    return CMTimeGetSeconds(CMTimeSubtract(CMClockGetTime(host), hostPTS));
}

static double SCEwma(double prev, double v) { return isnan(prev) ? v : 0.9 * prev + 0.1 * v; }

/// Maps capture time `pts` to "now + playout delay" on the synchronizer timeline.
/// Because capture PTS are on the session's synchronizationClock (host time on
/// macOS), timebase time T == PTS T is rendered at hostTime(T) + delay, so audio
/// and video samples with equal PTS render together.
- (void)anchorWithPTS:(CMTime)pts reason:(NSString *)reason {
    CMClockRef host = CMClockGetHostTimeClock();
    CMTime hostNow = CMClockGetTime(host);
    CMTime hostPTS = _dClock ? CMSyncConvertTime(pts, _dClock, host) : pts;
    double latency = CMTimeGetSeconds(CMTimeSubtract(hostNow, hostPTS));
    BOOL sane = isfinite(latency) && latency > -0.5 && latency < 5.0;
    double worst = latency;
    if (!isnan(_dAudioLatency) && _dAudioLatency > worst) worst = _dAudioLatency;
    if (!isnan(_dVideoLatency) && _dVideoLatency > worst) worst = _dVideoLatency;
    double delay = sane ? fmin(kMaxPlayoutDelay, fmax(kBasePlayoutDelay, worst + 0.04)) : kBasePlayoutDelay;
    CMTime anchorHost;
    if (sane) {
        anchorHost = CMTimeAdd(hostPTS, CMTimeMakeWithSeconds(delay, NSEC_PER_SEC));
    } else {
        SCLogWarn(@"sync", @"capture->host clock mapping looks wrong (arrival latency %.3fs); anchoring on arrival time", latency);
        anchorHost = CMTimeAdd(hostNow, CMTimeMakeWithSeconds(delay, NSEC_PER_SEC));
    }
    [_sync setRate:1.0 time:pts atHostTime:anchorHost];
    _dAnchored = YES;
    _dAnchorTime = SCNow();
    _dDelay = delay;
    _dAudioBadSince = _dVideoLateSince = _dDelayExcessSince = 0;
    _dHaveDriftBaseline = NO;
    [self resetSyncStats];
    SCLogInfo(@"sync", @"synchronizer anchored (%@): timebase %.3fs @ host %.3fs, playout delay %.0f ms, arrival latency %.1f ms",
              reason, CMTimeGetSeconds(pts), CMTimeGetSeconds(anchorHost), delay * 1000, latency * 1000);
}

- (void)reanchorWithPTS:(CMTime)pts reason:(NSString *)reason {
    _dReanchors++;
    _dLastReanchor = SCNow();
    SCLogWarn(@"sync", @"re-anchoring A/V timeline: %@ (flushing renderers)", reason);
    [_audioRenderer flush];
    [_videoRenderer flush];
    [self anchorWithPTS:pts reason:reason];
}

/// The playout delay only needs to cover the arrival latency of both streams. After a latency
/// spike (or a high latency that has since dropped) re-anchor with a lower delay once it has
/// been >kDelayExcessTolerance too high for kDelayExcessSeconds.
- (void)checkDelayExcessWithPTS:(CMTime)pts now:(double)now {
    double worst = fmax(isnan(_dAudioLatency) ? 0 : _dAudioLatency, isnan(_dVideoLatency) ? 0 : _dVideoLatency);
    double needed = fmin(kMaxPlayoutDelay, fmax(kBasePlayoutDelay, worst + 0.04));
    if (_dDelay - needed <= kDelayExcessTolerance) { _dDelayExcessSince = 0; return; }
    if (!_dDelayExcessSince) { _dDelayExcessSince = now; return; }
    if (now - _dDelayExcessSince > kDelayExcessSeconds && now - _dLastReanchor > kReanchorMinInterval)
        [self reanchorWithPTS:pts reason:[NSString stringWithFormat:@"playout delay %.0f ms is >%.0f ms above the %.0f ms the arrival latency needs for >%.0fs; lowering it",
                                          _dDelay * 1000, kDelayExcessTolerance * 1000, needed * 1000, kDelayExcessSeconds]];
}

- (void)notifyFirstSample {
    uint64_t gen = _dGen;
    dispatch_async(dispatch_get_main_queue(), ^{ [self notifyFirstSampleForGen:gen]; });
}

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)connection {
    (void)connection;
    if (!_dActive || !CMSampleBufferIsValid(sb)) return;
    if ([output isKindOfClass:AVCaptureVideoDataOutput.class]) [self handleVideo:sb];
    else if ([output isKindOfClass:AVCaptureAudioDataOutput.class]) [self handleAudio:sb];
}

- (void)captureOutput:(AVCaptureOutput *)output didDropSampleBuffer:(CMSampleBufferRef)sb fromConnection:(AVCaptureConnection *)connection {
    (void)connection; (void)output;
    if (!_dActive) return;
    _dVideoDropsCapture++;
    CFTypeRef reason = CMGetAttachment(sb, kCMSampleBufferAttachmentKey_DroppedFrameReason, NULL);
    NSString *why = reason && CFGetTypeID(reason) == CFStringGetTypeID() ? (__bridge NSString *)reason : @"unknown";
    BOOL firstOfKind = ![_dDropReasons containsObject:why];
    [_dDropReasons addObject:why];
    // INFO for the first drop of each reason per session ("OutOfBuffers" = capture's buffer pool ran dry),
    // DEBUG afterwards; the per-reason totals are in the stats lines.
    SCLOG_(firstOfKind ? SCLogLevelInfo : SCLogLevelDebug, @"video", @"frame dropped by capture output: %@%@", why,
           firstOfKind ? @" (first drop with this reason this session; totals in [capture] stats)" : @"");
}

- (void)handleVideo:(CMSampleBufferRef)sb {
    double now = SCNow();
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (fd) {
        CMVideoDimensions dims = CMVideoFormatDescriptionGetDimensions(fd);
        FourCharCode pf = CMFormatDescriptionGetMediaSubType(fd);
        if (dims.width != _dDims.width || dims.height != _dDims.height || pf != _dPixFmt) {
            SCLogInfo(@"video", @"%@ format: %dx%d %@", _dPixFmt ? @"video" : @"initial", dims.width, dims.height, SCFourCC(pf));
            _dDims = dims; _dPixFmt = pf;
            // Rare (format change only): hand the size to the main thread for window sizing (Q23).
            CGSize size = CGSizeMake(dims.width, dims.height);
            __weak typeof(self) ws = self;
            dispatch_async(dispatch_get_main_queue(), ^{ [ws videoDimensionsChanged:size]; });
        }
    }
    if (!_dFirstVideo) {
        _dFirstVideo = YES;
        [[SCLogger shared] timeline:@"first video frame" once:NO];
        SCLogInfo(@"video", @"first video frame %.3fs after session start", now - _dArmTime);
        [self notifyFirstSample];
    }
    if (_dVideoStalled) {
        SCLogInfo(@"video", @"frames resumed after %.1fs without frames", now - _dLastVideo);
        _dVideoStalled = NO;
    }
    _dLastVideo = now;
    _dVideoFrames++;
    _dVideoFramesSec++;

    if (CMTIME_IS_NUMERIC(pts)) {
        double lat = [self arrivalLatencyForPTS:pts];
        _dVideoLatency = SCEwma(_dVideoLatency, lat);
        SCStatAdd(&_dVLat, lat);
        if (!_dAnchored) {
            [self anchorWithPTS:pts reason:@"first video sample"];
        } else if (now - _dAnchorTime > kAnchorSettle) {
            double lead = CMTimeGetSeconds(pts) - CMTimeGetSeconds(_sync.currentTime);
            SCStatAdd(&_dVLead, lead);
            if (lead < -0.1) { if (!_dVideoLateSince) _dVideoLateSince = now; }
            else _dVideoLateSince = 0;
            if (_dVideoLateSince && now - _dVideoLateSince > 2.0 && now - _dLastReanchor > kReanchorMinInterval
                && _dDelay < kMaxPlayoutDelay) {
                [self reanchorWithPTS:pts reason:[NSString stringWithFormat:@"video frames arriving %.0f ms behind the timeline for >2s", -lead * 1000]];
            }
            [self checkDelayExcessWithPTS:pts now:now];
        }
    }

    AVSampleBufferVideoRenderer *r = _videoRenderer;
    if (r.status == AVQueuedSampleBufferRenderingStatusFailed) {
        SCLogError(@"video", @"video renderer failed: %@ — flushing", r.error);
        [r flush];
    }
    if (r.requiresFlushToResumeDecoding) {
        SCLogWarn(@"video", @"video renderer requires flush to resume decoding — flushing");
        [r flush];
    }
    if (!r.isReadyForMoreMediaData) {
        // The renderer's readiness hint covers only a few frames, but holding frames for the
        // playout delay (needed for A/V sync) can take more. isReadyForMoreMediaData is
        // advisory, so enqueue anyway; only drop if the timeline is not moving or the frame
        // is absurdly far ahead (bounds what the renderer can hold).
        double ahead = _dAnchored && CMTIME_IS_NUMERIC(pts) ? CMTimeGetSeconds(pts) - CMTimeGetSeconds(_sync.currentTime) : 0;
        if (_sync.rate == 0 || ahead > kMaxVideoAhead) { _dVideoDropsRenderer++; return; }
        _dVideoOverQueued++;
    }
    // A frame the renderer holds until its render time keeps a buffer of capture's (small) pool
    // in use; held for the playout delay that can run the pool dry (capture drops). Frames that
    // will be shown more than kCaptureHoldWithoutCopy from now are copied into an app-owned pool
    // and capture's buffer is released at once. If copying fails, the original is queued.
    double ahead = _dAnchored && CMTIME_IS_NUMERIC(pts) && _sync.rate != 0 ? CMTimeGetSeconds(pts) - CMTimeGetSeconds(_sync.currentTime) : 0;
    CMSampleBufferRef copy = ahead > kCaptureHoldWithoutCopy ? [self copyVideoSampleToOwnPool:sb] : NULL;
    [r enqueueSampleBuffer:copy ?: sb];
    if (copy) CFRelease(copy);
}

/// Uncompressed formats whose planes are plain rows of bytesPerRow × height; returns the plane
/// count (1 = not planar), 0 for anything else. Compressed formats (&8v0, &BGA, -8v0 …) report
/// bytesPerRow × height far larger than their allocation, so a row copy would overrun.
static size_t SCCopyablePlaneCount(OSType fmt) {
    switch (fmt) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:      // 420v
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:       // 420f
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:     // x420
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:      // xf20
            return 2;
        case kCVPixelFormatType_420YpCbCr8Planar:                  // y420
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange:         // f420
            return 3;
        case kCVPixelFormatType_32BGRA:
        case kCVPixelFormatType_32ARGB:
        case kCVPixelFormatType_422YpCbCr8:                        // 2vuy
        case kCVPixelFormatType_422YpCbCr8_yuvs:                   // yuvs
        case kCVPixelFormatType_ARGB2101010LEPacked:               // l10r
            return 1;
        default:
            return 0;
    }
}

/// YES if every plane's bytesPerRow × rows lies inside the buffer's memory (the IOSurface
/// allocation, or CVPixelBufferGetDataSize for a non-IOSurface buffer). Base address locked.
static BOOL SCPlanesInsideAllocation(CVPixelBufferRef pb, size_t planes) {
    BOOL planar = CVPixelBufferIsPlanar(pb);
    IOSurfaceRef surf = CVPixelBufferGetIOSurface(pb);
    uintptr_t lo = 0, hi = 0; size_t total = 0;
    if (surf) {
        lo = (uintptr_t)IOSurfaceGetBaseAddress(surf);
        size_t alloc = IOSurfaceGetAllocSize(surf);
        if (!lo || !alloc || lo + alloc < lo) return NO;
        hi = lo + alloc;
    }
    for (size_t p = 0; p < planes; p++) {
        uintptr_t b = (uintptr_t)(planar ? CVPixelBufferGetBaseAddressOfPlane(pb, p) : CVPixelBufferGetBaseAddress(pb));
        size_t bpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(pb, p) : CVPixelBufferGetBytesPerRow(pb);
        size_t rows = planar ? CVPixelBufferGetHeightOfPlane(pb, p) : CVPixelBufferGetHeight(pb);
        if (!b || !bpr || !rows || bpr > SIZE_MAX / rows) return NO;
        size_t len = bpr * rows;
        if (surf) { if (b < lo || b > hi || len > hi - b) return NO; }
        else { if (total + len < total) return NO; total += len; }
    }
    if (!surf) { size_t ds = CVPixelBufferGetDataSize(pb); if (!ds || total > ds) return NO; }
    return YES;
}

static BOOL SCCopyPixelBufferPlanes(CVPixelBufferRef src, CVPixelBufferRef dst) {
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    size_t planes = SCCopyablePlaneCount(fmt);
    if (!planes || CVPixelBufferGetPixelFormatType(dst) != fmt) return NO;
    BOOL planar = planes > 1;
    if (CVPixelBufferIsPlanar(src) != planar || CVPixelBufferIsPlanar(dst) != planar) return NO;
    if (planar && (CVPixelBufferGetPlaneCount(src) != planes || CVPixelBufferGetPlaneCount(dst) != planes)) return NO;
    if (CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly) != kCVReturnSuccess) return NO;
    if (CVPixelBufferLockBaseAddress(dst, 0) != kCVReturnSuccess) { CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly); return NO; }
    BOOL ok = SCPlanesInsideAllocation(src, planes) && SCPlanesInsideAllocation(dst, planes);
    for (size_t p = 0; ok && p < planes; p++) {
        const uint8_t *s = planar ? CVPixelBufferGetBaseAddressOfPlane(src, p) : CVPixelBufferGetBaseAddress(src);
        uint8_t *d = planar ? CVPixelBufferGetBaseAddressOfPlane(dst, p) : CVPixelBufferGetBaseAddress(dst);
        size_t sbpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(src, p) : CVPixelBufferGetBytesPerRow(src);
        size_t dbpr = planar ? CVPixelBufferGetBytesPerRowOfPlane(dst, p) : CVPixelBufferGetBytesPerRow(dst);
        size_t rows = planar ? CVPixelBufferGetHeightOfPlane(src, p) : CVPixelBufferGetHeight(src);
        size_t drows = planar ? CVPixelBufferGetHeightOfPlane(dst, p) : CVPixelBufferGetHeight(dst);
        if (rows > drows) { ok = NO; break; }
        if (sbpr == dbpr) memcpy(d, s, sbpr * rows);
        else for (size_t y = 0, n = MIN(sbpr, dbpr); y < rows; y++) memcpy(d + y * dbpr, s + y * sbpr, n);
    }
    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return ok;
}

/// Same frame (pixels, buffer attachments, timing) in an IOSurface-backed buffer from our own
/// pool. NULL if the frame is not a pixel buffer in a known uncompressed format, its planes do
/// not fit its allocation, or allocation fails (the caller then queues the original).
- (CMSampleBufferRef)copyVideoSampleToOwnPool:(CMSampleBufferRef)sb CF_RETURNS_RETAINED {
    CVImageBufferRef src = CMSampleBufferGetImageBuffer(sb);
    CVPixelBufferRef dst = NULL;
    CMSampleBufferRef out = NULL;
    CMSampleTimingInfo ti;
    if (!src || CFGetTypeID(src) != CVPixelBufferGetTypeID()) goto fail;
    OSType fmt = CVPixelBufferGetPixelFormatType(src);
    if (!SCCopyablePlaneCount(fmt)) goto fail; // compressed / unknown layout: never row-copy it
    size_t w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src);
    if (!_dPool || fmt != _dPoolFmt || w != _dPoolW || h != _dPoolH) {
        if (_dPool) { CVPixelBufferPoolRelease(_dPool); _dPool = NULL; }
        if (_dPoolFD) { CFRelease(_dPoolFD); _dPoolFD = NULL; }
        NSDictionary *attrs = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(fmt), (id)kCVPixelBufferWidthKey: @(w),
                                 (id)kCVPixelBufferHeightKey: @(h), (id)kCVPixelBufferIOSurfacePropertiesKey: @{} };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL, (__bridge CFDictionaryRef)attrs, &_dPool) != kCVReturnSuccess) { _dPool = NULL; goto fail; }
        _dPoolFmt = fmt; _dPoolW = w; _dPoolH = h;
    }
    if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _dPool, &dst) != kCVReturnSuccess || !dst) goto fail;
    if (!SCCopyPixelBufferPlanes(src, dst)) goto fail;
    CVBufferPropagateAttachments(src, dst); // colour space / matrix / transfer function
    if (!_dPoolFD || !CMVideoFormatDescriptionMatchesImageBuffer(_dPoolFD, dst)) {
        if (_dPoolFD) { CFRelease(_dPoolFD); _dPoolFD = NULL; }
        if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, dst, &_dPoolFD) != noErr) { _dPoolFD = NULL; goto fail; }
    }
    if (CMSampleBufferGetSampleTimingInfo(sb, 0, &ti) != noErr) goto fail;
    if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, dst, _dPoolFD, &ti, &out) != noErr) { out = NULL; goto fail; }
    CVPixelBufferRelease(dst);
    _dVideoCopied++;
    return out;
fail:
    if (dst) CVPixelBufferRelease(dst);
    if (_dVideoCopyFailed++ == 0)
        SCLogWarn(@"video", @"could not copy a video frame into an app-owned buffer (format %@); queuing capture's buffer instead",
                  src ? SCFourCC(CVPixelBufferGetPixelFormatType(src)) : @"none");
    return NULL;
}

- (void)handleAudio:(CMSampleBufferRef)sb {
    double now = SCNow();
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    const AudioStreamBasicDescription *asbd = fd ? CMAudioFormatDescriptionGetStreamBasicDescription(fd) : NULL;
    if (asbd && memcmp(asbd, &_dASBD, sizeof(_dASBD)) != 0) {
        SCLogInfo(@"audio", @"%@ format: %@", _dFirstAudio ? @"audio" : @"initial", SCDescribeASBD(asbd));
        _dASBD = *asbd;
    }
    if (!_dFirstAudio) {
        _dFirstAudio = YES;
        [[SCLogger shared] timeline:@"first audio sample" once:NO];
        SCLogInfo(@"audio", @"first audio buffer %.3fs after session start; output: %@", now - _dArmTime,
                  SCDefaultAudioOutputDescription(NULL) ?: @"<unknown default output>");
        [self notifyFirstSample];
    }
    if (_dAudioStalled) {
        SCLogInfo(@"audio", @"audio resumed after %.1fs without samples", now - _dLastAudio);
        _dAudioStalled = NO;
    }
    _dLastAudio = now;
    _dAudioBuffers++;

    SCLevelAccumulator acc = {0};
    NSString *why = nil;
    if (SCAccumulateAudioLevels(sb, &acc, &why)) {
        _dMeterWin.sumSquares += acc.sumSquares; _dMeterWin.count += acc.count; _dMeterWin.peak = fmaxf(_dMeterWin.peak, acc.peak);
        _dStatsWin.sumSquares += acc.sumSquares; _dStatsWin.count += acc.count; _dStatsWin.peak = fmaxf(_dStatsWin.peak, acc.peak);
    } else if (!_dMeterWarned) {
        _dMeterWarned = YES;
        SCLogWarn(@"audio", @"level meter unavailable for this format: %@", why);
    }

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    CMTime dur = CMSampleBufferGetDuration(sb);
    if (!CMTIME_IS_NUMERIC(dur) && asbd && asbd->mSampleRate > 0)
        dur = CMTimeMake(CMSampleBufferGetNumSamples(sb), (int32_t)asbd->mSampleRate);
    if (CMTIME_IS_NUMERIC(pts)) {
        double lat = [self arrivalLatencyForPTS:pts];
        _dAudioLatency = SCEwma(_dAudioLatency, lat);
        SCStatAdd(&_dALat, lat);
        if (!_dAnchored) {
            [self anchorWithPTS:pts reason:@"first audio sample"];
        } else if (now - _dAnchorTime > kAnchorSettle) {
            double end = CMTimeGetSeconds(pts) + (CMTIME_IS_NUMERIC(dur) ? CMTimeGetSeconds(dur) : 0);
            double lead = end - CMTimeGetSeconds(_sync.currentTime);
            SCStatAdd(&_dALead, lead);
            // Audio lead should stay roughly at (playout delay - arrival latency). Running out (<0) means
            // the output clock is ahead of the capture clock (glitches); a growing lead means added latency.
            BOOL bad = lead < 0.0 || lead > _dDelay + 0.5;
            if (bad) { if (!_dAudioBadSince) _dAudioBadSince = now; }
            else _dAudioBadSince = 0;
            if (_dAudioBadSince && now - _dAudioBadSince > 1.0 && now - _dLastReanchor > kReanchorMinInterval) {
                [self reanchorWithPTS:pts reason:[NSString stringWithFormat:@"audio lead %.0f ms outside [0, %.0f] ms for >1s (clock drift or delivery gap)",
                                                  lead * 1000, (_dDelay + 0.5) * 1000]];
            } else {
                [self checkDelayExcessWithPTS:pts now:now];
            }
        }
    }

    AVSampleBufferAudioRenderer *r = _audioRenderer;
    if (r.status == AVQueuedSampleBufferRenderingStatusFailed) {
        SCLogError(@"audio", @"audio renderer failed: %@ — flushing", r.error);
        [r flush];
    }
    if (!r.isReadyForMoreMediaData) { _dAudioDropsRenderer++; return; }
    [r enqueueSampleBuffer:sb];
}

- (void)tick {
    double now = SCNow();
    if (_dActive) {
        // Stall checks start when startRunning has returned (a slow start is not a stall).
        if (_dRunning && !_dVideoStalled && now - _dLastVideo >= kStallSeconds) {
            _dVideoStalled = YES;
            // (No CMIO DeviceIsRunningSomewhere reading here: while our session runs it is always 1.
            // The reading that can show another process is the one logged before attach.)
            SCLogWarn(@"video", @"no frames for 3s (static screen or stall)%@", _dFirstVideo ? @"" : @" — no frame received since session start");
        }
        if (_dFirstAudio && !_dAudioStalled && now - _dLastAudio >= kStallSeconds) {
            _dAudioStalled = YES;
            SCLogWarn(@"audio", @"no audio samples for 3s (device stopped sending or stall)");
        }
        if (_dRunning && !_dFirstVideo && !_dFirstAudio && !_dNoMediaReported && now - _dRunningSince >= kNoMediaTimeout) {
            _dNoMediaReported = YES;
            uint64_t gen = _dGen;
            dispatch_async(dispatch_get_main_queue(), ^{ [self noMediaForGen:gen]; });
        }
        if (now - _dFpsWindowStart >= 1.0) {
            double dt = now - _dFpsWindowStart;
            uint64_t drops = _dVideoDropsCapture + _dVideoDropsRenderer;
            _dFps = (double)_dVideoFramesSec / dt;
            _dDropFps = (double)(drops - _dVideoDropsAtFpsWindow) / dt;
            _dVideoDropsAtFpsWindow = drops;
            _dVideoFramesSec = 0;
            _dFpsWindowStart = now;
            [self requestRendererMetrics];
        }
        if (now - _dLastStatsLog >= kStatsLogInterval) [self logStats:now];
    }
    SCCaptureStats st = {
        .fps = _dActive ? _dFps : 0,
        .shownFps = _dActive ? _dShownFps : NAN,
        .dropFps = _dActive ? _dDropFps + _dRenderLateDropFps : 0,
        .rmsDB = SCAccumulatorRMSdB(&_dMeterWin),
        .peakDB = SCAccumulatorPeakdB(&_dMeterWin),
        .active = _dActive,
        .videoStalled = _dActive && _dVideoStalled,
        .audioStalled = _dActive && _dAudioStalled,
        .videoFrames = _dVideoFrames,
        .audioBuffers = _dAudioBuffers,
    };
    memset(&_dMeterWin, 0, sizeof(_dMeterWin));
    __weak typeof(self) ws = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) s = ws;
        if (s) [s.delegate captureController:s didUpdateStats:st];
    });
}

/// Frames actually displayed (macOS 14.4+ renderer metrics), so the status shows what the user
/// sees, not just what arrived.
- (void)requestRendererMetrics {
    if (@available(macOS 14.4, *)) {
        if (_dMetricsPending || !_dFirstVideo) return;
        _dMetricsPending = YES;
        uint64_t gen = _dGen;
        __weak typeof(self) ws = self;
        [_videoRenderer loadVideoPerformanceMetricsWithCompletionHandler:^(AVVideoPerformanceMetrics *m) {
            typeof(self) s = ws;
            if (s) dispatch_async(s->_dataQueue, ^{ [s applyRendererMetrics:m gen:gen]; });
        }];
    }
}

- (void)applyRendererMetrics:(AVVideoPerformanceMetrics *)m gen:(uint64_t)gen API_AVAILABLE(macos(14.4)) {
    _dMetricsPending = NO;
    if (!_dActive || gen != _dGen) return;
    if (!m) { _dShownFps = NAN; _dRenderLateDropFps = 0; return; }
    double now = SCNow();
    NSInteger total = m.totalNumberOfFrames, dropped = m.numberOfDroppedFrames;
    if (_dMetricsTime > 0 && now > _dMetricsTime && total >= _dMetricsFrames && dropped >= _dMetricsDropped) {
        double dt = now - _dMetricsTime;
        _dShownFps = (double)((total - dropped) - (_dMetricsFrames - _dMetricsDropped)) / dt;
        _dRenderLateDropFps = (double)(dropped - _dMetricsDropped) / dt;
    } // else: first sample or counters reset by a flush; rebase
    _dMetricsFrames = total; _dMetricsDropped = dropped; _dMetricsTime = now;
}

- (void)logStats:(double)now {
    double elapsed = now - _dLastStatsLog;
    _dLastStatsLog = now;
    double avgFps = elapsed > 0 ? (double)(_dVideoFrames - _dVideoFramesAtStats) / elapsed : 0;
    _dVideoFramesAtStats = _dVideoFrames;
    SCLogInfo(@"capture", @"stats: video %.1f fps avg arriving, %@ shown (%llu frames total, %llu copied to app-owned buffers, %llu capture drops%@, "
              @"%llu renderer-not-ready drops, %llu queued beyond renderer readiness%@), audio %llu buffers (%llu renderer drops%@), level rms %.1f / peak %.1f dBFS",
              avgFps, isnan(_dShownFps) ? @"n/a" : [NSString stringWithFormat:@"%.1f fps", _dShownFps],
              _dVideoFrames, _dVideoCopied, _dVideoDropsCapture, [self dropReasonsSummary], _dVideoDropsRenderer, _dVideoOverQueued,
              _dVideoStalled ? @", STALLED" : @"",
              _dAudioBuffers, _dAudioDropsRenderer, _dAudioStalled ? @", STALLED" : @"",
              SCAccumulatorRMSdB(&_dStatsWin), SCAccumulatorPeakdB(&_dStatsWin));
    memset(&_dStatsWin, 0, sizeof(_dStatsWin));

    if (_dAnchored) {
        double aLead = SCStatAvg(&_dALead), vLead = SCStatAvg(&_dVLead);
        double aLat = SCStatAvg(&_dALat), vLat = SCStatAvg(&_dVLat);
        NSString *drift = @"n/a";
        if (!isnan(aLead)) {
            if (!_dHaveDriftBaseline) { _dHaveDriftBaseline = YES; _dDriftBaseline = aLead; _dDriftBaselineTime = now; drift = @"baseline set"; }
            else if (now - _dDriftBaselineTime > 1) drift = [NSString stringWithFormat:@"%+.2f ms/min", (aLead - _dDriftBaseline) * 1000 / ((now - _dDriftBaselineTime) / 60.0)];
        }
        // A/V offset at render: both streams share one timeline, so a frame is shown late (relative
        // to its audio) only when it arrives after its render time, i.e. negative video lead.
        double renderOffset = isnan(vLead) ? NAN : fmax(0, -vLead);
        SCLogInfo(@"sync", @"a/v: playout delay %.0f ms; audio lead avg %.0f ms [%.0f..%.0f]; video lead avg %.0f ms [%.0f..%.0f]; "
                  @"arrival latency audio %.1f ms / video %.1f ms (source skew video-audio %+.1f ms); render offset (video behind audio) %.0f ms; "
                  @"audio-lead drift %@; re-anchors %u; sync rate %.2f",
                  _dDelay * 1000, aLead * 1000, _dALead.min * 1000, _dALead.max * 1000,
                  vLead * 1000, _dVLead.min * 1000, _dVLead.max * 1000,
                  aLat * 1000, vLat * 1000, (vLat - aLat) * 1000, renderOffset * 1000, drift, _dReanchors, _sync.rate);
        [self resetSyncStats];
    }
}

@end
