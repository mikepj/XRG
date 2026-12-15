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
//  XRGAudioMiner.h
//

#import <Foundation/Foundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreAudio/CoreAudio.h>
#import <os/lock.h>

#define XRGAudioBandCount (24)

#define XRGAudioFFTLog2 (13)
#define XRGAudioFFTSize (1U << XRGAudioFFTLog2)
#define XRGAudioFFTBinCount (XRGAudioFFTSize / 2)

typedef struct {
    os_unfair_lock lock;
    float samples[XRGAudioFFTSize];
    unsigned writeIndex;
    unsigned available;
    uint64_t generation;
    double sampleRate;
} XRGAudioBuffer;

@interface XRGAudioMiner : NSObject
{
@private
    dispatch_queue_t captureQueue;
    AudioObjectID tapID;
    AudioObjectID aggregateDeviceID;
    AudioDeviceIOProcID ioProcID;
    BOOL running;
    XRGAudioBuffer audioBuffer;

    uint64_t lastGeneration;
    FFTSetup fftSetup;
    float fftWindow[XRGAudioFFTSize];
    float fftFrame[XRGAudioFFTSize];
    float fftReal[XRGAudioFFTBinCount];
    float fftImaginary[XRGAudioFFTBinCount];
    float fftPower[XRGAudioFFTBinCount];
    double bandSampleRate;
    vDSP_Length bandStartBins[XRGAudioBandCount];
    vDSP_Length bandBinCounts[XRGAudioBandCount];
}

- (void)startWithCompletion:(void (^)(BOOL started))completion;
- (void)stop;
// Call on the main thread. This method reuses the FFT workspace on each read.
- (BOOL)readLevels:(float [XRGAudioBandCount])levels;
@end
