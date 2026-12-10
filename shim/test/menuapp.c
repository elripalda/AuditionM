/*
 * A small Windows program with a menu bar, standing in for Audition in the
 * shim's tests. It behaves the way a program of that era does:
 *
 *  - item states are only brought up to date when Windows says a menu is
 *    about to show (WM_INITMENUPOPUP);
 *  - one menu holds a long plugin list;
 *  - Ctrl+N is a keyboard shortcut handled by the program itself.
 *
 * Everything it sees is written to the file named by MENUAPP_LOG, one line
 * per event, for the test script to check.
 *
 *   MENUAPP_PLUGINS   how many entries the plugin list gets (default 1200)
 *   MENUAPP_SECONDS   quit by itself after this long (default 60)
 *   MENUAPP_HIDDEN    1 = never show the window (tests on a developer's PC);
 *                     2 = show it, but far off the screen and without a
 *                     taskbar button, for tests that need a shown window
 *   MENUAPP_LOAD_SHIM path of auditionm.dll to load directly, instead of
 *                     being started through auditionm-start.exe
 *   MENUAPP_AUDITION_STYLE 1 = the plugin list is laid out the way Audition
 *                     does it: names end in dots, and plugins whose names
 *                     start with the same word sit in a submenu named after
 *                     that word ("Tone" > "0001...", "Wide" > "Mix" > "0501...")
 *   MENUAPP_OWNER_DRAWN 1 = one menu command is painted by the program, as
 *                     some programs do; its window must then keep its menu
 *
 * Like Audition, it takes files dropped on its window.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <commdlg.h>
#include <shellapi.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ID_NEW 101
#define ID_OPEN 102
#define ID_OPEN_SEVERAL 103
#define ID_POPUP_RETURNS 104
#define ID_POPUP_POSTS 105
#define ID_EXIT 199
#define ID_RECENT_FIRST 201
#define ID_UNDO 301
#define ID_COPY 302
#define ID_LOOP 303
#define ID_SETTINGS 401
#define ID_ABOUT 901
#define ID_PLUGIN_FIRST 1000
#define TIMER_LAYOUT 1
#define TIMER_QUIT 2

/* The colour the window paints itself, so the title bar test knows what to expect. */
#define WINDOW_COLOUR RGB(0x46, 0x60, 0x74)

static HANDLE log_file = INVALID_HANDLE_VALUE;
static BOOL dirty, looping;
static HMENU recent_menu;
static int recent_fills;

static void note(const char *format, ...) {
    char line[1500];
    int used;
    DWORD written;
    va_list args;

    va_start(args, format);
    used = vsnprintf(line, sizeof(line) - 2, format, args);
    va_end(args);
    if (used < 0 || used > (int)sizeof(line) - 2) {
        used = (int)sizeof(line) - 2;
    }
    line[used++] = '\n';
    if (log_file != INVALID_HANDLE_VALUE) {
        WriteFile(log_file, line, (DWORD)used, &written, NULL);
        FlushFileBuffers(log_file);
    }
}

static int env_number(const char *name, int fallback) {
    char value[32];
    if (GetEnvironmentVariableA(name, value, sizeof(value)) == 0) {
        return fallback;
    }
    return atoi(value);
}

