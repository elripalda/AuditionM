/*
 * AuditionM in-app shim, Windows half: another font for dialogs and lists,
 * and bolder text, when asked for.
 *
 * A program asks Windows for a font by name and weight. Wine's settings can
 * make a name stand for another font, but only a name that is no font of its
 * own: "MS Sans Serif" and "Tahoma", which a program of 2004 asks for, are
 * fonts Wine has, so the program gets exactly those whatever the settings
 * say (seen on GitHub's Mac: every font choice gave the same dialog). And
 * nothing in the settings can say "and make it bold".
 *
 * So a jump at the start of each of Wine's functions that make a font leads
 * here first. A request for one of the fonts dialogs and lists are drawn in
 * is passed on with the chosen font's name in its place (AUDITIONM_FONT_FACE)
 * and, at less than bold, as a request for bold (AUDITIONM_FONT_BOLD). Every
 * other request is passed on as it is: the fonts the program draws its own
 * displays with are left alone.
 *
 * Installed as early as this library is loaded, since a font made before
 * that stays as it was made.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <string.h>

#include "shim_internal.h"

#define LIGHTER_THAN 600 /* requests below this weight are made bold */

typedef HFONT(WINAPI *indirect_w_t)(const LOGFONTW *);
typedef HFONT(WINAPI *indirect_a_t)(const LOGFONTA *);
typedef HFONT(WINAPI *indirect_ex_w_t)(const ENUMLOGFONTEXDVW *);
typedef HFONT(WINAPI *indirect_ex_a_t)(const ENUMLOGFONTEXDVA *);
typedef HFONT(WINAPI *font_w_t)(int, int, int, int, int, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD,
                                const WCHAR *);
typedef HFONT(WINAPI *font_a_t)(int, int, int, int, int, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD, DWORD,
                                const char *);

static struct shim_passing pass_indirect_w, pass_indirect_a, pass_ex_w, pass_ex_a, pass_w, pass_a;

/* The names a program of that time asks for when it wants the font of dialogs and lists. */
static const WCHAR *const interface_fonts[] = {L"MS Sans Serif", L"Microsoft Sans Serif", L"MS Shell Dlg",
                                               L"MS Shell Dlg 2", L"Tahoma",        NULL};
static WCHAR chosen_font[LF_FACESIZE]; /* the font to use in their place; empty: the fonts themselves */
static char chosen_font_ansi[LF_FACESIZE];
static BOOL make_bold;

static BOOL is_interface_font_w(const WCHAR *name) {
    WCHAR face[LF_FACESIZE + 1];
    int i;

    if (name == NULL || name[0] == 0) {
        return FALSE;
    }
    lstrcpynW(face, name, LF_FACESIZE + 1); /* a name that fills its 32 characters has no ending zero */
    for (i = 0; interface_fonts[i] != NULL; i++) {
        if (lstrcmpiW(face, interface_fonts[i]) == 0) {
            return TRUE;
        }
    }
    return chosen_font[0] != 0 && lstrcmpiW(face, chosen_font) == 0;
}

static BOOL is_interface_font_a(const char *name) {
    char face[LF_FACESIZE + 1];
    WCHAR wide[LF_FACESIZE + 1];

    if (name == NULL || name[0] == 0) {
        return FALSE;
    }
    lstrcpynA(face, name, LF_FACESIZE + 1);
    if (MultiByteToWideChar(CP_ACP, 0, face, -1, wide, LF_FACESIZE + 1) == 0) {
        return FALSE;
    }
    return is_interface_font_w(wide);
}

/* What is changed in a request for one of those fonts: the name, the weight, or both. */
static void change_w(LOGFONTW *font) {
    if (chosen_font[0] != 0) {
        lstrcpynW(font->lfFaceName, chosen_font, LF_FACESIZE);
    }
    if (make_bold && font->lfWeight < LIGHTER_THAN) {
        font->lfWeight = FW_BOLD;
    }
}

static void change_a(LOGFONTA *font) {
    if (chosen_font_ansi[0] != 0) {
        lstrcpynA(font->lfFaceName, chosen_font_ansi, LF_FACESIZE);
    }
    if (make_bold && font->lfWeight < LIGHTER_THAN) {
        font->lfWeight = FW_BOLD;
    }
}

static HFONT WINAPI changed_indirect_w(const LOGFONTW *font) {
    LOGFONTW changed;

    if (font != NULL && is_interface_font_w(font->lfFaceName)) {
        changed = *font;
        change_w(&changed);
        font = &changed;
    }
    return ((indirect_w_t)pass_indirect_w.original)(font);
}

static HFONT WINAPI changed_indirect_a(const LOGFONTA *font) {
    LOGFONTA changed;

    if (font != NULL && is_interface_font_a(font->lfFaceName)) {
        changed = *font;
        change_a(&changed);
        font = &changed;
    }
    return ((indirect_a_t)pass_indirect_a.original)(font);
}

