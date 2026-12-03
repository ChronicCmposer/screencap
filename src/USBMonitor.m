#import "USBMonitor.h"
#import "Logger.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/usb/IOUSBLib.h>

static const uint16_t kSCAppleVendorID = 0x05ac;
static const double kReenumerationWindow = 15.0; // s between removal and re-arrival at the same location

@implementation SCUSBDeviceInfo
- (BOOL)looksLikeIOSDevice {
    if ((self.productID & 0xFF00) == 0x1200) return YES;
    for (NSString *n in @[ @"iPhone", @"iPad", @"iPod" ])
        if ([self.name rangeOfString:n options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    return NO;
}
- (NSString *)summary {
    return [NSString stringWithFormat:@"\"%@\" vid=0x%04x pid=0x%04x location=0x%08x serial=%@ currentConfig=%@ numConfigs=%@ regID=0x%llx%@",
            self.name ?: @"?", self.vendorID, self.productID, self.locationID, self.serial ?: @"-",
            self.currentConfiguration ?: @"?", self.numConfigurations ?: @"?",
            (unsigned long long)self.registryID, self.looksLikeIOSDevice ? @" (iOS device)" : @""];
}
@end

static id SCRegProp(io_service_t s, NSString *key) {
    CFTypeRef v = IORegistryEntryCreateCFProperty(s, (__bridge CFStringRef)key, kCFAllocatorDefault, 0);
    return v ? CFBridgingRelease(v) : nil;
}

static SCUSBDeviceInfo *SCInfoForService(io_service_t s) {
    SCUSBDeviceInfo *i = [SCUSBDeviceInfo new];
    uint64_t rid = 0;
    IORegistryEntryGetRegistryEntryID(s, &rid);
    i.registryID = rid;
    i.name = SCRegProp(s, @kUSBProductString);
    if (!i.name) {
        io_name_t n = {0};
        if (IORegistryEntryGetName(s, n) == KERN_SUCCESS) i.name = @(n);
    }
    i.vendorID = [SCRegProp(s, @kUSBVendorID) unsignedShortValue];
    i.productID = [SCRegProp(s, @kUSBProductID) unsignedShortValue];
    i.locationID = [SCRegProp(s, @kUSBDevicePropertyLocationID) unsignedIntValue];
    i.serial = SCRegProp(s, @kUSBSerialNumberString);
    i.currentConfiguration = SCRegProp(s, @"kUSBCurrentConfiguration");
    i.numConfigurations = SCRegProp(s, @"bNumConfigurations");
    i.timestamp = SCNow();
    return i;
}

@interface SCUSBMonitor ()
- (void)handleArrivals:(io_iterator_t)it initial:(BOOL)initial;
- (void)handleRemovals:(io_iterator_t)it;
@end

static void SCUSBArrived(void *refcon, io_iterator_t it) {
    [(__bridge SCUSBMonitor *)refcon handleArrivals:it initial:NO];
}
static void SCUSBTerminated(void *refcon, io_iterator_t it) {
    [(__bridge SCUSBMonitor *)refcon handleRemovals:it];
}

@implementation SCUSBMonitor {
    IONotificationPortRef _port;
    io_iterator_t _addedIter, _removedIter;
    NSMutableDictionary<NSNumber *, SCUSBDeviceInfo *> *_present;       // registryID -> info
    NSMutableDictionary<NSNumber *, SCUSBDeviceInfo *> *_recentlyRemoved; // locationID -> info
}

- (BOOL)start:(NSError **)error {
    NSAssert(NSThread.isMainThread, @"main thread only");
    if (_port) return YES;
    _present = [NSMutableDictionary dictionary];
    _recentlyRemoved = [NSMutableDictionary dictionary];
    _port = IONotificationPortCreate(kIOMainPortDefault);
    if (!_port) {
        if (error) *error = [NSError errorWithDomain:NSMachErrorDomain code:KERN_FAILURE
                                            userInfo:@{ NSLocalizedDescriptionKey: @"IONotificationPortCreate failed" }];
        return NO;
    }
    IONotificationPortSetDispatchQueue(_port, dispatch_get_main_queue());

    NSMutableDictionary *match = (__bridge_transfer NSMutableDictionary *)IOServiceMatching("IOUSBHostDevice");
    // A bare idVendor key is ignored by USB family matching unless idProduct is also given
    // (USB "Common Class" matching rules), so match it as a plain registry property instead.
    match[@kIOPropertyMatchKey] = @{ @kUSBVendorID: @(kSCAppleVendorID) };

    // Each IOServiceAddMatchingNotification consumes one reference to the dictionary.
    kern_return_t kr = IOServiceAddMatchingNotification(_port, kIOFirstMatchNotification,
                                                        (__bridge_retained CFDictionaryRef)match,
                                                        SCUSBArrived, (__bridge void *)self, &_addedIter);
    if (kr != KERN_SUCCESS) {
        SCLogError(@"usb", @"IOServiceAddMatchingNotification(first match) failed: 0x%x", kr);
        if (error) *error = [NSError errorWithDomain:NSMachErrorDomain code:kr userInfo:nil];
        [self stop];
        return NO;
    }
    kr = IOServiceAddMatchingNotification(_port, kIOTerminatedNotification,
                                          (__bridge_retained CFDictionaryRef)match,
                                          SCUSBTerminated, (__bridge void *)self, &_removedIter);
    if (kr != KERN_SUCCESS) {
        SCLogError(@"usb", @"IOServiceAddMatchingNotification(terminated) failed: 0x%x", kr);
        if (error) *error = [NSError errorWithDomain:NSMachErrorDomain code:kr userInfo:nil];
        [self stop];
        return NO;
    }
    SCLogInfo(@"usb", @"watching IOUSBHostDevice with idVendor=0x%04x (first-match + terminated notifications)", kSCAppleVendorID);
    // Draining the iterators arms the notifications; the first-match iterator
    // also yields devices that are already attached.
    [self handleArrivals:_addedIter initial:YES];
    [self handleRemovals:_removedIter];
    _initialDeviceCount = _present.count;
    SCLogInfo(@"usb", @"%lu Apple USB device(s) present at start", (unsigned long)_initialDeviceCount);
    return YES;
}

- (void)stop {
    if (_addedIter) { IOObjectRelease(_addedIter); _addedIter = 0; }
    if (_removedIter) { IOObjectRelease(_removedIter); _removedIter = 0; }
    if (_port) { IONotificationPortDestroy(_port); _port = NULL; }
}

- (void)dealloc { [self stop]; }

- (NSUInteger)presentDeviceCount { return _present.count; }

- (void)handleArrivals:(io_iterator_t)it initial:(BOOL)initial {
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        SCUSBDeviceInfo *info = SCInfoForService(s);
        _present[@(info.registryID)] = info;
        SCLogInfo(@"usb", @"%@: %@", initial ? @"present" : @"ARRIVED", info.summary);

        SCUSBDeviceInfo *prev = _recentlyRemoved[@(info.locationID)];
        if (!initial && prev && info.timestamp - prev.timestamp < kReenumerationWindow) {
            SCLogInfo(@"usb", @"re-enumerated at location 0x%08x after %.2fs gap: pid 0x%04x->0x%04x, config %@->%@, numConfigs %@->%@%@",
                      info.locationID, info.timestamp - prev.timestamp, prev.productID, info.productID,
                      prev.currentConfiguration ?: @"?", info.currentConfiguration ?: @"?",
                      prev.numConfigurations ?: @"?", info.numConfigurations ?: @"?",
                      info.looksLikeIOSDevice ? @" (consistent with screen-capture mode switch)" : @"");
        }
        [_recentlyRemoved removeObjectForKey:@(info.locationID)];

        // The host may set the configuration after first match; re-read once it settles.
        IOObjectRetain(s);
        NSNumber *firstConfig = info.currentConfiguration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSNumber *cfg = SCRegProp(s, @"kUSBCurrentConfiguration");
            NSNumber *num = SCRegProp(s, @"bNumConfigurations");
            if (cfg && ![cfg isEqual:firstConfig]) {
                SCLogInfo(@"usb", @"\"%@\" location 0x%08x: current configuration now %@ (of %@)", info.name, info.locationID, cfg, num ?: @"?");
                info.currentConfiguration = cfg;
                if (num) info.numConfigurations = num;
            }
            IOObjectRelease(s);
        });
        IOObjectRelease(s);
        if (self.arrivalHandler) self.arrivalHandler(info, initial);
    }
}

- (void)handleRemovals:(io_iterator_t)it {
    io_service_t s;
    while ((s = IOIteratorNext(it))) {
        uint64_t rid = 0;
        IORegistryEntryGetRegistryEntryID(s, &rid);
        SCUSBDeviceInfo *info = _present[@(rid)] ?: SCInfoForService(s);
        [_present removeObjectForKey:@(rid)];
        double now = SCNow();
        SCLogInfo(@"usb", @"REMOVED: %@ (was present %.2fs)", info.summary, now - info.timestamp);
        SCUSBDeviceInfo *removed = [SCUSBDeviceInfo new];
        removed.name = info.name; removed.vendorID = info.vendorID; removed.productID = info.productID;
        removed.locationID = info.locationID; removed.serial = info.serial; removed.registryID = info.registryID;
        removed.currentConfiguration = info.currentConfiguration; removed.numConfigurations = info.numConfigurations;
        removed.timestamp = now;
        _recentlyRemoved[@(info.locationID)] = removed;
        IOObjectRelease(s);
        if (self.removalHandler) self.removalHandler(removed);
    }
}

@end
