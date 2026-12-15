/*
 * XRG (X Resource Graph):  A system resource grapher for Mac OS X.
 * Copyright (C) 2002-2022 Gaucho Software, LLC.
 * You can view the complete license in the LICENSE file in the root
 * of the source tree.
 *
 * This program is free software; you can redistribute it and/or
 * modify it under the terms of the GNU General Public License
 * as published by the Free Software Foundation; either version 2
 * of the License, or (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place - Suite 330, Boston, MA  02111-1307, USA.
 *
 */

//
//  XRGAudioMiner.m
//

#import "XRGAudioMiner.h"
#import <CoreAudio/AudioHardwareTapping.h>
#import <CoreAudio/CATapDescription.h>

#define XRGAudioChannelCount (2)

@implementation XRGAudioMiner

- (instancetype) init {
    if ((self = [super init])) {
        captureQueue = dispatch_queue_create("com.gauchosoft.xrg.audio-capture", DISPATCH_QUEUE_SERIAL);
        audioBuffer.lock = OS_UNFAIR_LOCK_INIT;
        fftSetup = vDSP_create_fftsetup(XRGAudioFFTLog2, kFFTRadix2);
        vDSP_hann_window(fftWindow, XRGAudioFFTSize, vDSP_HANN_DENORM);
    }
    return self;
}

- (void) dealloc {
    [self stopCapture];
    if (fftSetup) vDSP_destroy_fftsetup(fftSetup);
}

- (void) startWithCompletion:(void (^)(BOOL))completion {
    dispatch_async(captureQueue, ^{
        BOOL started = NO;
        if (@available(macOS 14.2, *)) started = [self startCapture];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(started); });
    });
}

- (void) stop {
    dispatch_async(captureQueue, ^{ [self stopCapture]; });
}

- (BOOL) startCapture API_AVAILABLE(macos(14.2)) {
    if (running) return YES;
    if (!fftSetup) return NO;

    CATapDescription *tap = [[CATapDescription alloc] initStereoGlobalTapButExcludeProcesses:@[]];
    tap.name = @"XRG Audio Graph";
    tap.privateTap = YES;
    tap.muteBehavior = CATapUnmuted;

    OSStatus status = AudioHardwareCreateProcessTap(tap, &tapID);
    if (status == noErr) {
        status = [self startAggregateForTap:tap];
    }
    if (status == noErr) {
        running = YES;
        return YES;
    }
    NSLog(@"XRG Audio Graph could not start (Core Audio status %d)", (int)status);
    [self stopCapture];
    return NO;
}

- (OSStatus) startAggregateForTap:(CATapDescription *)tap API_AVAILABLE(macos(14.2)) {
    AudioStreamBasicDescription format = {0};
    UInt32 size = sizeof(format);
    AudioObjectPropertyAddress address = {
        kAudioTapPropertyFormat,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    OSStatus status = AudioObjectGetPropertyData(tapID, &address, 0, NULL, &size, &format);
    if (status != noErr) return status;
    UInt32 bytesPerFrame = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved)
        ? sizeof(float) : XRGAudioChannelCount * sizeof(float);
    if (
        format.mFormatID != kAudioFormatLinearPCM ||
        !(format.mFormatFlags & kAudioFormatFlagIsFloat) ||
        format.mBytesPerFrame != bytesPerFrame ||
        format.mChannelsPerFrame != XRGAudioChannelCount ||
        !isfinite(format.mSampleRate) ||
        format.mSampleRate < 1000
    ) {
        return kAudioDeviceUnsupportedFormatError;
    }

    os_unfair_lock_lock(&audioBuffer.lock);
    audioBuffer.sampleRate = format.mSampleRate;
    os_unfair_lock_unlock(&audioBuffer.lock);

    NSDictionary *aggregate = @{
        @kAudioAggregateDeviceNameKey: @"XRG Audio Graph",
        @kAudioAggregateDeviceUIDKey: NSUUID.UUID.UUIDString,
        @kAudioAggregateDeviceIsPrivateKey: @YES,
        @kAudioAggregateDeviceTapAutoStartKey: @NO,
        @kAudioAggregateDeviceTapListKey: @[@{
            @kAudioSubTapUIDKey: tap.UUID.UUIDString,
            @kAudioSubTapDriftCompensationKey: @YES
        }]
    };
    status = AudioHardwareCreateAggregateDevice((__bridge CFDictionaryRef)aggregate, &aggregateDeviceID);
    if (status != noErr) return status;
    // Core Audio retains the block until stopCapture destroys the IO proc.
    __unsafe_unretained XRGAudioMiner *miner = self;
    status = AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateDeviceID, NULL,
        ^(const AudioTimeStamp *now, const AudioBufferList *input, const AudioTimeStamp *inputTime,
          AudioBufferList *output, const AudioTimeStamp *outputTime) {
            [miner receiveAudio:input];
        });
    if (status != noErr) return status;
    return AudioDeviceStart(aggregateDeviceID, ioProcID);
}

- (void) stopCapture {
    if (running) AudioDeviceStop(aggregateDeviceID, ioProcID);
    if (ioProcID) AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID);
    if (aggregateDeviceID) AudioHardwareDestroyAggregateDevice(aggregateDeviceID);
    if (@available(macOS 14.2, *)) {
        if (tapID) AudioHardwareDestroyProcessTap(tapID);
    }
    running = NO;
    ioProcID = NULL;
    aggregateDeviceID = kAudioObjectUnknown;
    tapID = kAudioObjectUnknown;
    os_unfair_lock_lock(&audioBuffer.lock);
    audioBuffer.available = 0;
    audioBuffer.writeIndex = 0;
    os_unfair_lock_unlock(&audioBuffer.lock);
}

