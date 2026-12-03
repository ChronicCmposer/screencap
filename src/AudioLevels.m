#import "AudioLevels.h"
#include <math.h>
#include <stdlib.h>

double SCLinearToDB(double v) { return v > 0 ? 20.0 * log10(v) : -INFINITY; }

double SCAccumulatorRMSdB(const SCLevelAccumulator *a) {
    return a->count ? SCLinearToDB(sqrt(a->sumSquares / (double)a->count)) : -INFINITY;
}

double SCAccumulatorPeakdB(const SCLevelAccumulator *a) {
    return a->count ? SCLinearToDB(a->peak) : -INFINITY;
}

NSString *SCDescribeASBD(const AudioStreamBasicDescription *d) {
    if (!d) return @"<no ASBD>";
    UInt32 f = d->mFormatFlags;
    return [NSString stringWithFormat:@"%.0f Hz, %u ch, %u-bit %@%@%@, %u bytes/frame",
            d->mSampleRate, (unsigned)d->mChannelsPerFrame, (unsigned)d->mBitsPerChannel,
            (f & kAudioFormatFlagIsFloat) ? @"float" : ((f & kAudioFormatFlagIsSignedInteger) ? @"int" : @"uint"),
            (f & kAudioFormatFlagIsNonInterleaved) ? @" non-interleaved" : @" interleaved",
            (f & kAudioFormatFlagIsBigEndian) ? @" big-endian" : @"",
            (unsigned)d->mBytesPerFrame];
}

BOOL SCAccumulateAudioLevels(CMSampleBufferRef sb, SCLevelAccumulator *acc, NSString **reason) {
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    const AudioStreamBasicDescription *asbd = fd ? CMAudioFormatDescriptionGetStreamBasicDescription(fd) : NULL;
    if (!asbd || asbd->mFormatID != kAudioFormatLinearPCM) {
        if (reason) *reason = @"not linear PCM";
        return NO;
    }
    UInt32 flags = asbd->mFormatFlags, bits = asbd->mBitsPerChannel;
    BOOL isFloat = (flags & kAudioFormatFlagIsFloat) != 0;
    if (flags & kAudioFormatFlagIsBigEndian) { if (reason) *reason = @"big-endian PCM"; return NO; }
    if (!((isFloat && bits == 32) || (!isFloat && (bits == 16 || bits == 32)))) {
        if (reason) *reason = [NSString stringWithFormat:@"unsupported sample format (%u-bit %@)", (unsigned)bits, isFloat ? @"float" : @"int"];
        return NO;
    }
    if (!isFloat && !(flags & kAudioFormatFlagIsSignedInteger)) { if (reason) *reason = @"unsigned integer PCM"; return NO; }

    size_t needed = 0;
    OSStatus st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, &needed, NULL, 0, NULL, NULL, 0, NULL);
    if (st != noErr || needed == 0) { if (reason) *reason = [NSString stringWithFormat:@"buffer list size query failed (%d)", (int)st]; return NO; }
    AudioBufferList *abl = malloc(needed);
    CMBlockBufferRef block = NULL;
    st = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(sb, NULL, abl, needed, NULL, NULL,
                                                                 kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment, &block);
    if (st != noErr) {
        free(abl);
        if (reason) *reason = [NSString stringWithFormat:@"CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer failed (%d)", (int)st];
        return NO;
    }
    double sum = 0; uint64_t n = 0; float peak = 0;
    for (UInt32 b = 0; b < abl->mNumberBuffers; b++) {
        const AudioBuffer *buf = &abl->mBuffers[b];
        if (!buf->mData) continue;
        if (isFloat) {
            const float *p = buf->mData; size_t cnt = buf->mDataByteSize / sizeof(float);
            for (size_t i = 0; i < cnt; i++) { float v = fabsf(p[i]); if (!isfinite(v)) continue; sum += (double)v * v; if (v > peak) peak = v; n++; }
        } else if (bits == 16) {
            const int16_t *p = buf->mData; size_t cnt = buf->mDataByteSize / sizeof(int16_t);
            for (size_t i = 0; i < cnt; i++) { float v = fabsf(p[i] / 32768.0f); sum += (double)v * v; if (v > peak) peak = v; }
            n += cnt;
        } else {
            const int32_t *p = buf->mData; size_t cnt = buf->mDataByteSize / sizeof(int32_t);
            for (size_t i = 0; i < cnt; i++) { float v = (float)fabs(p[i] / 2147483648.0); sum += (double)v * v; if (v > peak) peak = v; }
            n += cnt;
        }
    }
    if (block) CFRelease(block);
    free(abl);
    acc->sumSquares += sum;
    acc->count += n;
    if (peak > acc->peak) acc->peak = peak;
    return YES;
}
