#!/usr/bin/env bash
# Drives the Google TV app with remote-control key presses on an emulator and
# saves a screenshot after every step (run by .github/workflows/ui-test-tv.yml).
set -u
PKG=dk.livetvplayer.live_tv_player
OUT=shots
mkdir -p "$OUT"
n=0

shot() { n=$((n+1)); f=$(printf "%s/%s.png" "$OUT" "$1"); adb exec-out screencap -p > "$f"; echo "shot $f"; }
key()  { adb shell input keyevent "$1"; sleep "${2:-2}"; }
keys() { local k=$1 c=$2; for _ in $(seq "$c"); do adb shell input keyevent "$k"; sleep 0.9; done; sleep 1.5; }

adb wait-for-device
# let the freshly booted emulator settle (boot-time background work starves
# apps of CPU and causes false "isn't responding" dialogs)
until [ "$(adb shell getprop sys.boot_completed | tr -d '\r')" = "1" ]; do sleep 2; done
sleep 45
# Look like a 1080p Google TV: 1920x1080 at xhdpi (= 960x540 dp)
adb shell wm size 1920x1080
adb shell wm density 320
adb shell settings put global window_animation_scale 0
adb shell settings put global transition_animation_scale 0
adb shell settings put global animator_duration_scale 0
# no "Viewing full screen" tip over the screenshots
adb shell settings put secure immersive_mode_confirmations confirmed

adb install -r -g app.apk
adb logcat -c

# Each scenario starts from a fresh launch so one slow/missed key press on
# the (software-rendered) emulator cannot shift every later screenshot.
fresh() { adb shell am force-stop "$PKG"; sleep 1; adb shell am start -n "$PKG/.MainActivity" >/dev/null; sleep 14; }

# A: watching + info panel
fresh;                                  shot A1_watching
key KEYCODE_DPAD_CENTER 3;              shot A2_info_panel
key KEYCODE_DPAD_RIGHT 2;               shot A3_info_tile_right
key KEYCODE_DPAD_DOWN 4;                shot A4_zap_down
key KEYCODE_BACK 2;                     shot A5_info_closed

# B: guide navigation, favourite, preview, fullscreen
fresh
key KEYCODE_BACK 3;                     shot B1_guide
keys KEYCODE_DPAD_DOWN 4;               shot B2_guide_down4
keys KEYCODE_DPAD_RIGHT 3;              shot B3_guide_right3
keys KEYCODE_DPAD_LEFT 3;               shot B4_guide_left3
adb shell input keyevent --longpress KEYCODE_DPAD_CENTER; sleep 2; shot B5_guide_longpress_fav
key KEYCODE_DPAD_CENTER 5;              shot B6_guide_ok_preview
key KEYCODE_DPAD_CENTER 4;              shot B7_guide_ok_again_fullscreen

# C: sidebar + category
fresh
key KEYCODE_BACK 3; key KEYCODE_BACK 2; shot C1_sidebar
keys KEYCODE_DPAD_DOWN 3;               shot C2_sidebar_down3
key KEYCODE_DPAD_CENTER 3;              shot C3_guide_for_category
key KEYCODE_BACK 2;                     shot C4_sidebar_again
key KEYCODE_BACK 3;                     shot C5_back_to_watching

# D: settings via the sidebar rail
fresh
key KEYCODE_BACK 3; key KEYCODE_BACK 2
key KEYCODE_DPAD_LEFT 2;                shot D1_sidebar_rail
key KEYCODE_DPAD_CENTER 4;              shot D2_settings
keys KEYCODE_DPAD_DOWN 2;               shot D3_settings_down2
key KEYCODE_DPAD_CENTER 3;              shot D4_settings_open_item
key KEYCODE_BACK 2;                     shot D5_back
key KEYCODE_BACK 3;                     shot D6_back_to_tv

# E: leave with HOME and come back: the picture must keep moving
fresh
key KEYCODE_HOME 6
adb shell am start -n "$PKG/.MainActivity" >/dev/null; sleep 12
shot E1_resumed_a; sleep 3; shot E2_resumed_b

