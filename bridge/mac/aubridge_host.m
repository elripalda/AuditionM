/*
 * Native Mac helper for the plugin bridge.
 *
 * Listens on 127.0.0.1 and hosts one Audio Unit per connection, on behalf of
 * the Windows stand-in plugin running inside Audition (see ../protocol.h).
 *
 *   aubridge-host [--port N] [--exit-with PID]   serve requests
 *   aubridge-host --list                          effect Audio Units on this Mac, one per line:
 *                                                 type, subtype, manufacturer (hex) and name, tab-separated
 *   aubridge-host --describe TYPE SUBTYPE MANUF   channel and parameter counts of one Audio Unit
 */
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AUCocoaUIView.h>
#import <Cocoa/Cocoa.h>
#import <CoreAudioKit/CoreAudioKit.h>
#import <Foundation/Foundation.h>

#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

#include "../protocol.h"

#define MAX_CHANNELS 8
#define MAX_PAYLOAD (64u * 1024u * 1024u)

typedef struct {
    int fd;
    AudioUnit unit;
    BOOL initialized;
    double sampleRate;
    UInt32 blockSize;
    UInt32 maxFrames;
    UInt32 channels;
    Float64 sampleTime;
    AudioUnitParameterID *paramIDs;
    UInt32 paramCount;
    /* buffers for the block being processed */
    float *in[MAX_CHANNELS];
    float *out[MAX_CHANNELS];
    UInt32 capacity; /* frames each buffer can hold */
    UInt32 blockInputs;
    UInt32 sliceOffset;
    char name[64];
    void *window;             /* retained NSWindow showing the plugin's own interface, or NULL */
    void *bar;                /* retained BarController for the buttons under it, or NULL */
    atomic_int pendingAction; /* an AUBR_ACT_* waiting to be fetched by the stand-in */
    BOOL previewing;          /* what the host last said about its preview */
} Conn;

/* Height of the strip of buttons under the plugin's interface. */
#define BAR_HEIGHT 44

/*
 * The buttons under the plugin's interface. They do nothing themselves: each
 * leaves a note for the stand-in, which presses the real button in the host's
 * dialog. Closing the window brings the host's dialog back, so the user is
 * never left without a way to finish.
 */
@interface BarController : NSObject <NSWindowDelegate>
@property(nonatomic, assign) Conn *conn;
@property(nonatomic, strong) NSButton *previewButton;
@end

@implementation BarController
- (void)leave:(int)action {
    if (self.conn) atomic_store(&self.conn->pendingAction, action);
}
- (void)preview:(id)sender {
    (void)sender;
    [self leave:AUBR_ACT_PREVIEW];
}
- (void)ok:(id)sender {
    (void)sender;
    [self leave:AUBR_ACT_OK];
}
- (void)cancel:(id)sender {
    (void)sender;
    [self leave:AUBR_ACT_CANCEL];
}
- (void)showHost:(id)sender {
    (void)sender;
    [self leave:AUBR_ACT_SHOW_HOST];
}
- (BOOL)windowShouldClose:(NSWindow *)sender {
    (void)sender;
    [self leave:AUBR_ACT_SHOW_HOST];
    return YES;
}
@end

/* YES once the main thread runs an application event loop (serving mode). */
static BOOL g_gui;

/* ------------------------------------------------------------------ */
/* Socket helpers                                                      */
/* ------------------------------------------------------------------ */

static int read_all(int fd, void *data, size_t bytes) {
    char *p = data;
    while (bytes > 0) {
        ssize_t n = recv(fd, p, bytes, 0);
        if (n <= 0) return 0;
        p += n;
        bytes -= (size_t)n;
    }
    return 1;
}

static int write_all(int fd, const void *data, size_t bytes) {
    const char *p = data;
    while (bytes > 0) {
        ssize_t n = send(fd, p, bytes, 0);
        if (n <= 0) return 0;
        p += n;
        bytes -= (size_t)n;
    }
    return 1;
}

static int reply(int fd, uint32_t status, uint32_t a, uint32_t b, const void *payload, uint32_t bytes) {
    AubrReply r = {status, a, b, bytes};
    if (!write_all(fd, &r, sizeof(r))) return 0;
    return bytes == 0 || write_all(fd, payload, bytes);
}

/* ------------------------------------------------------------------ */
/* Audio Unit handling                                                 */
/* ------------------------------------------------------------------ */

/* The Audio Unit pulls its input through this while it renders. */
static OSStatus provide_input(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *when, UInt32 bus,
                              UInt32 frames, AudioBufferList *io) {
    Conn *c = ref;
    (void)flags;
    (void)when;
    (void)bus;
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        UInt32 source = i < c->blockInputs ? i : (c->blockInputs ? c->blockInputs - 1 : 0);
        float *src = c->blockInputs ? c->in[source] + c->sliceOffset : NULL;
        if (src == NULL) {
            if (io->mBuffers[i].mData) memset(io->mBuffers[i].mData, 0, frames * sizeof(float));
        } else if (io->mBuffers[i].mData == NULL) {
            io->mBuffers[i].mData = src;
        } else {
            memcpy(io->mBuffers[i].mData, src, frames * sizeof(float));
        }
        io->mBuffers[i].mDataByteSize = frames * (UInt32)sizeof(float);
    }
    return noErr;
}

