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

/* ------------------------------------------------------------------------ */
/* The other kind of jump: Wine's function still runs, after ours has looked  */
/* ------------------------------------------------------------------------ */

/*
 * For functions any thread may call at any moment (sound, fonts), putting
 * bytes back for the length of a call would not do. Here the first
 * instructions of Wine's function are copied to a small piece of memory of
 * our own, followed by a jump to the rest of the function. Calling that piece
 * runs Wine's function whole, however many threads are inside it.
 *
 * Only instructions that mean the same wherever they sit are copied. A
 * function that starts with anything else is left alone, and the caller is
 * told so.
 */
#define PIECES_SIZE 4096
#define PIECE_MAX 32

static BYTE *pieces;
static size_t pieces_used;

/* Bytes taken by a ModR/M byte and what belongs to it. In 32-bit code none of its forms depends on where the code sits. */
static int modrm_length(const BYTE *p) {
    BYTE mod = (BYTE)(p[0] >> 6), rm = (BYTE)(p[0] & 7);
    int n = 1;

    if (mod == 3) {
        return 1;
    }
    if (rm == 4) { /* one more byte says which registers */
        n++;
        if (mod == 0 && (p[1] & 7) == 5) {
            n += 4;
        }
    } else if (mod == 0 && rm == 5) {
        n += 4; /* an address written out */
    }
    if (mod == 1) {
        n += 1;
    } else if (mod == 2) {
        n += 4;
    }
    return n;
}

/* Length of the instruction at p if it can be moved as it is; 0 if it cannot, or is not known here. */
static int movable_length(const BYTE *p) {
    BYTE op = p[0];
    int n;

    if ((op >= 0x50 && op <= 0x5F) || op == 0x90 || op == 0xFC) {
        return 1; /* push or pop a register, nop, cld */
    }
    if (op == 0x6A || (op >= 0xB0 && op <= 0xB7)) {
        return 2; /* push a small number, load one into part of a register */
    }
    if (op == 0x68 || (op >= 0xB8 && op <= 0xBF) || op == 0xA1 || op == 0xA3) {
        return 5; /* push a number, load one into a register, eax from or to an address */
    }
    switch (op) {
        case 0x01: case 0x03: case 0x09: case 0x0B: case 0x21: case 0x23: case 0x29: case 0x2B:
        case 0x30: case 0x31: case 0x32: case 0x33: case 0x38: case 0x39: case 0x3A: case 0x3B:
        case 0x84: case 0x85: case 0x87: case 0x88: case 0x89: case 0x8A: case 0x8B: case 0x8D:
        case 0xFF:
            return 1 + modrm_length(p + 1); /* register and memory arithmetic, moves, push from memory */
        case 0x80: case 0x83: case 0xC6:
            return 1 + modrm_length(p + 1) + 1; /* the same with a small number */
        case 0x81: case 0xC7:
            return 1 + modrm_length(p + 1) + 4; /* the same with a full number */
        case 0xF6:
            return 1 + modrm_length(p + 1) + (((p[1] >> 3) & 7) <= 1 ? 1 : 0); /* test with a small number, or not/neg */
        case 0xF7:
            return 1 + modrm_length(p + 1) + (((p[1] >> 3) & 7) <= 1 ? 4 : 0);
        case 0x0F:
            if (p[1] == 0x1F || p[1] == 0xB6 || p[1] == 0xB7 || p[1] == 0xBE || p[1] == 0xBF) {
                return 2 + modrm_length(p + 2); /* a long nop; a move that widens */
            }
            return 0;
        case 0x64: case 0x65:
            n = movable_length(p + 1); /* the same, reading through fs: or gs: */
            return n ? n + 1 : 0;
        case 0x66:
            return p[1] == 0x90 ? 2 : 0; /* a two-byte nop */
        default:
            return 0; /* calls, jumps, returns and whatever is not listed */
    }
}

BOOL shim_passing_install(struct shim_passing *passing, void *target, void *replacement) {
    BYTE *code = (BYTE *)target, *piece;
    BYTE jump[5];
    int copied = 0, n;

    passing->active = FALSE;
    passing->original = NULL;
    passing->target = code;
    if (!shim_redirect_available() || target == NULL) {
        return FALSE;
    }
    if (pieces == NULL) {
        pieces = (BYTE *)VirtualAlloc(NULL, PIECES_SIZE, MEM_COMMIT | MEM_RESERVE, PAGE_EXECUTE_READWRITE);
        if (pieces == NULL) {
            return FALSE;
        }
    }
    if (pieces_used + PIECE_MAX > PIECES_SIZE) {
        return FALSE;
    }
    piece = pieces + pieces_used;

    if (code[0] == 0xE9) {
        /* The function is nothing but a jump to its real self: that is what to call. */
        passing->original = code + 5 + *(LONG *)(void *)(code + 1);
    } else {
        while (copied < 5) {
            n = movable_length(code + copied);
            if (n == 0 || copied + n > PIECE_MAX - 5) {
                return FALSE;
            }
            copied += n;
        }
        memcpy(piece, code, (size_t)copied);
        piece[copied] = 0xE9;
        *(LONG *)(void *)(piece + copied + 1) = (LONG)((INT_PTR)(code + copied) - (INT_PTR)(piece + copied + 5));
        FlushInstructionCache(GetCurrentProcess(), piece, (SIZE_T)copied + 5);
        passing->original = piece;
        pieces_used += ((size_t)copied + 5 + 15) & ~(size_t)15;
    }

    jump[0] = 0xE9;
    *(LONG *)(void *)(jump + 1) = (LONG)((INT_PTR)replacement - ((INT_PTR)code + 5));
    write_code(code, jump);
    passing->active = memcmp(code, jump, 5) == 0;
    return passing->active;
}

/* How a function starts, for the log when it could not be given a jump. */
void shim_code_start(void *target, char *text, size_t room) {
    const BYTE *code = (const BYTE *)target;
    size_t used = 0;
    int i;

    if (room == 0) {
        return;
    }
    text[0] = 0;
    for (i = 0; code != NULL && i < 10 && used + 4 < room; i++) {
        static const char digits[] = "0123456789abcdef";
        text[used++] = digits[code[i] >> 4];
        text[used++] = digits[code[i] & 15];
        text[used++] = ' ';
        text[used] = 0;
    }
}
