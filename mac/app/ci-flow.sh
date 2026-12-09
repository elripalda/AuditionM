#!/bin/bash
# Stand-in for launcher.sh in the native part's own test (ci-ui-test.sh flow).
#
# It loads the real launcher's functions and calls them the way the launcher
# does, so real windows answer real requests, on the bash that ships with
# macOS. Nothing here starts Wine or touches an Audition install.
REAL="${FLOW_REAL_LAUNCHER:?}"
OUT="${FLOW_OUT:?}"

note() {
    printf '%s\n' "$*" >>"$OUT/flow.log"
}

# A picture of the whole screen, now or a little later without holding things up.
shot() {
    sleep "${2:-1.5}"
    /usr/sbin/screencapture -x -t jpg "$OUT/flow-$1.jpg" 2>/dev/null || true
}
shot_later() {
    (
        sleep "$2"
        /usr/sbin/screencapture -x -t jpg "$OUT/flow-$1.jpg" 2>/dev/null
    ) &
}

case "${1:-}" in
    --check-package) exec /bin/bash "$REAL" --check-package "${2:-}" ;;
    --after-exit)
        note "after-exit: ${2:-}"
        exit 0
        ;;
esac

AUDITIONM_SOURCE_ONLY=1 . "$REAL"
mkdir -p "$LOG_DIR" "$DATA_DIR"

note "ui_active: $(ui_active && echo yes || echo no)"

# 1. First run: the form. The native part picks the test package after three
#    seconds and presses Start after six.
shot_later 01-form-empty 1.5
shot_later 02-form-file 4.8
picked="$(choose_package)"
note "choose_package: [$picked]"

# 2. The three steps.
ui_send phase prepare
shot 03-step-prepare 2
ui_send phase install
shot 04-step-install 1.5
ui_send phase plugins
progress_start "Looking at 40 audio plugins on this Mac.

This happens once per plugin."
for n in 4 11 19 28 40; do
    progress_update "$n" 40
    sleep 0.5
done
shot 05-step-plugins 0.5
progress_stop

# 3. A package that turned out wrong brings the form back with the reason.
ui_send setup-error "That package is not Audition 1.5. AuditionM only runs version 1.5."
shot 06-form-error 1.5

# 4. Something slow with no splash up: the small working panel.
progress_start "Installing Rosetta from Apple..."
shot 07-working 1.5
progress_stop

# 5. Microphone (this test does not ask macOS for it) and input device.
note "mic: [$(ui_request mic)]"

# 6. The splash, with plugins being looked at behind it.
ui_send splash
shot 08-splash 1.5
progress_start "Looking at 12 audio plugins on this Mac."
progress_update 5 12
shot 09-splash-plugins 1.2
progress_stop

# 7. A question and a notice. The test answers each with its main button.
shot_later 10-ask 1.2
note "ask: [$(ask "Audition closed unexpectedly.

Save a problem report to your Desktop? It gathers the log files and opens a short summary, so the cause can be found." "Save Report" "Not Now")]"
shot_later 11-alert 1.2
alert "This Mac has no audio input right now: no interface or microphone is connected.

Playback and editing will work. Recording will not."
note "alert: returned"

# 8. The maker chooser (the test backs out of it) and the maintenance list.
printf 'aufx\tdely\tappl\tApple: AUDelay\naufx\tlpas\tappl\tApple: AULowpass\naufx\tcmp1\tnrth\tNorthfield Audio: Compressor\n' >"$DATA_DIR/test-list.txt"
shot_later 12-makers 1.2
if choose_makers "$DATA_DIR/test-list.txt"; then
    note "makers: chosen"
else
    note "makers: cancelled"
fi
shot_later 13-maintenance 1.2
maintenance_menu
note "maintenance: returned"

# 9. Audition "starts": the splash stays until this script ends.
ui_send launching
shot 14-launching 1.5
note "done"
exit 7
