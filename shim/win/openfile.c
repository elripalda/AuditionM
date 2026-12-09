/*
 * AuditionM in-app shim, Windows half: the Mac's own file window for choosing
 * files to open (Open, Insert and the like).
 *
 * A Windows program asks for a file with GetOpenFileName, which lives in
 * Wine's comdlg32.dll. This file puts a jump at the start of that function in
 * Wine's library (not in the program) that leads here. The Mac half then
 * shows the Mac's file window, and the answer is handed back in the form the
 * program expects from Windows.
 *
 * The Windows file window is still used when:
 *  - Option (Alt) is held down while the command is chosen,
 *  - AUDITIONM_CLASSIC_OPEN is set,
 *  - the Mac half cannot show its window.
 * Save windows are not touched: they carry the program's format options.
 */
#include <windows.h>

#include <commdlg.h>
#include <stdio.h>
#include <string.h>

#include "../shim_protocol.h"
#include "shim_internal.h"

/* The five-byte jump below exists on 32-bit x86 only, which is what Audition is. */
#if defined(__i386__) || defined(_M_IX86)
#define CAN_REDIRECT 1
#else
#define CAN_REDIRECT 0
#endif

#define MAX_CHOSEN 512

typedef BOOL(WINAPI *open_a_t)(OPENFILENAMEA *);
typedef BOOL(WINAPI *open_w_t)(OPENFILENAMEW *);
typedef WCHAR *(CDECL *to_dos_t)(const char *unix_path);
typedef char *(CDECL *to_unix_t)(const WCHAR *dos_path);

struct redirect {
    BYTE *target;     /* start of the function in Wine's library */
    BYTE original[5]; /* what was there */
    BYTE jump[5];     /* the jump to our function */
    BOOL active;
};

static struct redirect redirect_a, redirect_w;
static CRITICAL_SECTION original_lock;
static DWORD inside_original = TLS_OUT_OF_INDEXES;
static to_dos_t to_dos_path;
static to_unix_t to_unix_path;

/* ------------------------------------------------------------------------ */
/* The jump                                                                   */
/* ------------------------------------------------------------------------ */

static void write_code(BYTE *target, const BYTE *bytes) {
    DWORD previous;
    if (VirtualProtect(target, 5, PAGE_EXECUTE_READWRITE, &previous)) {
        memcpy(target, bytes, 5);
        VirtualProtect(target, 5, previous, &previous);
        FlushInstructionCache(GetCurrentProcess(), target, 5);
    }
}

static BOOL redirect_install(struct redirect *r, void *target, void *replacement) {
    if (target == NULL) {
        return FALSE;
    }
    r->target = (BYTE *)target;
    memcpy(r->original, r->target, 5);
    r->jump[0] = 0xE9; /* jmp rel32 */
    *(LONG *)(void *)(r->jump + 1) = (LONG)((INT_PTR)replacement - ((INT_PTR)target + 5));
    write_code(r->target, r->jump);
    r->active = memcmp(r->target, r->jump, 5) == 0;
    return r->active;
}

/*
 * Runs Wine's own function: its first bytes are put back for the length of
 * the call. Only the program's main thread shows file windows, so nothing
 * else is calling it meanwhile.
 */
static BOOL call_original(struct redirect *r, void *ofn) {
    BOOL result;

    EnterCriticalSection(&original_lock);
    TlsSetValue(inside_original, (void *)1);
    write_code(r->target, r->original);
    result = ((open_a_t)(void *)r->target)((OPENFILENAMEA *)ofn);
    write_code(r->target, r->jump);
    TlsSetValue(inside_original, NULL);
    LeaveCriticalSection(&original_lock);
    return result;
}

/* ------------------------------------------------------------------------ */
/* Text for the Mac half                                                      */
/* ------------------------------------------------------------------------ */

struct text {
    char *data;
    size_t length, capacity;
};

static BOOL text_room(struct text *t, size_t extra) {
    if (t->length + extra + 1 > t->capacity) {
        size_t wanted = t->capacity ? t->capacity * 2 : 2048;
        char *grown;
        while (wanted < t->length + extra + 1) {
            wanted *= 2;
        }
        grown = t->data ? HeapReAlloc(GetProcessHeap(), 0, t->data, wanted) : HeapAlloc(GetProcessHeap(), 0, wanted);
        if (grown == NULL) {
            return FALSE;
        }
        t->data = grown;
        t->capacity = wanted;
    }
    return TRUE;
}

