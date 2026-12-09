/*
 * The launcher's questions and notices, the plugin-maker chooser, the
 * maintenance list and the small "working" panel.
 */
#import "AM.h"
#import <QuartzCore/QuartzCore.h>

#include <math.h>

static NSMutableArray *gOpenDialogs;
static NSTimeInterval gAutoAnswer = -1.0;

/* "First paragraph.\n\nThe rest." -> the two parts. */
static void AMSplitMessage(NSString *message, NSString **headline, NSString **detail) {
    NSRange gap = [message rangeOfString:@"\n\n"];
    if (gap.location == NSNotFound) {
        *headline = message;
        *detail = @"";
    } else {
        *headline = [message substringToIndex:gap.location];
        *detail = [message substringFromIndex:NSMaxRange(gap)];
    }
}

@interface AMDialog ()
@property (nonatomic, strong) AMPanelWindow *panel;
@property (nonatomic, copy) void (^completion)(NSString *);
@property (nonatomic, copy) NSString *defaultAnswer;
@property (nonatomic, strong) NSButton *everything;
@property (nonatomic, strong) NSArray<NSButton *> *makerBoxes;
@property (nonatomic, copy) NSString *everythingLine;
@end

@implementation AMDialog

+ (void)setAutoAnswerDelay:(NSTimeInterval)delay {
    gAutoAnswer = delay;
}

+ (NSWindow *)frontWindow {
    AMDialog *last = gOpenDialogs.lastObject;
    return last.panel;
}

+ (void)dismissAll {
    for (AMDialog *dialog in [gOpenDialogs copy]) {
        dialog.completion = nil;
        [AMPresence hide:dialog.panel];
    }
    [gOpenDialogs removeAllObjects];
}

/* Makes the panel with its backdrop and returns the view to build on. */
- (NSView *)openPanelWithSize:(NSSize)size {
    self.panel = [AMPanelWindow panelWithSize:size radius:22.0];
    NSView *root = self.panel.contentView;
    /* A hairline, so the panel keeps its edge over another dark window. */
    root.layer.borderWidth = 1.0;
    root.layer.borderColor = AMWhite(0.16).CGColor;
    AMBackdropView *backdrop = [[AMBackdropView alloc] initWithFrame:NSMakeRect(0.0, 0.0, size.width, size.height)];
    backdrop.waveOpacity = 0.14;
    [root addSubview:backdrop];
    return root;
}

- (void)present {
    if (gOpenDialogs == nil) {
        gOpenDialogs = [NSMutableArray array];
    }
    [gOpenDialogs addObject:self];
    [AMPresence show:self.panel];
    if (gAutoAnswer >= 0.0 && self.defaultAnswer != nil) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gAutoAnswer * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          AMDialog *dialog = weakSelf;
          if (dialog != nil && dialog.completion != nil) {
              [dialog finish:dialog.defaultAnswer];
          }
        });
    }
}

- (void)finish:(NSString *)answer {
    void (^completion)(NSString *) = self.completion;
    self.completion = nil;
    [AMPresence hide:self.panel];
    [gOpenDialogs removeObject:self];
    if (completion != nil) {
        completion(answer);
    }
}

- (void)buttonClicked:(NSButton *)sender {
    [self finish:sender.title];
}

/* Lays buttons out from the right: buttons[0] is the main one. Returns nothing; adds them to the view. */
- (void)addButtons:(NSArray<NSString *> *)titles toView:(NSView *)view right:(CGFloat)right y:(CGFloat)y {
    CGFloat x = right;
    for (NSUInteger index = 0; index < titles.count; index++) {
        AMButtonStyle style = (index == 0) ? AMButtonStylePrimary : AMButtonStyleGlass;
        AMButton *button = [AMButton buttonWithTitle:titles[index] style:style target:self action:@selector(buttonClicked:)];
        CGFloat width = MAX(84.0, [button fittingWidth]);
        button.frame = NSMakeRect(x - width, y, width, 36.0);
        if (index == 0) {
            button.keyEquivalent = @"\r";
        } else if (index == 1) {
            button.keyEquivalent = @"\033";
        }
        [view addSubview:button];
        x -= width + 10.0;
    }
}

#pragma mark Notices and questions

