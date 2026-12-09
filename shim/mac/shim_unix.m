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
@property(nonatomic) NSUInteger shownMenus;
@property(nonatomic, strong) NSHashTable<NSMenu *> *openMenus;
@property(nonatomic, strong) AMPopupRequest *popupRequest; /* the right-click menu on screen, if any */
@property(nonatomic) uint32_t settingsCommand; /* the program's own Settings command, 0 if it has none */
@property(nonatomic, strong) NSMenuItem *settingsItem;
@property(nonatomic, strong) NSMenuItem *settingsSeparator;
+ (AMShim *)shared;
- (void)start;
- (void)applyPending;
- (NSArray<AMNode *> *)parse:(NSString *)text;
- (void)syncMenu:(NSMenu *)menu withNodes:(NSArray<AMNode *> *)nodes insertAt:(NSInteger)start;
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
 * program file, and may do so again later. Whenever the icon showing is the
 * driver's, take it away, so the Dock and the app switcher show the app's
 * own icon, which follows light and dark mode.
 */
- (void)applyIcon {
    if (!self.ownIcon || [NSApp activationPolicy] != NSApplicationActivationPolicyRegular) {
        return;
    }
    Class<AMWineController> driver = NSClassFromString(@"WineApplicationController");
    id<AMWineController> controller = [(id)driver respondsToSelector:@selector(sharedController)] ? [driver sharedController] : nil;
    NSImage *driverIcon = [(id)controller respondsToSelector:@selector(applicationIcon)] ? [controller applicationIcon] : nil;

    if (!self.iconTaken || (driverIcon != nil && NSApp.applicationIconImage == driverIcon)) {
        NSApp.applicationIconImage = nil; /* nil means: the icon the app bundle declares */
        self.iconTaken = YES;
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
        objc_setAssociatedObject(appMenu, &kExtrasKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    self.settingsItem.hidden = (self.settingsCommand == 0);
    self.settingsSeparator.hidden = (self.settingsCommand == 0);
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

    if (self.syncing || self.popupRequest != nil || handle == nil || handle.unsignedIntValue == 0) {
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
    NSPoint at = NSMakePoint(request.x, NSMaxY(mainScreen) - request.y);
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
    shim_open_begin,
    shim_open_poll,
    shim_open_cancel,
    shim_popup_begin,
    shim_popup_poll,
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
};
