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
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/uio.h>
#include <time.h>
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
    void *frameObserver;      /* retained token of the "plugin resized itself" observer, or NULL */
    uint32_t sharedCapacity;  /* frames per channel in the shared memory, as this side made it */
    atomic_int pendingAction; /* an AUBR_ACT_* waiting to be fetched by the stand-in */
    BOOL previewing;          /* what the host last said about its preview */
    /* How the current run of audio blocks is going, for the log and the "working" notice. */
    uint64_t runBlocks, runFrames, runRenderNs, runStartNs, runLastNs, runMaxNs, runNoticeNs;
    UInt32 runBlockFrames;
    BOOL runMixedSizes;
    BOOL runNoticed;
    UInt32 renderFailures;
    /* Sound through shared memory (see protocol.h). */
    AubrShared *shared;
    size_t sharedBytes;
    uint32_t sharedHandled; /* the last requestSeq answered */
    uint64_t sharedLastNs;  /* when a block last came that way */
    uint64_t sharedBlocks;
    BOOL runFast;           /* sound is going through faster than it would play */
    char sharedPath[252];   /* the file, until both sides have it open */
    UInt32 testBlocks;      /* blocks seen, for --test-stall */
} Conn;

/* ------------------------------------------------------------------ */
/* The log, and time                                                   */
/* ------------------------------------------------------------------ */

/* One line for the log, with the time of day in front. */
static void hlog(const char *format, ...) __attribute__((format(printf, 1, 2)));
static void hlog(const char *format, ...) {
    char line[700];
    struct timeval now;
    struct tm parts;
    va_list args;

    gettimeofday(&now, NULL);
    localtime_r(&now.tv_sec, &parts);
    int used = snprintf(line, sizeof(line), "%02d:%02d:%02d.%03d ", parts.tm_hour, parts.tm_min, parts.tm_sec,
                        (int)(now.tv_usec / 1000));
    va_start(args, format);
    vsnprintf(line + used, sizeof(line) - (size_t)used - 1, format, args);
    va_end(args);
    size_t length = strlen(line);
    if (length == 0 || line[length - 1] != '\n') line[length++] = '\n';
    if (write(STDERR_FILENO, line, length) < 0) return;
}

