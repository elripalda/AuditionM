/*
 * AuditionM - the app's native part (Contents/MacOS/Audition15).
 *
 * It draws every window the app shows before Audition's own: first-run setup,
 * progress, the launch splash and the questions the launcher asks. The
 * launcher (Resources/launcher.sh) stays in charge of what happens and tells
 * this part what to show; see AMPipes.m for how they talk.
 *
 * Views are placed by hand in flipped coordinates (origin top left), using
 * the measurements of the design boards.
 */
#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

#pragma mark - Style (AMStyle.m)

NSColor *AMColor(unsigned rgb, CGFloat alpha);
NSColor *AMWhite(CGFloat alpha);
NSColor *AMMint(void);
NSColor *AMGround(void);
/* A picture from Resources/ui, by name without ".png". */
NSImage *_Nullable AMImage(NSString *name);
NSImageView *AMPicture(NSString *name, NSRect frame);
NSFont *AMFont(CGFloat size, NSFontWeight weight);
NSFont *AMMonoFont(CGFloat size);
/* A wrapping text label with no background. */
NSTextField *AMLabel(NSString *text, NSFont *font, NSColor *color);
/* Small spaced-out capitals in the monospaced font. */
NSTextField *AMCapsLabel(NSString *text, CGFloat size, NSColor *color);
CGFloat AMLabelHeight(NSTextField *label, CGFloat width);
/* The segmented level meter that runs along the bottom edge. */
void AMDrawMeter(NSRect rect);
/* A soft dark shadow, so pictures and text stay clear over the waveform. */
void AMAddShadow(NSView *view, CGFloat drop, CGFloat blur, CGFloat alpha);

@interface AMFlippedView : NSView
@end

/* Black waveform display, optionally with the level meter at the bottom. */
@interface AMBackdropView : AMFlippedView
@property (nonatomic) CGFloat waveOpacity;
@property (nonatomic) BOOL showsMeter;
/* The same picture out of focus: what a glass panel shows of it. */
- (nullable NSImage *)frostedImage;
@end

/* Just the level meter, for where it has to sit above other pictures. */
@interface AMMeterView : AMFlippedView
@end

/* A fill with rounded corners and an optional hairline border. */
@interface AMBoxView : AMFlippedView
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic, strong, nullable) NSColor *border;
@property (nonatomic) CGFloat radius;
@property (nonatomic) BOOL dashed;
@end

/*
 * Dark glass card: the backdrop behind it out of focus, a dark tint, a
 * hairline edge. Put content in .content.
 */
@interface AMGlassView : AMFlippedView
@property (nonatomic, readonly) AMFlippedView *content;
- (instancetype)initWithFrame:(NSRect)frame radius:(CGFloat)radius backdrop:(nullable AMBackdropView *)backdrop;
@end

typedef NS_ENUM(NSInteger, AMButtonStyle) {
    AMButtonStylePrimary, /* mint pill, the one main action */
    AMButtonStyleGlass,   /* quiet pill */
    AMButtonStyleRow,     /* full-width row in a list */
};

@interface AMButton : NSButton
@property (nonatomic) AMButtonStyle style;
/* A row that Return chooses gets a mint edge. */
@property (nonatomic) BOOL emphasized;
+ (instancetype)buttonWithTitle:(NSString *)title
                          style:(AMButtonStyle)style
                         target:(nullable id)target
                         action:(nullable SEL)action;
- (CGFloat)fittingWidth;
@end

typedef NS_ENUM(NSInteger, AMGlyphKind) {
    AMGlyphDownload,
    AMGlyphLock,
    AMGlyphPending,
    AMGlyphActive,
    AMGlyphDone,
};

/* Line icons drawn in a 24 x 24 grid. AMGlyphActive is a turning arc. */
@interface AMGlyph : AMFlippedView
@property (nonatomic) AMGlyphKind kind;
@property (nonatomic, strong) NSColor *color;
@property (nonatomic) CGFloat lineWidth;
@property (nonatomic) CGFloat angle;
+ (instancetype)glyph:(AMGlyphKind)kind color:(NSColor *)color frame:(NSRect)frame;
@end

/* Thin progress bar. A fraction below zero means "busy, amount unknown". */
@interface AMBar : AMFlippedView
@property (nonatomic) CGFloat fraction;
@property (nonatomic, strong) NSColor *track;
@property (nonatomic, strong) NSColor *fill;
@property (nonatomic) CGFloat phase;
@end

/* A window without a title bar that can still take the keyboard. */
@interface AMPanelWindow : NSWindow
+ (instancetype)panelWithSize:(NSSize)size radius:(CGFloat)radius;
@end

/*
 * Keeps count of this app's own windows. With one or more showing, the app
 * has a Dock presence and comes forward; with none it goes back to being
 * invisible, so that only Audition's own Dock entry remains.
 */
