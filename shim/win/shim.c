/*
 * AuditionM in-app shim, Windows half ("auditionm.dll", 32-bit).
 *
 * Loaded into the running Audition by auditionm-start.exe. It changes nothing
 * in Audition's files or code. It uses only what Windows offers any program:
 *
 *  - reads the main window's menu bar and hands it to the Mac half, which
 *    shows it in the Mac menu bar;
 *  - when a Mac menu item is chosen, posts the same WM_COMMAND the window's
 *    own menu would have sent;
 *  - asks the main window to treat the strip where its menu bar sat as part
 *    of its content, so the bar is not shown twice;
 *  - tells the Mac half what colour each window is, so the title bar can
 *    match it.
 *
 * The Mac half is reached through Wine's "unix call" gate, which Wine opens
 * only to libraries marked as its own (build.sh adds the marker). Run outside
 * Wine, the gate is missing and only the Windows-side parts do anything;
 * that is how the tests on a Windows PC exercise this file.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../shim_protocol.h"
#include "shim_internal.h"

#ifndef ARRAY_SIZE
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#endif

#define STATUS_OK 0L
#define MEMORY_WINE_UNIX_FUNCS 1000 /* MemoryWineUnixFuncs in Wine's winternl.h */
#define TICK_MS 200

typedef LONG(WINAPI *unix_dispatcher_t)(unsigned __int64 handle, unsigned int code, void *args);
typedef LONG(WINAPI *query_memory_t)(HANDLE process, const void *address, int info_class, void *buffer, SIZE_T length,
                                     SIZE_T *result_length);

static HMODULE self_module;
static unsigned __int64 unix_handle;
static unix_dispatcher_t unix_dispatch;

static HWND frame;          /* the main window whose menu is mirrored */
static WNDPROC frame_proc;  /* its window procedure before ours */
static BOOL frame_unicode;
static BOOL hide_window_menu = TRUE;
static BOOL tint_title_bars = TRUE;
static BOOL refresh_effects;
static BOOL frame_disabled; /* a dialog has the main window disabled: its menus must not work */
static DWORD frame_attached_at;

static UINT where_message;  /* asked of the main window: where on its thread's stack is it answering from? */

static struct shim_text bar_text; /* the menu bar as last read */
static DWORD last_hash;
static BOOL have_pushed;

static HANDLE log_file = INVALID_HANDLE_VALUE;
static char dump_path[MAX_PATH];

/* ------------------------------------------------------------------------ */
/* Logging                                                                    */
/* ------------------------------------------------------------------------ */

void shim_log(const char *format, ...) {
    char line[600];
    int used;
    DWORD written;
    HANDLE err;
    SYSTEMTIME now;
    va_list args;

    /* The time of day in front, so this log can be read beside the others. */
    GetLocalTime(&now);
    used = snprintf(line, sizeof(line), "%02u:%02u:%02u.%03u auditionm-shim: ", now.wHour, now.wMinute, now.wSecond,
                    now.wMilliseconds);
    va_start(args, format);
    used += vsnprintf(line + used, sizeof(line) - (size_t)used - 2, format, args);
    va_end(args);
    if (used < 0 || used > (int)sizeof(line) - 2) {
        used = (int)sizeof(line) - 2;
    }
    line[used++] = '\n';

    if (log_file != INVALID_HANDLE_VALUE) {
        WriteFile(log_file, line, (DWORD)used, &written, NULL);
    }
    err = GetStdHandle(STD_ERROR_HANDLE);
    if (err != NULL && err != INVALID_HANDLE_VALUE) {
        WriteFile(err, line, (DWORD)used, &written, NULL);
    }
}

BOOL shim_env_is_set(const char *name) {
    char value[8];
    DWORD n = GetEnvironmentVariableA(name, value, sizeof(value));
    return n > 0 && !(n == 1 && value[0] == '0');
}

