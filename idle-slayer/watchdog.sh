#!/bin/zsh
# Keeps the Idle Slayer bot farming on the iPad overnight. Every 30 s:
#   - the bot's engine stopped (status.json stale)   -> reopen Idle Slayer Bot.app (a pause is kept)
#   - paused by hand (PAUSED)                         -> nothing at all
#   - WebDriverAgent unreachable                      -> ./isbctl wda start
#   - iPad locked                                     -> unlock it
#   - Idle Slayer not the app on screen               -> launch it
#   - in the castle rooms for 15 min, or stuck in another non-playing state for 5 min,
#     or the picture frozen for 2 min                 -> restart the game
# Gives up (exits 1) after 4 game restarts within 30 min, so someone can look.
# Log: watchdog.log
ROOT=${0:A:h}
cd $ROOT
WDA=http://127.0.0.1:8100
GAME=com.PabloLeban.IdleSlayer
APP="$HOME/Desktop/Idle Slayer Bot.app"
LOG=$ROOT/watchdog.log
log() { echo "$(date '+%m-%d %T') $*" >> $LOG; }

session() {   # a WDA session id (making one if there's none)
  local sid=$(curl -s -m 5 $WDA/status | python3 -c 'import json,sys
try: print(json.load(sys.stdin).get("sessionId") or "")
except Exception: print("")')
  if [[ -z $sid ]]; then
    sid=$(curl -s -m 10 -X POST -H 'Content-Type: application/json' \
      -d '{"capabilities":{"alwaysMatch":{"shouldWaitForQuiescence":false,"waitForIdleTimeout":0}}}' $WDA/session \
      | python3 -c 'import json,sys; print(json.load(sys.stdin)["value"]["sessionId"])' 2>/dev/null)
  fi
  echo $sid
}
restart_game() {
  local sid=$(session)
  [[ -z $sid ]] && { log "restart_game: no WDA session"; return 1; }
  log "restarting the game ($1)"
  curl -s -m 15 -X POST -H 'Content-Type: application/json' -d "{\"bundleId\":\"$GAME\"}" $WDA/session/$sid/wda/apps/terminate >/dev/null
  sleep 2
  curl -s -m 40 -X POST -H 'Content-Type: application/json' -d "{\"bundleId\":\"$GAME\"}" $WDA/session/$sid/wda/apps/launch >/dev/null
  restarts+=($(date +%s))
}

restarts=()
slow_since=0
state_since=$(date +%s); last_state=""
log "watchdog started"
while true; do
  now=$(date +%s)
  # the panel moved the bot to the Android emulator (no iPad plugged in): nothing to keep going here
  if [[ -f ANDROID_MODE ]]; then state_since=$now; sleep 30; continue; fi
  # WebDriverAgent
  if ! curl -s -m 20 $WDA/status >/dev/null && ! curl -s -m 20 $WDA/status >/dev/null; then
    # restart, not start: a wedged wda.sh still counts as "running" for `isbctl wda start`
    log "WebDriverAgent unreachable: restarting it"
    ./isbctl wda restart >> $LOG 2>&1
    sleep 60; continue
  fi
  # iPad locked?
  if curl -s -m 5 $WDA/wda/locked | grep -q '"value" : true'; then
    log "iPad locked: unlocking"
    curl -s -m 10 -X POST $WDA/wda/unlock >/dev/null
    sleep 5
  fi
  # the bot's engine
  ts=$(python3 -c 'import json; print(int(json.load(open("status.json"))["ts"]))' 2>/dev/null || echo 0)
  if (( now - ts > 30 )); then
    log "bot engine silent for $((now - ts)) s: reopening the app"
    osascript -e 'quit app "Idle Slayer Bot"' 2>/dev/null; sleep 2
    pkill -f "Idle Slayer Bot.app/Contents/MacOS/isb run"; sleep 1
    open "$APP"; sleep 20; continue
  fi
  # paused by hand: leave it alone (no restarts either)
  if [[ -f PAUSED ]]; then state_since=$now; sleep 30; continue; fi
  # the game in front?
  front=$(curl -s -m 5 $WDA/wda/activeAppInfo | python3 -c 'import json,sys
try: print(json.load(sys.stdin)["value"]["bundleId"])
except Exception: print("")')
  if [[ -n $front && $front != $GAME ]]; then
    log "front app is $front: launching the game"
    sid=$(session)
    [[ -n $sid ]] && curl -s -m 40 -X POST -H 'Content-Type: application/json' -d "{\"bundleId\":\"$GAME\"}" $WDA/session/$sid/wda/apps/launch >/dev/null
    sleep 10; continue
  fi
  # stuck?
  state=$(python3 -c 'import json; print(json.load(open("status.json"))["state"])' 2>/dev/null)
  [[ $state != $last_state ]] && { last_state=$state; state_since=$now; }
  stuck=$((now - state_since))
  case $state in
    playing|"playing (borrowing focus per tap)"|"Bonus Stage: playing") ;;
    "in the rooms"*) (( stuck > 900 )) && { restart_game "in the rooms for $stuck s"; state_since=$now; } ;;
    "iPad picture frozen") (( stuck > 120 )) && { restart_game "picture frozen $stuck s"; state_since=$now; } ;;
    *) (( stuck > 300 )) && { restart_game "stuck in \"$state\" for $stuck s"; state_since=$now; } ;;
  esac
  # WebDriverAgent gets slower over hours (taps landing 0.2-0.3 s later): when the learned tap
  # delay stays high for 5 minutes during plain farming, restart it and the bot (a fresh one is ~0.15 s)
  delay=$(python3 -c 'import json; print(int(json.load(open("status.json")).get("tapDelayMs", 0)))' 2>/dev/null || echo 0)
  if [[ $state == playing && $delay -gt 150 ]]; then
    (( slow_since == 0 )) && slow_since=$now
    if (( now - slow_since > 300 )); then
      log "taps landing ${delay} ms late for 5 min: restarting WebDriverAgent and the bot"
      ./isbctl wda stop >> $LOG 2>&1; sleep 3; ./isbctl wda start >> $LOG 2>&1; sleep 25
      osascript -e 'quit app "Idle Slayer Bot"' 2>/dev/null; sleep 2
      pkill -f "Idle Slayer Bot.app/Contents/MacOS/isb run"; sleep 1
      open "$APP"; slow_since=0; sleep 20; continue
    fi
  else slow_since=0; fi
  # too many restarts: stop and let someone look
  recent=0; for r in $restarts; do (( now - r < 1800 )) && ((recent++)); done
  if (( recent >= 4 )); then log "4 game restarts in 30 min: giving up"; echo "watchdog gave up: see watchdog.log"; exit 1; fi
  # hourly heartbeat
  (( now % 3600 < 30 )) && log "ok: state \"$state\""
  sleep 30
done
