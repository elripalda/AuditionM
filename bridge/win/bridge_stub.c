/*
 * Stand-in VST 2 plug-in (32-bit Windows DLL).
 *
 * Audition loads this like any VST effect. It does no audio work itself:
 * every call is forwarded over a local TCP connection to the native Mac
 * helper, which hosts the real Audio Unit.
 *
 * Which Audio Unit a copy of this DLL stands for is read from a text file
 * with the same name and the extension ".aubridge" next to the DLL:
 *
 *     type=aufx
 *     subtype=lpas
 *     manufacturer=appl
 *     name=AULowpass
 *     inputs=2          (optional, with outputs= and params=)
 *     outputs=2
 *     params=2
 *
 * The codes may also be written as hex numbers (0x61756678). When the three
 * counts are given, the stand-in does not contact the helper until the plugin
 * is actually used, so a host can scan hundreds of stand-ins quickly.
 *
 * If the helper cannot be reached, audio passes through unchanged.
 */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../protocol.h"
#include "vst2_abi.h"

#define MAX_CHANNELS 8

typedef struct Bridge {
    AEffect fx; /* must stay first: the host holds a pointer to it */
    HostCallback host;
    SOCKET sock;
    CRITICAL_SECTION lock;
    int connected;
    float sampleRate;
    int blockSize;
    uint32_t type, subtype, manufacturer;
    char name[64];
    float *scratch; /* for the accumulating process() variant */
    int scratchFrames;
    void *chunk; /* last state handed to the host */
    int everTried; /* connecting on demand: when it was last attempted */
    DWORD lastAttempt;
    HWND editor;     /* the small panel shown inside the host's effect dialog */
    HWND hostDialog; /* that dialog itself */
    int wantHidden;  /* keep the host's dialog out of sight while the plugin's window is up */
    int pollFailures;
    struct {
        int16_t top, left, bottom, right;
    } rect;
} Bridge;

static HINSTANCE g_module;

static void ensure_connected(Bridge *b);

/* ------------------------------------------------------------------ */
/* Socket helpers                                                      */
/* ------------------------------------------------------------------ */

static int send_all(SOCKET s, const void *data, int bytes) {
    const char *p = (const char *)data;
    while (bytes > 0) {
        int n = send(s, p, bytes, 0);
        if (n <= 0) return 0;
        p += n;
        bytes -= n;
    }
    return 1;
}

static int recv_all(SOCKET s, void *data, int bytes) {
    char *p = (char *)data;
    while (bytes > 0) {
        int n = recv(s, p, bytes, 0);
        if (n <= 0) return 0;
        p += n;
        bytes -= n;
    }
    return 1;
}

static int recv_discard(SOCKET s, int bytes) {
    char junk[512];
    while (bytes > 0) {
        int want = bytes < (int)sizeof(junk) ? bytes : (int)sizeof(junk);
        if (!recv_all(s, junk, want)) return 0;
        bytes -= want;
    }
    return 1;
}

static void drop_connection(Bridge *b) {
    if (b->sock != INVALID_SOCKET) {
        closesocket(b->sock);
        b->sock = INVALID_SOCKET;
    }
    b->connected = 0;
}

/*
 * One request and its reply. `out` receives up to outCap reply bytes; the
 * number actually sent by the helper is stored in *outBytes when not NULL.
 * Returns 1 when the helper answered with status 0.
 */
static int call(Bridge *b, uint32_t op, uint32_t a, uint32_t bb, const void *payload, uint32_t bytes,
                AubrReply *replyOut, void *out, uint32_t outCap, uint32_t *outBytes) {
    AubrRequest req;
    AubrReply reply;
    int ok = 0;

    if (outBytes) *outBytes = 0;
    ensure_connected(b);
    if (!b->connected) return 0;

    req.magic = AUBR_MAGIC;
    req.op = op;
    req.a = a;
    req.b = bb;
    req.bytes = bytes;

    EnterCriticalSection(&b->lock);
    if (b->connected && send_all(b->sock, &req, sizeof(req)) && (bytes == 0 || send_all(b->sock, payload, (int)bytes)) &&
        recv_all(b->sock, &reply, sizeof(reply))) {
        uint32_t take = reply.bytes < outCap ? reply.bytes : outCap;
        if ((take == 0 || recv_all(b->sock, out, (int)take)) &&
            (reply.bytes == take || recv_discard(b->sock, (int)(reply.bytes - take)))) {
            if (outBytes) *outBytes = take;
            if (replyOut) *replyOut = reply;
            ok = (reply.status == 0);
        } else {
            drop_connection(b);
        }
    } else {
        drop_connection(b);
    }
    LeaveCriticalSection(&b->lock);
    return ok;
}

