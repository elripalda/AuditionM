/*
 * Entry point of the app's native part.
 *
 * Command-line modes and automated runs go straight through to the launcher
 * and behave as a plain tool. A normal start becomes an AppKit app (AMApp)
 * that draws the windows and stays alive as the parent of Audition: macOS
 * attributes audio input to the app that started the program doing the
 * recording, which is this process.
 */
#import "AM.h"
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>

#include <errno.h>
#include <limits.h>
#include <mach-o/dyld.h>
#include <signal.h>
#include <spawn.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* The launcher run that signals sent to this process are passed on to. */
static volatile pid_t gSignalTarget = 0;
static AMApp *gDelegate;

static void AMForwardSignal(int sig) {
    pid_t target = gSignalTarget;
    if (target > 0) {
        kill(target, sig);
    }
}

pid_t AMSpawnLauncher(NSString *launcher, NSArray<NSString *> *arguments, BOOL passSignals) {
    size_t count = arguments.count + 3;
    char **argv = calloc(count, sizeof(char *));
    if (argv == NULL) {
        return 0;
    }
    argv[0] = strdup("/bin/bash");
    argv[1] = strdup(launcher.fileSystemRepresentation);
    for (NSUInteger index = 0; index < arguments.count; index++) {
        argv[index + 2] = strdup(arguments[index].UTF8String);
    }
    argv[count - 1] = NULL;

    pid_t pid = 0;
    /* Only standard input, output and error go to the launcher (and from it to Wine and the plugin helper). */
    posix_spawnattr_t attributes;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_CLOEXEC_DEFAULT);
    posix_spawn_file_actions_init(&actions);
    for (int fd = 0; fd <= 2; fd++) {
        posix_spawn_file_actions_addinherit_np(&actions, fd);
    }
    int rc = posix_spawn(&pid, "/bin/bash", &actions, &attributes, argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attributes);
    for (size_t index = 0; index + 1 < count; index++) {
        free(argv[index]);
    }
    free(argv);
    if (rc != 0) {
        fprintf(stderr, "Audition15: could not start the launcher: %s\n", strerror(rc));
        return 0;
    }
    if (passSignals) {
        gSignalTarget = pid;
    }
    return pid;
}

int AMWaitFor(pid_t pid) {
    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            perror("Audition15: waitpid");
            return 1;
        }
    }
    if (gSignalTarget == pid) {
        gSignalTarget = 0;
    }
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}

NSString *AMMicrophoneStatus(BOOL ask) {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    if (ask && status == AVAuthorizationStatusNotDetermined) {
        dispatch_semaphore_t answered = dispatch_semaphore_create(0);
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                 completionHandler:^(BOOL granted) {
                                   (void)granted;
                                   dispatch_semaphore_signal(answered);
                                 }];
        /* Never wait for good if the question cannot be shown. */
        dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, (int64_t)180 * NSEC_PER_SEC));
        status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
    }
    switch (status) {
        case AVAuthorizationStatusAuthorized:
            return @"authorized";
        case AVAuthorizationStatusDenied:
            return @"denied";
        case AVAuthorizationStatusRestricted:
            return @"restricted";
        case AVAuthorizationStatusNotDetermined:
            return @"undetermined";
    }
    return @"unknown";
}

/*
 * Audition 1.5 assumes an input device exists and shuts itself down when asked
 * to record without one, so the launcher warns up front.
 */
BOOL AMHasInputDevice(void) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal,
                                          0 /* main element */};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device);
    return status == noErr && device != kAudioObjectUnknown;
}

/* .../Contents/MacOS/Audition15 -> .../Contents/Resources/launcher.sh */
static NSString *AMLauncherPath(void) {
    char exe[PATH_MAX];
    char resolved[PATH_MAX];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0 || realpath(exe, resolved) == NULL) {
        return nil;
    }
    NSString *path = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:resolved
                                                                                 length:strlen(resolved)];
    NSString *contents = [[path stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
    NSString *launcher = [contents stringByAppendingPathComponent:@"Resources/launcher.sh"];

    /* Automated tests may put a stand-in in its place. */
    const char *test = getenv("AUDITIONM_UI_TEST");
    const char *other = getenv("AUDITIONM_LAUNCHER");
    if (test != NULL && strcmp(test, "1") == 0 && other != NULL && other[0] != '\0') {
        launcher = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:other length:strlen(other)];
    }
    return launcher;
}

/* Maintenance commands and automated runs start no Audition session. */
static BOOL AMIsSession(NSArray<NSString *> *arguments) {
    const char *noninteractive = getenv("AUDITION15_NONINTERACTIVE");
    if (noninteractive != NULL && strcmp(noninteractive, "1") == 0) {
        return NO;
    }
    NSSet<NSString *> *plain = [NSSet setWithObjects:@"--version", @"--wine", @"--wine-main", @"--no-launch",
                                                     @"--report", @"--after-exit", @"--font", @"--bridge-setup",
                                                     @"--check-package", @"--shim-run", @"--open", nil];
    for (NSString *argument in arguments) {
        if ([plain containsObject:argument]) {
            return NO;
        }
    }
    return YES;
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        NSString *launcher = AMLauncherPath();
        if (launcher == nil) {
            fprintf(stderr, "Audition15: cannot work out where the app is\n");
            return 1;
        }
        NSMutableArray<NSString *> *arguments = [NSMutableArray array];
        for (int index = 1; index < argc; index++) {
            NSString *argument = [NSString stringWithUTF8String:argv[index]];
            if (argument != nil) {
                [arguments addObject:argument];
            }
        }

        /* A reader that goes away must not take this process with it. */
        signal(SIGPIPE, SIG_IGN);
        signal(SIGTERM, AMForwardSignal);
        signal(SIGINT, AMForwardSignal);
        signal(SIGHUP, AMForwardSignal);

        BOOL demo = [arguments containsObject:@"--ui-demo"];
        if (!demo && !AMIsSession(arguments)) {
            pid_t pid = AMSpawnLauncher(launcher, arguments, YES);
            return (pid > 0) ? AMWaitFor(pid) : 1;
        }

        NSApplication *application = [NSApplication sharedApplication];
        [application setActivationPolicy:NSApplicationActivationPolicyAccessory];
        gDelegate = [[AMApp alloc] initWithArguments:arguments launcher:launcher];
        application.delegate = gDelegate;
        [application run];
    }
    return 0;
}