static OSStatus set_formats(Conn *c, UInt32 channels) {
    AudioStreamBasicDescription fmt = {0};
    fmt.mSampleRate = c->sampleRate;
    fmt.mFormatID = kAudioFormatLinearPCM;
    fmt.mFormatFlags = kAudioFormatFlagsNativeFloatPacked | kAudioFormatFlagIsNonInterleaved;
    fmt.mBytesPerPacket = sizeof(float);
    fmt.mFramesPerPacket = 1;
    fmt.mBytesPerFrame = sizeof(float);
    fmt.mChannelsPerFrame = channels;
    fmt.mBitsPerChannel = 32;
    OSStatus st = AudioUnitSetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &fmt,
                                       sizeof(fmt));
    if (st != noErr) return st;
    return AudioUnitSetProperty(c->unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &fmt, sizeof(fmt));
}

/* (Re)applies sample rate, channel layout and block size, then initialises. */
static OSStatus configure(Conn *c) {
    OSStatus st;
    if (c->initialized) {
        AudioUnitUninitialize(c->unit);
        c->initialized = NO;
    }
    st = set_formats(c, 2);
    if (st == noErr) {
        c->channels = 2;
    } else {
        st = set_formats(c, 1);
        if (st != noErr) return st;
        c->channels = 1;
    }
    c->maxFrames = c->blockSize > 4096 ? c->blockSize : 4096;
    AudioUnitSetProperty(c->unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &c->maxFrames,
                         sizeof(c->maxFrames));
    AURenderCallbackStruct callback = {provide_input, c};
    st = AudioUnitSetProperty(c->unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                              sizeof(callback));
    if (st != noErr) return st;
    st = AudioUnitInitialize(c->unit);
    if (st == noErr) c->initialized = YES;
    c->sampleTime = 0;
    return st;
}

static void load_parameters(Conn *c) {
    UInt32 size = 0;
    free(c->paramIDs);
    c->paramIDs = NULL;
    c->paramCount = 0;
    if (AudioUnitGetPropertyInfo(c->unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, &size, NULL) !=
            noErr ||
        size == 0)
        return;
    c->paramIDs = malloc(size);
    if (!c->paramIDs) return;
    if (AudioUnitGetProperty(c->unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, c->paramIDs,
                             &size) != noErr) {
        free(c->paramIDs);
        c->paramIDs = NULL;
        return;
    }
    c->paramCount = size / (UInt32)sizeof(AudioUnitParameterID);
}

static BOOL param_info(Conn *c, UInt32 index, AudioUnitParameterInfo *info) {
    UInt32 size = sizeof(*info);
    if (index >= c->paramCount) return NO;
    memset(info, 0, sizeof(*info));
    return AudioUnitGetProperty(c->unit, kAudioUnitProperty_ParameterInfo, kAudioUnitScope_Global, c->paramIDs[index],
                                info, &size) == noErr;
}

static void release_info(AudioUnitParameterInfo *info) {
    if ((info->flags & kAudioUnitParameterFlag_CFNameRelease) && info->cfNameString) CFRelease(info->cfNameString);
    if ((info->flags & kAudioUnitParameterFlag_CFNameRelease) && info->unit == kAudioUnitParameterUnit_CustomUnit &&
        info->unitName)
        CFRelease(info->unitName);
}

static float to_normalised(const AudioUnitParameterInfo *info, AudioUnitParameterValue value) {
    float range = info->maxValue - info->minValue;
    if (range <= 0) return 0;
    float n = (value - info->minValue) / range;
    return n < 0 ? 0 : (n > 1 ? 1 : n);
}

static const char *unit_label(const AudioUnitParameterInfo *info) {
    switch (info->unit) {
        case kAudioUnitParameterUnit_Hertz:
            return "Hz";
        case kAudioUnitParameterUnit_Decibels:
            return "dB";
        case kAudioUnitParameterUnit_Percent:
            return "%";
        case kAudioUnitParameterUnit_Seconds:
            return "s";
        case kAudioUnitParameterUnit_Milliseconds:
            return "ms";
        case kAudioUnitParameterUnit_Cents:
            return "ct";
        case kAudioUnitParameterUnit_Degrees:
            return "deg";
        default:
            return "";
    }
}

static BOOL ensure_capacity(Conn *c, UInt32 frames) {
    if (frames <= c->capacity) return YES;
    for (int i = 0; i < MAX_CHANNELS; i++) {
        float *in = realloc(c->in[i], frames * sizeof(float));
        float *out = realloc(c->out[i], frames * sizeof(float));
        if (in) c->in[i] = in;
        if (out) c->out[i] = out;
        if (!in || !out) return NO;
    }
    c->capacity = frames;
    return YES;
}

