/*
 * auditionm-start.exe: starts a Windows program with the in-app shim loaded.
 *
 *   auditionm-start.exe "C:\...\Audition.exe" [arguments]
 *
 * The program is started normally and untouched. Once it is running, it is
 * asked to load auditionm.dll through LoadLibrary, the ordinary way a Windows
 * program loads any library; nothing in the program's own files or code is
 * changed. This program then waits and exits with the program's exit code, so
 * the app's launcher sees how Audition ended.
 *
 * If loading the shim fails, the program simply runs without it: its menus
 * stay in its window.
 */
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

#include <stdarg.h>
#include <stdio.h>
#include <string.h>

static void say(const char *format, ...) {
    char line[500];
    int used;
    DWORD written;
    HANDLE err = GetStdHandle(STD_ERROR_HANDLE);
    va_list args;

    used = snprintf(line, sizeof(line), "auditionm-start: ");
    va_start(args, format);
    used += vsnprintf(line + used, sizeof(line) - (size_t)used - 2, format, args);
    va_end(args);
    if (used < 0 || used > (int)sizeof(line) - 2) {
        used = (int)sizeof(line) - 2;
    }
    line[used++] = '\n';
    if (err != NULL && err != INVALID_HANDLE_VALUE) {
        WriteFile(err, line, (DWORD)used, &written, NULL);
    }
}

/* Has the other program load the library whose path is given. TRUE if it did. */
static BOOL load_library_in(HANDLE process, const WCHAR *library) {
    SIZE_T bytes = ((SIZE_T)lstrlenW(library) + 1) * sizeof(WCHAR);
    HMODULE kernel = GetModuleHandleW(L"kernel32.dll");
    LPTHREAD_START_ROUTINE load = (LPTHREAD_START_ROUTINE)(void *)GetProcAddress(kernel, "LoadLibraryW");
    void *remote;
    HANDLE thread;
    DWORD result = 0;
    BOOL ok = FALSE, finished = FALSE;

    if (load == NULL) {
        return FALSE;
    }
    remote = VirtualAllocEx(process, NULL, bytes, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
    if (remote == NULL) {
        say("could not reserve memory in the program (error %lu)", GetLastError());
        return FALSE;
    }
    if (WriteProcessMemory(process, remote, library, bytes, NULL)) {
        /* System libraries sit at the same address in every program of the same kind. */
        thread = CreateRemoteThread(process, NULL, 0, load, remote, 0, NULL);
        if (thread != NULL) {
            if (WaitForSingleObject(thread, 20000) == WAIT_OBJECT_0) {
                finished = TRUE;
                if (GetExitCodeThread(thread, &result)) {
                    ok = result != 0;
                }
            } else {
                say("the program is slow to start; the shim may load later");
            }
            CloseHandle(thread);
        } else {
            finished = TRUE;
            say("could not start the loading thread (error %lu)", GetLastError());
        }
    } else {
        finished = TRUE;
    }
    /* Still loading: the name must stay where the loader will read it. */
    if (finished) {
        VirtualFreeEx(process, remote, 0, MEM_RELEASE);
    }
    return ok;
}

int WINAPI wWinMain(HINSTANCE instance, HINSTANCE previous, LPWSTR command_line, int show) {
    static WCHAR library[MAX_PATH];
    STARTUPINFOW startup;
    PROCESS_INFORMATION program;
    DWORD exit_code = 1;

    (void)instance;
    (void)previous;
    (void)show;

    while (*command_line == ' ' || *command_line == '\t') {
        command_line++;
    }
    if (*command_line == 0) {
        say("usage: auditionm-start.exe program.exe [arguments]");
        return 2;
    }

    memset(&startup, 0, sizeof(startup));
    startup.cb = sizeof(startup);
    startup.dwFlags = STARTF_USESTDHANDLES;
    startup.hStdInput = GetStdHandle(STD_INPUT_HANDLE);
    startup.hStdOutput = GetStdHandle(STD_OUTPUT_HANDLE);
    startup.hStdError = GetStdHandle(STD_ERROR_HANDLE);
    if (!CreateProcessW(NULL, command_line, NULL, NULL, TRUE, 0, NULL, NULL, &startup, &program)) {
        say("could not start the program (error %lu)", GetLastError());
        return 3;
    }

    /* A full path can be given for tests; normally the library is found in the Windows system folder. */
    if (GetEnvironmentVariableW(L"AUDITIONM_SHIM_DLL", library, MAX_PATH) == 0) {
        lstrcpyW(library, L"auditionm.dll");
    }
    if (load_library_in(program.hProcess, library)) {
        say("shim loaded");
    } else {
        say("the shim could not be loaded; the program runs without it");
    }

    WaitForSingleObject(program.hProcess, INFINITE);
    GetExitCodeProcess(program.hProcess, &exit_code);
    CloseHandle(program.hThread);
    CloseHandle(program.hProcess);
    return (int)exit_code;
}
