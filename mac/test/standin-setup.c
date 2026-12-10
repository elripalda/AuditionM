/*
 * A stand-in for an installer on a disc, for the smoke test (no Adobe files
 * anywhere). Started the way AuditionM starts Adobe's installer, it:
 *  - notes whether it was started from a CD drive, as the app arranges;
 *  - reads a file from its own disc;
 *  - "installs": writes an Audition.exe placeholder where Audition 1.5 goes,
 *    and one registry value.
 * Build: i686-w64-mingw32-gcc -O2 -o SETUP.EXE standin-setup.c
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdio.h>
#include <string.h>

static int write_text(const char *path, const char *text) {
    FILE *file = fopen(path, "wb");
    if (file == NULL) {
        return 0;
    }
    fputs(text, file);
    fclose(file);
    return 1;
}

int main(void) {
    char self[MAX_PATH], root[4] = "?:\\", payload[MAX_PATH], line[200] = "", folder[MAX_PATH], path[MAX_PATH];
    const char *install = "C:\\Program Files (x86)\\Adobe\\Audition 1.5";
    FILE *disc;
    HKEY key;
    UINT type;

    GetModuleFileNameA(NULL, self, sizeof(self));
    root[0] = self[0];
    type = GetDriveTypeA(root);
    printf("standin-setup: started from %s, drive type %u\n", root, type);

    /* Something from its own disc, next to it. */
    strcpy(payload, self);
    *(strrchr(payload, '\\') + 1) = 0;
    strcat(payload, "PAYLOAD.TXT");
    disc = fopen(payload, "rb");
    if (disc != NULL) {
        if (fgets(line, sizeof(line), disc) == NULL) {
            line[0] = 0;
        }
        fclose(disc);
    }

    CreateDirectoryA("C:\\Program Files (x86)", NULL);
    CreateDirectoryA("C:\\Program Files (x86)\\Adobe", NULL);
    CreateDirectoryA(install, NULL);
    snprintf(path, sizeof(path), "%s\\Audition.exe", install);
    if (!write_text(path, "MZ stand-in installed by standin-setup")) {
        printf("standin-setup: could not write Audition.exe\n");
        return 1;
    }
    snprintf(folder, sizeof(folder), "cdrom=%s\npayload=%s\n", type == DRIVE_CDROM ? "yes" : "no", line);
    snprintf(path, sizeof(path), "%s\\install-check.txt", install);
    write_text(path, folder);

    if (RegCreateKeyExA(HKEY_LOCAL_MACHINE, "Software\\Adobe\\Audition\\1.5", 0, NULL, 0, KEY_WRITE, NULL, &key, NULL) ==
        ERROR_SUCCESS) {
        RegSetValueExA(key, "InstalledBy", 0, REG_SZ, (const BYTE *)"standin-setup", 14);
        RegCloseKey(key);
    }
    printf("standin-setup: done\n");
    return 0;
}
