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
 * If the helper cannot be reached, audio passes through unchanged. If it
 * stops answering while a plugin is in use, this stand-in gives up on it after
 * a set time instead of waiting for good, lets the sound through unchanged
 * from then on, and says so once in a message. The host never hangs on a
 * plugin that hangs.
 *
 * AUBRIDGE_LOG names a file this DLL writes what it did to: what the host set,
 * how long things took, and anything that went wrong.
 */
#define WIN32_LEAN_AND_MEAN
#include <winsock2.h>
#include <windows.h>

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../protocol.h"
#include "vst2_abi.h"

#define MAX_CHANNELS 8

/*
 * How long the Mac side may take to answer, in milliseconds. The host cannot
 * draw or take input while it waits, so these are as short as real plugins
 * allow: a block of sound takes milliseconds, a heavy plugin's settings a
 * second or two; only opening one can take long, when it first asks about
 * its licence.
 */
#define WAIT_USUAL 10000    /* a setting, a block of sound */
#define WAIT_CLOSE 15000    /* taking a plugin apart */
#define WAIT_SETTINGS 30000 /* all settings at once, a new sample rate */
#define WAIT_LONG 120000    /* opening a plugin or its window */

/* Frames per channel the shared memory is asked to hold; longer blocks go over the connection. */
#define SHARED_FRAMES 16384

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
    int everOpened;   /* the Mac side had this plugin open at least once */
    int broken;       /* it stopped answering: no more attempts, sound passes through */
    DWORD waitNow;    /* what the connection's time limit is set to */
    char *io;         /* one buffer for a whole request or reply of sound */
    int ioSize;
    int finishing;    /* OK or Cancel was pressed in the host's dialog on the user's behalf */
    AubrShared *shared; /* sound travels through here when set (see protocol.h) */
    HANDLE sharedFile, sharedMap;
    unsigned sharedBlocks;
    /* for the log */
    unsigned blocks;
    double frames, busyMs, longestMs;
    int lastBlockSize;
} Bridge;

static HINSTANCE g_module;

static void ensure_connected(Bridge *b);

/* ------------------------------------------------------------------ */
/* The log                                                             */
/* ------------------------------------------------------------------ */

static HANDLE g_log = INVALID_HANDLE_VALUE;
static int g_logTried;

static void slog(const Bridge *b, const char *format, ...) {
    char line[420];
    SYSTEMTIME now;
    DWORD written;
    va_list args;
    int used, more;

    if (!g_logTried) {
        char path[MAX_PATH];
        DWORD n = GetEnvironmentVariableA("AUBRIDGE_LOG", path, sizeof(path));
        g_logTried = 1;
        if (n > 0 && n < sizeof(path))
            g_log = CreateFileA(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, NULL, OPEN_ALWAYS,
                                FILE_ATTRIBUTE_NORMAL, NULL);
    }
    if (g_log == INVALID_HANDLE_VALUE) return;
    GetLocalTime(&now);
    used = snprintf(line, sizeof(line), "%02u:%02u:%02u.%03u %s: ", now.wHour, now.wMinute, now.wSecond,
                    now.wMilliseconds, b ? b->name : "stand-in");
    va_start(args, format);
    more = vsnprintf(line + used, sizeof(line) - (size_t)used - 2, format, args);
    va_end(args);
    if (more < 0 || more > (int)sizeof(line) - used - 2) more = (int)sizeof(line) - used - 2;
    used += more;
    line[used++] = '\n';
    WriteFile(g_log, line, (DWORD)used, &written, NULL);
}

/* The usual time limit. A test can shorten it (AUBRIDGE_WAIT_MS) to see a hung plugin given up on. */
static DWORD usual_wait(void) {
    static DWORD value;
    if (!value) {
        char text[16];
        DWORD n = GetEnvironmentVariableA("AUBRIDGE_WAIT_MS", text, sizeof(text));
        value = WAIT_USUAL;
        if (n > 0 && n < sizeof(text) && atoi(text) >= 200) value = (DWORD)atoi(text);
    }
    return value;
}