/*
 * Lets the program's windows work once: what a dialog's own loop does while
 * it waits. Used while a Mac window or menu of ours is up in place of a
 * Windows one. FALSE when the program is quitting; the notice is put back
 * for the program's own loop to find.
 */
BOOL shim_serve_messages(void) {
    MSG message;
    while (PeekMessageW(&message, NULL, 0, 0, PM_REMOVE)) {
        if (message.message == WM_QUIT) {
            PostQuitMessage((int)message.wParam);
            return FALSE;
        }
        TranslateMessage(&message);
        DispatchMessageW(&message);
    }
    return TRUE;
}

/* ------------------------------------------------------------------------ */
/* The gate to the Mac half                                                   */
/* ------------------------------------------------------------------------ */

static BOOL unix_init(void) {
    HMODULE ntdll = GetModuleHandleA("ntdll.dll");
    void **slot;
    query_memory_t query;
    LONG status;

    if (ntdll == NULL) {
        return FALSE;
    }
    /* Wine exports a variable holding the gate's address; Windows has no such export. */
    slot = (void **)(void *)GetProcAddress(ntdll, "__wine_unix_call_dispatcher");
    query = (query_memory_t)(void *)GetProcAddress(ntdll, "NtQueryVirtualMemory");
    if (slot == NULL || *slot == NULL || query == NULL) {
        return FALSE;
    }
    status = query(GetCurrentProcess(), self_module, MEMORY_WINE_UNIX_FUNCS, &unix_handle, sizeof(unix_handle), NULL);
    if (status != STATUS_OK) {
        shim_log("the Mac half is not reachable (status %08lx); is the library marked as Wine's own?",
                 (unsigned long)status);
        return FALSE;
    }
    unix_dispatch = (unix_dispatcher_t)*slot;
    return TRUE;
}

LONG shim_unix_call(unsigned int code, void *args) {
    if (unix_dispatch == NULL) {
        return (LONG)0xC00000BBL; /* STATUS_NOT_SUPPORTED */
    }
    return unix_dispatch(unix_handle, code, args);
}

BOOL shim_has_mac_half(void) {
    return unix_dispatch != NULL;
}

/* ------------------------------------------------------------------------ */
/* Reading the menu bar                                                       */
/* ------------------------------------------------------------------------ */

/*
 * When the launcher has just changed the set of Mac plugins, the program has
 * to look at its plugin folders again; in Audition that is Effects > Refresh
 * Effects List. Choose it once, a little after the main window is up, so
 * nobody has to remember to.
 */
static void refresh_effects_once(void) {
    static BOOL done;
    UINT command;

    if (done || !refresh_effects || frame == NULL || !IsWindowVisible(frame) || !IsWindowEnabled(frame)) {
        return;
    }
    if (GetTickCount() - frame_attached_at < 5000) {
        return;
    }
    done = TRUE;
    command = shim_command_titled(GetMenu(frame), L"Refresh Effects List");
    if (command != 0) {
        shim_log("the Mac plugin list changed: choosing Refresh Effects List for the program");
        PostMessageW(frame, WM_COMMAND, MAKEWPARAM(command, 0), 0);
    } else {
        shim_log("the Mac plugin list changed, but the program has no Refresh Effects List command");
    }
}

static DWORD hash_bytes(const char *bytes, size_t count) {
    DWORD hash = 2166136261u;
    size_t i;
    for (i = 0; i < count; i++) {
        hash = (hash ^ (unsigned char)bytes[i]) * 16777619u;
    }
    return hash;
}

