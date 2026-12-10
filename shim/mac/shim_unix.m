/*
 * AuditionM in-app shim, Mac half ("auditionm.so", x86_64, runs under Rosetta
 * inside the Wine process that is Audition).
 *
 * Wine loads this file when the Windows half (shim/win/shim.c) first calls
 * through the "unix call" gate, and from then on runs the functions in the
 * table at the bottom on the calling Windows thread. AppKit work happens on
 * the main thread, where Wine's Mac driver runs the application.
 *
 * What it does:
 *  - shows the Windows program's menu bar in the Mac menu bar, next to the
 *    application menu the Mac driver makes;
 *  - tells the Windows half which item was chosen, and when a menu is about
 *    to show so its items can be brought up to date first;
 *  - colours title bars to match the windows below them.
 *
 * Shortcuts are shown beside the items but are never taken by the menu: the
 * key press still goes to the window, and the program handles its own
 * shortcuts exactly as before.
 */
#import <Cocoa/Cocoa.h>
#import <objc/runtime.h>

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

#include "../shim_protocol.h"

typedef int32_t NTSTATUS;
#define STATUS_SUCCESS ((NTSTATUS)0)
#define STATUS_TIMEOUT ((NTSTATUS)0x00000102)
#define STATUS_INVALID_PARAMETER ((NTSTATUS)0xC000000D)

typedef NTSTATUS (*unixlib_entry_t)(void *args);

/* How long the Mac waits, when a menu is clicked, for the program to bring its items up to date. */
#define MENU_ANSWER_MS 90

/* A menu with at least this many Mac plugins in it is sorted into one submenu per maker. */
#define GROUP_AT_LEAST 24

static void mac_log(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void mac_log(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    fprintf(stderr, "auditionm-shim(mac): %s\n", line.UTF8String);
}

static NSString *folder_from(const char *variable);

static void deadline_after(struct timespec *deadline, unsigned milliseconds) {
    struct timeval now;
    gettimeofday(&now, NULL);
    uint64_t nanos = (uint64_t)now.tv_usec * 1000u + (uint64_t)(milliseconds % 1000u) * 1000000u;
    deadline->tv_sec = now.tv_sec + milliseconds / 1000u + (time_t)(nanos / 1000000000u);
    deadline->tv_nsec = (long)(nanos % 1000000000u);
}

/* ------------------------------------------------------------------------ */
/* Events for the Windows half                                                */
/* ------------------------------------------------------------------------ */

struct queued_event {
    uint32_t type, a, b, serial;
};

static pthread_mutex_t event_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t event_cond = PTHREAD_COND_INITIALIZER;
static struct queued_event event_queue[64];
static unsigned event_head, event_count;

static void post_event(uint32_t type, uint32_t a, uint32_t b, uint32_t serial) {
    pthread_mutex_lock(&event_lock);
    if (event_count < sizeof(event_queue) / sizeof(event_queue[0])) {
        struct queued_event *slot = &event_queue[(event_head + event_count) % (sizeof(event_queue) / sizeof(event_queue[0]))];
        slot->type = type;
        slot->a = a;
        slot->b = b;
        slot->serial = serial;
        event_count++;
        pthread_cond_signal(&event_cond);
    } else {
        static unsigned dropped;
        if (dropped++ == 0) {
            mac_log(@"the program did not take events for a while; a menu choice may have been lost");
        }
    }
    pthread_mutex_unlock(&event_lock);
}

/* ------------------------------------------------------------------------ */
/* The menu text handed over by the Windows half                              */
/* ------------------------------------------------------------------------ */

static pthread_mutex_t menu_lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t menu_cond = PTHREAD_COND_INITIALIZER;
static char *pending_text;       /* newest menu text, not yet shown */
static size_t pending_length;
static uint32_t pending_sequence; /* counts the texts received */
static uint32_t applied_sequence; /* the one the menu bar shows */
static uint32_t answered_serial;  /* newest "menu is opening" event that has been answered */
static uint32_t next_serial;

@interface AMNode : NSObject
@property(nonatomic) unsigned flags;
@property(nonatomic) uint32_t commandId;
@property(nonatomic) uint32_t submenu;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *shortcut;
@property(nonatomic, strong) NSMutableArray<AMNode *> *children;
@end

@implementation AMNode
@end

/* A right-click menu the Windows half has asked to have shown as a Mac menu. */
@interface AMPopupRequest : NSObject
@property(nonatomic) uint32_t token;
@property(nonatomic, copy) NSString *text;
@property(nonatomic) int32_t x;
@property(nonatomic) int32_t y;
@property(nonatomic) uint32_t flags;
/* The two below are set on the main thread and read on a Windows thread; both hold popup_lock. */
@property(nonatomic) uint32_t command;
@property(nonatomic) BOOL done;
@end

@implementation AMPopupRequest
@end

static pthread_mutex_t popup_lock = PTHREAD_MUTEX_INITIALIZER;
static AMPopupRequest *popup_current; /* one at a time: a menu is modal */
static uint32_t popup_next_token;

/* The object in Wine's Mac driver that runs the application, and the icon it made from the Windows program. */
@protocol AMWineController
+ (id)sharedController;
- (NSImage *)applicationIcon;
- (void)setApplicationIcon:(NSImage *)icon;
@end

/* Wine's Mac driver keeps each window's Windows handle in this property. */
@protocol AMWineWindow
- (void *)hwnd;
@end

static char kMineKey;   /* on a menu item: made by this file from the program's menu */
static char kHandleKey; /* on a menu: the Windows handle of the menu it mirrors */
static char kIndexKey;  /* on a menu: its place in its parent, as Windows counts */
static char kExtrasKey; /* on a menu: Mac-only items have been added */
static char kShortcutKey;   /* on a menu item: the key of its shortcut, shown while its menu is open */
static char kModifiersKey;  /* on a menu item: that shortcut's modifier keys */

static BOOL isMine(NSMenuItem *item) {
    return objc_getAssociatedObject(item, &kMineKey) != nil;
}

@interface AMShim : NSObject <NSMenuDelegate>
@property(nonatomic) BOOL started;
@property(nonatomic) BOOL syncing;
@property(nonatomic) BOOL tintTitleBars;
@property(nonatomic) BOOL hasProgramMenu;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSColor *> *tints;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) NSDictionary<NSString *, NSString *> *pluginMakers;
@property(nonatomic) time_t pluginMakersStamp;
@property(nonatomic, copy) NSString *lastGrouping;
@property(nonatomic) BOOL ownIcon;
@property(nonatomic) BOOL iconTaken;
@property(nonatomic) BOOL iconWatched;
@property(nonatomic) NSUInteger iconReplaced;
@property(nonatomic) NSTimeInterval iconReplacedAt;
@property(nonatomic, weak) NSImage *iconShown; /* what AppKit gave back once the program's icon was taken away */
@property(nonatomic) BOOL reshow; /* show the newest menu text again: favourites or recent plugins changed */
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSString *> *pluginNames; /* command -> a Mac plugin's full name */
@property(nonatomic, strong) NSMutableDictionary<NSString *, AMNode *> *pluginByName;   /* full name, small letters -> its item */
@property(nonatomic, strong) NSMutableArray<AMNode *> *groupedItems; /* the menu whose plugins were sorted by maker */
@property(nonatomic, strong) NSArray<NSArray *> *recentFiles; /* the program's own recent files: title, command */
@property(nonatomic, strong) NSMenu *dockMenu;
@property(nonatomic) NSUInteger shownMenus;
@property(nonatomic, strong) NSHashTable<NSMenu *> *openMenus;
@property(nonatomic, strong) AMPopupRequest *popupRequest; /* the right-click menu on screen, if any */
@property(nonatomic) uint32_t settingsCommand; /* the program's own Settings command, 0 if it has none */
@property(nonatomic, strong) NSMenuItem *settingsItem;
@property(nonatomic, strong) NSMenuItem *settingsSeparator;
@property(nonatomic) BOOL hasOwnEntries;
+ (AMShim *)shared;
- (void)start;
- (void)applyPending;
- (NSArray<AMNode *> *)parse:(NSString *)text;
- (void)syncMenu:(NSMenu *)menu withNodes:(NSArray<AMNode *> *)nodes insertAt:(NSInteger)start;
- (void)setColor:(uint32_t)rgb forWindow:(uint32_t)hwnd;
@end

/* The app's own entries in the application menu (further down). */
@interface AMShim (Own)
- (BOOL)addOwnEntriesTo:(NSMenu *)appMenu at:(NSInteger)index;
- (BOOL)refreshOwnMenu:(NSMenu *)menu;
- (void)refreshAutosaveMenu;
@end

@implementation AMShim

+ (AMShim *)shared {
    static AMShim *shim;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      shim = [[AMShim alloc] init];
      shim.tints = [NSMutableDictionary dictionary];
      shim.openMenus = [NSHashTable weakObjectsHashTable];
      shim.tintTitleBars = YES;
    });
    return shim;
}