static HFONT WINAPI changed_ex_w(const ENUMLOGFONTEXDVW *font) {
    ENUMLOGFONTEXDVW changed;

    if (font != NULL && is_interface_font_w(font->elfEnumLogfontEx.elfLogFont.lfFaceName)) {
        changed = *font;
        change_w(&changed.elfEnumLogfontEx.elfLogFont);
        font = &changed;
    }
    return ((indirect_ex_w_t)pass_ex_w.original)(font);
}

static HFONT WINAPI changed_ex_a(const ENUMLOGFONTEXDVA *font) {
    ENUMLOGFONTEXDVA changed;

    if (font != NULL && is_interface_font_a(font->elfEnumLogfontEx.elfLogFont.lfFaceName)) {
        changed = *font;
        change_a(&changed.elfEnumLogfontEx.elfLogFont);
        font = &changed;
    }
    return ((indirect_ex_a_t)pass_ex_a.original)(font);
}

static HFONT WINAPI changed_w(int height, int width, int escapement, int orientation, int weight, DWORD italic,
                              DWORD underline, DWORD strikeout, DWORD charset, DWORD precision, DWORD clipping,
                              DWORD quality, DWORD pitch, const WCHAR *name) {
    if (is_interface_font_w(name)) {
        if (make_bold && weight < LIGHTER_THAN) {
            weight = FW_BOLD;
        }
        if (chosen_font[0] != 0) {
            name = chosen_font;
        }
    }
    return ((font_w_t)pass_w.original)(height, width, escapement, orientation, weight, italic, underline, strikeout, charset,
                                       precision, clipping, quality, pitch, name);
}

static HFONT WINAPI changed_a(int height, int width, int escapement, int orientation, int weight, DWORD italic,
                              DWORD underline, DWORD strikeout, DWORD charset, DWORD precision, DWORD clipping,
                              DWORD quality, DWORD pitch, const char *name) {
    if (is_interface_font_a(name)) {
        if (make_bold && weight < LIGHTER_THAN) {
            weight = FW_BOLD;
        }
        if (chosen_font_ansi[0] != 0) {
            name = chosen_font_ansi;
        }
    }
    return ((font_a_t)pass_a.original)(height, width, escapement, orientation, weight, italic, underline, strikeout, charset,
                                       precision, clipping, quality, pitch, name);
}

static int watch(struct shim_passing *passing, HMODULE library, const char *name, void *replacement) {
    void *target = (void *)GetProcAddress(library, name);
    char start[40];

    if (shim_passing_install(passing, target, replacement)) {
        return 1;
    }
    shim_code_start(target, start, sizeof(start));
    shim_log("fonts: %s could not be given a jump (it starts with: %s)", name, start);
    return 0;
}

void fonts_install(void) {
    HMODULE gdi = GetModuleHandleA("gdi32.dll");
    int watched = 0;

    DWORD length = GetEnvironmentVariableW(L"AUDITIONM_FONT_FACE", chosen_font, LF_FACESIZE);
    if (length == 0 || length >= LF_FACESIZE ||
        WideCharToMultiByte(CP_ACP, 0, chosen_font, -1, chosen_font_ansi, LF_FACESIZE, NULL, NULL) == 0) {
        chosen_font[0] = 0;
        chosen_font_ansi[0] = 0;
    }
    make_bold = shim_env_is_set("AUDITIONM_FONT_BOLD");
    if (chosen_font[0] == 0 && !make_bold) {
        return; /* nothing was chosen: no jumps, the program's fonts as they are */
    }
    if (!shim_redirect_available() || gdi == NULL) {
        shim_log("fonts: a choice was made, but it cannot be applied in this kind of program");
        return;
    }
    watched += watch(&pass_indirect_w, gdi, "CreateFontIndirectW", (void *)changed_indirect_w);
    watched += watch(&pass_indirect_a, gdi, "CreateFontIndirectA", (void *)changed_indirect_a);
    watched += watch(&pass_ex_w, gdi, "CreateFontIndirectExW", (void *)changed_ex_w);
    watched += watch(&pass_ex_a, gdi, "CreateFontIndirectExA", (void *)changed_ex_a);
    watched += watch(&pass_w, gdi, "CreateFontW", (void *)changed_w);
    watched += watch(&pass_a, gdi, "CreateFontA", (void *)changed_a);
    shim_log("fonts: dialogs and lists are drawn %s%s%s (%d of 6 font functions watched)",
             chosen_font[0] != 0 ? "in the chosen font" : "in their own font", make_bold ? ", in bold" : "",
             watched == 6 ? "" : "; not every way of asking for a font is covered", watched);
}