static void dump_menu(void) {
    HANDLE file;
    DWORD written;

    if (!dump_path[0]) {
        return;
    }
    file = CreateFileA(dump_path, GENERIC_WRITE, FILE_SHARE_READ, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) {
        return;
    }
    /*
     * One line per item: depth, flags, command, submenu, title, shortcut. A
     * title that starts with a number and a space is one of the program's
     * lists of recent or open files ("1 D:/Takes/Take 3.wav"); it is left out,
     * because the log goes into problem reports and must name no file.
     */
    if (bar_text.length) {
        const char *line = bar_text.data, *end = bar_text.data + bar_text.length;
        while (line < end) {
            const char *stop = memchr(line, '\n', (size_t)(end - line));
            const char *title = line;
            int tabs = 0;
            stop = stop != NULL ? stop + 1 : end;
            while (title < stop && tabs < 4) {
                if (*title++ == '\t') {
                    tabs++;
                }
            }
            if (tabs == 4 && title < stop && *title >= '0' && *title <= '9' &&
                (title[1] == ' ' || (title + 2 < stop && title[1] >= '0' && title[1] <= '9' && title[2] == ' '))) {
                const char *after = memchr(title, '\t', (size_t)(stop - title));
                static const char hidden[] = "(numbered entry, not logged)";
                WriteFile(file, line, (DWORD)(title - line), &written, NULL);
                WriteFile(file, hidden, sizeof(hidden) - 1, &written, NULL);
                if (after != NULL) {
                    WriteFile(file, after, (DWORD)(stop - after), &written, NULL);
                } else {
                    WriteFile(file, "\n", 1, &written, NULL);
                }
            } else {
                WriteFile(file, line, (DWORD)(stop - line), &written, NULL);
            }
            line = stop;
        }
    }
    CloseHandle(file);
}

/*
 * Reads the menu bar and sends it to the Mac half if it changed. An answer to
 * a "menu is opening" event (reply_to != 0) is always sent, changed or not,
 * because the Mac side is waiting for it.
 */
static void push_menu(DWORD reply_to) {
    HMENU menu = (frame && IsWindow(frame)) ? GetMenu(frame) : NULL;
    DWORD hash;
    struct shim_set_menu args;
    struct shim_menu_stats stats;

    bar_text.length = 0;
    frame_disabled = menu != NULL && !IsWindowEnabled(frame);
    if (!shim_text_room(&bar_text, 1)) {
        return;
    }
    bar_text.data[0] = 0;
    shim_menu_to_text(menu, &bar_text, frame_disabled, &stats);
    hash = hash_bytes(bar_text.data, bar_text.length);
    if (have_pushed && hash == last_hash) {
        if (reply_to) {
            /* The Mac side waits for an answer before it shows the menu: tell it nothing changed. */
            memset(&args, 0, sizeof(args));
            args.reply_to = reply_to;
            args.flags = SHIM_MENU_UNCHANGED;
            shim_unix_call(SHIM_CALL_SET_MENU, &args);
        }
        return;
    }
    if (hash != last_hash || !have_pushed) {
        shim_log("menu bar: %u items, %u bytes, %u without text", stats.items, (unsigned)bar_text.length,
                 stats.without_text);
        dump_menu();
    }
    /*
     * A command the program paints itself, or shows as a picture, has no name
     * a Mac menu could show. Such items are left out there, so the window
     * keeps its own menu strip from then on: everything must stay reachable.
     */
    if (hide_window_menu && stats.unreadable > 0 && menu != NULL) {
        hide_window_menu = FALSE;
        shim_log("%u menu commands have no text to show in the Mac menu bar; the window keeps its own menu strip",
                 stats.unreadable);
        SetWindowPos(frame, NULL, 0, 0, 0, 0,
                     SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE);
    }
    last_hash = hash;
    have_pushed = TRUE;

    memset(&args, 0, sizeof(args));
    args.text = (uint32_t)(UINT_PTR)bar_text.data;
    args.length = (uint32_t)bar_text.length;
    args.reply_to = reply_to;
    shim_unix_call(SHIM_CALL_SET_MENU, &args);
}

/*
 * A program enables, ticks and fills in its menus when Windows tells it one
 * is about to show. Nothing shows here, so say it ourselves.
 */
static DWORD announce_resumes; /* while the program is busy, a second of not asking */

