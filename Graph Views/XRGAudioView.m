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
//  XRGAudioView.m
//

#import "XRGAudioView.h"
#import "XRGGraphWindow.h"

static const CGFloat AudioColumnMinWidth = 3;
static const CGFloat AudioSegmentMinHeight = 3;
#define AudioMaxSegments (24)
static const float AudioMeterLevelFallPerUpdate = 0.045f;
static const float AudioMeterPeakFallPerUpdate = 0.024f;
static const NSTimeInterval AudioMeterPeakHoldDuration = 0.25;
static const NSTimeInterval AudioIdleDelay = 10.0;
static const NSTimeInterval AudioIdleRiseDuration = 1.5;
static const NSTimeInterval AudioIdleFallDuration = 1.0;
static const NSTimeInterval AudioIdleWavePeriod = 6.0;
static const CGFloat AudioIdleWaveAmplitude = 0.12;
static const CGFloat AudioIdleFramesPerSecond = 15;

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
        if (started) currentView->silenceStart = NSProcessInfo.processInfo.systemUptime;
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
    silenceStart = 0;
    idleWaveTime = 0;
    idleWaveFallStart = 0;
    memset(bands, 0, sizeof(bands));
}

- (void) updateLevels {
    float bandLevels[XRGAudioBandCount] = {0};
    BOOL hasNewAudio = [audioMiner readLevels:bandLevels];
    if (!silenceStart && !hasNewAudio) return;
    BOOL needsDisplay = !receivedAudio && hasNewAudio;
    if (hasNewAudio) receivedAudio = YES;

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    BOOL metersAtRest = YES;
    for (NSUInteger band = 0; band < XRGAudioBandCount; band++) {
        if ([self updateMeter:&bands[band] input:bandLevels[band] atTime:now]) {
            needsDisplay = YES;
        }
        if (bandLevels[band] > 0) silenceStart = now;
        if (bands[band].peak > 0) metersAtRest = NO;
    }

    // Animate only the display so playback resumes with the actual levels and peaks.
    NSTimeInterval elapsed = now - silenceStart - AudioIdleDelay;
    NSTimeInterval waveTime = 0;
    if (silenceStart && metersAtRest && elapsed > 0) {
        waveTime = floor(elapsed * AudioIdleFramesPerSecond) / AudioIdleFramesPerSecond;
    } else if (idleWaveTime > 0) {
        if (!idleWaveFallStart) idleWaveFallStart = now;
        if (now - idleWaveFallStart < AudioIdleFallDuration) {
            waveTime = idleWaveTime;
        } else {
            idleWaveFallStart = 0;
        }
        needsDisplay = YES;
    }
    if (idleWaveTime != waveTime) {
        idleWaveTime = waveTime;
        needsDisplay = YES;
    }
    if (needsDisplay) [self setNeedsDisplay:YES];
}