static int helper_port(void) {
    char value[16];
    DWORD n = GetEnvironmentVariableA("AUBRIDGE_PORT", value, sizeof(value));
    if (n > 0 && n < sizeof(value)) {
        int port = atoi(value);
        if (port > 0 && port < 65536) return port;
    }
    return AUBR_DEFAULT_PORT;
}

static int connect_helper(Bridge *b) {
    struct sockaddr_in addr;
    BOOL nodelay = TRUE;
    SOCKET s = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (s == INVALID_SOCKET) return 0;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((u_short)helper_port());
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        closesocket(s);
        return 0;
    }
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char *)&nodelay, sizeof(nodelay));
    b->sock = s;
    b->connected = 1;
    return 1;
}

/* ------------------------------------------------------------------ */
/* The description file next to the DLL                                */
/* ------------------------------------------------------------------ */

static uint32_t fourcc(const char *s) {
    uint32_t v = 0;
    int i;
    for (i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)(s[i] ? s[i] : ' ');
        v = (v << 8) | c;
        if (!s[i]) break;
    }
    for (; i < 3; i++) v = (v << 8) | ' ';
    return v;
}

static uint32_t parse_code(const char *s) {
    if (s[0] == '0' && (s[1] == 'x' || s[1] == 'X')) return (uint32_t)strtoul(s, NULL, 16);
    return fourcc(s);
}

static void trim(char *s) {
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == '\r' || s[n - 1] == '\n' || s[n - 1] == ' ' || s[n - 1] == '\t')) s[--n] = 0;
}

static int read_description(Bridge *b, int *inputs, int *outputs, int *params, int32_t *id) {
    char path[MAX_PATH];
    char line[256];
    char *dot;
    FILE *f;
    int found = 0;

    if (!GetModuleFileNameA(g_module, path, sizeof(path) - 12)) return 0;
    dot = strrchr(path, '.');
    if (!dot) dot = path + strlen(path);
    strcpy(dot, ".aubridge");

    f = fopen(path, "r");
    if (!f) return 0;
    while (fgets(line, sizeof(line), f)) {
        char *eq = strchr(line, '=');
        if (!eq) continue;
        *eq++ = 0;
        trim(line);
        trim(eq);
        if (!strcmp(line, "type")) {
            b->type = parse_code(eq);
            found |= 1;
        } else if (!strcmp(line, "subtype")) {
            b->subtype = parse_code(eq);
            found |= 2;
        } else if (!strcmp(line, "manufacturer")) {
            b->manufacturer = parse_code(eq);
            found |= 4;
        } else if (!strcmp(line, "name")) {
            strncpy(b->name, eq, sizeof(b->name) - 1);
        } else if (!strcmp(line, "inputs")) {
            *inputs = atoi(eq);
        } else if (!strcmp(line, "outputs")) {
            *outputs = atoi(eq);
        } else if (!strcmp(line, "params")) {
            *params = atoi(eq);
        } else if (!strcmp(line, "id")) {
            *id = (int32_t)strtoul(eq, NULL, 0);
        }
    }
    fclose(f);
    return found == 7;
}

/* ------------------------------------------------------------------ */
/* Connecting                                                          */
/* ------------------------------------------------------------------ */

/* Connects and asks the helper to load the Audio Unit. */
static int open_remote(Bridge *b, AubrReply *reply, AubrOpenReply *opened) {
    AubrOpen request;
    uint32_t got = 0;

    if (!connect_helper(b)) return 0;
    request.type = b->type;
    request.subtype = b->subtype;
    request.manufacturer = b->manufacturer;
    request.sampleRate = b->sampleRate;
    request.blockSize = (uint32_t)b->blockSize;
    if (call(b, AUBR_OPEN, 0, 0, &request, sizeof(request), reply, opened, sizeof(*opened), &got) &&
        got == sizeof(*opened))
        return 1;
    EnterCriticalSection(&b->lock);
    drop_connection(b);
    LeaveCriticalSection(&b->lock);
    return 0;
}

