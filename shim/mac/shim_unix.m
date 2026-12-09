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
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/time.h>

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
@property(nonatomic, strong) NSImage *appIcon;
@property(nonatomic) BOOL iconMissing;
@property(nonatomic, strong) NSHashTable<NSMenu *> *openMenus;
+ (AMShim *)shared;
- (void)start;
- (void)applyPending;
- (void)setColor:(uint32_t)rgb forWindow:(uint32_t)hwnd;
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
}

- (void)tick:(NSTimer *)timer {
    (void)timer;
    [self applyPending];
    [self applyTints];
    [self applyIcon];
}

/*
 * The Mac driver gives the running program the icon stored in the Windows
 * program file. Show the app's own icon in the Dock and the app switcher
 * instead, and put it back whenever the driver sets its own again.
 */
- (void)applyIcon {
    if (self.appIcon == nil) {
        const char *path = getenv("AUDITIONM_ICON");
        if (path == NULL || self.iconMissing) {
            return;
        }
        self.appIcon = [[NSImage alloc] initWithContentsOfFile:@(path)];
        if (self.appIcon == nil) {
            self.iconMissing = YES;
            mac_log(@"the app icon could not be read");
            return;
        }
    }
    if ([NSApp activationPolicy] == NSApplicationActivationPolicyRegular && NSApp.applicationIconImage != self.appIcon) {
        NSApp.applicationIconImage = self.appIcon;
    }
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
        [levels[(NSUInteger)depth] addObject:node];
        /* What follows one level deeper belongs to this item. */
        [levels removeObjectsInRange:NSMakeRange((NSUInteger)depth + 1, levels.count - (NSUInteger)depth - 1)];
        [levels addObject:node.children];
    }
    return top;
}

/* ---- plugins sorted by maker --------------------------------------------- */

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
        if (fields.count >= 2 && fields[0].length > 0 && fields[1].length > 0 && makers[fields[0]] == nil) {
            makers[fields[0]] = fields[1];
        }
    }
    self.pluginMakers = makers;
    self.pluginMakersStamp = info.st_mtime;
    mac_log(@"plugin makers known for %lu names", (unsigned long)makers.count);
}

/*
 * A program of 2004 lists every plugin in one long menu. Where a menu holds
 * many of the Mac's plugins, they are shown as one submenu per maker instead,
 * in the place of the first of them. Each item still sends its own command.
 */
- (void)groupPluginsIn:(NSMutableArray<AMNode *> *)items under:(NSString *)title {
    for (AMNode *node in [items copy]) {
        if (node.children.count > 0) {
            [self groupPluginsIn:node.children under:node.title];
        }
    }
    if (self.pluginMakers.count == 0) {
        return;
    }

    NSMutableDictionary<NSString *, NSMutableArray<AMNode *> *> *byMaker = [NSMutableDictionary dictionary];
    NSMutableArray<AMNode *> *result = [NSMutableArray array];
    NSUInteger found = 0, place = NSNotFound;

    for (AMNode *node in items) {
        BOOL plain = (node.flags & (SHIM_ITEM_SEPARATOR | SHIM_ITEM_SUBMENU)) == 0;
        NSString *maker = plain ? self.pluginMakers[node.title] : nil;
        if (maker == nil) {
            [result addObject:node];
            continue;
        }
        if (place == NSNotFound) {
            place = result.count;
        }
        if (byMaker[maker] == nil) {
            byMaker[maker] = [NSMutableArray array];
        }
        [byMaker[maker] addObject:node];
        found++;
    }
    if (found < GROUP_AT_LEAST) {
        return;
    }

    NSArray<NSString *> *names = [byMaker.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    NSUInteger at = place;
    for (NSString *name in names) {
        AMNode *group = [[AMNode alloc] init];
        group.flags = SHIM_ITEM_SUBMENU;
        group.title = name;
        group.shortcut = @"";
        group.children = byMaker[name];
        [result insertObject:group atIndex:at++];
    }
    [items setArray:result];

    NSString *summary = [NSString stringWithFormat:@"%@: %lu plugins sorted into %lu makers", title, (unsigned long)found, (unsigned long)names.count];
    if (![summary isEqualToString:self.lastGrouping]) {
        self.lastGrouping = summary;
        mac_log(@"%@", summary);
    }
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
        objc_setAssociatedObject(appMenu, &kExtrasKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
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

    pthread_mutex_lock(&menu_lock);
    sequence = pending_sequence;
    if (sequence != applied_sequence && pending_text != NULL) {
        text = [[NSString alloc] initWithBytes:pending_text length:pending_length encoding:NSUTF8StringEncoding];
    }
    pthread_mutex_unlock(&menu_lock);
    if (sequence == applied_sequence) {
        return;
    }

    NSMutableArray<AMNode *> *nodes = text != nil ? [[self parse:text] mutableCopy] : [NSMutableArray array];
    [self loadPluginMakers];
    [self groupPluginsIn:nodes under:@"menu bar"];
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
    mac_log(@"menu bar shows %lu menus", (unsigned long)nodes.count);
}

/* ---- menu callbacks ------------------------------------------------------ */

- (void)chosen:(NSMenuItem *)sender {
    post_event(SHIM_EVENT_COMMAND, (uint32_t)sender.tag, 0, 0);
}

- (void)quit:(id)sender {
    if (self.hasProgramMenu) {
        post_event(SHIM_EVENT_QUIT, 0, 0, 0);
    } else {
        [NSApp terminate:sender];
    }
}

- (void)showAbout:(id)sender {
    (void)sender;
    NSString *name = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleName"] ?: @"AuditionM";
    const char *version = getenv("AUDITIONM_VERSION");
    NSString *credits = @"Runs your own copy of Adobe Audition 1.5 on a Mac.\n"
                        @"Not affiliated with Adobe. Contains no Adobe software.\n\n"
                        @"Windows compatibility by the Wine project (LGPL).";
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

    if (self.syncing || handle == nil || handle.unsignedIntValue == 0) {
        return; /* a maker's submenu is ours, not the program's: its parent was brought up to date */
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
/* Entry points for the Windows half                                          */
/* ------------------------------------------------------------------------ */

static NTSTATUS shim_hello(void *args) {
    struct shim_hello *hello = args;
    BOOL tint = (hello->flags & SHIM_HELLO_NO_TINT) == 0;

    hello->reply_version = SHIM_PROTOCOL_VERSION;
    dispatch_async(dispatch_get_main_queue(), ^{
      AMShim *shim = [AMShim shared];
      shim.tintTitleBars = tint;
      [shim start];
    });
    return STATUS_SUCCESS;
}

static NTSTATUS shim_set_menu(void *args) {
    struct shim_set_menu *menu = args;
    const char *text = (const char *)(uintptr_t)menu->text;
    char *copy = NULL;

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
};

__attribute__((visibility("default"))) const unixlib_entry_t __wine_unix_call_wow64_funcs[] = {
    shim_hello,
    shim_set_menu,
    shim_wait_event,
    shim_set_window_color,
};
