#!/bin/zsh
# Screenshots of the phone app with sample data, in a simulator that is
# never shown (no Simulator.app window): every screen, both appearances.
#
#   scripts/phone-shots.sh <built OmiRelay.app> <simulator udid> <folder>
#
# The app reads OMI_RELAY_* from its environment in debug builds only:
#   SAMPLE      recording | muted | copying | backlog | away | unpaired | updating | nopendant
#   SCREEN      main (default) | device | log
#   SCROLL      the Device section to start at: firmware, storage, controls, mac, permissions, diagnostics
#   SHOW        a question to open on Device: clear | update | install
#   FIRMWARE    offered | failed (default: up to date)
#   APPEARANCE  dark | light
#   MUTE_PROGRESS  draws the mute control stopped part-way, 0 to 1
set -eu
app=$1 udid=$2 out=$3
mkdir -p "$out"
bundle=com.mathetic.OmiRelay

xcrun simctl bootstatus "$udid" -b >/dev/null
xcrun simctl status_bar "$udid" override --time "9:41" --batteryState charged --batteryLevel 100 \
  --wifiBars 3 --cellularBars 4 >/dev/null
xcrun simctl install "$udid" "$app"

shot() {
  local name=$1; shift
  xcrun simctl terminate "$udid" $bundle >/dev/null 2>&1 || true
  env "${@/#/SIMCTL_CHILD_}" xcrun simctl launch "$udid" $bundle >/dev/null
  sleep ${WAIT:-3}
  xcrun simctl io "$udid" screenshot "$out/$name.png" >/dev/null 2>&1
  echo "$out/$name.png"
}

for look in dark light; do
  a=OMI_RELAY_APPEARANCE=$look
  shot main-recording-$look  $a OMI_RELAY_SAMPLE=recording
  shot main-muted-$look      $a OMI_RELAY_SAMPLE=muted
  shot main-copying-$look    $a OMI_RELAY_SAMPLE=copying
  shot main-away-$look       $a OMI_RELAY_SAMPLE=away
  shot main-unpaired-$look   $a OMI_RELAY_SAMPLE=unpaired
  shot main-updating-$look   $a OMI_RELAY_SAMPLE=updating
  shot main-nopendant-$look  $a OMI_RELAY_SAMPLE=nopendant
  shot device-top-$look          $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device
  shot device-storage-$look      $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=storage
  shot device-mac-$look          $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=mac
  shot device-diagnostics-$look  $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=diagnostics
  shot device-log-$look          $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=log
done
a=OMI_RELAY_APPEARANCE=dark
# The mute control at rest and stopped half-way through the change.
for p in 0 0.25 0.5 0.75 1; do shot mute-progress-$p $a OMI_RELAY_SAMPLE=recording OMI_RELAY_MUTE_PROGRESS=$p; done
shot device-offered-dark        $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=firmware OMI_RELAY_FIRMWARE=offered
shot device-updating-dark       $a OMI_RELAY_SAMPLE=updating OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=firmware
shot device-failed-dark         $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=firmware OMI_RELAY_FIRMWARE=failed
shot device-unpaired-dark       $a OMI_RELAY_SAMPLE=unpaired OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=mac
WAIT=4 shot ask-clear-dark      $a OMI_RELAY_SAMPLE=backlog OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=storage OMI_RELAY_SHOW=clear
WAIT=4 shot ask-update-dark     $a OMI_RELAY_SAMPLE=recording OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=firmware OMI_RELAY_FIRMWARE=offered OMI_RELAY_SHOW=update
WAIT=4 shot ask-install-loss-dark $a OMI_RELAY_SAMPLE=backlog OMI_RELAY_SCREEN=device OMI_RELAY_SCROLL=firmware OMI_RELAY_SHOW=install
xcrun simctl terminate "$udid" $bundle >/dev/null 2>&1 || true