# H: zap and leave with HOME at once: nothing may start the stream again
# while the app is in the background (it used to retry and play hidden).
# Two zaps land on channel 3 (the demo's channel 2 test stream never loads
# on the emulator, so a spinner there would say nothing about the app).
# Only this run's log lines count, and only if the app process is the same
# before and after HOME: if Android closed the app ("isn't responding"),
# the result is "invalid" instead of a false ok/failed.
T0=$(adb shell date +%Y-%m-%dT%H:%M:%S | tr -d '\r')
fresh
PID1=$(adb shell pidof "$PKG" | tr -d '\r')
key KEYCODE_DPAD_DOWN 1
key KEYCODE_DPAD_DOWN 1
key KEYCODE_HOME 25
PID2=$(adb shell pidof "$PKG" | tr -d '\r')
adb root >/dev/null 2>&1 || true; sleep 3
adb shell cat "/data/data/$PKG/files/player-log.txt" > "$OUT/player_log_bg.txt" 2>/dev/null || true
since() { awk -v t="$T0" '$1 >= t' "$1"; }
after_bg() { awk '/app in background/{buf=""; f=1; next} f{buf=buf $0 "\n"} END{printf "%s", buf}'; }
BGN=$(since "$OUT/player_log_bg.txt" | grep -c "app in background" || true)
AFTER=$(since "$OUT/player_log_bg.txt" | after_bg | grep -E "open channel|retry|reopening" || true)
if [ -z "$PID1" ] || [ "$PID1" != "$PID2" ]; then
  echo "BACKGROUND_QUIET=invalid (app process ${PID1:-none} -> ${PID2:-none}: closed, e.g. after 'not responding')" | tee "$OUT/bg_check.txt"
elif [ "${BGN:-0}" -eq 0 ]; then
  echo "BACKGROUND_QUIET=invalid (no 'app in background' logged in this run)" | tee "$OUT/bg_check.txt"
elif [ -z "$AFTER" ]; then
  echo "BACKGROUND_QUIET=ok" | tee "$OUT/bg_check.txt"
else
  echo "BACKGROUND_QUIET=failed" | tee "$OUT/bg_check.txt"; echo "$AFTER" >> "$OUT/bg_check.txt"
fi
adb shell am start -n "$PKG/.MainActivity" >/dev/null; sleep 12
shot H1_back_after_zap_home; sleep 3; shot H2_back_after_zap_home_b
PID3=$(adb shell pidof "$PKG" | tr -d '\r')
adb shell cat "/data/data/$PKG/files/player-log.txt" > "$OUT/player_log_resume.txt" 2>/dev/null || true
if [ -z "$PID2" ] || [ "$PID2" != "$PID3" ]; then
  echo "RESUME_OPENS=invalid (app process ${PID2:-none} -> ${PID3:-none}: a new start, not a return)" | tee -a "$OUT/bg_check.txt"
elif since "$OUT/player_log_resume.txt" | after_bg | grep -A3 "back in front" | grep -q "open channel"; then
  echo "RESUME_OPENS=ok" | tee -a "$OUT/bg_check.txt"
else
  echo "RESUME_OPENS=failed" | tee -a "$OUT/bg_check.txt"
fi

# I: switch hardware decoding off in Video player settings, back to TV and
# zap: the setting applies to the next channel with a new player, and the
# picture must come back (a new player once stayed black, in 1.1.157).
T1=$(adb shell date +%Y-%m-%dT%H:%M:%S | tr -d '\r')
fresh
key KEYCODE_BACK 3; key KEYCODE_BACK 2
key KEYCODE_DPAD_LEFT 2; key KEYCODE_DPAD_CENTER 4     # settings
key KEYCODE_DPAD_DOWN 2; key KEYCODE_DPAD_CENTER 4     # Video player settings
shot I1_player_settings
key KEYCODE_DPAD_CENTER 3;              shot I2_hwdec_toggled
key KEYCODE_BACK 3; key KEYCODE_BACK 3; shot I3_back_from_settings
key KEYCODE_BACK 3;                     shot I4_watching
key KEYCODE_DPAD_DOWN 1; key KEYCODE_DPAD_DOWN 12
shot I5_after_zap; sleep 3; shot I6_after_zap_b
adb shell cat "/data/data/$PKG/files/player-log.txt" > "$OUT/player_log_hwdec.txt" 2>/dev/null || true
if awk -v t="$T1" '$1 >= t' "$OUT/player_log_hwdec.txt" | grep -q "player settings changed (hwdec=false)"; then
  echo "HWDEC_NEW_PLAYER=ok" | tee -a "$OUT/bg_check.txt"
else
  echo "HWDEC_NEW_PLAYER=failed" | tee -a "$OUT/bg_check.txt"