static void announce_popup(HMENU popup, UINT index) {
    DWORD_PTR result;
    if (frame == NULL || !IsMenu(popup)) {
        return;
    }
    if (announce_resumes != 0 && (LONG)(GetTickCount() - announce_resumes) < 0) {
        return; /* it did not answer the last one in time: the rest would each wait as long */
    }
    announce_resumes = 0;
    if (!SendMessageTimeoutW(frame, WM_INITMENUPOPUP, (WPARAM)popup, MAKELPARAM(index, FALSE), SMTO_ABORTIFHUNG, 150,
                             &result)) {
        announce_resumes = GetTickCount() + 1000;
        if (announce_resumes == 0) {
            announce_resumes = 1;
        }
    }
}

/*
 * The menus inside a menu, and those inside them. The Mac side does not wait
 * for the program when one of these shows (moving through a long list of
 * submenus has to stay quick), so they are announced here, when their menu of
 * the menu bar opens. Very long ones are plugin lists; a program has nothing
 * to bring up to date in those.
 */
static void announce_inside(HMENU popup, int depth, int *budget) {
    int count = GetMenuItemCount(popup), i;

    for (i = 0; i < count && depth < 4 && *budget > 0; i++) {
        HMENU inside = GetSubMenu(popup, i);
        if (inside == NULL || GetMenuItemCount(inside) > 80) {
            continue;
        }
        (*budget)--;
        announce_popup(inside, (UINT)i);
        announce_inside(inside, depth + 1, budget);
    }
}

/*
 * A quick look at the shape of the menu bar: which menus it has and how many
 * items each holds. Reading every item of every menu takes Windows a
 * thousand calls or more with a long plugin list, so that is done only when
 * this number changes, and otherwise every few seconds.
 */
static DWORD menu_shape(void) {
    HMENU bar = (frame && IsWindow(frame)) ? GetMenu(frame) : NULL;
    DWORD shape = (DWORD)(UINT_PTR)bar * 16777619u;
    int count, i;

    if (bar == NULL) {
        return 0;
    }
    count = GetMenuItemCount(bar);
    shape = (shape ^ (DWORD)count) * 16777619u;
    for (i = 0; i < count && i < 32; i++) {
        HMENU popup = GetSubMenu(bar, i);
        shape = (shape ^ (DWORD)(UINT_PTR)popup) * 16777619u;
        shape = (shape ^ (DWORD)(popup ? GetMenuItemCount(popup) : 0)) * 16777619u;
    }
    return shape ^ (IsWindowEnabled(frame) ? 0u : 0x80000000u);
}

/* For autosave: one menu of the menu bar, as if it were about to show. */
void shim_announce_menu(UINT index) {
    HMENU bar = (frame && IsWindow(frame)) ? GetMenu(frame) : NULL;
    HMENU popup = bar != NULL ? GetSubMenu(bar, (int)index) : NULL;
    DWORD_PTR result;

    if (popup == NULL) {
        return;
    }
    SendMessageTimeoutW(frame, WM_INITMENU, (WPARAM)bar, 0, SMTO_ABORTIFHUNG, 150, &result);
    announce_popup(popup, index);
}

/*
 * Where the main window's thread answers from: an address on its stack. A
 * program waiting in its outermost loop answers from the same shallow place
 * every time; one that is inside a command of its own (working an effect in,
 * showing a dialog or a menu) answers from deeper. Autosave reads its "idle"
 * from that. 0 if the window does not answer in time.
 */
UINT_PTR shim_frame_depth(void) {
    DWORD_PTR answer = 0;

    if (frame == NULL || where_message == 0 || !IsWindow(frame)) {
        return 0;
    }
    if (!SendMessageTimeoutW(frame, where_message, 0, 0, SMTO_ABORTIFHUNG, 80, &answer)) {
        return 0;
    }
    return (UINT_PTR)answer;
}