+ (void)showMessage:(NSString *)message
            buttons:(NSArray<NSString *> *)buttons
         completion:(void (^)(NSString *))completion {
    AMDialog *dialog = [[AMDialog alloc] init];
    dialog.completion = completion;
    dialog.defaultAnswer = buttons.firstObject ?: @"OK";

    NSString *headline = nil;
    NSString *detail = nil;
    AMSplitMessage(message, &headline, &detail);

    CGFloat width = 480.0;
    CGFloat pad = 28.0;
    CGFloat iconSize = 56.0;
    CGFloat textX = pad + iconSize + 18.0;
    CGFloat textWidth = width - textX - pad;

    NSTextField *headlineLabel = AMLabel(headline, AMFont(15.0, NSFontWeightSemibold), AMWhite(1.0));
    NSTextField *detailLabel = AMLabel(detail, AMFont(13.0, NSFontWeightRegular), AMWhite(0.78));
    CGFloat headlineHeight = AMLabelHeight(headlineLabel, textWidth);
    CGFloat detailHeight = (detail.length > 0) ? AMLabelHeight(detailLabel, textWidth) : 0.0;
    CGFloat textHeight = headlineHeight + ((detailHeight > 0.0) ? 8.0 + detailHeight : 0.0);
    CGFloat bodyHeight = MAX(iconSize, textHeight);
    CGFloat height = pad + bodyHeight + 24.0 + 36.0 + 22.0 + 8.0;

    NSView *root = [dialog openPanelWithSize:NSMakeSize(width, height)];
    NSImageView *icon = AMPicture(@"speaker", NSMakeRect(pad, pad, iconSize, iconSize));
    [root addSubview:icon];
    headlineLabel.frame = NSMakeRect(textX, pad, textWidth, headlineHeight);
    [root addSubview:headlineLabel];
    if (detailHeight > 0.0) {
        detailLabel.frame = NSMakeRect(textX, pad + headlineHeight + 8.0, textWidth, detailHeight);
        [root addSubview:detailLabel];
    }
    NSArray<NSString *> *titles = (buttons.count > 0) ? buttons : @[@"OK"];
    [dialog addButtons:titles toView:root right:width - pad y:pad + bodyHeight + 24.0];
    [dialog present];
}

#pragma mark Plugin makers

+ (void)chooseMakersFromFile:(NSString *)file completion:(void (^)(NSString *))completion {
    AMDialog *dialog = [[AMDialog alloc] init];
    dialog.completion = completion;
    dialog.defaultAnswer = @"cancelled";

    NSString *text = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:NULL] ?: @"";
    NSMutableArray<NSString *> *makers = [NSMutableArray array];
    NSString *everything = @"Everything";
    for (NSString *raw in [text componentsSeparatedByString:@"\n"]) {
        NSString *line = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) {
            continue;
        }
        if ([line hasPrefix:@"Everything ("]) {
            everything = line;
        } else {
            [makers addObject:line];
        }
    }
    dialog.everythingLine = everything;

    CGFloat width = 520.0;
    CGFloat pad = 28.0;
    CGFloat inner = width - pad * 2.0;
    CGFloat rowHeight = 28.0;
    CGFloat listHeight = MIN(336.0, MAX(84.0, rowHeight * (CGFloat)makers.count + 12.0));

    NSTextField *heading = AMLabel(@"Choose plugin makers", AMFont(20.0, NSFontWeightSemibold), AMWhite(1.0));
    NSTextField *lead = AMLabel(@"Pick the makers whose plugins you want to see in Audition. You can change this later.",
                                AMFont(13.0, NSFontWeightRegular), AMWhite(0.76));
    CGFloat leadHeight = AMLabelHeight(lead, inner);
    CGFloat height = pad + 26.0 + 8.0 + leadHeight + 18.0 + 22.0 + 12.0 + listHeight + 22.0 + 36.0 + 22.0 + 8.0;

    NSView *root = [dialog openPanelWithSize:NSMakeSize(width, height)];
    CGFloat y = pad;
    heading.frame = NSMakeRect(pad, y, inner, 26.0);
    [root addSubview:heading];
    y += 26.0 + 8.0;
    lead.frame = NSMakeRect(pad, y, inner, leadHeight);
    [root addSubview:lead];
    y += leadHeight + 18.0;

    NSButton *all = [NSButton checkboxWithTitle:everything target:dialog action:@selector(everythingToggled:)];
    all.font = AMFont(13.0, NSFontWeightMedium);
    all.state = NSControlStateValueOn;
    all.frame = NSMakeRect(pad, y, inner, 22.0);
    [root addSubview:all];
    dialog.everything = all;
    y += 22.0 + 12.0;

    AMBoxView *box = [[AMBoxView alloc] initWithFrame:NSMakeRect(pad, y, inner, listHeight)];
    box.radius = 14.0;
    box.fill = AMWhite(0.05);
    box.border = AMWhite(0.16);
    [root addSubview:box];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(pad + 6.0, y + 6.0, inner - 12.0, listHeight - 12.0)];
    scroll.drawsBackground = NO;
    scroll.borderType = NSNoBorder;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    AMFlippedView *list = [[AMFlippedView alloc]
        initWithFrame:NSMakeRect(0.0, 0.0, inner - 12.0, MAX(listHeight - 12.0, rowHeight * (CGFloat)makers.count))];
    NSMutableArray<NSButton *> *boxes = [NSMutableArray array];
    CGFloat rowY = 0.0;
    for (NSString *maker in makers) {
        NSButton *check = [NSButton checkboxWithTitle:maker target:dialog action:@selector(makerToggled:)];
        check.font = AMFont(13.0, NSFontWeightRegular);
        check.state = NSControlStateValueOn;
        check.enabled = NO;
        check.frame = NSMakeRect(10.0, rowY + 4.0, inner - 44.0, 20.0);
        [list addSubview:check];
        [boxes addObject:check];
        rowY += rowHeight;
    }
    dialog.makerBoxes = boxes;
    scroll.documentView = list;
    [root addSubview:scroll];
    y += listHeight + 22.0;

    AMButton *done = [AMButton buttonWithTitle:@"Done"
                                         style:AMButtonStylePrimary
                                        target:dialog
                                        action:@selector(makersDone:)];
    CGFloat doneWidth = MAX(84.0, [done fittingWidth]);
    done.frame = NSMakeRect(width - pad - doneWidth, y, doneWidth, 36.0);
    done.keyEquivalent = @"\r";
    [root addSubview:done];
    AMButton *cancel = [AMButton buttonWithTitle:@"Cancel"
                                           style:AMButtonStyleGlass
                                          target:dialog
                                          action:@selector(makersCancel:)];
    CGFloat cancelWidth = MAX(84.0, [cancel fittingWidth]);
    cancel.frame = NSMakeRect(NSMinX(done.frame) - 10.0 - cancelWidth, y, cancelWidth, 36.0);
    cancel.keyEquivalent = @"\033";
    [root addSubview:cancel];
    [dialog present];
}

