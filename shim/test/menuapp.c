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
 *   MENUAPP_DOCUMENT  1 = a sound is "open": the title names it, with a star
 *                     once it was changed (Edit > Change Something), and
 *                     File > Save Copy As writes a small file saying how
 *                     often it was changed
 *   MENUAPP_SHOW_DIALOG 1 = two seconds after starting, show a dialog laid
 *                     out like an effect's settings, for pictures of fonts
 *   MENUAPP_WORK_SECONDS how long Edit > Work for a While is busy (default 8)
 *   MENUAPP_PLAY_SECONDS how long Edit > Play for a While plays (default 8)
 *   MENUAPP_SCRIPT    commands to choose by itself, as "seconds:command"
 *                     separated by spaces ("3:304 20:305"), for tests on a
 *                     PC where nobody clicks its menus
 *
 * Like Audition, it takes files dropped on its window.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <commdlg.h>
#include <mmsystem.h>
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
#define ID_SAVE_COPY 106
#define ID_SAVE_AS 107
#define ID_EXIT 199
#define ID_RECENT_FIRST 201
#define ID_RECENT_LISTED 251
#define ID_UNDO 301
#define ID_COPY 302
#define ID_LOOP 303
#define ID_CHANGE 304
#define ID_WORK 305
#define ID_PLAY 306
#define ID_SETTINGS 401
#define ID_ABOUT 901
#define ID_PLUGIN_FIRST 1000
#define TIMER_LAYOUT 1
#define TIMER_QUIT 2
#define TIMER_PLAY 3
#define TIMER_DIALOG 4
#define TIMER_SCRIPT 5

/* The colour the window paints itself, so the title bar test knows what to expect. */
#define WINDOW_COLOUR RGB(0x46, 0x60, 0x74)

static HANDLE log_file = INVALID_HANDLE_VALUE;
static BOOL dirty, looping;
static HMENU recent_menu;
static int recent_fills;
static BOOL document;                /* a sound is "open" (MENUAPP_DOCUMENT) */
static int changes;                  /* how often it was changed */
static char last_save_dir[MAX_PATH]; /* where the last save went: the next save window starts there */
static DWORD play_until;
static int play_calls;
static struct {
    DWORD after_ms;
    UINT id;
    BOOL done;
} script[40];
static int script_steps;
static DWORD started_at;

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
    AppendMenuA(file, MF_STRING, ID_SAVE_AS, "Save &As...\tCtrl+Shift+S");
    AppendMenuA(file, MF_STRING, ID_SAVE_COPY, "Save Cop&y As...\tCtrl+Alt+S");
    AppendMenuA(file, MF_SEPARATOR, 0, NULL);
    AppendMenuA(file, MF_POPUP, (UINT_PTR)recent_menu, "&Recent Files");
    AppendMenuA(file, MF_SEPARATOR, 0, NULL);
    if (env_number("MENUAPP_RECENT_FILES", 0)) {
        /* As Audition and most programs of its time list recently used files: numbered, with the whole path. */
        AppendMenuA(file, MF_STRING, ID_RECENT_LISTED, "&1 C:\\Takes\\take one.wav");
        AppendMenuA(file, MF_STRING, ID_RECENT_LISTED + 1, "&2 D:\\Sessions\\mix two.ses");
        AppendMenuA(file, MF_STRING, ID_RECENT_LISTED + 2, "&3 C:\\Takes\\take three.wav");
        AppendMenuA(file, MF_SEPARATOR, 0, NULL);
    }
    AppendMenuA(file, MF_STRING, ID_EXIT, "E&xit\tCtrl+Q");

    AppendMenuA(edit, MF_STRING, ID_UNDO, "&Undo\tCtrl+Z");
    AppendMenuA(edit, MF_STRING, ID_COPY, "&Copy\tCtrl+C");
    AppendMenuA(edit, MF_SEPARATOR, 0, NULL);
    AppendMenuA(edit, MF_STRING, ID_LOOP, "&Loop Mode\tF8");
    AppendMenuA(edit, MF_SEPARATOR, 0, NULL);
    AppendMenuA(edit, MF_STRING, ID_POPUP_RETURNS, "Popup Menu (returns)");
    AppendMenuA(edit, MF_STRING, ID_POPUP_POSTS, "Popup Menu (posts)");
    AppendMenuA(edit, MF_SEPARATOR, 0, NULL);
    AppendMenuA(edit, MF_STRING, ID_CHANGE, "Change &Something");
    AppendMenuA(edit, MF_STRING, ID_WORK, "&Work for a While");
    AppendMenuA(edit, MF_STRING, ID_PLAY, "&Play for a While");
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

/* The title of a program with a sound open: its name, and a star while there are changes not saved. */
static void show_title(HWND hwnd) {
    if (document) {
        SetWindowTextA(hwnd, dirty ? "Menu Test - demo take.wav*" : "Menu Test - demo take.wav");
    }
}

