#!/bin/sh
# Runs one integration test file on the emulator. Installing the app
# sometimes hangs (seen on API 24), so each attempt gets 5 minutes, and the
# app is uninstalled before the second.
adb="adb -s emulator-5554"

# The package verifier can hold up adb installs on older images
$adb shell settings put global package_verifier_enable 0
$adb shell settings put global verifier_verify_adb_installs 0
for i in $(seq 60); do
  $adb shell pm path android >/dev/null 2>&1 && break
  sleep 1
done

for attempt in 1 2; do
  if [ "$attempt" -gt 1 ]; then
    $adb uninstall com.example.flutter_pcm_example || true
  fi
  $adb logcat -c
  timeout 300 flutter test -r expanded "$1" -d emulator-5554 && exit 0
  echo "Attempt $attempt at $1 failed. Package manager log:"
  $adb logcat -d | grep -iE 'PackageManager|installd|verif|dex2oat' | tail -40
done
exit 1
