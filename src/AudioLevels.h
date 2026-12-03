// Level metering from LPCM CMSampleBuffers (float32 / int16 / int32,
// interleaved or not). Pure functions so --selftest can verify the math.
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>

typedef struct {
    double sumSquares;   // over all channels' samples
    uint64_t count;      // number of samples (all channels)
    float peak;          // max |x|, full scale = 1.0
} SCLevelAccumulator;

/// Adds the samples of sb to acc. Returns NO (acc untouched) for non-LPCM or
/// unsupported layouts; *reason (optional) says why.
BOOL SCAccumulateAudioLevels(CMSampleBufferRef sb, SCLevelAccumulator *acc, NSString **reason);

/// dBFS of a linear amplitude; returns -INFINITY for 0.
double SCLinearToDB(double v);
double SCAccumulatorRMSdB(const SCLevelAccumulator *acc);
double SCAccumulatorPeakdB(const SCLevelAccumulator *acc);
NSString *SCDescribeASBD(const AudioStreamBasicDescription *asbd);
