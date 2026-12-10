/*
 * A normal start of the app.
 *
 * Starts the launcher, shows what it asks for, and stays alive as the parent
 * of Audition. Once Audition's own window is on screen this part has no
 * windows and no Dock presence; it comes back for the "closed unexpectedly"
 * question when Audition has gone.
 *
 * What the launcher can say (one line each, fields separated by tabs):
 *   splash                          show the launch splash
 *   launching                       Audition is being started now
 *   setup                           ask for the user's copy; answer: its path, or nothing
 *   setup-error  text               that copy was no good; show the form again with this
 *   phase  prepare|install|plugins  which setup step is running
 *   progress  text                  something slow has started
 *   progress-count  done  total     how far it is
 *   progress-stop                   it has finished
 *   alert  text                     answer: ok
 *   ask  text  button  button [button]      answer: the button clicked
 *   makers  total  file             answer: the chosen lines, or cancelled
 *   maintenance  item...            answer: the chosen item, or cancel
 *   mic                             answer: "<permission> <present|none>"
 *
 * And one line that comes from the part of this app inside Audition, for its
 * entries in the AuditionM menu:
 *   launcher  --plugins|--report    run that launcher command beside the running Audition
 */
#import "AM.h"

#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <unistd.h>

static NSString *const kSessionBundle = @"local.audition15.mac.session";
static NSString *const kStarting = @"Starting Audition";

/* The process that started this one, or 0. */
static pid_t AMParentOf(pid_t pid) {
    struct kinfo_proc info;
    size_t size = sizeof(info);
    int name[4] = {CTL_KERN, KERN_PROC, KERN_PROC_PID, pid};
    memset(&info, 0, sizeof(info));
    if (sysctl(name, 4, &info, &size, NULL, 0) != 0 || size == 0) {
        return 0;
    }
    return info.kp_eproc.e_ppid;
}

/* Was this process started, directly or through others, by that one? */
static BOOL AMDescendsFrom(pid_t pid, pid_t ancestor) {
    if (ancestor <= 0) {
        return NO;
    }
    for (int depth = 0; depth < 16 && pid > 1; depth++) {
        if (pid == ancestor) {
            return YES;
        }
        pid = AMParentOf(pid);
    }
    return NO;
}

@implementation AMApp {
    NSArray<NSString *> *_arguments;
    NSString *_launcher;
    NSMutableArray<NSString *> *_openFiles;
    AMPipes *_pipes;
    AMSetupController *_setup;
    AMSplashController *_splash;
    NSString *_earlyPackage;
    NSTimer *_watch;
    NSDate *_watchStart;
    pid_t _child;
    pid_t _sessionPid;
    int _result;
    BOOL _started;
    BOOL _setupAsked;
    BOOL _launched;
    BOOL _afterExit;
    BOOL _quitting;
    BOOL _sideCommand;
    pid_t _sidePid; /* the launcher running a side command, 0 if none */
    BOOL _testMode;
    BOOL _testPackageUsed;
}

- (instancetype)initWithArguments:(NSArray<NSString *> *)arguments launcher:(NSString *)launcher {
    if ((self = [super init])) {
        _arguments = [arguments copy];
        _launcher = [launcher copy];
        _openFiles = [NSMutableArray array];
        const char *test = getenv("AUDITIONM_UI_TEST");
        _testMode = (test != NULL && strcmp(test, "1") == 0);
    }
    return self;
}

#pragma mark App life

