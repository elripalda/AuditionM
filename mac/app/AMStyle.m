/*
 * Colours, type and the small drawn pieces every window shares.
 */
#import "AM.h"
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>

#pragma mark - Colours, pictures, type

NSColor *AMColor(unsigned rgb, CGFloat alpha) {
    return [NSColor colorWithSRGBRed:((rgb >> 16) & 0xffu) / 255.0
                               green:((rgb >> 8) & 0xffu) / 255.0
                                blue:(rgb & 0xffu) / 255.0
                               alpha:alpha];
}

NSColor *AMWhite(CGFloat alpha) {
    return [NSColor colorWithSRGBRed:1.0 green:1.0 blue:1.0 alpha:alpha];
}

NSColor *AMMint(void) {
    return AMColor(0x4fe3a1, 1.0);
}

NSColor *AMGround(void) {
    return AMColor(0x020605, 1.0);
}

NSImage *AMImage(NSString *name) {
    static NSMutableDictionary<NSString *, NSImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      cache = [NSMutableDictionary dictionary];
    });
    NSImage *image = cache[name];
    if (image != nil) {
        return image;
    }
    NSString *file = [NSString stringWithFormat:@"ui/%@.png", name];
    NSString *path = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:file];
    image = [[NSImage alloc] initWithContentsOfFile:path];
    if (image != nil) {
        cache[name] = image;
    }
    return image;
}

NSImageView *AMPicture(NSString *name, NSRect frame) {
    NSImageView *view = [[NSImageView alloc] initWithFrame:frame];
    view.image = AMImage(name);
    view.imageScaling = NSImageScaleProportionallyUpOrDown;
    view.imageAlignment = NSImageAlignCenter;
    view.imageFrameStyle = NSImageFrameNone;
    view.editable = NO;
    return view;
}

NSFont *AMFont(CGFloat size, NSFontWeight weight) {
    return [NSFont systemFontOfSize:size weight:weight];
}

NSFont *AMMonoFont(CGFloat size) {
    return [NSFont monospacedSystemFontOfSize:size weight:NSFontWeightMedium];
}

NSTextField *AMLabel(NSString *text, NSFont *font, NSColor *color) {
    NSTextField *label = [NSTextField labelWithString:text];
    label.font = font;
    label.textColor = color;
    label.drawsBackground = NO;
    label.bordered = NO;
    label.editable = NO;
    label.selectable = NO;
    label.usesSingleLineMode = NO;
    label.lineBreakMode = NSLineBreakByWordWrapping;
    label.maximumNumberOfLines = 0;
    NSCell *cell = label.cell;
    cell.wraps = YES;
    cell.scrollable = NO;
    return label;
}

NSTextField *AMCapsLabel(NSString *text, CGFloat size, NSColor *color) {
    NSFont *font = AMMonoFont(size);
    NSTextField *label = AMLabel(text, font, color);
    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName : font,
        NSForegroundColorAttributeName : color,
        NSKernAttributeName : @(2.5),
    };
    label.attributedStringValue = [[NSAttributedString alloc] initWithString:text attributes:attributes];
    return label;
}

CGFloat AMLabelHeight(NSTextField *label, CGFloat width) {
    NSSize size = [label.cell cellSizeForBounds:NSMakeRect(0, 0, width, 100000)];
    return ceil(size.height);
}

void AMDrawMeter(NSRect rect) {
    CGFloat stops[] = {0.0, 0.55, 0.78, 0.90, 1.0};
    NSArray<NSColor *> *colors = @[
        AMColor(0x2fd28a, 1.0), AMColor(0x4fe3a1, 1.0), AMColor(0xe8d64a, 1.0), AMColor(0xf08a3c, 1.0),
        AMColor(0xe0453a, 1.0)
    ];
    NSGradient *gradient = [[NSGradient alloc] initWithColors:colors
                                                  atLocations:stops
                                                   colorSpace:[NSColorSpace sRGBColorSpace]];
    [gradient drawInRect:rect angle:0.0];
    [AMGround() setFill];
    for (CGFloat x = NSMinX(rect) + 10.0; x < NSMaxX(rect); x += 12.0) {
        NSRectFill(NSMakeRect(x, NSMinY(rect), 2.0, NSHeight(rect)));
    }
}

void AMAddShadow(NSView *view, CGFloat drop, CGFloat blur, CGFloat alpha) {
    NSShadow *shadow = [[NSShadow alloc] init];
    shadow.shadowColor = [NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:alpha];
    shadow.shadowOffset = NSMakeSize(0.0, -drop);
    shadow.shadowBlurRadius = blur;
    view.wantsLayer = YES;
    view.shadow = shadow;
}

