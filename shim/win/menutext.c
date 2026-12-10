/*
 * AuditionM in-app shim, Windows half: writes a Windows menu out as the text
 * lines the Mac half reads (the format is described in shim_protocol.h).
 * Used for the menu bar and for right-click menus.
 */
#include <windows.h>

#include <stdio.h>
#include <string.h>

#include "../shim_protocol.h"
#include "shim_internal.h"

#ifndef ARRAY_SIZE
#define ARRAY_SIZE(a) (sizeof(a) / sizeof((a)[0]))
#endif

#define MAX_MENU_DEPTH 8
#define MAX_MENU_ITEMS 20000

BOOL shim_text_room(struct shim_text *text, size_t extra) {
    if (text->length + extra + 1 > text->capacity) {
        size_t wanted = text->capacity ? text->capacity * 2 : 16384;
        char *grown;
        while (wanted < text->length + extra + 1) {
            wanted *= 2;
        }
        grown = text->data ? HeapReAlloc(GetProcessHeap(), 0, text->data, wanted) : HeapAlloc(GetProcessHeap(), 0, wanted);
        if (grown == NULL) {
            return FALSE;
        }
        text->data = grown;
        text->capacity = wanted;
    }
    return TRUE;
}

void shim_text_add(struct shim_text *text, const char *bytes, size_t count) {
    if (shim_text_room(text, count)) {
        memcpy(text->data + text->length, bytes, count);
        text->length += count;
        text->data[text->length] = 0;
    }
}

/* Appends UTF-16 text as UTF-8, with anything that would break a line turned into a space. */
void shim_text_add_wide(struct shim_text *text, const WCHAR *wide, int count) {
    char utf8[1600];
    int n, i;

    if (wide == NULL || count <= 0) {
        return;
    }
    n = WideCharToMultiByte(CP_UTF8, 0, wide, count, utf8, sizeof(utf8), NULL, NULL);
    for (i = 0; i < n; i++) {
        if ((unsigned char)utf8[i] < 0x20) {
            utf8[i] = ' ';
        }
    }
    if (n > 0) {
        shim_text_add(text, utf8, (size_t)n);
    }
}

void shim_text_free(struct shim_text *text) {
    if (text->data != NULL) {
        HeapFree(GetProcessHeap(), 0, text->data);
    }
    text->data = NULL;
    text->length = text->capacity = 0;
}

/*
 * "&Save\tCtrl+S" -> title "Save", shortcut "Ctrl+S". A single "&" marks the
 * underlined letter and is dropped; "&&" is a real ampersand.
 */
static void split_item_text(const WCHAR *raw, WCHAR *title, int *title_len, const WCHAR **shortcut, int *shortcut_len) {
    int out = 0;
    const WCHAR *p = raw;

    *shortcut = NULL;
    *shortcut_len = 0;
    while (*p) {
        if (*p == '\t' || *p == '\a') { /* tab, or the mark for right-aligned text */
            *shortcut = p + 1;
            *shortcut_len = lstrlenW(p + 1);
            break;
        }
        if (*p == '&') {
            if (p[1] == '&') {
                title[out++] = '&';
                p += 2;
                continue;
            }
            p++;
            continue;
        }
        title[out++] = *p++;
    }
    while (out > 0 && title[out - 1] == ' ') {
        out--;
    }
    *title_len = out;
}

/* Reads one item. FALSE if Windows will not say what it is. */
static BOOL read_item(HMENU menu, int index, MENUITEMINFOW *info, WCHAR *raw, int raw_size) {
    memset(info, 0, sizeof(*info));
    info->cbSize = sizeof(*info);
    info->fMask = MIIM_FTYPE | MIIM_STATE | MIIM_ID | MIIM_SUBMENU | MIIM_STRING;
    info->dwTypeData = raw;
    info->cch = (UINT)raw_size - 1;
    raw[0] = 0;
    if (!GetMenuItemInfoW(menu, (UINT)index, TRUE, info)) {
        return FALSE;
    }
    raw[raw_size - 1] = 0;
    if (info->fType & MFT_OWNERDRAW) {
        raw[0] = 0; /* the program paints it; there is no text to show */
    }
    return TRUE;
}

/* Does this menu hold anything but separators and the commands of a window's system menu? */
static BOOL holds_program_commands(HMENU menu) {
    int count = GetMenuItemCount(menu), i;

    for (i = 0; i < count; i++) {
        MENUITEMINFOW info;
        memset(&info, 0, sizeof(info));
        info.cbSize = sizeof(info);
        info.fMask = MIIM_FTYPE | MIIM_ID | MIIM_SUBMENU;
        if (!GetMenuItemInfoW(menu, (UINT)i, TRUE, &info) || (info.fType & MFT_SEPARATOR)) {
            continue;
        }
        if (info.hSubMenu != NULL || info.wID < 0xF000 || info.wID > 0xFFFF) {
            return TRUE;
        }
    }
    return FALSE;
}