/* The program's own part of its save window. An answer given in the window's place never starts it. */
static UINT_PTR CALLBACK save_hook(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam) {
    (void)dialog;
    (void)wparam;
    (void)lparam;
    if (message == WM_INITDIALOG) {
        note("SAVEHOOK the program's own part of the save window was started");
    }
    return 0;
}

/*
 * Save As and Save Copy As, the way a program of that time asks: the save
 * window is given the sound's name, the folder of the last save, and a part
 * of the program's own. What gets written says how often the sound was
 * changed, so two copies of the same state are the same file.
 */
static void save_sound(HWND hwnd, BOOL copy) {
    static char buffer[1024];
    char text[80];
    OPENFILENAMEA ofn;
    HANDLE file;
    DWORD written = 0;
    UINT id = copy ? ID_SAVE_COPY : ID_SAVE_AS;

    memset(&ofn, 0, sizeof(ofn));
    ofn.lStructSize = sizeof(ofn);
    ofn.hwndOwner = hwnd;
    ofn.lpstrFilter = "Windows PCM (*.wav)\0*.wav\0Raw data (*.pcm;*.raw)\0*.pcm;*.raw\0";
    ofn.nFilterIndex = 1;
    ofn.lpstrFile = buffer;
    ofn.nMaxFile = sizeof(buffer);
    ofn.lpstrInitialDir = last_save_dir[0] ? last_save_dir : NULL;
    ofn.lpstrTitle = copy ? "Save Copy As" : "Save Waveform As";
    ofn.lpstrDefExt = "wav";
    ofn.Flags = OFN_EXPLORER | OFN_OVERWRITEPROMPT | OFN_HIDEREADONLY | OFN_ENABLEHOOK;
    ofn.lpfnHook = save_hook;
    lstrcpynA(buffer, document ? "demo take.wav" : "", sizeof(buffer));
    note("SAVEASK id=%u folder=%s", id, last_save_dir);
    if (!GetSaveFileNameA(&ofn)) {
        note("SAVE cancelled id=%u error=%lu", id, CommDlgExtendedError());
        return;
    }
    file = CreateFileA(buffer, GENERIC_WRITE, 0, NULL, CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, NULL);
    if (file == INVALID_HANDLE_VALUE) {
        note("SAVE failed id=%u error=%lu file=%s", id, GetLastError(), buffer);
        return;
    }
    snprintf(text, sizeof(text), "demo take, changed %d times\n", changes);
    WriteFile(file, text, (DWORD)strlen(text), &written, NULL);
    CloseHandle(file);
    note("SAVED id=%u changes=%d file=%s name_at=%u ext_at=%u type=%lu", id, changes, buffer, ofn.nFileOffset,
         ofn.nFileExtension, ofn.nFilterIndex);
    if (ofn.nFileOffset > 1 && ofn.nFileOffset < sizeof(last_save_dir)) {
        memcpy(last_save_dir, buffer, ofn.nFileOffset - 1u);
        last_save_dir[ofn.nFileOffset - 1u] = 0;
    }
    if (!copy) {
        dirty = FALSE;
        show_title(hwnd);
    }
}

/*
 * Busy the way a program is while it works an effect into a sound: inside a
 * command, with a loop of its own that keeps its windows alive. Whatever
 * arrives meanwhile is handled in the middle of the work.
 */
static void work_for_a_while(void) {
    DWORD until = GetTickCount() + (DWORD)env_number("MENUAPP_WORK_SECONDS", 8) * 1000;
    MSG msg;

    note("WORK begins");
    while ((LONG)(until - GetTickCount()) > 0) {
        while (PeekMessageA(&msg, NULL, 0, 0, PM_REMOVE)) {
            if (msg.message == WM_QUIT) {
                PostQuitMessage((int)msg.wParam);
                note("WORK cut short");
                return;
            }
            TranslateMessage(&msg);
            DispatchMessageA(&msg);
        }
        Sleep(5);
    }
    note("WORK ends");
}

/*
 * What playing and recording look like from outside: a block of sound handed
 * to Windows every fifth of a second. No sound device is opened (a test Mac
 * may have none); Windows turns the blocks down, which is noted once.
 */
static void play_a_block(HWND hwnd) {
    static WAVEHDR block;
    static char sound[64];
    UINT out, in;

    if ((LONG)(play_until - GetTickCount()) <= 0) {
        KillTimer(hwnd, TIMER_PLAY);
        note("PLAY ends after %d blocks", play_calls);
        return;
    }
    block.lpData = sound;
    block.dwBufferLength = sizeof(sound);
    block.dwFlags = WHDR_PREPARED;
    out = waveOutWrite(NULL, &block, sizeof(block));
    in = waveInAddBuffer(NULL, &block, sizeof(block));
    if (play_calls++ == 0) {
        note("PLAY begins: Windows answered %u to a block to play and %u to a block to record into", out, in);
    }
}