static HMENU build_menu(int plugins) {
    HMENU bar = CreateMenu(), file = CreatePopupMenu(), edit = CreatePopupMenu();
    HMENU effects = CreatePopupMenu(), vst = CreatePopupMenu(), help = CreatePopupMenu();
    char name[64];
    int i;

    recent_menu = CreatePopupMenu();
    AppendMenuA(recent_menu, MF_STRING | MF_GRAYED, 0, "(empty)");

    AppendMenuA(file, MF_STRING, ID_NEW, "&New\tCtrl+N");
    AppendMenuA(file, MF_STRING, ID_OPEN, "&Open...\tCtrl+O");
    AppendMenuA(file, MF_STRING, ID_OPEN_SEVERAL, "Open &Several...");
    AppendMenuA(file, MF_SEPARATOR, 0, NULL);
    AppendMenuA(file, MF_POPUP, (UINT_PTR)recent_menu, "&Recent Files");
    AppendMenuA(file, MF_SEPARATOR, 0, NULL);
    AppendMenuA(file, MF_STRING, ID_EXIT, "E&xit\tCtrl+Q");

    AppendMenuA(edit, MF_STRING, ID_UNDO, "&Undo\tCtrl+Z");
    AppendMenuA(edit, MF_STRING, ID_COPY, "&Copy\tCtrl+C");
    AppendMenuA(edit, MF_SEPARATOR, 0, NULL);
    AppendMenuA(edit, MF_STRING, ID_LOOP, "&Loop Mode\tF8");
    AppendMenuA(edit, MF_SEPARATOR, 0, NULL);
    AppendMenuA(edit, MF_STRING, ID_POPUP_RETURNS, "Popup Menu (returns)");
    AppendMenuA(edit, MF_STRING, ID_POPUP_POSTS, "Popup Menu (posts)");
    if (env_number("MENUAPP_OWNER_DRAWN", 0)) {
        /* A command the program paints itself: it has no text anyone else could read. */
        AppendMenuA(edit, MF_OWNERDRAW, 350, (LPCSTR)(UINT_PTR)1);
    }

    if (env_number("MENUAPP_AUDITION_STYLE", 0)) {
        /* "Tone 0001".."Tone 0500", "Wide Mix 0501".."Wide Mix 0800", "Single0801".. , as Audition would list them. */
        HMENU tone = CreatePopupMenu(), wide = CreatePopupMenu(), mix = CreatePopupMenu();
        AppendMenuA(vst, MF_POPUP, (UINT_PTR)tone, "Tone");
        AppendMenuA(wide, MF_POPUP, (UINT_PTR)mix, "Mix");
        AppendMenuA(vst, MF_POPUP, (UINT_PTR)wide, "Wide");
        for (i = 0; i < plugins; i++) {
            if (i < 500 || i < 800) {
                snprintf(name, sizeof(name), "%04d...", i + 1);
                AppendMenuA(i < 500 ? tone : mix, MF_STRING, (UINT_PTR)(ID_PLUGIN_FIRST + i), name);
            } else {
                snprintf(name, sizeof(name), "Single%04d...", i + 1);
                AppendMenuA(vst, MF_STRING, (UINT_PTR)(ID_PLUGIN_FIRST + i), name);
            }
        }
        /* And one that is not among the Mac's plugins. */
        AppendMenuA(vst, MF_STRING, 990, "Other Plugin...");
    } else {
        for (i = 0; i < plugins; i++) {
            snprintf(name, sizeof(name), "Plugin %04d", i + 1);
            AppendMenuA(vst, MF_STRING, (UINT_PTR)(ID_PLUGIN_FIRST + i), name);
        }
    }
    AppendMenuA(effects, MF_POPUP, (UINT_PTR)vst, "&VST");
    AppendMenuA(effects, MF_STRING, 950, "Rock && Roll Filter");
    AppendMenuA(effects, MF_STRING, 951, "&Refresh Effects List");

    AppendMenuA(help, MF_STRING, ID_ABOUT, "&About Menu Test...");

    AppendMenuA(bar, MF_POPUP, (UINT_PTR)file, "&File");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)edit, "&Edit");
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)effects, "Effec&ts");
    {
        HMENU options = CreatePopupMenu();
        AppendMenuA(options, MF_STRING, ID_SETTINGS, "&Settings...\tF4");
        AppendMenuA(bar, MF_POPUP, (UINT_PTR)options, "&Options");
    }
    {
        /* Audition has a Window menu of its own; so does the Mac. Only one must show. */
        HMENU window = CreatePopupMenu();
        AppendMenuA(window, MF_STRING, 501, "&Organizer Window\tAlt+9");
        AppendMenuA(bar, MF_POPUP, (UINT_PTR)window, "&Window");
    }
    AppendMenuA(bar, MF_POPUP, (UINT_PTR)help, "&Help");
    return bar;
}

static void note_layout(HWND hwnd) {
    RECT window, client, edges = {0, 0, 0, 0}, edges_menu = {0, 0, 0, 0};
    POINT origin = {0, 0};
    DWORD style = (DWORD)GetWindowLongA(hwnd, GWL_STYLE), ex = (DWORD)GetWindowLongA(hwnd, GWL_EXSTYLE);

    GetWindowRect(hwnd, &window);
    GetClientRect(hwnd, &client);
    ClientToScreen(hwnd, &origin);
    AdjustWindowRectEx(&edges, style, FALSE, ex);
    AdjustWindowRectEx(&edges_menu, style, TRUE, ex);
    /* content_top: how far below the window's top edge its content starts. */
    note("LAYOUT content_top=%ld without_menu=%ld with_menu=%ld client=%ldx%ld has_menu=%d", origin.y - window.top,
         -edges.top, -edges_menu.top, client.right, client.bottom, GetMenu(hwnd) != NULL);
}

