/*
 * AuditionM in-app shim, Windows half: files handed over from outside.
 *
 * When a sound is double-clicked in Finder, or dropped on the app, while the
 * program is already running, the app writes a small request file into a
 * folder (AUDITIONM_OPEN_REQUESTS). This file picks the requests up and has
 * the running program open each file in the program's own way, whichever of
 * these it offers:
 *
 *  1. Its Open command. The command is chosen for it, and when the program
 *     then asks Windows for a file to open, the answer is the file from the
 *     request instead of a file window (see openfile.c).
 *  2. Dropping. A program that takes files dragged onto its window is sent
 *     what it would be sent for a file dropped there.
 *
 * A session file (.ses) goes to an "Open Session..." command if the menu bar
 * has one, a sound to "Open..." in the first menu, or to "Import..." there
 * when the first menu has no Open. Whatever has no command is dropped. One
 * file at a time, and only while the main window is not busy with a dialog or
 * with loading.
 *
 * A request file holds Windows paths, one per line, in UTF-8. Its name ends
 * in .txt; the writer makes it under another name and renames it, so a
 * half-written request is never read.
 *
 * A line that starts with "!" is not a file but something to do:
 * "!refresh-effects" has the program look at its plugin folders again (its
 * own Refresh Effects List command), after the list of Mac plugins was changed
 * from the AuditionM menu while the program runs.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <string.h>

#include "shim_internal.h"

#define MAX_WAITING 64
#define SCAN_EVERY_MS 400
#define SETTLE_MS 3000       /* after the main window appears, and between two files */
#define COMMAND_WAIT_MS 5000 /* for the program to ask for a file once its Open command was chosen */
#define GIVE_UP_MS 120000    /* a request older than this is not acted on any more */

/* What goes in front of the names of dropped files (DROPFILES in Windows' shlobj.h). */
struct drop_header {
    DWORD files_at;
    POINT point;
    BOOL non_client;
    BOOL wide;
};

struct accepting {
    HWND hwnd;
    LONG area;
};

static WCHAR requests_dir[MAX_PATH];
static WCHAR *waiting[MAX_WAITING];
static DWORD waiting_since[MAX_WAITING];
static int waiting_count;
static WCHAR *flying; /* the file whose Open command has been chosen */
static DWORD flying_since;
static DWORD last_scan, last_handed;
static BOOL want_refresh; /* "!refresh-effects" was asked for */

static void release(WCHAR *path) {
    HeapFree(GetProcessHeap(), 0, path);
}

static BOOL ends_with(const WCHAR *text, const WCHAR *ending) {
    int a = lstrlenW(text), b = lstrlenW(ending);
    return a >= b && lstrcmpiW(text + a - b, ending) == 0;
}

/* ------------------------------------------------------------------------ */
/* Reading requests                                                           */
/* ------------------------------------------------------------------------ */

/* Takes ownership of `path`. Only files that exist are kept. */
static BOOL add_waiting(WCHAR *path) {
    DWORD attributes = GetFileAttributesW(path);
    if (attributes == INVALID_FILE_ATTRIBUTES || (attributes & FILE_ATTRIBUTE_DIRECTORY) || waiting_count >= MAX_WAITING) {
        release(path);
        return FALSE;
    }
    waiting_since[waiting_count] = GetTickCount();
    waiting[waiting_count++] = path;
    return TRUE;
}

static int read_request(const WCHAR *file) {
    HANDLE handle = CreateFileW(file, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, NULL,
                                OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    DWORD size, got = 0;
    char *text, *line;
    int added = 0;

    if (handle == INVALID_HANDLE_VALUE) {
        return 0;
    }
    size = GetFileSize(handle, NULL);
    if (size == INVALID_FILE_SIZE || size > 256 * 1024) {
        CloseHandle(handle);
        return 0;
    }
    text = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)size + 1);
    if (text == NULL || !ReadFile(handle, text, size, &got, NULL)) {
        got = 0;
    }
    CloseHandle(handle);
    if (text == NULL) {
        return 0;
    }
    text[got] = 0;

    for (line = text; line != NULL && *line;) {
        char *end = strpbrk(line, "\r\n");
        int wide_count;

        if (end != NULL) {
            *end = 0;
        }
        if (*line == '!') {
            if (strcmp(line, "!refresh-effects") == 0) {
                want_refresh = TRUE;
            }
            line = end != NULL ? end + 1 : NULL;
            continue;
        }
        wide_count = *line ? MultiByteToWideChar(CP_UTF8, 0, line, -1, NULL, 0) : 0;
        if (wide_count > 1) {
            WCHAR *path = HeapAlloc(GetProcessHeap(), 0, (SIZE_T)wide_count * sizeof(WCHAR));
            if (path != NULL) {
                MultiByteToWideChar(CP_UTF8, 0, line, -1, path, wide_count);
                if (add_waiting(path)) {
                    added++;
                }
            }
        }
        line = end != NULL ? end + 1 : NULL;
    }
    HeapFree(GetProcessHeap(), 0, text);
    return added;
}

