/*
 * Minimal 32-bit VST 2 host for automated testing of the stand-in plug-in.
 *
 * It loads the DLL the way Audition 1.5 does (entry point named "main"),
 * then pushes two test tones through it. The test expects the stand-in to
 * be connected to Apple's low-pass filter Audio Unit: the low tone must
 * come back nearly unchanged and the high tone strongly reduced, which can
 * only happen if the audio really went through the Mac-side Audio Unit.
 *
 * Usage: test_host.exe <path to stand-in .dll>
 * Prints BRIDGE_OK and exits 0 on success.
 */
#include <windows.h>

#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../protocol.h"
#include "vst2_abi.h"

#define BLOCK 512
#define BLOCKS 60
#define MAX_CH 8
#define PI 3.14159265358979323846

static intptr_t __cdecl host_callback(AEffect *fx, int32_t opcode, int32_t index, intptr_t value, void *ptr, float opt) {
    (void)fx;
    (void)index;
    (void)value;
    (void)ptr;
    (void)opt;
    return opcode == HOST_VERSION ? 2300 : 0;
}

/* Sends a sine through the plug-in; returns output level divided by input level. */
static double tone_gain(AEffect *fx, double hz, double rate, int adding) {
    static float in[MAX_CH][BLOCK], out[MAX_CH][BLOCK];
    float *ins[MAX_CH], *outs[MAX_CH];
    double inSum = 0, outSum = 0, phase = 0, step = 2 * PI * hz / rate;
    int ch, i, block;

    for (ch = 0; ch < MAX_CH; ch++) {
        ins[ch] = in[ch];
        outs[ch] = out[ch];
    }
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 1, NULL, 0);
    for (block = 0; block < BLOCKS; block++) {
        for (i = 0; i < BLOCK; i++) {
            float s = (float)(0.5 * sin(phase));
            phase += step;
            for (ch = 0; ch < fx->numInputs; ch++) in[ch][i] = s;
        }
        if (adding) {
            for (ch = 0; ch < fx->numOutputs; ch++) memset(out[ch], 0, sizeof(out[ch]));
            fx->process(fx, ins, outs, BLOCK);
        } else {
            fx->processReplacing(fx, ins, outs, BLOCK);
        }
        if (block >= BLOCKS / 2) { /* skip the filter settling at the start */
            for (i = 0; i < BLOCK; i++) {
                inSum += (double)in[0][i] * in[0][i];
                outSum += (double)out[0][i] * out[0][i];
            }
        }
    }
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 0, NULL, 0);
    return inSum > 0 ? sqrt(outSum / inSum) : 0;
}

/*
 * How long one block of sound takes to go to the Audio Unit and come back, for
 * several block sizes. Apple's filter does next to no work, so nearly all of
 * this is the trip itself, which is what the numbers are for: they say how
 * much of applying an effect is spent on the way rather than in the plugin.
 */
#define SPEED_MAX 8192
static void speed(AEffect *fx, double rate) {
    static float in[MAX_CH][SPEED_MAX], out[MAX_CH][SPEED_MAX];
    static const int sizes[] = {64, 256, 1024, 4096, 8192};
    float *ins[MAX_CH], *outs[MAX_CH];
    LARGE_INTEGER frequency, before, after;
    int ch, i, s;

    for (ch = 0; ch < MAX_CH; ch++) {
        ins[ch] = in[ch];
        outs[ch] = out[ch];
        for (i = 0; i < SPEED_MAX; i++) in[ch][i] = (float)(0.25 * sin(i * 0.05));
    }
    QueryPerformanceFrequency(&frequency);
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 1, NULL, 0);
    for (s = 0; s < (int)(sizeof(sizes) / sizeof(sizes[0])); s++) {
        int size = sizes[s], blocks = (int)(rate * 5.0 / size), block;
        double ms;
        fx->dispatcher(fx, FX_SET_BLOCK_SIZE, 0, size, NULL, 0);
        fx->processReplacing(fx, ins, outs, size); /* the first one may set things up */
        QueryPerformanceCounter(&before);
        for (block = 0; block < blocks; block++) fx->processReplacing(fx, ins, outs, size);
        QueryPerformanceCounter(&after);
        ms = (double)(after.QuadPart - before.QuadPart) * 1000.0 / (double)frequency.QuadPart;
        printf("SPEED block=%d blocks=%d total_ms=%.1f per_block_us=%.0f times_real_time=%.0f\n", size, blocks, ms,
               ms * 1000.0 / blocks, ms > 0 ? (blocks * (double)size / rate) * 1000.0 / ms : 0.0);
    }
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 0, NULL, 0);
    fx->dispatcher(fx, FX_SET_BLOCK_SIZE, 0, BLOCK, NULL, 0);
}

