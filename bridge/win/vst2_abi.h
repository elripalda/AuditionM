/*
 * The part of the VST 2 plug-in binary interface that the stand-in needs,
 * described from scratch for this project (32-bit Windows layout, cdecl).
 * A host loads the DLL, calls its entry point with a callback, and gets back
 * a pointer to this structure.
 */
#ifndef VST2_ABI_H
#define VST2_ABI_H

#include <stdint.h>

typedef struct AEffect AEffect;

typedef intptr_t(__cdecl *HostCallback)(AEffect *fx, int32_t opcode, int32_t index, intptr_t value, void *ptr,
                                        float opt);
typedef intptr_t(__cdecl *DispatchFn)(AEffect *fx, int32_t opcode, int32_t index, intptr_t value, void *ptr,
                                      float opt);
typedef void(__cdecl *ProcessFn)(AEffect *fx, float **inputs, float **outputs, int32_t frames);
typedef void(__cdecl *SetParamFn)(AEffect *fx, int32_t index, float value);
typedef float(__cdecl *GetParamFn)(AEffect *fx, int32_t index);

struct AEffect {
    int32_t magic; /* FX_MAGIC */
    DispatchFn dispatcher;
    ProcessFn process; /* adds its result to the output */
    SetParamFn setParameter;
    GetParamFn getParameter;
    int32_t numPrograms;
    int32_t numParams;
    int32_t numInputs;
    int32_t numOutputs;
    int32_t flags;
    intptr_t reserved1;
    intptr_t reserved2;
    int32_t initialDelay;
    int32_t realQualities;
    int32_t offQualities;
    float ioRatio;
    void *object;
    void *user;
    int32_t uniqueID;
    int32_t version;
    ProcessFn processReplacing; /* overwrites the output */
    void *processDoubleReplacing;
    char future[56];
};

#define FX_MAGIC 0x56737450 /* 'VstP' */

/* flags */
#define FX_HAS_EDITOR 1
#define FX_CAN_REPLACING 16
#define FX_PROGRAM_CHUNKS 32

/* dispatcher opcodes (host to plug-in) */
enum {
    FX_OPEN = 0,
    FX_CLOSE = 1,
    FX_SET_PROGRAM = 2,
    FX_GET_PROGRAM = 3,
    FX_GET_PROGRAM_NAME = 5,
    FX_GET_PARAM_LABEL = 6,
    FX_GET_PARAM_DISPLAY = 7,
    FX_GET_PARAM_NAME = 8,
    FX_SET_SAMPLE_RATE = 10,
    FX_SET_BLOCK_SIZE = 11,
    FX_MAINS_CHANGED = 12,
    FX_EDIT_GET_RECT = 13,
    FX_EDIT_OPEN = 14,
    FX_EDIT_CLOSE = 15,
    FX_EDIT_IDLE = 19,
    FX_GET_CHUNK = 23,
    FX_SET_CHUNK = 24,
    FX_CAN_BE_AUTOMATED = 26,
    FX_GET_PROGRAM_NAME_INDEXED = 29,
    FX_GET_PLUG_CATEGORY = 35,
    FX_GET_EFFECT_NAME = 45,
    FX_GET_VENDOR_STRING = 47,
    FX_GET_PRODUCT_STRING = 48,
    FX_GET_VENDOR_VERSION = 49,
    FX_CAN_DO = 51,
    FX_GET_TAIL_SIZE = 52,
    FX_GET_VST_VERSION = 58
};

/*
 * Not part of the interface: an opcode private to this project, used by its
 * own test host to stand in for a click on the plugin's Mac window.
 */
#define FX_PRIVATE_TEST_ACTION 0x41554252

/* host callback opcodes (plug-in to host) */
enum { HOST_AUTOMATE = 0, HOST_VERSION = 1 };

#define FX_CATEGORY_EFFECT 1

#endif