/* Runs the block in c->in through the Audio Unit into c->out. */
static void render_block(Conn *c, UInt32 frames, UInt32 outputs) {
    UInt32 done = 0;
    BOOL failed = !c->initialized;
    UInt32 buffers = c->channels;
    struct {
        AudioBufferList list;
        AudioBuffer extra[MAX_CHANNELS - 1];
    } abl;

    while (!failed && done < frames) {
        UInt32 slice = frames - done < c->maxFrames ? frames - done : c->maxFrames;
        AudioUnitRenderActionFlags flags = 0;
        AudioTimeStamp when = {0};
        when.mFlags = kAudioTimeStampSampleTimeValid;
        when.mSampleTime = c->sampleTime;
        abl.list.mNumberBuffers = buffers;
        for (UInt32 i = 0; i < buffers; i++) {
            abl.list.mBuffers[i].mNumberChannels = 1;
            abl.list.mBuffers[i].mDataByteSize = slice * (UInt32)sizeof(float);
            abl.list.mBuffers[i].mData = c->out[i] + done;
        }
        c->sliceOffset = done;
        OSStatus st = AudioUnitRender(c->unit, &flags, &when, 0, slice, &abl.list);
        if (st != noErr) {
            fprintf(stderr, "render failed: %d\n", (int)st);
            failed = YES;
            break;
        }
        /* An Audio Unit may hand back its own buffers instead of filling ours. */
        for (UInt32 i = 0; i < buffers; i++) {
            if (abl.list.mBuffers[i].mData != c->out[i] + done && abl.list.mBuffers[i].mData)
                memcpy(c->out[i] + done, abl.list.mBuffers[i].mData, slice * sizeof(float));
        }
        c->sampleTime += slice;
        done += slice;
    }

    if (failed) {
        for (UInt32 i = 0; i < outputs; i++) {
            if (c->blockInputs)
                memcpy(c->out[i], c->in[i < c->blockInputs ? i : c->blockInputs - 1], frames * sizeof(float));
            else
                memset(c->out[i], 0, frames * sizeof(float));
        }
        return;
    }
    /* Fill outputs the unit did not produce (mono unit, stereo host). */
    for (UInt32 i = buffers; i < outputs; i++) memcpy(c->out[i], c->out[buffers - 1], frames * sizeof(float));
}

/* ------------------------------------------------------------------ */
/* The plugin's own window                                             */
/* ------------------------------------------------------------------ */

/*
 * The interface an Audio Unit provides for itself (a compressor's front panel,
 * say), or Apple's generic controls when it provides none. Main thread only.
 */
static NSView *make_plugin_view(AudioUnit unit) {
    NSView *view = nil;
    UInt32 size = 0;
    Boolean writable = false;

    if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, &size, &writable) ==
            noErr &&
        size >= sizeof(AudioUnitCocoaViewInfo)) {
        AudioUnitCocoaViewInfo *info = malloc(size);
        if (info && AudioUnitGetProperty(unit, kAudioUnitProperty_CocoaUI, kAudioUnitScope_Global, 0, info, &size) ==
                        noErr) {
            UInt32 classes = (size - (UInt32)sizeof(CFURLRef)) / (UInt32)sizeof(CFStringRef);
            NSURL *location = (__bridge_transfer NSURL *)info->mCocoaAUViewBundleLocation;
            NSString *className = classes > 0 ? (__bridge NSString *)info->mCocoaAUViewClass[0] : nil;
            NSBundle *bundle = location ? [NSBundle bundleWithURL:location] : nil;
            Class factoryClass = (bundle && className) ? [bundle classNamed:className] : Nil;
            if (factoryClass) {
                id factory = [[factoryClass alloc] init];
                if ([factory respondsToSelector:@selector(uiViewForAudioUnit:withSize:)])
                    view = [(id<AUCocoaUIBase>)factory uiViewForAudioUnit:unit withSize:NSMakeSize(0, 0)];
            }
            for (UInt32 i = 0; i < classes; i++) {
                if (info->mCocoaAUViewClass[i]) CFRelease(info->mCocoaAUViewClass[i]);
            }
        }
        free(info);
    }
    if (!view) view = [[AUGenericView alloc] initWithAudioUnit:unit];
    return view;
}

/*
 * How big does this plugin's interface really want to be? Plugins disagree
 * about where they say so. Some return a short outer view whose contents
 * reach well beyond it, which shows up as a window with most of the interface
 * cut off. So look everywhere and take the largest answer. The numbers go to
 * the log, because this can only be checked with the real plugin.
 */