/*
 * A plugin that stops answering must not hang its host. The helper is started
 * so that one block never gets its answer in time; the stand-in has to give up
 * after its time limit and let the sound through unchanged from then on.
 */
static int stall_test(AEffect *fx) {
    static float in[MAX_CH][BLOCK], out[MAX_CH][BLOCK];
    float *ins[MAX_CH], *outs[MAX_CH];
    DWORD began = GetTickCount(), took;
    int ch, i, block, unchanged;

    for (ch = 0; ch < MAX_CH; ch++) {
        ins[ch] = in[ch];
        outs[ch] = out[ch];
        for (i = 0; i < BLOCK; i++) in[ch][i] = (float)(0.4 * sin(i * 0.9)); /* high enough for the filter to change it */
    }
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 1, NULL, 0);
    for (block = 0; block < 40; block++) {
        for (ch = 0; ch < MAX_CH; ch++) memset(out[ch], 0, sizeof(out[ch]));
        fx->processReplacing(fx, ins, outs, BLOCK);
        if (block == 2 && memcmp(in[0], out[0], sizeof(in[0])) == 0)
            printf("stall: note: the third block came back unchanged; was the plugin connected?\n");
    }
    took = GetTickCount() - began;
    unchanged = memcmp(in[0], out[0], sizeof(in[0])) == 0;
    fx->dispatcher(fx, FX_MAINS_CHANGED, 0, 0, NULL, 0);
    printf("stall: 40 blocks took %lu ms; the last one came back %s\n", (unsigned long)took,
           unchanged ? "unchanged, as it should once the plugin is given up on" : "changed");
    return unchanged && took < 20000;
}

/* A pretend host dialog that just counts which of its buttons get pressed. */
static int g_okClicks, g_cancelClicks, g_previewClicks;

static LRESULT CALLBACK dialog_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_COMMAND) {
        switch (LOWORD(wparam)) {
        case 1:
            g_okClicks++;
            return 0;
        case 2:
            g_cancelClicks++;
            return 0;
        case 100:
            g_previewClicks++;
            return 0;
        }
    }
    return DefWindowProcA(window, message, wparam, lparam);
}

/* Lets timers and posted messages run for a while, as a host's dialog would. */
static void pump(DWORD ms) {
    DWORD end = GetTickCount() + ms;
    MSG msg;
    while ((int)(end - GetTickCount()) > 0) {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        Sleep(10);
    }
}

