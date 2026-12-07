#!/bin/zsh
# The Idle Slayer bot on the Android emulator (AVD "slayer"); see STATUS.md, "Android emulator".
# Runs from slayer/android/ (its own isb.json, PAUSED, status.json, isb.log, maps), so it never
# touches the iPad bot's files. Builds to build/isb, never to the Desktop app.
#   ./android.sh emulator         start the emulator (if it isn't running) and wait for it to boot
#   ./android.sh run              build if needed and play (Idle Slayer must be the emulator's front app)
#   ./android.sh taps [n] [gapMs] [holdMs]   timed test taps at the middle of the sky
#   ./android.sh pause | resume | snap <file> | record <dir> [s] | capbench [s] | …   passed to isb
DIR=${0:A:h}
export ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT:-/opt/homebrew/share/android-commandlinetools}
export ISB_ROOT=$DIR/android ISB_ANDROID=${ISB_ANDROID:-emulator-5554}
ADB=$ANDROID_SDK_ROOT/platform-tools/adb
BIN=$DIR/build/isb
build() {
    if [[ ! -x $BIN || $DIR/isb.swift -nt $BIN ]]; then
        mkdir -p ${BIN:h}; echo "building $BIN…"; swiftc -O $DIR/isb.swift -o $BIN || exit 1
    fi
}
case $1 in
emulator)
    if ! $ADB devices | grep -q "^$ISB_ANDROID"; then
        ( cd ~ && nohup $ANDROID_SDK_ROOT/emulator/emulator -avd slayer -no-snapshot-save -no-boot-anim >/tmp/isb-emulator.log 2>&1 & )
    fi
    $ADB -s $ISB_ANDROID wait-for-device
    until [[ $($ADB -s $ISB_ANDROID shell getprop sys.boot_completed | tr -d '\r') == 1 ]]; do sleep 2; done
    $ADB -s $ISB_ANDROID shell svc power stayon true
    echo "emulator up ($ISB_ANDROID)" ;;
build) build ;;
run) build; exec $BIN run ;;
taps) build; exec $BIN androidtaps ${2:-20} ${3:-200} ${4:-40} 0.42 0.30 ;;
*) build; exec $BIN "$@" ;;
esac
