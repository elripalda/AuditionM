/*
 * Native entry point for the app.
 *
 * 1. Asks macOS for microphone access on the app's behalf, so the permission
 *    question appears at startup and names "Audition 1.5". Wine never asks
 *    by itself; without this, recording simply receives no audio.
 * 2. Starts Resources/launcher.sh and stays alive until Audition quits.
 *    macOS attributes audio input to the app that is the parent of the
 *    program doing the recording, which is this process.
 * 3. When Audition has closed, lets the launcher check whether it closed
 *    unexpectedly and offer a problem report.
 */
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <Foundation/Foundation.h>

#include <errno.h>
#include <libgen.h>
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

static pid_t child = 0;

static void forward_signal(int sig) {
    if (child > 0) {
        kill(child, sig);
    }
}

static const char *mic_status_name(AVAuthorizationStatus status) {
    switch (status) {
        case AVAuthorizationStatusAuthorized:
            return "authorized";
        case AVAuthorizationStatusDenied:
            return "denied";
        case AVAuthorizationStatusRestricted:
            return "restricted";
        case AVAuthorizationStatusNotDetermined:
            return "undetermined";
    }
    return "unknown";
}

/* Shows the macOS microphone question if it has never been answered. */
static void request_microphone(void) {
    @autoreleasepool {
        AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        if (status == AVAuthorizationStatusNotDetermined) {
            dispatch_semaphore_t answered = dispatch_semaphore_create(0);
            [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio
                                     completionHandler:^(BOOL granted) {
                                       (void)granted;
                                       dispatch_semaphore_signal(answered);
                                     }];
            /* Never block startup for good if the question cannot be shown. */
            dispatch_semaphore_wait(answered, dispatch_time(DISPATCH_TIME_NOW, (int64_t)180 * NSEC_PER_SEC));
            status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        }
        setenv("AUDITION15_MIC_STATUS", mic_status_name(status), 1);
    }
}

/*
 * Records whether the Mac has any audio input at all. Audition 1.5 assumes
 * one exists and shuts itself down when asked to record without it, so the
 * launcher warns up front.
 */
static void note_input_device(void) {
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal,
                                          0 /* main element */};
    AudioDeviceID device = kAudioObjectUnknown;
    UInt32 size = sizeof(device);
    OSStatus status = AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &device);
    setenv("AUDITION15_INPUT_DEVICE", (status == noErr && device != kAudioObjectUnknown) ? "present" : "none", 1);
}

/* Runs /bin/bash with the given arguments and returns a shell-style status. */
static int run_and_wait(char **args) {
    int rc = posix_spawn(&child, "/bin/bash", NULL, NULL, args, environ);
    if (rc != 0) {
        fprintf(stderr, "Audition15: could not start the launcher: %s\n", strerror(rc));
        return 1;
    }
    int status = 0;
    while (waitpid(child, &status, 0) < 0) {
        if (errno != EINTR) {
            perror("Audition15: waitpid");
            child = 0;
            return 1;
        }
    }
    child = 0;
    if (WIFEXITED(status)) {
        return WEXITSTATUS(status);
    }
    if (WIFSIGNALED(status)) {
        return 128 + WTERMSIG(status);
    }
    return 1;
}

int main(int argc, char *argv[]) {
    char exe[PATH_MAX];
    char resolved[PATH_MAX];
    char launcher[PATH_MAX];
    uint32_t size = sizeof(exe);

    if (_NSGetExecutablePath(exe, &size) != 0) {
        fprintf(stderr, "Audition15: executable path is too long\n");
        return 1;
    }
    if (realpath(exe, resolved) == NULL) {
        perror("Audition15: realpath");
        return 1;
    }

    /* .../Contents/MacOS/Audition15 -> .../Contents/Resources/launcher.sh */
    const char *macos_dir = dirname(resolved);
    int written = snprintf(launcher, sizeof(launcher), "%s/../Resources/launcher.sh", macos_dir);
    if (written < 0 || (size_t)written >= sizeof(launcher)) {
        fprintf(stderr, "Audition15: launcher path is too long\n");
        return 1;
    }

    /* Maintenance commands and automated runs start no Audition session. */
    const char *noninteractive = getenv("AUDITION15_NONINTERACTIVE");
    int session = !(noninteractive != NULL && strcmp(noninteractive, "1") == 0);
    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--version") == 0 || strcmp(argv[i], "--wine") == 0 ||
            strcmp(argv[i], "--wine-main") == 0 || strcmp(argv[i], "--no-launch") == 0 ||
            strcmp(argv[i], "--report") == 0 || strcmp(argv[i], "--after-exit") == 0 ||
            strcmp(argv[i], "--font") == 0 || strcmp(argv[i], "--bridge-setup") == 0) {
            session = 0;
        }
    }

    char **args = calloc((size_t)argc + 2, sizeof(char *));
    if (args == NULL) {
        perror("Audition15: calloc");
        return 1;
    }
    args[0] = "/bin/bash";
    args[1] = launcher;
    for (int i = 1; i < argc; i++) {
        args[i + 1] = argv[i];
    }
    args[argc + 1] = NULL;

    signal(SIGTERM, forward_signal);
    signal(SIGINT, forward_signal);
    signal(SIGHUP, forward_signal);

    if (session) {
        request_microphone();
        note_input_device();
    }

    int result = run_and_wait(args);

    if (session) {
        char code[16];
        snprintf(code, sizeof(code), "%d", result);
        char *after[] = {"/bin/bash", launcher, "--after-exit", code, NULL};
        run_and_wait(after);
    }
    return result;
}