/* The same for every menu of the menu bar, so their first showing is already right. */
static void prime_menu_bar(void) {
    HMENU bar = (frame && IsWindow(frame)) ? GetMenu(frame) : NULL;
    DWORD_PTR result;
    int count, i;

    if (bar == NULL) {
        return;
    }
    SendMessageTimeoutW(frame, WM_INITMENU, (WPARAM)bar, 0, SMTO_ABORTIFHUNG, 150, &result);
    count = GetMenuItemCount(bar);
    for (i = 0; i < count; i++) {
        HMENU popup = GetSubMenu(bar, i);
        if (popup != NULL) {
            announce_popup(popup, (UINT)i);
        }
    }
}

/* ------------------------------------------------------------------------ */
/* The main window                                                            */
/* ------------------------------------------------------------------------ */

static LRESULT call_previous(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    WNDPROC previous = frame_proc;
    if (previous == NULL) {
        return frame_unicode ? DefWindowProcW(hwnd, message, wparam, lparam)
                             : DefWindowProcA(hwnd, message, wparam, lparam);
    }
    return frame_unicode ? CallWindowProcW(previous, hwnd, message, wparam, lparam)
                         : CallWindowProcA(previous, hwnd, message, wparam, lparam);
}

static LRESULT CALLBACK frame_wndproc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    if (where_message != 0 && message == where_message) {
        return (LRESULT)(UINT_PTR)__builtin_frame_address(0); /* see shim_frame_depth */
    }
    switch (message) {
        case WM_NCCALCSIZE:
            /*
             * Windows lays a window out as frame, title, menu bar, content.
             * Give the menu bar's strip to the content: the menu stays
             * attached and working for the program, it just has no room on
             * screen. The Mac menu bar shows it instead.
             */
            if (hide_window_menu && lparam != 0 && GetMenu(hwnd) != NULL) {
                RECT *rect = (RECT *)lparam; /* first rectangle in both forms of this message */
                RECT proposed = *rect;
                RECT edges = {0, 0, 0, 0};
                LRESULT result = call_previous(hwnd, message, wparam, lparam);
                LONG top_without_menu;

                AdjustWindowRectEx(&edges, (DWORD)GetWindowLongW(hwnd, GWL_STYLE), FALSE,
                                   (DWORD)GetWindowLongW(hwnd, GWL_EXSTYLE));
                top_without_menu = proposed.top - edges.top; /* edges.top is negative */
                if (rect->top > top_without_menu && top_without_menu < rect->bottom) {
                    rect->top = top_without_menu;
                }
                return result;
            }
            break;

        case WM_SYSCOMMAND:
            /* Alt or F10 would walk into the menu bar that is not on screen. */
            if (hide_window_menu && (wparam & 0xFFF0) == SC_KEYMENU) {
                return 0;
            }
            break;

        case WM_NCDESTROY: {
            LRESULT result = call_previous(hwnd, message, wparam, lparam);
            if (hwnd == frame) {
                frame = NULL;
                frame_proc = NULL;
            }
            return result;
        }
    }
    return call_previous(hwnd, message, wparam, lparam);
}

static BOOL CALLBACK find_frame_proc(HWND hwnd, LPARAM lparam) {
    DWORD pid = 0;
    LONG style;

    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId()) {
        return TRUE;
    }
    style = GetWindowLongW(hwnd, GWL_STYLE);
    if ((style & WS_CHILD) || (style & WS_CAPTION) != WS_CAPTION) {
        return TRUE;
    }
    if (GetWindow(hwnd, GW_OWNER) != NULL || GetMenu(hwnd) == NULL) {
        return TRUE;
    }
    *(HWND *)lparam = hwnd;
    return FALSE;
}

