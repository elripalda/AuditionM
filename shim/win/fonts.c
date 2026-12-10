/*
 * AuditionM in-app shim, Windows half: bolder text, when asked for.
 *
 * A program asks Windows for a font by name and weight. Which font a name
 * stands for is set in Wine's settings (the launcher's font choice does
 * that), but nothing there can say "and make it bold": a program of 2004
 * asks for its dialog fonts at normal weight and gets what it asks for.
 *
 * With AUDITIONM_FONT_BOLD set, a jump at the start of each of Wine's
 * functions that make a font leads here first. A request for one of the fonts
 * dialogs and lists are drawn in, at less than bold, is passed on as a
 * request for bold; every other request is passed on as it is. Fonts the
 * program draws its own displays with are left alone.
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
static WCHAR chosen_font[LF_FACESIZE]; /* the font those names stand for now, should the program ask for it by name */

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

static HFONT WINAPI bold_indirect_w(const LOGFONTW *font) {
    LOGFONTW bold;

    if (font != NULL && font->lfWeight < LIGHTER_THAN && is_interface_font_w(font->lfFaceName)) {
        bold = *font;
        bold.lfWeight = FW_BOLD;
        font = &bold;
    }
    return ((indirect_w_t)pass_indirect_w.original)(font);
}

static HFONT WINAPI bold_indirect_a(const LOGFONTA *font) {
    LOGFONTA bold;

    if (font != NULL && font->lfWeight < LIGHTER_THAN && is_interface_font_a(font->lfFaceName)) {
        bold = *font;
        bold.lfWeight = FW_BOLD;
        font = &bold;
    }
    return ((indirect_a_t)pass_indirect_a.original)(font);
}

static HFONT WINAPI bold_ex_w(const ENUMLOGFONTEXDVW *font) {
    ENUMLOGFONTEXDVW bold;

    if (font != NULL && font->elfEnumLogfontEx.elfLogFont.lfWeight < LIGHTER_THAN &&
        is_interface_font_w(font->elfEnumLogfontEx.elfLogFont.lfFaceName)) {
        bold = *font;
        bold.elfEnumLogfontEx.elfLogFont.lfWeight = FW_BOLD;
        font = &bold;
    }
    return ((indirect_ex_w_t)pass_ex_w.original)(font);
}

static HFONT WINAPI bold_ex_a(const ENUMLOGFONTEXDVA *font) {
    ENUMLOGFONTEXDVA bold;

    if (font != NULL && font->elfEnumLogfontEx.elfLogFont.lfWeight < LIGHTER_THAN &&
        is_interface_font_a(font->elfEnumLogfontEx.elfLogFont.lfFaceName)) {
        bold = *font;
        bold.elfEnumLogfontEx.elfLogFont.lfWeight = FW_BOLD;
        font = &bold;
    }
    return ((indirect_ex_a_t)pass_ex_a.original)(font);
}

static HFONT WINAPI bold_w(int height, int width, int escapement, int orientation, int weight, DWORD italic,
                           DWORD underline, DWORD strikeout, DWORD charset, DWORD precision, DWORD clipping, DWORD quality,
                           DWORD pitch, const WCHAR *name) {
    if (weight < LIGHTER_THAN && is_interface_font_w(name)) {
        weight = FW_BOLD;
    }
    return ((font_w_t)pass_w.original)(height, width, escapement, orientation, weight, italic, underline, strikeout, charset,
                                       precision, clipping, quality, pitch, name);
}

static HFONT WINAPI bold_a(int height, int width, int escapement, int orientation, int weight, DWORD italic,
                           DWORD underline, DWORD strikeout, DWORD charset, DWORD precision, DWORD clipping, DWORD quality,
                           DWORD pitch, const char *name) {
    if (weight < LIGHTER_THAN && is_interface_font_a(name)) {
        weight = FW_BOLD;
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
    shim_log("bolder text: %s could not be given a jump (it starts with: %s)", name, start);
    return 0;
}

void fonts_install(void) {
    HMODULE gdi = GetModuleHandleA("gdi32.dll");
    int watched = 0;

    if (!shim_env_is_set("AUDITIONM_FONT_BOLD")) {
        return;
    }
    if (!shim_redirect_available() || gdi == NULL) {
        shim_log("bolder text is not available in this kind of program");
        return;
    }
    if (GetEnvironmentVariableW(L"AUDITIONM_FONT_FACE", chosen_font, LF_FACESIZE) >= LF_FACESIZE) {
        chosen_font[0] = 0;
    }
    watched += watch(&pass_indirect_w, gdi, "CreateFontIndirectW", (void *)bold_indirect_w);
    watched += watch(&pass_indirect_a, gdi, "CreateFontIndirectA", (void *)bold_indirect_a);
    watched += watch(&pass_ex_w, gdi, "CreateFontIndirectExW", (void *)bold_ex_w);
    watched += watch(&pass_ex_a, gdi, "CreateFontIndirectExA", (void *)bold_ex_a);
    watched += watch(&pass_w, gdi, "CreateFontW", (void *)bold_w);
    watched += watch(&pass_a, gdi, "CreateFontA", (void *)bold_a);
    shim_log("bolder text: the fonts of dialogs and lists are asked for in bold (%d of 6 font functions watched)", watched);
}
