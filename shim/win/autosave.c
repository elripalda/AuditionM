/*
 * AuditionM in-app shim, Windows half: autosave.
 *
 * Every few minutes, while the program is idle, the program's own
 * "Save Copy As" command is chosen for the person. When the program then asks
 * Windows where to save, the answer is a new file in the autosave folder
 * instead of a save window (the way arrivals.c answers a request for a file
 * to open). The copy is written by the program itself, in its own way, and
 * nothing about the sound that is open changes: its name, its place and its
 * "not saved yet" mark stay as they are. That is what Save Copy As is for.
 *
 * The command arrives without anyone having chosen it, so "idle" is taken
 * seriously:
 *   - the main window is shown, enabled and answering;
 *   - it answers from its outermost loop, not from inside a command of its
 *     own (an effect being worked in, a dialog, a menu): that shows in how
 *     deep on its stack the answer comes from;
 *   - nobody has touched mouse or keyboard for a few seconds;
 *   - no sound is being played or recorded (sound.c);
 *   - the command is there and not greyed once the program has been told
 *     its menu is about to show.
 * And a copy is only made when there may be something new to copy: the title
 * carries the star programs put there for changes not saved (or, where a
 * program never shows one, its Undo is available), and somebody has done
 * something since the last copy.
 *
 * Copies are named "<name> (autosave 2026-12-09 14.32.05).wav". Of one sound
 * the newest few are kept, and a copy that is byte for byte the one before
 * it is dropped, so that older states are not pushed out by copies of the
 * same state.
 *
 * Covered: the sound open in Audition's edit view. A session of many tracks
 * has no Save Copy As; the menu says so.
 *
 * Nothing is logged here that names a file, a folder or a window title.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <commdlg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#include "../shim_protocol.h"
#include "shim_internal.h"

#define SETTINGS_EVERY_MS 3000
#define SETTLE_MS 15000     /* after the main window appears, before anything is judged */
#define LOOK_EVERY_MS 1000
#define INPUT_QUIET_MS 3000 /* nobody at mouse or keyboard for this long */
#define ANSWER_WAIT_MS 6000 /* for the program to ask where to save once its command was chosen */
#define DEPTH_SLACK 256     /* bytes of stack: answers this much deeper than the shallowest seen come from inside a command */
#define DEPTH_SAMPLES 12    /* looks at the stack before its shallowest is trusted */
#define STEADY_LOOKS 2      /* looks in a row that must find the program idle */
#define MAX_COPIES 512

typedef BOOL(WINAPI *save_t)(void *);
typedef WCHAR *(CDECL *to_dos_t)(const char *unix_path);

enum busy { IDLE = 0, NOT_SHOWN, DIALOG_UP, NOT_ANSWERING, IN_USE, MID_COMMAND, PLAYING, RECORDING, LEARNING };

static const char *const busy_words[] = {
    "idle",
    "its main window is not shown",
    "a window of the program is waiting for an answer",
    "the program is not answering",
    "somebody is at the mouse or keyboard",
    "the program is in the middle of something",
    "sound is playing",
    "sound is being recorded, or an input is running",
    "still getting to know the program's idle state",
};

static const WCHAR *const copy_commands[] = {L"Save Copy As...", L"Save Copy As", L"Save a Copy...", L"Save a Copy As...",
                                             L"Save Copy As\x2026", NULL};

static CRITICAL_SECTION lock;
static BOOL lock_ready;
static struct shim_redirect save_a, save_w;
static BOOL install_tried, can_answer, sound_seen;
static BOOL ignore_input; /* a test on a Windows PC: whoever is at that PC's mouse and keyboard does not count */
static to_dos_t to_dos_path;

/* What is set. */
static UINT minutes, keep = 10;
static DWORD every_ms, test_seconds;
static char folder_unix[1024];
static WCHAR folder[MAX_PATH]; /* the autosave folder as a Windows path, no backslash at its end */
static DWORD last_exchange;
static BOOL exchanged;

/* Where it stands, for the menu. */
static UINT state = SHIM_AUTOSAVE_OFF;
static UINT copies;
static DWORD last_copy_at;
static BOOL have_copy;

/* When to look, and what was learned about the program. */
static HWND known_frame;
static DWORD next_due, last_look, last_copy_started, last_command_at, held_since;
static BOOL command_seen;
static int steady, failures, depth_samples;
static enum busy last_said = IDLE;
static unsigned said_while_held; /* reasons logged while one copy waits */
static BOOL stopped, seen_star, said_no_command, said_nothing_new, said_depth;
/*
 * Mouse and keyboard. Windows says when somebody last touched them, on a
 * clock that need not be this program's (under Wine it is the server's). So
 * that time is never compared with ours: it is looked at once a second, and
 * what counts is that it changed.
 */
static DWORD input_seen, input_changed_at;
static BOOL input_known, input_ever_changed, touched_by_input;

static UINT_PTR shallowest; /* the highest stack address the main window has answered from */
static unsigned long deeper;  /* how much deeper than that it answered at the last look */

/* One autosave under way. What the program's own thread reads or writes is guarded by `lock`. */
static BOOL pending; /* the command was posted: the next request for a name to save under, on that thread, is ours */
static DWORD pending_since, pending_thread;
static BOOL answered, refused;
static DWORD answered_at;
static WCHAR target[MAX_PATH * 2]; /* the file the program was told to write */
static WCHAR copy_base[MAX_PATH];  /* the sound's name as used in the copy's name */
static WCHAR copy_stamp[24];
static WCHAR copy_ext[16];

static BOOL flying;
static DWORD flying_since, flight_look, idle_without_file_since, size_steady_since;
static ULONGLONG flight_size;
static BOOL said_still_busy;

/* The folder the program itself last proposed for saving, before an autosave made it think of ours. */
static WCHAR folder_before[MAX_PATH]; /* empty: it proposed none, and Windows chose */
static char folder_before_ansi[MAX_PATH];
static BOOL folder_before_known;

