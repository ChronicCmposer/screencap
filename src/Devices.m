#import "Devices.h"
#import "Logger.h"

NSString *const SCIOSScreenCapturePlugInBundleID = @"com.apple.cmio.DAL.iOSScreenCapture";

static CMIOObjectPropertyAddress SCAddr(CMIOObjectPropertySelector sel) {
    return (CMIOObjectPropertyAddress){ sel, kCMIOObjectPropertyScopeGlobal, kCMIOObjectPropertyElementMain };
}

OSStatus SCAllowScreenCaptureDevices(int *readBack) {
    CMIOObjectPropertyAddress addr = SCAddr(kCMIOHardwarePropertyAllowScreenCaptureDevices);
    UInt32 allow = 1;
    OSStatus err = CMIOObjectSetPropertyData(kCMIOObjectSystemObject, &addr, 0, NULL, sizeof(allow), &allow);
    if (readBack) {
        UInt32 value = 0, used = 0;
        OSStatus rerr = CMIOObjectGetPropertyData(kCMIOObjectSystemObject, &addr, 0, NULL, sizeof(value), &used, &value);
        *readBack = (rerr == noErr) ? (int)value : -1;
    }
    return err;
}

static CMIODeviceID SCCMIODeviceForUID(NSString *uidString) {
    if (!uidString) return kCMIOObjectUnknown;
    CFStringRef uid = (__bridge CFStringRef)uidString;
    CMIODeviceID dev = kCMIOObjectUnknown;
    AudioValueTranslation t = { &uid, sizeof(uid), &dev, sizeof(dev) };
    CMIOObjectPropertyAddress addr = SCAddr(kCMIOHardwarePropertyDeviceForUID);
    UInt32 used = 0;
    if (CMIOObjectGetPropertyData(kCMIOObjectSystemObject, &addr, 0, NULL, sizeof(t), &used, &t) != noErr) return kCMIOObjectUnknown;
    return dev;
}

static NSString *SCCMIOStringProperty(CMIOObjectID obj, CMIOObjectPropertySelector sel) {
    CMIOObjectPropertyAddress addr = SCAddr(sel);
    CFStringRef s = NULL;
    UInt32 used = 0;
    if (CMIOObjectGetPropertyData(obj, &addr, 0, NULL, sizeof(s), &used, &s) != noErr || !s) return nil;
    return (__bridge_transfer NSString *)s;
}

static UInt32 SCCMIOUInt32Property(CMIOObjectID obj, CMIOObjectPropertySelector sel, BOOL *ok) {
    CMIOObjectPropertyAddress addr = SCAddr(sel);
    UInt32 v = 0, used = 0;
    OSStatus err = CMIOObjectGetPropertyData(obj, &addr, 0, NULL, sizeof(v), &used, &v);
    if (ok) *ok = (err == noErr);
    return v;
}

static NSString *SCPlugInBundleIDForCMIODevice(CMIODeviceID dev) {
    if (dev == kCMIOObjectUnknown) return nil;
    BOOL ok = NO;
    CMIOObjectID plugIn = SCCMIOUInt32Property(dev, kCMIODevicePropertyPlugIn, &ok);
    if (!ok || plugIn == kCMIOObjectUnknown) return nil;
    return SCCMIOStringProperty(plugIn, kCMIOPlugInPropertyBundleID);
}

NSString *SCPlugInBundleIDForUID(NSString *uid) {
    return SCPlugInBundleIDForCMIODevice(SCCMIODeviceForUID(uid));
}

NSString *SCPlugInBundleIDForDevice(AVCaptureDevice *device) {
    return SCPlugInBundleIDForUID(device.uniqueID);
}

BOOL SCIsIOSDevice(AVCaptureDevice *device) {
    return [SCPlugInBundleIDForDevice(device) isEqualToString:SCIOSScreenCapturePlugInBundleID];
}

