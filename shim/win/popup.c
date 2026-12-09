/*
 * AuditionM in-app shim, Windows half: right-click menus as Mac menus.
 *
 * A Windows program shows such a menu with TrackPopupMenu, which lives in
 * Wine's user32.dll and draws the menu itself, in the Windows look. A jump at
 * the start of that function (see redirect.c) leads here instead. The menu is
 * written out as text, the Mac half shows it as a Mac menu at the same spot,
 * and the chosen item goes back to the program the way Windows would hand it
 * over: as the function's result, or as a WM_COMMAND to the owning window.
 *
 * Wine's own menu is still used for menus a Mac menu cannot stand in for:
 * ones the program draws itself, ones made of pictures, a window's system
 * menu, and ones whose program wants the item's position instead of its
 * command. AUDITIONM_CLASSIC_POPUPS switches the whole thing off.
 */
#include <windows.h>

#include <string.h>

#include "../shim_protocol.h"
#include "shim_internal.h"

typedef BOOL(WINAPI *track_t)(HMENU, UINT, int, int, int, HWND, const RECT *);
typedef BOOL(WINAPI *track_ex_t)(HMENU, UINT, int, int, HWND, TPMPARAMS *);

static struct shim_redirect redirect_track, redirect_track_ex;

/* Notes for the log, kept to a number that cannot fill it. */
static LONG notes_left = 200;

static BOOL may_note(void) {
    return InterlockedDecrement(&notes_left) >= 0;
}

/* Why a Mac menu cannot stand in for this one, or NULL if it can. */
static const char *menu_obstacle(HMENU menu, int depth) {
    MENUINFO style;
    int count, i;

    memset(&style, 0, sizeof(style));
    style.cbSize = sizeof(style);
    style.fMask = MIM_STYLE;
    if (GetMenuInfo(menu, &style) && (style.dwStyle & MNS_NOTIFYBYPOS)) {
        return "the program asks for an item's position, not its command";
    }
    count = GetMenuItemCount(menu);
    if (count <= 0) {
        /* A menu inside may be filled in only when it is about to show. */
        return depth == 0 ? "it has no items" : NULL;
    }
    if (depth > 6) {
        return "it is nested too deep";
    }
    for (i = 0; i < count; i++) {
        MENUITEMINFOW info;
        memset(&info, 0, sizeof(info));
        info.cbSize = sizeof(info);
        info.fMask = MIIM_FTYPE | MIIM_ID | MIIM_SUBMENU;
        if (!GetMenuItemInfoW(menu, (UINT)i, TRUE, &info)) {
            return "an item could not be read";
        }
        if (info.fType & MFT_OWNERDRAW) {
            return "the program draws it itself";
        }
        if (info.fType & MFT_BITMAP) {
            return "it is made of pictures";
        }
        if (info.hSubMenu != NULL) {
            const char *inside = menu_obstacle(info.hSubMenu, depth + 1);
            if (inside != NULL) {
                return inside;
            }
        } else if (!(info.fType & MFT_SEPARATOR) && info.wID >= 0xF000 && info.wID <= 0xFFFF) {
            return "it is a window's system menu"; /* Restore, Move, Size, Close */
        }
    }
    return NULL;
}

/*
 * A program enables, ticks and fills in a menu when Windows says it is about
 * to show. The Mac menu is built in one go, so say it for the menu and for
 * everything inside it before reading it.
 */
static void announce(HWND owner, HMENU menu, UINT index, int depth) {
    int count, i;

    SendMessageW(owner, WM_INITMENUPOPUP, (WPARAM)menu, MAKELPARAM(index, FALSE));
    count = GetMenuItemCount(menu);
    for (i = 0; i < count && depth < 6; i++) {
        HMENU inside = GetSubMenu(menu, i);
        if (inside != NULL) {
            announce(owner, inside, (UINT)i, depth + 1);
        }
    }
}

/*
 * Shows the menu as a Mac menu. Returns FALSE if it was not shown that way,
 * and Wine's own function should run. Otherwise *result is what
 * TrackPopupMenu returns.
 */
