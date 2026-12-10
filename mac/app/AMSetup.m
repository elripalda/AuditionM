/*
 * The first-run window: a form that takes the user's copy of Audition 1.5,
 * then the three steps of setting it up.
 */
#import "AM.h"

#include <math.h>

static const CGFloat kWidth = 960.0;
static const CGFloat kHeight = 680.0;
static const CGFloat kTitleBar = 52.0;
static const CGFloat kBottomPad = 48.0;
static const CGFloat kCardX = 434.0;
static const CGFloat kCardWidth = 478.0;
static const CGFloat kCardPad = 32.0;

#pragma mark - Drop zone

@implementation AMDropZone {
    AMBoxView *_box;
    AMGlyph *_icon;
    NSTextField *_title;
    NSTextField *_note;
    AMButton *_choose;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        CGFloat width = NSWidth(frame);
        CGFloat height = NSHeight(frame);

        _box = [[AMBoxView alloc] initWithFrame:NSMakeRect(0.0, 0.0, width, height)];
        _box.radius = 20.0;
        _box.dashed = YES;
        _box.fill = AMWhite(0.05);
        _box.border = AMWhite(0.36);
        _box.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self addSubview:_box];

        _icon = [AMGlyph glyph:AMGlyphDownload color:AMMint() frame:NSMakeRect(20.0, (height - 34.0) / 2.0, 34.0, 34.0)];
        _icon.lineWidth = 1.5;
        [self addSubview:_icon];

        _choose = [AMButton buttonWithTitle:@"Choose file"
                                      style:AMButtonStyleGlass
                                     target:self
                                     action:@selector(chooseClicked:)];
        CGFloat buttonWidth = [_choose fittingWidth];
        _choose.frame = NSMakeRect(width - 20.0 - buttonWidth, (height - 44.0) / 2.0, buttonWidth, 44.0);
        [self addSubview:_choose];

        CGFloat textX = 20.0 + 34.0 + 16.0;
        CGFloat textWidth = NSMinX(_choose.frame) - 16.0 - textX;
        CGFloat textTop = (height - 41.0) / 2.0;
        _title = AMLabel(@"", AMFont(15.0, NSFontWeightMedium), AMWhite(1.0));
        _title.usesSingleLineMode = YES;
        _title.maximumNumberOfLines = 1;
        _title.cell.wraps = NO;
        _title.lineBreakMode = NSLineBreakByTruncatingMiddle;
        _title.frame = NSMakeRect(textX, textTop, textWidth, 20.0);
        [self addSubview:_title];

        _note = AMLabel(@"", AMFont(13.0, NSFontWeightRegular), AMWhite(0.7));
        _note.usesSingleLineMode = YES;
        _note.maximumNumberOfLines = 1;
        _note.cell.wraps = NO;
        _note.lineBreakMode = NSLineBreakByTruncatingTail;
        _note.frame = NSMakeRect(textX, textTop + 23.0, textWidth, 18.0);
        [self addSubview:_note];

        [self registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
        [self showEmpty];
    }
    return self;
}

- (BOOL)mouseDownCanMoveWindow {
    return NO;
}

- (void)showEmpty {
    _title.stringValue = @"Drop it here";
    _note.stringValue = @"Your transfer zip, or Adobe's installer or disc";
    _note.textColor = AMWhite(0.7);
    _choose.title = @"Choose file";
}

- (void)showFile:(NSString *)name note:(NSString *)note good:(BOOL)good {
    _title.stringValue = name;
    _note.stringValue = note;
    _note.textColor = good ? AMMint() : AMWhite(0.7);
    _choose.title = @"Change";
    _choose.needsDisplay = YES;
}

- (void)chooseClicked:(id)sender {
    (void)sender;
    [self.delegate dropZoneWantsChooser];
}

- (void)mouseDown:(NSEvent *)event {
    (void)event;
    [self.delegate dropZoneWantsChooser];
}

