#import "XRGGenericView.h"
#import "XRGAudioMiner.h"

typedef struct {
    float level;
    float peak;
    NSTimeInterval holdUntil;
} XRGAudioMeter;

@interface XRGAudioView : XRGGenericView
{
@private
    XRGAudioMiner *audioMiner;
    NSTimer *updateTimer;
    NSString *captureStatus;
    BOOL hasSpace;
    BOOL receivedAudio;
    NSUInteger captureGeneration;
    XRGAudioMeter bands[XRGAudioBandCount];
}

- (void)stop;
@end
