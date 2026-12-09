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
    uint32_t reserved;
};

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

#endif