static BOOL show_as_mac_menu(HMENU menu, UINT flags, int x, int y, HWND owner, BOOL *result) {
    struct shim_text text = {NULL, 0, 0};
    struct shim_menu_stats stats;
    struct shim_popup_begin begin;
    BOOL notify = (flags & TPM_NONOTIFY) == 0;
    UINT command = 0;
    const char *obstacle;

    if (shim_inside_original() || !shim_has_mac_half() || menu == NULL || owner == NULL || !IsWindow(owner)) {
        return FALSE;
    }
    obstacle = menu_obstacle(menu, 0);
    if (obstacle != NULL) {
        if (may_note()) {
            shim_log("a right-click menu keeps the Windows look: %s", obstacle);
        }
        return FALSE;
    }

    if (notify) {
        SendMessageW(owner, WM_ENTERMENULOOP, TRUE, 0);
        SendMessageW(owner, WM_INITMENU, (WPARAM)menu, 0);
        announce(owner, menu, 0, 0);
    }
    shim_menu_to_text(menu, &text, FALSE, &stats);

    memset(&begin, 0, sizeof(begin));
    begin.text = (uint32_t)(UINT_PTR)text.data;
    begin.length = (uint32_t)text.length;
    begin.x = x;
    begin.y = y;
    if (flags & TPM_RIGHTALIGN) {
        begin.flags |= SHIM_POPUP_RIGHT;
    } else if (flags & TPM_CENTERALIGN) {
        begin.flags |= SHIM_POPUP_CENTER;
    }
    if (flags & TPM_BOTTOMALIGN) {
        begin.flags |= SHIM_POPUP_BOTTOM;
    } else if (flags & TPM_VCENTERALIGN) {
        begin.flags |= SHIM_POPUP_VCENTER;
    }

    obstacle = NULL;
    if (stats.items == 0 || text.data == NULL) {
        obstacle = "nothing in it could be read";
    } else if (stats.without_text > 0) {
        obstacle = "it has items without text";
    } else if (shim_unix_call(SHIM_CALL_POPUP_BEGIN, &begin) != 0 || begin.token == 0) {
        obstacle = "the Mac half did not take it";
    }
    if (obstacle != NULL) {
        /* Not after all. Wine's menu will tell the program about itself once more, which does no harm. */
        if (may_note()) {
            shim_log("a right-click menu keeps the Windows look: %s (%u items)", obstacle, stats.items);
        }
        shim_text_free(&text);
        if (notify) {
            SendMessageW(owner, WM_EXITMENULOOP, TRUE, 0);
        }
        return FALSE;
    }

    /* Keep the program's windows working until the Mac menu has gone, as Windows' own menu loop does. */
    for (;;) {
        struct shim_popup_poll poll;

        if (!shim_serve_messages()) {
            break;
        }
        memset(&poll, 0, sizeof(poll));
        poll.token = begin.token;
        if (shim_unix_call(SHIM_CALL_POPUP_POLL, &poll) != 0) {
            break;
        }
        if (poll.done) {
            command = poll.command;
            break;
        }
        MsgWaitForMultipleObjects(0, NULL, FALSE, 20, QS_ALLINPUT);
    }
    shim_text_free(&text);
    if (notify) {
        SendMessageW(owner, WM_EXITMENULOOP, TRUE, 0);
    }
    if (may_note()) {
        shim_log("a right-click menu was shown as a Mac menu: %u items, flags %04x, command %u %s", stats.items, flags,
                 command, command == 0 ? "(nothing chosen)" : (flags & TPM_RETURNCMD) ? "handed back" : "posted");
    }

    if (flags & TPM_RETURNCMD) {
        *result = (BOOL)command;
    } else {
        if (command != 0) {
            PostMessageW(owner, WM_COMMAND, MAKEWPARAM(command & 0xFFFF, 0), 0);
        }
        *result = TRUE;
    }
    return TRUE;
}

static BOOL WINAPI track_popup_menu(HMENU menu, UINT flags, int x, int y, int reserved, HWND owner, const RECT *rect) {
    BOOL result = FALSE;

    if (show_as_mac_menu(menu, flags, x, y, owner, &result)) {
        return result;
    }
    shim_original_begin(&redirect_track);
    result = ((track_t)(void *)redirect_track.target)(menu, flags, x, y, reserved, owner, rect);
    shim_original_end(&redirect_track);
    return result;
}

static BOOL WINAPI track_popup_menu_ex(HMENU menu, UINT flags, int x, int y, HWND owner, TPMPARAMS *params) {
    BOOL result = FALSE;

    if (show_as_mac_menu(menu, flags, x, y, owner, &result)) {
        return result;
    }
    shim_original_begin(&redirect_track_ex);
    result = ((track_ex_t)(void *)redirect_track_ex.target)(menu, flags, x, y, owner, params);
    shim_original_end(&redirect_track_ex);
    return result;
}

void popup_install(void) {
    HMODULE user = GetModuleHandleA("user32.dll");

    if (!shim_redirect_available() || user == NULL || shim_env_is_set("AUDITIONM_CLASSIC_POPUPS")) {
        return;
    }
    shim_redirect_install(&redirect_track, (void *)GetProcAddress(user, "TrackPopupMenu"), (void *)track_popup_menu);
    shim_redirect_install(&redirect_track_ex, (void *)GetProcAddress(user, "TrackPopupMenuEx"), (void *)track_popup_menu_ex);
    shim_log("right-click menus are Mac menus (%s)",
             redirect_track.active && redirect_track_ex.active ? "both forms" : redirect_track.active || redirect_track_ex.active ? "one form" : "not installed");
}
