// Owns device discovery for iOS screen-capture devices, the AVCaptureSession
// (muxed iOS device -> video + audio data outputs), rendering through an
// AVSampleBufferRenderSynchronizer, fps / stall / level metering, A/V drift
// logging and auto-reattach with retry backoff.
//
// Threading:
//   main queue     - device list, target selection, attach state machine, delegate calls
//   _discoveryQueue - AVCaptureDevice discovery + CMIO lookups (results applied on main)
//   _sessionQueue  - AVCaptureSession configuration / startRunning / stopRunning (blocking)
//   _dataQueue     - sample buffer callbacks, renderers, synchronizer, stats timer
#import <AVFoundation/AVFoundation.h>

@class SCCaptureController, SCUSBDeviceInfo;

typedef struct {
    double fps;          // frames arriving per second
    double shownFps;     // frames displayed per second (renderer metrics, macOS 14.4+); NAN if unknown
    double dropFps;      // frames dropped per second (capture, renderer-not-ready, renderer-late)
    double rmsDB;        // last ~100 ms; -INFINITY when no audio arrived
    double peakDB;
    BOOL active;         // a session is armed
    BOOL videoStalled;
    BOOL audioStalled;
    uint64_t videoFrames;
    uint64_t audioBuffers;
} SCCaptureStats;

@protocol SCCaptureControllerDelegate <NSObject>
- (void)captureControllerStatusDidChange:(SCCaptureController *)controller;
- (void)captureController:(SCCaptureController *)controller didUpdateStats:(SCCaptureStats)stats;
/// The captured video's pixel dimensions changed (first frame of a session, rotation, another
/// device). Main thread; also readable as -videoDimensions.
- (void)captureControllerVideoDimensionsDidChange:(SCCaptureController *)controller;
@end

/// The reattach rule (SPEC Q9/Q17): index into `captureUIDs` of the capture device to adopt
/// after the target disconnected, or -1 to ask the user. A candidate only when exactly one iOS
/// device is on USB and exactly one iOS capture device is connected, and that device is not in
/// `otherUIDsAtDisconnect` (connected beside the target for at least 2 s when it vanished).
/// The controller adopts it only once the USB devices and the capture list have been unchanged
/// for 3 s (re-checked by a timer). Pure; exposed for tests.
NSInteger SCSingleDeviceReattachIndex(NSUInteger iosUSBCount, NSArray<NSString *> *captureUIDs, NSSet<NSString *> *otherUIDsAtDisconnect);

@interface SCCaptureController : NSObject

/// Must be created on the main thread.
- (instancetype)init;

@property (nonatomic, readonly) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, weak) id<SCCaptureControllerDelegate> delegate;

// Main-thread state.
@property (nonatomic, readonly, copy) NSArray<AVCaptureDevice *> *iosDevices;
@property (nonatomic, readonly, copy) NSString *targetUID;
@property (nonatomic, readonly, copy) NSString *targetName;
@property (nonatomic, readonly) BOOL targetPresent;
@property (nonatomic, readonly, copy) NSString *status;
/// NO until -start has run and its first device discovery was applied (the picker shows
/// "Searching…" rather than "No iOS devices" until then).
@property (nonatomic, readonly) BOOL deviceListReady;
/// Pixel size of the last video frame received (any session); CGSizeZero before the first frame.
/// Kept across disconnects. Main thread.
@property (nonatomic, readonly) CGSize videoDimensions;

@property (nonatomic) float volume; // 0..1
@property (nonatomic) BOOL muted;

/// Starts observing devices (AVFoundation + CMIO + default audio output) and
/// auto-selects the first iOS device. No session is started until
/// -setCameraAccessGranted:YES (call -start first so early connection events are logged).
- (void)start;
/// Removes observers and stops the session without blocking the main thread; `done`
/// runs on the main queue once the session is torn down.
- (void)stopWithCompletion:(void (^)(void))done;
/// Result of the camera TCC request. NO => never attach; status says why.
- (void)setCameraAccessGranted:(BOOL)granted;
/// NSWorkspace sleep/wake (logged; wake resets the retry counter and re-arms a gave-up target).
- (void)systemWillSleep;
- (void)systemDidWake;
/// User picked a device in the picker.
- (void)selectDeviceWithUniqueID:(NSString *)uid;

/// USB hooks (main thread) used to detect "re-enumerated but no AVCaptureDevice appeared".
- (void)usbDeviceArrived:(SCUSBDeviceInfo *)info initial:(BOOL)initial;
- (void)usbDeviceRemoved:(SCUSBDeviceInfo *)info;
/// The IOKit USB monitor failed to start: the iOS USB count is unknown, so the single-device
/// reattach rule never fires and the status asks the user to pick (defects.4 MN5).
- (void)usbMonitoringUnavailable;

@end
