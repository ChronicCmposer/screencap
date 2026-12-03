// CoreMediaIO / AVFoundation / CoreAudio helpers: screen-capture opt-in, iOS
// device identification via the CMIO DAL plug-in bundle ID, device and format
// descriptions, TCC status and the default audio output device.
#import <AVFoundation/AVFoundation.h>
#import <CoreMediaIO/CMIOHardware.h>
#import <CoreAudio/CoreAudio.h>

extern NSString *const SCIOSScreenCapturePlugInBundleID; // com.apple.cmio.DAL.iOSScreenCapture

/// Sets kCMIOHardwarePropertyAllowScreenCaptureDevices = 1 on the CMIO system
/// object and reads it back. Returns the set status; *readBack receives the
/// value read back (or -1 if the read failed).
OSStatus SCAllowScreenCaptureDevices(int *readBack);

/// UID -> CMIO device ('duid') -> plug-in ('plug') -> bundle ID ('piid'). nil if any step fails.
NSString *SCPlugInBundleIDForUID(NSString *uid);
NSString *SCPlugInBundleIDForDevice(AVCaptureDevice *device);
BOOL SCIsIOSDevice(AVCaptureDevice *device);

/// Built-in + external devices that deliver video or muxed media (iOS devices are muxed).
NSArray<AVCaptureDevice *> *SCDiscoverAllDevices(void);

NSString *SCFourCC(UInt32 code);
NSString *SCDeviceSummary(AVCaptureDevice *device);
NSString *SCFormatSummary(AVCaptureDeviceFormat *format);
/// Logs summary + every format under the given tag.
void SCLogDeviceDetails(AVCaptureDevice *device, NSString *tag, NSString *prefix);

/// Raw CMIO device list: array of dicts {id, name, uid, plugin, alive, running}.
/// nil if the list could not be read (retried if it changed size mid-read); callers
/// should keep their previous list rather than treat that as "all devices removed".
NSArray<NSDictionary *> *SCCMIODevices(void);
/// kCMIODevicePropertyDeviceIsRunningSomewhere for the CMIO device with this UID:
/// 1 = some process (possibly us) is running it, 0 = not, -1 = unknown. Unlike
/// AVCaptureDevice.inUseByAnotherApplication this does report QuickTime holding an iPhone.
int SCCMIORunningSomewhereForUID(NSString *uid);
void SCLogCMIODevices(NSString *prefix);

NSString *SCAuthStatusString(AVAuthorizationStatus status);
void SCLogAuthorizationStatus(void);

/// "name (uid=..., 48000 Hz)" of the system default output device, nil on failure.
NSString *SCDefaultAudioOutputDescription(OSStatus *outErr);