static BOOL too_old(const FILETIME *written) {
    FILETIME now_time;
    ULARGE_INTEGER now, then;

    GetSystemTimeAsFileTime(&now_time);
    now.LowPart = now_time.dwLowDateTime;
    now.HighPart = now_time.dwHighDateTime;
    then.LowPart = written->dwLowDateTime;
    then.HighPart = written->dwHighDateTime;
    /* File times count in ten-millionths of a second. */
    return now.QuadPart > then.QuadPart && (now.QuadPart - then.QuadPart) / 10000 > GIVE_UP_MS;
}

static void scan(void) {
    WCHAR pattern[MAX_PATH + 16], full[MAX_PATH * 2 + 8];
    WIN32_FIND_DATAW found;
    HANDLE search;

    lstrcpyW(pattern, requests_dir);
    lstrcatW(pattern, L"\\*.txt");
    search = FindFirstFileW(pattern, &found);
    if (search == INVALID_HANDLE_VALUE) {
        return;
    }
    do {
        if (found.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) {
            continue;
        }
        if (lstrlenW(requests_dir) + lstrlenW(found.cFileName) + 2 > (int)ARRAYSIZE(full)) {
            continue;
        }
        lstrcpyW(full, requests_dir);
        lstrcatW(full, L"\\");
        lstrcatW(full, found.cFileName);
        if (too_old(&found.ftLastWriteTime)) {
            shim_log("a request to open files had waited too long and was not acted on");
        } else {
            /* How many, never which: names stay out of the log. */
            int files = read_request(full);
            if (files > 0) {
                shim_log("a request from outside: %d file(s) to open", files);
            }
        }
        DeleteFileW(full);
    } while (FindNextFileW(search, &found));
    FindClose(search);
}

/* ------------------------------------------------------------------------ */
/* Handing a file to the program                                              */
/* ------------------------------------------------------------------------ */

static BOOL CALLBACK accepting_proc(HWND hwnd, LPARAM lparam) {
    struct accepting *best = (struct accepting *)lparam;
    RECT client;
    LONG area;

    if (!IsWindowVisible(hwnd) || !IsWindowEnabled(hwnd) || !(GetWindowLongW(hwnd, GWL_EXSTYLE) & WS_EX_ACCEPTFILES)) {
        return TRUE;
    }
    if (!GetClientRect(hwnd, &client)) {
        return TRUE;
    }
    area = client.right * client.bottom;
    if (area > best->area) {
        best->area = area;
        best->hwnd = hwnd;
    }
    return TRUE;
}

/* The window that takes dropped files: the main window, else the largest one inside it that does. */
static HWND drop_target(HWND main_window) {
    struct accepting best = {NULL, 0};

    if (GetWindowLongW(main_window, GWL_EXSTYLE) & WS_EX_ACCEPTFILES) {
        return main_window;
    }
    EnumChildWindows(main_window, accepting_proc, (LPARAM)&best);
    return best.hwnd;
}

static BOOL drop_on(HWND target, const WCHAR *path) {
    SIZE_T name_bytes = ((SIZE_T)lstrlenW(path) + 1) * sizeof(WCHAR);
    /* Zeroed memory: the one zero more that ends the list of names is already there. */
    HGLOBAL block = GlobalAlloc(GHND, sizeof(struct drop_header) + name_bytes + sizeof(WCHAR));
    struct drop_header *header;
    RECT client;

    if (block == NULL) {
        return FALSE;
    }
    header = (struct drop_header *)GlobalLock(block);
    if (header == NULL) {
        GlobalFree(block);
        return FALSE;
    }
    header->files_at = sizeof(*header);
    header->wide = TRUE;
    if (GetClientRect(target, &client)) {
        header->point.x = client.right / 2;
        header->point.y = client.bottom / 2;
    }
    memcpy(header + 1, path, name_bytes);
    GlobalUnlock(block);
    if (!PostMessageW(target, WM_DROPFILES, (WPARAM)block, 0)) {
        GlobalFree(block);
        return FALSE;
    }
    return TRUE; /* the program frees the block once it has read it */
}

