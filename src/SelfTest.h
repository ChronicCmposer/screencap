// Headless --selftest (Q19). Returns the process exit code: 0 iff every
// non-device step passed. Device presence never affects the result.
#import "Logger.h"

int SCRunSelfTest(SCLogLevel level);
