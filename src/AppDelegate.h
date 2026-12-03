// Window + wiring: video on top, control strip (device picker, volume, mute,
// level meter, fps/status), log panel at the bottom of a resizable split view.
#import <Cocoa/Cocoa.h>
#import "Logger.h"

@interface SCAppDelegate : NSObject <NSApplicationDelegate>
- (instancetype)initWithLogLevel:(SCLogLevel)level;
@end