static uint64_t now_ns(void) {
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static double ms_since(uint64_t start) {
    return (double)(now_ns() - start) / 1e6;
}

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

/* Automated tests only (--test-stall N): each connection's Nth block never gets an answer in time. */
static UInt32 g_testStall;

/* ------------------------------------------------------------------ */
/* Work that belongs on the main thread, and a watch on that thread    */
/* ------------------------------------------------------------------ */

/*
 * Plugins expect to be made, set up, asked for their settings and taken apart
 * on the main thread, where their interface lives; many deadlock or crash
 * otherwise, each in its own way. Only the audio itself runs on a connection's
 * thread. What the main thread is doing for a connection is noted here, so a
 * plugin that never comes back from it can be named in the log.
 */
static _Atomic(const char *) g_mainJob;   /* what the main thread is doing for a connection, or NULL */
static _Atomic(uint64_t) g_mainJobStart;  /* when it started */
static _Atomic(uint32_t) g_mainJobLimit;  /* seconds it may take */
static _Atomic(uint64_t) g_mainBeat;      /* when the main thread last showed it is alive */
static char g_mainJobFor[64];             /* the plugin it is for (written on the main thread only) */

/* Longest a plugin may hold the main thread when it is not inside one of the jobs below. */
#define MAIN_SILENCE_LIMIT 45

static void on_main(const char *job, const char *plugin, uint32_t limitSeconds, dispatch_block_t block) {
    if (!g_gui || pthread_main_np()) {
        block();
        return;
    }
    dispatch_sync(dispatch_get_main_queue(), ^{
      strlcpy(g_mainJobFor, plugin ? plugin : "", sizeof(g_mainJobFor));
      atomic_store(&g_mainJobLimit, limitSeconds);
      atomic_store(&g_mainJobStart, now_ns());
      atomic_store(&g_mainJob, job);
      block();
      atomic_store(&g_mainJob, NULL);
      atomic_store(&g_mainBeat, now_ns());
    });
}

/*
 * If a plugin holds the main thread for good, no plugin window can open or
 * close any more and every stand-in waits on this helper. Better to end and be
 * started again (the launcher does that): the stand-ins notice, say so, and
 * the next plugin opened works. A plugin showing a question of its own (a
 * licence window, say) keeps the main thread turning and is left alone.
 */
static void *watch_main_thread(void *unused) {
    (void)unused;
    for (;;) {
        sleep(1);
        uint64_t now = now_ns();
        const char *job = atomic_load(&g_mainJob);
        if (job != NULL) {
            uint64_t held = (now - atomic_load(&g_mainJobStart)) / 1000000000ull;
            /* Over its time, and the main thread quiet too: a question of the plugin's own keeps it turning. */
            if (held > atomic_load(&g_mainJobLimit) && (now - atomic_load(&g_mainBeat)) / 1000000000ull > 5) {
                hlog("stuck: \"%s\" has not finished after %llu seconds (%s). Ending so the launcher can start a fresh helper.",
                     job, (unsigned long long)held, g_mainJobFor);
                _exit(75);
            }
        } else if (atomic_load(&g_mainBeat) != 0 && (now - atomic_load(&g_mainBeat)) / 1000000000ull > MAIN_SILENCE_LIMIT) {
            hlog("stuck: the main thread has not turned for %d seconds; a plugin's window is holding it. "
                 "Ending so the launcher can start a fresh helper.",
                 MAIN_SILENCE_LIMIT);
            _exit(75);
        }
    }
    return NULL;
}

/* ------------------------------------------------------------------ */
/* A small "working" notice while sound is processed in one go         */
/* ------------------------------------------------------------------ */

/*
 * Applying an effect to a stretch of sound takes as long as the plugin needs,
 * and Audition cannot draw anything meanwhile. This says what is going on.
 * It shows only after OK was pressed on a plugin's window, and only when
 * sound then goes through clearly faster than it would play: never during
 * playback, a preview, or the mixing Audition does in the background with
 * many tracks. Main thread only, except the atomics.
 */
static BOOL g_noticeWanted = YES;
static NSPanel *g_notice;
static NSTextField *g_noticeText;
static NSTimer *g_noticeTimer;
static _Atomic(uint64_t) g_noticeLastBlock;
static _Atomic(int) g_noticeUp;
static _Atomic(uint64_t) g_noticeUntil; /* until when a run of sound may bring the notice up (set by AUBR_NOTE) */

static void notice_hide(void) {
    atomic_store(&g_noticeUp, 0);
    [g_noticeTimer invalidate];
    g_noticeTimer = nil;
    [g_notice orderOut:nil];
}

static void notice_show(NSString *text) {
    if (!g_notice) {
        NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 420, 64)
                                                    styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskUtilityWindow |
                                                              NSWindowStyleMaskHUDWindow |
                                                              NSWindowStyleMaskNonactivatingPanel
                                                      backing:NSBackingStoreBuffered
                                                        defer:YES];
        panel.releasedWhenClosed = NO;
        panel.level = NSFloatingWindowLevel;
        panel.hidesOnDeactivate = NO;
        panel.title = @"AuditionM";
        NSProgressIndicator *spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(18, 22, 20, 20)];
        spinner.style = NSProgressIndicatorStyleSpinning;
        spinner.indeterminate = YES;
        spinner.controlSize = NSControlSizeSmall;
        spinner.appearance = [NSAppearance appearanceNamed:NSAppearanceNameVibrantDark];
        [spinner startAnimation:nil];
        NSTextField *label = [NSTextField labelWithString:@""];
        label.frame = NSMakeRect(50, 14, 356, 36);
        label.textColor = [NSColor whiteColor];
        label.font = [NSFont systemFontOfSize:12];
        label.maximumNumberOfLines = 2;
        label.lineBreakMode = NSLineBreakByTruncatingTail;
        [panel.contentView addSubview:spinner];
        [panel.contentView addSubview:label];
        g_notice = panel;
        g_noticeText = label;
    }
    g_noticeText.stringValue = text;
    if (!g_notice.visible) {
        NSRect screen = NSScreen.mainScreen.visibleFrame;
        NSRect frame = g_notice.frame;
        [g_notice setFrameOrigin:NSMakePoint(NSMidX(screen) - frame.size.width / 2,
                                             NSMaxY(screen) - frame.size.height - screen.size.height * 0.18)];
        [g_notice orderFrontRegardless];
    }
    atomic_store(&g_noticeUp, 1);
    if (!g_noticeTimer) {
        /* Take it away again by itself once no sound has gone through for a moment. */
        g_noticeTimer = [NSTimer timerWithTimeInterval:0.25
                                               repeats:YES
                                                 block:^(NSTimer *timer) {
                                                   (void)timer;
                                                   if (now_ns() - atomic_load(&g_noticeLastBlock) > 700000000ull) notice_hide();
                                                 }];
        [[NSRunLoop mainRunLoop] addTimer:g_noticeTimer forMode:NSRunLoopCommonModes];
    }
}