/* Where a picture goes to fill a box while keeping its shape (CSS "cover"). */
static NSRect AMCoverRect(NSSize picture, NSRect box) {
    CGFloat scale = MAX(NSWidth(box) / picture.width, NSHeight(box) / picture.height);
    NSSize size = NSMakeSize(picture.width * scale, picture.height * scale);
    return NSMakeRect(NSMidX(box) - size.width / 2.0, NSMidY(box) - size.height / 2.0, size.width, size.height);
}

/* Out of focus and a little richer in colour, as through frosted glass. */
static NSImage *AMFrosted(NSImage *image, CGFloat radius, CGFloat saturation) {
    NSRect rect = NSMakeRect(0.0, 0.0, image.size.width, image.size.height);
    CGImageRef source = [image CGImageForProposedRect:&rect context:nil hints:nil];
    if (source == NULL) {
        return image;
    }
    CIImage *input = [CIImage imageWithCGImage:source];
    CIFilter *blur = [CIFilter filterWithName:@"CIGaussianBlur"];
    [blur setValue:[input imageByClampingToExtent] forKey:kCIInputImageKey];
    [blur setValue:@(radius) forKey:kCIInputRadiusKey];
    CIFilter *colour = [CIFilter filterWithName:@"CIColorControls"];
    [colour setValue:blur.outputImage forKey:kCIInputImageKey];
    [colour setValue:@(saturation) forKey:kCIInputSaturationKey];
    CIImage *output = colour.outputImage;
    if (output == nil) {
        return image;
    }
    CIContext *context = [CIContext contextWithOptions:nil];
    CGImageRef result = [context createCGImage:output fromRect:input.extent];
    if (result == NULL) {
        return image;
    }
    NSImage *frosted = [[NSImage alloc] initWithCGImage:result size:image.size];
    CGImageRelease(result);
    return frosted;
}

#pragma mark - Plain views

@implementation AMFlippedView

- (BOOL)isFlipped {
    return YES;
}

@end

@implementation AMBackdropView {
    NSImage *_frosted;
    NSSize _frostedSize;
    CGFloat _frostedOpacity;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _waveOpacity = 0.4;
        _showsMeter = YES;
    }
    return self;
}

- (NSImage *)frostedImage {
    NSSize size = self.bounds.size;
    if (size.width < 1.0 || size.height < 1.0) {
        return nil;
    }
    if (_frosted != nil && NSEqualSizes(size, _frostedSize) && _frostedOpacity == self.waveOpacity) {
        return _frosted;
    }
    CGFloat opacity = self.waveOpacity;
    NSImage *plain = [NSImage imageWithSize:size
                                    flipped:NO
                             drawingHandler:^BOOL(NSRect rect) {
                               [AMGround() setFill];
                               NSRectFill(rect);
                               NSImage *wave = AMImage(@"wave");
                               if (wave != nil && wave.size.width > 0.0 && wave.size.height > 0.0) {
                                   [wave drawInRect:AMCoverRect(wave.size, rect)
                                           fromRect:NSZeroRect
                                          operation:NSCompositingOperationSourceOver
                                           fraction:opacity];
                               }
                               return YES;
                             }];
    _frosted = AMFrosted(plain, 26.0, 1.6);
    _frostedSize = size;
    _frostedOpacity = opacity;
    return _frosted;
}

- (BOOL)isOpaque {
    return YES;
}

/* Opaque views do not move the window by default; the backdrop should. */
- (BOOL)mouseDownCanMoveWindow {
    return YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    [AMGround() setFill];
    NSRectFill(bounds);

    NSImage *wave = AMImage(@"wave");
    if (wave != nil && self.waveOpacity > 0.0 && wave.size.width > 0.0 && wave.size.height > 0.0) {
        [wave drawInRect:AMCoverRect(wave.size, bounds)
                fromRect:NSZeroRect
               operation:NSCompositingOperationSourceOver
                fraction:self.waveOpacity
          respectFlipped:YES
                   hints:nil];
    }
    if (self.showsMeter) {
        AMDrawMeter(NSMakeRect(0.0, NSHeight(bounds) - 8.0, NSWidth(bounds), 8.0));
    }
}

@end

@implementation AMMeterView

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    AMDrawMeter(self.bounds);
}

@end

