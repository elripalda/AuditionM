/* What the source files of the Windows half share. */
#ifndef AUDITIONM_SHIM_INTERNAL_H
#define AUDITIONM_SHIM_INTERNAL_H

#include <windows.h>

/* shim.c */
void shim_log(const char *format, ...);
LONG shim_unix_call(unsigned int code, void *args); /* 0 when the Mac half did what was asked */
BOOL shim_has_mac_half(void);
BOOL shim_env_is_set(const char *name);
BOOL shim_serve_messages(void); /* lets the program's windows work once; FALSE when the program is quitting */
UINT_PTR shim_frame_depth(void);   /* where on its stack the main window answers from; 0 if it does not answer in time */
void shim_announce_menu(UINT index); /* tells the program that menu of its menu bar is about to show */

/* menutext.c: a menu written out as text lines, the form the Mac half reads (see shim_protocol.h) */
struct shim_text {
    char *data;
    size_t length, capacity;
};

struct shim_menu_stats {
    unsigned items;
    unsigned without_text;    /* items the program draws itself or shows as a picture */
    unsigned system_commands; /* items that belong to a window's system menu */
    unsigned unreadable;      /* commands among those without text: a Mac menu could not name them */
};

BOOL shim_text_room(struct shim_text *text, size_t extra);
void shim_text_add(struct shim_text *text, const char *bytes, size_t count);
void shim_text_add_wide(struct shim_text *text, const WCHAR *wide, int count);
void shim_text_free(struct shim_text *text);
void shim_menu_to_text(HMENU menu, struct shim_text *out, BOOL all_disabled, struct shim_menu_stats *stats);
UINT shim_command_titled(HMENU menu, const WCHAR *title); /* 0 if no plain item has that title */

/*
 * redirect.c: leading one of Wine's own functions to one of ours, by a jump
 * written over its first five bytes. Wine's function is reached again by
 * putting those bytes back for the length of the call.
 */
struct shim_redirect {
    BYTE *target;     /* start of the function in Wine's library */
    BYTE original[5]; /* what was there */
    BYTE jump[5];     /* the jump to our function */
    BOOL active;
};

BOOL shim_redirect_available(void); /* only on 32-bit x86, which is what Audition is */
BOOL shim_redirect_install(struct shim_redirect *redirect, void *target, void *replacement);
void shim_original_begin(struct shim_redirect *redirect); /* then call redirect->target, then ... */
void shim_original_end(struct shim_redirect *redirect);
BOOL shim_inside_original(void); /* this thread is between a begin and its end */

/*
 * The other kind of jump, for functions any thread may call at any moment:
 * ours looks at the call and then calls `original`, which runs Wine's
 * function whole. No bytes are put back.
 */
struct shim_passing {
    BYTE *target;   /* start of the function in Wine's library */
    void *original; /* call this to run Wine's function */
    BOOL active;
};

BOOL shim_passing_install(struct shim_passing *passing, void *target, void *replacement);
void shim_code_start(void *target, char *text, size_t room); /* its first bytes as text, for the log */

/* openfile.c */
void open_file_install(void);
BOOL open_file_answers(void);                /* the program's requests for a file to open come to us */
void open_file_hand_next(const WCHAR *path); /* answer the next such request with this file, no file window */
BOOL open_file_hand_pending(void);           /* that answer has not been asked for yet */
void open_file_hand_cancel(void);

/* popup.c */
void popup_install(void);

/* fonts.c: bolder text, when asked for */
void fonts_install(void);

/* sound.c: whether the program is playing or recording */
BOOL sound_watch_install(void); /* TRUE when that can be told */
int sound_busy(DWORD now);      /* 0 quiet, 1 playing, 2 recording */

/* autosave.c: the program's own Save Copy As, chosen every few minutes while it is idle */
void autosave_install(void);
void autosave_tick(HWND main_window, DWORD attached_at); /* from the shim's own thread, every tick */
void autosave_note_activity(void);                       /* a command was just sent to the program */

/* arrivals.c: files handed over from outside, such as a sound double-clicked in Finder */
void arrivals_install(void);
void arrivals_tick(HWND main_window, DWORD attached_at); /* from the shim's own thread, every tick */

#endif
