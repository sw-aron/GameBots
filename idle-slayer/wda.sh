#!/bin/zsh
# Starts WebDriverAgent on the iPad so the bot can play there (see "iPad" in README).
# Leave it running. It forwards WDA's API (8100) and its MJPEG stream (9100) over USB
# and restarts the test run that hosts WDA whenever it ends on its own.
#   ./wda.sh          over USB (needs `brew install libimobiledevice` for iproxy)
#   ./wda.sh build    re-sign and rebuild first: needed every 7 days with a Personal Team
#
# The same WebDriverAgent serves the Prison Empire bot; only one game plays on the iPad at a time.
set -e
ROOT=${0:A:h}
WDA_DIR=${WDA_DIR:-~/Documents/GitHub/WebDriverAgent}
# This iPad and Apple team: WDA_DEVICE, WDA_TEAM and WDA_BUNDLE_ID, from wda.env (not in git; see wda.env.example)
[[ -f $ROOT/wda.env ]] && source $ROOT/wda.env
DEVICE=${WDA_DEVICE:?set WDA_DEVICE in wda.env}
TEAM=${WDA_TEAM:-}
cd $WDA_DIR

if [[ $1 == build ]]; then
  : ${WDA_TEAM:?set WDA_TEAM in wda.env} ${WDA_BUNDLE_ID:?set WDA_BUNDLE_ID in wda.env}
  xcodebuild build-for-testing -project WebDriverAgent.xcodeproj -scheme WebDriverAgentRunner \
    -destination "id=$DEVICE" -derivedDataPath build -allowProvisioningUpdates -quiet \
    DEVELOPMENT_TEAM=$TEAM CODE_SIGN_STYLE=Automatic PRODUCT_BUNDLE_IDENTIFIER=$WDA_BUNDLE_ID
fi

pkill -x iproxy 2>/dev/null || true
iproxy 8100:8100 9100:9100 -u $DEVICE >/dev/null 2>&1 &
trap "kill $! 2>/dev/null" EXIT

while true; do
  xcodebuild test-without-building -xctestrun build/Build/Products/WebDriverAgentRunner_iphoneos*.xctestrun \
    -destination "id=$DEVICE" 2>&1 | grep --line-buffered -E "ServerURLHere|not trusted|Unlock|expired|error" | while read -r line; do
    if [[ $line == *ServerURLHere* ]]; then
      echo "$(date +%T) WebDriverAgent is up (http://127.0.0.1:8100, stream on 9100)"
    else
      echo "$line"
    fi
  done
  echo "$(date +%T) WebDriverAgent stopped; restarting in 5s (ctrl-C to quit)"
  sleep 5
done