/* ------------------------------------------------------------------------ */
/* Small helpers                                                              */
/* ------------------------------------------------------------------------ */

static WCHAR *wide_from(const void *string, BOOL unicode) {
    WCHAR *wide;
    int count;

    if (string == NULL) {
        return NULL;
    }
    if (unicode) {
        count = lstrlenW((const WCHAR *)string) + 1;
        wide = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)count * sizeof(WCHAR));
        if (wide != NULL) {
            memcpy(wide, string, (SIZE_T)count * sizeof(WCHAR));
        }
        return wide;
    }
    count = MultiByteToWideChar(CP_ACP, 0, (const char *)string, -1, NULL, 0);
    wide = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)(count > 0 ? count : 1) * sizeof(WCHAR));
    if (wide != NULL) {
        wide[0] = 0;
        MultiByteToWideChar(CP_ACP, 0, (const char *)string, -1, wide, count);
    }
    return wide;
}

static void release(void *memory) {
    if (memory != NULL) {
        HeapFree(GetProcessHeap(), 0, memory);
    }
}

static BOOL same_folder(const WCHAR *a, const WCHAR *b) {
    int la = lstrlenW(a), lb = lstrlenW(b);

    while (la > 3 && (a[la - 1] == '\\' || a[la - 1] == '/')) {
        la--;
    }
    while (lb > 3 && (b[lb - 1] == '\\' || b[lb - 1] == '/')) {
        lb--;
    }
    return la == lb && la > 0 && CompareStringW(LOCALE_INVARIANT, NORM_IGNORECASE, a, la, b, lb) == CSTR_EQUAL;
}

static BOOL is_folder(const WCHAR *path) {
    DWORD attributes = GetFileAttributesW(path);
    return attributes != INVALID_FILE_ATTRIBUTES && (attributes & FILE_ATTRIBUTE_DIRECTORY);
}

/* The size of a file; FALSE if it is not there. */
static BOOL file_size(const WCHAR *path, ULONGLONG *size) {
    WIN32_FILE_ATTRIBUTE_DATA data;

    if (!GetFileAttributesExW(path, GetFileExInfoStandard, &data) || (data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY)) {
        return FALSE;
    }
    *size = ((ULONGLONG)data.nFileSizeHigh << 32) | data.nFileSizeLow;
    return TRUE;
}

/* ------------------------------------------------------------------------ */
/* The copies in the folder                                                   */
/* ------------------------------------------------------------------------ */

static const WCHAR marker[] = L" (autosave ";
#define STAMP_LENGTH 19 /* 2026-12-09 14.32.05 */

/*
 * If `name` is a copy of the sound called `base`, its time stamp is written
 * to `stamp` (room for STAMP_LENGTH + 1) and where its ending starts is
 * returned; NULL otherwise.
 */
static const WCHAR *copy_of(const WCHAR *name, const WCHAR *base, WCHAR *stamp) {
    int base_length = lstrlenW(base), marker_length = lstrlenW(marker);
    const WCHAR *at;

    if (lstrlenW(name) < base_length + marker_length + STAMP_LENGTH + 1) {
        return NULL;
    }
    if (CompareStringW(LOCALE_INVARIANT, NORM_IGNORECASE, name, base_length, base, base_length) != CSTR_EQUAL) {
        return NULL;
    }
    if (memcmp(name + base_length, marker, (size_t)marker_length * sizeof(WCHAR)) != 0) {
        return NULL;
    }
    at = name + base_length + marker_length;
    if (at[STAMP_LENGTH] != ')') {
        return NULL;
    }
    memcpy(stamp, at, STAMP_LENGTH * sizeof(WCHAR));
    stamp[STAMP_LENGTH] = 0;
    return at + STAMP_LENGTH + 1;
}

