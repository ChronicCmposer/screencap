#import "SelfTest.h"
#import "AudioLevels.h"
#import "Devices.h"
#import "SystemLogStreamer.h"
#import "USBMonitor.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/IOUSBLib.h>
#include <math.h>
#include <os/log.h>
#include <signal.h>

static void SCSpin(double seconds) {
    [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}

/// 0.1 s of a 1 kHz sine at `amp` (48 kHz, packed). Exactly 100 periods, so RMS = amp/sqrt(2).
static CMSampleBufferRef SCMakeSineBuffer(BOOL isFloat, UInt32 channels, double amp) {
    const UInt32 frames = 4800;
    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = 48000;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = (isFloat ? kAudioFormatFlagIsFloat : kAudioFormatFlagIsSignedInteger) | kAudioFormatFlagIsPacked;
    asbd.mBitsPerChannel = isFloat ? 32 : 16;
    asbd.mChannelsPerFrame = channels;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = asbd.mBytesPerPacket = (asbd.mBitsPerChannel / 8) * channels;
    size_t bytes = (size_t)frames * asbd.mBytesPerFrame;
    CMBlockBufferRef block = NULL;
    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
                                           kCMBlockBufferAssureMemoryNowFlag, &block) != noErr) return NULL;
    char *data = NULL;
    CMBlockBufferGetDataPointer(block, 0, NULL, NULL, &data);
    for (UInt32 i = 0; i < frames; i++) {
        double v = amp * sin(2 * M_PI * 1000.0 * i / 48000.0);
        for (UInt32 c = 0; c < channels; c++) {
            if (isFloat) ((float *)data)[i * channels + c] = (float)v;
            else ((int16_t *)data)[i * channels + c] = (int16_t)lrint(v * 32768.0);
        }
    }
    CMAudioFormatDescriptionRef fmt = NULL;
    CMSampleBufferRef sb = NULL;
    if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, 0, NULL, NULL, &fmt) == noErr)
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, block, fmt, frames, kCMTimeZero, NULL, &sb);
    if (fmt) CFRelease(fmt);
    CFRelease(block);
    return sb;
}

static BOOL SCCheckMeter(BOOL isFloat, UInt32 channels) {
    CMSampleBufferRef sb = SCMakeSineBuffer(isFloat, channels, 0.5);
    if (!sb) { SCLogError(@"selftest", @"meter: could not build synthetic buffer"); return NO; }
    SCLevelAccumulator acc = {0};
    NSString *why = nil;
    BOOL ok = SCAccumulateAudioLevels(sb, &acc, &why);
    CFRelease(sb);
    double rms = SCAccumulatorRMSdB(&acc), peak = SCAccumulatorPeakdB(&acc);
    // amp 0.5 => peak -6.02 dBFS, rms -9.03 dBFS
    BOOL good = ok && fabs(peak + 6.02) < 0.1 && fabs(rms + 9.03) < 0.1;
    SCLOG_(good ? SCLogLevelInfo : SCLogLevelError, @"selftest", @"meter (%@ %u ch): rms %.2f dBFS, peak %.2f dBFS (expect -9.03 / -6.02)%@",
           isFloat ? @"float32" : @"int16", (unsigned)channels, rms, peak, ok ? @"" : [@" — " stringByAppendingString:why ?: @"?"]);
    return good;
}

/// Independent count of Apple (0x05ac) IOUSBHostDevice services: walks *all* USB host
/// devices and compares idVendor itself, so it does not depend on the property-match
/// dictionary SCUSBMonitor uses. -1 on failure.
static long SCCountAppleUSBDevicesIndependently(void) {
    io_iterator_t it = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &it) != KERN_SUCCESS) return -1;
    long n = 0;
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        CFTypeRef v = IORegistryEntryCreateCFProperty(s, CFSTR(kUSBVendorID), kCFAllocatorDefault, 0);
        if (v) { if ([(__bridge NSNumber *)v intValue] == 0x05ac) n++; CFRelease(v); }
        IOObjectRelease(s);
    }
    IOObjectRelease(it);
    return n;
}