@implementation AMBoxView

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _fill = [NSColor clearColor];
        _radius = 12.0;
    }
    return self;
}

- (void)setFill:(NSColor *)fill {
    _fill = fill;
    self.needsDisplay = YES;
}

- (void)setBorder:(NSColor *)border {
    _border = border;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect shape = NSInsetRect(self.bounds, 0.75, 0.75);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:shape xRadius:self.radius yRadius:self.radius];
    [self.fill setFill];
    [path fill];
    if (self.border != nil) {
        path.lineWidth = self.dashed ? 1.5 : 1.0;
        if (self.dashed) {
            CGFloat pattern[] = {5.0, 4.0};
            [path setLineDash:pattern count:2 phase:0.0];
        }
        [self.border setStroke];
        [path stroke];
    }
}

@end

#pragma mark - Glass card

/* Draws the glass: backdrop out of focus, tint, hairline, a lighter top edge. */
@interface AMGlassFace : AMFlippedView
@property (nonatomic) CGFloat radius;
@property (nonatomic, weak) AMBackdropView *backdrop;
@end

@implementation AMGlassFace

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    NSRect shape = NSInsetRect(bounds, 0.5, 0.5);
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:shape xRadius:self.radius yRadius:self.radius];

    AMBackdropView *backdrop = self.backdrop;
    NSImage *frosted = [backdrop frostedImage];
    if (frosted != nil) {
        /* The part of the backdrop this card covers. The picture's rows run upwards. */
        NSRect covered = [self convertRect:bounds toView:backdrop];
        NSRect part = NSMakeRect(NSMinX(covered), NSHeight(backdrop.bounds) - NSMaxY(covered), NSWidth(covered),
                                 NSHeight(covered));
        [NSGraphicsContext saveGraphicsState];
        [path addClip];
        [frosted drawInRect:bounds
                   fromRect:part
                  operation:NSCompositingOperationSourceOver
                   fraction:1.0
             respectFlipped:YES
                      hints:nil];
        [NSGraphicsContext restoreGraphicsState];
    }
    [AMColor(0x06100c, (frosted != nil) ? 0.6 : 0.88) setFill];
    [path fill];
    path.lineWidth = 1.0;
    [AMWhite(0.2) setStroke];
    [path stroke];

    NSBezierPath *shine = [NSBezierPath bezierPath];
    [shine moveToPoint:NSMakePoint(self.radius, 1.5)];
    [shine lineToPoint:NSMakePoint(NSWidth(bounds) - self.radius, 1.5)];
    shine.lineWidth = 1.0;
    [AMWhite(0.16) setStroke];
    [shine stroke];
}

@end

@implementation AMGlassView {
    AMGlassFace *_face;
}

- (instancetype)initWithFrame:(NSRect)frame radius:(CGFloat)radius backdrop:(AMBackdropView *)backdrop {
    if ((self = [super initWithFrame:frame])) {
        NSRect bounds = NSMakeRect(0.0, 0.0, NSWidth(frame), NSHeight(frame));
        NSAutoresizingMaskOptions fill = NSViewWidthSizable | NSViewHeightSizable;

        _face = [[AMGlassFace alloc] initWithFrame:bounds];
        _face.radius = radius;
        _face.backdrop = backdrop;
        _face.autoresizingMask = fill;
        [self addSubview:_face];

        _content = [[AMFlippedView alloc] initWithFrame:bounds];
        _content.autoresizingMask = fill;
        [self addSubview:_content];
    }
    return self;
}

- (instancetype)initWithFrame:(NSRect)frame {
    return [self initWithFrame:frame radius:24.0 backdrop:nil];
}

/* Moving the card changes which part of the backdrop shows through it. */
- (void)setFrame:(NSRect)frame {
    [super setFrame:frame];
    _face.needsDisplay = YES;
}

@end

#pragma mark - Button

@implementation AMButton

+ (instancetype)buttonWithTitle:(NSString *)title style:(AMButtonStyle)style target:(id)target action:(SEL)action {
    AMButton *button = [[self alloc] initWithFrame:NSMakeRect(0.0, 0.0, 100.0, 44.0)];
    button.title = title;
    button.style = style;
    button.target = target;
    button.action = action;
    button.bordered = NO;
    [button setButtonType:NSButtonTypeMomentaryChange];
    button.focusRingType = NSFocusRingTypeNone;
    return button;
}

- (BOOL)wantsUpdateLayer {
    return NO;
}

- (void)setStyle:(AMButtonStyle)style {
    _style = style;
    self.needsDisplay = YES;
}