- (void)start {
    if (self.started) {
        return;
    }
    self.started = YES;
    /* Catches up when the Mac driver builds its menu bar after the first menu text arrived,
       and puts title bar colours back if the driver reset them. */
    self.timer = [NSTimer timerWithTimeInterval:0.5 target:self selector:@selector(tick:) userInfo:nil repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    mac_log(@"started");
    [self applyIcon];
    [self watchDock];
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    [self applyPending];
    [self applyTints];
    [self applyIcon];
}

/*
 * The Mac driver makes an icon from the one stored in the Windows program
 * file, and hands it to the Dock when the program's first window shows. The
 * app's own icon (which follows light and dark mode) is what the Dock shows
 * for a program without an icon of its own, so:
 *  - as soon as this half is loaded, which is normally before the program
 *    has a window, the driver's icon is taken away, and the Dock never sees
 *    it;
 *  - should the program's icon be showing all the same (the window came
 *    first, or something set it again), it is taken away then.
 */
- (void)applyIcon {
    if (!self.ownIcon) {
        return;
    }
    Class<AMWineController> driver = NSClassFromString(@"WineApplicationController");
    id<AMWineController> controller = [(id)driver respondsToSelector:@selector(sharedController)] ? [driver sharedController] : nil;
    BOOL late = getenv("AUDITIONM_TEST_ICON_LATE") != NULL; /* the test's way of being too late */

    if (!self.iconWatched && !late) {
        if ([(id)controller respondsToSelector:@selector(setApplicationIcon:)]) {
            [controller setApplicationIcon:nil];
        }
        self.iconWatched = YES;
        mac_log(@"Dock icon: the program's own icon was taken away before %@",
                [NSApp activationPolicy] == NSApplicationActivationPolicyRegular ? @"(too late) its first window" : @"its first window");
    }
    if ([NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
        return;
    }
    NSImage *showing = NSApp.applicationIconImage;
    BOOL ours = showing == nil || showing == self.iconShown || [showing.name isEqualToString:NSImageNameApplicationIcon];
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];

    if (!self.iconTaken || (!ours && self.iconReplaced < 20 && now - self.iconReplacedAt > 2.0)) {
        if (late && !self.iconWatched) {
            self.iconWatched = YES;
        }
        if ([(id)controller respondsToSelector:@selector(setApplicationIcon:)]) {
            [controller setApplicationIcon:nil];
        }
        NSApp.applicationIconImage = nil; /* nil means: the icon the app bundle declares */
        self.iconShown = NSApp.applicationIconImage;
        if (!ours) {
            self.iconReplaced++;
            mac_log(@"Dock icon: the program's own icon was showing and was replaced (%lu times)", (unsigned long)self.iconReplaced);
        }
        self.iconTaken = YES;
        self.iconReplacedAt = now;
    }
}

/* ---- the Dock menu: the program's own recent files ------------------------ */

/*
 * Wine's application delegate has no Dock menu. One is added to its class, so
 * that a right click on the running Audition in the Dock offers the files in
 * the program's own list of recent files (the numbered items at the end of
 * its File menu), each sending the program the same command as that item.
 */
static NSMenu *dock_menu_for(id self_, SEL cmd, NSApplication *application) {
    (void)self_;
    (void)cmd;
    (void)application;
    return [AMShim shared].dockMenu;
}

- (void)watchDock {
    id delegate = NSApp.delegate;
    SEL selector = @selector(applicationDockMenu:);
    if (delegate == nil || [delegate respondsToSelector:selector]) {
        return;
    }
    if (class_addMethod([delegate class], selector, (IMP)dock_menu_for, "@@:@")) {
        mac_log(@"Dock menu: offers the program's recent files");
    }
}

/* "1 Z:\Users\...\Take 3.wav" in the first menu: one of the program's recent files. */
- (void)noteRecentFilesIn:(NSArray<AMNode *> *)top {
    NSMutableArray<NSArray *> *found = [NSMutableArray array];
    NSRegularExpression *numbered = [NSRegularExpression regularExpressionWithPattern:@"^([0-9]{1,2})[ \\t]+(.*[\\\\/:].*)$" options:0 error:NULL];
    for (AMNode *node in top.firstObject.children) {
        if ((node.flags & (SHIM_ITEM_SEPARATOR | SHIM_ITEM_SUBMENU)) != 0 || node.commandId == 0 || found.count >= 12) {
            continue;
        }
        NSTextCheckingResult *match = [numbered firstMatchInString:node.title options:0 range:NSMakeRange(0, node.title.length)];
        if (match == nil) {
            continue;
        }
        NSString *path = [node.title substringWithRange:[match rangeAtIndex:2]];
        NSRange cut = [path rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\\/"] options:NSBackwardsSearch];
        NSString *name = cut.location != NSNotFound ? [path substringFromIndex:cut.location + 1] : path;
        if (name.length > 0) {
            [found addObject:@[ name, @(node.commandId) ]];
        }
    }
    if ([found isEqualToArray:self.recentFiles]) {
        return;
    }
    self.recentFiles = found;
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    menu.autoenablesItems = NO;
    for (NSArray *entry in found) {
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:entry[0] action:@selector(dockChosen:) keyEquivalent:@""];
        item.target = self;
        item.tag = [entry[1] integerValue];
        [menu addItem:item];
    }
    self.dockMenu = found.count > 0 ? menu : nil;
    mac_log(@"Dock menu: %lu recent files", (unsigned long)found.count); /* the count only, never a name */
}

- (void)dockChosen:(NSMenuItem *)sender {
    [NSApp activateIgnoringOtherApps:YES];
    post_event(SHIM_EVENT_COMMAND, (uint32_t)sender.tag, 0, 0);
}

/* ---- menu text -> tree ------------------------------------------------- */

- (NSArray<AMNode *> *)parse:(NSString *)text {
    NSMutableArray<AMNode *> *top = [NSMutableArray array];
    NSMutableArray<NSMutableArray<AMNode *> *> *levels = [NSMutableArray arrayWithObject:top];

    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *fields = [line componentsSeparatedByString:@"\t"];
        if (fields.count < 6) {
            continue;
        }
        NSInteger depth = fields[0].integerValue;
        if (depth < 0 || depth >= (NSInteger)levels.count) {
            continue; /* a line whose parent is missing */
        }
        AMNode *node = [[AMNode alloc] init];
        node.flags = (unsigned)fields[1].longLongValue;
        node.commandId = (uint32_t)fields[2].longLongValue;
        node.submenu = (uint32_t)fields[3].longLongValue;
        node.title = fields[4];
        node.shortcut = fields[5];
        node.children = [NSMutableArray array];
        /*
         * An item the program paints itself, or shows as a picture, has no
         * text; a blank Mac menu item would help nobody. It is left out,
         * with whatever is inside it, and the Windows half keeps the
         * window's own menu strip when that hides a command.
         */
        if ((node.flags & SHIM_ITEM_NO_TEXT) == 0 || (node.flags & SHIM_ITEM_SEPARATOR) != 0) {
            [levels[(NSUInteger)depth] addObject:node];
        }
        /* What follows one level deeper belongs to this item. */
        [levels removeObjectsInRange:NSMakeRange((NSUInteger)depth + 1, levels.count - (NSUInteger)depth - 1)];
        [levels addObject:node.children];
    }
    return top;
}

/* ---- plugins sorted by maker --------------------------------------------- */