/* Every file in the folder that belongs to the copy of `base` made at `stamp` (the sound, and what the program wrote beside it). */
static void delete_copy(const WCHAR *base, const WCHAR *stamp) {
    WCHAR pattern[MAX_PATH * 2], full[MAX_PATH * 2], found_stamp[STAMP_LENGTH + 1];
    WIN32_FIND_DATAW found;
    HANDLE search;

    if (lstrlenW(folder) + lstrlenW(base) + 40 > (int)ARRAYSIZE(pattern)) {
        return;
    }
    wsprintfW(pattern, L"%s\\%s%s%s)*", folder, base, marker, stamp);
    search = FindFirstFileW(pattern, &found);
    if (search == INVALID_HANDLE_VALUE) {
        return;
    }
    do {
        if ((found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || copy_of(found.cFileName, base, found_stamp) == NULL ||
            lstrcmpW(found_stamp, stamp) != 0) {
            continue;
        }
        if (lstrlenW(folder) + lstrlenW(found.cFileName) + 2 > (int)ARRAYSIZE(full)) {
            continue;
        }
        wsprintfW(full, L"%s\\%s", folder, found.cFileName);
        DeleteFileW(full);
    } while (FindNextFileW(search, &found));
    FindClose(search);
}

/* The time stamps of the copies of `base`, newest first. Returns how many. */
static int copies_of(const WCHAR *base, WCHAR stamps[][STAMP_LENGTH + 1], int room) {
    WCHAR pattern[MAX_PATH * 2], stamp[STAMP_LENGTH + 1];
    WIN32_FIND_DATAW found;
    HANDLE search;
    int count = 0, i, j;

    if (lstrlenW(folder) + lstrlenW(base) + 20 > (int)ARRAYSIZE(pattern)) {
        return 0;
    }
    wsprintfW(pattern, L"%s\\%s%s*", folder, base, marker);
    search = FindFirstFileW(pattern, &found);
    if (search == INVALID_HANDLE_VALUE) {
        return 0;
    }
    do {
        if ((found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) || copy_of(found.cFileName, base, stamp) == NULL) {
            continue;
        }
        for (i = 0; i < count && lstrcmpW(stamps[i], stamp) != 0; i++) {
        }
        if (i < count || count >= room) {
            continue; /* another file of a copy already counted */
        }
        /* Kept in order, newest first: the stamps sort as text. */
        for (i = 0; i < count && lstrcmpW(stamps[i], stamp) > 0; i++) {
        }
        for (j = count; j > i; j--) {
            lstrcpyW(stamps[j], stamps[j - 1]);
        }
        lstrcpyW(stamps[i], stamp);
        count++;
    } while (FindNextFileW(search, &found));
    FindClose(search);
    return count;
}

/* Are two files the same, byte for byte? Large ones are not compared (and count as different). */
static BOOL same_files(const WCHAR *one, const WCHAR *other) {
    static BYTE a[65536], b[65536];
    ULONGLONG size_one, size_other;
    HANDLE first, second;
    BOOL same = TRUE;

    if (!file_size(one, &size_one) || !file_size(other, &size_other) || size_one != size_other ||
        size_one > ((ULONGLONG)64 << 20)) {
        /* Not compared above 64 MB: reading two such files would hold up the menus for seconds. Both are kept. */
        return FALSE;
    }
    first = CreateFileW(one, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    second = CreateFileW(other, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_EXISTING, 0, NULL);
    if (first == INVALID_HANDLE_VALUE || second == INVALID_HANDLE_VALUE) {
        same = FALSE;
    }
    while (same) {
        DWORD got_a = 0, got_b = 0;
        if (!ReadFile(first, a, sizeof(a), &got_a, NULL) || !ReadFile(second, b, sizeof(b), &got_b, NULL) || got_a != got_b) {
            same = FALSE;
        } else if (got_a == 0) {
            break;
        } else if (memcmp(a, b, got_a) != 0) {
            same = FALSE;
        }
    }
    if (first != INVALID_HANDLE_VALUE) {
        CloseHandle(first);
    }
    if (second != INVALID_HANDLE_VALUE) {
        CloseHandle(second);
    }
    return same;
}

/*
 * After a copy was written. If it is the same as the copy before it, it is
 * dropped. Otherwise the oldest copies of this sound beyond `keep` go.
 * Returns how many copies of this sound there are now; `kept` says whether
 * the new one stayed.
 */
static int tidy_copies(BOOL *kept) {
    static WCHAR stamps[MAX_COPIES][STAMP_LENGTH + 1];
    WCHAR before[MAX_PATH * 2];
    int count = copies_of(copy_base, stamps, MAX_COPIES), i;

    *kept = TRUE;
    if (count >= 2 && lstrcmpW(stamps[0], copy_stamp) == 0 &&
        lstrlenW(folder) + lstrlenW(copy_base) + 60 < (int)ARRAYSIZE(before)) {
        wsprintfW(before, L"%s\\%s%s%s)%s", folder, copy_base, marker, stamps[1], copy_ext);
        if (same_files(target, before)) {
            delete_copy(copy_base, copy_stamp);
            *kept = FALSE;
            return count - 1;
        }
    }
    for (i = (int)keep; i < count; i++) {
        delete_copy(copy_base, stamps[i]);
    }
    return count < (int)keep ? count : (int)keep;
}

/* ------------------------------------------------------------------------ */
/* Answering the program when it asks where to save                           */
/* ------------------------------------------------------------------------ */

/* The ending for the copy: that of the proposed name, else of the chosen file type, else the program's usual one. */
static void choose_ending(const OPENFILENAMEW *ofn, BOOL unicode, const WCHAR *proposed_name, WCHAR *ending, int room) {
    const WCHAR *dot = proposed_name ? wcsrchr(proposed_name, '.') : NULL;
    WCHAR *wide;
    int i;

    ending[0] = 0;
    if (dot != NULL && dot[1] != 0 && lstrlenW(dot) < room && lstrlenW(dot) <= 9) {
        lstrcpyW(ending, dot);
    }
    if (ending[0] == 0 && ofn->lpstrFilter != NULL && ofn->nFilterIndex > 0) {
        /* Pairs of strings, description then patterns; the chosen pair's first pattern, "*.wav". */
        const void *at = ofn->lpstrFilter;
        DWORD pair;
        for (pair = 1; pair < ofn->nFilterIndex; pair++) {
            for (i = 0; i < 2; i++) {
                if (unicode ? *(const WCHAR *)at == 0 : *(const char *)at == 0) {
                    at = NULL;
                    break;
                }
                at = unicode ? (const void *)((const WCHAR *)at + lstrlenW((const WCHAR *)at) + 1)
                             : (const void *)((const char *)at + strlen((const char *)at) + 1);
            }
            if (at == NULL) {
                break;
            }
        }
        if (at != NULL && !(unicode ? *(const WCHAR *)at == 0 : *(const char *)at == 0)) {
            at = unicode ? (const void *)((const WCHAR *)at + lstrlenW((const WCHAR *)at) + 1)
                         : (const void *)((const char *)at + strlen((const char *)at) + 1);
            wide = wide_from(at, unicode);
            if (wide != NULL && wide[0] == '*' && wide[1] == '.') {
                for (i = 0; wide[1 + i] != 0 && wide[1 + i] != ';' && wide[1 + i] != '*' && wide[1 + i] != '?' && i < room - 1 && i < 9;
                     i++) {
                    ending[i] = wide[1 + i];
                }
                ending[i] = 0;
                if (i < 2 || (wide[1 + i] != 0 && wide[1 + i] != ';')) {
                    ending[0] = 0; /* "*.*" and the like say nothing */
                }
            }
            release(wide);
        }
    }
    if (ending[0] == 0 && ofn->lpstrDefExt != NULL) {
        wide = wide_from(ofn->lpstrDefExt, unicode);
        if (wide != NULL && wide[0] != 0 && lstrlenW(wide) < room - 1 && lstrlenW(wide) <= 8) {
            ending[0] = '.';
            lstrcpyW(ending + 1, wide);
        }
        release(wide);
    }
}

/* Puts a path into the program's buffer in the program's kind of text. FALSE if it does not fit or cannot be written that way. */
static BOOL put_path(OPENFILENAMEW *ofn, BOOL unicode, const WCHAR *path) {
    int length = lstrlenW(path);

    if (unicode) {
        if ((DWORD)length + 2 > ofn->nMaxFile) {
            return FALSE;
        }
        memcpy(ofn->lpstrFile, path, ((size_t)length + 1) * sizeof(WCHAR));
        ofn->lpstrFile[length + 1] = 0;
    } else {
        char *buffer = (char *)ofn->lpstrFile;
        BOOL lossy = FALSE;
        int needed = WideCharToMultiByte(CP_ACP, WC_NO_BEST_FIT_CHARS, path, -1, NULL, 0, NULL, &lossy);
        if (lossy || needed <= 0 || (DWORD)needed + 1 > ofn->nMaxFile) {
            return FALSE;
        }
        WideCharToMultiByte(CP_ACP, 0, path, -1, buffer, (int)ofn->nMaxFile, NULL, NULL);
        buffer[needed] = 0;
    }
    return TRUE;
}

/* Where the name and its ending start, and the name alone where the program asked for it. */
static void put_offsets(OPENFILENAMEW *ofn, BOOL unicode) {
    if (unicode) {
        WCHAR *start = ofn->lpstrFile, *name = wcsrchr(start, '\\'), *dot;
        name = name ? name + 1 : start;
        dot = wcsrchr(name, '.');
        ofn->nFileOffset = (WORD)(name - start);
        ofn->nFileExtension = dot ? (WORD)(dot + 1 - start) : 0;
        if (ofn->lpstrFileTitle != NULL && ofn->nMaxFileTitle > 0) {
            lstrcpynW(ofn->lpstrFileTitle, name, (int)ofn->nMaxFileTitle);
        }
    } else {
        OPENFILENAMEA *ansi = (OPENFILENAMEA *)ofn;
        char *start = ansi->lpstrFile, *name = strrchr(start, '\\'), *dot;
        name = name ? name + 1 : start;
        dot = strrchr(name, '.');
        ansi->nFileOffset = (WORD)(name - start);
        ansi->nFileExtension = dot ? (WORD)(dot + 1 - start) : 0;
        if (ansi->lpstrFileTitle != NULL && ansi->nMaxFileTitle > 0) {
            lstrcpynA(ansi->lpstrFileTitle, name, (int)ansi->nMaxFileTitle);
        }
    }
}

/* Remembers the folder the program proposes for saving, unless it is ours. */
static void note_folder(const OPENFILENAMEW *ofn, BOOL unicode) {
    WCHAR *proposed = wide_from(ofn->lpstrInitialDir, unicode);

    if (proposed == NULL || proposed[0] == 0) {
        folder_before[0] = 0;
        folder_before_ansi[0] = 0;
        folder_before_known = TRUE;
    } else if (lstrlenW(proposed) < MAX_PATH && !same_folder(proposed, folder)) {
        lstrcpyW(folder_before, proposed);
        folder_before_known =
            WideCharToMultiByte(CP_ACP, 0, proposed, -1, folder_before_ansi, sizeof(folder_before_ansi), NULL, NULL) != 0;
    }
    release(proposed);
}

/* Fills in the answer: a new file in the autosave folder, named after what the program proposed. */
static BOOL fill_answer(OPENFILENAMEW *ofn, BOOL unicode) {
    WCHAR base[96], ending[16], path[MAX_PATH * 2], folder_short[MAX_PATH];
    WCHAR *proposed = wide_from(ofn->lpstrFile, unicode);
    const WCHAR *name = proposed, *slash, *dot, *where = folder;
    SYSTEMTIME now;
    BOOL ok = FALSE;
    int i, length, tries;

    if (proposed != NULL) {
        slash = wcsrchr(proposed, '\\');
        if (slash == NULL || (wcsrchr(proposed, '/') != NULL && wcsrchr(proposed, '/') > slash)) {
            slash = wcsrchr(proposed, '/');
        }
        name = slash ? slash + 1 : proposed;
    }
    choose_ending(ofn, unicode, name, ending, ARRAYSIZE(ending));

    /* The sound's name without its ending, with nothing in it a file name cannot hold. */
    dot = name ? wcsrchr(name, '.') : NULL;
    length = name ? (dot && dot != name ? (int)(dot - name) : lstrlenW(name)) : 0;
    if (length > (int)ARRAYSIZE(base) - 1) {
        length = (int)ARRAYSIZE(base) - 1;
    }
    for (i = 0; i < length; i++) {
        WCHAR c = name[i];
        base[i] = (c < 0x20 || wcschr(L"\\/:*?\"<>|", c) != NULL) ? '_' : c;
    }
    while (i > 0 && (base[i - 1] == ' ' || base[i - 1] == '.')) {
        i--;
    }
    base[i] = 0;
    if (base[0] == 0) {
        lstrcpyW(base, L"Untitled");
    }

    GetLocalTime(&now);
    wsprintfW(copy_stamp, L"%04u-%02u-%02u %02u.%02u.%02u", now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute,
              now.wSecond);

    /*
     * A program that works in the old character set cannot be told a name
     * outside it. The folder is then given in the short form Windows keeps
     * for that, and a name that will not go is replaced.
     */
    for (tries = 0; tries < 3 && !ok; tries++) {
        if (tries == 1) {
            DWORD n = GetShortPathNameW(folder, folder_short, ARRAYSIZE(folder_short));
            if (n == 0 || n >= ARRAYSIZE(folder_short)) {
                continue;
            }
            where = folder_short;
        } else if (tries == 2) {
            lstrcpyW(base, L"Sound");
        }
        if (lstrlenW(where) + lstrlenW(base) + lstrlenW(ending) + 40 > (int)ARRAYSIZE(path)) {
            continue;
        }
        wsprintfW(path, L"%s\\%s%s%s)%s", where, base, marker, copy_stamp, ending);
        ok = put_path(ofn, unicode, path);
    }
    if (ok) {
        put_offsets(ofn, unicode);
        ofn->Flags &= ~(DWORD)(OFN_READONLY | OFN_EXTENSIONDIFFERENT);
        /* Kept under the folder's own name, which is what the copies are looked for under. */
        lstrcpyW(copy_base, base);
        lstrcpyW(copy_ext, ending);
        wsprintfW(target, L"%s\\%s%s%s)%s", folder, base, marker, copy_stamp, ending);
    }
    release(proposed);
    return ok;
}

/* Runs Wine's own function: the Windows save window. */
static BOOL windows_save_window(struct shim_redirect *redirect, void *ofn_any, BOOL unicode) {
    OPENFILENAMEW *ofn = (OPENFILENAMEW *)ofn_any;
    const void *given = NULL;
    BOOL pointed_back = FALSE, result;

    /*
     * A program remembers where it last saved. After an autosave that is our
     * folder, and its next save window would open there. It is opened in the
     * folder the program had in mind before instead.
     */
    if (ofn != NULL && ofn->lStructSize >= 76 && folder[0] != 0 && !shim_inside_original()) {
        WCHAR *proposed = wide_from(ofn->lpstrInitialDir, unicode);
        if (proposed != NULL && proposed[0] != 0 && same_folder(proposed, folder) && folder_before_known) {
            given = ofn->lpstrInitialDir;
            ofn->lpstrInitialDir = folder_before[0] == 0 ? NULL
                                   : unicode             ? folder_before
                                                         : (const WCHAR *)(const void *)folder_before_ansi;
            pointed_back = TRUE;
            shim_log("a save window was about to open in the autosave folder; it opens where it would have before instead");
        } else {
            note_folder(ofn, unicode);
        }
        release(proposed);
    }
    shim_original_begin(redirect);
    result = ((save_t)(void *)redirect->target)(ofn_any);
    shim_original_end(redirect);
    if (pointed_back) {
        ofn->lpstrInitialDir = (const WCHAR *)given;
    }
    return result;
}

static BOOL answer_save(void *ofn_any, BOOL unicode) {
    OPENFILENAMEW *ofn = (OPENFILENAMEW *)ofn_any;
    struct shim_redirect *redirect = unicode ? &save_w : &save_a;
    BOOL ours = FALSE, ok;

    if (lock_ready && !shim_inside_original()) {
        EnterCriticalSection(&lock);
        if (pending && GetCurrentThreadId() == pending_thread && GetTickCount() - pending_since <= ANSWER_WAIT_MS) {
            ours = TRUE; /* `pending` stays until the answer is set below, so a look in between sees neither gone */
        }
        LeaveCriticalSection(&lock);
    }
    if (!ours) {
        return windows_save_window(redirect, ofn_any, unicode);
    }

    ok = ofn != NULL && ofn->lStructSize >= 76 && ofn->lpstrFile != NULL && ofn->nMaxFile >= 16 && folder[0] != 0;
    if (ok) {
        note_folder(ofn, unicode);
        /* For problem reports: how the program asks. Never which name or folder. */
        shim_log("autosave: the program asked where to save (flags %08lx, file type %lu, room for %lu characters, %s, %s%s%s)",
                 (unsigned long)ofn->Flags, (unsigned long)ofn->nFilterIndex, (unsigned long)ofn->nMaxFile,
                 (unicode ? ofn->lpstrFile[0] != 0 : ((const char *)ofn->lpstrFile)[0] != 0) ? "it proposes a name" : "it proposes no name",
                 ofn->lpstrInitialDir != NULL ? "and a folder" : "and no folder",
                 (ofn->Flags & OFN_ENABLEHOOK) ? ", it watches its own save window" : "",
                 (ofn->Flags & (OFN_ENABLETEMPLATE | OFN_ENABLETEMPLATEHANDLE)) ? ", with controls of its own" : "");
        ok = fill_answer(ofn, unicode);
    }
    EnterCriticalSection(&lock);
    pending = FALSE;
    answered = ok;
    refused = !ok;
    answered_at = GetTickCount();
    LeaveCriticalSection(&lock);
    return ok; /* FALSE reads as "cancelled" to the program: nothing is saved, no window shows */
}

static BOOL WINAPI save_file_a(OPENFILENAMEA *ofn) {
    return answer_save(ofn, FALSE);
}

static BOOL WINAPI save_file_w(OPENFILENAMEW *ofn) {
    return answer_save(ofn, TRUE);
}

/* ------------------------------------------------------------------------ */
/* Settings                                                                   */
/* ------------------------------------------------------------------------ */

/* The jumps are only written once autosave is switched on: who never uses it runs without them. */
static void install_once(void) {
    HMODULE kernel = GetModuleHandleA("kernel32.dll"), dialogs;

    if (install_tried) {
        return;
    }
    install_tried = TRUE;
    to_dos_path = (to_dos_t)(void *)GetProcAddress(kernel, "wine_get_dos_file_name");
    dialogs = shim_redirect_available() ? LoadLibraryA("comdlg32.dll") : NULL;
    if (dialogs != NULL) {
        shim_redirect_install(&save_a, (void *)GetProcAddress(dialogs, "GetSaveFileNameA"), (void *)save_file_a);
        shim_redirect_install(&save_w, (void *)GetProcAddress(dialogs, "GetSaveFileNameW"), (void *)save_file_w);
    }
    can_answer = save_a.active && save_w.active;
    sound_seen = can_answer && sound_watch_install();
    shim_log("autosave: %s", !can_answer   ? "not possible here (the program's request for a name to save under cannot be answered)"
                             : !sound_seen ? "not possible here (it cannot be told when sound is playing or being recorded)"
                                           : "ready");
}

/* The folder as a Windows path. The Mac half has made it. */
static void take_folder(const char *unix_path) {
    WCHAR *path;

    if (strcmp(unix_path, folder_unix) == 0 && folder[0] != 0) {
        return;
    }
    folder[0] = 0;
    lstrcpynA(folder_unix, unix_path, sizeof(folder_unix));
    path = (to_dos_path != NULL && unix_path[0] != 0) ? to_dos_path(unix_path) : NULL;
    if (path == NULL) {
        return;
    }
    if (path[0] == '\\' && path[1] == '?' && path[2] == '?' && path[3] == '\\') {
        memmove(path, path + 4, ((size_t)lstrlenW(path + 4) + 1) * sizeof(WCHAR)); /* "\??\Z:\x" -> "Z:\x" */
    }
    if (lstrlenW(path) < MAX_PATH - 1 && is_folder(path)) {
        lstrcpyW(folder, path);
    }
    release(path);
}

/* Tells the Mac half where things stand and hears what is set. */
static void exchange(DWORD now) {
    UINT before = minutes;
    char path[1024];

    path[0] = 0;
    if (shim_has_mac_half()) {
        struct shim_autosave call;
        memset(&call, 0, sizeof(call));
        call.state = state;
        call.copies = copies;
        call.last_age = have_copy ? (now - last_copy_at) / 1000 : 0xFFFFFFFFu;
        call.folder = (uint32_t)(UINT_PTR)path;
        call.capacity = sizeof(path) - 1;
        if (shim_unix_call(SHIM_CALL_AUTOSAVE, &call) != 0) {
            return;
        }
        path[call.length < sizeof(path) ? call.length : 0] = 0;
        minutes = call.minutes;
        keep = call.keep >= 1 && call.keep <= MAX_COPIES ? call.keep : 10;
    } else {
        /* Without a Mac half (a test on a Windows PC): a folder and a number of seconds from the environment. */
        WCHAR wide[MAX_PATH];
        if (test_seconds == 0 || GetEnvironmentVariableW(L"AUDITIONM_TEST_AUTOSAVE_DIR", wide, MAX_PATH) == 0 ||
            lstrlenW(wide) >= MAX_PATH) {
            return;
        }
        minutes = 1;
        ignore_input = TRUE;
        keep = GetEnvironmentVariableA("AUDITIONM_TEST_AUTOSAVE_KEEP", path, sizeof(path)) > 0 ? (UINT)atoi(path) : 10;
        if (keep < 1) {
            keep = 10;
        }
        if (is_folder(wide)) {
            lstrcpyW(folder, wide);
        }
    }
    exchanged = TRUE;
    every_ms = test_seconds != 0 ? test_seconds * 1000 : minutes * 60000;

    if (minutes != 0) {
        install_once();
        if (shim_has_mac_half()) {
            take_folder(path);
        }
    }
    if (minutes != before) {
        if (minutes == 0) {
            shim_log("autosave: switched off");
            state = SHIM_AUTOSAVE_OFF;
        } else {
            shim_log("autosave: every %u minutes, %u copies of a sound kept", minutes, keep);
            /* Chosen anew: a fresh start, also after it had given up. The first copy comes sooner, to show it works. */
            stopped = FALSE;
            failures = 0;
            next_due = now + (every_ms < 60000 ? every_ms : 60000);
            state = SHIM_AUTOSAVE_WATCHING;
            said_no_command = said_nothing_new = FALSE;
        }
    }
}

/* ------------------------------------------------------------------------ */
/* Is the program idle, and is there something to copy?                        */
/* ------------------------------------------------------------------------ */

/* Once a second: has anybody touched mouse or keyboard since the last look? */
static void watch_input(DWORD now) {
    LASTINPUTINFO input;

    input.cbSize = sizeof(input);
    if (ignore_input || !GetLastInputInfo(&input)) {
        input_known = FALSE;
        return;
    }
    if (input_known && input.dwTime != input_seen) {
        input_changed_at = now;
        input_ever_changed = TRUE;
        touched_by_input = TRUE;
    }
    input_seen = input.dwTime;
    input_known = TRUE;
}

static enum busy how_busy(HWND frame, DWORD now) {
    DWORD thread = GetWindowThreadProcessId(frame, NULL);
    GUITHREADINFO gui;
    UINT_PTR depth;
    int sound;

    watch_input(now);
    if (!IsWindowVisible(frame)) {
        return NOT_SHOWN;
    }
    if (!IsWindowEnabled(frame)) {
        return DIALOG_UP;
    }
    /* Asked at every look, also when no copy is due, so its idle state is known by the time one is. */
    depth = shim_frame_depth();
    if (depth == 0) {
        return NOT_ANSWERING;
    }
    if (depth > shallowest) {
        shallowest = depth;
    }
    deeper = (unsigned long)(shallowest - depth);
    if (depth_samples < DEPTH_SAMPLES) {
        depth_samples++;
        return LEARNING;
    }
    if (shallowest - depth > DEPTH_SLACK) {
        if (!said_depth && next_due != 0 && (LONG)(now - next_due) > 120000) {
            said_depth = TRUE; /* for problem reports: was it really busy for two minutes, or is the measure off? */
            shim_log("autosave: the program has answered from %lu bytes deeper than its shallowest for two minutes",
                     (unsigned long)(shallowest - depth));
        }
        return MID_COMMAND;
    }
    memset(&gui, 0, sizeof(gui));
    gui.cbSize = sizeof(gui);
    if (GetGUIThreadInfo(thread, &gui) &&
        ((gui.flags & (GUI_INMENUMODE | GUI_INMOVESIZE | GUI_POPUPMENUMODE | GUI_SYSTEMMENUMODE)) || gui.hwndCapture != NULL)) {
        return MID_COMMAND;
    }
    if (input_ever_changed && now - input_changed_at < INPUT_QUIET_MS) {
        return IN_USE;
    }
    if (command_seen && now - last_command_at < INPUT_QUIET_MS) {
        return IN_USE;
    }
    sound = sound_busy(now);
    if (sound != 0) {
        return sound == 2 ? RECORDING : PLAYING;
    }
    return IDLE;
}

/* Has anybody done anything since the last copy was started? When that cannot be told, yes. */
static BOOL touched_since_last_copy(void) {
    if (command_seen && (LONG)(last_command_at - last_copy_started) > 0) {
        return TRUE;
    }
    return touched_by_input || !input_known;
}

/* The menu of the menu bar that holds a command; -1 if none does. */
static int menu_holding(HMENU bar, UINT command) {
    int count = GetMenuItemCount(bar), i;

    for (i = 0; i < count; i++) {
        HMENU popup = GetSubMenu(bar, i);
        if (popup != NULL && GetMenuState(popup, command, MF_BYCOMMAND) != (UINT)-1) {
            return i;
        }
    }
    return -1;
}

/* Is the first item of the program's Edit menu, its Undo, available? FALSE in `known` if there is no telling. */
static BOOL can_undo(HMENU bar, BOOL *known) {
    int count = GetMenuItemCount(bar), i;

    *known = FALSE;
    for (i = 0; i < count; i++) {
        WCHAR title[64], plain[64];
        HMENU popup = GetSubMenu(bar, i);
        int from, to = 0;
        UINT item;

        if (popup == NULL || GetMenuStringW(bar, (UINT)i, title, ARRAYSIZE(title), MF_BYPOSITION) <= 0) {
            continue;
        }
        for (from = 0; title[from] != 0; from++) {
            if (title[from] != '&') {
                plain[to++] = title[from];
            }
        }
        plain[to] = 0;
        if (lstrcmpiW(plain, L"Edit") != 0) {
            continue;
        }
        shim_announce_menu((UINT)i);
        item = GetMenuState(popup, 0, MF_BYPOSITION);
        if (item == (UINT)-1 || (item & (MF_SEPARATOR | MF_POPUP))) {
            return FALSE;
        }
        *known = TRUE;
        return !(item & (MF_GRAYED | MF_DISABLED));
    }
    return FALSE;
}

/* ------------------------------------------------------------------------ */
/* One autosave                                                               */
/* ------------------------------------------------------------------------ */

static DWORD WINAPI tell_thread(void *unused) {
    (void)unused;
    MessageBoxW(NULL,
                L"Autosave has stopped: Audition did not take the automatic Save Copy As the way AuditionM expects, "
                L"so no copies are being made.\n\nYour work is not affected. Choosing a time under AuditionM > Autosave "
                L"again makes it try once more, and a problem report from the AuditionM menu shows what went wrong.",
                L"AuditionM", MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND | MB_TOPMOST);
    return 0;
}

static void failed(const char *what, BOOL for_good, DWORD now) {
    flying = FALSE;
    failures++;
    next_due = now + every_ms;
    if (for_good || failures >= 3) {
        stopped = TRUE;
        state = SHIM_AUTOSAVE_STOPPED;
        shim_log("autosave: %s; it has stopped for this run", what);
        if (test_seconds == 0) {
            HANDLE thread = CreateThread(NULL, 0, tell_thread, NULL, 0, NULL);
            if (thread != NULL) {
                CloseHandle(thread);
            }
        }
    } else {
        state = SHIM_AUTOSAVE_WATCHING;
        shim_log("autosave: %s (try %d of 3)", what, failures);
    }
}

static void begin(HWND frame, UINT command, DWORD now) {
    EnterCriticalSection(&lock);
    pending = TRUE;
    pending_since = now;
    pending_thread = GetWindowThreadProcessId(frame, NULL);
    answered = refused = FALSE;
    LeaveCriticalSection(&lock);
    last_copy_started = now;
    touched_by_input = FALSE;
    flying = TRUE;
    flying_since = now;
    flight_look = idle_without_file_since = size_steady_since = 0;
    flight_size = 0;
    said_still_busy = FALSE;
    if (!PostMessageW(frame, WM_COMMAND, MAKEWPARAM(command, 0), 0)) {
        EnterCriticalSection(&lock);
        pending = FALSE;
        LeaveCriticalSection(&lock);
        failed("the program's Save Copy As could not be chosen", FALSE, now);
        return;
    }
    shim_log("autosave: choosing the program's own Save Copy As (it answers from %lu bytes below its shallowest)", deeper);
}

/* Follows an autosave from the command to the finished file. */
static void follow(HWND frame, DWORD now) {
    BOOL was_pending, was_answered, was_refused, back_idle;
    ULONGLONG size = 0;
    UINT_PTR depth;
    DWORD since;

    EnterCriticalSection(&lock);
    was_pending = pending;
    if (was_pending && now - flying_since > ANSWER_WAIT_MS) {
        pending = FALSE; /* from here on a request for a name is the person's own again */
    }
    was_answered = answered;
    was_refused = refused;
    since = answered_at;
    LeaveCriticalSection(&lock);

    if (was_pending) {
        if (now - flying_since > ANSWER_WAIT_MS) {
            if (frame != NULL && !IsWindowEnabled(frame)) {
                failed("after its Save Copy As was chosen the program showed a window of its own instead of asking where to save",
                       TRUE, now);
            } else {
                failed("the program did not ask where to save after its Save Copy As was chosen", FALSE, now);
            }
        }
        return;
    }
    if (was_refused || !was_answered) {
        failed("the program made no room for the name of the copy", FALSE, now);
        return;
    }
    if (now - flight_look < 300) {
        return;
    }
    flight_look = now;

    /* The program is writing. Done when it is back in its outermost loop and the file is there and no longer growing. */
    depth = frame != NULL && IsWindowEnabled(frame) ? shim_frame_depth() : 0;
    back_idle = depth != 0 && shallowest - depth <= DEPTH_SLACK;
    if (depth > shallowest) {
        shallowest = depth;
    }
    if (!back_idle) {
        idle_without_file_since = 0;
        if (!said_still_busy && now - since > 30000) {
            said_still_busy = TRUE;
            shim_log("autosave: the program is still busy half a minute after Save Copy As (a long sound, or a window of its own)");
        }
        return;
    }
    if (!file_size(target, &size)) {
        if (idle_without_file_since == 0) {
            idle_without_file_since = now;
        } else if (now - idle_without_file_since > 3000) {
            failed("the program went back to idle without having written the copy", FALSE, now);
        }
        return;
    }
    if (size != flight_size || size_steady_since == 0) {
        flight_size = size;
        size_steady_since = now;
        return;
    }
    if (now - size_steady_since < 800) {
        return;
    }
    {
        DWORD took = size_steady_since - flying_since; /* until the file was first seen whole */
        BOOL kept;
        int count = tidy_copies(&kept);

        flying = FALSE;
        failures = 0;
        have_copy = TRUE;
        last_copy_at = now;
        state = SHIM_AUTOSAVE_WATCHING;
        /* A sound that takes long to write is copied less often: never more than a twentieth of the time. */
        next_due = now + (took > 2000 && took * 20 > every_ms ? took * 20 : every_ms);
        if (kept) {
            copies++;
            shim_log("autosave: a copy was saved (%lu KB in %lu.%lu s); copies of this sound in the folder: %d",
                     (unsigned long)(size / 1024), (unsigned long)(took / 1000), (unsigned long)(took % 1000 / 100), count);
        } else {
            shim_log("autosave: the copy was the same as the one before it and was not kept (%lu KB in %lu.%lu s)",
                     (unsigned long)(size / 1024), (unsigned long)(took / 1000), (unsigned long)(took % 1000 / 100));
        }
    }
}

/* ------------------------------------------------------------------------ */
/* From the shim's own thread                                                 */
/* ------------------------------------------------------------------------ */

void autosave_note_activity(void) {
    last_command_at = GetTickCount();
    command_seen = TRUE;
}

void autosave_install(void) {
    char value[16];

    InitializeCriticalSection(&lock);
    lock_ready = TRUE;
    /* For tests: copies every so many seconds instead of minutes, and no message window. */
    if (GetEnvironmentVariableA("AUDITIONM_TEST_AUTOSAVE_SECONDS", value, sizeof(value)) > 0 && atoi(value) > 0) {
        test_seconds = (DWORD)atoi(value);
    }
}

void autosave_tick(HWND frame, DWORD attached_at) {
    DWORD now = GetTickCount();
    enum busy busy;
    HMENU bar;
    UINT command = 0;
    WCHAR title[512];
    BOOL star, undo_known = FALSE, undo, something_new;
    int i, menu;

    if (!lock_ready) {
        return;
    }
    if (!exchanged || now - last_exchange >= SETTINGS_EVERY_MS) {
        last_exchange = now;
        exchange(now);
    }
    if (flying) {
        follow(frame, now);
        return;
    }
    if (minutes == 0 || stopped) {
        return;
    }
    if (!can_answer || !sound_seen || folder[0] == 0) {
        state = SHIM_AUTOSAVE_UNAVAILABLE;
        return;
    }
    if (frame == NULL) {
        return;
    }
    if (frame != known_frame) {
        /* A new main window: what was learned about the old one's thread does not hold. */
        known_frame = frame;
        shallowest = 0;
        depth_samples = 0;
        steady = 0;
        last_copy_started = now;
    }
    if (now - attached_at < (test_seconds != 0 ? 3000 : SETTLE_MS) || now - last_look < LOOK_EVERY_MS) {
        return;
    }
    last_look = now;

    busy = how_busy(frame, now);
    if ((LONG)(now - next_due) < 0) {
        steady = 0;
        return; /* not due; the look was for getting to know the program */
    }
    if (busy != IDLE) {
        steady = 0;
        state = SHIM_AUTOSAVE_HELD;
        if (held_since == 0) {
            held_since = now;
        }
        if (busy != last_said && busy != LEARNING && busy != IN_USE && said_while_held < 4) {
            last_said = busy; /* said when the reason changes, not at every look, and a few times a wait at most */
            said_while_held++;
            if (busy == MID_COMMAND) {
                shim_log("autosave: a copy is due; waiting because %s (it answers from %lu bytes deeper on its stack than when idle)",
                         busy_words[busy], deeper);
            } else {
                shim_log("autosave: a copy is due; waiting because %s", busy_words[busy]);
            }
        }
        return;
    }
    if (++steady < STEADY_LOOKS) {
        return;
    }
    steady = 0;
    held_since = 0;
    last_said = IDLE;
    said_while_held = 0;

    /* Idle. Is there a command to copy with, and something new to copy? */
    bar = GetMenu(frame);
    for (i = 0; bar != NULL && copy_commands[i] != NULL && command == 0; i++) {
        command = shim_command_titled(bar, copy_commands[i]);
    }
    menu = command != 0 ? menu_holding(bar, command) : -1;
    if (command == 0 || menu < 0) {
        state = SHIM_AUTOSAVE_NO_COMMAND;
        if (!said_no_command) {
            said_no_command = TRUE;
            shim_log("autosave: this view of the program has no Save Copy As command; nothing is copied while it shows");
        }
        next_due = now + 5000; /* look again soon: the program may change its menus with its view */
        return;
    }
    said_no_command = FALSE;
    state = SHIM_AUTOSAVE_WATCHING;

    /* Read without sending the window a message: it may have become busy since the look above. */
    InternalGetWindowText(frame, title, ARRAYSIZE(title));
    star = wcschr(title, '*') != NULL;
    if (star) {
        seen_star = TRUE;
    }
    undo = can_undo(bar, &undo_known);
    something_new = touched_since_last_copy() && (seen_star ? star : (undo_known ? undo : TRUE));
    if (something_new) {
        shim_announce_menu((UINT)menu);
        something_new = !(GetMenuState(bar, command, MF_BYCOMMAND) & (MF_GRAYED | MF_DISABLED));
    }
    if (!something_new) {
        if (!said_nothing_new) {
            said_nothing_new = TRUE;
            shim_log("autosave: a copy is due, but nothing was changed since the last one (or nothing is open)");
        }
        next_due = now + 5000;
        return;
    }
    said_nothing_new = FALSE;
    said_depth = FALSE;
    begin(frame, command, now);
}