static double now_ms(void) {
    static LARGE_INTEGER frequency;
    LARGE_INTEGER count;
    if (!frequency.QuadPart) QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&count);
    return (double)count.QuadPart * 1000.0 / (double)frequency.QuadPart;
}

/* ------------------------------------------------------------------ */
/* Telling the user, once, that a plugin stopped answering             */
/* ------------------------------------------------------------------ */

static volatile LONG g_notePending; /* 0 none, 1 waiting to be shown, 2 showing */
static char g_noteText[360];

static void note_for_user(const Bridge *b) {
    if (InterlockedCompareExchange(&g_notePending, 1, 0) != 0) return;
    snprintf(g_noteText, sizeof(g_noteText),
             "%s stopped answering, so from that point the sound was let through unchanged.\n\n"
             "If an effect was being applied, undo it (Edit > Undo) and try again. "
             "Choosing the plugin again starts it afresh.",
             b->name);
}

/* Called where the host is not in the middle of sound: shows the message if there is one. */
static void show_note(void) {
    char quiet[8];
    DWORD n;

    if (InterlockedCompareExchange(&g_notePending, 2, 1) != 1) return;
    n = GetEnvironmentVariableA("AUBRIDGE_NO_MESSAGE", quiet, sizeof(quiet));
    if (n > 0 && n < sizeof(quiet) && quiet[0] == '1')
        slog(NULL, "message not shown (a test asked for none): a plugin stopped answering");
    else
        MessageBoxA(GetActiveWindow(), g_noteText, "AuditionM", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
    InterlockedExchange(&g_notePending, 0);
}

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
        /* Ask for all of it at once: every call here goes through Wine's server. */
        int n = recv(s, p, bytes, MSG_WAITALL);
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

static void drop_shared(Bridge *b) {
    if (b->shared) UnmapViewOfFile(b->shared);
    if (b->sharedMap) CloseHandle(b->sharedMap);
    if (b->sharedFile && b->sharedFile != INVALID_HANDLE_VALUE) CloseHandle(b->sharedFile);
    b->shared = NULL;
    b->sharedMap = NULL;
    b->sharedFile = NULL;
}

static void drop_connection(Bridge *b) {
    drop_shared(b);
    if (b->sock != INVALID_SOCKET) {
        closesocket(b->sock);
        b->sock = INVALID_SOCKET;
    }
    b->connected = 0;
    b->waitNow = 0;
}

/* How long the next answer may take. Set only when it changes. */
static void set_wait(Bridge *b, DWORD ms) {
    if (b->sock == INVALID_SOCKET || b->waitNow == ms) return;
    setsockopt(b->sock, SOL_SOCKET, SO_RCVTIMEO, (const char *)&ms, sizeof(ms));
    setsockopt(b->sock, SOL_SOCKET, SO_SNDTIMEO, (const char *)&ms, sizeof(ms));
    b->waitNow = ms;
}

static DWORD wait_for(uint32_t op) {
    switch (op) {
    case AUBR_OPEN:
    case AUBR_SHOW_EDITOR:
        return WAIT_LONG;
    case AUBR_GET_STATE:
    case AUBR_SET_STATE:
    case AUBR_SET_FORMAT:
        return WAIT_SETTINGS;
    case AUBR_CLOSE:
        return WAIT_CLOSE;
    default:
        return usual_wait();
    }
}

/*
 * The Mac side did not answer, or went away. Called with the lock held, right
 * after the failed send or receive. A plugin that was working is given up
 * for good: starting it over silently would carry on with none of the
 * settings the user made.
 */
static void lost(Bridge *b, const char *doing) {
    int error = WSAGetLastError();
    drop_connection(b);
    if (b->broken) return;
    if (error == WSAETIMEDOUT)
        slog(b, "no answer from the Mac side while %s; given up", doing);
    else
        slog(b, "the Mac side went away while %s (error %d)", doing, error);
    if (b->everOpened || error == WSAETIMEDOUT) {
        b->broken = 1;
        note_for_user(b);
    }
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

    double began;

    if (outBytes) *outBytes = 0;
    ensure_connected(b);
    if (!b->connected) return 0;

    req.magic = AUBR_MAGIC;
    req.op = op;
    req.a = a;
    req.b = bb;
    req.bytes = bytes;

    EnterCriticalSection(&b->lock);
    began = now_ms();
    if (b->connected) {
        set_wait(b, wait_for(op));
        if (send_all(b->sock, &req, sizeof(req)) && (bytes == 0 || send_all(b->sock, payload, (int)bytes)) &&
            recv_all(b->sock, &reply, sizeof(reply))) {
            uint32_t take = reply.bytes < outCap ? reply.bytes : outCap;
            if ((take == 0 || recv_all(b->sock, out, (int)take)) &&
                (reply.bytes == take || recv_discard(b->sock, (int)(reply.bytes - take)))) {
                if (outBytes) *outBytes = take;
                if (replyOut) *replyOut = reply;
                ok = (reply.status == 0);
            } else {
                lost(b, "reading an answer");
            }
        } else {
            lost(b, op == AUBR_OPEN ? "opening the plugin" : op == AUBR_SHOW_EDITOR ? "opening its window" : "waiting for an answer");
        }
    }
    if (op != AUBR_POLL_ACTION && now_ms() - began > 250.0)
        slog(b, "request %u took %.0f ms", (unsigned)op, now_ms() - began);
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
    b->waitNow = 0;
    set_wait(b, usual_wait());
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

/*
 * Asks the helper for memory both sides can see, so sound need not travel over
 * the connection (see protocol.h for why and how). If any step fails, sound
 * simply keeps going over the connection.
 */
static void setup_shared(Bridge *b) {
    AubrReply reply;
    AubrShareReply share;
    AubrShared *view;
    uint32_t got = 0;
    char off[8], path[300];
    DWORD n = GetEnvironmentVariableA("AUBRIDGE_NO_SHARED", off, sizeof(off));
    int i;

    if (n > 0 && n < sizeof(off) && off[0] == '1') return;
    memset(&share, 0, sizeof(share));
    if (!call(b, AUBR_SHARE, SHARED_FRAMES, 0, NULL, 0, &reply, &share, sizeof(share), &got) || got != sizeof(share)) {
        slog(b, "no shared memory from the Mac side; sound goes over the connection");
        return;
    }
    share.path[sizeof(share.path) - 1] = 0;
    if (share.path[0] != '/' || share.bytes < sizeof(AubrShared)) return;
    /* The Mac's "/x/y" is "Z:\x\y" here. */
    snprintf(path, sizeof(path), "Z:%s", share.path);
    for (i = 0; path[i]; i++) {
        if (path[i] == '/') path[i] = '\\';
    }
    b->sharedFile = CreateFileA(path, GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (b->sharedFile != INVALID_HANDLE_VALUE)
        b->sharedMap = CreateFileMappingA(b->sharedFile, NULL, PAGE_READWRITE, 0, share.bytes, NULL);
    view = b->sharedMap ? (AubrShared *)MapViewOfFile(b->sharedMap, FILE_MAP_ALL_ACCESS, 0, 0, share.bytes) : NULL;
    if (view && view->magic == AUBR_SHARED_MAGIC && view->capacity >= 64 && view->channels >= 1 &&
        sizeof(AubrShared) + (uint64_t)2 * view->channels * view->capacity * sizeof(float) <= share.bytes) {
        b->shared = view;
        slog(b, "sound goes through shared memory (blocks of up to %u frames)", (unsigned)view->capacity);
        return;
    }
    slog(b, "the shared memory could not be opened here (error %lu); sound goes over the connection",
         (unsigned long)GetLastError());
    b->shared = view; /* so that drop_shared lets go of whatever was opened */
    drop_shared(b);
}

/* Connects and asks the helper to load the Audio Unit. */
static int open_remote(Bridge *b, AubrReply *reply, AubrOpenReply *opened) {
    AubrOpen request;
    uint32_t got = 0;
    double began;

    if (!connect_helper(b)) return 0;
    request.type = b->type;
    request.subtype = b->subtype;
    request.manufacturer = b->manufacturer;
    request.sampleRate = b->sampleRate;
    request.blockSize = (uint32_t)b->blockSize;
    began = now_ms();
    if (call(b, AUBR_OPEN, 0, 0, &request, sizeof(request), reply, opened, sizeof(*opened), &got) &&
        got == sizeof(*opened)) {
        b->everOpened = 1;
        slog(b, "opened on the Mac side in %.0f ms (sample rate %.0f, block size %d)", now_ms() - began,
             (double)b->sampleRate, b->blockSize);
        setup_shared(b);
        return 1;
    }
    slog(b, "could not be opened on the Mac side (%.0f ms)", now_ms() - began);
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

    if (b->connected || b->broken) return;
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

/* When sound last went through any stand-in (for the watch on a hidden host dialog). */
static volatile DWORD g_lastSound;

static int ensure_io(Bridge *b, int bytes) {
    char *grown;
    if (b->ioSize >= bytes) return 1;
    grown = (char *)realloc(b->io, (size_t)bytes);
    if (!grown) return 0;
    b->io = grown;
    b->ioSize = bytes;
    return 1;
}

/* Has the helper gone? Asked now and then while waiting on the shared memory. */
static int helper_gone(SOCKET s) {
    fd_set readable;
    struct timeval none = {0, 0};
    char probe;

    FD_ZERO(&readable);
    FD_SET(s, &readable);
    if (select(0, &readable, NULL, NULL, &none) <= 0) return 0; /* nothing to read: it is still there */
    return recv(s, &probe, 1, MSG_PEEK) <= 0;                   /* "readable" with nothing in it: closed */
}

/*
 * Waits until the helper has answered block `seq`. A plugin usually answers
 * within a fraction of a millisecond, so look without pause first. Then, for
 * as long as a plugin at work on a block can reasonably take, let other
 * threads run and look again at once: sleeping here, even for a millisecond,
 * is what makes this side and the helper miss each other block after block.
 * Only a plugin that takes longer than that is waited for in sleeps, with
 * the time limit and a look at whether the helper is still there.
 */
#define SHARED_YIELD_MS 25.0

static int wait_shared(Bridge *b, uint32_t seq) {
    volatile uint32_t *reply = &b->shared->replySeq;
    double began = 0, waited;
    unsigned turns;

    for (turns = 0;; turns++) {
        if (*reply == seq) return 1;
        if (turns < 2000) {
            YieldProcessor();
            continue;
        }
        if (began == 0) began = now_ms();
        waited = now_ms() - began;
        if (waited < SHARED_YIELD_MS) {
            SwitchToThread();
            continue;
        }
        if (waited > (double)usual_wait()) {
            WSASetLastError(WSAETIMEDOUT);
            return 0;
        }
        if ((turns & 63) == 0 && helper_gone(b->sock)) {
            WSASetLastError(WSAECONNRESET);
            return 0;
        }
        Sleep(1);
    }
}

/* Writes how the sound went since the last time, and starts counting anew. */
static void log_sound(Bridge *b, const char *when) {
    if (!b->blocks) return;
    slog(b, "%s: %u blocks (last one %d frames), %.1f s of sound, %.0f ms spent in this stand-in, longest block %.1f ms, %u through shared memory",
         when, b->blocks, b->lastBlockSize, b->sampleRate > 0 ? b->frames / (double)b->sampleRate : 0.0, b->busyMs,
         b->longestMs, b->sharedBlocks);
    b->blocks = 0;
    b->sharedBlocks = 0;
    b->frames = b->busyMs = b->longestMs = 0;
}

static void __cdecl process_replacing(AEffect *fx, float **inputs, float **outputs, int32_t frames) {
    Bridge *b = (Bridge *)fx->object;
    int nin = fx->numInputs, nout = fx->numOutputs;
    int i, done = 0;

    if (frames <= 0) return;
    g_lastSound = GetTickCount();
    ensure_connected(b);
    if (b->connected) {
        /*
         * One message out and one back. Every send and receive here is a trip
         * through Wine's server, so the header and all channels travel
         * together, and the whole answer is waited for in one go.
         */
        int channelBytes = frames * (int)sizeof(float);
        int outBytes = (int)sizeof(AubrRequest) + nin * channelBytes;
        int backBytes = (int)sizeof(AubrReply) + nout * channelBytes;
        double began = now_ms(), took;

        EnterCriticalSection(&b->lock);
        if (b->connected && b->shared && (uint32_t)frames <= b->shared->capacity && (uint32_t)nin <= b->shared->channels &&
            (uint32_t)nout <= b->shared->channels) {
            AubrShared *s = b->shared;
            float *in = (float *)(void *)(s + 1);
            float *out = in + (size_t)s->channels * s->capacity;
            uint32_t seq;
            int ok = 1;

            for (i = 0; i < nin; i++) memcpy(in + (size_t)i * s->capacity, inputs[i], (size_t)channelBytes);
            s->frames = (uint32_t)frames;
            s->inputs = (uint32_t)nin;
            s->outputs = (uint32_t)nout;
            /* Raising the number is also what makes everything written above visible to the helper. */
            seq = (uint32_t)InterlockedIncrement((LONG volatile *)&s->requestSeq);
            if (!s->helperAwake) {
                /* It is waiting on the connection: one short message brings it over. */
                AubrRequest wake;
                wake.magic = AUBR_MAGIC;
                wake.op = AUBR_WAKE;
                wake.a = wake.b = wake.bytes = 0;
                set_wait(b, usual_wait());
                ok = send_all(b->sock, &wake, sizeof(wake));
            }
            if (ok) ok = wait_shared(b, seq);
            if (ok) {
                if (s->status == 0) {
                    for (i = 0; i < nout; i++) memcpy(outputs[i], out + (size_t)i * s->capacity, (size_t)channelBytes);
                    done = 1;
                }
                b->sharedBlocks++;
            } else {
                lost(b, "processing sound");
            }
        } else if (b->connected && ensure_io(b, outBytes > backBytes ? outBytes : backBytes)) {
            AubrRequest *req = (AubrRequest *)(void *)b->io;
            AubrReply reply;
            int ok;

            req->magic = AUBR_MAGIC;
            req->op = AUBR_PROCESS;
            req->a = (uint32_t)frames;
            req->b = ((uint32_t)nin << 16) | (uint32_t)nout;
            req->bytes = (uint32_t)(nin * channelBytes);
            for (i = 0; i < nin; i++) memcpy(b->io + sizeof(AubrRequest) + (size_t)i * (size_t)channelBytes, inputs[i], (size_t)channelBytes);

            /* A very long block may rightly take long; anything else gets the usual limit. */
            set_wait(b, frames > 262144 ? WAIT_LONG : usual_wait());
            ok = send_all(b->sock, b->io, outBytes);
            /* The helper answers a block with all of its sound, or goes away. */
            if (ok) ok = recv_all(b->sock, b->io, backBytes);
            if (ok) {
                memcpy(&reply, b->io, sizeof(reply));
                if (reply.status == 0 && reply.bytes == (uint32_t)(nout * channelBytes)) {
                    for (i = 0; i < nout; i++)
                        memcpy(outputs[i], b->io + sizeof(AubrReply) + (size_t)i * (size_t)channelBytes, (size_t)channelBytes);
                    done = 1;
                } else {
                    ok = 0;
                    WSASetLastError(0);
                }
            }
            if (!ok) lost(b, "processing sound");
        }
        LeaveCriticalSection(&b->lock);

        took = now_ms() - began;
        b->blocks++;
        b->frames += frames;
        b->busyMs += took;
        if (took > b->longestMs) b->longestMs = took;
        b->lastBlockSize = frames;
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

/*
 * After OK or Cancel was pressed for the user, the host's dialog goes away by
 * itself, often only once the sound has been processed. It stays hidden until
 * then: shown, it would sit there blank, because the host is busy with the
 * sound and cannot draw. Should it still exist once the host is idle again, it
 * is shown after all, so nobody is left with a window they cannot see.
 */
static HWND g_watchDialog;
static DWORD g_watchSince;
static UINT_PTR g_watchTimer;

static void CALLBACK watch_dialog_proc(HWND window, UINT message, UINT_PTR id, DWORD now) {
    (void)window;
    (void)message;
    if (g_watchDialog && IsWindow(g_watchDialog) && !IsWindowVisible(g_watchDialog)) {
        /* Still at work on the sound, or the button was only just pressed. */
        if (now - g_lastSound < 1500 || now - g_watchSince < 2500) return;
        ShowWindow(g_watchDialog, SW_SHOW);
        SetForegroundWindow(g_watchDialog);
        slog(NULL, "the host's dialog was still there after OK or Cancel; it is shown again");
    }
    KillTimer(NULL, id);
    g_watchTimer = 0;
    g_watchDialog = NULL;
}

static void watch_dialog(HWND dialog) {
    g_watchDialog = dialog;
    g_watchSince = GetTickCount();
    if (g_watchTimer) KillTimer(NULL, g_watchTimer);
    g_watchTimer = SetTimer(NULL, 0, 500, watch_dialog_proc);
}

static void poll_actions(Bridge *b) {
    AubrReply reply;
    HWND button = NULL;
    int previewing;

    if (!b->hostDialog || !IsWindow(b->hostDialog)) return;
    /* A plugin that stopped answering: say so now, while nothing else is going on. */
    show_note();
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
    if (button) {
        if (reply.a == AUBR_ACT_OK || reply.a == AUBR_ACT_CANCEL) {
            slog(b, reply.a == AUBR_ACT_OK ? "OK pressed in the host's dialog for the user" : "Cancel pressed in the host's dialog for the user");
            /* The helper may now say "Applying ..." while the sound is worked in. */
            if (reply.a == AUBR_ACT_OK) call(b, AUBR_NOTE, 1, 0, NULL, 0, NULL, NULL, 0, NULL);
            if (b->wantHidden) {
                b->finishing = 1;
                watch_dialog(b->hostDialog);
            }
        }
        PostMessageA(GetParent(button), WM_COMMAND, MAKEWPARAM(GetDlgCtrlID(button), BN_CLICKED), (LPARAM)button);
    } else {
        show_host(b);
    }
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
    /* Should the host keep its dialog open after this, it must not stay hidden.
       Right after OK or Cancel it is on its way out, and the watch set then sees to the rest. */
    if (b->wantHidden && !b->finishing && b->hostDialog && IsWindow(b->hostDialog) && !IsWindowVisible(b->hostDialog))
        ShowWindow(b->hostDialog, SW_SHOW);
    b->wantHidden = 0;
    b->finishing = 0;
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

    case FX_EDIT_OPEN: {
        double began = now_ms();
        intptr_t opened = editor_open(b, (HWND)ptr);
        slog(b, "the host opened the panel: %s, %.0f ms", opened == 1 ? "the plugin's own window is up" : "its window did not open",
             now_ms() - began);
        return opened;
    }

    case FX_EDIT_CLOSE:
        if (b->editor) slog(b, "the host closed the panel");
        editor_close(b);
        show_note();
        return 0;

    case FX_EDIT_IDLE:
        return 0;

    case FX_PRIVATE_TEST_ACTION:
        /* Automated tests only: queue an action as if a button had been clicked. */
        return call(b, AUBR_TEST_ACTION, (uint32_t)index, 0, NULL, 0, NULL, NULL, 0, NULL) ? 1 : 0;

    case FX_CLOSE: {
        double began = now_ms();
        log_sound(b, "closing");
        editor_close(b);
        if (b->connected) call(b, AUBR_CLOSE, 0, 0, NULL, 0, NULL, NULL, 0, NULL);
        if (b->everOpened) slog(b, "closed (%.0f ms)", now_ms() - began);
        b->everTried = 1;
        b->lastAttempt = GetTickCount();
        EnterCriticalSection(&b->lock);
        drop_connection(b);
        LeaveCriticalSection(&b->lock);
        DeleteCriticalSection(&b->lock);
        free(b->scratch);
        free(b->chunk);
        free(b->io);
        free(b);
        show_note();
        return 0;
    }

    case FX_SET_SAMPLE_RATE:
        if (b->sampleRate != opt) slog(b, "the host sets the sample rate to %.0f", (double)opt);
        b->sampleRate = opt;
        send_format(b);
        return 0;

    case FX_SET_BLOCK_SIZE:
        if (b->blockSize != (int)value) slog(b, "the host sets the block size to %d", (int)value);
        b->blockSize = (int)value;
        send_format(b);
        return 0;

    case FX_MAINS_CHANGED:
        if (value) {
            call(b, AUBR_RESET, 0, 0, NULL, 0, NULL, NULL, 0, NULL);
        } else {
            log_sound(b, "sound stopped");
            show_note();
        }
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
        /* One request when the settings fit in this much, which they nearly
           always do; a plugin can take a while to write them down, so asking
           twice as a rule would double that. */
        AubrReply reply;
        uint32_t size = 256 * 1024;
        void *data;
        if (!ptr) return 0;
        data = malloc(size);
        if (!data) return 0;
        if (!call(b, AUBR_GET_STATE, 0, 0, NULL, 0, &reply, data, size, &got) || reply.bytes == 0) {
            free(data);
            return 0;
        }
        if (reply.bytes > size) {
            /* Larger than that: once more, with room for all of it. */
            free(data);
            size = reply.bytes;
            data = malloc(size);
            if (!data) return 0;
            /* Grown again in between: better no settings than settings cut short. */
            if (!call(b, AUBR_GET_STATE, 0, 0, NULL, 0, &reply, data, size, &got) || got == 0 || got != reply.bytes) {
                free(data);
                return 0;
            }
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

static int winsockReady;

AEffect *__cdecl VSTPluginMain(HostCallback host) {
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
    if (reason == DLL_PROCESS_ATTACH) {
        g_module = instance;
        DisableThreadLibraryCalls(instance);
    } else if (reason == DLL_PROCESS_DETACH && reserved == NULL) {
        /* Unloaded while the program goes on: nothing of this copy may be called or kept open afterwards. */
        if (g_watchTimer) {
            KillTimer(NULL, g_watchTimer);
            g_watchTimer = 0;
            if (g_watchDialog && IsWindow(g_watchDialog) && !IsWindowVisible(g_watchDialog)) {
                ShowWindow(g_watchDialog, SW_SHOW);
            }
            g_watchDialog = NULL;
        }
        if (g_log != INVALID_HANDLE_VALUE) {
            CloseHandle(g_log);
            g_log = INVALID_HANDLE_VALUE;
        }
        if (winsockReady) {
            WSACleanup();
            winsockReady = 0;
        }
    }
    return TRUE;
}
