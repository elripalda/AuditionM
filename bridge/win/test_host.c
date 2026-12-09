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

    /* Opening the effect the way a host's dialog does: the plugin's own
       window should appear on the Mac side, and audio must still work after. */
    if (fx->flags & FX_HAS_EDITOR) {
        void *rect = NULL;
        intptr_t opened;
        double after;
        HWND frame = CreateWindowExA(0, "STATIC", "bridge test", WS_OVERLAPPEDWINDOW, 0, 0, 520, 220, NULL, NULL,
                                     GetModuleHandleA(NULL), NULL);
        fx->dispatcher(fx, FX_EDIT_GET_RECT, 0, 0, &rect, 0);
        opened = fx->dispatcher(fx, FX_EDIT_OPEN, 0, 0, frame, 0);
        printf("editor: open returned %d (1 = the plugin's own window is showing)\n", (int)opened);
        Sleep(1500);
        fx->dispatcher(fx, FX_EDIT_CLOSE, 0, 0, NULL, 0);
        if (frame) DestroyWindow(frame);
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