- (NSDictionary<NSAttributedStringKey, id> *)titleAttributes {
    switch (self.style) {
        case AMButtonStylePrimary:
            return @{
                NSFontAttributeName : AMFont(15.0, NSFontWeightSemibold),
                NSForegroundColorAttributeName : AMColor(0x03130c, 1.0)
            };
        case AMButtonStyleGlass:
            return @{NSFontAttributeName : AMFont(14.0, NSFontWeightMedium), NSForegroundColorAttributeName : AMWhite(1.0)};
        case AMButtonStyleRow:
            return @{NSFontAttributeName : AMFont(14.0, NSFontWeightRegular), NSForegroundColorAttributeName : AMWhite(0.94)};
    }
    return @{};
}

- (CGFloat)fittingWidth {
    NSSize size = [self.title sizeWithAttributes:[self titleAttributes]];
    CGFloat padding = (self.style == AMButtonStylePrimary) ? 30.0 : 18.0;
    return ceil(size.width) + padding * 2.0;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    BOOL pressed = [self.cell isHighlighted];
    if (!self.enabled) {
        CGContextSetAlpha([NSGraphicsContext currentContext].CGContext, 0.45);
    }

    CGFloat radius = (self.style == AMButtonStyleRow) ? 12.0 : NSHeight(bounds) / 2.0;
    NSBezierPath *path = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(bounds, 0.5, 0.5)
                                                         xRadius:radius
                                                         yRadius:radius];
    path.lineWidth = 1.0;
    switch (self.style) {
        case AMButtonStylePrimary: {
            NSColor *mint = AMMint();
            NSColor *down = [mint blendedColorWithFraction:0.16 ofColor:[NSColor blackColor]];
            [((pressed && down != nil) ? down : mint) setFill];
            [path fill];
            break;
        }
        case AMButtonStyleGlass:
            [AMWhite(pressed ? 0.2 : 0.1) setFill];
            [path fill];
            [AMWhite(0.28) setStroke];
            [path stroke];
            break;
        case AMButtonStyleRow:
            [AMWhite(pressed ? 0.16 : 0.06) setFill];
            [path fill];
            [(self.emphasized ? [AMMint() colorWithAlphaComponent:0.7] : AMWhite(0.16)) setStroke];
            [path stroke];
            break;
    }

    NSAttributedString *title = [[NSAttributedString alloc] initWithString:self.title
                                                                attributes:[self titleAttributes]];
    NSSize size = title.size;
    CGFloat x = (self.style == AMButtonStyleRow) ? 16.0 : (NSWidth(bounds) - size.width) / 2.0;
    [title drawAtPoint:NSMakePoint(x, (NSHeight(bounds) - size.height) / 2.0 - 0.5)];
}

@end

#pragma mark - Line icons

@implementation AMGlyph

+ (instancetype)glyph:(AMGlyphKind)kind color:(NSColor *)color frame:(NSRect)frame {
    AMGlyph *glyph = [[self alloc] initWithFrame:frame];
    glyph.color = color;
    glyph.kind = kind;
    return glyph;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _color = AMWhite(1.0);
        _lineWidth = 1.6;
    }
    return self;
}

- (void)setKind:(AMGlyphKind)kind {
    _kind = kind;
    self.needsDisplay = YES;
}

- (void)setColor:(NSColor *)color {
    _color = color;
    self.needsDisplay = YES;
}