static NSSize natural_size(NSView *view, const char *when) {
    NSSize size = view.frame.size;
    NSSize fitting = view.fittingSize;
    NSSize intrinsic = view.intrinsicContentSize;
    NSRect contents = NSZeroRect;
    for (NSView *child in view.subviews) contents = NSUnionRect(contents, child.frame);

    fprintf(stderr,
            "plugin window (%s): %s frame %.0fx%.0f bounds %.0fx%.0f fitting %.0fx%.0f intrinsic %.0fx%.0f, "
            "%lu children spanning %.0fx%.0f, flipped %d\n",
            when, NSStringFromClass([view class]).UTF8String, size.width, size.height, view.bounds.size.width,
            view.bounds.size.height, fitting.width, fitting.height, intrinsic.width, intrinsic.height,
            (unsigned long)view.subviews.count, NSMaxX(contents), NSMaxY(contents), (int)view.isFlipped);

    const CGFloat limit = 10000;
    if (fitting.width > size.width && fitting.width < limit) size.width = fitting.width;
    if (fitting.height > size.height && fitting.height < limit) size.height = fitting.height;
    if (intrinsic.width > size.width && intrinsic.width < limit) size.width = intrinsic.width;
    if (intrinsic.height > size.height && intrinsic.height < limit) size.height = intrinsic.height;
    if (NSMaxX(contents) > size.width && NSMaxX(contents) < limit) size.width = NSMaxX(contents);
    if (NSMaxY(contents) > size.height && NSMaxY(contents) < limit) size.height = NSMaxY(contents);
    if (size.width < 50 || size.height < 50) size = NSMakeSize(480, 320);
    return size;
}

/*
 * Makes the window fit the plugin's whole interface, keeping the window's
 * top-left corner where it is and the interface against the top edge.
 * Main thread only.
 */
static void fit_window(NSWindow *window, NSView *view, const char *when) {
    static BOOL busy;
    if (busy || !window || !view) return;
    busy = YES;
    NSSize size = natural_size(view, when);
    if (!NSEqualSizes(view.frame.size, size)) [view setFrameSize:size];
    NSRect old = window.frame;
    /* Room for the strip of buttons underneath, and wide enough to hold them. */
    CGFloat width = size.width < 440 ? 440 : size.width;
    NSRect wanted = [window frameRectForContentRect:NSMakeRect(0, 0, width, size.height + BAR_HEIGHT)];
    wanted.origin.x = old.origin.x;
    wanted.origin.y = NSMaxY(old) - wanted.size.height;
    if (!NSEqualRects(wanted, old)) [window setFrame:wanted display:YES];
    [view setFrameOrigin:NSMakePoint(0, window.contentView.bounds.size.height - size.height)];
    busy = NO;
}

/* Builds the strip of buttons along the bottom of the plugin's window. Main thread only. */
static BarController *make_bar(Conn *c, NSView *container) {
    BarController *bar = [[BarController alloc] init];
    bar.conn = c;

    NSView *strip = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, container.bounds.size.width, BAR_HEIGHT)];
    strip.autoresizingMask = NSViewWidthSizable | NSViewMaxYMargin;

    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:bar action:@selector(ok:)];
    ok.keyEquivalent = @"\r";
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:bar action:@selector(cancel:)];
    NSButton *preview = [NSButton buttonWithTitle:@"Preview" target:bar action:@selector(preview:)];
    NSButton *presets = [NSButton buttonWithTitle:@"Presets..." target:bar action:@selector(showHost:)];

    /* OK at the far right, as on a Mac; Presets at the far left. */
    CGFloat right = strip.bounds.size.width - 12;
    for (NSButton *button in @[ok, cancel, preview]) {
        button.frame = NSMakeRect(right - 96, 8, 96, 28);
        button.autoresizingMask = NSViewMinXMargin;
        [strip addSubview:button];
        right -= 104;
    }
    presets.frame = NSMakeRect(12, 8, 110, 28);
    presets.autoresizingMask = NSViewMaxXMargin;
    [strip addSubview:presets];

    [container addSubview:strip];
    bar.previewButton = preview;
    return bar;
}

/* Opens (or brings back) the plugin's window. Called from a connection thread. */
static BOOL show_editor(Conn *c) {
    if (!g_gui || !c->unit) return NO;
    __block BOOL shown = NO;
    dispatch_sync(dispatch_get_main_queue(), ^{
      @autoreleasepool {
          NSWindow *window = (__bridge NSWindow *)c->window;
          if (!window) {
              NSView *view = make_plugin_view(c->unit);
              if (!view) return;
              NSSize wanted = natural_size(view, "created");
              /* Resizable as a last resort, should a plugin's size still be misjudged. */
              window = [[NSWindow alloc]
                  initWithContentRect:NSMakeRect(0, 0, wanted.width, wanted.height)
                            styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                      NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable
                              backing:NSBackingStoreBuffered
                                defer:NO];
              window.releasedWhenClosed = NO;
              window.title = [NSString stringWithUTF8String:c->name[0] ? c->name : "Plugin"] ?: @"Plugin";
              window.level = NSFloatingWindowLevel; /* stays above Audition's own windows */
              window.hidesOnDeactivate = NO;
              /* The interface sits in a plain container, pinned to its top edge,
                 so the window never squeezes or stretches it. */
              NSView *container =
                  [[NSView alloc] initWithFrame:NSMakeRect(0, 0, wanted.width, wanted.height + BAR_HEIGHT)];
              window.contentView = container;
              view.autoresizingMask = NSViewMinYMargin;
              [container addSubview:view];
              /* Preview, Cancel and OK live here, so the host's own dialog can stay hidden. */
              BarController *bar = make_bar(c, container);
              window.delegate = bar;
              c->bar = (__bridge_retained void *)bar;
              [window center];
              fit_window(window, view, "placed");
              /* Some plugins resize their interface themselves; follow them. */
              view.postsFrameChangedNotifications = YES;
              __weak NSWindow *weakWindow = window;
              [[NSNotificationCenter defaultCenter] addObserverForName:NSViewFrameDidChangeNotification
                                                                object:view
                                                                 queue:nil
                                                            usingBlock:^(NSNotification *note) {
                                                              fit_window(weakWindow, note.object, "plugin resized itself");
                                                            }];
              /* Others finish laying themselves out a moment after appearing. */
              __weak NSView *weakView = view;
              for (NSNumber *delay in @[@0.3, @1.0, @2.5]) {
                  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                                 dispatch_get_main_queue(), ^{
                                   fit_window(weakWindow, weakView, "a moment later");
                                 });
              }
              c->window = (__bridge_retained void *)window;
          } else {
              fit_window(window, window.contentView.subviews.firstObject, "shown again");
          }
          [NSApp activateIgnoringOtherApps:YES];
          [window makeKeyAndOrderFront:nil];
          shown = YES;
      }
    });
    return shown;
}