/* The main window: a titled, unowned top-level window of this program that has a menu bar. */
static void find_and_attach_frame(void) {
    HWND found = NULL;

    EnumWindows(find_frame_proc, (LPARAM)&found);
    if (found == NULL) {
        return;
    }
    frame_unicode = IsWindowUnicode(found);
    /* Know the previous procedure before ours can be called. */
    frame_proc = (WNDPROC)(frame_unicode ? GetWindowLongPtrW(found, GWLP_WNDPROC) : GetWindowLongPtrA(found, GWLP_WNDPROC));
    frame = found;
    if (frame_unicode) {
        SetWindowLongPtrW(found, GWLP_WNDPROC, (LONG_PTR)frame_wndproc);
    } else {
        SetWindowLongPtrA(found, GWLP_WNDPROC, (LONG_PTR)frame_wndproc);
    }
    {
        /* For problem reports: what kind of window it is. Never its title, which can name a file. */
        char class_name[80];
        if (GetClassNameA(found, class_name, sizeof(class_name)) <= 0) {
            class_name[0] = 0;
        }
        shim_log("main window %p attached (%s, window menu %s, class \"%s\", style %08lx/%08lx, takes dropped files: %s)",
                 (void *)found, frame_unicode ? "unicode" : "ansi", hide_window_menu ? "hidden" : "kept", class_name,
                 (unsigned long)GetWindowLongW(found, GWL_STYLE), (unsigned long)GetWindowLongW(found, GWL_EXSTYLE),
                 (GetWindowLongW(found, GWL_EXSTYLE) & WS_EX_ACCEPTFILES) ? "yes" : "no");
    }
    if (hide_window_menu) {
        SetWindowPos(found, NULL, 0, 0, 0, 0,
                     SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE);
    }
    have_pushed = FALSE;
    frame_attached_at = GetTickCount();
    prime_menu_bar();
    push_menu(0);
}

/* ------------------------------------------------------------------------ */
/* Window colours, for the title bars                                         */
/* ------------------------------------------------------------------------ */

struct seen_window {
    HWND hwnd;
    COLORREF colour;
    DWORD first_seen;
    DWORD last_sample;
    BOOL sampled;
};

static struct seen_window seen[64];
static int seen_count;

/* The colour most of a row of points near the top of the window's content has. */
static COLORREF sample_window(HWND hwnd) {
    RECT rect;
    HDC dc;
    COLORREF got[32], best = CLR_INVALID;
    int n = 0, i, j, best_votes = 0;

    if (IsIconic(hwnd) || !GetClientRect(hwnd, &rect) || rect.right < 48 || rect.bottom < 24) {
        return CLR_INVALID;
    }
    dc = GetDC(hwnd);
    if (dc == NULL) {
        return CLR_INVALID;
    }
    /* Many points along one row: the pictures on a toolbar vary, its background does not. */
    for (i = 0; i < (int)ARRAY_SIZE(got); i++) {
        COLORREF c = GetPixel(dc, 4 + (rect.right - 8) * i / ((int)ARRAY_SIZE(got) - 1), 3);
        if (c != CLR_INVALID) {
            got[n++] = c;
        }
    }
    ReleaseDC(hwnd, dc);
    for (i = 0; i < n; i++) {
        int votes = 0;
        for (j = 0; j < n; j++) {
            if (got[j] == got[i]) {
                votes++;
            }
        }
        if (votes > best_votes) {
            best_votes = votes;
            best = got[i];
        }
    }
    /* No clear background in that row: better no colour than a wrong one. */
    if (best_votes * 3 < n) {
        return CLR_INVALID;
    }
    return best;
}