/* Connects on first use, and retries at most every two seconds after a failure. */
static void ensure_connected(Bridge *b) {
    AubrReply reply;
    AubrOpenReply opened;
    DWORD now;

    if (b->connected) return;
    EnterCriticalSection(&b->lock);
    now = GetTickCount();
    if (!b->connected && (!b->everTried || now - b->lastAttempt >= 2000)) {
        b->everTried = 1;
        b->lastAttempt = now;
        open_remote(b, &reply, &opened);
    }
    LeaveCriticalSection(&b->lock);
}

/* ------------------------------------------------------------------ */
/* Plug-in callbacks                                                   */
/* ------------------------------------------------------------------ */

static void copy_text(char *dst, const char *src, size_t max) {
    size_t n = strlen(src);
    if (n > max) n = max;
    memcpy(dst, src, n);
    dst[n] = 0;
}

static void send_format(Bridge *b) {
    AubrFormat fmt;
    if (!b->connected) return; /* an on-demand connect sends the current format anyway */
    fmt.sampleRate = b->sampleRate;
    fmt.blockSize = (uint32_t)b->blockSize;
    call(b, AUBR_SET_FORMAT, 0, 0, &fmt, sizeof(fmt), NULL, NULL, 0, NULL);
}

static void __cdecl process_replacing(AEffect *fx, float **inputs, float **outputs, int32_t frames) {
    Bridge *b = (Bridge *)fx->object;
    int nin = fx->numInputs, nout = fx->numOutputs;
    int i, done = 0;

    if (frames <= 0) return;
    ensure_connected(b);
    if (b->connected) {
        AubrRequest req;
        AubrReply reply;
        req.magic = AUBR_MAGIC;
        req.op = AUBR_PROCESS;
        req.a = (uint32_t)frames;
        req.b = ((uint32_t)nin << 16) | (uint32_t)nout;
        req.bytes = (uint32_t)(nin * frames) * sizeof(float);

        EnterCriticalSection(&b->lock);
        if (b->connected && send_all(b->sock, &req, sizeof(req))) {
            int ok = 1;
            for (i = 0; i < nin && ok; i++) ok = send_all(b->sock, inputs[i], frames * (int)sizeof(float));
            if (ok) ok = recv_all(b->sock, &reply, sizeof(reply));
            if (ok && reply.status == 0 && reply.bytes == (uint32_t)(nout * frames) * sizeof(float)) {
                for (i = 0; i < nout && ok; i++) ok = recv_all(b->sock, outputs[i], frames * (int)sizeof(float));
                done = ok;
            } else if (ok) {
                ok = recv_discard(b->sock, (int)reply.bytes);
            }
            if (!ok) drop_connection(b);
        } else {
            drop_connection(b);
        }
        LeaveCriticalSection(&b->lock);
    }

    if (!done) {
        /* Helper unreachable: pass the audio through untouched. */
        for (i = 0; i < nout; i++) {
            if (nin > 0) {
                const float *src = inputs[i < nin ? i : nin - 1];
                if (src != outputs[i]) memmove(outputs[i], src, (size_t)frames * sizeof(float));
            } else {
                memset(outputs[i], 0, (size_t)frames * sizeof(float));
            }
        }
    }
}

/* Older hosts call this variant, which must add to what is in the output. */
static void __cdecl process_adding(AEffect *fx, float **inputs, float **outputs, int32_t frames) {
    Bridge *b = (Bridge *)fx->object;
    int nout = fx->numOutputs;
    float *temp[MAX_CHANNELS];
    int i, j;

    if (frames <= 0 || nout <= 0) return;
    if (b->scratchFrames < frames) {
        float *grown = (float *)realloc(b->scratch, (size_t)nout * (size_t)frames * sizeof(float));
        if (!grown) return;
        b->scratch = grown;
        b->scratchFrames = frames;
    }
    for (i = 0; i < nout; i++) temp[i] = b->scratch + (size_t)i * (size_t)b->scratchFrames;
    process_replacing(fx, inputs, temp, frames);
    for (i = 0; i < nout; i++)
        for (j = 0; j < frames; j++) outputs[i][j] += temp[i][j];
}

static void __cdecl set_parameter(AEffect *fx, int32_t index, float value) {
    Bridge *b = (Bridge *)fx->object;
    call(b, AUBR_SET_PARAM, (uint32_t)index, 0, &value, sizeof(value), NULL, NULL, 0, NULL);
}

