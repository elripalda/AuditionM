/*
 * What the two halves of the in-app shim say to each other.
 *
 * The Windows half (shim/win/shim.c) is a 32-bit library inside the running
 * Audition. The Mac half (shim/mac/shim_unix.m) is 64-bit and lives in the
 * same process, on the Wine side. The Windows half calls the Mac half through
 * Wine's "unix call" gate, passing one of the structures below.
 *
 * Only fixed-size fields: the halves have different pointer sizes. A pointer
 * travels as the 32-bit address it has in the Windows program.
 */
#ifndef AUDITIONM_SHIM_PROTOCOL_H
#define AUDITIONM_SHIM_PROTOCOL_H

#include <stdint.h>

#define SHIM_PROTOCOL_VERSION 1

/* Index into the Mac half's table of entry points. */
enum shim_call {
    SHIM_CALL_HELLO = 0,
    SHIM_CALL_SET_MENU,
    SHIM_CALL_WAIT_EVENT,
    SHIM_CALL_SET_WINDOW_COLOR,
    SHIM_CALL_OPEN_BEGIN,
    SHIM_CALL_OPEN_POLL,
    SHIM_CALL_OPEN_CANCEL,
    SHIM_CALL_POPUP_BEGIN,
    SHIM_CALL_POPUP_POLL,
    SHIM_CALL_AUTOSAVE,
    SHIM_CALL_COUNT
};

struct shim_hello {
    uint32_t version;       /* in:  SHIM_PROTOCOL_VERSION of the caller */
    uint32_t flags;         /* in:  SHIM_HELLO_* */
    uint32_t reply_version; /* out: SHIM_PROTOCOL_VERSION of the Mac half */
    uint32_t reserved;
};

#define SHIM_HELLO_NO_TINT 0x1 /* leave title bars alone */

/*
 * The whole menu bar as text, one item per line, UTF-8:
 *
 *   depth <TAB> flags <TAB> id <TAB> submenu <TAB> title <TAB> shortcut <LF>
 *
 * depth    0 for the items of the menu bar, 1 for what is inside them, ...
 * flags    SHIM_ITEM_* added up, as a decimal number
 * id       the command the item sends (decimal), 0 for none
 * submenu  the Windows handle of the item's submenu (decimal), 0 for none
 * title    without the "&" that marks the underlined letter
 * shortcut as the program wrote it, for example "Ctrl+S"; may be empty
 */
struct shim_set_menu {
    uint32_t text;     /* address of the text */
    uint32_t length;   /* in bytes */
    uint32_t reply_to; /* serial of the SHIM_EVENT_MENU_OPEN this answers, or 0 */
    uint32_t flags;    /* SHIM_MENU_* */
};

#define SHIM_MENU_UNCHANGED 0x1 /* the menus are as last sent: no text, only reply_to counts */

#define SHIM_ITEM_SEPARATOR 0x01
#define SHIM_ITEM_DISABLED 0x02
#define SHIM_ITEM_CHECKED 0x04
#define SHIM_ITEM_RADIO 0x08
#define SHIM_ITEM_SUBMENU 0x10
#define SHIM_ITEM_NO_TEXT 0x20 /* the program draws the item itself */

/* Blocks until something happens on the Mac side, or the time runs out. */
struct shim_wait_event {
    uint32_t timeout_ms; /* in */
    uint32_t type;       /* out: SHIM_EVENT_* */
    uint32_t a;          /* out */
    uint32_t b;          /* out */
    uint32_t serial;     /* out */
    uint32_t reserved;
};

enum shim_event {
    SHIM_EVENT_NONE = 0,
    SHIM_EVENT_COMMAND,   /* a: command id of the menu item that was chosen */
    SHIM_EVENT_MENU_OPEN, /* a: handle of the submenu about to show, b: its place in its parent;
                             answer with SHIM_CALL_SET_MENU and reply_to = serial */
    SHIM_EVENT_QUIT       /* Quit was chosen in the application menu */
};

/* Colours the title bar of one window to match what is drawn below it. */
struct shim_window_color {
    uint32_t hwnd; /* the window's Windows handle */
    uint32_t rgb;  /* 0x00BBGGRR, as Windows writes colours */
    uint32_t reserved[2];
};