- (void)applicationWillFinishLaunching:(NSNotification *)notification {
    (void)notification;
    [self buildMenu];
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    NSUInteger demo = [_arguments indexOfObject:@"--ui-demo"];
    if (demo != NSNotFound) {
        NSString *mode = (demo + 1 < _arguments.count) ? _arguments[demo + 1] : @"setup";
        if (![AMDemo runMode:mode arguments:_arguments]) {
            fprintf(stderr, "Audition15: unknown --ui-demo mode\n");
            exit(2);
        }
        return;
    }
    if (_testMode) {
        const char *delay = getenv("AUDITIONM_UI_AUTO_ANSWER");
        if (delay != NULL) {
            [AMDialog setAutoAnswerDelay:atof(delay)];
        }
    }
    /* Files opened from Finder arrive just after launch; give them a moment. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      [self startSession];
    });
}

- (BOOL)applicationSupportsSecureRestorableState:(NSApplication *)application {
    (void)application;
    return YES;
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)application {
    (void)application;
    return NO;
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    (void)application;
    if (!_started) {
        for (NSURL *url in urls) {
            if (url.isFileURL && url.path != nil) {
                [_openFiles addObject:url.path];
            }
        }
        return;
    }
    /*
     * Audition is starting or already running: leave the files for the part of
     * this app that runs inside it. "launcher.sh --open" writes the request;
     * it is picked up as soon as Audition's main window is free, and one made
     * while the splash is still up waits for that window.
     */
    NSMutableArray<NSString *> *arguments = [NSMutableArray arrayWithObject:@"--open"];
    for (NSURL *url in urls) {
        if (url.isFileURL && url.path != nil) {
            [arguments addObject:url.path];
        }
    }
    if (arguments.count > 1) {
        NSString *launcher = _launcher;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
          pid_t pid = AMSpawnLauncher(launcher, arguments, NO);
          int status = (pid > 0) ? AMWaitFor(pid) : 1;
          if (status != 0) {
              /* How many, never which: names stay out of the log. */
              fprintf(stderr, "AuditionM: %lu file(s) opened from Finder could not be passed on (%d)\n",
                      (unsigned long)(arguments.count - 1), status);
          }
        });
    }
    [self bringSessionForward];
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)application hasVisibleWindows:(BOOL)flag {
    (void)application;
    (void)flag;
    if ([AMPresence anyWindow]) {
        return YES;
    }
    [self bringSessionForward];
    return NO;
}

- (NSApplicationTerminateReply)applicationShouldTerminate:(NSApplication *)application {
    (void)application;
    if (_child <= 0) {
        return NSTerminateNow;
    }
    if (!_launched || _afterExit) {
        /* Still setting up, or asking about a report: stop that, then leave. */
        _quitting = YES;
        kill(_child, SIGTERM);
        return NSTerminateCancel;
    }
    /* Audition is running and decides for itself. Leave when it has gone; give up waiting after a while. */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)20 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      [NSApp replyToApplicationShouldTerminate:NO];
    });
    return NSTerminateLater;
}

- (void)buildMenu {
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@""];

    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"" action:NULL keyEquivalent:@""];
    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"AuditionM"];
    [appMenu addItemWithTitle:@"About AuditionM" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Hide AuditionM" action:@selector(hide:) keyEquivalent:@"h"];
    NSMenuItem *others = [appMenu addItemWithTitle:@"Hide Others"
                                            action:@selector(hideOtherApplications:)
                                     keyEquivalent:@"h"];
    others.keyEquivalentModifierMask = NSEventModifierFlagCommand | NSEventModifierFlagOption;
    [appMenu addItemWithTitle:@"Show All" action:@selector(unhideAllApplications:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit AuditionM" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    [bar addItem:appItem];

    /* So that Command-V and friends work in text fields. */
    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"Edit" action:NULL keyEquivalent:@""];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"Edit"];
    [editMenu addItemWithTitle:@"Undo" action:@selector(undo:) keyEquivalent:@"z"];
    [editMenu addItemWithTitle:@"Redo" action:@selector(redo:) keyEquivalent:@"Z"];
    [editMenu addItem:[NSMenuItem separatorItem]];
    [editMenu addItemWithTitle:@"Cut" action:@selector(cut:) keyEquivalent:@"x"];
    [editMenu addItemWithTitle:@"Copy" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"Paste" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"Select All" action:@selector(selectAll:) keyEquivalent:@"a"];
    editItem.submenu = editMenu;
    [bar addItem:editItem];

    NSMenuItem *windowItem = [[NSMenuItem alloc] initWithTitle:@"Window" action:NULL keyEquivalent:@""];
    NSMenu *windowMenu = [[NSMenu alloc] initWithTitle:@"Window"];
    [windowMenu addItemWithTitle:@"Minimize" action:@selector(performMiniaturize:) keyEquivalent:@"m"];
    [windowMenu addItemWithTitle:@"Close" action:@selector(performClose:) keyEquivalent:@"w"];
    windowItem.submenu = windowMenu;
    [bar addItem:windowItem];

    [NSApp setMainMenu:bar];
    [NSApp setWindowsMenu:windowMenu];
}

#pragma mark The launcher

