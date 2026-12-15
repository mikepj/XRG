#import "XRGAudioView.h"
#import "XRGGraphWindow.h"

static const CGFloat AudioColumnMinWidth = 3;
static const CGFloat AudioSegmentMinHeight = 3;
static const NSInteger AudioMaxSegments = 24;
static const float AudioMeterLevelFallPerUpdate = 0.045f;
static const float AudioMeterPeakFallPerUpdate = 0.024f;
static const NSTimeInterval AudioMeterPeakHoldDuration = 0.25;

@implementation XRGAudioView

- (void) awakeFromNib {
    [super awakeFromNib];

    if (@available(macOS 14.2, *)) {
        XRGGraphWindow *window = (XRGGraphWindow *)self.window;
        window.audioView = self;
        appSettings = window.appSettings;
        audioMiner = [[XRGAudioMiner alloc] init];
        self.toolTip = @"Live system audio levels. If the graph stays silent, check XRG’s system audio recording permission.";

        XRGModule *module = [[XRGModule alloc] initWithName:@"Audio" andReference:self];
        module.displayOrder = 9;
        module.doesGraphUpdate = NO;
        module.isDisplayed = [NSUserDefaults.standardUserDefaults boolForKey:XRG_showAudioGraph];
        module.minWidth = 4 * AudioColumnMinWidth;
        module.minHeight = 2 * AudioSegmentMinHeight;
        if (!module.isDisplayed) {
            [self setFrameSize:NSZeroSize];
        }
        [window.moduleManager addModule:module];
    } else {
        captureStatus = @"Requires macOS 14.2";
        self.hidden = YES;
    }
}

- (void) updateMinSize {
    [self setNeedsDisplay:YES];
}

- (void) setGraphSize:(NSSize)size {
    [self setNeedsDisplay:YES];
    BOOL drawable = size.width > 0 && size.height > 0;
    if (hasSpace == drawable) return;
    hasSpace = drawable;
    [self updateCapture];
}

- (void) setHidden:(BOOL)hidden {
    [super setHidden:hidden];
    [self updateCapture];
}

- (void) updateCapture {
    if (!audioMiner) return;
    if (!hasSpace || self.hidden) {
        [self stop];
        return;
    }
    if (updateTimer) return;

    captureStatus = @"Starting system audio…";
    NSUInteger generation = ++captureGeneration;
    __weak typeof(self) weakSelf = self;
    updateTimer = [NSTimer timerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf updateLevels];
    }];
    [NSRunLoop.mainRunLoop addTimer:updateTimer forMode:NSRunLoopCommonModes];
    [self setNeedsDisplay:YES];

    if (self->captureGeneration != generation) return;
    [self->audioMiner startWithCompletion:^(BOOL started) {
        XRGAudioView *currentView = weakSelf;
        if (!currentView || currentView->captureGeneration != generation) return;
        currentView->captureStatus = started ? @"Waiting for system audio…" : @"System audio unavailable";
        [currentView setNeedsDisplay:YES];
    }];
}

- (void) stop {
    if (!updateTimer) return;
    captureGeneration++;
    [updateTimer invalidate];
    updateTimer = nil;
    [audioMiner stop];
    receivedAudio = NO;
    memset(bands, 0, sizeof(bands));
}

- (void) updateLevels {
    float bandLevels[XRGAudioBandCount] = {0};
    BOOL hasNewAudio = [audioMiner readLevels:bandLevels];
    if (!receivedAudio && !hasNewAudio) return;
    receivedAudio = YES;

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    for (NSUInteger band = 0; band < XRGAudioBandCount; band++) {
        [self updateMeter:&bands[band] input:bandLevels[band] atTime:now];
    }
    [self setNeedsDisplay:YES];
}

- (void) updateMeter:(XRGAudioMeter *)meter input:(float)input atTime:(NSTimeInterval)now {
    meter->level = fmaxf(input, meter->level - AudioMeterLevelFallPerUpdate);
    if (meter->level >= meter->peak) {
        meter->peak = meter->level;
        meter->holdUntil = now + AudioMeterPeakHoldDuration;
    } else if (now >= meter->holdUntil) {
        meter->peak = fmaxf(meter->level, meter->peak - AudioMeterPeakFallPerUpdate);
    }
}

- (void) drawRect:(NSRect)dirtyRect {
    NSRect bounds = self.bounds;
    [appSettings.graphBGColor setFill];
    NSRectFill(bounds);

    [self drawFrequencyBandsInRect:bounds compact:[self shouldDrawMiniGraph]];
}