/* Takes ownership of `path`. */
static void hand_over(HWND main_window, WCHAR *path) {
    HMENU bar = GetMenu(main_window);
    BOOL session = ends_with(path, L".ses");
    const char *kind = session ? "a session" : "a sound";
    const char *verb = session ? "Open Session" : "Open";
    UINT command = 0;
    HWND target;

    if (IsIconic(main_window)) {
        ShowWindow(main_window, SW_RESTORE);
    }
    SetForegroundWindow(main_window);
    last_handed = GetTickCount();

    if (open_file_answers() && bar != NULL) {
        HMENU first = GetSubMenu(bar, 0);
        if (session) {
            command = shim_command_titled(bar, L"Open Session...");
        } else {
            command = shim_command_titled(first, L"Open...");
            if (command == 0) {
                /* Audition's view of many tracks has no Open for a sound; Import puts it in the list of files. */
                command = shim_command_titled(first, L"Import...");
                verb = "Import";
            }
        }
    }
    if (command != 0) {
        open_file_hand_next(path);
        if (open_file_hand_pending() && PostMessageW(main_window, WM_COMMAND, MAKEWPARAM(command, 0), 0)) {
            shim_log("a file from outside (%s): choosing the program's own %s command for it", kind, verb);
            flying = path;
            flying_since = GetTickCount();
            return;
        }
        open_file_hand_cancel();
    }
    target = drop_target(main_window);
    if (target != NULL && drop_on(target, path)) {
        shim_log("a file from outside (%s): handed to the program as a file dropped on its %s", kind,
                 target == main_window ? "main window" : "inner window");
    } else {
        shim_log("a file from outside (%s) could not be handed over: no command for it was found, and no window takes dropped files",
                 kind);
    }
    release(path);
}

/* Is the program's main thread free to take the next file? */
static BOOL ready_for_a_file(HWND main_window, DWORD attached_at, DWORD now) {
    DWORD_PTR answer;

    if (main_window == NULL || !IsWindowVisible(main_window) || !IsWindowEnabled(main_window)) {
        return FALSE; /* not up yet, or a dialog is waiting for an answer */
    }
    if (now - attached_at < SETTLE_MS || (last_handed != 0 && now - last_handed < SETTLE_MS)) {
        return FALSE;
    }
    /* Still loading the previous file: it would not answer this at once. */
    return SendMessageTimeoutW(main_window, WM_NULL, 0, 0, SMTO_ABORTIFHUNG, 60, &answer) != 0;
}

void arrivals_tick(HWND main_window, DWORD attached_at) {
    DWORD now = GetTickCount();

    if (!requests_dir[0]) {
        return;
    }
    if (flying != NULL) {
        if (!open_file_hand_pending()) {
            release(flying); /* the program asked for a file and was given this one */
            flying = NULL;
        } else if (now - flying_since > COMMAND_WAIT_MS) {
            HWND target = main_window != NULL ? drop_target(main_window) : NULL;
            open_file_hand_cancel();
            if (target != NULL && drop_on(target, flying)) {
                shim_log("the program did not ask for a file after its Open command; the file was dropped on its window instead");
            } else {
                shim_log("the program did not ask for a file after its Open command; the file was not opened");
            }
            release(flying);
            flying = NULL;
        }
        return;
    }
    if (waiting_count == 0 && now - last_scan >= SCAN_EVERY_MS) {
        last_scan = now;
        scan();
        now = GetTickCount(); /* reading took time; what was just read must not look older than now */
    }
    if (want_refresh) {
        /* One thing at a time: this first, files after it. */
        if (ready_for_a_file(main_window, attached_at, now)) {
            UINT command = shim_command_titled(GetMenu(main_window), L"Refresh Effects List");
            want_refresh = FALSE;
            last_handed = GetTickCount();
            if (command != 0) {
                PostMessageW(main_window, WM_COMMAND, MAKEWPARAM(command, 0), 0);
                shim_log("the Mac plugin list was changed from the menu: choosing Refresh Effects List for the program");
            } else {
                shim_log("the Mac plugin list was changed from the menu, but the program has no Refresh Effects List command");
            }
        }
        return;
    }
    if (waiting_count == 0) {
        return;
    }
    if (!ready_for_a_file(main_window, attached_at, now)) {
        /* Compared as a signed span: a time taken a moment after `now` is zero waiting, not forever. */
        if ((LONG)(now - waiting_since[0]) > GIVE_UP_MS) {
            shim_log("%d file(s) from outside waited too long for the program to be free and were not opened", waiting_count);
            while (waiting_count > 0) {
                release(waiting[--waiting_count]);
            }
        }
        return;
    }
    {
        WCHAR *next = waiting[0];
        waiting_count--;
        memmove(waiting, waiting + 1, (size_t)waiting_count * sizeof(waiting[0]));
        memmove(waiting_since, waiting_since + 1, (size_t)waiting_count * sizeof(waiting_since[0]));
        hand_over(main_window, next);
    }
}

void arrivals_install(void) {
    DWORD length = GetEnvironmentVariableW(L"AUDITIONM_OPEN_REQUESTS", requests_dir, ARRAYSIZE(requests_dir));
    if (length == 0 || length >= ARRAYSIZE(requests_dir)) {
        requests_dir[0] = 0;
        return;
    }
    shim_log("files from outside are taken while the program runs");
}