/* Called on a connection's thread after each block of a run. */
static void notice_after_block(Conn *c, uint64_t now) {
    if (!g_gui || !g_noticeWanted || c->sampleRate <= 0) return;
    double wall = (double)(now - c->runStartNs) / 1e9;
    double sound = (double)c->runFrames / c->sampleRate;
    if (!c->runNoticed) {
        /* OK was pressed a moment ago; clearly faster than it would play; and already taking a while. */
        if (now > atomic_load(&g_noticeUntil) || wall < 0.6 || sound < wall * 2.0) return;
        c->runNoticed = YES;
        c->runNoticeNs = 0;
    }
    atomic_store(&g_noticeLastBlock, now);
    if (now - c->runNoticeNs < 200000000ull && atomic_load(&g_noticeUp)) return;
    c->runNoticeNs = now;
    NSString *name = [NSString stringWithUTF8String:c->name[0] ? c->name : "the plugin"] ?: @"the plugin";
    NSString *text = [NSString stringWithFormat:@"Applying %@\n%.0f seconds of sound done", name, sound];
    dispatch_async(dispatch_get_main_queue(), ^{
      notice_show(text);
    });
}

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
    /* A plugin may ask for more than is there (look-ahead): what is missing is silence. */
    UInt32 avail = c->capacity > c->sliceOffset ? c->capacity - c->sliceOffset : 0;
    UInt32 have = frames < avail ? frames : avail;
    for (UInt32 i = 0; i < io->mNumberBuffers; i++) {
        UInt32 source = i < c->blockInputs ? i : (c->blockInputs ? c->blockInputs - 1 : 0);
        float *src = c->blockInputs ? c->in[source] + c->sliceOffset : NULL;
        if (src == NULL) {
            if (io->mBuffers[i].mData) memset(io->mBuffers[i].mData, 0, frames * sizeof(float));
        } else if (io->mBuffers[i].mData == NULL && frames <= avail) {
            io->mBuffers[i].mData = src;
        } else if (io->mBuffers[i].mData == NULL) {
            return kAudioUnitErr_TooManyFramesToProcess;
        } else {
            memcpy(io->mBuffers[i].mData, src, have * sizeof(float));
            if (have < frames) memset((float *)io->mBuffers[i].mData + have, 0, (frames - have) * sizeof(float));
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
            if (c->renderFailures++ == 0)
                hlog("%s could not process a block (error %d); its sound is passed through unchanged", c->name, (int)st);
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

    hlog("plugin window (%s): %s frame %.0fx%.0f bounds %.0fx%.0f fitting %.0fx%.0f intrinsic %.0fx%.0f, "
         "%lu children spanning %.0fx%.0f, flipped %d",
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
    on_main("opening a plugin's window", c->name, 120, ^{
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
              id observer = [[NSNotificationCenter defaultCenter] addObserverForName:NSViewFrameDidChangeNotification
                                                                            object:view
                                                                             queue:nil
                                                                        usingBlock:^(NSNotification *note) {
                                                                          fit_window(weakWindow, note.object, "plugin resized itself");
                                                                        }];
              if (c->frameObserver) {
                  [[NSNotificationCenter defaultCenter] removeObserver:(__bridge_transfer id)c->frameObserver];
              }
              c->frameObserver = (__bridge_retained void *)observer;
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

/* Hides the window, or with destroy=YES closes it for good (before the unit goes). Main thread only. */
static void hide_editor_now(Conn *c, BOOL destroy) {
    void *ref = c->window;
    if (!ref) return;
    @autoreleasepool {
        if (destroy) {
            void *barRef = c->bar;
            c->window = NULL;
            c->bar = NULL;
            if (c->frameObserver) {
                [[NSNotificationCenter defaultCenter] removeObserver:(__bridge_transfer id)c->frameObserver];
                c->frameObserver = NULL;
            }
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
}

static void hide_editor(Conn *c, BOOL destroy) {
    if (!c->window) return;
    on_main("closing a plugin's window", c->name, 30, ^{
      hide_editor_now(c, destroy);
    });
}

/* ------------------------------------------------------------------ */
/* One connection                                                      */
/* ------------------------------------------------------------------ */

/* Main thread only. */
static void close_unit_now(Conn *c) {
    hide_editor_now(c, YES); /* the interface must go before the unit it belongs to */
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

static void close_unit(Conn *c) {
    if (!c->unit && !c->window) return;
    uint64_t began = now_ns();
    on_main("closing a plugin", c->name, 30, ^{
      close_unit_now(c);
    });
    if (ms_since(began) > 150) hlog("slow: closing %s took %.0f ms", c->name, ms_since(began));
}

/* Sends several pieces in one go. */
static int write_parts(int fd, struct iovec *parts, int count) {
    while (count > 0) {
        ssize_t n = writev(fd, parts, count);
        if (n <= 0) return 0;
        while (count > 0 && (size_t)n >= parts->iov_len) {
            n -= (ssize_t)parts->iov_len;
            parts++;
            count--;
        }
        if (count > 0 && n > 0) {
            parts->iov_base = (char *)parts->iov_base + n;
            parts->iov_len -= (size_t)n;
        }
    }
    return 1;
}

/*
 * How the helper watches the shared memory for the next block: without pause
 * for a short while after a block, then every tenth of a millisecond, then
 * back to waiting on the connection.
 *
 * While sound is worked in one go (faster than it would play), the next block
 * follows as soon as the host has dealt with the last, so the look without
 * pause lasts much longer then. With the short one, a block that comes just
 * after it ended waits for the next look, the stand-in falls asleep waiting,
 * and the two can keep missing each other block after block: seen on
 * GitHub's Mac as one millisecond a block instead of a twentieth of that.
 */
#define SHARED_SPIN_NS 300000ull       /* during playback: one busy thread per plugin must not add up */
#define SHARED_SPIN_FAST_NS 5000000ull /* while sound is worked in one go */
#define SHARED_WATCH_NS 30000000ull

static inline void relax(void) {
#if defined(__arm64__) || defined(__aarch64__)
    __asm__ __volatile__("yield");
#else
    __asm__ __volatile__("pause");
#endif
}

static void drop_shared(Conn *c) {
    if (c->shared) munmap(c->shared, c->sharedBytes);
    c->shared = NULL;
    c->sharedBytes = 0;
    if (c->sharedPath[0]) unlink(c->sharedPath);
    c->sharedPath[0] = 0;
}

/* Is there something to read on the connection, or has it closed? */
static BOOL connection_calls(int fd) {
    char probe;
    ssize_t n = recv(fd, &probe, 1, MSG_PEEK | MSG_DONTWAIT);
    return n >= 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR);
}

/*
 * Waits for the next thing to do. Returns 2 when a block is waiting in the
 * shared memory, 1 when the connection has (or will have) a request to read.
 */
static int wait_next(Conn *c) {
    AubrShared *s = c->shared;
    _Atomic(uint32_t) *request, *awake;
    unsigned spins = 0;

    if (!s) return 1;
    request = (_Atomic(uint32_t) *)&s->requestSeq;
    awake = (_Atomic(uint32_t) *)&s->helperAwake;
    if (atomic_load(awake) == 0) {
        /* Waiting on the connection; a block that came in between is not missed. */
        return atomic_load(request) != c->sharedHandled ? 2 : 1;
    }
    for (;;) {
        if (atomic_load(request) != c->sharedHandled) return 2;
        uint64_t idle = now_ns() - c->sharedLastNs;
        if (idle > SHARED_WATCH_NS) {
            /* Say so first, then look once more: the stand-in looks at this
               flag right after raising requestSeq, so one of us sees the other. */
            atomic_store(awake, 0);
            if (atomic_load(request) != c->sharedHandled) {
                atomic_store(awake, 1);
                return 2;
            }
            return 1;
        }
        if (idle < (c->runFast ? SHARED_SPIN_FAST_NS : SHARED_SPIN_NS)) {
            if ((++spins & 255) == 0 && connection_calls(c->fd)) return 1;
            relax();
        } else {
            if (connection_calls(c->fd)) return 1;
            usleep(100);
        }
    }
}

static void end_run(Conn *c);

/* Runs the block in c->in through the plugin into c->out, and keeps count for the log. */
static void run_block(Conn *c, UInt32 frames, UInt32 nin, UInt32 nout) {
    uint64_t began = now_ns();

    if (g_testStall && ++c->testBlocks == g_testStall) {
        hlog("test: not answering block %u for a minute", (unsigned)g_testStall);
        sleep(60);
    }
    c->blockInputs = nin;
    /* After a pause, what went before was a run of its own. */
    if (c->runBlocks && began - c->runLastNs > 1000000000ull) end_run(c);
    if (c->runBlocks == 0) {
        c->runStartNs = began;
        c->runBlockFrames = frames;
    } else if (frames != c->runBlockFrames) {
        c->runMixedSizes = YES;
    }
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
    uint64_t ended = now_ns();
    c->runBlocks++;
    c->runFrames += frames;
    c->runRenderNs += ended - began;
    if (ended - began > c->runMaxNs) c->runMaxNs = ended - began;
    c->runLastNs = ended;
    /* Faster than it would play? Judged once a few blocks are in. */
    if (c->runBlocks >= 8 && c->sampleRate > 0) {
        double wall = (double)(ended - c->runStartNs) / 1e9;
        c->runFast = (double)c->runFrames / c->sampleRate > wall * 1.5;
    }
    notice_after_block(c, ended);
}

/* Answers the block that is waiting in the shared memory. */
static void shared_block(Conn *c) {
    AubrShared *s = c->shared;
    uint32_t seq = atomic_load((_Atomic(uint32_t) *)&s->requestSeq);
    UInt32 frames = s->frames, nin = s->inputs, nout = s->outputs;
    uint32_t room = c->sharedCapacity;
    float *in = (float *)(s + 1);
    float *out = in + (size_t)MAX_CHANNELS * room;
    uint32_t status = 0;

    if (frames == 0 || frames > room || nin > MAX_CHANNELS || nout > MAX_CHANNELS || !ensure_capacity(c, frames)) {
        status = 7;
    } else {
        for (UInt32 i = 0; i < nin; i++) memcpy(c->in[i], in + (size_t)i * room, frames * sizeof(float));
        run_block(c, frames, nin, nout);
        for (UInt32 i = 0; i < nout; i++) memcpy(out + (size_t)i * room, c->out[i], frames * sizeof(float));
    }
    s->status = status;
    c->sharedHandled = seq;
    c->sharedLastNs = now_ns();
    c->sharedBlocks++;
    atomic_store((_Atomic(uint32_t) *)&s->replySeq, seq);
}

/* A run of audio blocks has ended: say how it went, once. */
static void end_run(Conn *c) {
    if (c->runBlocks == 0) return;
    double wall = (double)(c->runLastNs - c->runStartNs) / 1e6;
    double sound = c->sampleRate > 0 ? (double)c->runFrames / c->sampleRate : 0;
    hlog("audio: %s: %llu blocks of %u frames%s, %.1f s of sound in %.0f ms, of which %.0f ms inside the plugin "
         "(longest block %.1f ms)%s",
         c->name, (unsigned long long)c->runBlocks, (unsigned)c->runBlockFrames, c->runMixedSizes ? " (sizes vary)" : "",
         sound, wall, (double)c->runRenderNs / 1e6, (double)c->runMaxNs / 1e6,
         c->sharedBlocks ? ", through shared memory" : ", over the connection");
    c->sharedBlocks = 0;
    if (c->runNoticed) {
        atomic_store(&g_noticeUntil, 0); /* one notice for one OK */
        dispatch_async(dispatch_get_main_queue(), ^{
          notice_hide();
        });
    }
    c->runBlocks = c->runFrames = c->runRenderNs = c->runStartNs = c->runLastNs = c->runMaxNs = 0;
    c->runMixedSizes = NO;
    c->runNoticed = NO;
    c->runFast = NO;
}

static const char *request_name(uint32_t op) {
    switch (op) {
        case AUBR_OPEN:
            return "opening";
        case AUBR_CLOSE:
            return "closing";
        case AUBR_SET_FORMAT:
            return "setting the sample rate";
        case AUBR_PARAM_INFO:
        case AUBR_GET_PARAM:
        case AUBR_PARAM_DISPLAY:
            return "reading a setting";
        case AUBR_SET_PARAM:
            return "changing a setting";
        case AUBR_RESET:
            return "resetting";
        case AUBR_GET_STATE:
            return "reading all settings";
        case AUBR_SET_STATE:
            return "restoring all settings";
        case AUBR_SHOW_EDITOR:
            return "showing or hiding the window";
        default:
            return "a request";
    }
}

static void *serve(void *arg) {
    Conn *c = arg;
    AubrRequest req;
    void *payload = NULL;
    uint32_t payloadCap = 0;

    /* Audio is wanted now, whatever else this Mac is doing. */
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);

    for (;;) {
        if (wait_next(c) == 2) {
            @autoreleasepool {
                shared_block(c);
            }
            continue;
        }
        if (!read_all(c->fd, &req, sizeof(req))) break;
        @autoreleasepool {
            if (req.magic != AUBR_MAGIC || req.bytes > MAX_PAYLOAD) break;

            if (req.op == AUBR_WAKE) {
                /* A block is waiting in the shared memory; watch it from here on. No answer. */
                if (req.bytes != 0) break;
                if (c->shared) {
                    atomic_store((_Atomic(uint32_t) *)&c->shared->helperAwake, 1);
                    c->sharedLastNs = now_ns();
                    if (c->sharedPath[0]) {
                        unlink(c->sharedPath); /* both sides have it open: the name can go */
                        c->sharedPath[0] = 0;
                    }
                }
                continue;
            }

            if (req.op == AUBR_PROCESS) {
                UInt32 frames = req.a, nin = req.b >> 16, nout = req.b & 0xffff;
                if (nin > MAX_CHANNELS || nout > MAX_CHANNELS || frames == 0 || frames > (1u << 22) ||
                    req.bytes != nin * frames * sizeof(float) || !ensure_capacity(c, frames))
                    break;
                BOOL ok = YES;
                for (UInt32 i = 0; i < nin && ok; i++) ok = read_all(c->fd, c->in[i], frames * sizeof(float));
                if (!ok) break;
                run_block(c, frames, nin, nout);

                AubrReply r = {0, frames, nout, nout * frames * (uint32_t)sizeof(float)};
                struct iovec parts[1 + MAX_CHANNELS];
                parts[0].iov_base = &r;
                parts[0].iov_len = sizeof(r);
                for (UInt32 i = 0; i < nout; i++) {
                    parts[1 + i].iov_base = c->out[i];
                    parts[1 + i].iov_len = frames * sizeof(float);
                }
                if (!write_parts(c->fd, parts, 1 + (int)nout)) break;
                continue;
            }

            /* Requests that come all the time during a preview do not end a run of audio. */
            if (req.op != AUBR_POLL_ACTION && req.op != AUBR_GET_PARAM && req.op != AUBR_SET_PARAM &&
                req.op != AUBR_PARAM_DISPLAY && req.op != AUBR_PARAM_INFO && req.op != AUBR_PING)
                end_run(c);
            uint64_t requestBegan = now_ns();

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
                    AubrOpen wanted = *(AubrOpen *)payload;
                    AubrOpenReply out = {0};
                    AubrOpenReply *outRef = &out;
                    __block OSStatus st = noErr;
                    __block int failedAt = 0;
                    on_main("opening a plugin", "", 150, ^{
                      close_unit_now(c);
                      AudioComponentDescription desc = {wanted.type, wanted.subtype, wanted.manufacturer, 0, 0};
                      AudioComponent comp = AudioComponentFindNext(NULL, &desc);
                      CFStringRef name = NULL;
                      if (comp && AudioComponentCopyName(comp, &name) == noErr && name) {
                          CFStringGetCString(name, outRef->name, sizeof(outRef->name), kCFStringEncodingUTF8);
                          CFRelease(name);
                      }
                      strlcpy(c->name, outRef->name, sizeof(c->name));
                      strlcpy(g_mainJobFor, c->name, sizeof(g_mainJobFor));
                      st = comp ? AudioComponentInstanceNew(comp, &c->unit) : -1;
                      if (st != noErr || !c->unit) {
                          c->unit = NULL;
                          failedAt = 1;
                          return;
                      }
                      c->sampleRate = wanted.sampleRate > 0 ? wanted.sampleRate : 44100.0;
                      c->blockSize = wanted.blockSize ? wanted.blockSize : 1024;
                      st = configure(c);
                      if (st != noErr) {
                          close_unit_now(c);
                          failedAt = 2;
                          return;
                      }
                      load_parameters(c);
                      Float64 latency = 0;
                      UInt32 size = sizeof(latency);
                      if (AudioUnitGetProperty(c->unit, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency,
                                               &size) == noErr)
                          outRef->latency = (uint32_t)(latency * c->sampleRate + 0.5);
                      outRef->numInputs = c->channels;
                      outRef->numOutputs = c->channels;
                    });
                    if (failedAt == 1) {
                        hlog("cannot open audio unit %08x/%08x/%08x (%s): error %d", wanted.type, wanted.subtype,
                             wanted.manufacturer, c->name, (int)st);
                        sent = reply(c->fd, 1, 0, 0, NULL, 0);
                        break;
                    }
                    if (failedAt == 2) {
                        hlog("cannot set %s up for sound: error %d", c->name, (int)st);
                        sent = reply(c->fd, 2, 0, 0, NULL, 0);
                        break;
                    }
                    hlog("opened %s in %.0f ms: %u channels at %.0f Hz, %u settings, %u frames of delay", c->name,
                         ms_since(requestBegan), (unsigned)c->channels, c->sampleRate, (unsigned)c->paramCount,
                         (unsigned)out.latency);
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
                    __block OSStatus st = noErr;
                    if (rate != c->sampleRate || block > c->maxFrames) {
                        c->sampleRate = rate;
                        c->blockSize = block;
                        on_main("setting a plugin up for another sample rate", c->name, 60, ^{
                          st = configure(c);
                        });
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
                    __block CFDataRef data = NULL;
                    if (!c->unit) break;
                    on_main("reading a plugin's settings", c->name, 60, ^{
                      CFPropertyListRef state = NULL;
                      UInt32 size = sizeof(state);
                      if (AudioUnitGetProperty(c->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &state,
                                               &size) != noErr ||
                          !state)
                          return;
                      data = CFPropertyListCreateData(NULL, state, kCFPropertyListBinaryFormat_v1_0, 0, NULL);
                      CFRelease(state);
                    });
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
                    __block OSStatus st = noErr;
                    on_main("restoring a plugin's settings", c->name, 60, ^{
                      CFPropertyListRef value = state;
                      st = AudioUnitSetProperty(c->unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &value,
                                                sizeof(value));
                    });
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

                case AUBR_NOTE:
                    /* OK was pressed: for the next half minute a run of sound may show "Applying ...". */
                    if (req.a == 1) atomic_store(&g_noticeUntil, now_ns() + 30000000000ull);
                    sent = reply(c->fd, 0, 0, 0, NULL, 0);
                    break;

                case AUBR_SHARE: {
                    /* A file both sides map, for sound to travel through (see protocol.h). */
                    uint32_t capacity = req.a < 256 ? 256 : (req.a > 65536 ? 65536 : req.a);
                    size_t bytes = sizeof(AubrShared) + (size_t)2 * MAX_CHANNELS * capacity * sizeof(float);
                    AubrShareReply out = {0};
                    drop_shared(c);
                    snprintf(c->sharedPath, sizeof(c->sharedPath), "%saubridge-%d-%d.shared",
                             NSTemporaryDirectory().fileSystemRepresentation, (int)getpid(), c->fd);
                    int file = open(c->sharedPath, O_RDWR | O_CREAT | O_TRUNC, 0600);
                    void *memory = MAP_FAILED;
                    if (file >= 0 && ftruncate(file, (off_t)bytes) == 0)
                        memory = mmap(NULL, bytes, PROT_READ | PROT_WRITE, MAP_SHARED, file, 0);
                    if (file >= 0) close(file);
                    if (memory == MAP_FAILED) {
                        hlog("shared memory could not be set up for %s (%s); its sound goes over the connection", c->name,
                             strerror(errno));
                        unlink(c->sharedPath);
                        c->sharedPath[0] = 0;
                        break;
                    }
                    c->shared = memory;
                    c->sharedBytes = bytes;
                    c->sharedHandled = 0;
                    c->sharedLastNs = 0;
                    memset(c->shared, 0, sizeof(AubrShared));
                    c->shared->magic = AUBR_SHARED_MAGIC;
                    c->shared->capacity = capacity;
                    c->shared->channels = MAX_CHANNELS;
                    c->sharedCapacity = capacity;
                    out.bytes = (uint32_t)bytes;
                    strlcpy(out.path, c->sharedPath, sizeof(out.path));
                    sent = reply(c->fd, 0, capacity, MAX_CHANNELS, &out, sizeof(out));
                    break;
                }

                default:
                    break;
            }
            /* Every request gets an answer, so the other side never waits forever. */
            if (!sent && !reply(c->fd, 0xffff, 0, 0, NULL, 0)) break;
            if (req.op != AUBR_OPEN && ms_since(requestBegan) > 150)
                hlog("slow: %s took %.0f ms (%s)", request_name(req.op), ms_since(requestBegan), c->name);
        }
    }

    end_run(c);
    drop_shared(c);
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
        if (fd < 0) {
            if (errno == EMFILE || errno == ENFILE || errno == ENOBUFS || errno == ENOMEM) {
                usleep(100000); /* the connection stays queued; trying again at once would only spin */
            }
            continue;
        }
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
        if (!strcmp(argv[i], "--test-stall") && i + 1 < argc) g_testStall = (UInt32)atoi(argv[++i]);
        if (!strcmp(argv[i], "--exit-with") && i + 1 < argc) {
            pid_t pid = (pid_t)atoi(argv[++i]);
            pthread_t watcher;
            if (pid > 1 && pthread_create(&watcher, NULL, watch_parent, (void *)(intptr_t)pid) == 0)
                pthread_detach(watcher);
        }
    }

    signal(SIGPIPE, SIG_IGN);

    /* One connection per plugin, and plugins open files of their own: the default 256 is soon reached. */
    struct rlimit files;
    if (getrlimit(RLIMIT_NOFILE, &files) == 0) {
        rlim_t wanted = files.rlim_max == RLIM_INFINITY || files.rlim_max > 10240 ? 10240 : files.rlim_max;
        if (files.rlim_cur < wanted) {
            files.rlim_cur = wanted;
            setrlimit(RLIMIT_NOFILE, &files);
        }
    }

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

        /* With no window showing, macOS would slow this process down to save
           power ("App Nap"), in the middle of processing sound for Audition. */
        static id awake;
        awake = [[NSProcessInfo processInfo]
            beginActivityWithOptions:NSActivityUserInitiatedAllowingIdleSystemSleep | NSActivityLatencyCritical
                              reason:@"Hosting audio plugins"];
        (void)awake; /* kept for as long as the helper runs */

        const char *quiet = getenv("AUBRIDGE_NO_NOTICE");
        if (quiet && quiet[0] == '1') g_noticeWanted = NO;

        /* The main thread says it is alive twice a second, also while a plugin
           shows a question of its own; a thread on the side watches for silence. */
        atomic_store(&g_mainBeat, now_ns());
        CFRunLoopTimerRef beat = CFRunLoopTimerCreateWithHandler(NULL, CFAbsoluteTimeGetCurrent(), 0.5, 0, 0,
                                                                 ^(CFRunLoopTimerRef timer) {
                                                                   (void)timer;
                                                                   atomic_store(&g_mainBeat, now_ns());
                                                                 });
        CFRunLoopAddTimer(CFRunLoopGetMain(), beat, kCFRunLoopCommonModes);
        pthread_t watcher;
        if (pthread_create(&watcher, NULL, watch_main_thread, NULL) == 0) pthread_detach(watcher);

        /* Shared-memory files an earlier helper left behind when it ended badly. */
        NSString *temp = NSTemporaryDirectory();
        for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:temp error:NULL]) {
            if ([name hasPrefix:@"aubridge-"] && [name hasSuffix:@".shared"])
                unlink([temp stringByAppendingPathComponent:name].fileSystemRepresentation);
        }

        hlog("helper ready on port %d", port);
        [NSApp run];
    }
    return 0;
}