/* How a plugin's name is looked up: small letters, no spaces at the ends. */
static NSString *plugin_key(NSString *name) {
    return [name stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;
}

/* "Tube Preamp..." -> "Tube Preamp": the dots a program adds to a command that opens a window. */
static NSString *without_dots(NSString *title) {
    NSString *plain = title;
    if ([plain hasSuffix:@"..."]) {
        plain = [plain substringToIndex:plain.length - 3];
    } else if ([plain hasSuffix:@"…"]) {
        plain = [plain substringToIndex:plain.length - 1];
    }
    return [plain stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

/* The launcher writes one line per Mac plugin it offers the program: name <TAB> maker. */
- (void)loadPluginMakers {
    const char *path = getenv("AUDITIONM_PLUGIN_GROUPS");
    struct stat info;

    if (path == NULL || stat(path, &info) != 0) {
        self.pluginMakers = nil;
        return;
    }
    if (self.pluginMakers != nil && info.st_mtime == self.pluginMakersStamp) {
        return;
    }
    NSString *text = [NSString stringWithContentsOfFile:@(path) encoding:NSUTF8StringEncoding error:NULL];
    NSMutableDictionary<NSString *, NSString *> *makers = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSArray<NSString *> *fields = [line componentsSeparatedByString:@"\t"];
        if (fields.count >= 2 && fields[0].length > 0 && fields[1].length > 0) {
            NSString *name = plugin_key(fields[0]);
            if (name.length > 0 && makers[name] == nil) {
                makers[name] = fields[1];
            }
        }
    }
    self.pluginMakers = makers;
    self.pluginMakersStamp = info.st_mtime;
    mac_log(@"plugin makers known for %lu names", (unsigned long)makers.count);
}

/*
 * Sorting plugins by maker.
 *
 * Audition lists its VST plugins by name, and files those whose names begin
 * with the same word under a submenu named after that word: "UADx" > "Manley"
 * > "Tube Preamp...". A plugin's full name is the titles on the way down put
 * together again, without the dots. Where a menu holds many of the Mac's
 * plugins by that reading, they are shown as one submenu per maker instead,
 * each plugin under its full name, as other Mac audio programs do. Each item
 * still sends its own command. What is not one of the Mac's plugins stays
 * where it was, below the makers.
 */

/* Every Mac plugin below `items`: its item, its full name and its maker. */
- (void)pluginsBelow:(NSArray<AMNode *> *)items named:(NSString *)prefix depth:(int)depth into:(NSMutableArray<NSArray *> *)found {
    for (AMNode *node in items) {
        if (node.flags & SHIM_ITEM_SEPARATOR) {
            continue;
        }
        if (node.flags & SHIM_ITEM_SUBMENU) {
            if (depth < 6 && node.title.length > 0) {
                NSString *name = prefix.length > 0 ? [NSString stringWithFormat:@"%@ %@", prefix, node.title] : node.title;
                [self pluginsBelow:node.children named:name depth:depth + 1 into:found];
            }
            continue;
        }
        NSString *own = without_dots(node.title);
        NSString *name = prefix.length > 0 ? [NSString stringWithFormat:@"%@ %@", prefix, own] : own;
        NSString *maker = self.pluginMakers[plugin_key(name)];
        if (maker != nil) {
            [found addObject:@[node, name, maker]];
        }
    }
}

/* `items` without the given ones; a submenu left with nothing in it goes too, and so do separators left in a row. */
- (NSMutableArray<AMNode *> *)items:(NSArray<AMNode *> *)items without:(NSSet<AMNode *> *)taken {
    NSMutableArray<AMNode *> *kept = [NSMutableArray array];
    for (AMNode *node in items) {
        if ([taken containsObject:node]) {
            continue;
        }
        if (node.flags & SHIM_ITEM_SUBMENU) {
            NSUInteger before = node.children.count;
            NSMutableArray<AMNode *> *inside = [self items:node.children without:taken];
            if (before > 0 && inside.count == 0) {
                continue;
            }
            node.children = inside;
        }
        if ((node.flags & SHIM_ITEM_SEPARATOR) && (kept.count == 0 || (kept.lastObject.flags & SHIM_ITEM_SEPARATOR))) {
            continue;
        }
        [kept addObject:node];
    }
    while (kept.count > 0 && (kept.lastObject.flags & SHIM_ITEM_SEPARATOR)) {
        [kept removeLastObject];
    }
    return kept;
}

/*
 * A maker with hundreds of plugins gives a menu far taller than the screen.
 * macOS scrolls such a menu, and with a wheel mouse it scrolls in leaps: one
 * notch can skip dozens of names. So a list that would not fit is shown as
 * parts that do, each named after the first and last of what it holds, like
 * the guide words at the top of a dictionary page: "1176 – Avalon".
 */

/* How many rows a menu can have, on the screen with the menu bar, before it has to scroll. */
static NSUInteger rows_that_fit(void) {
    const char *forced = getenv("AUDITIONM_TEST_MENU_ROWS");
    if (forced != NULL && atoi(forced) >= 8) {
        return (NSUInteger)atoi(forced);
    }
    NSScreen *screen = NSScreen.screens.firstObject;
    CGFloat height = screen != nil ? screen.visibleFrame.size.height : 800;
    NSFont *font = [NSFont menuFontOfSize:0];
    CGFloat row = MAX(26.0, ceil(font.ascender - font.descender) + 8.0);
    NSInteger rows = (NSInteger)floor(height / row) - 2;
    return (NSUInteger)MAX(14, MIN(rows, 36));
}

/* Where two names first differ, capital and small letters counted as the same. */
static NSUInteger first_difference(NSString *a, NSString *b) {
    NSString *la = a.lowercaseString, *lb = b.lowercaseString;
    NSUInteger n = MIN(la.length, lb.length), i = 0;
    while (i < n && [la characterAtIndex:i] == [lb characterAtIndex:i]) {
        i++;
    }
    return i;
}

/* `name` up to the end of the word that holds position `at`: enough of it to tell it from its neighbour. */
static NSString *guide_word(NSString *name, NSUInteger at) {
    NSCharacterSet *space = [NSCharacterSet whitespaceCharacterSet];
    NSUInteger end = MIN(at, name.length);
    while (end < name.length && ![space characterIsMember:[name characterAtIndex:end]]) {
        end++;
    }
    NSString *word = [[name substringToIndex:end] stringByTrimmingCharactersInSet:space];
    if (word.length == 0) {
        word = name;
    }
    if (word.length > 24) {
        word = [[word substringToIndex:23] stringByAppendingString:@"…"];
    }
    return word;
}

/* How much every name starts with in common, in whole words: "UADx " for one maker's list. */
static NSUInteger shared_start(NSArray<NSString *> *names) {
    NSString *first = names.firstObject;
    NSUInteger shared = first.length;
    for (NSString *name in names) {
        shared = MIN(shared, first_difference(first, name));
        if (shared == 0) {
            return 0;
        }
    }
    while (shared > 0 && [first characterAtIndex:shared - 1] != ' ') {
        shared--;
    }
    return shared;
}

/*
 * `nodes` in parts of at most `fit`. firsts[i] and lasts[i] are the first and
 * the last name that nodes[i] stands for: the same name for a plugin, a range
 * for a part. If there are more parts than fit a menu, the parts are put in
 * parts themselves.
 */
- (NSMutableArray<AMNode *> *)parts:(NSArray<AMNode *> *)nodes
                             firsts:(NSArray<NSString *> *)firsts
                              lasts:(NSArray<NSString *> *)lasts
                                fit:(NSUInteger)fit
                              depth:(int)depth {
    NSUInteger count = nodes.count;
    if (count <= fit || depth > 4) {
        return [nodes mutableCopy];
    }

    /*
     * Parts of about the same size, a little under what fits, so each cut
     * can be moved a few names to where the names differ most: between two
     * letters rather than inside a run of names that start alike.
     */
    NSUInteger usual = fit - MIN(fit / 4, (NSUInteger)8);
    NSUInteger parts = (count + usual - 1) / usual;
    NSUInteger per = (count + parts - 1) / parts;
    NSUInteger reach = MIN(per / 3, (fit - per) / 2);
    NSMutableArray<NSNumber *> *cuts = [NSMutableArray arrayWithObject:@0]; /* where each part starts */

    for (NSUInteger k = 1; k < parts && k * per < count; k++) {
        NSUInteger nominal = k * per, best = nominal, bestAt = NSUIntegerMax, bestAway = 0;
        NSUInteger from = MAX(nominal > reach ? nominal - reach : (NSUInteger)1, cuts.lastObject.unsignedIntegerValue + 1);
        NSUInteger to = MIN(nominal + reach, count - 1);
        for (NSUInteger j = from; j <= to; j++) {
            NSUInteger at = first_difference(lasts[j - 1], firsts[j]);
            NSUInteger away = j > nominal ? j - nominal : nominal - j;
            if (at < bestAt || (at == bestAt && away < bestAway)) {
                bestAt = at;
                bestAway = away;
                best = j;
            }
        }
        [cuts addObject:@(best)];
    }

    NSMutableArray<AMNode *> *result = [NSMutableArray arrayWithCapacity:cuts.count];
    NSMutableArray<NSString *> *resultFirsts = [NSMutableArray arrayWithCapacity:cuts.count];
    NSMutableArray<NSString *> *resultLasts = [NSMutableArray arrayWithCapacity:cuts.count];
    for (NSUInteger p = 0; p < cuts.count; p++) {
        NSUInteger start = cuts[p].unsignedIntegerValue;
        NSUInteger end = p + 1 < cuts.count ? cuts[p + 1].unsignedIntegerValue : count; /* one past its last */
        NSString *from = start == 0 ? guide_word(firsts[0], 0)
                                    : guide_word(firsts[start], first_difference(lasts[start - 1], firsts[start]));
        NSString *to = end == count ? guide_word(lasts[count - 1], 0)
                                    : guide_word(lasts[end - 1], first_difference(lasts[end - 1], firsts[end]));
        AMNode *part = [[AMNode alloc] init];
        part.flags = SHIM_ITEM_SUBMENU;
        part.title = [from caseInsensitiveCompare:to] == NSOrderedSame ? from : [NSString stringWithFormat:@"%@ – %@", from, to];
        part.shortcut = @"";
        part.children = [[nodes subarrayWithRange:NSMakeRange(start, end - start)] mutableCopy];
        [result addObject:part];
        [resultFirsts addObject:firsts[start]];
        [resultLasts addObject:lasts[end - 1]];
    }
    return [self parts:result firsts:resultFirsts lasts:resultLasts fit:fit depth:depth + 1];
}

/* `items` (sorted by name) as they are if they fit a menu, else as submenus of parts that fit. */
- (NSMutableArray<AMNode *> *)inParts:(NSMutableArray<AMNode *> *)items {
    NSUInteger fit = rows_that_fit(), count = items.count;
    if (count <= fit) {
        return items;
    }

    /* The names the parts are called after: without dots, and without what all of them start with. */
    NSMutableArray<NSString *> *names = [NSMutableArray arrayWithCapacity:count];
    for (AMNode *item in items) {
        [names addObject:without_dots(item.title)];
    }
    NSUInteger skip = shared_start(names);
    for (NSUInteger i = 0; skip > 0 && i < count; i++) {
        if (names[i].length > skip) {
            names[i] = [names[i] substringFromIndex:skip];
        }
    }
    return [self parts:items firsts:names lasts:names fit:fit depth:0];
}

- (void)groupPluginsIn:(NSMutableArray<AMNode *> *)items under:(NSString *)title {
    if (self.pluginMakers.count == 0) {
        return;
    }
    NSMutableArray<NSArray *> *found = [NSMutableArray array];
    [self pluginsBelow:items named:@"" depth:0 into:found];
    if (found.count < GROUP_AT_LEAST) {
        /* Not from here: names are counted from the menu that holds the plugins, so try each menu inside. */
        for (AMNode *node in items) {
            if (node.children.count > 0) {
                [self groupPluginsIn:node.children under:node.title];
            }
        }
        return;
    }

    NSMutableDictionary<NSString *, NSMutableArray<AMNode *> *> *byMaker = [NSMutableDictionary dictionary];
    NSMutableSet<AMNode *> *taken = [NSMutableSet set];
    for (NSArray *entry in found) {
        AMNode *node = entry[0];
        NSString *name = entry[1], *maker = entry[2];
        AMNode *item = [[AMNode alloc] init];
        item.flags = node.flags;
        item.commandId = node.commandId;
        item.submenu = 0;
        /* Under its full name, with the dots if the program had put them. */
        item.title = [without_dots(node.title) isEqualToString:node.title] ? name : [name stringByAppendingString:@"..."];
        item.shortcut = node.shortcut ?: @"";
        item.children = [NSMutableArray array];
        if (byMaker[maker] == nil) {
            byMaker[maker] = [NSMutableArray array];
        }
        [byMaker[maker] addObject:item];
        [taken addObject:node];
        /* For Favourites and Recent Plugins. */
        if (item.commandId != 0) {
            self.pluginNames[@(item.commandId)] = name;
            if (self.pluginByName[plugin_key(name)] == nil) {
                self.pluginByName[plugin_key(name)] = item;
            }
        }
    }
    self.groupedItems = items;

    NSMutableArray<AMNode *> *rest = [self items:items without:taken];
    NSMutableArray<AMNode *> *result = [NSMutableArray array];
    NSArray<NSString *> *makers = [byMaker.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSUInteger inParts = 0; /* makers whose list is too long for one menu */
    for (NSString *maker in makers) {
        AMNode *group = [[AMNode alloc] init];
        group.flags = SHIM_ITEM_SUBMENU;
        group.title = maker;
        group.shortcut = @"";
        [byMaker[maker] sortUsingComparator:^NSComparisonResult(AMNode *a, AMNode *b) {
          return [a.title localizedStandardCompare:b.title];
        }];
        group.children = [self inParts:byMaker[maker]];
        if (group.children != byMaker[maker]) {
            inParts++;
        }
        [result addObject:group];
    }
    {
        /* The makers themselves, should there be more of them than fit beside what else the menu holds. */
        NSUInteger fit = rows_that_fit();
        NSUInteger room = rest.count + 1 < fit / 2 ? fit - rest.count - 1 : fit / 2;
        if (result.count > room) {
            [result setArray:[self parts:result firsts:makers lasts:makers fit:room depth:0]];
        }
    }
    if (rest.count > 0) {
        AMNode *line = [[AMNode alloc] init];
        line.flags = SHIM_ITEM_SEPARATOR;
        line.title = @"";
        line.shortcut = @"";
        line.children = [NSMutableArray array];
        [result addObject:line];
        [result addObjectsFromArray:rest];
    }
    [items setArray:result];

    NSString *summary = [NSString stringWithFormat:@"%@: %lu plugins sorted into %lu makers (%lu of them in parts of at most %lu, "
                                                   @"so no list has to scroll), %lu other entries left as they were",
                                                   title, (unsigned long)found.count, (unsigned long)makers.count,
                                                   (unsigned long)inParts, (unsigned long)rows_that_fit(), (unsigned long)rest.count];
    if (![summary isEqualToString:self.lastGrouping]) {
        self.lastGrouping = summary;
        mac_log(@"%@", summary);
    }
}

/* ---- favourite and recent plugins --------------------------------------- */

/*
 * Two lists of Mac plugins by full name, one name per line, in the data
 * folder: plugin-favorites.txt (chosen by the person: Option held while
 * choosing a plugin adds it or takes it out) and plugin-recent.txt (the last
 * ones used, newest first). Both are shown at the top of the menu of the
 * menu bar that holds the plugins, each item sending the same command as the
 * plugin's own item. Names, not commands, are kept, because the program
 * numbers its plugin commands afresh when its list changes.
 */
#define RECENT_PLUGINS 10
#define FAVORITES_MAX 200

static NSString *data_path(NSString *name) {
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    return folder != nil ? [folder stringByAppendingPathComponent:name] : nil;
}

static NSMutableArray<NSString *> *names_in(NSString *file) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    NSString *path = data_path(file);
    NSString *text = path != nil ? [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:NULL] : nil;
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        NSString *name = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (name.length > 0 && name.length < 300 && ![names containsObject:name]) {
            [names addObject:name];
        }
    }
    return names;
}

static void keep_names(NSArray<NSString *> *names, NSString *file) {
    NSString *path = data_path(file);
    if (path != nil) {
        NSString *text = names.count > 0 ? [[names componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"] : @"";
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
}

static AMNode *note_node(NSString *title) {
    AMNode *node = [[AMNode alloc] init];
    node.flags = title.length > 0 ? SHIM_ITEM_DISABLED : SHIM_ITEM_SEPARATOR;
    node.title = title;
    node.shortcut = @"";
    node.children = [NSMutableArray array];
    return node;
}

static BOOL holds(NSArray<AMNode *> *items, NSArray<AMNode *> *wanted, int depth) {
    if (items == wanted) {
        return YES;
    }
    for (AMNode *node in items) {
        if (depth < 8 && node.children.count > 0 && holds(node.children, wanted, depth + 1)) {
            return YES;
        }
    }
    return NO;
}

/* The items for these names that the program has now, in the given order. */
- (NSMutableArray<AMNode *> *)pluginItemsNamed:(NSArray<NSString *> *)names {
    NSMutableArray<AMNode *> *items = [NSMutableArray array];
    for (NSString *name in names) {
        AMNode *plugin = self.pluginByName[plugin_key(name)];
        if (plugin != nil) {
            AMNode *copy = [[AMNode alloc] init];
            copy.flags = plugin.flags & ~(SHIM_ITEM_SUBMENU | SHIM_ITEM_SEPARATOR);
            copy.commandId = plugin.commandId;
            copy.title = plugin.title;
            copy.shortcut = @"";
            copy.children = [NSMutableArray array];
            [items addObject:copy];
        }
    }
    return items;
}

- (void)addFavoritesTo:(NSMutableArray<AMNode *> *)top {
    if (self.groupedItems == nil || self.pluginByName.count == 0 || folder_from("AUDITIONM_DATA_DIR") == nil) {
        return;
    }
    AMNode *home = nil;
    for (AMNode *node in top) {
        if ((node.flags & SHIM_ITEM_SUBMENU) && holds(node.children, self.groupedItems, 0)) {
            home = node;
            break;
        }
    }
    if (home == nil) {
        return;
    }
    NSMutableArray<NSString *> *favorites = names_in(@"plugin-favorites.txt");
    [favorites sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSMutableArray<AMNode *> *chosen = [self pluginItemsNamed:favorites];
    if (chosen.count > (NSUInteger)rows_that_fit()) {
        chosen = [self inParts:chosen];
    }
    if (chosen.count == 0) {
        [chosen addObject:note_node(@"No favourites yet")];
    }
    [chosen addObject:note_node(@"")];
    [chosen addObject:note_node(@"Hold Option while choosing any plugin")];
    [chosen addObject:note_node(@"to add it here, or to take it out")];

    NSMutableArray<AMNode *> *recent = [self pluginItemsNamed:names_in(@"plugin-recent.txt")];
    if (recent.count == 0) {
        [recent addObject:note_node(@"None used yet")];
    }

    AMNode *favoritesMenu = note_node(@"Favourite Plugins");
    favoritesMenu.flags = SHIM_ITEM_SUBMENU;
    favoritesMenu.children = chosen;
    AMNode *recentMenu = note_node(@"Recent Plugins");
    recentMenu.flags = SHIM_ITEM_SUBMENU;
    recentMenu.children = recent;
    [home.children insertObject:favoritesMenu atIndex:0];
    [home.children insertObject:recentMenu atIndex:1];
    [home.children insertObject:note_node(@"") atIndex:2];
}

/* A Mac plugin was chosen from a menu. NO when the choice was only to change the favourites. */
- (BOOL)pluginChosen:(NSString *)name {
    if (([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0) {
        NSMutableArray<NSString *> *favorites = names_in(@"plugin-favorites.txt");
        NSUInteger at = [favorites indexOfObjectPassingTest:^BOOL(NSString *other, NSUInteger i, BOOL *stop) {
          (void)i;
          (void)stop;
          return [plugin_key(other) isEqualToString:plugin_key(name)];
        }];
        BOOL adding = at == NSNotFound;
        if (adding && favorites.count < FAVORITES_MAX) {
            [favorites addObject:name];
        } else if (!adding) {
            [favorites removeObjectAtIndex:at];
        }
        keep_names(favorites, @"plugin-favorites.txt");
        mac_log(@"favourite plugins: one %@, %lu now", adding ? @"added" : @"taken out", (unsigned long)favorites.count);
        self.reshow = YES;
        return NO;
    }
    NSMutableArray<NSString *> *recent = names_in(@"plugin-recent.txt");
    NSUInteger at = [recent indexOfObject:name];
    if (at != 0) {
        if (at != NSNotFound) {
            [recent removeObjectAtIndex:at];
        }
        [recent insertObject:name atIndex:0];
        while (recent.count > RECENT_PLUGINS) {
            [recent removeLastObject];
        }
        keep_names(recent, @"plugin-recent.txt");
        self.reshow = YES;
    }
    return YES;
}

/* ---- tree -> menu bar -------------------------------------------------- */

- (NSMenuItem *)newItemForNode:(AMNode *)node {
    NSMenuItem *item;
    if (node.flags & SHIM_ITEM_SEPARATOR) {
        item = [NSMenuItem separatorItem];
    } else {
        item = [[NSMenuItem alloc] initWithTitle:@"" action:@selector(chosen:) keyEquivalent:@""];
        item.target = self;
    }
    objc_setAssociatedObject(item, &kMineKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return item;
}

/* "Ctrl+Shift+S" -> the key and modifiers to show beside the item. Ctrl is shown as Command,
   because the Command key is what sends Ctrl to the program. */
- (NSString *)keyForName:(NSString *)name {
    static NSDictionary<NSString *, NSString *> *named;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
      NSString * (^one)(unichar) = ^(unichar c) {
        return [NSString stringWithCharacters:&c length:1];
      };
      named = @{
          @"space" : @" ",
          @"spacebar" : @" ",
          @"enter" : @"\r",
          @"return" : @"\r",
          @"tab" : @"\t",
          @"esc" : one(0x1b),
          @"escape" : one(0x1b),
          @"backspace" : one(NSBackspaceCharacter),
          @"del" : one(NSDeleteFunctionKey),
          @"delete" : one(NSDeleteFunctionKey),
          @"ins" : one(NSInsertFunctionKey),
          @"insert" : one(NSInsertFunctionKey),
          @"home" : one(NSHomeFunctionKey),
          @"end" : one(NSEndFunctionKey),
          @"pgup" : one(NSPageUpFunctionKey),
          @"page up" : one(NSPageUpFunctionKey),
          @"pgdn" : one(NSPageDownFunctionKey),
          @"page down" : one(NSPageDownFunctionKey),
          @"left" : one(NSLeftArrowFunctionKey),
          @"left arrow" : one(NSLeftArrowFunctionKey),
          @"right" : one(NSRightArrowFunctionKey),
          @"right arrow" : one(NSRightArrowFunctionKey),
          @"up" : one(NSUpArrowFunctionKey),
          @"up arrow" : one(NSUpArrowFunctionKey),
          @"down" : one(NSDownArrowFunctionKey),
          @"down arrow" : one(NSDownArrowFunctionKey),
      };
    });
    NSString *lower = name.lowercaseString;
    if (lower.length == 1) {
        return lower;
    }
    if (lower.length >= 2 && lower.length <= 3 && [lower characterAtIndex:0] == 'f') {
        NSInteger number = [lower substringFromIndex:1].integerValue;
        if (number >= 1 && number <= 24) {
            unichar c = (unichar)(NSF1FunctionKey + number - 1);
            return [NSString stringWithCharacters:&c length:1];
        }
    }
    return named[lower];
}

- (void)showShortcut:(NSString *)text onItem:(NSMenuItem *)item {
    NSString *key = @"";
    NSEventModifierFlags modifiers = 0;

    if (text.length > 0) {
        NSArray<NSString *> *parts = [text componentsSeparatedByString:@"+"];
        BOOL understood = YES;
        for (NSUInteger i = 0; i < parts.count && understood; i++) {
            NSString *part = [parts[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            NSString *lower = part.lowercaseString;
            if (i + 1 < parts.count) {
                if ([lower isEqualToString:@"ctrl"] || [lower isEqualToString:@"control"]) {
                    modifiers |= NSEventModifierFlagCommand;
                } else if ([lower isEqualToString:@"alt"]) {
                    modifiers |= NSEventModifierFlagOption;
                } else if ([lower isEqualToString:@"shift"]) {
                    modifiers |= NSEventModifierFlagShift;
                } else {
                    understood = NO;
                }
            } else {
                NSString *found = [self keyForName:part];
                if (found != nil) {
                    key = found;
                } else {
                    understood = NO;
                }
            }
        }
        if (!understood) {
            key = @"";
            modifiers = 0;
        }
    }
    objc_setAssociatedObject(item, &kShortcutKey, key, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(item, &kModifiersKey, @(modifiers), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [self shortcutOnItem:item shown:[self.openMenus containsObject:item.menu]];
}

/*
 * An item only carries its shortcut while its menu is on screen. A menu item
 * with a shortcut takes that key press for itself whenever it is pressed, and
 * the press must reach the program instead, which handles its own shortcuts.
 */
- (void)shortcutOnItem:(NSMenuItem *)item shown:(BOOL)shown {
    NSString *key = shown ? objc_getAssociatedObject(item, &kShortcutKey) : nil;
    NSNumber *modifiers = objc_getAssociatedObject(item, &kModifiersKey);

    if (key == nil) {
        key = @"";
    }
    if (![item.keyEquivalent isEqualToString:key]) {
        item.keyEquivalent = key;
    }
    if (key.length > 0 && item.keyEquivalentModifierMask != modifiers.unsignedIntegerValue) {
        item.keyEquivalentModifierMask = modifiers.unsignedIntegerValue;
    }
}

- (void)menuWillOpen:(NSMenu *)menu {
    [self.openMenus addObject:menu];
    for (NSMenuItem *item in menu.itemArray) {
        if (isMine(item) && !item.isSeparatorItem && item.submenu == nil) {
            [self shortcutOnItem:item shown:YES];
        }
    }
}

- (void)menuDidClose:(NSMenu *)menu {
    [self.openMenus removeObject:menu];
    for (NSMenuItem *item in menu.itemArray) {
        if (isMine(item) && !item.isSeparatorItem && item.submenu == nil) {
            [self shortcutOnItem:item shown:NO];
        }
    }
}

- (void)updateItem:(NSMenuItem *)item fromNode:(AMNode *)node index:(NSUInteger)index {
    NSString *title = node.title.length > 0 ? node.title : [NSString stringWithFormat:@"Item %u", node.commandId];
    BOOL enabled = (node.flags & SHIM_ITEM_DISABLED) == 0;
    NSControlStateValue state = (node.flags & SHIM_ITEM_CHECKED) ? NSControlStateValueOn : NSControlStateValueOff;

    if (![item.title isEqualToString:title]) {
        item.title = title;
    }
    if (item.enabled != enabled) {
        item.enabled = enabled;
    }
    if (item.state != state) {
        item.state = state;
    }
    item.tag = (NSInteger)node.commandId;

    if (node.flags & SHIM_ITEM_SUBMENU) {
        NSMenu *menu = item.submenu;
        if (menu == nil || objc_getAssociatedObject(menu, &kHandleKey) == nil) {
            menu = [[NSMenu alloc] initWithTitle:title];
            menu.autoenablesItems = NO;
            menu.delegate = self;
            item.submenu = menu;
        }
        if (![menu.title isEqualToString:title]) {
            menu.title = title;
        }
        objc_setAssociatedObject(menu, &kHandleKey, @(node.submenu), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(menu, &kIndexKey, @(index), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self syncMenu:menu withNodes:node.children insertAt:0];
    } else {
        if (item.submenu != nil) {
            item.submenu = nil;
        }
        item.target = self;
        item.action = @selector(chosen:);
        [self showShortcut:node.shortcut onItem:item];
    }
}

/*
 * Makes the items of `menu` that came from the program match `nodes`, in
 * place: an open menu keeps its items instead of being rebuilt under the
 * pointer. Items this file did not make from the program's menu (the Mac
 * driver's, the Help search field, the extras added below) are left alone.
 */
- (void)syncMenu:(NSMenu *)menu withNodes:(NSArray<AMNode *> *)nodes insertAt:(NSInteger)start {
    NSMutableArray<NSMenuItem *> *mine = [NSMutableArray array];
    for (NSMenuItem *item in menu.itemArray) {
        if (isMine(item)) {
            [mine addObject:item];
        }
    }
    for (NSUInteger i = 0; i < nodes.count; i++) {
        AMNode *node = nodes[i];
        BOOL separator = (node.flags & SHIM_ITEM_SEPARATOR) != 0;
        NSMenuItem *item = i < mine.count ? mine[i] : nil;

        if (item != nil && item.isSeparatorItem != separator) {
            NSInteger at = [menu indexOfItem:item];
            [menu removeItemAtIndex:at];
            item = [self newItemForNode:node];
            [menu insertItem:item atIndex:at];
            mine[i] = item;
        } else if (item == nil) {
            NSInteger at = mine.count > 0 ? [menu indexOfItem:mine.lastObject] + 1 : MIN(start, menu.numberOfItems);
            item = [self newItemForNode:node];
            [menu insertItem:item atIndex:at];
            [mine addObject:item];
        }
        if (!separator) {
            [self updateItem:item fromNode:node index:i];
        }
    }
    while (mine.count > nodes.count) {
        [menu removeItem:mine.lastObject];
        [mine removeLastObject];
    }
}

/* The command of the first plain item, anywhere in the menus, with one of these titles. */
- (uint32_t)commandTitled:(NSArray<NSString *> *)titles in:(NSArray<AMNode *> *)items {
    for (AMNode *node in items) {
        if (node.flags & SHIM_ITEM_SEPARATOR) {
            continue;
        }
        if (node.flags & SHIM_ITEM_SUBMENU) {
            uint32_t found = [self commandTitled:titles in:node.children];
            if (found != 0) {
                return found;
            }
        } else if (node.commandId != 0 && [titles containsObject:node.title.lowercaseString]) {
            return node.commandId;
        }
    }
    return 0;
}

/*
 * Two Mac habits. Quit lives in the application menu, so the program's own
 * Exit at the end of its first menu is not shown a second time. And the
 * program's Settings command is also offered in the application menu, where
 * a Mac user looks for it.
 */
- (void)followMacHabits:(NSMutableArray<AMNode *> *)top {
    NSMutableArray<AMNode *> *first = top.firstObject.children;
    AMNode *last = first.lastObject;
    NSString *title = last.title.lowercaseString;

    if (last != nil && (last.flags & (SHIM_ITEM_SEPARATOR | SHIM_ITEM_SUBMENU)) == 0 &&
        ([title isEqualToString:@"exit"] || [title isEqualToString:@"quit"])) {
        [first removeLastObject];
        while (first.count > 0 && (first.lastObject.flags & SHIM_ITEM_SEPARATOR)) {
            [first removeLastObject];
        }
    }
    self.settingsCommand = [self commandTitled:@[ @"settings...", @"settings…", @"preferences...", @"preferences…" ] in:top];
}

/* Mac conventions around the mirrored menus. Safe to run after every sync. */
- (void)arrangeExtras {
    NSMenu *mainMenu = NSApp.mainMenu;
    NSMenuItem *driverWindowItem = nil, *programWindowItem = nil, *programHelpItem = nil;

    for (NSMenuItem *item in mainMenu.itemArray) {
        if (isMine(item)) {
            if ([item.title isEqualToString:@"Window"]) {
                programWindowItem = item;
            } else if ([item.title isEqualToString:@"Help"]) {
                programHelpItem = item;
            }
        } else if (item.submenu != nil && item.submenu == NSApp.windowsMenu) {
            driverWindowItem = item;
        }
    }

    /* One Window menu: the program's, with Minimize and Zoom at its end. */
    if (driverWindowItem != nil) {
        driverWindowItem.hidden = (programWindowItem != nil);
    }
    if (programWindowItem.submenu != nil && objc_getAssociatedObject(programWindowItem.submenu, &kExtrasKey) == nil) {
        NSMenu *menu = programWindowItem.submenu;
        NSMenuItem *minimize = [[NSMenuItem alloc] initWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@""];
        NSMenuItem *zoom = [[NSMenuItem alloc] initWithTitle:@"Zoom" action:@selector(performZoom:) keyEquivalent:@""];
        minimize.enabled = YES;
        zoom.enabled = YES;
        [menu addItem:[NSMenuItem separatorItem]];
        [menu addItem:minimize];
        [menu addItem:zoom];
        objc_setAssociatedObject(menu, &kExtrasKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (programHelpItem.submenu != nil && NSApp.helpMenu != programHelpItem.submenu) {
        NSApp.helpMenu = programHelpItem.submenu; /* gives it the Mac's menu search field */
    }

    /* Application menu: About at the top, and Quit that asks the program to close. */
    NSMenu *appMenu = mainMenu.numberOfItems > 0 ? [mainMenu itemAtIndex:0].submenu : nil;
    if (appMenu != nil && objc_getAssociatedObject(appMenu, &kExtrasKey) == nil) {
        NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"] ?: @"AuditionM";
        NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"About %@", name]
                                                       action:@selector(showAbout:)
                                                keyEquivalent:@""];
        about.target = self;
        [appMenu insertItem:about atIndex:0];
        [appMenu insertItem:[NSMenuItem separatorItem] atIndex:1];
        for (NSMenuItem *item in appMenu.itemArray) {
            if (item.action == @selector(terminate:)) {
                item.target = self;
                item.action = @selector(quit:);
                item.keyEquivalent = @"q";
                item.keyEquivalentModifierMask = NSEventModifierFlagCommand;
            }
        }
        /* Settings, shown only while the program has such a command. */
        self.settingsItem = [[NSMenuItem alloc] initWithTitle:@"Settings…" action:@selector(openSettings:) keyEquivalent:@","];
        self.settingsItem.target = self;
        self.settingsSeparator = [NSMenuItem separatorItem];
        [appMenu insertItem:self.settingsItem atIndex:2];
        [appMenu insertItem:self.settingsSeparator atIndex:3];
        /* The app's own entries (Plugins, Options and the like) come after the program's Settings. */
        self.hasOwnEntries = [self addOwnEntriesTo:appMenu at:3];
        objc_setAssociatedObject(appMenu, &kExtrasKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    self.settingsItem.hidden = (self.settingsCommand == 0);
    self.settingsSeparator.hidden = (self.settingsCommand == 0 && !self.hasOwnEntries);
}

/* Shows the newest menu text, if there is one that is not showing yet. Main thread only. */
- (void)applyPending {
    NSString *text = nil;
    uint32_t sequence;

    if (self.syncing) {
        return;
    }
    NSMenu *mainMenu = NSApp.mainMenu;
    if (mainMenu == nil || mainMenu.numberOfItems == 0) {
        return; /* the Mac driver makes the menu bar when the first window shows; the timer retries */
    }

    BOOL again = self.reshow;
    pthread_mutex_lock(&menu_lock);
    sequence = pending_sequence;
    if ((sequence != applied_sequence || again) && pending_text != NULL) {
        text = [[NSString alloc] initWithBytes:pending_text length:pending_length encoding:NSUTF8StringEncoding];
    }
    pthread_mutex_unlock(&menu_lock);
    self.reshow = NO;
    if (sequence == applied_sequence && (!again || text == nil)) {
        return;
    }

    NSMutableArray<AMNode *> *nodes = text != nil ? [[self parse:text] mutableCopy] : [NSMutableArray array];
    [self loadPluginMakers];
    self.pluginNames = [NSMutableDictionary dictionary];
    self.pluginByName = [NSMutableDictionary dictionary];
    self.groupedItems = nil;
    [self noteRecentFilesIn:nodes];
    [self groupPluginsIn:nodes under:@"menu bar"];
    [self addFavoritesTo:nodes];
    [self followMacHabits:nodes];
    self.syncing = YES;
    @try {
        [self syncMenu:mainMenu withNodes:nodes insertAt:1];
        self.hasProgramMenu = nodes.count > 0;
        [self arrangeExtras];
    } @catch (NSException *exception) {
        mac_log(@"menu update failed: %@", exception.reason);
    }
    self.syncing = NO;
    applied_sequence = sequence;
    if (nodes.count != self.shownMenus) { /* say so when it changes, not at every refresh */
        self.shownMenus = nodes.count;
        mac_log(@"menu bar shows %lu menus", (unsigned long)nodes.count);
    }
}

/* ---- menu callbacks ------------------------------------------------------ */

- (void)chosen:(NSMenuItem *)sender {
    if (self.popupRequest != nil) {
        pthread_mutex_lock(&popup_lock);
        self.popupRequest.command = (uint32_t)sender.tag;
        pthread_mutex_unlock(&popup_lock);
        return;
    }
    NSString *plugin = self.pluginNames[@(sender.tag)];
    if (plugin != nil && ![self pluginChosen:plugin]) {
        return;
    }
    post_event(SHIM_EVENT_COMMAND, (uint32_t)sender.tag, 0, 0);
}

- (void)quit:(id)sender {
    if (self.hasProgramMenu) {
        post_event(SHIM_EVENT_QUIT, 0, 0, 0);
    } else {
        [NSApp terminate:sender];
    }
}

- (void)openSettings:(id)sender {
    (void)sender;
    if (self.settingsCommand != 0) {
        post_event(SHIM_EVENT_COMMAND, self.settingsCommand, 0, 0);
    }
}

- (void)showAbout:(id)sender {
    (void)sender;
    NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"] ?: @"AuditionM";
    const char *version = getenv("AUDITIONM_VERSION");
    NSString *credits = @"Runs your own copy of Adobe Audition 1.5 on a Mac.\n"
                        @"Not affiliated with Adobe. Contains no Adobe software.\n\n"
                        @"Windows compatibility by the Wine project, used under the GNU LGPL. "
                        @"Its source code is at winehq.org.";
    NSDictionary *attributes = @{
        NSFontAttributeName : [NSFont systemFontOfSize:11],
        NSForegroundColorAttributeName : [NSColor labelColor]
    };
    [NSApp activateIgnoringOtherApps:YES];
    [NSApp orderFrontStandardAboutPanelWithOptions:@{
        NSAboutPanelOptionApplicationName : name,
        NSAboutPanelOptionApplicationVersion : version ? @(version) : @"",
        NSAboutPanelOptionVersion : @"",
        NSAboutPanelOptionCredits : [[NSAttributedString alloc] initWithString:credits attributes:attributes]
    }];
}

/* A menu is about to show: let the program bring its items up to date first, briefly. */
- (void)menuNeedsUpdate:(NSMenu *)menu {
    NSNumber *handle = objc_getAssociatedObject(menu, &kHandleKey);
    NSNumber *index = objc_getAssociatedObject(menu, &kIndexKey);
    struct timespec deadline;
    uint32_t serial;

    if ([self refreshOwnMenu:menu]) {
        return; /* one of the app's own menus, not the program's */
    }

    if (self.syncing || self.popupRequest != nil || handle == nil || handle.unsignedIntValue == 0) {
        return; /* a maker's submenu is ours, not the program's: its parent was brought up to date */
    }
    if (menu.supermenu != NSApp.mainMenu) {
        /*
         * A menu inside a menu. The program was told about everything inside
         * when the menu of the menu bar opened, so nothing is waited for
         * here: moving through a long list of submenus stays quick. The
         * program is still told, and what it changes shows a moment later.
         */
        post_event(SHIM_EVENT_MENU_OPEN, handle.unsignedIntValue, index.unsignedIntValue, 0);
        return;
    }
    pthread_mutex_lock(&menu_lock);
    serial = ++next_serial;
    pthread_mutex_unlock(&menu_lock);

    post_event(SHIM_EVENT_MENU_OPEN, handle.unsignedIntValue, index.unsignedIntValue, serial);

    deadline_after(&deadline, MENU_ANSWER_MS);
    pthread_mutex_lock(&menu_lock);
    while ((int32_t)(answered_serial - serial) < 0) {
        if (pthread_cond_timedwait(&menu_cond, &menu_lock, &deadline) == ETIMEDOUT) {
            break;
        }
    }
    pthread_mutex_unlock(&menu_lock);
    [self applyPending];
}

/* Never let a menu take a key press: the program handles its own shortcuts. */
- (BOOL)menuHasKeyEquivalent:(NSMenu *)menu forEvent:(NSEvent *)event target:(id _Nullable *_Nonnull)target action:(SEL _Nullable *_Nonnull)action {
    (void)menu;
    (void)event;
    (void)target;
    (void)action;
    return NO;
}

/* ---- title bars ---------------------------------------------------------- */

- (void)setColor:(uint32_t)rgb forWindow:(uint32_t)hwnd {
    CGFloat red = (rgb & 0xff) / 255.0, green = ((rgb >> 8) & 0xff) / 255.0, blue = ((rgb >> 16) & 0xff) / 255.0;
    self.tints[@(hwnd)] = [NSColor colorWithSRGBRed:red green:green blue:blue alpha:1.0];
    mac_log(@"title bar colour %02x%02x%02x for window %x", rgb & 0xff, (rgb >> 8) & 0xff, (rgb >> 16) & 0xff, hwnd);
    [self applyTints];
}

- (void)applyTints {
    NSMutableSet<NSNumber *> *alive = [NSMutableSet set];

    if (!self.tintTitleBars || self.tints.count == 0) {
        return;
    }
    for (NSWindow *window in NSApp.windows) {
        if (![window respondsToSelector:@selector(hwnd)]) {
            continue;
        }
        NSNumber *handle = @((uint32_t)(uintptr_t)[(id<AMWineWindow>)window hwnd]);
        NSColor *colour = self.tints[handle];
        if (colour == nil) {
            continue;
        }
        [alive addObject:handle];
        if (!(window.styleMask & NSWindowStyleMaskTitled) || !window.isOpaque) {
            continue; /* no title bar, or a see-through window that needs its clear background */
        }
        if (!window.titlebarAppearsTransparent) {
            window.titlebarAppearsTransparent = YES;
        }
        if (![window.backgroundColor isEqual:colour]) {
            window.backgroundColor = colour;
        }
        /* Title text and buttons in the tone that reads on this colour. */
        CGFloat luminance = 0.2126 * colour.redComponent + 0.7152 * colour.greenComponent + 0.0722 * colour.blueComponent;
        NSAppearanceName wanted = luminance < 0.5 ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua;
        if (![window.appearance.name isEqualToString:wanted]) {
            window.appearance = [NSAppearance appearanceNamed:wanted];
        }
    }
    if (self.tints.count > 256) {
        for (NSNumber *handle in self.tints.allKeys) {
            if (![alive containsObject:handle]) {
                [self.tints removeObjectForKey:handle];
            }
        }
    }
}

@end

/* ------------------------------------------------------------------------ */
/* The app's own entries in the application menu                              */
/* ------------------------------------------------------------------------ */

/*
 * Plugins..., Options, Save a Problem Report and Show Log Files, in the
 * AuditionM menu after the program's own Settings. The options are the
 * switches the launcher reads at the next start: empty files in the data
 * folder. Plugins and the report are the launcher's work; the app's native
 * part, which started the launcher, is asked to run them.
 */
static char kSwitchFileKey;   /* on a menu item: the switch file it stands for */
static char kSwitchSenseKey;  /* on a menu item: @YES when it is ticked while the file is absent */
static NSMenu *own_options;
static NSMenu *own_fonts;
static NSMenu *own_autosave;
static NSMenuItem *autosave_status;

/*
 * Autosave (shim/win/autosave.c does the work). What is set lives in small
 * files in the data folder, written from the menu here and read whenever the
 * Windows half asks, every few seconds, so a change takes effect at once:
 *   .autosave-minutes   how often; no file, or 0: off
 *   .autosave-folder    where to; no file: "AuditionM Autosave" in Music
 *   .autosave-keep      how many copies of one sound are kept (10)
 */
static pthread_mutex_t autosave_lock = PTHREAD_MUTEX_INITIALIZER;
static uint32_t autosave_state, autosave_age = UINT32_MAX;
static time_t autosave_told; /* when the Windows half last said where it stands */

static NSString *folder_from(const char *variable) {
    const char *value = getenv(variable);
    if (value == NULL || value[0] == 0) {
        return nil;
    }
    return [[NSFileManager defaultManager] stringWithFileSystemRepresentation:value length:strlen(value)];
}

/* What a small settings file in the data folder says; nil if there is none. */
static NSString *setting_named(NSString *name) {
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    if (folder == nil) {
        return nil;
    }
    NSString *text = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:name]
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return text.length > 0 ? text : nil;
}

static unsigned autosave_minutes(void) {
    int minutes = setting_named(@".autosave-minutes").intValue;
    return minutes > 0 && minutes <= 240 ? (unsigned)minutes : 0;
}

static NSString *autosave_folder(void) {
    NSString *chosen = setting_named(@".autosave-folder");
    if (chosen == nil) {
        chosen = [NSHomeDirectory() stringByAppendingPathComponent:@"Music/AuditionM Autosave"];
    }
    return chosen.stringByStandardizingPath;
}

/* One line for the app's native part: run this launcher command. */
static BOOL ask_native_part(NSString *command) {
    NSString *folder = folder_from("AUDITIONM_UI_DIR");
    if (folder == nil) {
        return NO;
    }
    NSString *line = [NSString stringWithFormat:@"launcher\t%@\n", command];
    const char *bytes = line.UTF8String;
    int fd = open([folder stringByAppendingPathComponent:@"req"].fileSystemRepresentation, O_WRONLY | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) {
        return NO;
    }
    ssize_t written = write(fd, bytes, strlen(bytes));
    close(fd);
    return written > 0;
}

@implementation AMShim (Own)

- (NSMenuItem *)switchTitled:(NSString *)title file:(NSString *)file tickedWhenAbsent:(BOOL)absent {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:@selector(flipSwitch:) keyEquivalent:@""];
    item.target = self;
    objc_setAssociatedObject(item, &kSwitchFileKey, file, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(item, &kSwitchSenseKey, @(absent), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return item;
}

- (NSMenuItem *)ownItemTitled:(NSString *)title action:(SEL)action {
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:@""];
    item.target = self;
    return item;
}

- (BOOL)addOwnEntriesTo:(NSMenu *)appMenu at:(NSInteger)index {
    if (folder_from("AUDITIONM_DATA_DIR") == nil) {
        return NO; /* started without the launcher: nothing to manage */
    }
    BOOL native = folder_from("AUDITIONM_UI_DIR") != nil;

    NSMenu *options = [[NSMenu alloc] initWithTitle:@"Options"];
    options.autoenablesItems = NO;
    options.delegate = self;
    [options addItem:[self switchTitled:@"Sort Plugins by Maker" file:@".flat-plugin-list" tickedWhenAbsent:YES]];
    [options addItem:[self switchTitled:@"List Mono Versions of Plugins Too" file:@".all-plugin-variants" tickedWhenAbsent:NO]];
    [options addItem:[self switchTitled:@"Show “Applying…” While an Effect Is Worked In" file:@".no-plugin-notice" tickedWhenAbsent:YES]];
    [options addItem:[NSMenuItem separatorItem]];
    [options addItem:[self switchTitled:@"Mac Window for Opening Files" file:@".classic-open-window" tickedWhenAbsent:YES]];
    [options addItem:[self switchTitled:@"Mac Right-Click Menus" file:@".classic-popup-menus" tickedWhenAbsent:YES]];
    [options addItem:[self switchTitled:@"Title Bars in the Window’s Colour" file:@".no-title-tint" tickedWhenAbsent:YES]];
    [options addItem:[self switchTitled:@"Keep Audition’s Menu Strip in Its Window as Well" file:@".keep-window-menu" tickedWhenAbsent:NO]];
    [options addItem:[NSMenuItem separatorItem]];

    /*
     * Fonts every Mac has. What is written to the file is the font's name as
     * Windows programs know it, and the shim's Windows half has dialogs and
     * lists drawn in it. "Standard" is how it was before there was a choice.
     * Bold is a switch of its own, so it goes with any of them.
     */
    NSMenu *fonts = [[NSMenu alloc] initWithTitle:@"Font"];
    fonts.autoenablesItems = NO;
    fonts.delegate = self;
    for (NSArray<NSString *> *choice in @[
             @[@"Standard", @"modern"], @[@"Lucida Grande", @"Lucida Grande"], @[@"Verdana (Wider)", @"Verdana"],
             @[@"Geneva", @"Geneva"], @[@"Trebuchet", @"Trebuchet MS"], @[@"Helvetica Neue (Lighter)", @"Helvetica Neue"],
             @[@"DIN Alternate (Narrow, Always Bold)", @"DIN Alternate"],
             @[@"Arial Rounded (Always Bold)", @"Arial Rounded MT Bold"]
         ]) {
        NSMenuItem *item = [self ownItemTitled:choice[0] action:@selector(chooseFont:)];
        item.representedObject = choice[1];
        [fonts addItem:item];
    }
    [fonts addItem:[NSMenuItem separatorItem]];
    [fonts addItem:[self switchTitled:@"Bold" file:@".font-bold" tickedWhenAbsent:NO]];
    NSMenuItem *fontItem = [[NSMenuItem alloc] initWithTitle:@"Font in Dialogs and Lists" action:NULL keyEquivalent:@""];
    fontItem.submenu = fonts;
    [options addItem:fontItem];
    [options addItem:[self switchTitled:@"Sharper Text (Experimental, Retina Screens)" file:@".sharper-text" tickedWhenAbsent:NO]];
    [options addItem:[self switchTitled:@"Detailed Audio Logging" file:@".detailed-logging" tickedWhenAbsent:NO]];
    [options addItem:[NSMenuItem separatorItem]];
    NSMenuItem *note = [[NSMenuItem alloc] initWithTitle:@"Changes apply the next time AuditionM opens" action:NULL keyEquivalent:@""];
    note.enabled = NO;
    [options addItem:note];
    own_options = options;
    own_fonts = fonts;

    NSMutableArray<NSMenuItem *> *entries = [NSMutableArray array];
    if (native) {
        [entries addObject:[self ownItemTitled:@"Plugins…" action:@selector(managePlugins:)]];
    }
    NSMenuItem *optionsItem = [[NSMenuItem alloc] initWithTitle:@"Options" action:NULL keyEquivalent:@""];
    optionsItem.submenu = options;
    [entries addObject:optionsItem];

    NSMenu *autosave = [[NSMenu alloc] initWithTitle:@"Autosave"];
    autosave.autoenablesItems = NO;
    autosave.delegate = self;
    for (NSNumber *minutes in @[ @0, @2, @5, @10, @15, @30 ]) {
        NSString *title = minutes.intValue == 0 ? @"Off" : [NSString stringWithFormat:@"Every %d Minutes", minutes.intValue];
        NSMenuItem *item = [self ownItemTitled:title action:@selector(chooseAutosave:)];
        item.representedObject = minutes;
        [autosave addItem:item];
    }
    [autosave addItem:[NSMenuItem separatorItem]];
    [autosave addItem:[self ownItemTitled:@"Show the Autosave Folder" action:@selector(showAutosaveFolder:)]];
    [autosave addItem:[NSMenuItem separatorItem]];
    autosave_status = [[NSMenuItem alloc] initWithTitle:@"Autosave is off" action:NULL keyEquivalent:@""];
    autosave_status.enabled = NO;
    [autosave addItem:autosave_status];
    for (NSString *line in @[ @"Copies of the sound being edited, made while Audition is idle", @"Sessions of many tracks are not copied yet" ]) {
        NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:line action:NULL keyEquivalent:@""];
        about.enabled = NO;
        [autosave addItem:about];
    }
    own_autosave = autosave;
    NSMenuItem *autosaveItem = [[NSMenuItem alloc] initWithTitle:@"Autosave" action:NULL keyEquivalent:@""];
    autosaveItem.submenu = autosave;
    [entries addObject:autosaveItem];
    if (native) {
        [entries addObject:[self ownItemTitled:@"Save a Problem Report…" action:@selector(saveReport:)]];
    }
    if (folder_from("AUDITIONM_LOG_DIR") != nil) {
        [entries addObject:[self ownItemTitled:@"Show Log Files" action:@selector(showLogs:)]];
    }
    for (NSMenuItem *entry in entries) {
        [appMenu insertItem:entry atIndex:MIN(index, appMenu.numberOfItems)];
        index++;
    }
    [self refreshOwnMenu:options];
    return YES;
}

/* Ticks follow the files. Returns NO for a menu that is not one of these. */
- (BOOL)refreshOwnMenu:(NSMenu *)menu {
    if (menu != nil && menu == own_autosave) {
        [self refreshAutosaveMenu];
        return YES;
    }
    if (menu == nil || (menu != own_options && menu != own_fonts)) {
        return NO;
    }
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    NSFileManager *files = [NSFileManager defaultManager];
    for (NSMenuItem *item in [own_options.itemArray arrayByAddingObjectsFromArray:own_fonts.itemArray]) {
        NSString *file = objc_getAssociatedObject(item, &kSwitchFileKey);
        if (file == nil) {
            continue;
        }
        BOOL present = [files fileExistsAtPath:[folder stringByAppendingPathComponent:file]];
        BOOL absentMeansOn = [objc_getAssociatedObject(item, &kSwitchSenseKey) boolValue];
        item.state = (present != absentMeansOn) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSString *font = [NSString stringWithContentsOfFile:[folder stringByAppendingPathComponent:@".font-choice"]
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    font = [font stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (font.length == 0) {
        font = @"modern"; /* what the launcher takes when nothing was chosen */
    }
    for (NSMenuItem *item in own_fonts.itemArray) {
        NSString *choice = item.representedObject;
        if (choice != nil) {
            item.state = [choice caseInsensitiveCompare:font] == NSOrderedSame ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }
    return YES;
}

- (void)flipSwitch:(NSMenuItem *)sender {
    NSString *file = objc_getAssociatedObject(sender, &kSwitchFileKey);
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    if (file == nil || folder == nil) {
        return;
    }
    NSString *path = [folder stringByAppendingPathComponent:file];
    NSFileManager *files = [NSFileManager defaultManager];
    if ([files fileExistsAtPath:path]) {
        [files removeItemAtPath:path error:NULL];
    } else {
        [files createFileAtPath:path contents:[NSData data] attributes:nil];
    }
    mac_log(@"option %@ is now %@", file, [files fileExistsAtPath:path] ? @"set" : @"not set");
    [self refreshOwnMenu:own_options];
}

- (void)chooseFont:(NSMenuItem *)sender {
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    NSString *choice = sender.representedObject;
    if (folder == nil || choice == nil) {
        return;
    }
    [[choice stringByAppendingString:@"\n"] writeToFile:[folder stringByAppendingPathComponent:@".font-choice"]
                                             atomically:YES
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    mac_log(@"font choice is now %@", choice);
    [self refreshOwnMenu:own_fonts];
}

/* The tick beside how often, and a line that says where autosave stands. */
- (void)refreshAutosaveMenu {
    if (own_autosave == nil) {
        return;
    }
    unsigned minutes = autosave_minutes();
    for (NSMenuItem *item in own_autosave.itemArray) {
        NSNumber *choice = item.representedObject;
        if ([choice isKindOfClass:[NSNumber class]]) {
            item.state = choice.unsignedIntValue == minutes ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }

    pthread_mutex_lock(&autosave_lock);
    uint32_t state = autosave_state, age = autosave_age;
    time_t told = autosave_told;
    pthread_mutex_unlock(&autosave_lock);

    NSString *last = nil;
    if (told != 0 && age != UINT32_MAX) {
        NSDate *when = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)told - (NSTimeInterval)age];
        last = [NSDateFormatter localizedStringFromDate:when dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterShortStyle];
    }
    NSString *status;
    if (minutes == 0) {
        status = @"Autosave is off";
    } else if (told == 0 || time(NULL) - told > 20 || state == SHIM_AUTOSAVE_OFF) {
        status = @"On";
    } else if (state == SHIM_AUTOSAVE_UNAVAILABLE) {
        status = @"Cannot work in this setup; see the log files";
    } else if (state == SHIM_AUTOSAVE_STOPPED) {
        status = @"Stopped after failed tries; choose a time again to retry";
    } else if (state == SHIM_AUTOSAVE_NO_COMMAND) {
        status = last != nil ? [NSString stringWithFormat:@"Nothing to copy in this view; last copy at %@", last]
                             : @"Nothing to copy in this view (it has no Save Copy As)";
    } else if (state == SHIM_AUTOSAVE_HELD) {
        status = last != nil ? [NSString stringWithFormat:@"Last copy at %@; waiting for Audition to be idle", last]
                             : @"Waiting for Audition to be idle";
    } else {
        status = last != nil ? [NSString stringWithFormat:@"Last copy at %@", last] : @"On; no copy made yet";
    }
    autosave_status.title = status;
}

- (void)chooseAutosave:(NSMenuItem *)sender {
    NSString *folder = folder_from("AUDITIONM_DATA_DIR");
    NSNumber *minutes = sender.representedObject;
    if (folder == nil || ![minutes isKindOfClass:[NSNumber class]]) {
        return;
    }
    NSString *path = [folder stringByAppendingPathComponent:@".autosave-minutes"];
    if (minutes.intValue <= 0) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        mac_log(@"autosave is now off");
    } else {
        [[NSString stringWithFormat:@"%d\n", minutes.intValue] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        mac_log(@"autosave is now every %d minutes", minutes.intValue);
    }
    [self refreshAutosaveMenu];
}

- (void)showAutosaveFolder:(id)sender {
    (void)sender;
    NSString *folder = autosave_folder();
    [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:folder isDirectory:YES]];
}

- (void)managePlugins:(id)sender {
    (void)sender;
    if (!ask_native_part(@"--plugins")) {
        NSBeep();
    }
}

- (void)saveReport:(id)sender {
    (void)sender;
    if (!ask_native_part(@"--report")) {
        NSBeep();
    }
}

- (void)showLogs:(id)sender {
    (void)sender;
    NSString *folder = folder_from("AUDITIONM_LOG_DIR");
    if (folder != nil) {
        [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:folder isDirectory:YES]];
    }
}

@end

/* ------------------------------------------------------------------------ */
/* The Mac file window for choosing files to open                             */
/* ------------------------------------------------------------------------ */

@interface AMOpenRequest : NSObject
@property(nonatomic) uint32_t token;
@property(nonatomic) uint32_t owner;
@property(nonatomic, copy) NSString *title;
@property(nonatomic, copy) NSString *folder;
@property(nonatomic) BOOL multiple;
@property(nonatomic) NSUInteger filterIndex; /* counted from 1 */
@property(nonatomic, strong) NSMutableArray<NSString *> *filterNames;
@property(nonatomic, strong) NSMutableArray<NSArray<NSString *> *> *filterTypes; /* file extensions; none = any file */
@property(nonatomic, strong) NSOpenPanel *panel;
@property(nonatomic, copy) NSString *forcedAnswer; /* tests only */
/* Set on the main thread, read on the Windows thread that asked; both hold open_lock. */
@property(nonatomic) uint32_t state;
@property(nonatomic, copy) NSString *answer;
@end

@implementation AMOpenRequest
@end

static pthread_mutex_t open_lock = PTHREAD_MUTEX_INITIALIZER;
static NSMutableDictionary<NSNumber *, AMOpenRequest *> *open_requests;
static uint32_t open_next_token;

@interface AMShim (OpenWindow)
- (void)showOpenWindow:(AMOpenRequest *)request;
@end

@implementation AMShim (OpenWindow)

- (void)applyOpenFilter:(AMOpenRequest *)request {
    NSArray<NSString *> *types = @[];
    if (request.filterIndex >= 1 && request.filterIndex <= request.filterTypes.count) {
        types = request.filterTypes[request.filterIndex - 1];
    }
/* Extensions say exactly what the Windows program asked for; the newer way wants registered types. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    request.panel.allowedFileTypes = types.count > 0 ? types : nil;
#pragma clang diagnostic pop
}

- (void)openFilterChanged:(NSPopUpButton *)sender {
    AMOpenRequest *request;
    pthread_mutex_lock(&open_lock);
    request = open_requests[@((uint32_t)sender.tag)];
    pthread_mutex_unlock(&open_lock);
    if (request != nil) {
        request.filterIndex = (NSUInteger)sender.indexOfSelectedItem + 1;
        [self applyOpenFilter:request];
    }
}

- (void)showOpenWindow:(AMOpenRequest *)request {
    NSOpenPanel *panel = [NSOpenPanel openPanel];
    panel.canChooseFiles = YES;
    panel.canChooseDirectories = NO;
    panel.allowsMultipleSelection = request.multiple;
    panel.resolvesAliases = YES;
    if (request.title.length > 0) {
        panel.message = request.title;
    }
    if (request.folder.length > 0) {
        panel.directoryURL = [NSURL fileURLWithPath:request.folder isDirectory:YES];
    }
    request.panel = panel;

    /* The program's list of file types, as a pop-up under the file list. */
    if (request.filterNames.count > 1) {
        NSTextField *label = [NSTextField labelWithString:@"File type:"];
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        for (NSString *name in request.filterNames) {
            /* Added through the menu: the button's own method drops an entry whose title repeats. */
            [popup.menu addItem:[[NSMenuItem alloc] initWithTitle:name action:NULL keyEquivalent:@""]];
        }
        [popup selectItemAtIndex:(NSInteger)request.filterIndex - 1];
        popup.tag = (NSInteger)request.token;
        popup.target = self;
        popup.action = @selector(openFilterChanged:);
        NSStackView *row = [NSStackView stackViewWithViews:@[ label, popup ]];
        row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        row.spacing = 8;
        row.edgeInsets = NSEdgeInsetsMake(10, 16, 10, 16);
        NSSize fit = row.fittingSize;
        row.frame = NSMakeRect(0, 0, MAX(fit.width, 360), MAX(fit.height, 44));
        panel.accessoryView = row;
        panel.accessoryViewDisclosed = YES;
    }
    [self applyOpenFilter:request];

    [NSApp activateIgnoringOtherApps:YES];
    [panel beginWithCompletionHandler:^(NSModalResponse response) {
      NSMutableArray<NSString *> *paths = [NSMutableArray array];
      if (response == NSModalResponseOK) {
          for (NSURL *url in panel.URLs) {
              if (url.path.length > 0) {
                  [paths addObject:url.path];
              }
          }
      }
      pthread_mutex_lock(&open_lock);
      if (request.forcedAnswer != nil) {
          request.answer = request.forcedAnswer;
          request.state = SHIM_OPEN_CHOSEN;
      } else if (paths.count > 0) {
          request.answer = [paths componentsJoinedByString:@"\n"];
          request.state = SHIM_OPEN_CHOSEN;
      } else {
          request.state = SHIM_OPEN_CANCELLED;
      }
      pthread_mutex_unlock(&open_lock);
      request.panel = nil;
      mac_log(@"file window closed: %@", paths.count > 0 || request.forcedAnswer != nil ? @"files chosen" : @"cancelled");
    }];
    mac_log(@"file window shown (%lu file types, %@)", (unsigned long)request.filterNames.count,
            request.multiple ? @"several files allowed" : @"one file");

    /* For the automated test: answer by itself after a moment, as if the files named in this file had been chosen. */
    const char *reply_file = getenv("AUDITIONM_TEST_OPEN_REPLY_FILE");
    NSString *forced = reply_file != NULL ? [NSString stringWithContentsOfFile:@(reply_file) encoding:NSUTF8StringEncoding error:NULL] : nil;
    forced = [forced stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (forced.length > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          mac_log(@"file window before the test answers: visible=%d key=%d size=%.0fx%.0f", panel.isVisible, panel.isKeyWindow,
                  panel.frame.size.width, panel.frame.size.height);
          request.forcedAnswer = forced;
          [panel cancel:nil];
        });
    }
}

@end

static NTSTATUS shim_open_begin(void *args) {
    struct shim_open_begin *begin = args;
    const char *text = (const char *)(uintptr_t)begin->text;

    begin->token = 0;
    if (text == NULL) {
        return STATUS_INVALID_PARAMETER;
    }
    @autoreleasepool {
        NSString *settings = [[NSString alloc] initWithBytes:text length:begin->length encoding:NSUTF8StringEncoding];
        AMOpenRequest *request = [[AMOpenRequest alloc] init];
        NSCharacterSet *wild = [NSCharacterSet characterSetWithCharactersInString:@"*?"];

        if (settings == nil) {
            return STATUS_INVALID_PARAMETER;
        }
        request.owner = begin->owner;
        request.filterIndex = 1;
        request.filterNames = [NSMutableArray array];
        request.filterTypes = [NSMutableArray array];
        for (NSString *line in [settings componentsSeparatedByString:@"\n"]) {
            NSArray<NSString *> *fields = [line componentsSeparatedByString:@"\t"];
            if (fields.count < 2) {
                continue;
            }
            NSString *key = fields[0];
            if ([key isEqualToString:@"title"]) {
                request.title = fields[1];
            } else if ([key isEqualToString:@"folder"]) {
                request.folder = fields[1];
            } else if ([key isEqualToString:@"multiple"]) {
                request.multiple = fields[1].intValue != 0;
            } else if ([key isEqualToString:@"index"]) {
                request.filterIndex = (NSUInteger)MAX(1, fields[1].integerValue);
            } else if ([key isEqualToString:@"filter"] && fields.count >= 3) {
                /* "*.wav;*.aif" -> wav, aif. Anything looser than a plain extension means any file. */
                NSMutableArray<NSString *> *types = [NSMutableArray array];
                BOOL any = NO;
                for (NSString *raw in [fields[2] componentsSeparatedByString:@";"]) {
                    NSString *pattern = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]].lowercaseString;
                    if (pattern.length == 0) {
                        continue;
                    }
                    NSString *extension = [pattern hasPrefix:@"*."] ? [pattern substringFromIndex:2] : nil;
                    if (extension.length == 0 || [extension rangeOfCharacterFromSet:wild].location != NSNotFound) {
                        any = YES;
                    } else {
                        [types addObject:extension];
                    }
                }
                [request.filterNames addObject:fields[1]];
                [request.filterTypes addObject:any ? @[] : types];
            }
        }
        if (request.filterIndex > request.filterTypes.count) {
            request.filterIndex = 1;
        }

        pthread_mutex_lock(&open_lock);
        if (open_requests == nil) {
            open_requests = [NSMutableDictionary dictionary];
        }
        request.token = ++open_next_token;
        open_requests[@(request.token)] = request;
        pthread_mutex_unlock(&open_lock);
        begin->token = request.token;

        dispatch_async(dispatch_get_main_queue(), ^{
          [[AMShim shared] showOpenWindow:request];
        });
    }
    return STATUS_SUCCESS;
}

static NTSTATUS shim_open_poll(void *args) {
    struct shim_open_poll *poll = args;
    char *buffer = (char *)(uintptr_t)poll->buffer;

    @autoreleasepool {
        pthread_mutex_lock(&open_lock);
        AMOpenRequest *request = open_requests[@(poll->token)];
        if (request == nil) {
            poll->state = SHIM_OPEN_CANCELLED;
            poll->length = 0;
        } else if (request.state == SHIM_OPEN_RUNNING) {
            poll->state = SHIM_OPEN_RUNNING;
        } else {
            const char *bytes = request.state == SHIM_OPEN_CHOSEN ? request.answer.UTF8String : NULL;
            size_t length = bytes ? strlen(bytes) : 0;
            if (length > poll->capacity || (length > 0 && buffer == NULL)) {
                poll->state = SHIM_OPEN_TOO_SMALL;
                poll->length = (uint32_t)length;
            } else {
                if (length > 0) {
                    memcpy(buffer, bytes, length);
                }
                poll->length = (uint32_t)length;
                poll->state = request.state;
                poll->filter_index = (uint32_t)request.filterIndex;
                [open_requests removeObjectForKey:@(poll->token)];
            }
        }
        pthread_mutex_unlock(&open_lock);
    }
    return STATUS_SUCCESS;
}

static NTSTATUS shim_open_cancel(void *args) {
    struct shim_open_cancel *cancel = args;
    uint32_t token = cancel->token;

    dispatch_async(dispatch_get_main_queue(), ^{
      AMOpenRequest *request;
      pthread_mutex_lock(&open_lock);
      request = open_requests[@(token)];
      pthread_mutex_unlock(&open_lock);
      [request.panel cancel:nil];
      /* Nobody will ask for the answer now; the panel's own completion keeps its reference. */
      pthread_mutex_lock(&open_lock);
      [open_requests removeObjectForKey:@(token)];
      pthread_mutex_unlock(&open_lock);
    });
    return STATUS_SUCCESS;
}

/* ------------------------------------------------------------------------ */
/* Right-click menus as Mac menus                                             */
/* ------------------------------------------------------------------------ */

@interface AMShim (Popup)
- (void)showPopup:(AMPopupRequest *)request;
@end

@implementation AMShim (Popup)

- (NSMenuItem *)itemTitled:(NSString *)title in:(NSMenu *)menu {
    for (NSMenuItem *item in menu.itemArray) {
        if (item.submenu != nil) {
            NSMenuItem *found = [self itemTitled:title in:item.submenu];
            if (found != nil) {
                return found;
            }
        } else if (!item.isSeparatorItem && [item.title isEqualToString:title]) {
            return item;
        }
    }
    return nil;
}

- (void)showPopup:(AMPopupRequest *)request {
    NSMutableArray<AMNode *> *nodes = [[self parse:request.text] mutableCopy];
    NSMenu *menu = [[NSMenu alloc] initWithTitle:@""];
    BOOL wasSyncing = self.syncing;

    menu.autoenablesItems = NO;
    menu.delegate = self; /* shows the items' shortcuts while it is open */
    self.popupRequest = request;
    self.syncing = YES;
    @try {
        [self syncMenu:menu withNodes:nodes insertAt:0];
    } @catch (NSException *exception) {
        mac_log(@"right-click menu could not be built: %@", exception.reason);
    }
    self.syncing = wasSyncing;

    /* Windows counts down from the top left of the main screen, the Mac up from its bottom left. */
    NSRect mainScreen = NSScreen.screens.firstObject.frame;
    NSSize size = menu.size;
    /* With Sharper Text, Wine counts the screen's pixels, of which a Retina screen has two per point. */
    const char *scaled = getenv("AUDITIONM_PIXELS_PER_POINT");
    CGFloat per = scaled != NULL && atof(scaled) >= 1.0 && atof(scaled) <= 4.0 ? (CGFloat)atof(scaled) : 1.0;
    NSPoint at = NSMakePoint(request.x / per, NSMaxY(mainScreen) - request.y / per);
    if (request.flags & SHIM_POPUP_RIGHT) {
        at.x -= size.width;
    } else if (request.flags & SHIM_POPUP_CENTER) {
        at.x -= size.width / 2;
    }
    if (request.flags & SHIM_POPUP_BOTTOM) {
        at.y += size.height;
    } else if (request.flags & SHIM_POPUP_VCENTER) {
        at.y += size.height / 2;
    }

    /* For the automated test: choose the item named in this file by itself after a moment. */
    const char *reply_file = getenv("AUDITIONM_TEST_POPUP_REPLY_FILE");
    NSString *wanted = reply_file != NULL ? [NSString stringWithContentsOfFile:@(reply_file) encoding:NSUTF8StringEncoding error:NULL] : nil;
    wanted = [wanted stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (wanted.length > 0) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          NSMenuItem *item = [self itemTitled:wanted in:menu];
          if (item != nil && item.enabled) {
              pthread_mutex_lock(&popup_lock);
              request.command = (uint32_t)item.tag;
              pthread_mutex_unlock(&popup_lock);
          }
          mac_log(@"right-click menu: the test chooses \"%@\" (%@)", wanted, item != nil ? @"found" : @"not in the menu");
          [menu cancelTrackingWithoutAnimation];
        });
    }

    mac_log(@"right-click menu shown (%lu items at the top level)", (unsigned long)menu.numberOfItems);
    [menu popUpMenuPositioningItem:nil atLocation:at inView:nil];

    /* The chosen item's action can arrive just after the call above returns, so finish one turn later. */
    dispatch_async(dispatch_get_main_queue(), ^{
      pthread_mutex_lock(&popup_lock);
      request.done = YES;
      pthread_mutex_unlock(&popup_lock);
      if (self.popupRequest == request) {
          self.popupRequest = nil;
      }
    });
}

@end

static NTSTATUS shim_popup_begin(void *args) {
    struct shim_popup_begin *begin = args;
    const char *text = (const char *)(uintptr_t)begin->text;

    begin->token = 0;
    if (text == NULL || begin->length == 0) {
        return STATUS_INVALID_PARAMETER;
    }
    @autoreleasepool {
        AMPopupRequest *request = [[AMPopupRequest alloc] init];
        request.text = [[NSString alloc] initWithBytes:text length:begin->length encoding:NSUTF8StringEncoding];
        if (request.text == nil) {
            return STATUS_INVALID_PARAMETER;
        }
        request.x = begin->x;
        request.y = begin->y;
        request.flags = begin->flags;
        pthread_mutex_lock(&popup_lock);
        request.token = ++popup_next_token;
        popup_current = request;
        pthread_mutex_unlock(&popup_lock);
        begin->token = request.token;

        /*
         * Through the run loop, not the main dispatch queue: showing a menu
         * does not return until the menu has gone, and the main dispatch
         * queue runs nothing else while one of its blocks is still running.
         * That would hold up everything else this file sends to the main
         * thread for as long as the menu is open.
         */
        CFRunLoopPerformBlock(CFRunLoopGetMain(), kCFRunLoopCommonModes, ^{
          [[AMShim shared] showPopup:request];
        });
        CFRunLoopWakeUp(CFRunLoopGetMain());
    }
    return STATUS_SUCCESS;
}

static NTSTATUS shim_popup_poll(void *args) {
    struct shim_popup_poll *poll = args;

    @autoreleasepool {
        pthread_mutex_lock(&popup_lock);
        AMPopupRequest *request = popup_current;
        if (request == nil || request.token != poll->token) {
            poll->done = 1;
            poll->command = 0;
        } else {
            poll->done = request.done ? 1 : 0;
            poll->command = request.command;
            if (request.done) {
                popup_current = nil;
            }
        }
        pthread_mutex_unlock(&popup_lock);
    }
    return STATUS_SUCCESS;
}

/* ------------------------------------------------------------------------ */
/* Entry points for the Windows half                                          */
/* ------------------------------------------------------------------------ */

static NTSTATUS shim_hello(void *args) {
    struct shim_hello *hello = args;
    BOOL tint = (hello->flags & SHIM_HELLO_NO_TINT) == 0;

    hello->reply_version = SHIM_PROTOCOL_VERSION;
    dispatch_async(dispatch_get_main_queue(), ^{
      AMShim *shim = [AMShim shared];
      shim.tintTitleBars = tint;
      shim.ownIcon = getenv("AUDITIONM_OWN_ICON") != NULL;
      [shim start];
    });
    return STATUS_SUCCESS;
}

static NTSTATUS shim_set_menu(void *args) {
    struct shim_set_menu *menu = args;
    const char *text = (const char *)(uintptr_t)menu->text;
    char *copy = NULL;

    if (menu->flags & SHIM_MENU_UNCHANGED) {
        /* The menus are as they were: only let whoever waits for this answer go on. */
        pthread_mutex_lock(&menu_lock);
        if (menu->reply_to != 0 && (int32_t)(menu->reply_to - answered_serial) > 0) {
            answered_serial = menu->reply_to;
        }
        pthread_cond_broadcast(&menu_cond);
        pthread_mutex_unlock(&menu_lock);
        return STATUS_SUCCESS;
    }
    if (menu->length > 0) {
        if (text == NULL || (copy = malloc(menu->length)) == NULL) {
            return STATUS_INVALID_PARAMETER;
        }
        memcpy(copy, text, menu->length);
    }
    pthread_mutex_lock(&menu_lock);
    free(pending_text);
    pending_text = copy;
    pending_length = menu->length;
    pending_sequence++;
    if (menu->reply_to != 0 && (int32_t)(menu->reply_to - answered_serial) > 0) {
        answered_serial = menu->reply_to;
    }
    pthread_cond_broadcast(&menu_cond);
    pthread_mutex_unlock(&menu_lock);

    dispatch_async(dispatch_get_main_queue(), ^{
      [[AMShim shared] applyPending];
    });
    return STATUS_SUCCESS;
}

static NTSTATUS shim_wait_event(void *args) {
    struct shim_wait_event *wait = args;
    struct timespec deadline;
    NTSTATUS status = STATUS_TIMEOUT;

    wait->type = SHIM_EVENT_NONE;
    deadline_after(&deadline, wait->timeout_ms);
    pthread_mutex_lock(&event_lock);
    while (event_count == 0) {
        if (pthread_cond_timedwait(&event_cond, &event_lock, &deadline) == ETIMEDOUT) {
            break;
        }
    }
    if (event_count > 0) {
        struct queued_event *event = &event_queue[event_head];
        wait->type = event->type;
        wait->a = event->a;
        wait->b = event->b;
        wait->serial = event->serial;
        event_head = (event_head + 1) % (sizeof(event_queue) / sizeof(event_queue[0]));
        event_count--;
        status = STATUS_SUCCESS;
    }
    pthread_mutex_unlock(&event_lock);
    return status;
}

/* The Windows half says where autosave stands and hears what is set. On its own thread, not the main one. */
static NTSTATUS shim_autosave(void *args) {
    struct shim_autosave *call = args;

    pthread_mutex_lock(&autosave_lock);
    BOOL news = autosave_state != call->state || (autosave_age == UINT32_MAX) != (call->last_age == UINT32_MAX) ||
                (call->last_age != UINT32_MAX && call->last_age < autosave_age);
    autosave_state = call->state;
    autosave_age = call->last_age;
    autosave_told = time(NULL);
    pthread_mutex_unlock(&autosave_lock);
    if (news) {
        /* So the line in the menu is right the moment the menu is looked at. */
        dispatch_async(dispatch_get_main_queue(), ^{
          [[AMShim shared] refreshAutosaveMenu];
        });
    }

    call->minutes = 0;
    call->keep = 10;
    call->length = 0;
    @autoreleasepool {
        int keep = setting_named(@".autosave-keep").intValue;
        call->minutes = autosave_minutes();
        if (keep >= 1 && keep <= 500) {
            call->keep = (uint32_t)keep;
        }
        if (call->minutes > 0) {
            /* Made here, so the folder is there before the first copy and comes back if somebody removes it. */
            NSString *folder = autosave_folder();
            char *room = (char *)(uintptr_t)call->folder;
            const char *path = folder.fileSystemRepresentation;
            BOOL made = [[NSFileManager defaultManager] createDirectoryAtPath:folder withIntermediateDirectories:YES attributes:nil error:NULL];
            if (made && room != NULL && path != NULL && strlen(path) < call->capacity) {
                memcpy(room, path, strlen(path));
                call->length = (uint32_t)strlen(path);
            }
        }
    }
    return STATUS_SUCCESS;
}

static NTSTATUS shim_set_window_color(void *args) {
    struct shim_window_color *colour = args;
    uint32_t hwnd = colour->hwnd, rgb = colour->rgb;

    dispatch_async(dispatch_get_main_queue(), ^{
      [[AMShim shared] setColor:rgb forWindow:hwnd];
    });
    return STATUS_SUCCESS;
}

/*
 * Wine looks these two tables up by name. The first serves 64-bit Windows
 * programs, the second 32-bit ones, which is what Audition is. Every
 * structure has the same layout for both, so the entries are the same.
 */
__attribute__((visibility("default"))) const unixlib_entry_t __wine_unix_call_funcs[] = {
    shim_hello,
    shim_set_menu,
    shim_wait_event,
    shim_set_window_color,
    shim_open_begin,
    shim_open_poll,
    shim_open_cancel,
    shim_popup_begin,
    shim_popup_poll,
    shim_autosave,
};

__attribute__((visibility("default"))) const unixlib_entry_t __wine_unix_call_wow64_funcs[] = {
    shim_hello,
    shim_set_menu,
    shim_wait_event,
    shim_set_window_color,
    shim_open_begin,
    shim_open_poll,
    shim_open_cancel,
    shim_popup_begin,
    shim_popup_poll,
    shim_autosave,
};