- (NSString *)pathFromDrag:(id<NSDraggingInfo>)sender {
    NSPasteboard *board = [sender draggingPasteboard];
    NSArray *urls = [board readObjectsForClasses:@[[NSURL class]]
                                         options:@{NSPasteboardURLReadingFileURLsOnlyKey : @YES}];
    NSURL *url = urls.firstObject;
    if (url == nil || !url.isFileURL) {
        return nil;
    }
    return url.path;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if ([self pathFromDrag:sender] == nil) {
        return NSDragOperationNone;
    }
    _box.border = AMMint();
    return NSDragOperationCopy;
}

- (void)draggingExited:(id<NSDraggingInfo>)sender {
    (void)sender;
    _box.border = AMWhite(0.36);
}

- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    NSString *path = [self pathFromDrag:sender];
    _box.border = AMWhite(0.36);
    if (path == nil) {
        return NO;
    }
    [self.delegate dropZoneReceivedPath:path];
    return YES;
}

@end

#pragma mark - Setup window

typedef NS_ENUM(NSInteger, AMPackageState) {
    AMPackageNone,
    AMPackageChecking,
    AMPackageGood,
    AMPackageInstaller,
    AMPackageBad,
};

@implementation AMSetupController {
    AMFlippedView *_root;
    AMBackdropView *_backdrop;
    AMFlippedView *_form;
    AMFlippedView *_steps;

    /* Form */
    AMGlassView *_card;
    NSTextField *_eyebrow;
    NSTextField *_heading;
    NSTextField *_lead;
    NSTextField *_fieldLabel;
    AMDropZone *_drop;
    NSTextField *_errorLabel;
    NSTextField *_serialLabel;
    AMBoxView *_serialBox;
    NSTextField *_serialField;
    NSTextField *_serialNote;
    AMGlyph *_lock;
    NSTextField *_footNote;
    AMButton *_start;
    NSString *_path;
    NSString *_error;
    AMPackageState _state;

    /* Steps */
    NSArray<AMGlyph *> *_icons;
    NSArray<NSTextField *> *_titles;
    NSArray<NSTextField *> *_details;
    AMBar *_bar;
    NSInteger _phase;
    NSInteger _done;
    NSInteger _total;
    NSDate *_phaseStart;
    NSTimer *_timer;
    BOOL _byInstaller; /* step two is Adobe's installer, which the person goes through */
    NSTextField *_stepsNote;
}

