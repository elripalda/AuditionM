/*
 * Wire protocol between the Windows stand-in plugin (inside Audition, under
 * Wine) and the native Mac helper that hosts the real Audio Unit.
 *
 * One TCP connection on 127.0.0.1 per plugin instance. Every request is an
 * AubrRequest header followed by `bytes` of payload; every reply is an
 * AubrReply header followed by `bytes` of payload. All values little-endian,
 * all structs made of 4-byte fields so both compilers lay them out the same.
 */
#ifndef AUBRIDGE_PROTOCOL_H
#define AUBRIDGE_PROTOCOL_H

#include <stdint.h>

#define AUBR_MAGIC 0x52425541u /* the bytes "AUBR" */
#define AUBR_DEFAULT_PORT 47815

enum {
    AUBR_OPEN = 1,      /* payload AubrOpen          -> a = parameter count, payload AubrOpenReply */
    AUBR_CLOSE,         /* no payload */
    AUBR_SET_FORMAT,    /* payload AubrFormat */
    AUBR_PARAM_INFO,    /* a = index                 -> payload AubrParamInfo */
    AUBR_SET_PARAM,     /* a = index, payload float (0..1) */
    AUBR_GET_PARAM,     /* a = index                 -> payload float (0..1) */
    AUBR_PARAM_DISPLAY, /* a = index                 -> payload char[32] */
    AUBR_PROCESS,       /* a = frames, b = inputs<<16 | outputs, payload planar float32 input
                           -> payload planar float32 output */
    AUBR_RESET,         /* no payload */
    AUBR_GET_STATE,     /*                           -> payload opaque bytes */
    AUBR_SET_STATE,     /* payload opaque bytes */
    AUBR_SHOW_EDITOR,   /* a = 1 show, 0 hide */
    AUBR_PING,
    AUBR_POLL_ACTION,   /* a = 1 while the host is previewing -> a = one of AUBR_ACT_*, then cleared */
    AUBR_TEST_ACTION,   /* a = an AUBR_ACT_* to queue, as if clicked (automated tests only) */
    AUBR_SHARE,         /* a = frames per channel wanted -> payload AubrShareReply: sets up shared memory for sound */
    AUBR_WAKE,          /* no payload and no reply: a block is waiting in the shared memory */
    AUBR_NOTE           /* a = 1: OK was pressed for the user; sound worked in one go may follow */
};

/*
 * What the user asked for with the buttons on the plugin's own window. The
 * stand-in fetches these and presses the matching button in the host's dialog.
 */
enum {
    AUBR_ACT_NONE = 0,
    AUBR_ACT_PREVIEW = 1,  /* start or stop the host's preview */
    AUBR_ACT_OK = 2,       /* apply the effect */
    AUBR_ACT_CANCEL = 3,   /* close without applying */
    AUBR_ACT_SHOW_HOST = 4 /* bring the host's own dialog back (presets live there) */
};

typedef struct {
    uint32_t magic;
    uint32_t op;
    uint32_t a;
    uint32_t b;
    uint32_t bytes;
} AubrRequest;

typedef struct {
    uint32_t status; /* 0 = ok */
    uint32_t a;
    uint32_t b;
    uint32_t bytes;
} AubrReply;

typedef struct {
    uint32_t type; /* Audio Unit codes, e.g. 'aufx' as (a<<24 | u<<16 | f<<8 | x) */
    uint32_t subtype;
    uint32_t manufacturer;
    float sampleRate;
    uint32_t blockSize;
} AubrOpen;

typedef struct {
    uint32_t latency; /* in frames */
    uint32_t numInputs;
    uint32_t numOutputs;
    char name[64];
} AubrOpenReply;

typedef struct {
    float minValue;
    float maxValue;
    float defaultValue;
    float current; /* normalised 0..1 */
    char name[32];
    char unit[16];
} AubrParamInfo;

typedef struct {
    float sampleRate;
    uint32_t blockSize;
} AubrFormat;

/*
 * Sound through shared memory. A block sent over the connection costs a
 * millisecond or more whatever its size, because under Wine every send and
 * receive goes through Wine's server; a host that works in small blocks then
 * spends nearly all its time on the trip. So after opening a plugin the
 * stand-in asks for a file both sides map (AUBR_SHARE). From then on a block
 * is: copy the input in, raise requestSeq, wait for replySeq to match, copy
 * the output out. No call leaves the process while blocks follow each other.
 *
 * The helper watches requestSeq for a short while after each block, then goes
 * back to waiting on the connection and clears helperAwake first. A stand-in
 * that finds helperAwake clear sends AUBR_WAKE after raising requestSeq.
 * Blocks too large for the memory, and everything that is not sound, still
 * travel over the connection.
 */
#define AUBR_SHARED_MAGIC 0x4d535541u /* the bytes "AUSM" */

typedef struct {
    uint32_t magic;
    uint32_t capacity;    /* frames per channel that fit */
    uint32_t channels;    /* channels each way that fit */
    uint32_t requestSeq;  /* raised by the stand-in when a block is ready */
    uint32_t replySeq;    /* set to requestSeq by the helper when the answer is ready */
    uint32_t frames;      /* the block: its length, */
    uint32_t inputs;      /* how many channels go in, */
    uint32_t outputs;     /* and how many are wanted back */
    uint32_t status;      /* 0 = the answer is the plugin's sound */
    uint32_t helperAwake; /* 1 while the helper watches requestSeq, 0 while it waits on the connection */
    uint32_t reserved[6];
    /* then float in[channels][capacity], then float out[channels][capacity] */
} AubrShared;

typedef struct {
    uint32_t bytes; /* size of the whole file */
    char path[252]; /* where it is, as the Mac names it */
} AubrShareReply;

#endif