- (void) drawFrequencyBandsInRect:(NSRect)bounds compact:(BOOL)compact {
    NSString *bass = @"40 Hz";
    NSString *treble = @"20 kHz";
    NSDictionary *leftAttributes = [appSettings alignLeftAttributes];
    NSDictionary *rightAttributes = [appSettings alignRightAttributes];
    NSRect footerRect = [self paddedTextRect];
    footerRect.size.height = [appSettings textRectHeight];
    CGFloat labelWidth = [bass sizeWithAttributes:leftAttributes].width
                       + [treble sizeWithAttributes:rightAttributes].width;
    BOOL showLabels = !compact && NSHeight(bounds) >= 56
                   && NSHeight(bounds) >= NSHeight(footerRect) + 24
                   && NSWidth(footerRect) >= labelWidth + 6;

    const CGFloat gap = 1;
    CGFloat barBase = showLabels ? NSMaxY(footerRect) + gap : NSMinY(bounds);
    CGFloat height = NSMaxY(bounds) - barBase;
    NSUInteger columns = MIN(XRGAudioBandCount, (NSUInteger)(NSWidth(bounds) / AudioColumnMinWidth));
    if (columns == 0 || height < AudioSegmentMinHeight) return;

    CGFloat column = NSWidth(bounds) / columns;
    NSInteger segments = MIN(AudioMaxSegments, (NSInteger)(height / AudioSegmentMinHeight));
    CGFloat segment = height / segments;
    CGFloat barWidth = column - gap;
    NSBezierPath *grid = [NSBezierPath bezierPath];
    NSBezierPath *litSegments = [NSBezierPath bezierPath];
    NSBezierPath *peakMarkers = [NSBezierPath bezierPath];
    for (NSUInteger index = 0; index < columns; index++) {
        // Keep narrow bars readable by combining neighboring frequency bands.
        NSUInteger firstBand = index * XRGAudioBandCount / columns;
        NSUInteger endBand = (index + 1) * XRGAudioBandCount / columns;
        float level = 0;
        float peakLevel = 0;
        for (NSUInteger band = firstBand; band < endBand; band++) {
            level = fmaxf(level, bands[band].level);
            peakLevel = fmaxf(peakLevel, bands[band].peak);
        }
        CGFloat x = NSMinX(bounds) + column * index;
        if (compact) {
            CGFloat litHeight = height * level;
            [litSegments appendBezierPathWithRect:NSMakeRect(x, barBase, barWidth, litHeight)];
            [grid appendBezierPathWithRect:NSMakeRect(x, barBase + litHeight, barWidth, height - litHeight)];
            if (peakLevel > 0) {
                CGFloat peakHeight = height * peakLevel;
                CGFloat markerHeight = MIN(2, peakHeight);
                [peakMarkers appendBezierPathWithRect:NSMakeRect(x, barBase + peakHeight - markerHeight,
                                                               barWidth, markerHeight)];
            }
            continue;
        }
        NSInteger lit = (NSInteger)floor(level * segments);
        NSInteger peak = (NSInteger)ceil(peakLevel * segments) - 1;

        for (NSInteger row = 0; row < segments; row++) {
            NSRect cell = NSMakeRect(x, barBase + row * segment, barWidth, segment - gap);
            NSBezierPath *segmentsPath = row < lit ? litSegments : grid;
            [segmentsPath appendBezierPathWithRect:cell];
        }
        if (peak >= 0) {
            CGFloat markerY = barBase + peak * segment + segment - gap - 2;
            [peakMarkers appendBezierPathWithRect:NSMakeRect(x, markerY, barWidth, 2)];
        }
    }
    [self fillMeterGrid:grid litSegments:litSegments peakMarkers:peakMarkers];

    [self drawStatusInRect:NSMakeRect(NSMinX(footerRect), barBase, NSWidth(footerRect), height)];

    if (showLabels) {
        [bass drawInRect:footerRect withAttributes:leftAttributes];
        [treble drawInRect:footerRect withAttributes:rightAttributes];
    }
}

- (void) fillMeterGrid:(NSBezierPath *)grid litSegments:(NSBezierPath *)litSegments peakMarkers:(NSBezierPath *)peakMarkers {
    NSColor *barColor = appSettings.graphFG1Color;
    [[barColor colorWithAlphaComponent:barColor.alphaComponent * 0.14] setFill];
    [grid fill];
    [barColor setFill];
    [litSegments fill];
    [appSettings.graphFG2Color setFill];
    [peakMarkers fill];
}

- (void) drawStatusInRect:(NSRect)rect {
    if (!receivedAudio && captureStatus) {
        NSDictionary *attributes = @{
            NSFontAttributeName: appSettings.graphFont,
            NSForegroundColorAttributeName: [NSColor colorWithWhite:0.78 alpha:1]
        };
        NSSize size = [captureStatus sizeWithAttributes:attributes];
        if (size.width + 10 > NSWidth(rect) && (!audioMiner || [self shouldDrawMiniGraph])) return;
        NSString *label = size.width + 10 <= NSWidth(rect) ? captureStatus : @"Audio Graph";
        size = [label sizeWithAttributes:attributes];
        CGFloat bannerWidth = size.width + 10;
        CGFloat bannerHeight = size.height + 6;
        if (bannerWidth <= NSWidth(rect) && bannerHeight <= NSHeight(rect)) {
            NSRect banner = NSMakeRect(NSMidX(rect) - bannerWidth / 2,
                                       NSMidY(rect) - bannerHeight / 2,
                                       bannerWidth, bannerHeight);
            [[NSColor colorWithWhite:0.06 alpha:0.94] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:banner xRadius:4 yRadius:4] fill];
            [label drawInRect:NSInsetRect(banner, 5, 3) withAttributes:attributes];
        }
    }

}

@end
