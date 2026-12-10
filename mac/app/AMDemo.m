/*
 * Shows one window with made-up content, for screenshots:
 *
 *   Audition15 --ui-demo <mode> [--demo-seconds N] [--snapshot file.png]
 *
 * Prints "WINDOW <number>" (the number screencapture -l takes) once the
 * window is up, optionally saves its own picture of the window, and quits
 * after N seconds (default 8).
 */
#import "AM.h"

#include <stdio.h>
#include <stdlib.h>

static NSMutableArray *gDemoKeep;

@implementation AMDemo

+ (NSString *)valueAfter:(NSString *)flag in:(NSArray<NSString *> *)arguments {
    NSUInteger index = [arguments indexOfObject:flag];
    if (index == NSNotFound || index + 1 >= arguments.count) {
        return nil;
    }
    return arguments[index + 1];
}

+ (void)saveView:(NSView *)view to:(NSString *)path {
    NSBitmapImageRep *bitmap = [view bitmapImageRepForCachingDisplayInRect:view.bounds];
    if (bitmap == nil) {
        return;
    }
    [view cacheDisplayInRect:view.bounds toBitmapImageRep:bitmap];
    NSData *png = [bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:path atomically:YES];
}

+ (AMSetupController *)setupWithCheckResult:(NSInteger)result {
    AMSetupController *setup = [[AMSetupController alloc] init];
    setup.checker = ^(NSString *path, void (^done)(NSInteger)) {
      (void)path;
      done(result);
    };
    [gDemoKeep addObject:setup];
    return setup;
}

+ (BOOL)runMode:(NSString *)mode arguments:(NSArray<NSString *> *)arguments {
    gDemoKeep = [NSMutableArray array];
    NSWindow *window = nil;

    if ([mode isEqualToString:@"setup"]) {
        AMSetupController *setup = [self setupWithCheckResult:0];
        [setup show];
        window = setup.window;
    } else if ([mode isEqualToString:@"setup-file"]) {
        AMSetupController *setup = [self setupWithCheckResult:0];
        [setup show];
        [setup choosePath:@"/Users/you/Downloads/Audition15-Transfer.zip"];
        window = setup.window;
    } else if ([mode isEqualToString:@"setup-error"]) {
        AMSetupController *setup = [self setupWithCheckResult:3];
        [setup show];
        [setup choosePath:@"/Users/you/Downloads/Holiday photos.zip"];
        window = setup.window;
    } else if ([mode isEqualToString:@"setup-installer"]) {
        AMSetupController *setup = [self setupWithCheckResult:6];
        [setup show];
        [setup choosePath:@"/Users/you/Downloads/Audition 1.5 Setup.exe"];
        window = setup.window;
    } else if ([mode isEqualToString:@"progress"]) {
        AMSetupController *setup = [self setupWithCheckResult:0];
        [setup show];
        [setup showPhase:@"install"];
        window = setup.window;
    } else if ([mode isEqualToString:@"progress-installer"]) {
        AMSetupController *setup = [self setupWithCheckResult:6];
        [setup show];
        [setup showPhase:@"prepare"];
        [setup showPhase:@"installer"];
        window = setup.window;
    } else if ([mode isEqualToString:@"progress-plugins"]) {
        AMSetupController *setup = [self setupWithCheckResult:0];
        [setup show];
        [setup showPhase:@"plugins"];
        [setup setDone:37 ofTotal:120];
        window = setup.window;
    } else if ([mode isEqualToString:@"splash"]) {
        AMSplashController *splash = [[AMSplashController alloc] init];
        [gDemoKeep addObject:splash];
        [splash show];
        window = splash.window;
    } else if ([mode isEqualToString:@"alert"]) {
        [AMDialog showMessage:@"This Mac has no audio input right now: no interface or microphone is connected.\n\n"
                              @"Playback and editing will work. Recording will not. Audition 1.5 shuts itself down if "
                              @"you record with no input.\n\nTo record, connect and switch on your interface, then open "
                              @"Audition again."
                      buttons:@[@"OK"]
                   completion:^(NSString *clicked) {
                     (void)clicked;
                   }];
        window = [AMDialog frontWindow];
    } else if ([mode isEqualToString:@"ask"]) {
        [AMDialog showMessage:@"Audition closed unexpectedly.\n\nSave a problem report to your Desktop? It gathers the "
                              @"log files and opens a short summary, so the cause can be found."
                      buttons:@[@"Save Report", @"Not Now"]
                   completion:^(NSString *clicked) {
                     (void)clicked;
                   }];
        window = [AMDialog frontWindow];
    } else if ([mode isEqualToString:@"ask3"]) {
        [AMDialog showMessage:@"AuditionM needs Apple's Rosetta to run on this Mac.\n\nInstall Rosetta now? Installing "
                              @"it means accepting Apple's Rosetta licence terms."
                      buttons:@[@"Install Rosetta", @"Quit", @"More Info"]
                   completion:^(NSString *clicked) {
                     (void)clicked;
                   }];
        window = [AMDialog frontWindow];
    } else if ([mode isEqualToString:@"makers"]) {
        NSString *file = [NSTemporaryDirectory() stringByAppendingPathComponent:@"auditionm-demo-makers.txt"];
        NSString *lines = @"Everything (214 plugins)\nApple (31)\nNorthfield Audio (64)\nBright Lane DSP (48)\n"
                          @"Harbour Sound (27)\nQuiet Room (19)\nTall Pine Labs (12)\nCopper Coil (8)\nOther (5)\n";
        [lines writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:NULL];
        [AMDialog chooseMakersFromFile:file
                            completion:^(NSString *reply) {
                              (void)reply;
                            }];
        window = [AMDialog frontWindow];
    } else if ([mode isEqualToString:@"maintenance"]) {
        NSArray<NSString *> *items = @[
            @"Start Audition", @"Save a problem report to the Desktop", @"Turn detailed audio logging on or off",
            @"Switch between the modern and the classic font",
            @"Show or hide the Audition effect dialog beside plugin windows",
            @"Choose which plugin makers appear in Audition", @"Rebuild the list of Mac plugins",
            @"Import a transfer package again", @"Start over with a fresh setup (keeps a backup)", @"Show log files"
        ];
        [AMDialog showMaintenance:items
                       completion:^(NSString *reply) {
                         (void)reply;
                       }];
        window = [AMDialog frontWindow];
    } else if ([mode isEqualToString:@"working"]) {
        [AMProgressPanel showMessage:@"Looking at 120 audio plugins on this Mac.\n\nThis happens once per plugin. With "
                                     @"several hundred it can take a few minutes."];
        [AMProgressPanel setDone:37 ofTotal:120];
        window = [AMProgressPanel window];
    } else {
        return NO;
    }

    if (window != nil) {
        printf("WINDOW %ld\n", (long)window.windowNumber);
        fflush(stdout);
    }

    NSString *snapshot = [self valueAfter:@"--snapshot" in:arguments];
    if (snapshot != nil && window.contentView != nil) {
        NSView *view = window.contentView;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          [AMDemo saveView:view to:snapshot];
        });
    }

    double seconds = [[self valueAfter:@"--demo-seconds" in:arguments] doubleValue];
    if (seconds <= 0.0) {
        seconds = 8.0;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
      exit(0);
    });
    return YES;
}

@end