- (void)startSession {
    _started = YES;
    _pipes = [[AMPipes alloc] init];
    __weak typeof(self) weakSelf = self;
    BOOL listening = [_pipes startWithHandler:^(NSArray<NSString *> *fields) {
      [weakSelf handle:fields];
    }];
    if (listening) {
        char pid[32];
        snprintf(pid, sizeof(pid), "%d", (int)getpid());
        setenv("AUDITIONM_UI_DIR", _pipes.directory.fileSystemRepresentation, 1);
        setenv("AUDITIONM_UI_PID", pid, 1);
    } else {
        /* No way to be asked later, so ask for the microphone now, as older versions did. */
        _pipes = nil;
    }
    BOOL option = ([NSEvent modifierFlags] & NSEventModifierFlagOption) != 0;
    setenv("AUDITIONM_OPTION_HELD", option ? "1" : "0", 1);
    setenv("AUDITION15_MIC_STATUS", AMMicrophoneStatus(!listening).UTF8String, 1);
    setenv("AUDITION15_INPUT_DEVICE", AMHasInputDevice() ? "present" : "none", 1);

    NSMutableArray<NSString *> *arguments = [_arguments mutableCopy];
    [arguments addObjectsFromArray:_openFiles];
    _child = AMSpawnLauncher(_launcher, arguments, YES);
    if (_child <= 0) {
        exit(1);
    }
    [self waitForChild:_child];
}

- (void)waitForChild:(pid_t)pid {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      int status = AMWaitFor(pid);
      dispatch_async(dispatch_get_main_queue(), ^{
        [self childExited:status];
      });
    });
}

- (void)childExited:(int)status {
    _child = 0;
    if (_afterExit) {
        [self leaveWithStatus:_result];
        return;
    }
    if (_quitting) {
        /* The user quit this app during setup; that is not Audition failing. */
        [self leaveWithStatus:0];
        return;
    }
    _result = status;
    [_watch invalidate];
    _watch = nil;
    /* A side command (Plugins..., a report) still waiting on a question that was just thrown away must not stay. */
    if (_sidePid > 0) {
        kill(_sidePid, SIGTERM);
        _sidePid = 0;
    }
    [_pipes forgetReplies];
    [AMDialog dismissAll];
    [AMProgressPanel hide];
    [_splash close];
    _splash = nil;
    [_setup close];
    _setup = nil;

    /* Let the launcher look at how Audition ended and offer a problem report. */
    _afterExit = YES;
    NSString *code = [NSString stringWithFormat:@"%d", status];
    _child = AMSpawnLauncher(_launcher, @[@"--after-exit", code], YES);
    if (_child <= 0) {
        [self leaveWithStatus:_result];
        return;
    }
    [self waitForChild:_child];
}

- (void)leaveWithStatus:(int)status {
    [_pipes remove];
    exit(status);
}

#pragma mark Requests

- (void)handle:(NSArray<NSString *> *)fields {
    NSString *verb = fields.firstObject;
    if (verb == nil) {
        return;
    }
    NSString *first = (fields.count > 1) ? fields[1] : @"";
    NSString *second = (fields.count > 2) ? fields[2] : @"";
    AMPipes *pipes = _pipes;

    if ([verb isEqualToString:@"splash"]) {
        [self showSplash];
    } else if ([verb isEqualToString:@"launching"]) {
        _launched = YES;
        [self showSplash];
        [self watchForSession];
    } else if ([verb isEqualToString:@"setup"]) {
        [self askForPackage];
    } else if ([verb isEqualToString:@"setup-error"]) {
        [[self setupWindow] showFormWithError:first];
    } else if ([verb isEqualToString:@"phase"]) {
        AMSetupController *setup = [self setupWindow];
        [setup showPhase:first];
        [setup show];
    } else if ([verb isEqualToString:@"progress"]) {
        [self showWorking:first];
    } else if ([verb isEqualToString:@"progress-count"]) {
        [self showDone:first.integerValue ofTotal:second.integerValue];
    } else if ([verb isEqualToString:@"progress-stop"]) {
        [AMProgressPanel hide];
        [_splash setStatus:kStarting];
        [_splash setDone:0 ofTotal:0];
    } else if ([verb isEqualToString:@"alert"]) {
        [AMDialog showMessage:first
                      buttons:@[@"OK"]
                   completion:^(NSString *clicked) {
                     (void)clicked;
                     [pipes reply:@"ok"];
                   }];
    } else if ([verb isEqualToString:@"ask"]) {
        NSArray<NSString *> *buttons = (fields.count > 2) ? [fields subarrayWithRange:NSMakeRange(2, fields.count - 2)] : @[@"OK"];
        [AMDialog showMessage:first
                      buttons:buttons
                   completion:^(NSString *clicked) {
                     [pipes reply:clicked];
                   }];
    } else if ([verb isEqualToString:@"makers"]) {
        [AMDialog chooseMakersFromFile:second
                            completion:^(NSString *reply) {
                              [pipes reply:reply];
                            }];
    } else if ([verb isEqualToString:@"maintenance"]) {
        NSArray<NSString *> *items = [fields subarrayWithRange:NSMakeRange(1, fields.count - 1)];
        [AMDialog showMaintenance:items
                       completion:^(NSString *reply) {
                         [pipes reply:reply];
                       }];
    } else if ([verb isEqualToString:@"mic"]) {
        [self answerMicrophone];
    } else if ([verb isEqualToString:@"launcher"]) {
        [self runSideCommand:first];
    }
}