static void text_add(struct text *t, const char *bytes) {
    size_t n = strlen(bytes);
    if (text_room(t, n)) {
        memcpy(t->data + t->length, bytes, n);
        t->length += n;
        t->data[t->length] = 0;
    }
}

/* UTF-16 in, UTF-8 out, with anything that would break a line turned into a space. */
static void text_add_wide(struct text *t, const WCHAR *wide) {
    int needed = WideCharToMultiByte(CP_UTF8, 0, wide, -1, NULL, 0, NULL, NULL);
    int i;
    if (needed <= 1 || !text_room(t, (size_t)needed)) {
        return;
    }
    WideCharToMultiByte(CP_UTF8, 0, wide, -1, t->data + t->length, needed, NULL, NULL);
    for (i = 0; i < needed - 1; i++) {
        if ((unsigned char)t->data[t->length + i] < 0x20) {
            t->data[t->length + i] = ' ';
        }
    }
    t->length += (size_t)needed - 1;
    t->data[t->length] = 0;
}

static void text_free(struct text *t) {
    if (t->data) {
        HeapFree(GetProcessHeap(), 0, t->data);
    }
    t->data = NULL;
    t->length = t->capacity = 0;
}

/* A string from the program, as UTF-16 whichever kind the program uses. Caller frees. */
static WCHAR *wide_from(const void *string, BOOL unicode) {
    WCHAR *wide;
    int count;

    if (string == NULL) {
        return NULL;
    }
    if (unicode) {
        count = lstrlenW((const WCHAR *)string) + 1;
        wide = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)count * sizeof(WCHAR));
        if (wide) {
            memcpy(wide, string, (SIZE_T)count * sizeof(WCHAR));
        }
        return wide;
    }
    count = MultiByteToWideChar(CP_ACP, 0, (const char *)string, -1, NULL, 0);
    wide = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)(count > 0 ? count : 1) * sizeof(WCHAR));
    if (wide) {
        wide[0] = 0;
        MultiByteToWideChar(CP_ACP, 0, (const char *)string, -1, wide, count);
    }
    return wide;
}

static const void *next_string(const void *string, BOOL unicode) {
    if (unicode) {
        return (const WCHAR *)string + lstrlenW((const WCHAR *)string) + 1;
    }
    return (const char *)string + strlen((const char *)string) + 1;
}

static BOOL is_empty(const void *string, BOOL unicode) {
    return string == NULL || (unicode ? *(const WCHAR *)string == 0 : *(const char *)string == 0);
}

static void add_setting(struct text *t, const char *key, const void *value, BOOL unicode) {
    WCHAR *wide = wide_from(value, unicode);
    if (wide == NULL) {
        return;
    }
    text_add(t, key);
    text_add(t, "\t");
    text_add_wide(t, wide);
    text_add(t, "\n");
    HeapFree(GetProcessHeap(), 0, wide);
}

/* The folder to start in: the one the program names, else the one of the file it names. */
static void add_folder(struct text *t, const OPENFILENAMEW *ofn, BOOL unicode) {
    WCHAR *folder = NULL;
    char *unix_path;

    if (to_unix_path == NULL) {
        return;
    }
    if (!is_empty(ofn->lpstrInitialDir, unicode)) {
        folder = wide_from(ofn->lpstrInitialDir, unicode);
    } else if (!is_empty(ofn->lpstrFile, unicode)) {
        WCHAR *slash;
        folder = wide_from(ofn->lpstrFile, unicode);
        slash = folder ? wcsrchr(folder, '\\') : NULL;
        if (slash == NULL) {
            if (folder) {
                HeapFree(GetProcessHeap(), 0, folder);
            }
            folder = NULL;
        } else {
            slash[slash == folder + 2 ? 1 : 0] = 0; /* keep the backslash of "C:\" */
        }
    }
    if (folder == NULL) {
        return;
    }
    unix_path = to_unix_path(folder);
    if (unix_path != NULL) {
        text_add(t, "folder\t");
        text_add(t, unix_path);
        text_add(t, "\n");
        HeapFree(GetProcessHeap(), 0, unix_path);
    }
    HeapFree(GetProcessHeap(), 0, folder);
}