- (void)setAngle:(CGFloat)angle {
    _angle = angle;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSAffineTransform *grid = [NSAffineTransform transform];
    [grid scaleBy:NSWidth(self.bounds) / 24.0];
    [grid concat];

    NSBezierPath *path = [NSBezierPath bezierPath];
    path.lineCapStyle = NSLineCapStyleRound;
    path.lineJoinStyle = NSLineJoinStyleRound;
    path.lineWidth = self.lineWidth;
    NSPoint centre = NSMakePoint(12.0, 12.0);

    switch (self.kind) {
        case AMGlyphDownload:
            [path moveToPoint:NSMakePoint(12.0, 4.0)];
            [path lineToPoint:NSMakePoint(12.0, 15.0)];
            [path moveToPoint:NSMakePoint(7.5, 10.5)];
            [path lineToPoint:NSMakePoint(12.0, 15.0)];
            [path lineToPoint:NSMakePoint(16.5, 10.5)];
            [path moveToPoint:NSMakePoint(4.5, 19.5)];
            [path lineToPoint:NSMakePoint(19.5, 19.5)];
            break;
        case AMGlyphLock:
            [path appendBezierPathWithRoundedRect:NSMakeRect(5.0, 11.0, 14.0, 9.0) xRadius:2.5 yRadius:2.5];
            [path moveToPoint:NSMakePoint(8.0, 11.0)];
            [path lineToPoint:NSMakePoint(8.0, 8.0)];
            [path appendBezierPathWithArcWithCenter:NSMakePoint(12.0, 8.0)
                                             radius:4.0
                                         startAngle:180.0
                                           endAngle:360.0
                                          clockwise:NO];
            [path lineToPoint:NSMakePoint(16.0, 11.0)];
            break;
        case AMGlyphPending:
            [path appendBezierPathWithOvalInRect:NSMakeRect(3.0, 3.0, 18.0, 18.0)];
            break;
        case AMGlyphActive:
            [path appendBezierPathWithArcWithCenter:centre
                                             radius:9.0
                                         startAngle:self.angle
                                           endAngle:self.angle + 270.0
                                          clockwise:NO];
            break;
        case AMGlyphDone:
            [path appendBezierPathWithOvalInRect:NSMakeRect(3.0, 3.0, 18.0, 18.0)];
            [path moveToPoint:NSMakePoint(8.0, 12.5)];
            [path lineToPoint:NSMakePoint(10.8, 15.3)];
            [path lineToPoint:NSMakePoint(16.0, 9.5)];
            break;
    }
    [self.color setStroke];
    [path stroke];
}

@end

#pragma mark - Progress bar

@implementation AMBar

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _track = AMWhite(0.16);
        _fill = AMMint();
    }
    return self;
}

- (void)setFraction:(CGFloat)fraction {
    _fraction = fraction;
    self.needsDisplay = YES;
}

- (void)setPhase:(CGFloat)phase {
    _phase = phase;
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect bounds = self.bounds;
    CGFloat radius = NSHeight(bounds) / 2.0;
    NSBezierPath *track = [NSBezierPath bezierPathWithRoundedRect:bounds xRadius:radius yRadius:radius];
    [self.track setFill];
    [track fill];

    [NSGraphicsContext saveGraphicsState];
    [track addClip];
    NSRect done;
    if (self.fraction < 0.0) {
        /* Amount unknown: a short piece that keeps sliding across. */
        CGFloat width = NSWidth(bounds) * 0.3;
        done = NSMakeRect(NSMinX(bounds) + (NSWidth(bounds) + width) * self.phase - width, NSMinY(bounds), width,
                          NSHeight(bounds));
    } else {
        done = NSMakeRect(NSMinX(bounds), NSMinY(bounds), NSWidth(bounds) * MIN(1.0, self.fraction),
                          NSHeight(bounds));
    }
    [self.fill setFill];
    [[NSBezierPath bezierPathWithRoundedRect:done xRadius:radius yRadius:radius] fill];
    [NSGraphicsContext restoreGraphicsState];
}

@end

#pragma mark - Windows

@implementation AMPanelWindow

+ (instancetype)panelWithSize:(NSSize)size radius:(CGFloat)radius {
    NSRect rect = NSMakeRect(0.0, 0.0, size.width, size.height);
    AMPanelWindow *panel = [[self alloc] initWithContentRect:rect
                                                   styleMask:NSWindowStyleMaskBorderless
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    panel.releasedWhenClosed = NO;
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.movableByWindowBackground = YES;
    panel.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    panel.title = @"AuditionM";

    AMFlippedView *root = [[AMFlippedView alloc] initWithFrame:rect];
    root.wantsLayer = YES;
    root.layer.cornerRadius = radius;
    root.layer.masksToBounds = YES;
    root.layer.backgroundColor = AMGround().CGColor;
    panel.contentView = root;
    [panel center];
    return panel;
}

- (BOOL)canBecomeKeyWindow {
    return YES;
}

- (BOOL)canBecomeMainWindow {
    return YES;
}

@end

@implementation AMPresence

static NSMutableArray<NSWindow *> *gShown;

+ (void)show:(NSWindow *)window {
    if (gShown == nil) {
        gShown = [NSMutableArray array];
    }
    if (![gShown containsObject:window]) {
        [gShown addObject:window];
    }
    if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    }
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
}

+ (void)hide:(NSWindow *)window {
    [window orderOut:nil];
    [gShown removeObject:window];
    if (gShown.count == 0) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    }
}

+ (BOOL)anyWindow {
    return gShown.count > 0;
}

@end