static float __cdecl get_parameter(AEffect *fx, int32_t index) {
    Bridge *b = (Bridge *)fx->object;
    float value = 0.0f;
    uint32_t got = 0;
    if (call(b, AUBR_GET_PARAM, (uint32_t)index, 0, NULL, 0, NULL, &value, sizeof(value), &got) && got == sizeof(value))
        return value;
    return 0.0f;
}

/* ------------------------------------------------------------------ */
/* The panel inside the host's effect dialog                           */
/* ------------------------------------------------------------------ */

/*
 * The plugin's real interface is a native Mac window opened by the helper,
 * because a Mac view cannot be placed inside a Windows dialog. What the host
 * embeds is this small panel, which says so and can bring that window back.
 */
#define EDITOR_WIDTH 430
#define EDITOR_HEIGHT 96
#define EDITOR_CLASS "AUBridgePanel"
#define ID_SHOW_BUTTON 1001
#define ID_MESSAGE 1002

static const char TEXT_OPEN[] =
    "This plugin's own window is open on your Mac screen.\nAdjust it there, then use Preview and OK here.";
static const char TEXT_FAILED[] =
    "The plugin's own window could not be opened.\nPreview and OK still work with its current settings.";

/*
 * The plugin's Mac window carries its own Preview, Cancel and OK buttons, so
 * the host's dialog can stay out of sight. A timer on the panel asks the
 * helper what was clicked and presses the matching button in the host's
 * dialog. Whenever that cannot work, the host's dialog is shown again, so the
 * user always has a way to finish.
 */
#define ID_POLL_TIMER 1

typedef struct {
    const char *first;
    const char *second;
    HWND found;
} ButtonSearch;

static BOOL CALLBACK match_button(HWND child, LPARAM param) {
    ButtonSearch *search = (ButtonSearch *)param;
    char kind[32], text[64], plain[64];
    int i, j = 0;

    if (!GetClassNameA(child, kind, sizeof(kind)) || lstrcmpiA(kind, "Button")) return TRUE;
    text[0] = 0;
    GetWindowTextA(child, text, sizeof(text));
    for (i = 0; text[i] && j < (int)sizeof(plain) - 1; i++) {
        if (text[i] != '&') plain[j++] = text[i]; /* "&" only marks a keyboard shortcut */
    }
    plain[j] = 0;
    if (!lstrcmpiA(plain, search->first) || (search->second && !lstrcmpiA(plain, search->second))) {
        search->found = child;
        return FALSE;
    }
    return TRUE;
}

/* A button of the host's dialog, by either of two captions. */
static HWND find_button(HWND dialog, const char *first, const char *second) {
    ButtonSearch search;
    search.first = first;
    search.second = second;
    search.found = NULL;
    if (dialog) EnumChildWindows(dialog, match_button, (LPARAM)&search);
    return search.found;
}

static void show_host(Bridge *b) {
    b->wantHidden = 0;
    if (b->hostDialog && IsWindow(b->hostDialog)) {
        ShowWindow(b->hostDialog, SW_SHOW);
        SetForegroundWindow(b->hostDialog);
    }
}

static void poll_actions(Bridge *b) {
    AubrReply reply;
    HWND button = NULL;
    int previewing;

    if (!b->hostDialog || !IsWindow(b->hostDialog)) return;
    /* The host shows its dialog after asking for this panel, so hide it from here. */
    if (b->wantHidden && IsWindowVisible(b->hostDialog)) ShowWindow(b->hostDialog, SW_HIDE);

    previewing = !find_button(b->hostDialog, "Preview", NULL) && find_button(b->hostDialog, "Stop", NULL);
    if (!call(b, AUBR_POLL_ACTION, previewing ? 1 : 0, 0, NULL, 0, &reply, NULL, 0, NULL)) {
        if (++b->pollFailures >= 3) show_host(b);
        return;
    }
    b->pollFailures = 0;

    switch (reply.a) {
    case AUBR_ACT_PREVIEW:
        button = find_button(b->hostDialog, "Preview", "Stop");
        break;
    case AUBR_ACT_OK:
        button = find_button(b->hostDialog, "OK", NULL);
        break;
    case AUBR_ACT_CANCEL:
        button = find_button(b->hostDialog, "Cancel", NULL);
        break;
    case AUBR_ACT_SHOW_HOST:
        show_host(b);
        return;
    default:
        return;
    }
    if (button)
        PostMessageA(GetParent(button), WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(button), BN_CLICKED), (LPARAM)button);
    else
        show_host(b);
}

