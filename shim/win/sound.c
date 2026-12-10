/*
 * AuditionM in-app shim, Windows half: is the program playing or recording?
 *
 * Autosave must not start while sound is going out or coming in. A program
 * plays by handing Windows one block of sound after another (waveOutWrite),
 * and records by handing it blocks to fill (waveInAddBuffer) once it has
 * called waveInStart. A jump at the start of each of these functions in
 * Wine's winmm.dll leads here first: the time of the call is noted, and
 * Wine's function runs as always (the second kind of jump in redirect.c,
 * since sound threads call these at any moment).
 *
 * Sound that goes through DirectSound instead is not seen this way.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <mmsystem.h>

#include "shim_internal.h"

#define QUIET_MS 4000 /* no block for this long: nothing is playing or being recorded */

typedef UINT(WINAPI *out_block_t)(HWAVEOUT, WAVEHDR *, UINT);
typedef UINT(WINAPI *in_block_t)(HWAVEIN, WAVEHDR *, UINT);
typedef UINT(WINAPI *in_device_t)(HWAVEIN);

static struct shim_passing pass_out_write, pass_in_add, pass_in_start, pass_in_stop, pass_in_reset, pass_in_close;
static volatile LONG last_out, last_in; /* when the last block went by; 0 = none yet */
static volatile LONG recording;         /* an input was started and not stopped since */
static BOOL tried, watching;

/* A time that is never 0, which stands for "never". */
static LONG now_mark(void) {
    return (LONG)(GetTickCount() | 1);
}

static UINT WINAPI seen_out_write(HWAVEOUT device, WAVEHDR *block, UINT size) {
    InterlockedExchange(&last_out, now_mark());
    return ((out_block_t)pass_out_write.original)(device, block, size);
}

static UINT WINAPI seen_in_add(HWAVEIN device, WAVEHDR *block, UINT size) {
    InterlockedExchange(&last_in, now_mark());
    return ((in_block_t)pass_in_add.original)(device, block, size);
}

static UINT WINAPI seen_in_start(HWAVEIN device) {
    UINT result = ((in_device_t)pass_in_start.original)(device);
    if (result == MMSYSERR_NOERROR) {
        InterlockedExchange(&last_in, now_mark());
        InterlockedExchange(&recording, 1);
    }
    return result;
}

static UINT WINAPI seen_in_stop(HWAVEIN device) {
    InterlockedExchange(&recording, 0);
    return ((in_device_t)pass_in_stop.original)(device);
}

static UINT WINAPI seen_in_reset(HWAVEIN device) {
    InterlockedExchange(&recording, 0);
    return ((in_device_t)pass_in_reset.original)(device);
}

static UINT WINAPI seen_in_close(HWAVEIN device) {
    InterlockedExchange(&recording, 0);
    return ((in_device_t)pass_in_close.original)(device);
}

static BOOL watch(struct shim_passing *passing, HMODULE library, const char *name, void *replacement) {
    void *target = (void *)GetProcAddress(library, name);
    char start[40];

    if (shim_passing_install(passing, target, replacement)) {
        return TRUE;
    }
    shim_code_start(target, start, sizeof(start));
    shim_log("sound watch: %s could not be given a jump (it starts with: %s)", name, start);
    return FALSE;
}

/* TRUE when blocks played and blocks recorded can both be seen. Tried once. */
BOOL sound_watch_install(void) {
    HMODULE winmm;
    int others = 0;

    if (tried) {
        return watching;
    }
    tried = TRUE;
    winmm = shim_redirect_available() ? LoadLibraryA("winmm.dll") : NULL;
    if (winmm == NULL) {
        return FALSE;
    }
    watching = watch(&pass_out_write, winmm, "waveOutWrite", (void *)seen_out_write);
    watching = watch(&pass_in_add, winmm, "waveInAddBuffer", (void *)seen_in_add) && watching;
    others += watch(&pass_in_start, winmm, "waveInStart", (void *)seen_in_start);
    others += watch(&pass_in_stop, winmm, "waveInStop", (void *)seen_in_stop);
    others += watch(&pass_in_reset, winmm, "waveInReset", (void *)seen_in_reset);
    others += watch(&pass_in_close, winmm, "waveInClose", (void *)seen_in_close);
    shim_log("sound watch: %s (%d of 4 recording functions watched as well)",
             watching ? "blocks played and blocks recorded are seen" : "not possible here", others);
    return watching;
}

/* 0: quiet. 1: playing. 2: recording, or an input is open and running. */
int sound_busy(DWORD now) {
    LONG out = last_out, in = last_in;

    if (recording) {
        return 2;
    }
    if (in != 0 && now - (DWORD)in < QUIET_MS) {
        return 2;
    }
    if (out != 0 && now - (DWORD)out < QUIET_MS) {
        return 1;
    }
    return 0;
}
