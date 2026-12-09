/*
 * The launch splash: shown at every start until Audition's own window is up.
 * Art on top, a light band underneath with the name and what is happening.
 */
#import "AM.h"
#import <QuartzCore/QuartzCore.h>

static NSString *const kStarting = @"Starting Audition";

@implementation AMSplashController {
    NSTextField *_status;
    AMBar *_bar;
    NSTimer *_timer;
}

- (instancetype)init {
    if ((self = [super init])) {
        CGFloat width = 640.0;
        CGFloat height = 400.0;
        CGFloat artHeight = 290.0;
        AMPanelWindow *panel = [AMPanelWindow panelWithSize:NSMakeSize(width, height) radius:26.0];
        _window = panel;
        NSView *root = panel.contentView;

        /* Top: waveform, speaker running off the edge, meter along the join. */
        AMFlippedView *art = [[AMFlippedView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, artHeight)];
        art.wantsLayer = YES;
        art.layer.masksToBounds = YES;
        [root addSubview:art];

        AMBackdropView *backdrop = [[AMBackdropView alloc] initWithFrame:art.bounds];
        backdrop.waveOpacity = 0.6;
        backdrop.showsMeter = NO;
        [art addSubview:backdrop];

        NSTextField *caps = AMCapsLabel(@"FOR APPLE SILICON", 12.0, AMMint());
        caps.frame = NSMakeRect(28.0, 26.0, 300.0, 16.0);
        [art addSubview:caps];

        NSImageView *speaker = AMPicture(@"speaker", NSMakeRect(width - 24.0 - 350.0, -24.0, 350.0, 350.0));
        [speaker setAccessibilityLabel:@"AuditionM"];
        AMAddShadow(speaker, 14.0, 22.0, 0.65);
        [art addSubview:speaker];

        AMMeterView *meter = [[AMMeterView alloc] initWithFrame:NSMakeRect(0.0, artHeight - 8.0, width, 8.0)];
        [art addSubview:meter];

        /* Bottom: the light band. */
        AMFlippedView *band = [[AMFlippedView alloc] initWithFrame:NSMakeRect(0.0, artHeight, width, height - artHeight)];
        band.wantsLayer = YES;
        band.layer.backgroundColor = AMColor(0xf4f6f3, 1.0).CGColor;
        [root addSubview:band];

        CGFloat bandHeight = height - artHeight;
        NSImageView *wordmark = AMPicture(@"wordmark-dark", NSMakeRect(32.0, (bandHeight - 44.0) / 2.0, 254.0, 44.0));
        [wordmark setAccessibilityLabel:@"AuditionM"];
        [band addSubview:wordmark];

        CGFloat blockX = width - 32.0 - 170.0;
        _status = AMLabel(kStarting, AMFont(13.0, NSFontWeightRegular), AMColor(0x2b332f, 1.0));
        _status.usesSingleLineMode = YES;
        _status.maximumNumberOfLines = 1;
        _status.cell.wraps = NO;
        _status.lineBreakMode = NSLineBreakByTruncatingTail;
        _status.frame = NSMakeRect(blockX, (bandHeight - 30.0) / 2.0, 170.0, 18.0);
        [band addSubview:_status];

        _bar = [[AMBar alloc] initWithFrame:NSMakeRect(blockX + 2.0, (bandHeight - 30.0) / 2.0 + 26.0, 166.0, 4.0)];
        _bar.track = AMColor(0x0c1210, 0.18);
        _bar.fill = AMColor(0x0b7a50, 1.0);
        _bar.fraction = -1.0;
        [band addSubview:_bar];
    }
    return self;
}

- (void)show {
    if (_showing) {
        return;
    }
    _showing = YES;
    [AMPresence show:_window];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 / 30.0
                                    repeats:YES
                                      block:^(NSTimer *timer) {
                                        (void)timer;
                                        [weakSelf tick];
                                      }];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)tick {
    if (_bar.fraction < 0.0) {
        CGFloat next = _bar.phase + 0.012;
        _bar.phase = (next > 1.0) ? 0.0 : next;
    }
}

- (void)setStatus:(NSString *)text {
    _status.stringValue = (text.length > 0) ? text : kStarting;
}

- (void)setDone:(NSInteger)done ofTotal:(NSInteger)total {
    if (total > 0) {
        _bar.fraction = (CGFloat)MIN(done, total) / (CGFloat)total;
    } else {
        _bar.fraction = -1.0;
    }
}

- (void)close {
    [_timer invalidate];
    _timer = nil;
    if (_showing) {
        _showing = NO;
        [AMPresence hide:_window];
    }
}

@end