static LRESULT CALLBACK editor_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_TIMER && wparam == ID_POLL_TIMER) {
        Bridge *b = (Bridge *)GetWindowLongPtrA(window, GWLP_USERDATA);
        if (b) poll_actions(b);
        return 0;
    }
    if (message == WM_COMMAND && LOWORD(wparam) == ID_SHOW_BUTTON) {
        Bridge *b = (Bridge *)GetWindowLongPtrA(window, GWLP_USERDATA);
        if (b) {
            int shown = call(b, AUBR_SHOW_EDITOR, 1, 0, NULL, 0, NULL, NULL, 0, NULL);
            SetDlgItemTextA(window, ID_MESSAGE, shown ? TEXT_OPEN : TEXT_FAILED);
        }
        return 0;
    }
    return DefWindowProcA(window, message, wparam, lparam);
}

/* Returns 1 when the Mac-side window is showing, 2 when only the panel is. */
static intptr_t editor_open(Bridge *b, HWND parent) {
    WNDCLASSA wc;
    HFONT font;
    HWND child;
    int shown;

    if (b->editor) return 1;
    /* Use the host dialog's own font, so this panel reads like the rest of it. */
    font = (HFONT)SendMessageA(parent, WM_GETFONT, 0, 0);
    if (!font && GetParent(parent)) font = (HFONT)SendMessageA(GetParent(parent), WM_GETFONT, 0, 0);
    if (!font) font = (HFONT)GetStockObject(DEFAULT_GUI_FONT);
    memset(&wc, 0, sizeof(wc));
    wc.lpfnWndProc = editor_proc;
    wc.hInstance = g_module;
    wc.hCursor = LoadCursorA(NULL, IDC_ARROW);
    wc.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
    wc.lpszClassName = EDITOR_CLASS;
    RegisterClassA(&wc); /* fails harmlessly when it is already registered */

    b->editor = CreateWindowExA(0, EDITOR_CLASS, "", WS_CHILD | WS_VISIBLE, 0, 0, EDITOR_WIDTH, EDITOR_HEIGHT, parent,
                                NULL, g_module, NULL);
    if (!b->editor) return 0;
    SetWindowLongPtrA(b->editor, GWLP_USERDATA, (LONG_PTR)b);

    shown = call(b, AUBR_SHOW_EDITOR, 1, 0, NULL, 0, NULL, NULL, 0, NULL);

    child = CreateWindowExA(0, "STATIC", shown ? TEXT_OPEN : TEXT_FAILED, WS_CHILD | WS_VISIBLE, 10, 8,
                            EDITOR_WIDTH - 20, 44, b->editor, (HMENU)(INT_PTR)ID_MESSAGE, g_module, NULL);
    if (child) SendMessageA(child, WM_SETFONT, (WPARAM)font, TRUE);
    child = CreateWindowExA(0, "BUTTON", "Show the plugin window", WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON, 10, 58, 190,
                            26, b->editor, (HMENU)(INT_PTR)ID_SHOW_BUTTON, g_module, NULL);
    if (child) SendMessageA(child, WM_SETFONT, (WPARAM)font, TRUE);

    /*
     * Hide the host's dialog only when it is clearly one: a separate window
     * owned by another, with OK and Cancel buttons to press on the user's
     * behalf. Otherwise leave everything visible.
     */
    b->hostDialog = GetAncestor(parent, GA_ROOT);
    b->pollFailures = 0;
    b->wantHidden = 0;
    if (shown && b->hostDialog && GetWindow(b->hostDialog, GW_OWNER) && find_button(b->hostDialog, "OK", NULL) &&
        find_button(b->hostDialog, "Cancel", NULL)) {
        char keep[8];
        DWORD n = GetEnvironmentVariableA("AUBRIDGE_KEEP_DIALOG", keep, sizeof(keep));
        if (!(n > 0 && n < sizeof(keep) && keep[0] == '1')) b->wantHidden = 1;
    }
    SetTimer(b->editor, ID_POLL_TIMER, 150, NULL);
    return shown ? 1 : 2;
}