NSArray<AVCaptureDevice *> *SCDiscoverAllDevices(void) {
    NSArray<AVCaptureDeviceType> *types = @[ AVCaptureDeviceTypeBuiltInWideAngleCamera, AVCaptureDeviceTypeExternal ];
    AVCaptureDeviceDiscoverySession *ds =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types
                                                               mediaType:nil
                                                                position:AVCaptureDevicePositionUnspecified];
    NSMutableArray *result = [NSMutableArray array];
    for (AVCaptureDevice *d in ds.devices) {
        if ([d hasMediaType:AVMediaTypeMuxed] || [d hasMediaType:AVMediaTypeVideo]) [result addObject:d];
    }
    return result;
}

NSString *SCFourCC(UInt32 c) {
    char s[5] = { (char)(c >> 24), (char)(c >> 16), (char)(c >> 8), (char)c, 0 };
    for (int i = 0; i < 4; i++) if (s[i] < 32 || s[i] > 126) return [NSString stringWithFormat:@"0x%08x", (unsigned)c];
    return [NSString stringWithFormat:@"'%s'", s];
}

NSString *SCDeviceSummary(AVCaptureDevice *d) {
    NSString *plugin = SCPlugInBundleIDForDevice(d);
    NSString *media = [d hasMediaType:AVMediaTypeMuxed] ? @"muxed" : ([d hasMediaType:AVMediaTypeVideo] ? @"video" : @"other");
    return [NSString stringWithFormat:@"\"%@\" uid=%@ model=%@ manufacturer=%@ transport=%@ media=%@ plugIn=%@ isConnected=%d isSuspended=%d inUseByAnotherApp=%d",
            d.localizedName, d.uniqueID, d.modelID, d.manufacturer, SCFourCC((UInt32)d.transportType), media,
            plugin ?: @"<unknown>", d.isConnected, d.isSuspended, d.isInUseByAnotherApplication];
}

NSString *SCFormatSummary(AVCaptureDeviceFormat *f) {
    CMFormatDescriptionRef desc = f.formatDescription;
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@/%@", f.mediaType,
                          desc ? SCFourCC(CMFormatDescriptionGetMediaSubType(desc)) : @"?"];
    if (desc && CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Video) {
        CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(desc);
        [s appendFormat:@" %dx%d", dim.width, dim.height];
    }
    NSMutableArray *rates = [NSMutableArray array];
    for (AVFrameRateRange *r in f.videoSupportedFrameRateRanges)
        [rates addObject:[NSString stringWithFormat:@"%.0f-%.0f", r.minFrameRate, r.maxFrameRate]];
    if (rates.count) [s appendFormat:@" fps{%@}", [rates componentsJoinedByString:@","]];
    return s;
}

void SCLogDeviceDetails(AVCaptureDevice *d, NSString *tag, NSString *prefix) {
    SCLogInfo(tag, @"%@: %@", prefix, SCDeviceSummary(d));
    NSArray *formats = d.formats;
    SCLogInfo(tag, @"%@: %lu format(s), active: %@", prefix, (unsigned long)formats.count,
              d.activeFormat ? SCFormatSummary(d.activeFormat) : @"none");
    NSUInteger i = 0;
    for (AVCaptureDeviceFormat *f in formats) SCLogInfo(tag, @"%@:   format[%lu] %@", prefix, (unsigned long)i++, SCFormatSummary(f));
}

NSArray<NSDictionary *> *SCCMIODevices(void) {
    CMIOObjectPropertyAddress addr = SCAddr(kCMIOHardwarePropertyDevices);
    CMIODeviceID *ids = NULL;
    UInt32 n = 0;
    BOOL ok = NO;
    // The list can change between the size query and the read; retry a few times.
    for (int attempt = 0; attempt < 3 && !ok; attempt++) {
        UInt32 size = 0, used = 0;
        if (CMIOObjectGetPropertyDataSize(kCMIOObjectSystemObject, &addr, 0, NULL, &size) != noErr) continue;
        if (size == 0) { n = 0; ok = YES; break; }
        size += 4 * sizeof(CMIODeviceID); // slack for a device added in between
        free(ids);
        ids = calloc(size / sizeof(CMIODeviceID), sizeof(CMIODeviceID));
        if (CMIOObjectGetPropertyData(kCMIOObjectSystemObject, &addr, 0, NULL, size, &used, ids) != noErr || used > size) continue;
        n = used / sizeof(CMIODeviceID);
        ok = YES;
    }
    if (!ok) { free(ids); return nil; }
    NSMutableArray *out = [NSMutableArray array];
    for (UInt32 i = 0; i < n; i++) {
        BOOL aliveOK = NO, runOK = NO;
        UInt32 alive = SCCMIOUInt32Property(ids[i], kCMIODevicePropertyDeviceIsAlive, &aliveOK);
        UInt32 running = SCCMIOUInt32Property(ids[i], kCMIODevicePropertyDeviceIsRunningSomewhere, &runOK);
        [out addObject:@{
            @"id": @(ids[i]),
            @"name": SCCMIOStringProperty(ids[i], kCMIOObjectPropertyName) ?: @"?",
            @"uid": SCCMIOStringProperty(ids[i], kCMIODevicePropertyDeviceUID) ?: @"?",
            @"plugin": SCPlugInBundleIDForCMIODevice(ids[i]) ?: @"?",
            @"alive": aliveOK ? @(alive) : @(-1),
            @"running": runOK ? @(running) : @(-1),
        }];
    }
    free(ids);
    return out;
}

