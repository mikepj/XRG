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