static BOOL CALLBACK colour_proc(HWND hwnd, LPARAM lparam) {
    DWORD pid = 0, now = GetTickCount(), interval;
    LONG style;
    struct seen_window *entry = NULL;
    COLORREF colour;
    int i;

    (void)lparam;
    GetWindowThreadProcessId(hwnd, &pid);
    if (pid != GetCurrentProcessId() || !IsWindowVisible(hwnd)) {
        return TRUE;
    }
    style = GetWindowLongW(hwnd, GWL_STYLE);
    if ((style & WS_CHILD) || (style & WS_CAPTION) != WS_CAPTION) {
        return TRUE;
    }
    for (i = 0; i < seen_count; i++) {
        if (seen[i].hwnd == hwnd) {
            entry = &seen[i];
            break;
        }
    }
    if (entry == NULL) {
        if (seen_count >= (int)ARRAY_SIZE(seen)) {
            return TRUE;
        }
        entry = &seen[seen_count++];
        memset(entry, 0, sizeof(*entry));
        entry->hwnd = hwnd;
        entry->first_seen = now;
        entry->colour = CLR_INVALID;
    }
    /* Give a new window a moment to paint; then look again now and then, the
       main window more often because its look can be changed in its settings. */
    if (now - entry->first_seen < 400) {
        return TRUE;
    }
    interval = (now - entry->first_seen < 20000) ? 1500 : (hwnd == frame ? 5000 : 15000);
    if (entry->sampled && now - entry->last_sample < interval) {
        return TRUE;
    }
    entry->sampled = TRUE;
    entry->last_sample = now;
    colour = sample_window(hwnd);
    if (colour != CLR_INVALID && colour != entry->colour) {
        struct shim_window_color args;
        memset(&args, 0, sizeof(args));
        args.hwnd = (uint32_t)(UINT_PTR)hwnd;
        args.rgb = (uint32_t)colour;
        entry->colour = colour;
        shim_log("window %p colour %06lx", (void *)hwnd, (unsigned long)colour);
        shim_unix_call(SHIM_CALL_SET_WINDOW_COLOR, &args);
    }
    return TRUE;
}

static void update_window_colours(void) {
    int i;
    if (!tint_title_bars) {
        return;
    }
    for (i = 0; i < seen_count;) {
        if (!IsWindow(seen[i].hwnd)) {
            seen[i] = seen[--seen_count];
        } else {
            i++;
        }
    }
    EnumWindows(colour_proc, 0);
}

/* ------------------------------------------------------------------------ */
/* The shim's own thread                                                      */
/* ------------------------------------------------------------------------ */

static void handle_event(const struct shim_wait_event *event, DWORD *resync_at) {
    switch (event->type) {
        case SHIM_EVENT_COMMAND:
            if (frame != NULL && IsWindow(frame) && !IsWindowEnabled(frame)) {
                MessageBeep(MB_OK); /* a dialog is waiting for an answer first */
            } else if (frame != NULL && IsWindow(frame)) {
                /* Exactly what the window's own menu sends when an item is chosen. */
                PostMessageW(frame, WM_COMMAND, MAKEWPARAM(event->a & 0xFFFF, 0), 0);
                autosave_note_activity();
                *resync_at = GetTickCount() + 300;
            }
            break;

        case SHIM_EVENT_MENU_OPEN:
            if (frame != NULL && IsWindow(frame)) {
                HMENU bar = GetMenu(frame);
                HMENU popup = (HMENU)(UINT_PTR)event->a;
                BOOL of_the_bar = bar != NULL && event->b < 4096 && GetSubMenu(bar, (int)event->b) == popup;
                if (of_the_bar) {
                    DWORD_PTR result;
                    SendMessageTimeoutW(frame, WM_INITMENU, (WPARAM)bar, 0, SMTO_ABORTIFHUNG, 150, &result);
                }
                announce_popup(popup, event->b);
                if (of_the_bar && IsMenu(popup)) {
                    int budget = 60;
                    announce_inside(popup, 0, &budget);
                }
            }
            push_menu(event->serial);
            break;

        case SHIM_EVENT_QUIT:
            /* The same as the window's close button, so unsaved work is asked
               about. Not while a dialog has the window disabled. */
            if (frame != NULL && IsWindow(frame)) {
                if (IsWindowEnabled(frame)) {
                    PostMessageW(frame, WM_CLOSE, 0, 0);
                } else {
                    MessageBeep(MB_OK);
                }
            }
            break;

        default:
            break;
    }
}