@interface AMPresence : NSObject
+ (void)show:(NSWindow *)window;
+ (void)hide:(NSWindow *)window;
+ (BOOL)anyWindow;
@end

#pragma mark - Setup window (AMSetup.m)

@protocol AMDropZoneDelegate <NSObject>
- (void)dropZoneReceivedPath:(NSString *)path;
- (void)dropZoneWantsChooser;
@end

@interface AMDropZone : AMFlippedView
@property (nonatomic, weak, nullable) id<AMDropZoneDelegate> delegate;
- (void)showEmpty;
- (void)showFile:(NSString *)name note:(NSString *)note good:(BOOL)good;
@end

@interface AMSetupController : NSObject <NSWindowDelegate, AMDropZoneDelegate>
@property (nonatomic, readonly) NSWindow *window;
@property (nonatomic, readonly) BOOL showingProgress;
/* Start was pressed with a package that passed the quick check. */
@property (nonatomic, copy, nullable) void (^onStart)(NSString *path);
/* The window was closed while the form was showing. */
@property (nonatomic, copy, nullable) void (^onCancel)(void);
/* Quick check of a chosen file. Codes as launcher.sh check_package. */
@property (nonatomic, copy, nullable) void (^checker)(NSString *path, void (^done)(NSInteger code));
- (void)show;
- (void)showFormWithError:(nullable NSString *)error;
- (void)showPhase:(NSString *)phase;
- (void)setDone:(NSInteger)done ofTotal:(NSInteger)total;
- (void)choosePath:(NSString *)path;
- (void)pressStart;
- (void)close;
@end

#pragma mark - Splash (AMSplash.m)

@interface AMSplashController : NSObject
@property (nonatomic, readonly) NSWindow *window;
@property (nonatomic, readonly) BOOL showing;
- (void)show;
- (void)setStatus:(NSString *)text;
- (void)setDone:(NSInteger)done ofTotal:(NSInteger)total;
- (void)close;
@end

#pragma mark - Questions and small panels (AMDialogs.m)

@interface AMDialog : NSObject
/* buttons[0] is the default one. The answer is the clicked button's title. */
+ (void)showMessage:(NSString *)message
            buttons:(NSArray<NSString *> *)buttons
         completion:(void (^)(NSString *clicked))completion;
/* file holds "Everything (N plugins)" and then one "Maker (count)" per line. */
+ (void)chooseMakersFromFile:(NSString *)file completion:(void (^)(NSString *reply))completion;
+ (void)showMaintenance:(NSArray<NSString *> *)items completion:(void (^)(NSString *reply))completion;
/* For automated tests: answer every question with its default after a delay. */
+ (void)setAutoAnswerDelay:(NSTimeInterval)delay;
+ (nullable NSWindow *)frontWindow;
/* Closes every open question without answering it (its launcher has gone). */
+ (void)dismissAll;
@end

@interface AMProgressPanel : NSObject
+ (void)showMessage:(NSString *)message;
+ (void)setDone:(NSInteger)done ofTotal:(NSInteger)total;
+ (void)hide;
+ (nullable NSWindow *)window;
@end

#pragma mark - Talking to the launcher (AMPipes.m)

@interface AMPipes : NSObject
@property (nonatomic, readonly, copy) NSString *directory;
/* The handler runs on the main thread, once per request line. */
- (BOOL)startWithHandler:(void (^)(NSArray<NSString *> *fields))handler;
- (void)reply:(NSString *)text;
/* Drops answers that have not been collected (their launcher has gone). */
- (void)forgetReplies;
- (void)remove;
@end

#pragma mark - Running the launcher (main.m)

/*
 * Starts /bin/bash launcher.sh with the arguments. Returns 0 if it could not
 * start. With passSignals, a signal sent to this process goes on to it.
 */
pid_t AMSpawnLauncher(NSString *launcher, NSArray<NSString *> *arguments, BOOL passSignals);
/* Waits for it and returns a shell-style status (128 + signal if it was killed). */
int AMWaitFor(pid_t pid);
/* "authorized", "denied", "restricted" or "undetermined". With ask, shows the macOS question first if it was never answered; then call it off the main thread. */
NSString *AMMicrophoneStatus(BOOL ask);
BOOL AMHasInputDevice(void);

#pragma mark - The app (AMApp.m)

@interface AMApp : NSObject <NSApplicationDelegate>
- (instancetype)initWithArguments:(NSArray<NSString *> *)arguments launcher:(NSString *)launcher;
@end

/* Shows one window with made-up content for screenshots. (AMDemo.m) */
@interface AMDemo : NSObject
+ (BOOL)runMode:(NSString *)mode arguments:(NSArray<NSString *> *)arguments;
@end

NS_ASSUME_NONNULL_END