int SCRunSelfTest(SCLogLevel level) {
    NSMutableArray<NSString *> *failures = [NSMutableArray array];
    void (^step)(NSString *, BOOL) = ^(NSString *name, BOOL ok) {
        SCLOG_(ok ? SCLogLevelInfo : SCLogLevelError, @"selftest", @"%@: %@", ok ? @"PASS" : @"FAIL", name);
        if (!ok) [failures addObject:name];
    };
    SCLogInfo(@"selftest", @"starting headless self test");

    // 1. Log file
    NSString *logPath = [SCLogger shared].logFilePath;
    step(@"log file opened", logPath != nil);

    // 2. CMIO opt-in
    SCLogAuthorizationStatus();
    [[SCLogger shared] resetTimelineOrigin];
    int readBack = -1;
    OSStatus err = SCAllowScreenCaptureDevices(&readBack);
    SCLogInfo(@"app", @"CMIO opt-in: OSStatus %d, AllowScreenCaptureDevices read back %d", (int)err, readBack);
    [[SCLogger shared] timeline:@"CMIO screen-capture opt-in" once:YES];
    step(@"CMIO screen-capture opt-in", err == noErr && readBack == 1);

    // 3. Default audio output (informational).
    OSStatus aerr = noErr;
    NSString *out = SCDefaultAudioOutputDescription(&aerr);
    SCLogInfo(@"audio", @"system default output: %@", out ?: [NSString stringWithFormat:@"<unavailable, OSStatus %d>", (int)aerr]);

    // 4. Device discovery (device presence is informational; iOS devices appear asynchronously after opt-in).
    SCSpin(1.5);
    SCLogCMIODevices(@"selftest");
    NSArray *cmioDevices = SCCMIODevices();
    step(@"CMIO device list readable", cmioDevices != nil);
    NSArray<AVCaptureDevice *> *devices = SCDiscoverAllDevices();
    NSUInteger iosCount = 0;
    for (AVCaptureDevice *d in devices) {
        BOOL ios = SCIsIOSDevice(d);
        if (ios) {
            iosCount++;
            SCLogDeviceDetails(d, @"cmio", @"selftest iOS device");
        } else {
            SCLogInfo(@"cmio", @"selftest non-iOS device (would be hidden from picker): %@", SCDeviceSummary(d));
        }
    }
    // Not a timeline milestone: the self-test only looks after a fixed 1.5 s wait.
    SCLogInfo(@"selftest", @"discovered %lu capture device(s), %lu iOS, after a fixed 1.5s wait (informational)",
              (unsigned long)devices.count, (unsigned long)iosCount);
    // Every AVCaptureDevice must map to a CMIO device with a plug-in bundle ID; a mapping
    // failure would make iOS devices invisible to the picker.
    // A device that disappears between discovery and the lookup (the iPhone's capture device
    // comes and goes around the opt-in's USB re-enumeration) is a device event, not an app
    // failure (Q19): re-check unmapped devices after a short wait and count only those still
    // present, still connected and still unmapped.
    NSMutableArray<AVCaptureDevice *> *unmapped = [NSMutableArray array];
    for (AVCaptureDevice *d in devices) if (!SCPlugInBundleIDForDevice(d)) [unmapped addObject:d];
    NSUInteger stillUnmapped = 0;
    if (unmapped.count) {
        SCSpin(0.5);
        NSSet *nowUIDs = [NSSet setWithArray:[SCDiscoverAllDevices() valueForKey:@"uniqueID"]];
        for (AVCaptureDevice *d in unmapped) {
            BOOL gone = ![nowUIDs containsObject:d.uniqueID] || !d.isConnected;
            BOOL mapped = !gone && SCPlugInBundleIDForDevice(d) != nil;
            if (gone || mapped)
                SCLogInfo(@"selftest", @"\"%@\" uid=%@ had no CMIO plug-in bundle ID at first but %@ (device event, not counted)",
                          d.localizedName, d.uniqueID, gone ? @"has since disappeared" : @"maps now");
            else stillUnmapped++;
        }
    }
    if (stillUnmapped) SCLogError(@"selftest", @"%lu present device(s) without a CMIO plug-in bundle ID", (unsigned long)stillUnmapped);
    step(@"AVCaptureDevice -> CMIO plug-in mapping", stillUnmapped == 0);

    // 5. IOKit USB watching.
    SCUSBMonitor *usb = [SCUSBMonitor new];
    __block NSUInteger iosUSB = 0;
    usb.arrivalHandler = ^(SCUSBDeviceInfo *info, BOOL initial) { (void)initial; if (info.looksLikeIOSDevice) iosUSB++; };
    NSError *uerr = nil;
    BOOL usbOK = [usb start:&uerr];
    if (!usbOK) SCLogError(@"usb", @"USB monitor failed: %@", uerr);
    long independent = SCCountAppleUSBDevicesIndependently();
    SCLogInfo(@"selftest", @"%lu Apple USB device(s) via notifications, %ld via independent registry walk, %lu look like iOS devices (counts informational)",
              (unsigned long)usb.initialDeviceCount, independent, (unsigned long)iosUSB);
    step(@"IOKit USB notifications", usbOK);
    // The notification match must find exactly the Apple devices a plain registry walk finds
    // (0 == 0 is fine on a Mac with no Apple USB devices). An iPhone re-enumerating (e.g. after
    // the opt-in) between the two reads is a device event: compare the monitor's current count
    // (kept up to date by its notifications) with a fresh walk, up to 3 times 1 s apart.
    BOOL usbMatch = usbOK && independent >= 0 && (long)usb.initialDeviceCount == independent;
    for (int attempt = 1; usbOK && !usbMatch && attempt <= 3; attempt++) {
        SCSpin(1.0);
        independent = SCCountAppleUSBDevicesIndependently();
        usbMatch = independent >= 0 && (long)usb.presentDeviceCount == independent;
        SCLogInfo(@"selftest", @"USB counts differed (device re-enumerating?); recheck %d: %lu via notifications, %ld via registry walk",
                  attempt, (unsigned long)usb.presentDeviceCount, independent);
    }
    step(@"IOKit Apple vendor matching", usbMatch);

    // 6. Level-meter math on synthetic buffers.
    step(@"audio level meter math", SCCheckMeter(YES, 1) && SCCheckMeter(NO, 2));

    // 7. System log stream: start, wait up to 2 s for the first line, then prove the ndjson
    // parser and the predicate work by emitting our own os_log event in a subsystem the
    // predicate covers (com.apple.cmio*) and waiting for it to come back parsed.
    SCSystemLogStreamer *sys = [[SCSystemLogStreamer alloc] initWithDebugLevel:level == SCLogLevelDebug];
    NSString *marker = [NSString stringWithFormat:@"screencap-selftest-marker-%d-%@", getpid(), NSUUID.UUID.UUIDString];
    sys.watchFor = marker;
    BOOL started = [sys start:nil];
    double t0 = SCNow();
    while (started && !sys.receivedFirstLine && SCNow() - t0 < 2.0) SCSpin(0.05);
    BOOL gotLine = sys.receivedFirstLine;
    SCLogInfo(@"selftest", @"log stream: started=%d firstLine=%d after %.2fs", started, gotLine, SCNow() - t0);
    step(@"system log stream (first line within 2s)", started && gotLine);
    os_log_t probe = os_log_create("com.apple.cmio.screencap-selftest", "selftest");
    double t1 = SCNow();
    while (started && !sys.sawWatchedEvent && SCNow() - t1 < 5.0) {
        os_log(probe, "%{public}s", marker.UTF8String); // repeated: events before `log` attached are lost
        SCSpin(0.2);
    }
    SCLogInfo(@"selftest", @"log stream: own marker event parsed=%d after %.2fs, %lu event(s) parsed", sys.sawWatchedEvent,
              SCNow() - t1, (unsigned long)sys.eventCount);
    step(@"system log stream ndjson parsing (own os_log event within 5s)", started && sys.sawWatchedEvent);
    [sys stop];
    SCSpin(0.1); // let the termination handler log
    step(@"system log stream child stopped", !sys.running);
    [usb stop];

    // 8. Log file written: still on disk at our path (not pruned by another instance) and
    // containing this process's banner, which is written at every --log-level.
    [[SCLogger shared] flush];
    BOOL intact = [[SCLogger shared] logFileIntact];
    NSDictionary *attrs = logPath ? [NSFileManager.defaultManager attributesOfItemAtPath:logPath error:nil] : nil;
    NSString *content = logPath ? [NSString stringWithContentsOfFile:logPath encoding:NSUTF8StringEncoding error:nil] : nil;
    BOOL fileOK = intact && attrs && [attrs fileSize] > 0 &&
                  [content containsString:[NSString stringWithFormat:@") pid %d on macOS", getpid()]]; // the [app] banner
    SCLogInfo(@"selftest", @"log file %@ (%llu bytes, intact=%d)", logPath ?: @"<none>", [attrs fileSize], intact);
    step(@"log file written", fileOK);

    if (failures.count == 0) SCLogAlways(@"selftest", @"RESULT: PASS (exit 0)");
    else SCLogError(@"selftest", @"RESULT: FAIL (%lu step(s): %@) (exit 1)", (unsigned long)failures.count, [failures componentsJoinedByString:@"; "]);
    [[SCLogger shared] flush];
    return failures.count == 0 ? 0 : 1;
}