static DWORD WINAPI shim_thread(void *unused) {
    DWORD last_check = 0, last_full = 0, last_shape = 0, last_colours = 0, resync_at = 0;
    BOOL on_wine;

    (void)unused;
    on_wine = unix_init();
    if (on_wine) {
        struct shim_hello hello;
        memset(&hello, 0, sizeof(hello));
        hello.version = SHIM_PROTOCOL_VERSION;
        hello.flags = tint_title_bars ? 0 : SHIM_HELLO_NO_TINT;
        shim_unix_call(SHIM_CALL_HELLO, &hello);
        shim_log("started, Mac half version %u", hello.reply_version);
        open_file_install();
        popup_install();
    } else {
        shim_log("started without a Mac half (not running under Wine)");
    }
    arrivals_install();
    where_message = RegisterWindowMessageA("AuditionM.where");
    autosave_install();

    for (;;) {
        struct shim_wait_event event;
        LONG status = 1;
        DWORD now;

        memset(&event, 0, sizeof(event));
        event.timeout_ms = TICK_MS;
        if (on_wine) {
            status = shim_unix_call(SHIM_CALL_WAIT_EVENT, &event);
            if (status != STATUS_OK && status != 0x102 /* STATUS_TIMEOUT */) {
                Sleep(TICK_MS); /* never spin if the gate misbehaves */
            }
        } else {
            Sleep(TICK_MS);
        }

        if (frame == NULL || !IsWindow(frame)) {
            frame = NULL;
            frame_proc = NULL;
            find_and_attach_frame();
        }
        if (status == STATUS_OK && event.type != SHIM_EVENT_NONE) {
            handle_event(&event, &resync_at);
        }

        now = GetTickCount();
        if (frame != NULL && have_pushed && frame_disabled != !IsWindowEnabled(frame)) {
            push_menu(0);
        }
        if (resync_at != 0 && (LONG)(now - resync_at) >= 0) {
            resync_at = 0;
            prime_menu_bar();
            push_menu(0);
            last_check = last_full = now;
            last_shape = menu_shape();
        } else if (now - last_check >= 1000) {
            /* Catches a program swapping its whole menu bar, as Audition does between its
               views: at once when the bar's shape changed, else within a few seconds. */
            DWORD shape = menu_shape();
            if (shape != last_shape || !have_pushed || now - last_full >= 5000) {
                push_menu(0);
                last_full = now;
                last_shape = shape;
            }
            last_check = now;
        }
        if (now - last_colours >= 500) {
            update_window_colours();
            refresh_effects_once();
            last_colours = now;
        }
        arrivals_tick(frame, frame_attached_at);
        autosave_tick(frame, frame_attached_at);
    }
    return 0;
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        char path[MAX_PATH];
        HMODULE pinned;
        HANDLE thread;

        self_module = instance;
        DisableThreadLibraryCalls(instance);
        /* Stay loaded for the life of the program: the main window calls into this file. */
        GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_PIN | GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS, (LPCWSTR)(void *)DllMain,
                           &pinned);

        if (GetEnvironmentVariableA("AUDITIONM_SHIM_LOG", path, sizeof(path)) > 0) {
            log_file = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS,
                                   FILE_ATTRIBUTE_NORMAL, NULL);
        }
        if (GetEnvironmentVariableA("AUDITIONM_MENU_DUMP", dump_path, sizeof(dump_path)) == 0) {
            dump_path[0] = 0;
        }
        /* Before the program makes more of its fonts: one made earlier stays as it was made. */
        fonts_install();
        hide_window_menu = !shim_env_is_set("AUDITIONM_KEEP_WINDOW_MENU");
        tint_title_bars = !shim_env_is_set("AUDITIONM_NO_TITLE_TINT");
        refresh_effects = shim_env_is_set("AUDITIONM_REFRESH_EFFECTS");

        thread = CreateThread(NULL, 0, shim_thread, NULL, 0, NULL);
        if (thread != NULL) {
            CloseHandle(thread);
        }
    }
    return TRUE;
}