static void build_request(struct text *t, const OPENFILENAMEW *ofn, BOOL unicode) {
    char line[64];
    const void *filter = ofn->lpstrFilter;

    if (!is_empty(ofn->lpstrTitle, unicode)) {
        add_setting(t, "title", ofn->lpstrTitle, unicode);
    }
    add_folder(t, ofn, unicode);
    snprintf(line, sizeof(line), "multiple\t%d\nindex\t%lu\n", (ofn->Flags & OFN_ALLOWMULTISELECT) ? 1 : 0,
             (unsigned long)(ofn->nFilterIndex ? ofn->nFilterIndex : 1));
    text_add(t, line);

    /* Pairs of strings, description then patterns, ended by an empty string. */
    while (!is_empty(filter, unicode)) {
        const void *patterns = next_string(filter, unicode);
        WCHAR *name, *wide_patterns;
        if (is_empty(patterns, unicode)) {
            break;
        }
        name = wide_from(filter, unicode);
        wide_patterns = wide_from(patterns, unicode);
        if (name && wide_patterns) {
            text_add(t, "filter\t");
            text_add_wide(t, name);
            text_add(t, "\t");
            text_add_wide(t, wide_patterns);
            text_add(t, "\n");
        }
        if (name) {
            HeapFree(GetProcessHeap(), 0, name);
        }
        if (wide_patterns) {
            HeapFree(GetProcessHeap(), 0, wide_patterns);
        }
        filter = next_string(patterns, unicode);
    }
}

/* ------------------------------------------------------------------------ */
/* Showing the Mac file window and waiting for it                             */
/* ------------------------------------------------------------------------ */

/*
 * Returns SHIM_OPEN_CHOSEN or SHIM_OPEN_CANCELLED, or -1 if the Mac half could
 * not show its window. While waiting, the program's windows keep being
 * served, with the asking window disabled, as during any dialog.
 */
static int run_mac_window(const struct text *request, HWND owner, struct text *answer, DWORD *filter_index) {
    struct shim_open_begin begin;
    BOOL was_disabled = FALSE;
    int state = SHIM_OPEN_CANCELLED;

    memset(&begin, 0, sizeof(begin));
    begin.text = (uint32_t)(UINT_PTR)request->data;
    begin.length = (uint32_t)request->length;
    begin.owner = (uint32_t)(UINT_PTR)owner;
    if (shim_unix_call(SHIM_CALL_OPEN_BEGIN, &begin) != 0 || begin.token == 0) {
        return -1;
    }
    if (owner != NULL) {
        was_disabled = EnableWindow(owner, FALSE);
    }
    if (!text_room(answer, 4096)) {
        answer->capacity = 0;
    }

    for (;;) {
        struct shim_open_poll poll;
        MSG message;
        BOOL quitting = FALSE;

        while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) {
            if (message.message == WM_QUIT) {
                PostQuitMessage((int)message.wParam); /* for the program's own loop */
                quitting = TRUE;
                break;
            }
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
        if (quitting) {
            struct shim_open_cancel cancel = {begin.token, 0};
            shim_unix_call(SHIM_CALL_OPEN_CANCEL, &cancel);
            break;
        }

        memset(&poll, 0, sizeof(poll));
        poll.token = begin.token;
        poll.buffer = (uint32_t)(UINT_PTR)answer->data;
        poll.capacity = (uint32_t)(answer->capacity ? answer->capacity - 1 : 0);
        if (shim_unix_call(SHIM_CALL_OPEN_POLL, &poll) != 0) {
            break;
        }
        if (poll.state == SHIM_OPEN_TOO_SMALL) {
            if (!text_room(answer, poll.length + 1)) {
                break;
            }
            continue;
        }
        if (poll.state != SHIM_OPEN_RUNNING) {
            state = (int)poll.state;
            answer->length = poll.length;
            if (answer->data) {
                answer->data[answer->length] = 0;
            }
            *filter_index = poll.filter_index;
            break;
        }
        MsgWaitForMultipleObjects(0, NULL, FALSE, 30, QS_ALLINPUT);
    }

    if (owner != NULL) {
        if (!was_disabled) {
            EnableWindow(owner, TRUE);
        }
        SetForegroundWindow(owner);
    }
    return state;
}

/* ------------------------------------------------------------------------ */
/* Handing the answer to the program                                          */
/* ------------------------------------------------------------------------ */

/* Mac path (UTF-8) -> Windows path. Caller frees with HeapFree. */
static WCHAR *windows_path(const char *unix_path) {
    WCHAR *path = to_dos_path ? to_dos_path(unix_path) : NULL;
    if (path != NULL && path[0] == '\\' && path[1] == '?' && path[2] == '?' && path[3] == '\\') {
        /* "\??\Z:\x" -> "Z:\x" */
        memmove(path, path + 4, ((size_t)lstrlenW(path + 4) + 1) * sizeof(WCHAR));
    }
    return path;
}