static void editor_close(Bridge *b) {
    if (b->editor) {
        KillTimer(b->editor, ID_POLL_TIMER);
        DestroyWindow(b->editor);
        b->editor = NULL;
    }
    /* Should the host keep its dialog open after this, it must not stay hidden. */
    if (b->wantHidden && b->hostDialog && IsWindow(b->hostDialog) && !IsWindowVisible(b->hostDialog))
        ShowWindow(b->hostDialog, SW_SHOW);
    b->wantHidden = 0;
    b->hostDialog = NULL;
    if (b->connected) call(b, AUBR_SHOW_EDITOR, 0, 0, NULL, 0, NULL, NULL, 0, NULL);
}

static intptr_t __cdecl dispatcher(AEffect *fx, int32_t opcode, int32_t index, intptr_t value, void *ptr, float opt) {
    Bridge *b = (Bridge *)fx->object;
    AubrParamInfo info;
    uint32_t got = 0;

    switch (opcode) {
    case FX_OPEN:
        return 0;

    case FX_EDIT_GET_RECT:
        if (!ptr) return 0;
        b->rect.top = 0;
        b->rect.left = 0;
        b->rect.bottom = EDITOR_HEIGHT;
        b->rect.right = EDITOR_WIDTH;
        *(void **)ptr = &b->rect;
        return 1;

    case FX_EDIT_OPEN:
        return editor_open(b, (HWND)ptr);

    case FX_EDIT_CLOSE:
        editor_close(b);
        return 0;

    case FX_EDIT_IDLE:
        return 0;

    case FX_PRIVATE_TEST_ACTION:
        /* Automated tests only: queue an action as if a button had been clicked. */
        return call(b, AUBR_TEST_ACTION, (uint32_t)index, 0, NULL, 0, NULL, NULL, 0, NULL) ? 1 : 0;

    case FX_CLOSE:
        editor_close(b);
        if (b->connected) call(b, AUBR_CLOSE, 0, 0, NULL, 0, NULL, NULL, 0, NULL);
        b->everTried = 1;
        b->lastAttempt = GetTickCount();
        EnterCriticalSection(&b->lock);
        drop_connection(b);
        LeaveCriticalSection(&b->lock);
        DeleteCriticalSection(&b->lock);
        free(b->scratch);
        free(b->chunk);
        free(b);
        return 0;

    case FX_SET_SAMPLE_RATE:
        b->sampleRate = opt;
        send_format(b);
        return 0;

    case FX_SET_BLOCK_SIZE:
        b->blockSize = (int)value;
        send_format(b);
        return 0;

    case FX_MAINS_CHANGED:
        if (value) call(b, AUBR_RESET, 0, 0, NULL, 0, NULL, NULL, 0, NULL);
        return 0;

    case FX_GET_PARAM_NAME:
    case FX_GET_PARAM_LABEL:
        if (!ptr) return 0;
        ((char *)ptr)[0] = 0;
        if (call(b, AUBR_PARAM_INFO, (uint32_t)index, 0, NULL, 0, NULL, &info, sizeof(info), &got) &&
            got == sizeof(info)) {
            info.name[sizeof(info.name) - 1] = 0;
            info.unit[sizeof(info.unit) - 1] = 0;
            if (opcode == FX_GET_PARAM_NAME)
                copy_text((char *)ptr, info.name, 23);
            else
                copy_text((char *)ptr, info.unit, 7);
        }
        return 0;

    case FX_GET_PARAM_DISPLAY: {
        char text[32];
        if (!ptr) return 0;
        ((char *)ptr)[0] = 0;
        if (call(b, AUBR_PARAM_DISPLAY, (uint32_t)index, 0, NULL, 0, NULL, text, sizeof(text), &got) && got > 0) {
            text[sizeof(text) - 1] = 0;
            copy_text((char *)ptr, text, 15);
        }
        return 0;
    }

    case FX_CAN_BE_AUTOMATED:
        return 1;

    case FX_GET_EFFECT_NAME:
    case FX_GET_PRODUCT_STRING:
        if (ptr) copy_text((char *)ptr, b->name, 31);
        return 1;

    case FX_GET_VENDOR_STRING:
        if (ptr) copy_text((char *)ptr, "Mac Audio Unit", 63);
        return 1;

    case FX_GET_VENDOR_VERSION:
        return 1000;

    case FX_GET_PLUG_CATEGORY:
        return FX_CATEGORY_EFFECT;

    case FX_GET_VST_VERSION:
        return 2300;

    case FX_GET_PROGRAM:
        return 0;

    case FX_GET_PROGRAM_NAME:
        if (ptr) copy_text((char *)ptr, "Default", 23);
        return 0;

    case FX_GET_PROGRAM_NAME_INDEXED:
        if (ptr && index == 0) {
            copy_text((char *)ptr, "Default", 23);
            return 1;
        }
        return 0;

    case FX_GET_CHUNK: {
        /* Ask for the size first, then fetch into a buffer of that size. */
        AubrReply reply;
        uint32_t size;
        void *data;
        if (!ptr) return 0;
        if (!call(b, AUBR_GET_STATE, 0, 0, NULL, 0, &reply, NULL, 0, NULL) || reply.bytes == 0) return 0;
        size = reply.bytes;
        data = malloc(size);
        if (!data) return 0;
        if (!call(b, AUBR_GET_STATE, 0, 0, NULL, 0, &reply, data, size, &got) || got == 0) {
            free(data);
            return 0;
        }
        free(b->chunk);
        b->chunk = data;
        *(void **)ptr = data;
        return (intptr_t)got;
    }

    case FX_SET_CHUNK:
        if (!ptr || value <= 0) return 0;
        return call(b, AUBR_SET_STATE, 0, 0, ptr, (uint32_t)value, NULL, NULL, 0, NULL) ? 1 : 0;

    case FX_GET_TAIL_SIZE:
    case FX_CAN_DO:
    default:
        return 0;
    }
}