- (void)makersDone:(id)sender {
    (void)sender;
    [self finishMakers:YES];
}

- (void)makersCancel:(id)sender {
    (void)sender;
    [self finishMakers:NO];
}

- (void)everythingToggled:(NSButton *)sender {
    BOOL all = (sender.state == NSControlStateValueOn);
    for (NSButton *box in self.makerBoxes) {
        box.enabled = !all;
        box.state = all ? NSControlStateValueOn : NSControlStateValueOff;
    }
}

- (void)makerToggled:(NSButton *)sender {
    (void)sender;
}

#pragma mark Maintenance

+ (void)showMaintenance:(NSArray<NSString *> *)items completion:(void (^)(NSString *))completion {
    AMDialog *dialog = [[AMDialog alloc] init];
    dialog.completion = completion;
    dialog.defaultAnswer = items.firstObject ?: @"cancel";

    CGFloat width = 500.0;
    CGFloat pad = 28.0;
    CGFloat inner = width - pad * 2.0;
    CGFloat rowHeight = 38.0;
    CGFloat rowGap = 6.0;
    CGFloat rows = (CGFloat)items.count;
    CGFloat height = pad + 26.0 + 18.0 + rows * rowHeight + MAX(0.0, rows - 1.0) * rowGap + 22.0 + 36.0 + 22.0 + 8.0;

    NSView *root = [dialog openPanelWithSize:NSMakeSize(width, height)];
    NSTextField *heading = AMLabel(@"Maintenance", AMFont(20.0, NSFontWeightSemibold), AMWhite(1.0));
    heading.frame = NSMakeRect(pad, pad, inner, 26.0);
    [root addSubview:heading];

    CGFloat y = pad + 26.0 + 18.0;
    for (NSUInteger index = 0; index < items.count; index++) {
        AMButton *row = [AMButton buttonWithTitle:items[index]
                                            style:AMButtonStyleRow
                                           target:dialog
                                           action:@selector(buttonClicked:)];
        row.frame = NSMakeRect(pad, y, inner, rowHeight);
        row.emphasized = (index == 0);
        if (index == 0) {
            row.keyEquivalent = @"\r";
        }
        [root addSubview:row];
        y += rowHeight + rowGap;
    }
    y += 22.0 - rowGap;

    AMButton *cancel = [AMButton buttonWithTitle:@"Cancel"
                                           style:AMButtonStyleGlass
                                          target:dialog
                                          action:@selector(cancelClicked:)];
    CGFloat cancelWidth = MAX(84.0, [cancel fittingWidth]);
    cancel.frame = NSMakeRect(width - pad - cancelWidth, y, cancelWidth, 36.0);
    cancel.keyEquivalent = @"\033";
    [root addSubview:cancel];
    [dialog present];
}

- (void)cancelClicked:(id)sender {
    (void)sender;
    [self finish:@"cancel"];
}

