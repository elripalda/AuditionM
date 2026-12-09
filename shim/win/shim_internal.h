/* What the source files of the Windows half share. */
#ifndef AUDITIONM_SHIM_INTERNAL_H
#define AUDITIONM_SHIM_INTERNAL_H

#include <windows.h>

/* shim.c */
void shim_log(const char *format, ...);
LONG shim_unix_call(unsigned int code, void *args); /* 0 when the Mac half did what was asked */
BOOL shim_has_mac_half(void);
BOOL shim_env_is_set(const char *name);

/* openfile.c */
void open_file_install(void);

#endif