/*
 * The part of this app that runs inside Audition asks for one of the
 * launcher's commands, for its entries in the AuditionM menu. Only the ones
 * named here, and one at a time. The launcher shows what it needs through the
 * same pipes as always.
 */
- (void)runSideCommand:(NSString *)command {
    if (_sideCommand || !([command isEqualToString:@"--plugins"] || [command isEqualToString:@"--report"])) {
        return;
    }
    pid_t pid = AMSpawnLauncher(_launcher, @[command], NO);
    if (pid <= 0) {
        return;
    }
    _sideCommand = YES;
    _sidePid = pid;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      AMWaitFor(pid);
      dispatch_async(dispatch_get_main_queue(), ^{
        self->_sideCommand = NO;
        if (self->_sidePid == pid) {
            self->_sidePid = 0;
        }
        /* A launcher that ended without saying so must not leave its progress up. */
        [AMProgressPanel hide];
        if (!self->_afterExit) {
            /* Whatever it showed is gone; Audition has the screen again. */
            [self bringSessionForward];
        }
      });
    });
}

- (void)answerMicrophone {
    AMPipes *pipes = _pipes;
    BOOL ask = !(_testMode && getenv("AUDITIONM_SKIP_MIC") != NULL);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      NSString *permission = AMMicrophoneStatus(ask);
      NSString *input = AMHasInputDevice() ? @"present" : @"none";
      [pipes reply:[NSString stringWithFormat:@"%@ %@", permission, input]];
    });
}

#pragma mark Setup

- (AMSetupController *)setupWindow {
    if (_setup != nil) {
        return _setup;
    }
    AMSetupController *setup = [[AMSetupController alloc] init];
    __weak typeof(self) weakSelf = self;
    setup.checker = ^(NSString *path, void (^done)(NSInteger)) {
      [weakSelf checkPackage:path completion:done];
    };
    setup.onStart = ^(NSString *path) {
      [weakSelf packageChosen:path];
    };
    setup.onCancel = ^{
      [weakSelf packageChosen:@""];
    };
    _setup = setup;
    return setup;
}

/* The launcher wants the user's copy. Start may already have been pressed. */
- (void)askForPackage {
    if (_earlyPackage != nil) {
        NSString *path = _earlyPackage;
        _earlyPackage = nil;
        [_pipes reply:path];
        return;
    }
    _setupAsked = YES;
    AMSetupController *setup = [self setupWindow];
    [setup showFormWithError:nil];

    if (_testMode && !_testPackageUsed) {
        const char *package = getenv("AUDITIONM_UI_TEST_PACKAGE");
        if (package != NULL && package[0] != '\0') {
            _testPackageUsed = YES;
            NSString *path = [NSString stringWithUTF8String:package];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
              [setup choosePath:path];
            });
            for (int attempt = 0; attempt < 12; attempt++) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((6.0 + attempt) * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                                 if (!setup.showingProgress) {
                                     [setup pressStart];
                                 }
                               });
            }
        }
    }
}

- (void)packageChosen:(NSString *)path {
    if (!_setupAsked) {
        /* Pressed before the launcher asked again; keep it for when it does. */
        if (path.length > 0) {
            _earlyPackage = [path copy];
        }
        return;
    }
    _setupAsked = NO;
    [_pipes reply:path];
    if (path.length == 0) {
        _setup = nil;
    }
}

- (void)checkPackage:(NSString *)path completion:(void (^)(NSInteger))completion {
    NSString *launcher = _launcher;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
      pid_t pid = AMSpawnLauncher(launcher, @[@"--check-package", path], NO);
      NSInteger code = (pid > 0) ? AMWaitFor(pid) : 2;
      dispatch_async(dispatch_get_main_queue(), ^{
        completion(code);
      });
    });
}

#pragma mark Splash and progress

- (void)showSplash {
    if (_splash == nil) {
        _splash = [[AMSplashController alloc] init];
    }
    [_splash show];
    if (_setup != nil) {
        AMSetupController *setup = _setup;
        _setup = nil;
        [setup close];
    }
}