static void menu_lines(HMENU menu, int depth, struct shim_text *out, BOOL all_disabled, struct shim_menu_stats *stats) {
    int count = GetMenuItemCount(menu);
    int i;

    if (count <= 0 || depth > MAX_MENU_DEPTH) {
        return;
    }
    for (i = 0; i < count && stats->items < MAX_MENU_ITEMS; i++) {
        WCHAR raw[512], title[512];
        const WCHAR *shortcut;
        int title_len, shortcut_len;
        unsigned flags = 0;
        char head[64];
        MENUITEMINFOW info;

        if (!read_item(menu, i, &info, raw, ARRAY_SIZE(raw))) {
            continue;
        }
        split_item_text(raw, title, &title_len, &shortcut, &shortcut_len);

        if (info.fType & MFT_SEPARATOR) {
            flags |= SHIM_ITEM_SEPARATOR;
        }
        if (info.fState & (MFS_DISABLED | MFS_GRAYED)) {
            flags |= SHIM_ITEM_DISABLED;
        }
        if (info.fState & MFS_CHECKED) {
            flags |= SHIM_ITEM_CHECKED;
        }
        if (info.fType & MFT_RADIOCHECK) {
            flags |= SHIM_ITEM_RADIO;
        }
        if (info.hSubMenu != NULL) {
            flags |= SHIM_ITEM_SUBMENU;
        }
        if (title_len == 0 && !(flags & SHIM_ITEM_SEPARATOR)) {
            flags |= SHIM_ITEM_NO_TEXT;
            stats->without_text++;
            /* What Windows adds to a menu bar for a maximized inner window (its icon with the
               system menu, its three buttons) does not count: nothing of the program's is in it. */
            if (info.hSubMenu != NULL ? holds_program_commands(info.hSubMenu)
                                      : !(info.wID >= 0xF000 && info.wID <= 0xFFFF)) {
                stats->unreadable++;
            }
        }
        if (info.hSubMenu == NULL && info.wID >= 0xF000 && info.wID <= 0xFFFF && !(flags & SHIM_ITEM_SEPARATOR)) {
            stats->system_commands++; /* Restore, Move, Size, Close and the like */
        }
        /* While a dialog is up, Windows lets nobody use the window's menu. Show that. */
        if (all_disabled && !(flags & (SHIM_ITEM_SEPARATOR | SHIM_ITEM_SUBMENU))) {
            flags |= SHIM_ITEM_DISABLED;
        }

        snprintf(head, sizeof(head), "%d\t%u\t%u\t%u\t", depth, flags, info.hSubMenu ? 0u : (unsigned)info.wID,
                 (unsigned)(UINT_PTR)info.hSubMenu);
        shim_text_add(out, head, strlen(head));
        shim_text_add_wide(out, title, title_len);
        shim_text_add(out, "\t", 1);
        shim_text_add_wide(out, shortcut, shortcut_len);
        shim_text_add(out, "\n", 1);
        stats->items++;

        if (info.hSubMenu != NULL) {
            menu_lines(info.hSubMenu, depth + 1, out, all_disabled, stats);
        }
    }
}

/* Appends the menu and everything below it to `out`, and counts what it holds. */
void shim_menu_to_text(HMENU menu, struct shim_text *out, BOOL all_disabled, struct shim_menu_stats *stats) {
    memset(stats, 0, sizeof(*stats));
    if (menu != NULL) {
        menu_lines(menu, 0, out, all_disabled, stats);
    }
}

static UINT command_titled(HMENU menu, const WCHAR *wanted, int depth) {
    int count = GetMenuItemCount(menu);
    int i;

    for (i = 0; i < count && depth <= MAX_MENU_DEPTH; i++) {
        WCHAR raw[512], title[512];
        const WCHAR *shortcut;
        int title_len, shortcut_len;
        MENUITEMINFOW info;

        if (!read_item(menu, i, &info, raw, ARRAY_SIZE(raw))) {
            continue;
        }
        if (info.hSubMenu != NULL) {
            UINT found;
            if (GetMenuItemCount(info.hSubMenu) > 80) {
                continue; /* a plugin list: no command looked for is in there, and reading it costs */
            }
            found = command_titled(info.hSubMenu, wanted, depth + 1);
            if (found != 0) {
                return found;
            }
            continue;
        }
        split_item_text(raw, title, &title_len, &shortcut, &shortcut_len);
        title[title_len] = 0;
        if (title_len > 0 && lstrcmpiW(title, wanted) == 0) {
            return info.wID;
        }
    }
    return 0;
}

/* The command of the first plain item, anywhere below this menu, that has this title. 0 if none. */
UINT shim_command_titled(HMENU menu, const WCHAR *title) {
    return menu != NULL ? command_titled(menu, title, 0) : 0;
}