int SCCMIORunningSomewhereForUID(NSString *uid) {
    CMIODeviceID dev = SCCMIODeviceForUID(uid);
    if (dev == kCMIOObjectUnknown) return -1;
    BOOL ok = NO;
    UInt32 v = SCCMIOUInt32Property(dev, kCMIODevicePropertyDeviceIsRunningSomewhere, &ok);
    return ok ? (int)(v != 0) : -1;
}

void SCLogCMIODevices(NSString *prefix) {
    NSArray *devs = SCCMIODevices();
    if (!devs) { SCLogWarn(@"cmio", @"%@: CMIO device list could not be read", prefix); return; }
    SCLogInfo(@"cmio", @"%@: %lu CMIO device(s)", prefix, (unsigned long)devs.count);
    for (NSDictionary *d in devs) {
        BOOL ios = [d[@"plugin"] isEqualToString:SCIOSScreenCapturePlugInBundleID];
        SCLogInfo(@"cmio", @"%@:   cmio#%@ \"%@\" uid=%@ plugIn=%@%@ alive=%@ runningSomewhere=%@", prefix,
                  d[@"id"], d[@"name"], d[@"uid"], d[@"plugin"], ios ? @" (iOS screen capture)" : @"",
                  d[@"alive"], d[@"running"]);
    }
}

NSString *SCAuthStatusString(AVAuthorizationStatus s) {
    switch (s) {
        case AVAuthorizationStatusNotDetermined: return @"notDetermined";
        case AVAuthorizationStatusRestricted: return @"restricted";
        case AVAuthorizationStatusDenied: return @"denied";
        case AVAuthorizationStatusAuthorized: return @"authorized";
    }
    return [NSString stringWithFormat:@"unknown(%ld)", (long)s];
}

void SCLogAuthorizationStatus(void) {
    SCLogInfo(@"app", @"TCC: camera=%@ microphone=%@",
              SCAuthStatusString([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]),
              SCAuthStatusString([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio]));
}

NSString *SCDefaultAudioOutputDescription(OSStatus *outErr) {
    AudioObjectPropertyAddress a = { kAudioHardwarePropertyDefaultOutputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 size = sizeof(dev);
    OSStatus err = AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, NULL, &size, &dev);
    if (outErr) *outErr = err;
    if (err != noErr || dev == kAudioObjectUnknown) {
        if (outErr && err == noErr) *outErr = kAudioHardwareBadDeviceError;
        return nil;
    }
    CFStringRef name = NULL, uid = NULL;
    size = sizeof(name);
    a.mSelector = kAudioObjectPropertyName;
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &name);
    size = sizeof(uid);
    a.mSelector = kAudioDevicePropertyDeviceUID;
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &uid);
    Float64 rate = 0;
    size = sizeof(rate);
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &size, &rate);
    NSString *n = name ? (__bridge_transfer NSString *)name : @"?";
    NSString *u = uid ? (__bridge_transfer NSString *)uid : @"?";
    return [NSString stringWithFormat:@"\"%@\" (deviceID=%u uid=%@ nominalRate=%.0f Hz)", n, (unsigned)dev, u, rate];
}
