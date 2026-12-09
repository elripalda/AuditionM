/*
 * AuditionM in-app shim, Windows half: leads one of Wine's own functions to
 * one of ours.
 *
 * A jump is written over the first five bytes of the function in Wine's
 * library (never in the program's own code). To run Wine's function after
 * all, its bytes are put back for the length of the call. Only the program's
 * main thread shows file windows and menus, so nothing else is calling the
 * function meanwhile; a lock guards the bytes all the same.
 */
#include <windows.h>

#include <string.h>

#include "shim_internal.h"

static CRITICAL_SECTION lock;
static BOOL ready;
static DWORD inside = TLS_OUT_OF_INDEXES;

BOOL shim_redirect_available(void) {
#if defined(__i386__) || defined(_M_IX86)
    return TRUE; /* the five-byte jump can reach anywhere in a 32-bit program */
#else
    return FALSE;
#endif
}

static void write_code(BYTE *target, const BYTE *bytes) {
    DWORD previous;
    if (VirtualProtect(target, 5, PAGE_EXECUTE_READWRITE, &previous)) {
        memcpy(target, bytes, 5);
        VirtualProtect(target, 5, previous, &previous);
        FlushInstructionCache(GetCurrentProcess(), target, 5);
    }
}

BOOL shim_redirect_install(struct shim_redirect *redirect, void *target, void *replacement) {
    if (!shim_redirect_available() || target == NULL) {
        return FALSE;
    }
    if (!ready) {
        InitializeCriticalSection(&lock);
        inside = TlsAlloc();
        ready = TRUE;
    }
    if (inside == TLS_OUT_OF_INDEXES) {
        return FALSE;
    }
    redirect->target = (BYTE *)target;
    memcpy(redirect->original, redirect->target, 5);
    redirect->jump[0] = 0xE9; /* jmp rel32 */
    *(LONG *)(void *)(redirect->jump + 1) = (LONG)((INT_PTR)replacement - ((INT_PTR)target + 5));
    write_code(redirect->target, redirect->jump);
    redirect->active = memcmp(redirect->target, redirect->jump, 5) == 0;
    return redirect->active;
}

void shim_original_begin(struct shim_redirect *redirect) {
    EnterCriticalSection(&lock);
    TlsSetValue(inside, (void *)((UINT_PTR)TlsGetValue(inside) + 1));
    write_code(redirect->target, redirect->original);
}

void shim_original_end(struct shim_redirect *redirect) {
    write_code(redirect->target, redirect->jump);
    TlsSetValue(inside, (void *)((UINT_PTR)TlsGetValue(inside) - 1));
    LeaveCriticalSection(&lock);
}

BOOL shim_inside_original(void) {
    return ready && TlsGetValue(inside) != NULL;
}