/*
 * Copies a string into the program's buffer, in the program's kind of text.
 * Returns the number of characters written without the ending zero, or -1 if
 * it does not fit. A name the program's character set cannot hold is given in
 * its short form instead, which Windows keeps for exactly that.
 */
static int put_string(void *buffer, int capacity, const WCHAR *string, BOOL unicode) {
    int length;

    if (unicode) {
        length = lstrlenW(string);
        if (length + 1 > capacity) {
            return -1;
        }
        memcpy(buffer, string, ((size_t)length + 1) * sizeof(WCHAR));
        return length;
    } else {
        WCHAR short_form[MAX_PATH];
        BOOL lossy = FALSE;
        length = WideCharToMultiByte(CP_ACP, WC_NO_BEST_FIT_CHARS, string, -1, NULL, 0, NULL, &lossy);
        if (lossy) {
            DWORD n = GetShortPathNameW(string, short_form, MAX_PATH);
            if (n > 0 && n < MAX_PATH) {
                string = short_form;
                length = WideCharToMultiByte(CP_ACP, 0, string, -1, NULL, 0, NULL, NULL);
            }
        }
        if (length <= 0 || length > capacity) {
            return -1;
        }
        WideCharToMultiByte(CP_ACP, 0, string, -1, (char *)buffer, capacity, NULL, NULL);
        return length - 1;
    }
}

static void *buffer_at(void *buffer, int index, BOOL unicode) {
    return unicode ? (void *)((WCHAR *)buffer + index) : (void *)((char *)buffer + index);
}

static void put_end(void *buffer, int index, BOOL unicode) {
    if (unicode) {
        ((WCHAR *)buffer)[index] = 0;
    } else {
        ((char *)buffer)[index] = 0;
    }
}

/*
 * Fills in what GetOpenFileName fills in. One file: its full path. Several:
 * their folder, then each name, each ended by a zero, and one more zero.
 */
static BOOL give_answer(OPENFILENAMEW *ofn, BOOL unicode, char *answer, DWORD filter_index) {
    WCHAR *paths[MAX_CHOSEN];
    int count = 0, i, used, capacity = (int)ofn->nMaxFile;
    void *buffer = ofn->lpstrFile;
    char *line = answer;
    BOOL ok = FALSE;

    while (line != NULL && *line && count < MAX_CHOSEN) {
        char *end = strchr(line, '\n');
        if (end) {
            *end = 0;
        }
        if (*line && (paths[count] = windows_path(line)) != NULL) {
            count++;
        }
        line = end ? end + 1 : NULL;
    }
    if (count == 0) {
        return FALSE;
    }

    if (count == 1) {
        used = put_string(buffer, capacity - 1, paths[0], unicode);
        if (used >= 0) {
            put_end(buffer, used + 1, unicode); /* the second zero a multiple-choice caller looks for */
            /* Where the name and its extension start, counted in what was written. */
            if (unicode) {
                WCHAR *start = (WCHAR *)buffer, *name = wcsrchr(start, '\\'), *dot;
                name = name ? name + 1 : start;
                dot = wcsrchr(name, '.');
                ofn->nFileOffset = (WORD)(name - start);
                ofn->nFileExtension = dot ? (WORD)(dot + 1 - start) : 0;
                if (ofn->lpstrFileTitle != NULL && ofn->nMaxFileTitle > 0) {
                    lstrcpynW(ofn->lpstrFileTitle, name, (int)ofn->nMaxFileTitle);
                }
            } else {
                OPENFILENAMEA *ansi = (OPENFILENAMEA *)ofn;
                char *start = (char *)buffer, *name = strrchr(start, '\\'), *dot;
                name = name ? name + 1 : start;
                dot = strrchr(name, '.');
                ansi->nFileOffset = (WORD)(name - start);
                ansi->nFileExtension = dot ? (WORD)(dot + 1 - start) : 0;
                if (ansi->lpstrFileTitle != NULL && ansi->nMaxFileTitle > 0) {
                    lstrcpynA(ansi->lpstrFileTitle, name, (int)ansi->nMaxFileTitle);
                }
            }
            ok = TRUE;
        }
    } else {
        WCHAR folder[MAX_PATH * 2];
        WCHAR *slash = wcsrchr(paths[0], '\\');
        size_t folder_length = slash ? (size_t)(slash - paths[0]) : 0;
        int at;

        if (slash != NULL && folder_length + 2 < ARRAYSIZE(folder)) {
            memcpy(folder, paths[0], folder_length * sizeof(WCHAR));
            folder[folder_length] = 0;
            if (folder_length == 2) { /* "C:" -> "C:\" */
                folder[2] = '\\';
                folder[3] = 0;
            }
            at = put_string(buffer, capacity - 1, folder, unicode);
            ok = at >= 0;
            ofn->nFileOffset = (WORD)(at + 1);
            ofn->nFileExtension = 0;
            at++;
            for (i = 0; ok && i < count; i++) {
                /* Files from another folder cannot be expressed in this form; leave them out. */
                if (_wcsnicmp(paths[i], paths[0], folder_length + 1) != 0 || wcschr(paths[i] + folder_length + 1, '\\')) {
                    continue;
                }
                used = put_string(buffer_at(buffer, at, unicode), capacity - at - 1, paths[i] + folder_length + 1, unicode);
                if (used < 0) {
                    ok = FALSE;
                    break;
                }
                at += used + 1;
            }
            if (ok) {
                put_end(buffer, at, unicode);
            }
        }
    }

    if (ok && filter_index > 0) {
        ofn->nFilterIndex = filter_index;
    }
    for (i = 0; i < count; i++) {
        HeapFree(GetProcessHeap(), 0, paths[i]);
    }
    return ok;
}

