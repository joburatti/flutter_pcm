#!/bin/sh
# Runs one integration test file on the emulator (emulator-5554, or
# $ANDROID_SERIAL). Installing the app sometimes hangs (seen on API 24), so
# each attempt gets 5 minutes. The hung install leaves the package manager
# stuck (even uninstalling fails), so the emulator reboots before the second.
#
# The test asks the host for what the app can't do itself: it logs
# "<id> <command>" with the tag flutter_pcm_host, and waits for a broadcast
# with the same id. Running the commands needs adb as root, so the emulator
# must use a google_apis image (not google_apis_playstore).
device=${ANDROID_SERIAL:-emulator-5554}
adb="adb -s $device"
package=io.github.joburatti.flutter_pcm_example

# Waits for boot, with adbd running as root
prepare_device() {
  $adb wait-for-device
  for i in $(seq 300); do
    [ "$($adb shell getprop sys.boot_completed 2>/dev/null | tr -d '\r')" = 1 ] && break
    sleep 1
  done
  $adb root
  for i in $(seq 30); do
    [ "$($adb shell id -u 2>/dev/null | tr -d '\r')" = 0 ] && break
    sleep 1
  done
  if [ "$($adb shell id -u | tr -d '\r')" != 0 ]; then
    echo "adb can't run as root on $device"
    exit 1
  fi

  # The package verifier can hold up adb installs on older images
  $adb shell settings put global package_verifier_enable 0
  $adb shell settings put global verifier_verify_adb_installs 0
  for i in $(seq 60); do
    $adb shell pm path android >/dev/null 2>&1 && break
    sleep 1
  done
}

# Runs the requests read from stdin. adb shell gets no stdin, or it would
# read the requests.
run_host_requests() {
  while read -r id command; do
    case "$command" in
      # Waits until init has restarted it
      kill-audioserver)
        $adb shell 'old=$(pidof audioserver); kill $old
          for i in $(seq 100); do
            new=$(pidof audioserver)
            [ -n "$new" ] && [ "$new" != "$old" ] && exit 0
            sleep 0.1
          done
          exit 1' </dev/null ;;
      # What the system sends when headphones are unplugged
      becoming-noisy)
        $adb shell am broadcast -a android.media.AUDIO_BECOMING_NOISY </dev/null ;;
      # Also the "beginning of" lines logcat prints
      *) continue ;;
    esac
    echo "Ran host request $id: $command (exit status $?)"
    $adb shell am broadcast -a $package.HOST_DONE -p $package --ei id "$id" \
      </dev/null >/dev/null
  done
}

# Clears the log first, so that requests from an earlier run aren't repeated
start_host() {
  $adb logcat -c
  $adb logcat -v raw -s flutter_pcm_host:I >"$fifo" &
  logcat_pid=$!
  run_host_requests <"$fifo" &
  host_pid=$!
}

stop_host() {
  kill $logcat_pid $host_pid 2>/dev/null
}

boot_id() {
  $adb shell cat /proc/sys/kernel/random/boot_id 2>/dev/null | tr -d '\r'
}

fifo=$(mktemp -u)
mkfifo "$fifo"
trap 'stop_host; rm -f "$fifo"' EXIT

prepare_device
for attempt in 1 2; do
  if [ "$attempt" -gt 1 ]; then
    stop_host
    echo "Rebooting $device"
    # wait-for-device can return before the device goes down
    old_boot=$(boot_id)
    $adb reboot
    for i in $(seq 120); do
      new_boot=$(boot_id)
      [ -n "$new_boot" ] && [ "$new_boot" != "$old_boot" ] && break
      sleep 1
    done
    prepare_device
  fi
  start_host
  timeout 300 flutter test -r expanded "$1" -d "$device" && exit 0
  echo "Attempt $attempt at $1 failed. Package manager log:"
  $adb logcat -d | grep -iE 'PackageManager|installd|verif|dex2oat' | tail -40
done
exit 1