/* MENUAPP_SCRIPT: commands the program chooses by itself, each at its time. */
static void read_script(void) {
    char text[600], *at = text;

    if (GetEnvironmentVariableA("MENUAPP_SCRIPT", text, sizeof(text)) == 0) {
        return;
    }
    while (*at && script_steps < (int)(sizeof(script) / sizeof(script[0]))) {
        char *colon = strchr(at, ':');
        if (colon == NULL) {
            break;
        }
        script[script_steps].after_ms = (DWORD)atoi(at) * 1000;
        script[script_steps].id = (UINT)atoi(colon + 1);
        script_steps++;
        at = strchr(colon, ' ');
        if (at == NULL) {
            break;
        }
        at++;
    }
}

static void run_script(HWND hwnd) {
    DWORD passed = GetTickCount() - started_at;
    int i;

    for (i = 0; i < script_steps; i++) {
        if (!script[i].done && passed >= script[i].after_ms) {
            script[i].done = TRUE;
            PostMessageA(hwnd, WM_COMMAND, MAKEWPARAM(script[i].id, 0), 0);
        }
    }
}

/* A font asked for the way a dialog of 2004 asks, and what came of it. */
static void note_font(HWND hwnd) {
    HFONT font = CreateFontA(-11, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, 0, 0, "MS Sans Serif");
    HFONT other = CreateFontA(-11, 0, 0, 0, FW_NORMAL, 0, 0, 0, DEFAULT_CHARSET, 0, 0, 0, 0, "Courier New");
    LOGFONTA made, made_other;
    HDC dc = GetDC(hwnd);
    HGDIOBJ before;
    SIZE size = {0, 0};
    char face[64] = "";

    memset(&made, 0, sizeof(made));
    memset(&made_other, 0, sizeof(made_other));
    GetObjectA(font, sizeof(made), &made);
    GetObjectA(other, sizeof(made_other), &made_other);
    before = SelectObject(dc, font);
    GetTextExtentPoint32A(dc, "Amplification 0123456789", 24, &size);
    GetTextFaceA(dc, sizeof(face), face);
    SelectObject(dc, before);
    ReleaseDC(hwnd, dc);
    note("FONT weight=%ld width=%ld drawn_with=%s other_weight=%ld", made.lfWeight, size.cx, face, made_other.lfWeight);
    DeleteObject(font);
    DeleteObject(other);
}

/* ---- a dialog laid out like an effect's settings, for pictures of fonts ---- */

static WORD *put_text(WORD *at, const char *text) {
    while (*text) {
        *at++ = (WORD)(unsigned char)*text++;
    }
    *at++ = 0;
    return at;
}

/* kind: 0x80 button, 0x81 edit field, 0x82 text, 0x83 list */
static WORD *put_control(WORD *at, WORD kind, DWORD style, int x, int y, int w, int h, WORD id, const char *text) {
    DLGITEMTEMPLATE *item;

    at = (WORD *)(((UINT_PTR)at + 3) & ~(UINT_PTR)3);
    item = (DLGITEMTEMPLATE *)at;
    item->style = style | WS_CHILD | WS_VISIBLE;
    item->dwExtendedStyle = 0;
    item->x = (short)x;
    item->y = (short)y;
    item->cx = (short)w;
    item->cy = (short)h;
    item->id = id;
    at = (WORD *)(item + 1);
    *at++ = 0xFFFF;
    *at++ = kind;
    at = put_text(at, text);
    *at++ = 0;
    return at;
}

static INT_PTR CALLBACK dialog_proc(HWND dialog, UINT message, WPARAM wparam, LPARAM lparam) {
    (void)lparam;
    if (message == WM_INITDIALOG) {
        static const char *const presets[] = {"3dB Boost", "6dB Cut", "Center Wedge", "Fade In Left", "Pan Hard Right"};
        int i;
        for (i = 0; i < 5; i++) {
            SendDlgItemMessageA(dialog, 20, LB_ADDSTRING, 0, (LPARAM)presets[i]);
        }
        SendDlgItemMessageA(dialog, 20, LB_SETCURSEL, 1, 0);
        CheckDlgButton(dialog, 21, BST_CHECKED);
        CheckDlgButton(dialog, 23, BST_CHECKED);
        return TRUE;
    }
    if (message == WM_COMMAND && (LOWORD(wparam) == IDOK || LOWORD(wparam) == IDCANCEL)) {
        DestroyWindow(dialog);
        return TRUE;
    }
    return FALSE;
}