/*
 * Shows a right-click menu the two ways a program can ask for the answer: as
 * the function's result, or as a WM_COMMAND posted to the window.
 */
static void show_popup(HWND hwnd, BOOL returns, const POINT *where) {
    HMENU popup = CreatePopupMenu(), more = CreatePopupMenu();
    POINT at = {220, 140};
    UINT result;

    if (where != NULL) {
        at = *where;
    } else {
        ClientToScreen(hwnd, &at);
    }
    AppendMenuA(more, MF_STRING, 603, "Deep Item");
    AppendMenuA(popup, MF_STRING, 601, "Cu&t\tCtrl+X");
    AppendMenuA(popup, MF_STRING, 602, "&Copy\tCtrl+C");
    AppendMenuA(popup, MF_SEPARATOR, 0, NULL);
    AppendMenuA(popup, MF_STRING, ID_LOOP, "&Loop Mode");
    AppendMenuA(popup, MF_STRING, ID_UNDO, "&Undo");
    AppendMenuA(popup, MF_POPUP, (UINT_PTR)more, "&More");
    result = (UINT)TrackPopupMenu(popup, TPM_LEFTALIGN | TPM_TOPALIGN | (returns ? TPM_RETURNCMD : 0), at.x, at.y, 0, hwnd, NULL);
    note("POPUP result=%u at=%ld,%ld", result, at.x, at.y);
    DestroyMenu(popup);
}

/* Asks Windows for a file to open, the way a program of that time does, and notes the answer. */
static void choose_files(HWND hwnd, BOOL several) {
    static char buffer[4096];
    char joined[1200];
    OPENFILENAMEA ofn;
    char *part;
    int used = 0;

    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = hwnd;
    ofn.lpstrFilter = "Wave files (*.wav)\0*.wav\0Text and data (*.txt;*.dat)\0*.txt;*.dat\0All files (*.*)\0*.*\0";
    ofn.nFilterIndex = 1;
    ofn.lpstrFile = buffer;
    ofn.nMaxFile = sizeof(buffer);
    ofn.lpstrTitle = several ? "Open several sounds" : "Open a sound";
    ofn.Flags = OFN_EXPLORER | OFN_FILEMUSTEXIST | OFN_HIDEREADONLY | (several ? OFN_ALLOWMULTISELECT : 0);
    buffer[0] = 0;
    if (!GetOpenFileNameA(&ofn)) {
        note("OPEN cancelled error=%lu", CommDlgExtendedError());
        return;
    }
    if (!several) {
        note("OPEN file=%s name_at=%u ext_at=%u type=%lu", buffer, ofn.nFileOffset, ofn.nFileExtension, ofn.nFilterIndex);
        return;
    }
    /* Several files come back as their folder, then each name, each ended by a zero. */
    joined[0] = 0;
    for (part = buffer; *part && used < (int)sizeof(joined) - 300; part += strlen(part) + 1) {
        used += snprintf(joined + used, sizeof(joined) - (size_t)used, "%s%s", used ? "|" : "", part);
    }
    note("OPENSEVERAL parts=%s name_at=%u", joined, ofn.nFileOffset);
}