/* ------------------------------------------------------------------ */
/* Entry point                                                         */
/* ------------------------------------------------------------------ */

AEffect *__cdecl VSTPluginMain(HostCallback host) {
    static int winsockReady;
    Bridge *b;
    int inputs = 2, outputs = 2, params = -1;
    int32_t id = 0;
    AubrOpenReply opened;
    AubrReply reply;

    if (!host) return NULL;
    if (!winsockReady) {
        WSADATA wsa;
        if (WSAStartup(MAKEWORD(2, 2), &wsa) != 0) return NULL;
        winsockReady = 1;
    }

    b = (Bridge *)calloc(1, sizeof(Bridge));
    if (!b) return NULL;
    b->host = host;
    b->sock = INVALID_SOCKET;
    b->sampleRate = 44100.0f;
    b->blockSize = 1024;
    strcpy(b->name, "Mac Audio Unit");
    InitializeCriticalSection(&b->lock);

    if (!read_description(b, &inputs, &outputs, &params, &id)) {
        DeleteCriticalSection(&b->lock);
        free(b);
        return NULL; /* not a usable stand-in: let the host skip it */
    }

    if (params < 0) {
        /* No counts in the description: ask the helper right now. */
        b->everTried = 1;
        b->lastAttempt = GetTickCount();
        if (open_remote(b, &reply, &opened)) {
            params = (int)reply.a;
            inputs = (int)opened.numInputs;
            outputs = (int)opened.numOutputs;
            b->fx.initialDelay = (int32_t)opened.latency;
            opened.name[sizeof(opened.name) - 1] = 0;
            if (opened.name[0] && !strcmp(b->name, "Mac Audio Unit")) copy_text(b->name, opened.name, 63);
        }
    }

    if (inputs < 1) inputs = 1;
    if (outputs < 1) outputs = 1;
    if (inputs > MAX_CHANNELS) inputs = MAX_CHANNELS;
    if (outputs > MAX_CHANNELS) outputs = MAX_CHANNELS;
    if (params < 0) params = 0;

    b->fx.magic = FX_MAGIC;
    b->fx.dispatcher = dispatcher;
    b->fx.process = process_adding;
    b->fx.setParameter = set_parameter;
    b->fx.getParameter = get_parameter;
    b->fx.numPrograms = 1;
    b->fx.numParams = params;
    b->fx.numInputs = inputs;
    b->fx.numOutputs = outputs;
    b->fx.flags = FX_HAS_EDITOR | FX_CAN_REPLACING | FX_PROGRAM_CHUNKS;
    b->fx.ioRatio = 1.0f;
    b->fx.object = b;
    b->fx.uniqueID = id ? id : (int32_t)(b->subtype ^ ((b->manufacturer << 7) | (b->manufacturer >> 25)));
    b->fx.version = 1000;
    b->fx.processReplacing = process_replacing;
    return &b->fx;
}

BOOL WINAPI DllMain(HINSTANCE instance, DWORD reason, LPVOID reserved) {
    (void)reserved;
    if (reason == DLL_PROCESS_ATTACH) {
        g_module = instance;
        DisableThreadLibraryCalls(instance);
    }
    return TRUE;
}