- (BOOL) updateMeter:(XRGAudioMeter *)meter input:(float)input atTime:(NSTimeInterval)now {
    float previousLevel = meter->level;
    float previousPeak = meter->peak;
    meter->level = fmaxf(input, meter->level - AudioMeterLevelFallPerUpdate);
    if (meter->level >= meter->peak) {
        meter->peak = meter->level;
        meter->holdUntil = now + AudioMeterPeakHoldDuration;
    } else if (now >= meter->holdUntil) {
        meter->peak = fmaxf(meter->level, meter->peak - AudioMeterPeakFallPerUpdate);
    }
    return previousLevel != meter->level || previousPeak != meter->peak;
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
    CGRect cells[XRGAudioBandCount * AudioMaxSegments];
    CGRect peakMarkers[XRGAudioBandCount];
    CGFloat barHeights[XRGAudioBandCount];
    size_t litCount = 0;
    size_t firstDimCell = sizeof(cells) / sizeof(*cells);
    size_t peakCount = 0;
    for (NSUInteger index = 0; index < columns; index++) {
        // Keep narrow bars readable by combining neighboring frequency bands.
        NSUInteger firstBand = index * XRGAudioBandCount / columns;
        NSUInteger endBand = (index + 1) * XRGAudioBandCount / columns;
        CGFloat x = NSMinX(bounds) + column * index;
        float level = 0;
        float peakLevel = 0;
        for (NSUInteger band = firstBand; band < endBand; band++) {
            level = fmaxf(level, bands[band].level);
            peakLevel = fmaxf(peakLevel, bands[band].peak);
        }
        if (compact) {
            CGFloat litHeight = height * level;
            barHeights[index] = litHeight;
            if (litHeight > 0) cells[litCount++] = CGRectMake(x, barBase, barWidth, litHeight);
            if (litHeight < height) {
                cells[--firstDimCell] = CGRectMake(x, barBase + litHeight, barWidth, height - litHeight);
            }
            if (peakLevel > 0) {
                CGFloat peakHeight = height * peakLevel;
                CGFloat markerHeight = MIN(2, peakHeight);
                peakMarkers[peakCount++] = CGRectMake(x, barBase + peakHeight - markerHeight, barWidth, markerHeight);
            }
            continue;
        }
        NSInteger lit = (NSInteger)floor(level * segments);
        barHeights[index] = lit > 0 ? lit * segment - gap : 0;
        NSInteger peak = (NSInteger)ceil(peakLevel * segments) - 1;

        for (NSInteger row = 0; row < segments; row++) {
            CGRect cell = CGRectMake(x, barBase + row * segment, barWidth, segment - gap);
            if (row < lit) {
                cells[litCount++] = cell;
            } else {
                cells[--firstDimCell] = cell;
            }
        }
        if (peak >= 0) {
            CGFloat markerY = barBase + peak * segment + segment - gap - 2;
            peakMarkers[peakCount++] = CGRectMake(x, markerY, barWidth, 2);
        }
    }

    // The two colors share one rectangle buffer, filled from opposite ends.
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    NSColor *barColor = appSettings.graphFG1Color;
    [[barColor colorWithAlphaComponent:barColor.alphaComponent * 0.14] setFill];
    CGContextFillRects(context, cells + firstDimCell, sizeof(cells) / sizeof(*cells) - firstDimCell);
    [barColor setFill];
    CGContextFillRects(context, cells, litCount);
    [appSettings.graphFG2Color setFill];
    if (idleWaveTime > 0) {
        NSTimeInterval falling = idleWaveFallStart ? NSProcessInfo.processInfo.systemUptime - idleWaveFallStart : 0;
        CGFloat rise = MIN(1.0, idleWaveTime / AudioIdleRiseDuration);
        CGFloat fall = MIN(1.0, falling / AudioIdleFallDuration);
        // Ease both ends of the motion, even when playback interrupts the rise.
        rise = rise * rise * (3 - 2 * rise);
        fall = fall * fall * (3 - 2 * fall);
        CGFloat phase = 2 * M_PI * (idleWaveTime + falling) / AudioIdleWavePeriod;
        CGRect waveMarkers[XRGAudioBandCount];
        size_t waveCount = 0;
        for (NSUInteger index = 0; index < columns; index++) {
            CGFloat position = 2 * M_PI * index / columns;
            CGFloat wave = 0.7 * sin(position - phase) + 0.3 * sin(2 * position + phase * 0.5);
            CGFloat waveTop = rise * (height * (0.5 + AudioIdleWaveAmplitude * wave) + 1);
            CGFloat barTop = barHeights[index];
            // A live bar can catch the falling marker before the transition ends.
            CGFloat clearance = (waveTop - barTop) * (1 - fall);
            if (clearance <= 0) continue;
            CGFloat markerHeight = MIN(2.0, clearance);
            CGFloat top = barTop + clearance;
            waveMarkers[waveCount++] = CGRectMake(NSMinX(bounds) + column * index,
                                                  barBase + top - markerHeight, barWidth, markerHeight);
        }
        CGContextFillRects(context, waveMarkers, waveCount);
    }
    CGContextFillRects(context, peakMarkers, peakCount);

    [self drawStatusInRect:NSMakeRect(NSMinX(footerRect), barBase, NSWidth(footerRect), height)];

    if (showLabels) {
        [bass drawInRect:footerRect withAttributes:leftAttributes];
        [treble drawInRect:footerRect withAttributes:rightAttributes];
    }
}

- (void) drawStatusInRect:(NSRect)rect {
    if (!receivedAudio && !idleWaveTime && captureStatus) {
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