static LRESULT CALLBACK window_proc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    switch (message) {
        case WM_INITMENUPOPUP: {
            HMENU popup = (HMENU)wparam;
            /* Bring states up to date only now, as programs of that time do. */
            EnableMenuItem(popup, ID_UNDO, MF_BYCOMMAND | (dirty ? MF_ENABLED : MF_GRAYED));
            CheckMenuItem(popup, ID_LOOP, MF_BYCOMMAND | (looping ? MF_CHECKED : MF_UNCHECKED));
            if (popup == recent_menu) {
                while (GetMenuItemCount(popup) > 0) {
                    DeleteMenu(popup, 0, MF_BYPOSITION);
                }
                AppendMenuA(popup, MF_STRING, ID_RECENT_FIRST, "one.wav");
                AppendMenuA(popup, MF_STRING, ID_RECENT_FIRST + 1, "two.wav");
                recent_fills++;
            }
            note("INITPOPUP index=%u", (unsigned)LOWORD(lparam));
            return 0;
        }

        case WM_COMMAND: {
            UINT id = LOWORD(wparam);
            /* source 0 = a menu item, 1 = the program's own keyboard shortcut */
            note("COMMAND id=%u source=%u", id, (unsigned)HIWORD(wparam));
            if (id == ID_OPEN || id == ID_OPEN_SEVERAL) {
                choose_files(hwnd, id == ID_OPEN_SEVERAL);
            } else if (id == ID_POPUP_RETURNS || id == ID_POPUP_POSTS) {
                show_popup(hwnd, id == ID_POPUP_RETURNS, NULL);
            } else if (id == ID_NEW) {
                dirty = TRUE;
            } else if (id == ID_LOOP) {
                looping = !looping;
            } else if (id == ID_EXIT) {
                DestroyWindow(hwnd);
            }
            return 0;
        }

        case WM_RBUTTONUP: {
            POINT at;
            GetCursorPos(&at);
            show_popup(hwnd, TRUE, &at);
            return 0;
        }

        case WM_DROPFILES: {
            HDROP drop = (HDROP)wparam;
            char name[MAX_PATH];
            UINT count = DragQueryFileA(drop, 0xFFFFFFFF, NULL, 0);
            name[0] = 0;
            DragQueryFileA(drop, 0, name, sizeof(name));
            note("DROP count=%u first=%s", count, name);
            DragFinish(drop);
            return 0;
        }

        case WM_TIMER:
            if (wparam == TIMER_LAYOUT) {
                KillTimer(hwnd, TIMER_LAYOUT);
                note_layout(hwnd);
            } else if (wparam == TIMER_QUIT) {
                note("TIMEOUT");
                DestroyWindow(hwnd);
            }
            return 0;

        case WM_ERASEBKGND: {
            RECT client;
            HBRUSH brush = CreateSolidBrush(WINDOW_COLOUR);
            GetClientRect(hwnd, &client);
            FillRect((HDC)wparam, &client, brush);
            DeleteObject(brush);
            return 1;
        }

        case WM_CLOSE:
            note("CLOSE");
            DestroyWindow(hwnd);
            return 0;

        case WM_DESTROY:
            note("EXIT recent_fills=%d", recent_fills);
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcA(hwnd, message, wparam, lparam);
}

int WINAPI WinMain(HINSTANCE instance, HINSTANCE previous, LPSTR command_line, int show) {
    static ACCEL shortcuts[] = {{FVIRTKEY | FCONTROL, 'N', ID_NEW}, {FVIRTKEY | FCONTROL, 'Q', ID_EXIT}};
    char path[MAX_PATH];
    WNDCLASSA wc;
    HACCEL accel;
    HWND hwnd;
    MSG msg;
    int hidden = env_number("MENUAPP_HIDDEN", 0);

    (void)previous;
    (void)command_line;

    if (GetEnvironmentVariableA("MENUAPP_LOG", path, sizeof(path)) > 0) {
        log_file = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS,
                               FILE_ATTRIBUTE_NORMAL, NULL);
    }
    if (GetEnvironmentVariableA("MENUAPP_LOAD_SHIM", path, sizeof(path)) > 0) {
        note("SHIM %s", LoadLibraryA(path) ? "loaded directly" : "failed to load");
    }

    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = window_proc;
    wc.hInstance = instance;
    wc.hCursor = LoadCursorA(NULL, (LPCSTR)IDC_ARROW);
    wc.lpszClassName = "AuditionMMenuTest";
    RegisterClassA(&wc);

    hwnd = CreateWindowExA(hidden == 2 ? WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE : 0, wc.lpszClassName, "Menu Test",
                           WS_OVERLAPPEDWINDOW, hidden == 2 ? -30000 : 120, hidden == 2 ? -30000 : 120, 720, 420, NULL,
                           build_menu(env_number("MENUAPP_PLUGINS", 1200)), instance, NULL);
    if (hwnd == NULL) {
        note("FAILED to create the window");
        return 1;
    }
    DragAcceptFiles(hwnd, TRUE);
    note("START");
    note("ARGUMENTS %s", command_line);
    SetTimer(hwnd, TIMER_LAYOUT, 3000, NULL);
    SetTimer(hwnd, TIMER_QUIT, (UINT)env_number("MENUAPP_SECONDS", 60) * 1000, NULL);
    if (hidden == 2) {
        ShowWindow(hwnd, SW_SHOWNOACTIVATE);
    } else if (!hidden) {
        ShowWindow(hwnd, show);
        UpdateWindow(hwnd);
    }

    accel = CreateAcceleratorTableA(shortcuts, 2);
    while (GetMessageA(&msg, NULL, 0, 0) > 0) {
        if (!TranslateAcceleratorA(hwnd, accel, &msg)) {
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
    }
    return 0;
}