/* Hides the window, or with destroy=YES closes it for good (before the unit goes). */
static void hide_editor(Conn *c, BOOL destroy) {
    void *ref = c->window;
    void *barRef = destroy ? c->bar : NULL;
    if (!ref) return;
    if (destroy) {
        c->window = NULL;
        c->bar = NULL;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
      @autoreleasepool {
          if (destroy) {
              NSWindow *window = (__bridge_transfer NSWindow *)ref;
              window.delegate = nil;
              if (barRef) {
                  /* The buttons must stop pointing at a connection that is going away. */
                  BarController *bar = (__bridge_transfer BarController *)barRef;
                  bar.conn = NULL;
              }
              [window orderOut:nil];
              window.contentView = nil;
              [window close];
          } else {
              [(__bridge NSWindow *)ref orderOut:nil];
          }
      }
    });
}

/* ------------------------------------------------------------------ */
/* One connection                                                      */
/* ------------------------------------------------------------------ */

static void close_unit(Conn *c) {
    hide_editor(c, YES); /* the interface must go before the unit it belongs to */
    if (c->unit) {
        if (c->initialized) AudioUnitUninitialize(c->unit);
        AudioComponentInstanceDispose(c->unit);
        c->unit = NULL;
        c->initialized = NO;
    }
    free(c->paramIDs);
    c->paramIDs = NULL;
    c->paramCount = 0;
}

