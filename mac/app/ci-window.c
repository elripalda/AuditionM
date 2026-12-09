/*
 * A small Windows program that shows one window for a few seconds and then
 * ends. It stands in for Audition in the first-start test (ci-ui-test.sh
 * full), so that the hand-over from the splash to a real window can be
 * checked. Built during the test with the same compiler as the plugin bridge;
 * never part of the app.
 */
#include <windows.h>

static LRESULT CALLBACK window_proc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    switch (message) {
        case WM_TIMER:
            DestroyWindow(window);
            return 0;
        case WM_DESTROY:
            PostQuitMessage(0);
            return 0;
    }
    return DefWindowProcA(window, message, wparam, lparam);
}

int WINAPI WinMain(HINSTANCE instance, HINSTANCE previous, LPSTR command, int show) {
    WNDCLASSA class_info;
    HWND window;
    MSG message;

    (void)previous;
    (void)command;
    (void)show;

    ZeroMemory(&class_info, sizeof(class_info));
    class_info.lpfnWndProc = window_proc;
    class_info.hInstance = instance;
    class_info.lpszClassName = "AuditionStandIn";
    class_info.hbrBackground = (HBRUSH)(COLOR_BTNFACE + 1);
    class_info.hCursor = LoadCursor(NULL, IDC_ARROW);
    if (!RegisterClassA(&class_info)) {
        return 2;
    }
    window = CreateWindowA("AuditionStandIn", "Stand-in for Audition", WS_OVERLAPPEDWINDOW | WS_VISIBLE, 140, 120, 640,
                           420, NULL, NULL, instance, NULL);
    if (window == NULL) {
        return 3;
    }
    SetTimer(window, 1, 15000, NULL);
    while (GetMessageA(&message, NULL, 0, 0) > 0) {
        TranslateMessage(&message);
        DispatchMessageA(&message);
    }
    return 0;
}