/* A few words for the splash's one line of status. */
- (NSString *)shortStatus:(NSString *)message {
    if ([message hasPrefix:@"Looking at"]) {
        return @"Checking new plugins";
    }
    if ([message hasPrefix:@"Installing Rosetta"]) {
        return @"Installing Rosetta";
    }
    if ([message hasPrefix:@"Setting up"]) {
        return @"Getting ready";
    }
    NSString *line = [message componentsSeparatedByString:@"\n"].firstObject ?: @"";
    if (line.length > 26) {
        line = [[line substringToIndex:25] stringByAppendingString:@"…"];
    }
    return line;
}

- (void)showWorking:(NSString *)message {
    if (_setup != nil && _setup.showingProgress) {
        return; /* the steps already say what is happening */
    }
    if (_splash != nil && _splash.showing) {
        [_splash setStatus:[self shortStatus:message]];
        return;
    }
    [AMProgressPanel showMessage:message];
}

- (void)showDone:(NSInteger)done ofTotal:(NSInteger)total {
    if (_setup != nil && _setup.showingProgress) {
        [_setup setDone:done ofTotal:total];
    } else if (_splash != nil && _splash.showing) {
        [_splash setDone:done ofTotal:total];
        if (total > 0) {
            [_splash setStatus:[NSString stringWithFormat:@"Plugins: %ld of %ld", (long)MIN(done, total), (long)total]];
        }
    } else {
        [AMProgressPanel setDone:done ofTotal:total];
    }
}

#pragma mark Handing over to Audition

/*
 * The process that owns a normal window on screen and is Audition: one called
 * AuditionM other than this one, or any program the launcher started.
 */
- (pid_t)sessionWindowOwner {
    CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements,
                                                 kCGNullWindowID);
    if (list == NULL) {
        return 0;
    }
    pid_t found = 0;
    pid_t me = getpid();
    for (NSDictionary *info in (__bridge NSArray *)list) {
        pid_t owner = (pid_t)[info[(__bridge NSString *)kCGWindowOwnerPID] intValue];
        if (owner == me || [info[(__bridge NSString *)kCGWindowLayer] intValue] != 0) {
            continue;
        }
        NSString *name = info[(__bridge NSString *)kCGWindowOwnerName];
        if ([name isEqualToString:@"aubridge-host"]) {
            continue; /* the plugin helper's windows are not Audition's */
        }
        if (![name isEqualToString:@"AuditionM"] && !AMDescendsFrom(owner, _child)) {
            continue;
        }
        CGRect bounds = CGRectZero;
        NSDictionary *box = info[(__bridge NSString *)kCGWindowBounds];
        if (box == nil || !CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)box, &bounds)) {
            continue;
        }
        if (bounds.size.width < 200.0 || bounds.size.height < 120.0) {
            continue;
        }
        found = owner;
        break;
    }
    CFRelease(list);
    return found;
}

- (void)watchForSession {
    if (_watch != nil) {
        return;
    }
    _watchStart = [NSDate date];
    __weak typeof(self) weakSelf = self;
    _watch = [NSTimer timerWithTimeInterval:0.25
                                    repeats:YES
                                      block:^(NSTimer *timer) {
                                        (void)timer;
                                        [weakSelf lookForSession];
                                      }];
    [[NSRunLoop mainRunLoop] addTimer:_watch forMode:NSRunLoopCommonModes];
}

- (void)lookForSession {
    pid_t owner = [self sessionWindowOwner];
    BOOL waitedLongEnough = -[_watchStart timeIntervalSinceNow] > 90.0;
    if (owner == 0 && !waitedLongEnough) {
        return;
    }
    [_watch invalidate];
    _watch = nil;
    if (owner != 0) {
        _sessionPid = owner;
        fprintf(stderr, "AuditionM: Audition's window is on screen (process %d); the splash steps aside\n", (int)owner);
    } else {
        fprintf(stderr, "AuditionM: no window from Audition after 90 seconds; closing the splash\n");
    }
    /* Pass the foreground to Audition first, then take this app's windows away. */
    [self bringSessionForward];
    [AMProgressPanel hide];
    [_splash close];
    _splash = nil;
    [_setup close];
    _setup = nil;
}

- (NSRunningApplication *)sessionApplication {
    if (_sessionPid > 0) {
        NSRunningApplication *running = [NSRunningApplication runningApplicationWithProcessIdentifier:_sessionPid];
        if (running != nil && !running.terminated) {
            return running;
        }
    }
    return [NSRunningApplication runningApplicationsWithBundleIdentifier:kSessionBundle].firstObject;
}

- (void)bringSessionForward {
    NSRunningApplication *session = [self sessionApplication];
    if (session == nil) {
        return;
    }
    if (@available(macOS 14.0, *)) {
        [NSApp yieldActivationToApplication:session];
    }
    [session activateWithOptions:NSApplicationActivateAllWindows];
}

@end