static void *serve(void *arg) {
    Conn *c = arg;
    AubrRequest req;
    void *payload = NULL;
    uint32_t payloadCap = 0;

    while (read_all(c->fd, &req, sizeof(req))) {
        @autoreleasepool {
            if (req.magic != AUBR_MAGIC || req.bytes > MAX_PAYLOAD) break;

            if (req.op == AUBR_PROCESS) {
                UInt32 frames = req.a, nin = req.b >> 16, nout = req.b & 0xffff;
                if (nin > MAX_CHANNELS || nout > MAX_CHANNELS || frames == 0 || frames > (1u << 22) ||
                    req.bytes != nin * frames * sizeof(float) || !ensure_capacity(c, frames))
                    break;
                BOOL ok = YES;
                for (UInt32 i = 0; i < nin && ok; i++) ok = read_all(c->fd, c->in[i], frames * sizeof(float));
                if (!ok) break;
                c->blockInputs = nin;
                if (c->unit) {
                    render_block(c, frames, nout);
                } else {
                    for (UInt32 i = 0; i < nout; i++) {
                        if (nin)
                            memcpy(c->out[i], c->in[i < nin ? i : nin - 1], frames * sizeof(float));
                        else
                            memset(c->out[i], 0, frames * sizeof(float));
                    }
                }
                AubrReply r = {0, frames, nout, nout * frames * (uint32_t)sizeof(float)};
                ok = write_all(c->fd, &r, sizeof(r));
                for (UInt32 i = 0; i < nout && ok; i++) ok = write_all(c->fd, c->out[i], frames * sizeof(float));
                if (!ok) break;
                continue;
            }

            if (req.bytes > payloadCap) {
                void *grown = realloc(payload, req.bytes);
                if (!grown) break;
                payload = grown;
                payloadCap = req.bytes;
            }
            if (req.bytes && !read_all(c->fd, payload, req.bytes)) break;

            BOOL sent = NO;
            switch (req.op) {
                case AUBR_OPEN: {
                    if (req.bytes != sizeof(AubrOpen)) break;
                    AubrOpen *o = payload;
                    close_unit(c);
                    AudioComponentDescription desc = {o->type, o->subtype, o->manufacturer, 0, 0};
                    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
                    OSStatus st = comp ? AudioComponentInstanceNew(comp, &c->unit) : -1;
                    if (st != noErr || !c->unit) {
                        fprintf(stderr, "cannot open audio unit %08x/%08x/%08x: %d\n", o->type, o->subtype,
                                o->manufacturer, (int)st);
                        c->unit = NULL;
                        sent = reply(c->fd, 1, 0, 0, NULL, 0);
                        break;
                    }
                    c->sampleRate = o->sampleRate > 0 ? o->sampleRate : 44100.0;
                    c->blockSize = o->blockSize ? o->blockSize : 1024;
                    st = configure(c);
                    if (st != noErr) {
                        fprintf(stderr, "cannot configure audio unit: %d\n", (int)st);
                        close_unit(c);
                        sent = reply(c->fd, 2, 0, 0, NULL, 0);
                        break;
                    }
                    load_parameters(c);
                    AubrOpenReply out = {0};
                    Float64 latency = 0;
                    UInt32 size = sizeof(latency);
                    if (AudioUnitGetProperty(c->unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency,
                                             &size) == noErr)
                        out.latency = (uint32_t)(latency * c->sampleRate + 0.5);
                    out.numInputs = c->channels;
                    out.numOutputs = c->channels;
                    CFStringRef name = NULL;
                    if (AudioComponentCopyName(comp, &name) == noErr && name) {
                        CFStringGetCString(name, out.name, sizeof(out.name), kCFStringEncodingUTF8);
                        CFRelease(name);
                    }
                    strlcpy(c->name, out.name, sizeof(c->name));
                    sent = reply(c->fd, 0, c->paramCount, 0, &out, sizeof(out));
                    break;
                }

                case AUBR_CLOSE:
                    close_unit(c);
                    sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    break;

                case AUBR_SET_FORMAT: {
                    if (req.bytes != sizeof(AubrFormat) || !c->unit) break;
                    AubrFormat *f = payload;
                    double rate = f->sampleRate > 0 ? f->sampleRate : c->sampleRate;
                    UInt32 block = f->blockSize ? f->blockSize : c->blockSize;
                    OSStatus st = noErr;
                    if (rate != c->sampleRate || block > c->maxFrames) {
                        c->sampleRate = rate;
                        c->blockSize = block;
                        st = configure(c);
                    } else {
                        c->blockSize = block;
                    }
                    sent = reply(c->fd, st == noErr ? 0 : 3, 0, 0, NULL, 0);
                    break;
                }

                case AUBR_PARAM_INFO: {
                    AudioUnitParameterInfo info;
                    if (!c->unit || !param_info(c, req.a, &info)) break;
                    AubrParamInfo out = {0};
                    AudioUnitParameterValue value = 0;
                    AudioUnitGetParameter(c->unit, c->paramIDs[req.a], kAudioUnitScope_Global, 0, &value);
                    out.minValue = info.minValue;
                    out.maxValue = info.maxValue;
                    out.defaultValue = info.defaultValue;
                    out.current = to_normalised(&info, value);
                    if (info.cfNameString)
                        CFStringGetCString(info.cfNameString, out.name, sizeof(out.name), kCFStringEncodingUTF8);
                    if (!out.name[0]) strlcpy(out.name, info.name, sizeof(out.name));
                    strlcpy(out.unit, unit_label(&info), sizeof(out.unit));
                    release_info(&info);
                    sent = reply(c->fd, 0, req.a, 0, &out, sizeof(out));
                    break;
                }

                case AUBR_SET_PARAM: {
                    AudioUnitParameterInfo info;
                    if (req.bytes != sizeof(float) || !c->unit || !param_info(c, req.a, &info)) break;
                    float n = *(float *)payload;
                    n = n < 0 ? 0 : (n > 1 ? 1 : n);
                    AudioUnitParameterValue value = info.minValue + n * (info.maxValue - info.minValue);
                    release_info(&info);
                    OSStatus st = AudioUnitSetParameter(c->unit, c->paramIDs[req.a], kAudioUnitScope_Global, 0, value, 0);
                    sent = reply(c->fd, st == noErr ? 0 : 4, 0, 0, NULL, 0);
                    break;
                }

                case AUBR_GET_PARAM:
                case AUBR_PARAM_DISPLAY: {
                    AudioUnitParameterInfo info;
                    if (!c->unit || !param_info(c, req.a, &info)) break;
                    AudioUnitParameterValue value = 0;
                    AudioUnitGetParameter(c->unit, c->paramIDs[req.a], kAudioUnitScope_Global, 0, &value);
                    if (req.op == AUBR_GET_PARAM) {
                        float n = to_normalised(&info, value);
                        sent = reply(c->fd, 0, 0, 0, &n, sizeof(n));
                    } else {
                        char text[32] = {0};
                        snprintf(text, sizeof(text), "%.2f", value);
                        sent = reply(c->fd, 0, 0, 0, text, sizeof(text));
                    }
                    release_info(&info);
                    break;
                }

                case AUBR_RESET:
                    if (c->unit) AudioUnitReset(c->unit, kAudioUnitScope_Global, 0);
                    c->sampleTime = 0;
                    sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    break;

                case AUBR_GET_STATE: {
                    CFPropertyListRef state = NULL;
                    UInt32 size = sizeof(state);
                    if (!c->unit || AudioUnitGetProperty(c->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global,
                                                         0, &state, &size) != noErr ||
                        !state)
                        break;
                    CFDataRef data = CFPropertyListCreateData(NULL, state, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
                    CFRelease(state);
                    if (!data) break;
                    sent = reply(c->fd, 0, 0, 0, CFDataGetBytePtr(data), (uint32_t)CFDataGetLength(data));
                    CFRelease(data);
                    break;
                }

                case AUBR_SET_STATE: {
                    if (!c->unit || req.bytes == 0) break;
                    CFDataRef data = CFDataCreate(NULL, payload, req.bytes);
                    CFPropertyListRef state =
                        data ? CFPropertyListCreateWithData(NULL, data, kCFPropertyListImmutable, NULL, NULL) : NULL;
                    if (data) CFRelease(data);
                    if (!state) break;
                    OSStatus st = AudioUnitSetProperty(c->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0,
                                                       &state, sizeof(state));
                    CFRelease(state);
                    sent = reply(c->fd, st == noErr ? 0 : 5, 0, 0, NULL, 0);
                    break;
                }

                case AUBR_SHOW_EDITOR:
                    if (req.a) {
                        BOOL shown = show_editor(c);
                        sent = reply(c->fd, shown ? 0 : 6, shown ? 1 : 0, 0, NULL, 0);
                    } else {
                        hide_editor(c, NO);
                        sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    }
                    break;

                case AUBR_POLL_ACTION: {
                    /* Hand over whatever button was clicked on the plugin's window. */
                    int action = atomic_exchange(&c->pendingAction, AUBR_ACT_NONE);
                    BOOL previewing = req.a != 0;
                    if (previewing != c->previewing && c->bar) {
                        c->previewing = previewing;
                        BarController *bar = (__bridge BarController *)c->bar;
                        dispatch_async(dispatch_get_main_queue(), ^{
                          bar.previewButton.title = previewing ? @"Stop" : @"Preview";
                        });
                    }
                    sent = reply(c->fd, 0, (uint32_t)action, 0, NULL, 0);
                    break;
                }

                case AUBR_TEST_ACTION:
                    atomic_store(&c->pendingAction, (int)req.a);
                    sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    break;

                case AUBR_PING:
                    sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    break;

                default:
                    break;
            }
            /* Every request gets an answer, so the other side never waits forever. */
            if (!sent && !reply(c->fd, 0xffff, 0, 0, NULL, 0)) break;
        }
    }

    close_unit(c);
    close(c->fd);
    for (int i = 0; i < MAX_CHANNELS; i++) {
        free(c->in[i]);
        free(c->out[i]);
    }
    free(payload);
    free(c);
    return NULL;
}

/* ------------------------------------------------------------------ */
/* Listing and main                                                    */
/* ------------------------------------------------------------------ */

static void list_units(void) {
    const OSType types[] = {kAudioUnitType_Effect, kAudioUnitType_MusicEffect};
    for (size_t t = 0; t < sizeof(types) / sizeof(types[0]); t++) {
        AudioComponentDescription want = {types[t], 0, 0, 0, 0};
        AudioComponent comp = NULL;
        while ((comp = AudioComponentFindNext(comp, &want)) != NULL) {
            AudioComponentDescription desc;
            CFStringRef name = NULL;
            char text[256] = "";
            if (AudioComponentGetDescription(comp, &desc) != noErr) continue;
            if (AudioComponentCopyName(comp, &name) == noErr && name) {
                CFStringGetCString(name, text, sizeof(text), kCFStringEncodingUTF8);
                CFRelease(name);
            }
            for (char *ch = text; *ch; ch++) {
                if (*ch == '\t' || *ch == '\n' || *ch == '\r') *ch = ' ';
            }
            if (!text[0]) continue;
            printf("0x%08x\t0x%08x\t0x%08x\t%s\n", (unsigned)desc.componentType, (unsigned)desc.componentSubType,
                   (unsigned)desc.componentManufacturer, text);
        }
    }
}

/* Accepts "0x61756678" or the four characters themselves ("aufx"). */
static OSType parse_code(const char *text) {
    if (text[0] == '0' && (text[1] == 'x' || text[1] == 'X')) return (OSType)strtoul(text, NULL, 16);
    OSType code = 0;
    for (int i = 0; i < 4; i++) code = (code << 8) | (unsigned char)(text[i] ? text[i] : ' ');
    return code;
}

/*
 * Prints what a stand-in needs to know about one Audio Unit without setting
 * it up for audio, so making the stand-ins stays quick and does not claim any
 * hardware processing power.
 */
static int describe_unit(OSType type, OSType subtype, OSType manufacturer) {
    /* Some plugins print their own messages while they load. Send normal
       output to the error stream until the answer is ready, so that chatter
       cannot end up in the answer. */
    fflush(stdout);
    int answer = dup(STDOUT_FILENO);
    if (answer >= 0) dup2(STDERR_FILENO, STDOUT_FILENO);

    AudioComponentDescription desc = {type, subtype, manufacturer, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    AudioUnit unit = NULL;
    if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr || !unit) return 1;

    UInt32 size = 0, params = 0, channels = 2;
    if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_ParameterList, kAudioUnitScope_Global, 0, &size, NULL) ==
        noErr)
        params = size / (UInt32)sizeof(AudioUnitParameterID);

    /* Which channel layouts it can run. Many makers ship one plugin as several
       Audio Units (mono, mono to stereo, stereo); the launcher keeps the ones
       that can take stereo in and give stereo out, which is what Audition
       asks of an effect. A plugin that names no layouts takes any. */
    const char *layout = "stereo";
    size = 0;
    if (AudioUnitGetPropertyInfo(unit, kAudioUnitProperty_SupportedNumChannels, kAudioUnitScope_Global, 0, &size,
                                 NULL) == noErr &&
        size >= sizeof(AUChannelInfo)) {
        AUChannelInfo *info = malloc(size);
        if (info && AudioUnitGetProperty(unit, kAudioUnitProperty_SupportedNumChannels, kAudioUnitScope_Global, 0, info,
                                         &size) == noErr) {
            BOOL stereo = NO, mono = NO, widening = NO;
            for (UInt32 i = 0; i < size / sizeof(AUChannelInfo); i++) {
                SInt16 in = info[i].inChannels, out = info[i].outChannels;
                if ((in == 2 || in < 0) && (out == 2 || out < 0)) stereo = YES;
                if (in == 1 && out == 1) mono = YES;
                if (in == 1 && out == 2) widening = YES;
            }
            if (stereo) {
                layout = "stereo";
            } else if (mono) {
                layout = "mono";
                channels = 1;
            } else if (widening) {
                layout = "mono-to-stereo";
            } else {
                layout = "other";
            }
        }
        free(info);
    }

    fflush(stdout);
    dprintf(answer >= 0 ? answer : STDOUT_FILENO, "inputs=%u\noutputs=%u\nparams=%u\nlayout=%s\n", (unsigned)channels,
            (unsigned)channels, (unsigned)params, layout);
    AudioComponentInstanceDispose(unit);
    return 0;
}