/* ------------------------------------------------------------------------ */
/* What the program reaches when it asks Windows for a file to open           */
/* ------------------------------------------------------------------------ */

static BOOL choose_file(void *ofn_any, BOOL unicode) {
    /* The two forms of the structure differ only in the kind of text their strings hold. */
    OPENFILENAMEW *ofn = (OPENFILENAMEW *)ofn_any;
    struct redirect *original = unicode ? &redirect_w : &redirect_a;
    struct text request = {NULL, 0, 0}, answer = {NULL, 0, 0};
    DWORD filter_index = 0;
    BOOL result = FALSE;
    int state;

    if (TlsGetValue(inside_original) != NULL || ofn == NULL || ofn->lStructSize < 76 || ofn->lpstrFile == NULL ||
        ofn->nMaxFile < 4 || !shim_has_mac_half() || (GetAsyncKeyState(VK_MENU) & 0x8000)) {
        return call_original(original, ofn_any);
    }

    build_request(&request, ofn, unicode);
    state = request.data ? run_mac_window(&request, ofn->hwndOwner, &answer, &filter_index) : -1;
    if (state < 0) {
        shim_log("the Mac file window is not available; using the Windows one");
        result = call_original(original, ofn_any);
    } else if (state == SHIM_OPEN_CHOSEN) {
        result = give_answer(ofn, unicode, answer.data, filter_index);
        if (!result) {
            shim_log("the chosen files did not fit what the program made room for");
        }
    }
    text_free(&request);
    text_free(&answer);
    return result;
}

static BOOL WINAPI open_file_a(OPENFILENAMEA *ofn) {
    return choose_file(ofn, FALSE);
}

static BOOL WINAPI open_file_w(OPENFILENAMEW *ofn) {
    return choose_file(ofn, TRUE);
}

void open_file_install(void) {
    HMODULE kernel = GetModuleHandleA("kernel32.dll");
    HMODULE dialogs;

    if (!CAN_REDIRECT || shim_env_is_set("AUDITIONM_CLASSIC_OPEN")) {
        return;
    }
    /* Wine's own helpers for turning a Mac path into a Windows one and back. */
    to_dos_path = (to_dos_t)(void *)GetProcAddress(kernel, "wine_get_dos_file_name");
    to_unix_path = (to_unix_t)(void *)GetProcAddress(kernel, "wine_get_unix_file_name");
    dialogs = LoadLibraryA("comdlg32.dll");
    if (to_dos_path == NULL || dialogs == NULL) {
        shim_log("Open keeps the Windows file window (path helpers or comdlg32 missing)");
        return;
    }
    InitializeCriticalSection(&original_lock);
    inside_original = TlsAlloc();
    if (inside_original == TLS_OUT_OF_INDEXES) {
        return;
    }
    redirect_install(&redirect_a, (void *)GetProcAddress(dialogs, "GetOpenFileNameA"), (void *)open_file_a);
    redirect_install(&redirect_w, (void *)GetProcAddress(dialogs, "GetOpenFileNameW"), (void *)open_file_w);
    shim_log("Open and Insert use the Mac file window (%s)",
             redirect_a.active && redirect_w.active ? "both forms" : redirect_a.active || redirect_w.active ? "one form" : "not installed");
}