/* The maker chooser answers with lines, not with a button's title. */
- (void)finishMakers:(BOOL)accepted {
    if (!accepted) {
        [self finish:@"cancelled"];
        return;
    }
    if (self.everything.state == NSControlStateValueOn) {
        [self finish:self.everythingLine];
        return;
    }
    NSMutableArray<NSString *> *picked = [NSMutableArray array];
    for (NSButton *box in self.makerBoxes) {
        if (box.state == NSControlStateValueOn) {
            [picked addObject:box.title];
        }
    }
    [self finish:(picked.count > 0) ? [picked componentsJoinedByString:@"\n"] : @"cancelled"];
}

@end

#pragma mark - Working panel

static AMPanelWindow *gProgressPanel;
static NSTextField *gProgressHeadline;
static NSTextField *gProgressDetail;
static AMBar *gProgressBar;
static AMGlyph *gProgressSpinner;
static NSTimer *gProgressTimer;

@implementation AMProgressPanel

+ (NSWindow *)window {
    return gProgressPanel;
}

+ (void)build {
    CGFloat width = 460.0;
    CGFloat height = 142.0;
    gProgressPanel = [AMPanelWindow panelWithSize:NSMakeSize(width, height) radius:22.0];
    NSView *root = gProgressPanel.contentView;
    root.layer.borderWidth = 1.0;
    root.layer.borderColor = AMWhite(0.16).CGColor;
    AMBackdropView *backdrop = [[AMBackdropView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, height)];
    backdrop.waveOpacity = 0.14;
    [root addSubview:backdrop];

    gProgressSpinner = [AMGlyph glyph:AMGlyphActive color:AMMint() frame:NSMakeRect(28.0, 28.0, 26.0, 26.0)];
    gProgressSpinner.lineWidth = 2.0;
    [root addSubview:gProgressSpinner];

    CGFloat textX = 28.0 + 26.0 + 16.0;
    CGFloat textWidth = width - textX - 28.0;
    gProgressHeadline = AMLabel(@"", AMFont(15.0, NSFontWeightSemibold), AMWhite(1.0));
    gProgressHeadline.maximumNumberOfLines = 2;
    gProgressHeadline.frame = NSMakeRect(textX, 26.0, textWidth, 38.0);
    [root addSubview:gProgressHeadline];
    gProgressDetail = AMLabel(@"", AMFont(13.0, NSFontWeightRegular), AMWhite(0.76));
    gProgressDetail.maximumNumberOfLines = 2;
    gProgressDetail.frame = NSMakeRect(textX, 66.0, textWidth, 34.0);
    [root addSubview:gProgressDetail];

    gProgressBar = [[AMBar alloc] initWithFrame:NSMakeRect(28.0, height - 8.0 - 22.0, width - 56.0, 6.0)];
    gProgressBar.fraction = -1.0;
    [root addSubview:gProgressBar];
}

+ (void)showMessage:(NSString *)message {
    if (gProgressPanel == nil) {
        [self build];
    }
    NSString *headline = nil;
    NSString *detail = nil;
    AMSplitMessage(message, &headline, &detail);
    gProgressHeadline.stringValue = headline;
    gProgressDetail.stringValue = detail;
    gProgressBar.fraction = -1.0;
    [AMPresence show:gProgressPanel];
    if (gProgressTimer == nil) {
        gProgressTimer = [NSTimer timerWithTimeInterval:1.0 / 30.0
                                                repeats:YES
                                                  block:^(NSTimer *timer) {
                                                    (void)timer;
                                                    gProgressSpinner.angle = fmod(gProgressSpinner.angle + 9.0, 360.0);
                                                    if (gProgressBar.fraction < 0.0) {
                                                        CGFloat next = gProgressBar.phase + 0.012;
                                                        gProgressBar.phase = (next > 1.0) ? 0.0 : next;
                                                    }
                                                  }];
        [[NSRunLoop mainRunLoop] addTimer:gProgressTimer forMode:NSRunLoopCommonModes];
    }
}

+ (void)setDone:(NSInteger)done ofTotal:(NSInteger)total {
    if (gProgressPanel == nil || !gProgressPanel.visible) {
        return;
    }
    if (total > 0) {
        gProgressBar.fraction = (CGFloat)MIN(done, total) / (CGFloat)total;
        gProgressDetail.stringValue = [NSString stringWithFormat:@"%ld of %ld", (long)MIN(done, total), (long)total];
    } else {
        gProgressBar.fraction = -1.0;
    }
}

+ (void)hide {
    [gProgressTimer invalidate];
    gProgressTimer = nil;
    if (gProgressPanel != nil && gProgressPanel.visible) {
        [AMPresence hide:gProgressPanel];
    }
}

@end