fi
# The emulator cannot show software-decoded video (mpv's GPU output gets
# EGL_BAD_ATTRIBUTE from the emulator's EGL), so switch it on again: the
# second new player must show the picture (hardware decoding works here).
key KEYCODE_BACK 3; key KEYCODE_BACK 2
key KEYCODE_DPAD_LEFT 2; key KEYCODE_DPAD_CENTER 4
key KEYCODE_DPAD_DOWN 2; key KEYCODE_DPAD_CENTER 4
key KEYCODE_DPAD_CENTER 3;              shot I7_hwdec_on_again
key KEYCODE_BACK 3; key KEYCODE_BACK 3; key KEYCODE_BACK 3
key KEYCODE_DPAD_DOWN 1; key KEYCODE_DPAD_DOWN 12
shot I8_after_zap_hw; sleep 3; shot I9_after_zap_hw_b
adb shell cat "/data/data/$PKG/files/player-log.txt" > "$OUT/player_log_hwdec.txt" 2>/dev/null || true
if awk -v t="$T1" '$1 >= t' "$OUT/player_log_hwdec.txt" | awk '/player settings changed \(hwdec=true\)/{f=1} f' | grep -q "Using hardware decoding"; then
  echo "HWDEC_BACK_ON_DECODING=ok" | tee -a "$OUT/bg_check.txt"
else
  echo "HWDEC_BACK_ON_DECODING=failed" | tee -a "$OUT/bg_check.txt"
fi

# G: Search from the sidebar: type in the Android text field, Enter
fresh
key KEYCODE_BACK 3; key KEYCODE_BACK 3          # guide, then sidebar
key KEYCODE_DPAD_UP 1; key KEYCODE_DPAD_UP 2   # All channels -> Favourites -> Search
shot G1_sidebar_search
key KEYCODE_DPAD_CENTER 4                       # opens the search page (mic focused)
shot G2_search_page
key KEYCODE_DPAD_CENTER 5                       # mic: in-app speech (emulator: permission prompt / no recognizer)
shot G2b_mic
key KEYCODE_BACK 2                              # dismiss a permission prompt if shown
shot G2c_after_mic
key KEYCODE_DPAD_RIGHT 1; key KEYCODE_DPAD_CENTER 4   # search field -> text dialog
shot G2d_search_field
adb shell input text "Sport"; sleep 2
shot G3_typed
key KEYCODE_ENTER 5
shot G4_results
# again: the search now shows under Recent searches
key KEYCODE_BACK 3; key KEYCODE_BACK 3; key KEYCODE_DPAD_UP 1; key KEYCODE_DPAD_UP 2
key KEYCODE_DPAD_CENTER 4
shot G5_recent

adb logcat -d > "$OUT/logcat_full.txt" || true
# Android's freeze ("not responding") reports with the blocking stack traces
adb root >/dev/null 2>&1 || true; sleep 3
for f in $(adb shell ls /data/anr 2>/dev/null | tr -d '\r'); do
  adb shell cat "/data/anr/$f" > "$OUT/anr_$f.txt" 2>/dev/null || true
done
grep -E "flutter|AndroidRuntime|FATAL|mpv|media_kit" "$OUT/logcat_full.txt" | tail -400 > "$OUT/logcat_app.txt" || true

# F: "Start on boot" – switch it on the way the app does (flag file +
# "display over other apps"), reboot, and check Live TV is in front.
UIDN=$(adb shell stat -c %u "/data/data/$PKG" | tr -d '\r')
adb shell "mkdir -p /data/data/$PKG/files && touch /data/data/$PKG/files/autostart_on_boot && chown $UIDN:$UIDN /data/data/$PKG/files/autostart_on_boot"
adb shell appops set "$PKG" SYSTEM_ALERT_WINDOW allow
adb shell am force-stop "$PKG"
adb reboot
sleep 20
adb wait-for-device
until [ "$(adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = "1" ]; do sleep 3; done
sleep 60
adb shell wm size 1920x1080; adb shell wm density 320
sleep 5
shot F1_after_reboot
if adb shell dumpsys activity activities | grep -E "mResumedActivity|topResumedActivity" | grep -q "$PKG"; then
  echo "BOOT_AUTOSTART=ok" | tee "$OUT/boot_autostart.txt"
else
  echo "BOOT_AUTOSTART=failed" | tee "$OUT/boot_autostart.txt"
  adb shell dumpsys activity activities | grep -E "ResumedActivity" >> "$OUT/boot_autostart.txt" || true
  adb logcat -d | grep -iE "BootReceiver|background activity|BAL|live_tv" | tail -50 >> "$OUT/boot_autostart.txt" || true
fi
echo "done: $n screenshots"