- (BOOL) readLevels:(float [XRGAudioBandCount])levels {
    os_unfair_lock_lock(&audioBuffer.lock);
    if (audioBuffer.available < XRGAudioFFTSize || lastGeneration == audioBuffer.generation) {
        os_unfair_lock_unlock(&audioBuffer.lock);
        return NO;
    }
    lastGeneration = audioBuffer.generation;
    double sampleRate = audioBuffer.sampleRate;
    unsigned writeIndex = audioBuffer.writeIndex;
    memcpy(fftFrame, audioBuffer.samples + writeIndex, (XRGAudioFFTSize - writeIndex) * sizeof(float));
    memcpy(fftFrame + XRGAudioFFTSize - writeIndex, audioBuffer.samples, writeIndex * sizeof(float));
    os_unfair_lock_unlock(&audioBuffer.lock);

    float maxSample;
    vDSP_maxmgv(fftFrame, 1, &maxSample, XRGAudioFFTSize);
    if (maxSample == 0) {
        memset(levels, 0, XRGAudioBandCount * sizeof(*levels));
        return YES;
    }

    if (bandSampleRate != sampleRate) {
        [self updateBandBinsForSampleRate:sampleRate];
    }
    vDSP_vmul(fftFrame, 1, fftWindow, 1, fftFrame, 1, XRGAudioFFTSize);
    DSPSplitComplex frequencyBins = {fftReal, fftImaginary};
    vDSP_ctoz((const DSPComplex *)fftFrame, 2, &frequencyBins, 1, XRGAudioFFTBinCount);
    vDSP_fft_zrip(fftSetup, &frequencyBins, 1, XRGAudioFFTLog2, FFT_FORWARD);
    vDSP_zvmags(&frequencyBins, 1, fftPower, 1, XRGAudioFFTBinCount);

    for (unsigned band = 0; band < XRGAudioBandCount; band++) {
        float power;
        vDSP_maxv(fftPower + bandStartBins[band], 1, &power, bandBinCounts[band]);
        float amplitude = sqrtf(power) * (2.0f / (float)XRGAudioFFTSize);
        levels[band] = [self displayLevel:amplitude];
    }
    return YES;
}

- (void) updateBandBinsForSampleRate:(double)sampleRate {
    bandSampleRate = sampleRate;
    double binWidth = sampleRate / XRGAudioFFTSize;
    double highFrequency = MIN(20000.0, (XRGAudioFFTBinCount - 1) * binWidth);
    double bandRatio = pow(highFrequency / 40.0, 1.0 / (double)XRGAudioBandCount);
    double edge = 40.0;
    for (unsigned band = 0; band < XRGAudioBandCount; band++) {
        unsigned first = MAX(1, (unsigned)round(edge / binWidth));
        edge *= bandRatio;
        unsigned end = MIN(XRGAudioFFTBinCount, MAX(first + 1, (unsigned)round(edge / binWidth)));
        bandStartBins[band] = first;
        bandBinCounts[band] = end - first;
    }
}

- (void) receiveAudio:(const AudioBufferList *)input {
    if (input->mNumberBuffers == 0) return;
    const AudioBuffer *leftBuffer = &input->mBuffers[0];
    if (!leftBuffer->mData) return;

    const float *left = leftBuffer->mData;
    const float *right;
    unsigned stride;
    unsigned frames;
    if (leftBuffer->mNumberChannels == XRGAudioChannelCount) {
        right = left + 1;
        stride = XRGAudioChannelCount;
        frames = leftBuffer->mDataByteSize / (stride * sizeof(float));
    } else if (leftBuffer->mNumberChannels == 1 && input->mNumberBuffers >= 2) {
        const AudioBuffer *rightBuffer = &input->mBuffers[1];
        if (!rightBuffer->mData || rightBuffer->mNumberChannels != 1) return;
        right = rightBuffer->mData;
        stride = 1;
        frames = MIN(leftBuffer->mDataByteSize, rightBuffer->mDataByteSize) / sizeof(float);
    } else {
        return;
    }
    if (frames == 0) return;

    if (frames > XRGAudioFFTSize) {
        size_t skippedSamples = (size_t)(frames - XRGAudioFFTSize) * stride;
        left += skippedSamples;
        right += skippedSamples;
        frames = XRGAudioFFTSize;
    }
    XRGAudioBuffer *ring = &audioBuffer;
    if (!os_unfair_lock_trylock(&ring->lock)) return;

    const float gain = 0.5f;
    unsigned firstFrames = MIN(frames, XRGAudioFFTSize - ring->writeIndex);
    vDSP_vasm(left, stride, right, stride, &gain, ring->samples + ring->writeIndex, 1, firstFrames);
    if (firstFrames < frames) {
        size_t offset = (size_t)firstFrames * stride;
        vDSP_vasm(left + offset, stride, right + offset, stride, &gain, ring->samples, 1, frames - firstFrames);
    }
    ring->writeIndex = (ring->writeIndex + frames) & (XRGAudioFFTSize - 1);
    ring->available = MIN(XRGAudioFFTSize, ring->available + frames);
    ring->generation++;
    os_unfair_lock_unlock(&ring->lock);
}

- (float) displayLevel:(float)amplitude {
    float decibels = 20.0f * log10f(fmaxf(amplitude, 0.001f));
    return fminf(1, fmaxf(0, (decibels + 60) / 60));
}

@end