/*
 * The Mac's own file window, in place of the Windows one, for choosing files
 * to open. SHIM_CALL_OPEN_BEGIN shows it and returns at once; the Windows
 * half keeps its program's windows alive and asks with SHIM_CALL_OPEN_POLL
 * until the person has chosen or cancelled.
 *
 * The request is text, one setting per line, UTF-8:
 *
 *   title <TAB> text for the top of the window
 *   folder <TAB> the folder to start in, as a Mac path
 *   multiple <TAB> 1 if several files may be chosen
 *   index <TAB> which file type is chosen at first, counted from 1
 *   filter <TAB> description <TAB> patterns     (once per file type, e.g. "*.wav;*.aif")
 *
 * The answer is the chosen files as Mac paths, one per line.
 */
struct shim_open_begin {
    uint32_t text;   /* in:  address of the request */
    uint32_t length; /* in:  its size in bytes */
    uint32_t owner;  /* in:  Windows handle of the window that asked */
    uint32_t token;  /* out: names this request in the calls below */
};

struct shim_open_poll {
    uint32_t token;        /* in */
    uint32_t buffer;       /* in:  address of room for the answer */
    uint32_t capacity;     /* in:  size of that room in bytes */
    uint32_t state;        /* out: SHIM_OPEN_* */
    uint32_t length;       /* out: bytes written, or bytes needed with SHIM_OPEN_TOO_SMALL */
    uint32_t filter_index; /* out: the file type chosen, counted from 1 */
};

#define SHIM_OPEN_RUNNING 0
#define SHIM_OPEN_CHOSEN 1
#define SHIM_OPEN_CANCELLED 2
#define SHIM_OPEN_TOO_SMALL 3 /* ask again with more room; the answer is kept */

struct shim_open_cancel {
    uint32_t token;
    uint32_t reserved;
};

/*
 * A right-click menu, shown as a Mac menu. The menu travels as the same text
 * lines as the menu bar. SHIM_CALL_POPUP_BEGIN shows it and returns at once;
 * SHIM_CALL_POPUP_POLL says when it has gone and which item was chosen.
 */
struct shim_popup_begin {
    uint32_t text;   /* in:  address of the menu text */
    uint32_t length; /* in:  its size in bytes */
    int32_t x;       /* in:  where on the screen, counted the Windows way: */
    int32_t y;       /*      from the top left corner of the main screen */
    uint32_t flags;  /* in:  SHIM_POPUP_* */
    uint32_t token;  /* out: names this menu in SHIM_CALL_POPUP_POLL */
};

#define SHIM_POPUP_RIGHT 0x1   /* x is the menu's right edge, not its left */
#define SHIM_POPUP_CENTER 0x2  /* x is the menu's middle */
#define SHIM_POPUP_BOTTOM 0x4  /* y is the menu's bottom edge, not its top */
#define SHIM_POPUP_VCENTER 0x8 /* y is the menu's middle */

struct shim_popup_poll {
    uint32_t token;   /* in */
    uint32_t done;    /* out: 1 once the menu has gone */
    uint32_t command; /* out: the command of the chosen item, 0 if none */
    uint32_t reserved;
};

/*
 * Autosave: the program's own Save Copy As, chosen for the person every few
 * minutes while the program is idle (shim/win/autosave.c). Every few seconds
 * the Windows half says where it stands, for the AuditionM menu to show, and
 * hears what is set there: the Mac half reads the files that menu writes.
 */
struct shim_autosave {
    uint32_t state;    /* in:  SHIM_AUTOSAVE_* */
    uint32_t copies;   /* in:  copies kept since the program started */
    uint32_t last_age; /* in:  seconds since the last copy was made; 0xFFFFFFFF if none yet */
    uint32_t folder;   /* in:  address of room for the autosave folder, a Mac path */
    uint32_t capacity; /* in:  size of that room in bytes */
    uint32_t minutes;  /* out: how often; 0 = off */
    uint32_t keep;     /* out: how many copies of one sound are kept */
    uint32_t length;   /* out: bytes of the folder's path written; 0 if it could not be made or did not fit */
};

#define SHIM_AUTOSAVE_OFF 0
#define SHIM_AUTOSAVE_WATCHING 1    /* on: the next copy is made when it is due and something was changed */
#define SHIM_AUTOSAVE_HELD 2        /* a copy is due, waiting for the program to be idle */
#define SHIM_AUTOSAVE_NO_COMMAND 3  /* nothing to copy here: this view of the program has no Save Copy As */
#define SHIM_AUTOSAVE_UNAVAILABLE 4 /* cannot work in this setup */
#define SHIM_AUTOSAVE_STOPPED 5     /* gave up after failed tries */

#endif