int main(int argc, char **argv) {
    typedef AEffect *(__cdecl *EntryFn)(HostCallback);
    HMODULE dll;
    EntryFn entry;
    AEffect *fx;
    char text[256];
    double rate = 44100.0, low, high, lowAdding;
    void *chunk = NULL;
    intptr_t chunkSize;
    int i, failures = 0;

    if (argc < 2) {
        printf("usage: test_host.exe <plugin.dll>\n");
        return 2;
    }
    dll = LoadLibraryA(argv[1]);
    if (!dll) {
        printf("FAIL: cannot load %s (error %lu)\n", argv[1], (unsigned long)GetLastError());
        return 1;
    }
    entry = (EntryFn)(void *)GetProcAddress(dll, "main");
    if (!entry) {
        printf("FAIL: the DLL has no entry point named main\n");
        return 1;
    }
    fx = entry(host_callback);
    if (!fx || fx->magic != FX_MAGIC) {
        printf("FAIL: entry point did not return a plug-in\n");
        return 1;
    }

    fx->dispatcher(fx, FX_OPEN, 0, 0, NULL, 0);
    fx->dispatcher(fx, FX_SET_SAMPLE_RATE, 0, 0, NULL, (float)rate);
    fx->dispatcher(fx, FX_SET_BLOCK_SIZE, 0, BLOCK, NULL, 0);

    if (argc > 2 && !strcmp(argv[2], "stall")) {
        int held = stall_test(fx);
        fx->dispatcher(fx, FX_CLOSE, 0, 0, NULL, 0);
        printf(held ? "STALL_OK\n" : "STALL_FAILED\n");
        return held ? 0 : 1;
    }

    text[0] = 0;
    fx->dispatcher(fx, FX_GET_EFFECT_NAME, 0, 0, text, 0);
    printf("name: %s\n", text);
    printf("inputs: %d  outputs: %d  parameters: %d  flags: %d\n", (int)fx->numInputs, (int)fx->numOutputs,
           (int)fx->numParams, (int)fx->flags);
    if (fx->numInputs < 1 || fx->numInputs > MAX_CH || fx->numOutputs < 1 || fx->numOutputs > MAX_CH) {
        printf("FAIL: unusable channel counts\n");
        return 1;
    }
    if (fx->numParams < 1) {
        printf("FAIL: no parameters reported; the stand-in is not connected to the Mac helper\n");
        return 1;
    }
    for (i = 0; i < fx->numParams && i < 4; i++) {
        char name[64] = "", label[64] = "", display[64] = "";
        fx->dispatcher(fx, FX_GET_PARAM_NAME, i, 0, name, 0);
        fx->dispatcher(fx, FX_GET_PARAM_LABEL, i, 0, label, 0);
        fx->dispatcher(fx, FX_GET_PARAM_DISPLAY, i, 0, display, 0);
        printf("  param %d: %s = %s %s (%.3f)\n", i, name, display, label, fx->getParameter(fx, i));
    }

    /* Parameter 0 of Apple's low-pass filter is the cutoff; set it low. */
    fx->setParameter(fx, 0, 0.02f);
    printf("cutoff set, reads back as %.3f\n", fx->getParameter(fx, 0));
    if (fabs(fx->getParameter(fx, 0) - 0.02f) > 0.01f) {
        printf("FAIL: parameter did not stick\n");
        failures++;
    }

    low = tone_gain(fx, 100.0, rate, 0);
    high = tone_gain(fx, 8000.0, rate, 0);
    lowAdding = tone_gain(fx, 100.0, rate, 1);
    printf("gain at 100 Hz: %.3f   at 8000 Hz: %.5f   100 Hz (adding variant): %.3f\n", low, high, lowAdding);
    if (low < 0.6 || low > 1.4) {
        printf("FAIL: low tone should pass nearly unchanged\n");
        failures++;
    }
    if (high > 0.1) {
        printf("FAIL: high tone should be strongly reduced; audio did not go through the filter\n");
        failures++;
    }
    if (lowAdding < 0.6 || lowAdding > 1.4) {
        printf("FAIL: adding variant gives a different result\n");
        failures++;
    }

    speed(fx, rate);

    /* Opening the effect the way a host's dialog does: the plugin's own
       window should appear on the Mac side, and audio must still work after. */
    if (fx->flags & FX_HAS_EDITOR) {
        void *rect = NULL;
        intptr_t opened;
        double after;
        int hidden, back;
        WNDCLASSA wc;
        HWND owner, frame;

        /* A stand-in for the host's effect dialog: a window owned by another,
           with the OK, Cancel and Preview buttons a real one has. */
        memset(&wc, 0, sizeof(wc));
        wc.lpfnWndProc = dialog_proc;
        wc.hInstance = GetModuleHandleA(NULL);
        wc.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
        wc.lpszClassName = "BridgeTestDialog";
        RegisterClassA(&wc);
        owner = CreateWindowExA(0, "BridgeTestDialog", "host", WS_OVERLAPPEDWINDOW, 0, 0, 200, 100, NULL, NULL,
                                wc.hInstance, NULL);
        frame = CreateWindowExA(0, "BridgeTestDialog", "VST Plugin - test", WS_POPUP | WS_CAPTION | WS_SYSMENU, 100,
                                100, 620, 260, owner, NULL, wc.hInstance, NULL);
        CreateWindowExA(0, "BUTTON", "OK", WS_CHILD | WS_VISIBLE, 520, 200, 80, 24, frame, (HMENU)(INT_PTR)1,
                        wc.hInstance, NULL);
        CreateWindowExA(0, "BUTTON", "Cancel", WS_CHILD | WS_VISIBLE, 430, 200, 80, 24, frame, (HMENU)(INT_PTR)2,
                        wc.hInstance, NULL);
        CreateWindowExA(0, "BUTTON", "&Preview", WS_CHILD | WS_VISIBLE, 340, 200, 80, 24, frame, (HMENU)(INT_PTR)100,
                        wc.hInstance, NULL);
        ShowWindow(frame, SW_SHOW);
        pump(300);

        fx->dispatcher(fx, FX_EDIT_GET_RECT, 0, 0, &rect, 0);
        opened = fx->dispatcher(fx, FX_EDIT_OPEN, 0, 0, frame, 0);
        printf("editor: open returned %d (1 = the plugin's own window is showing)\n", (int)opened);
        pump(1500);
        hidden = !IsWindowVisible(frame);
        printf("host dialog hidden while the plugin's window is up: %s\n", hidden ? "yes" : "no");

        /* Clicks on the plugin window's buttons must reach the host's buttons. */
        fx->dispatcher(fx, FX_PRIVATE_TEST_ACTION, AUBR_ACT_PREVIEW, 0, NULL, 0);
        pump(800);
        fx->dispatcher(fx, FX_PRIVATE_TEST_ACTION, AUBR_ACT_OK, 0, NULL, 0);
        pump(800);
        printf("host buttons pressed: preview %d, ok %d, cancel %d\n", g_previewClicks, g_okClicks, g_cancelClicks);

        fx->dispatcher(fx, FX_PRIVATE_TEST_ACTION, AUBR_ACT_SHOW_HOST, 0, NULL, 0);
        pump(800);
        back = IsWindowVisible(frame);
        printf("host dialog back when asked for: %s\n", back ? "yes" : "no");

        fx->dispatcher(fx, FX_EDIT_CLOSE, 0, 0, NULL, 0);
        if (frame) DestroyWindow(frame);
        if (owner) DestroyWindow(owner);
        if (!hidden) {
            printf("FAIL: the host dialog stayed visible\n");
            failures++;
        }
        if (g_previewClicks != 1 || g_okClicks != 1 || g_cancelClicks != 0) {
            printf("FAIL: the host's buttons were not pressed as asked\n");
            failures++;
        }
        if (!back) {
            printf("FAIL: the host dialog did not come back\n");
            failures++;
        }
        if (!rect) {
            printf("FAIL: no panel size reported\n");
            failures++;
        }
        if (opened != 1) {
            printf("FAIL: the plugin's own window did not open\n");
            failures++;
        }
        after = tone_gain(fx, 8000.0, rate, 0);
        printf("gain at 8000 Hz after the window was opened and closed: %.5f\n", after);
        if (after > 0.1) {
            printf("FAIL: audio stopped going through the plugin after its window closed\n");
            failures++;
        }
    } else {
        printf("FAIL: the stand-in does not offer its panel\n");
        failures++;
    }

    /* Saving and restoring settings, as a session file would. */
    chunkSize = fx->dispatcher(fx, FX_GET_CHUNK, 0, 0, &chunk, 0);
    printf("saved state: %d bytes\n", (int)chunkSize);
    if (chunkSize <= 0 || !chunk) {
        printf("FAIL: no state returned\n");
        failures++;
    } else {
        void *copy = malloc((size_t)chunkSize);
        memcpy(copy, chunk, (size_t)chunkSize);
        fx->setParameter(fx, 0, 0.9f);
        fx->dispatcher(fx, FX_SET_CHUNK, 0, chunkSize, copy, 0);
        printf("after restore, cutoff reads back as %.3f\n", fx->getParameter(fx, 0));
        if (fabs(fx->getParameter(fx, 0) - 0.02f) > 0.01f) {
            printf("FAIL: restoring state did not bring the setting back\n");
            failures++;
        }
        free(copy);
    }

    fx->dispatcher(fx, FX_CLOSE, 0, 0, NULL, 0);
    FreeLibrary(dll);

    if (failures) {
        printf("BRIDGE_FAILED (%d checks)\n", failures);
        return 1;
    }
    printf("BRIDGE_OK\n");
    return 0;
}
