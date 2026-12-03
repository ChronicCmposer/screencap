// IOKit watcher for Apple (vendor 0x05ac) USB devices. Logs arrivals/removals,
// detects re-enumeration at the same location ID (the screen-capture
// configuration switch) and reports the current configuration.
#import <Foundation/Foundation.h>

@interface SCUSBDeviceInfo : NSObject
@property (nonatomic) uint64_t registryID;
@property (nonatomic, copy) NSString *name;
@property (nonatomic) uint16_t vendorID;
@property (nonatomic) uint16_t productID;
@property (nonatomic) uint32_t locationID;
@property (nonatomic, copy) NSString *serial;
@property (nonatomic, strong) NSNumber *currentConfiguration; // kUSBCurrentConfiguration, may be nil
@property (nonatomic, strong) NSNumber *numConfigurations;    // bNumConfigurations, may be nil
@property (nonatomic) double timestamp;                       // SCNow() when seen
/// Heuristic: Apple product ID 0x12xx (iPhone/iPad/iPod) or name mentions iPhone/iPad/iPod.
@property (nonatomic, readonly) BOOL looksLikeIOSDevice;
- (NSString *)summary;
@end

@interface SCUSBMonitor : NSObject
/// Called on the main queue. initial=YES for devices already present at -start.
@property (nonatomic, copy) void (^arrivalHandler)(SCUSBDeviceInfo *info, BOOL initial);
@property (nonatomic, copy) void (^removalHandler)(SCUSBDeviceInfo *info);
@property (nonatomic, readonly) NSUInteger initialDeviceCount;
/// Apple USB devices currently present (updated by the notifications; main thread).
@property (nonatomic, readonly) NSUInteger presentDeviceCount;
/// Registers first-match + terminated notifications. Must be called on the main thread.
- (BOOL)start:(NSError **)error;
- (void)stop;
@end
