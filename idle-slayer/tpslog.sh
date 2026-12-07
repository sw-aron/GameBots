#!/bin/zsh
# tpslog.sh — every 10 s: time, presses/s, burst size, last call length, gap/hold ms, iPad thermal state, charging state, battery %, bot state  -> tps.csv
cd ${0:A:h}
prev=$(python3 -c 'import json;print(json.load(open("status.json")).get("presses",0))')
while true; do
  sleep 10
  line=$(python3 - "$prev" <<'PY'
import json,sys,time,urllib.request
d=json.load(open("status.json")); c=json.load(open("isb.json"))
th=ch=bl="?"
try:
    W="http://127.0.0.1:8100"; sid=json.load(urllib.request.urlopen(W+"/status",timeout=3)).get("sessionId")
    th=json.load(urllib.request.urlopen(f"{W}/session/{sid}/wda/device/info",timeout=3))["value"]["thermalState"]
    b=json.load(urllib.request.urlopen(f"{W}/session/{sid}/wda/batteryInfo",timeout=3))["value"]; ch=b["state"]; bl=round(b["level"]*100)
except Exception: pass
p=d.get("presses",0); prev=int(sys.argv[1]); dp=p-prev if p>=prev else p
print(f'{time.strftime("%H:%M:%S")},{dp/10:.1f},{d.get("burstN")},{d.get("burstSec")},{c.get("spamGapMs")},{c.get("spamHoldMs")},{th},{ch},{bl},{d["state"]}|{p}')
PY
)
  echo "${line%%|*}" >> tps.csv
  prev=${line##*|}
done