- (instancetype)init {
    if ((self = [super init])) {
        _phase = -1;
        NSRect rect = NSMakeRect(0.0, 0.0, kWidth, kHeight);
        NSWindowStyleMask mask = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable |
                                 NSWindowStyleMaskFullSizeContentView;
        _window = [[NSWindow alloc] initWithContentRect:rect
                                              styleMask:mask
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
        _window.releasedWhenClosed = NO;
        _window.title = @"AuditionM";
        _window.titleVisibility = NSWindowTitleHidden;
        _window.titlebarAppearsTransparent = YES;
        _window.movableByWindowBackground = YES;
        _window.backgroundColor = AMGround();
        _window.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _window.delegate = self;

        _root = [[AMFlippedView alloc] initWithFrame:rect];
        _root.wantsLayer = YES;
        _window.contentView = _root;
        /* The content runs under the title bar, so the window is exactly the board's size. */
        [_window setFrame:rect display:NO];
        _root.frame = rect;

        _backdrop = [[AMBackdropView alloc] initWithFrame:rect];
        [_root addSubview:_backdrop];

        [self buildForm];
        [self buildSteps];
        _steps.hidden = YES;
        [_window center];
    }
    return self;
}

#pragma mark Form

- (void)buildForm {
    _form = [[AMFlippedView alloc] initWithFrame:_root.bounds];
    [_root addSubview:_form];

    /* Left: the speaker, the name, one line about what this is. */
    CGFloat columnX = 40.0;
    CGFloat columnWidth = 350.0;
    CGFloat blockHeight = 300.0 + 12.0 + 46.0 + 14.0 + 20.0;
    CGFloat top = kTitleBar + (kHeight - kTitleBar - kBottomPad - blockHeight) / 2.0;
    NSImageView *speaker = AMPicture(@"speaker", NSMakeRect(columnX + (columnWidth - 300.0) / 2.0, top, 300.0, 300.0));
    [speaker setAccessibilityLabel:@"AuditionM"];
    AMAddShadow(speaker, 14.0, 24.0, 0.6);
    [_form addSubview:speaker];
    NSImageView *wordmark = AMPicture(
        @"wordmark-white", NSMakeRect(columnX + (columnWidth - 263.0) / 2.0, top + 300.0 + 12.0, 263.0, 46.0));
    [wordmark setAccessibilityLabel:@"AuditionM"];
    AMAddShadow(wordmark, 2.0, 12.0, 0.85);
    [_form addSubview:wordmark];
    NSTextField *tagline = AMLabel(@"Your Audition 1.5, at home on Apple silicon", AMFont(14.0, NSFontWeightRegular),
                                   AMWhite(0.9));
    AMAddShadow(tagline, 1.0, 8.0, 0.95);
    tagline.alignment = NSTextAlignmentCenter;
    tagline.frame = NSMakeRect(columnX, top + 300.0 + 12.0 + 46.0 + 14.0, columnWidth, 20.0);
    [_form addSubview:tagline];

    /* Right: the card. */
    _card = [[AMGlassView alloc] initWithFrame:NSMakeRect(kCardX, 120.0, kCardWidth, 440.0)
                                        radius:30.0
                                      backdrop:_backdrop];
    [_form addSubview:_card];
    AMFlippedView *content = _card.content;
    CGFloat inner = kCardWidth - kCardPad * 2.0;

    _eyebrow = AMCapsLabel(@"FIRST RUN", 12.0, AMMint());
    _heading = AMLabel(@"Set up AuditionM", AMFont(26.0, NSFontWeightSemibold), AMWhite(1.0));
    _lead = AMLabel(@"Add your copy of Audition 1.5. It takes care of the rest.", AMFont(15.0, NSFontWeightRegular),
                    AMWhite(0.74));
    _fieldLabel = AMLabel(@"Your copy of Audition 1.5", AMFont(13.0, NSFontWeightMedium), AMWhite(0.88));
    _drop = [[AMDropZone alloc] initWithFrame:NSMakeRect(kCardPad, 0.0, inner, 108.0)];
    _drop.delegate = self;
    _errorLabel = AMLabel(@"", AMFont(13.0, NSFontWeightRegular), AMColor(0xffa394, 1.0));

    _serialLabel = AMLabel(@"Serial number", AMFont(13.0, NSFontWeightMedium), AMWhite(0.88));
    _serialBox = [[AMBoxView alloc] initWithFrame:NSMakeRect(kCardPad, 0.0, inner, 46.0)];
    _serialBox.radius = 14.0;
    _serialBox.fill = AMColor(0x020605, 0.6);
    _serialBox.border = AMWhite(0.24);
    _serialField = [[NSTextField alloc] initWithFrame:NSMakeRect(14.0, 12.0, inner - 28.0, 22.0)];
    _serialField.bordered = NO;
    _serialField.bezeled = NO;
    _serialField.drawsBackground = NO;
    _serialField.focusRingType = NSFocusRingTypeNone;
    _serialField.font = AMMonoFont(16.0);
    _serialField.textColor = AMWhite(1.0);
    _serialField.usesSingleLineMode = YES;
    _serialField.cell.scrollable = YES;
    NSDictionary<NSAttributedStringKey, id> *hint = @{
        NSFontAttributeName : AMMonoFont(16.0),
        NSForegroundColorAttributeName : AMWhite(0.5)
    };
    _serialField.placeholderAttributedString = [[NSAttributedString alloc] initWithString:@"0000-0000-0000-0000-0000-0000"
                                                                               attributes:hint];
    [_serialField setAccessibilityLabel:@"Serial number"];
    [_serialBox addSubview:_serialField];
    _serialNote = AMLabel(@"Adobe's own installer opens next, in a window of its own. Go through it as you would "
                          @"on a PC, and type your serial number there when it asks. AuditionM never sees or keeps it.",
                          AMFont(13.0, NSFontWeightRegular), AMWhite(0.8));

    _lock = [AMGlyph glyph:AMGlyphLock color:AMWhite(0.74) frame:NSMakeRect(kCardPad, 0.0, 18.0, 18.0)];
    _footNote = AMLabel(@"Stays on this Mac. Nothing is uploaded.", AMFont(13.0, NSFontWeightRegular), AMWhite(0.74));
    _start = [AMButton buttonWithTitle:@"Start" style:AMButtonStylePrimary target:self action:@selector(startClicked:)];
    _start.keyEquivalent = @"\r";

    for (NSView *view in @[
             _eyebrow, _heading, _lead, _fieldLabel, _drop, _errorLabel, _serialLabel, _serialBox, _serialNote, _lock,
             _footNote, _start
         ]) {
        [content addSubview:view];
    }
    [self layoutForm];
}

- (void)layoutForm {
    CGFloat x = kCardPad;
    CGFloat width = kCardWidth - kCardPad * 2.0;
    CGFloat y = kCardPad;
    CGFloat height;

    _eyebrow.frame = NSMakeRect(x, y, width, 16.0);
    y += 16.0 + 6.0;
    _heading.frame = NSMakeRect(x, y, width, 32.0);
    y += 32.0 + 6.0;
    height = AMLabelHeight(_lead, width);
    _lead.frame = NSMakeRect(x, y, width, height);
    y += height + 22.0;

    _fieldLabel.frame = NSMakeRect(x, y, width, 18.0);
    y += 18.0 + 8.0;
    _drop.frame = NSMakeRect(x, y, width, 108.0);
    y += 108.0;

    BOOL hasError = _error.length > 0;
    _errorLabel.hidden = !hasError;
    if (hasError) {
        _errorLabel.stringValue = _error;
        height = AMLabelHeight(_errorLabel, width);
        _errorLabel.frame = NSMakeRect(x, y + 10.0, width, height);
        y += 10.0 + height;
    }

    BOOL installer = (_state == AMPackageInstaller);
    _serialLabel.hidden = YES;
    _serialBox.hidden = YES;
    _serialNote.hidden = !installer;
    if (installer) {
        y += 16.0;
        height = AMLabelHeight(_serialNote, width);
        _serialNote.frame = NSMakeRect(x, y, width, height);
        y += height;
    }

    y += 26.0;
    CGFloat buttonWidth = MAX(95.0, [_start fittingWidth]);
    _start.frame = NSMakeRect(x + width - buttonWidth, y, buttonWidth, 46.0);
    _lock.frame = NSMakeRect(x, y + 14.0, 18.0, 18.0);
    CGFloat noteWidth = width - 18.0 - 12.0 - 12.0 - buttonWidth;
    height = AMLabelHeight(_footNote, noteWidth);
    _footNote.frame = NSMakeRect(x + 18.0 + 12.0, y + (46.0 - height) / 2.0, noteWidth, height);
    y += 46.0 + kCardPad;

    CGFloat cardY = kTitleBar + (kHeight - kTitleBar - kBottomPad - y) / 2.0;
    _card.frame = NSMakeRect(kCardX, MAX(kTitleBar - 8.0, cardY), kCardWidth, y);
    _card.needsDisplay = YES;
}

- (void)setError:(NSString *)text {
    _error = [text copy];
    [self layoutForm];
}

- (void)dropZoneReceivedPath:(NSString *)path {
    [self choosePath:path];
}

- (void)dropZoneWantsChooser {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.message = @"Choose the Audition15-Transfer.zip made on your PC, or Adobe's Audition 1.5 installer, "
                    @"disc, copy of the disc, or disc image.";
    panel.prompt = @"Choose";
    __weak typeof(self) weakSelf = self;
    [panel beginSheetModalForWindow:self.window
                  completionHandler:^(NSModalResponse result) {
                    NSURL *url = panel.URL;
                    if (result == NSModalResponseOK && url != nil) {
                        [weakSelf choosePath:url.path];
                    }
                  }];
}

- (void)choosePath:(NSString *)path {
    _path = [path copy];
    _error = nil;
    NSString *name = path.lastPathComponent;
    NSString *extension = path.pathExtension.lowercaseString;
    if ([@[@"exe", @"msi", @"iso", @"cdr", @"dmg", @"img", @"toast"] containsObject:extension]) {
        _state = AMPackageInstaller;
        [_drop showFile:name note:@"Adobe's installer" good:YES];
        [self layoutForm];
        return;
    }
    _state = AMPackageChecking;
    [_drop showFile:name note:@"Checking" good:NO];
    [self layoutForm];
    if (self.checker == nil) {
        [self finishedCheck:0 ofPath:path];
        return;
    }
    __weak typeof(self) weakSelf = self;
    self.checker(path, ^(NSInteger code) {
      [weakSelf finishedCheck:code ofPath:path];
    });
}

- (void)finishedCheck:(NSInteger)code ofPath:(NSString *)path {
    if (![path isEqualToString:_path]) {
        return; /* a newer choice has replaced this one */
    }
    NSString *name = path.lastPathComponent;
    switch (code) {
        case 0:
            _state = AMPackageGood;
            _error = nil;
            [_drop showFile:name note:@"Audition 1.5 transfer package" good:YES];
            break;
        case 6:
            _state = AMPackageInstaller;
            _error = nil;
            [_drop showFile:name note:@"Adobe's installer" good:YES];
            break;
        case 4:
            _state = AMPackageBad;
            _error = @"That package is not Audition 1.5. AuditionM only runs version 1.5.";
            [_drop showFile:name note:@"A different version" good:NO];
            break;
        case 2:
            _state = AMPackageBad;
            _error = @"That file could not be opened. Copy it from your PC again, then choose it here.";
            [_drop showFile:name note:@"Could not be opened" good:NO];
            break;
        default:
            _state = AMPackageBad;
            _error = @"That is not an Audition 1.5 transfer package. Make one on your Windows PC with "
                     @"package-install.ps1 from the project's tools folder.";
            [_drop showFile:name note:@"Not a transfer package" good:NO];
            break;
    }
    [self layoutForm];
}

- (void)startClicked:(id)sender {
    (void)sender;
    [self pressStart];
}

- (void)pressStart {
    switch (_state) {
        case AMPackageGood:
        case AMPackageInstaller:
            if (_path != nil) {
                NSString *path = _path;
                [self beginSteps];
                if (self.onStart != nil) {
                    self.onStart(path);
                }
            }
            break;
        case AMPackageChecking:
            break;
        case AMPackageNone:
            [self setError:@"Choose your Audition 1.5 transfer package, or Adobe's installer or disc, first."];
            break;
        case AMPackageBad:
            break; /* what is wrong is already on screen */
    }
}

#pragma mark Steps

- (void)buildSteps {
    _steps = [[AMFlippedView alloc] initWithFrame:_root.bounds];
    [_root addSubview:_steps];

    CGFloat cardWidth = 520.0;
    CGFloat cardHeight = 24.0 + 22.0 * 3.0 + 14.0 * 2.0 + 20.0 + 6.0 + 24.0;
    CGFloat blockHeight = 190.0 + 18.0 + 44.0 + 18.0 + cardHeight + 18.0 + 18.0;
    CGFloat y = kTitleBar + (kHeight - kTitleBar - kBottomPad - blockHeight) / 2.0;

    NSImageView *speaker = AMPicture(@"speaker", NSMakeRect((kWidth - 190.0) / 2.0, y, 190.0, 190.0));
    [speaker setAccessibilityLabel:@"AuditionM"];
    AMAddShadow(speaker, 10.0, 18.0, 0.6);
    [_steps addSubview:speaker];
    y += 190.0 + 18.0;

    NSImageView *heading = AMPicture(@"settingup-white", NSMakeRect((kWidth - 350.5) / 2.0, y, 350.5, 44.0));
    [heading setAccessibilityLabel:@"Setting up AuditionM"];
    AMAddShadow(heading, 2.0, 12.0, 0.85);
    [_steps addSubview:heading];
    y += 44.0 + 18.0;

    AMGlassView *card = [[AMGlassView alloc] initWithFrame:NSMakeRect((kWidth - cardWidth) / 2.0, y, cardWidth, cardHeight)
                                                    radius:28.0
                                                  backdrop:_backdrop];
    [_steps addSubview:card];
    AMFlippedView *content = card.content;
    CGFloat inner = cardWidth - 56.0;

    NSArray<NSString *> *names = @[@"Preparing this Mac", @"Installing your copy of Audition 1.5", @"Finding your Mac plugins"];
    NSMutableArray<AMGlyph *> *icons = [NSMutableArray array];
    NSMutableArray<NSTextField *> *titles = [NSMutableArray array];
    NSMutableArray<NSTextField *> *details = [NSMutableArray array];
    CGFloat rowY = 24.0;
    for (NSString *name in names) {
        AMGlyph *icon = [AMGlyph glyph:AMGlyphPending color:AMWhite(0.45) frame:NSMakeRect(28.0, rowY + 1.0, 20.0, 20.0)];
        icon.lineWidth = 2.0;
        [content addSubview:icon];
        [icons addObject:icon];

        NSTextField *detail = AMLabel(@"", AMFont(13.0, NSFontWeightRegular), AMWhite(0.74));
        detail.alignment = NSTextAlignmentRight;
        detail.frame = NSMakeRect(28.0 + inner - 120.0, rowY + 2.0, 120.0, 18.0);
        [content addSubview:detail];
        [details addObject:detail];

        NSTextField *title = AMLabel(name, AMFont(15.0, NSFontWeightRegular), AMWhite(0.62));
        title.usesSingleLineMode = YES;
        title.maximumNumberOfLines = 1;
        title.cell.wraps = NO;
        title.lineBreakMode = NSLineBreakByTruncatingTail;
        title.frame = NSMakeRect(28.0 + 20.0 + 12.0, rowY, inner - 32.0 - 120.0 - 8.0, 22.0);
        [content addSubview:title];
        [titles addObject:title];

        rowY += 22.0 + 14.0;
    }
    _icons = icons;
    _titles = titles;
    _details = details;

    _bar = [[AMBar alloc] initWithFrame:NSMakeRect(28.0, rowY + 6.0, inner, 6.0)];
    [content addSubview:_bar];
    y += cardHeight + 18.0;

    NSTextField *note = AMLabel(@"This happens once. You can keep using your Mac.", AMFont(13.0, NSFontWeightRegular),
                                AMWhite(0.9));
    AMAddShadow(note, 1.0, 8.0, 0.95);
    note.alignment = NSTextAlignmentCenter;
    note.frame = NSMakeRect(0.0, y, kWidth, 18.0);
    [_steps addSubview:note];
    _stepsNote = note;
}

- (void)beginSteps {
    if (_showingProgress) {
        return;
    }
    _showingProgress = YES;
    _form.hidden = YES;
    _steps.hidden = NO;
    [_window standardWindowButton:NSWindowCloseButton].enabled = NO;
    [self applyPhase];
    __weak typeof(self) weakSelf = self;
    _timer = [NSTimer timerWithTimeInterval:1.0 / 30.0
                                    repeats:YES
                                      block:^(NSTimer *timer) {
                                        (void)timer;
                                        [weakSelf tick];
                                      }];
    [[NSRunLoop mainRunLoop] addTimer:_timer forMode:NSRunLoopCommonModes];
}

- (void)endSteps {
    [_timer invalidate];
    _timer = nil;
    _showingProgress = NO;
    _phase = -1;
    _done = 0;
    _total = 0;
    _steps.hidden = YES;
    _form.hidden = NO;
    [_window standardWindowButton:NSWindowCloseButton].enabled = YES;
}

- (void)applyPhase {
    for (NSUInteger index = 0; index < _icons.count; index++) {
        NSInteger step = (NSInteger)index;
        AMGlyph *icon = _icons[index];
        NSTextField *title = _titles[index];
        NSTextField *detail = _details[index];
        if (step < _phase) {
            icon.kind = AMGlyphDone;
            icon.color = AMMint();
            title.font = AMFont(15.0, NSFontWeightRegular);
            title.textColor = AMWhite(0.74);
            detail.stringValue = @"Done";
        } else if (step == _phase) {
            icon.kind = AMGlyphActive;
            icon.color = AMMint();
            title.font = AMFont(15.0, NSFontWeightMedium);
            title.textColor = AMWhite(1.0);
            detail.stringValue = [self detailForPhase:step];
        } else {
            icon.kind = AMGlyphPending;
            icon.color = AMWhite(0.45);
            title.font = AMFont(15.0, NSFontWeightRegular);
            title.textColor = AMWhite(0.62);
            detail.stringValue = @"";
        }
    }
}

- (NSString *)detailForPhase:(NSInteger)phase {
    switch (phase) {
        case 0:
            return @"About a minute";
        case 1:
            return _byInstaller ? @"In Adobe's installer" : @"A few seconds";
        case 2:
            if (_total > 0) {
                return [NSString stringWithFormat:@"%ld of %ld", (long)MIN(_done, _total), (long)_total];
            }
            return @"Checking";
        default:
            return @"";
    }
}

/* Thirty times a second: turn the busy icon and move the bar along. */
- (void)tick {
    if (_phase >= 0 && _phase < (NSInteger)_icons.count) {
        AMGlyph *icon = _icons[(NSUInteger)_phase];
        icon.angle = fmod(icon.angle + 9.0, 360.0);
    }
    NSTimeInterval elapsed = (_phaseStart != nil) ? -[_phaseStart timeIntervalSinceNow] : 0.0;
    CGFloat target;
    switch (_phase) {
        case 0: /* no real measure: creep towards the end of this step's share */
            target = 0.03 + 0.35 * (1.0 - exp(-elapsed / 45.0));
            break;
        case 1:
            target = 0.40 + 0.15 * (1.0 - exp(-elapsed / (_byInstaller ? 180.0 : 6.0)));
            break;
        case 2:
            if (_total > 0) {
                target = 0.58 + 0.40 * ((CGFloat)MIN(_done, _total) / (CGFloat)_total);
            } else {
                target = 0.58 + 0.30 * (1.0 - exp(-elapsed / 30.0));
            }
            break;
        case 3:
            target = 1.0;
            break;
        default:
            target = 0.0;
            break;
    }
    /* Never backwards, and ease towards the target instead of jumping. */
    CGFloat now = _bar.fraction;
    if (target > now) {
        _bar.fraction = now + (target - now) * 0.12;
    }
}

- (void)showPhase:(NSString *)phase {
    BOOL installer = [phase isEqualToString:@"installer"];
    NSUInteger index = installer ? 1 : [@[@"prepare", @"install", @"plugins", @"done"] indexOfObject:phase];
    if (index == NSNotFound) {
        return;
    }
    if (installer || index == 0) {
        _byInstaller = installer;
    }
    _stepsNote.stringValue = (installer ? @"Adobe's installer is open in its own window. Type your serial number there when it asks."
                                        : @"This happens once. You can keep using your Mac.");
    [self beginSteps];
    _phase = (NSInteger)index;
    _phaseStart = [NSDate date];
    [self applyPhase];
}

- (void)setDone:(NSInteger)done ofTotal:(NSInteger)total {
    _done = done;
    _total = total;
    if (_showingProgress && _phase == 2) {
        _details[2].stringValue = [self detailForPhase:2];
    }
}

#pragma mark Showing and closing

- (void)show {
    [AMPresence show:_window];
}

- (void)showFormWithError:(NSString *)error {
    if (_showingProgress) {
        [self endSteps];
    }
    if (error.length > 0) {
        _error = [error copy];
        if (_path != nil) {
            /* The copy that was chosen turned out not to be usable. */
            _state = AMPackageBad;
            [_drop showFile:_path.lastPathComponent note:@"Could not be used" good:NO];
        } else {
            _state = AMPackageNone;
        }
    }
    [self layoutForm];
    [self show];
}

- (void)close {
    [_timer invalidate];
    _timer = nil;
    _window.delegate = nil;
    [AMPresence hide:_window];
}

- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    return !_showingProgress;
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [_timer invalidate];
    _timer = nil;
    [AMPresence hide:_window];
    if (self.onCancel != nil) {
        self.onCancel();
    }
}

@end