static void show_dialog(HWND hwnd) {
    static WORD memory[1024];
    DLGTEMPLATE *header = (DLGTEMPLATE *)memory;
    WORD *at;
    HWND dialog;
    RECT rect;

    memset(memory, 0, sizeof(memory));
    header->style = WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_SETFONT | DS_MODALFRAME;
    header->cdit = 15;
    header->cx = 260;
    header->cy = 150;
    at = (WORD *)(header + 1);
    *at++ = 0; /* no menu */
    *at++ = 0; /* the usual kind of dialog */
    at = put_text(at, "Amplify");
    *at++ = 8; /* point size, then the font: what a program of 2004 asks for */
    at = put_text(at, "MS Sans Serif");

    at = put_control(at, 0x80, BS_GROUPBOX, 6, 4, 162, 66, 10, "Constant Amplification");
    at = put_control(at, 0x82, SS_LEFT, 14, 20, 60, 9, 11, "Amplification");
    at = put_control(at, 0x82, SS_LEFT, 14, 36, 20, 9, 12, "Left");
    at = put_control(at, 0x81, ES_AUTOHSCROLL | WS_BORDER, 100, 34, 36, 12, 13, "3.52");
    at = put_control(at, 0x82, SS_LEFT, 140, 36, 14, 9, 14, "dB");
    at = put_control(at, 0x82, SS_LEFT, 14, 52, 20, 9, 15, "Right");
    at = put_control(at, 0x81, ES_AUTOHSCROLL | WS_BORDER, 100, 50, 36, 12, 16, "-1.5");
    at = put_control(at, 0x82, SS_LEFT, 140, 52, 14, 9, 17, "dB");
    at = put_control(at, 0x82, SS_LEFT, 176, 6, 40, 9, 18, "Presets");
    at = put_control(at, 0x83, LBS_NOTIFY | WS_BORDER | WS_VSCROLL, 176, 17, 78, 56, 20, "");
    at = put_control(at, 0x80, BS_AUTOCHECKBOX, 6, 78, 120, 10, 21, "Lock Left/Right");
    at = put_control(at, 0x80, BS_AUTORADIOBUTTON, 6, 92, 110, 10, 22, "Linear Fades");
    at = put_control(at, 0x80, BS_AUTORADIOBUTTON, 6, 104, 110, 10, 23, "Logarithmic Fades");
    at = put_control(at, 0x80, BS_DEFPUSHBUTTON, 148, 130, 50, 14, IDOK, "OK");
    at = put_control(at, 0x80, BS_PUSHBUTTON, 204, 130, 50, 14, IDCANCEL, "Cancel");
    (void)at;

    dialog = CreateDialogIndirectParamA(GetModuleHandleA(NULL), header, hwnd, dialog_proc, 0);
    if (dialog == NULL) {
        note("DIALOG failed error=%lu", GetLastError());
        return;
    }
    SetWindowPos(dialog, HWND_TOP, 220, 220, 0, 0, SWP_NOSIZE);
    ShowWindow(dialog, SW_SHOW);
    UpdateWindow(dialog);
    GetWindowRect(dialog, &rect);
    note("DIALOG rect=%ld,%ld,%ld,%ld", rect.left, rect.top, rect.right, rect.bottom);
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
                show_title(hwnd);
            } else if (id == ID_CHANGE) {
                changes++;
                dirty = TRUE;
                show_title(hwnd);
            } else if (id == ID_SAVE_AS || id == ID_SAVE_COPY) {
                save_sound(hwnd, id == ID_SAVE_COPY);
            } else if (id == ID_WORK) {
                work_for_a_while();
            } else if (id == ID_PLAY) {
                play_until = GetTickCount() + (DWORD)env_number("MENUAPP_PLAY_SECONDS", 8) * 1000;
                play_calls = 0;
                SetTimer(hwnd, TIMER_PLAY, 200, NULL);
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
                note_font(hwnd);
                note_layout(hwnd);
            } else if (wparam == TIMER_PLAY) {
                play_a_block(hwnd);
            } else if (wparam == TIMER_SCRIPT) {
                run_script(hwnd);
            } else if (wparam == TIMER_DIALOG) {
                KillTimer(hwnd, TIMER_DIALOG);
                show_dialog(hwnd);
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
    wc.hIcon = LoadIconA(instance, MAKEINTRESOURCEA(1)); /* when built with an icon of its own, as Audition has */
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
    document = env_number("MENUAPP_DOCUMENT", 0) != 0;
    show_title(hwnd);
    if (env_number("MENUAPP_SHOW_DIALOG", 0)) {
        SetTimer(hwnd, TIMER_DIALOG, 2000, NULL);
    }
    started_at = GetTickCount();
    read_script();
    if (script_steps > 0) {
        SetTimer(hwnd, TIMER_SCRIPT, 250, NULL);
    }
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