/* Ends the helper when the app that started it has gone. */
static void *watch_parent(void *arg) {
    pid_t pid = (pid_t)(intptr_t)arg;
    while (kill(pid, 0) == 0 || errno == EPERM) sleep(1);
    exit(0);
    return NULL;
}

/* Hands each new connection to its own thread. */
static void *accept_connections(void *arg) {
    int server = (int)(intptr_t)arg;
    int yes = 1;
    for (;;) {
        int fd = accept(server, NULL, NULL);
        if (fd < 0) continue;
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
        Conn *c = calloc(1, sizeof(Conn));
        if (!c) {
            close(fd);
            continue;
        }
        c->fd = fd;
        pthread_t thread;
        if (pthread_create(&thread, NULL, serve, c) != 0) {
            close(fd);
            free(c);
            continue;
        }
        pthread_detach(thread);
    }
    return NULL;
}

int main(int argc, char *argv[]) {
    int port = AUBR_DEFAULT_PORT;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--list")) {
            list_units();
            return 0;
        }
        if (!strcmp(argv[i], "--describe") && i + 3 < argc)
            return describe_unit(parse_code(argv[i + 1]), parse_code(argv[i + 2]), parse_code(argv[i + 3]));
        if (!strcmp(argv[i], "--port") && i + 1 < argc) port = atoi(argv[++i]);
        if (!strcmp(argv[i], "--exit-with") && i + 1 < argc) {
            pid_t pid = (pid_t)atoi(argv[++i]);
            pthread_t watcher;
            if (pid > 1 && pthread_create(&watcher, NULL, watch_parent, (void *)(intptr_t)pid) == 0)
                pthread_detach(watcher);
        }
    }

    signal(SIGPIPE, SIG_IGN);

    int server = socket(AF_INET, SOCK_STREAM, 0);
    if (server < 0) {
        perror("socket");
        return 1;
    }
    int yes = 1;
    setsockopt(server, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK); /* this Mac only, never the network */
    if (bind(server, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(server, 16) != 0) {
        perror("bind/listen");
        return 1;
    }
    printf("LISTENING %d\n", port);
    fflush(stdout);

    /* Connections are accepted on their own thread; the main thread belongs
       to the application event loop, which plugin windows need. */
    g_gui = YES;
    pthread_t acceptor;
    if (pthread_create(&acceptor, NULL, accept_connections, (void *)(intptr_t)server) != 0) {
        perror("pthread_create");
        return 1;
    }
    pthread_detach(acceptor);

    @autoreleasepool {
        [NSApplication sharedApplication];
        /* No Dock icon of its own, but allowed to show windows. */
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
        [NSApp run];
    }
    return 0;
}
