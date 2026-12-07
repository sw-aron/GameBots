> **Android emulator (2026-11-24, branch `slayer-android`):** an Android mode next to the iPad and
> iPhone Mirroring ones, to get past WebDriverAgent's tap limits. Playing the game since 07:45 (the
> user signed in and installed it; the cloud save carried over). Config: `slayer/android/isb.json`.
>
> - **Taps: the emulator console** (`localhost:5554`, `event send` multi-touch, `AndroidTouch`), one
>   socket, 5-10 ms a press. **Every press registers, 15 ms included**; feet leave the floor ~0.13 s
>   after the send. Jump height by hold (filmed, plume tracked): 15-30 ms 0.20-0.22 of the height,
>   50 ms 0.26, 70-90 ms 0.31, 120 ms 0.34, **160 ms+ the full 0.42**, peak ~0.6 s after the send.
>   These are the Android `jumps` in `Config`.
> - **Spam rate (filmed, 20 s per step, giants add noise):**
>
>   | spamGapMs | taps/s | jumps/s | arrows/s | volleys/s | ground per landing |
>   |---|---|---|---|---|---|
>   | 250 | 3.5 | 0.90 | 12.7 | 1.7 | 551 ms |
>   | 170 | 4.9 | 1.15 | 7.3 | 1.75 | 375 ms |
>   | 80 | 9.4 | 0.80 | 7.7 | 1.75 | 504 ms |
>   | 55 | 10.7 | 1.25 | 10.4 | 2.65 | 250 ms |
>   | **35** | **23.6** | 1.40 | **21.4** | **3.9** | 112 ms |
>   | 15 | 18.8 | 1.60 | 15.9 | 3.45 | 99 ms |
>
>   The bow has a ~0.25 s cooldown and jumps are capped by airtime, so it levels off; at 15 ms fewer
>   taps go out than at 35. **Settled on 30 ms.** (Arrows counted as arrowheads crossing x=600.)
> - **Frames: ScreenCaptureKit on the emulator's window**, any size or place (tested 434x330 to
>   1064x768 and moved, while playing): the capture holds the window plus its side toolbar scaled in,
>   so the display is found from the title bar (dark grey rows), the black band below, and the height.
>   Retina below 1100 pt wide. The titled window is picked (a 500x500 helper window used to win at
>   small sizes). A hung capture times out after 2 s. Not when minimised or on another Space.
>   Don't run a second capture (`snap`, `record`) while the bot plays: it can stall both. Instead
>   `touch android/SNAP` (the bot saves its frame to `android/snap.png`) or film with
>   `adb shell screenrecord`.
> - **Layout:** the game is the iPad's, except the bottom UI (sprint button, bag, the whole shop panel)
>   sits **0.029 of the height lower** (`BOTTOM_DY`: no home-indicator strip). Shop tabs on the emulator:
>   Equipment 0.636-0.692, Upgrades 0.697-0.749, gem shop 0.814-0.866 and ⋮ 0.873-0.925 (never
>   pressed), X 0.931-0.985.
> - **Checked live:** spam, sprint, popups (incl. closing "Second Wind" video offers), Chest Hunt,
>   **shop rounds** (filmed: Equipment's bottom item when green, Upgrades "Buy all available", panel
>   closed; only in a normal run, never in a Bonus Stage), **giant priority** (main's health-bar
>   finder works on emulator frames; holds end when the giant is gone).
> - **Boxes:** the bow's purple arrow streaks passed the purple-box colour test and coin edges the
>   box orange, so it jumped at nothing every 1-2 s. On Android boxes are now found directly as
>   solid 34-80 px squares (`findBoxes`, `isb boxes <frames>`): the real box in every frame, nothing
>   else. The Vertical Magnets park a box right over the slayer (~0.18 of the height up), where the
>   chase code never looked (one hovered 8 s behind a giant): a box overhead now gets a max jump,
>   ahead of the giant hold. **Hit rate after that fix: 4 of 4 boxes in a 3-minute film** (each burst at
>   the slayer 1.3-2.5 s after it appeared, "You've found … coins"); before it, boxes hovered 3-8 s.
> - **Bonus Stage (`BonusPlayer`, Android only):** reactive, for the emulator's steady ~0.13 s touch
>   delay. Each frame: the ground ahead (the iPad-era `groundMap`, plus floor bumps under 22 px and
>   spikes under 20 px wide ignored), the scroll speed (matching the ground against ~0.1 s back,
>   running median; ~550 px/s), and when walking on would meet a pit or a 22+ px wall within the touch
>   delay plus a frame, the shortest hold whose filmed curve lands with a body width of room. No spam
>   in the stage. Offline: `isb bonusplay <dir>` replays a recording with a virtual slayer counting
>   falls; on the user's recorded stage (shots/user-bonus1, first 60 s) 1 fall and 1 wall, both
>   where the recording itself jumps (the user's own fall, the "Section Completed!" pillars).
>   `isb bonusframe <png> <speed>` shows one frame's ground and every hold's outcome. Every live stage
>   (start slider swiped in the last 20 s; the Chest Hunt's intro also reads as one) is filmed to
>   `android/shots/bonus-*.mp4`. A stage needs 5 frames in a row. Not yet seen live.
> - **Boxes, hit from below (2026-11-24 10:20):** the old timing treated a box as moving with the
>   ground, but the magnets pull boxes in far faster (one jump went off 524 px early), and a box parked
>   out of reach got a max jump every second. Now each box is tracked frame to frame for its own
>   velocity; the max jump goes when the head (0.13 of the height over the feet), rising, will meet the
>   box's bottom edge just as it is over the slayer; boxes too high are left until the magnet lowers
>   them. Each jump is judged 0.5 s after the crossing ("box hit" / "box MISSED" in the log).
> - **Resizing:** the capture waits until the window's size holds for 0.8 s, and the title bar is a
>   fixed 26.5 pt (a popup dims the game's top rows to the title bar's grey, which once put the
>   display 46 px low and sent taps beside buttons).
> - **Panel app:** a device menu (Auto / iPad / Android). Auto plays on the iPad when one is on USB
>   (`ioreg`), else on Android, re-checked every 5 s (a change must hold for two checks). With no
>   emulator running it shows "no iPad plugged in" and an Open emulator button (boots the AVD, opens
>   the game, starts the bot); the button closes it again. On Android the panel writes
>   `slayer/ANDROID_MODE` and `watchdog.sh` stands down while it's there. `ISB_DEVICE=ipad|android`
>   forces a device. Tested from a scratch build: Android picked, bot started in `slayer/android`;
>   it then needs Screen Recording granted to the app. Not yet installed to the Desktop.
> - **Wider screen (tested 2026-11-24, `adb shell wm size 1180x560`, then reset):** the game scales with
>   the screen's height (the slayer is 0.14 of it either way), so a 2.1:1 screen shows ~46% more track
>   ahead. Not adopted yet: the layout (slayer, tap point, sprint button, shop tabs and buy buttons,
>   popups) is in fractions of the 1180x820 width and would have to be re-measured or made
>   height-based, and a wider AVD (not `wm size`, which costs resolution) needs an emulator restart.
>   Biggest gain would be the Bonus Stage player's look-ahead.
> - **Wide screen adopted (1720x820 AVD, backup of the old config in `config.ini.bak-1180x820`):** the
>   game puts its buttons and the shop panel at the same fractions of the width (only their size
>   follows the height), so the iPad layout fractions still land; the Chest Hunt board changes to
>   12+12+6, so chests are now found on the board by colour (`isb chests <png>`). Boxes are seen from
>   the right edge.
> - **Boxes wait to park:** the magnet parks every box over the slayer (x ~190, bottom 0.23-0.44) and
>   holds it a moment; the bot holds the spam while one flies in and jumps when it has parked (in-flight
>   timing missed about a third). A high parked box still often needs two jumps (open).
> - **Heat:** a screenshot per frame cost macOS's tccd/syspolicyd/trustd/replayd ~0.6 of a core plus
>   WindowServer; the capture is now one ScreenCaptureKit stream at 15 frames/s (30 in a Bonus
>   Stage). Bot + WindowServer went from ~1.2 cores to ~0.45.
> - **First live Bonus Stage (10:47, film `android/shots/bonus-1124-104750.mp4`):** section 1 completed
>   (49/50 orbs) with the reactive player, mostly 30 ms hops and three max jumps. Section 2 ended at the
>   foot of a staircase: the slayer stood against the wall until the timer ran out, because a stopped
>   screen read as "run not started". The stage's end reward is a Chest Hunt.
> - **Bonus Stage hand-off (`"bonusHandoff": true`):** at a stage's start screen the bot presses Home
>   (the game pauses) and logs "HANDING IT TO YOU"; when the user opens the game again it records the
>   screen (`shots/user-bonus-<time>-N.mp4`, 170 s pieces) and every touch (`.events`, `getevent -lt`,
>   the device uptime on the first line to line them up with the film) and keeps off until the normal
>   run is back for 3 s. Stages are fixed, so the user's completed runs are what a replay script
>   learns from; the reactive player stays for sections not learned yet.
> - **Bonus Stage from a map (11:00-11:55):** stages are fixed, so the bot learns their layout.
>   `isb bonusmap` stitches a stage film into a map (scroll by matching the textured terrain band
>   frame to frame; per 4-px world column a cell string: `#` rock/grass/stone, `~` water, `o` orb,
>   `x` slime, `.` open; the top 12% is the HUD and left open), plus a quarter-size picture.
>   `isb bonusplan` plans a stretch on it: the slayer runs at the section's speed, a press makes the
>   filmed jump of that hold, it falls at 4000 px/s² past a curve's peak, ceilings stop the rise,
>   walls the run, pits/water lose it; every grounded moment is a node (walk on, or press a hold) and
>   the plan keeps the most orbs with the fewest jumps (section 1: 39-44 jumps, < 1 s). Live
>   (`MapReplay`): the plan is cached next to the map (`maps/bonus.plan.json`, built at launch), the
>   slayer is placed on the map by matching each frame's terrain pixels against the picture (from the
>   map's start, then near the last place; section 1 repeats one pattern three times), and each press
>   goes out as the slayer (screen x 172) reaches its spot; past the map's end the reactive player
>   takes over. After each stage its film is mapped and merged into `maps/bonus` (`isb bonusmerge`:
>   aligned on a 1500-column terrain window, columns beyond either end and `?` gaps taken from the
>   new map; log `maps/learn.log`). `isb replaytest` runs the placement and presses over a film:
>   on the bot's 10:47 stage it tracked section 1 at match error 23-57 with every press in order.
>   The first map is from the user's 11:22 run (section 1 complete, most of section 2). Hand-off
>   (`bonusHandoff`) is off again: mouse jumps were too hard to time.
> - **Open:** the Bonus Stage live; box hit rate; jump curves inside the Bonus Stage may differ from
>   the run's.

> **2026-11-22, branch `slayer-simplify`:** the bot was cut down to spam taps, skip purple boxes, bump
> regular boxes, monsters before coins, sprint, and an optional bottom-item auto-buy (see README.md).
> The predictive planner, A/B test, miss counter, self-tuning tap delay and Bonus Stage player
> described below are gone from that branch.
>
> **Spam-only (same day):** `spamOnly` (on) drops every planned jump and hold; only purple boxes and
> sprint still matter. On the iPad it sends **one tap per WebDriverAgent call**, the next as soon as
> the last returns (~0.35 s, ~2.5 taps/s): several presses in one gesture still merge into one touch
> (a 60-tap burst gave one jump per 3.3 s). WDA can also get stuck very slow (a 3 s gesture took
> 17-53 s); `./isbctl wda restart` fixed it, and a failed burst now drops the stale session.
>
> Filmed with the bot paused: a lone tap jumps but shoots nothing; taps in the air give extra hops
> and an arrow volley about every 0.7 s (every other tap at WDA's ~0.34 s per call). One gesture with
> presses 150 or 300 ms apart still counts once, so ~3 taps/s is the iPad's ceiling through WDA.
> **Correction:** presses inside one gesture DO fire the bow in the air (seen live); they just never
> start a new jump after landing. So spam goes in bursts of about one airtime (`spamBurstSec`, 0.85 s;
> presses fitted to the measured per-press time, ~55 ms when WDA is fast, ~250 ms in its slow spells),
> each new gesture being the next takeoff. Ground time is down to ~0-0.5 s per jump. (The ceiling and
> slow-spell readings above were partly taken during a Chest Hunt with the bot paused: don't trust them.)
>
> **Slow mode, 2026-11-22 21:52:** after ~90 s at ~14 taps/s (50 ms presses), one call took 5 s and
> from then on a single tap takes ~0.57 s (fast: ~0.34 s), so taps fell to ~2/s. Not cleared by 45 s
> idle, a WDA restart, the stream at 15/30 fps, or relaunching the game (with the game closed a tap
> took 0.42 s). It did clear by itself once (~21:46). `./tpslog.sh` logs taps/s, call length, thermal
> and charging state every 10 s to `tps.csv` to catch what changes when it does. Stream left at 30 fps.
>
> **Filmed taps, not sent taps (22:08-22:14):** the press counter overstates what lands. Each NEW
> gesture is one takeoff (airtime ~0.65 s); presses inside it only fire the bow while airborne (about
> one volley per press ~0.25 s apart); presses after landing do nothing. Slow spells start at game
> events (Bonus Stage start 21:52:03, popup close 22:04:39, Chest Hunt 22:09:07, also 21:30, 21:42).
> In slow mode (single tap 0.57 s): single taps every 0.7 s = ~1.3 jumps/s but no arrows; 2 presses
> 250 ms apart = ~1 jump/s with one volley each (current). Fast mode allows ~4 presses per 0.6 s call.
> New knobs: `spamMinPresses` (2), `spamMinCycleSec` (0.7), `spamBurstSec` (0.35); sprint is pressed
> only when charged.
>
> **Tap methods (22:20, bot paused, normal run, not sprinting):** 1 finger x5 presses, 5 separate
> fingers x1 press (120 ms apart) and XCTest's tapWithNumberOfTaps:5 all gave ONE small jump and ONE
> volley; `/wda/touch/perform` isn't in this WDA build. So the game, not WDA, ignores extra air taps
> outside sprint. Several volleys per jump were only seen while sprinting (purple aura). Asked the user
> whether hand-tapping gets several shots per jump without sprint.
> 22:24:52 the watchdog's "taps landing late" rule restarted WDA + bot and slow mode cleared (5
> presses per 0.63 s call right after).
>
> **Hand tapping vs the bot (22:36-22:46, filmed):** the user tapped by hand ~4-5 taps/s (~0.22 s
> apart): every tap gave a hop or an arrow volley, the slayer barely touched the ground. The game rule,
> filmed: a tap on the ground = jump; a tap in the air = one volley; inside ONE WDA gesture, presses in
> the air fire volleys but presses after landing do nothing (the next gesture takes off).
> In WDA's fast mode (one tap 0.34 s) an 8-press 200 ms gesture gave jump + 2 volleys, then nothing
> after landing. In slow mode (one tap 0.57 s) the same gesture started 2.2 s late and counted once.
> So the bot now sends, on a fast link, 3 presses 200 ms apart (takeoff + 2 volleys, about one
> airtime) back to back; on a slow link, one press per call (~1.6 actions/s). Mode is read from each
> call's length. After 45 s slow it restarts WDA (at most every 3 min): first try gave fast for ~4 s.
> Slow mode is the main limit now (fast ~4 actions/s vs slow ~1.6).
> Sprint off for 10 min (22:55-23:05) did not stop slow spells (they still followed Chest Hunts), so
> sprint is back on. Auto WDA restarts gave fast mode 6-9 s later each time; now after 20 s slow.
> Presses/s sent, averaged: 45 s restart 3.6 (sprint off 3.1); 20 s restart 4.4. A burst that starts
> with the sprint press takes ~1.7 s even on a fast link, so it no longer counts toward slow/fast.
> Excluding sprint bursts alone gave 3.8/s: the slow flags were then 3-press calls of ~1.25 s that are
> followed by fast single presses, so the cut for n presses is now 0.39 + span + 0.25 n s.
> Filmed (fast link, 23:40): 3 presses x200 ms = 1 jump/s + 2 volleys each, ~0.25 s on the ground per
> cycle; 4 presses x170 ms = long airborne stretches with re-hops near the floor, one landing in 2.7 s,
> 6 volleys in 80 frames vs 4 (+50%). Kept 4 x170 ms.
> 5 presses x150 ms (23:58): shorter landings but one volley per jump (4 per 80 frames): 150 ms seems
> under the bow's cooldown. Back to 4 x170 ms. 23:41-23:57 averaged 6.1 presses/s sent with no slow
> fallback; iPad thermal state went from 2 to 0 around 23:57 (7.7 presses/s sent).
> 00:14-00:18, ~5.3 s films (every 2nd frame): 4 presses x170 ms ~10 volleys, 3 landings; x200 ms
> ~11 volleys, 2 landings; x200 ms with 80 ms holds ~7 volleys (one per jump): worse. Kept 4 x200 ms,
> 40 ms holds. Volleys come ~0.5 s apart whatever the spacing, so only every 2nd-3rd press fires
> (in the hand-tapping film volleys looked ~0.22-0.25 s apart: not matched yet).
> 00:18-00:23 slow mode went unnoticed: 4-press calls took ~1.42 s, under the loosened cut (1.99 s),
> so no single-press fallback and no WDA restart (~2.9 presses/s sent, bunched). The cut is back to
> 0.39 + span + 0.1 n (4 presses: 1.39 s); a borderline burst drops to single presses and the next
> single press decides. Right after: slow flagged, WDA restarted 20 s later, fast 9 s after that.
> 00:25-00:39: 7.2 presses/s sent, fast throughout. 00:42 `spamJitterPx` 60 (each burst press
> alternates 60 pt left/right): ~14 volleys per 80-frame film vs ~11, but 4 landings vs 2 and calls
> ~1.1 s vs ~0.55 s (the moves cost WDA time). On trial; compare presses/s.
> Verdict (00:58, paired films right after a WDA restart): jitter 60 ~12 volleys / 3 landings vs
> jitter 0 ~10 / 2: within noise, while sent presses halved (3.4/s vs 7.2/s). `spamJitterPx` back to
> 0 (the knob stays). Current best: 4 presses x200 ms, 40 ms holds, ~2 volleys/s plus jumps.
> 01:00-01:25: 5.3 presses/s sent, single-press slow mode in 48 of 129 samples. Some WDA restarts
> don't clear slow mode (01:07:57, 01:17:13, 01:19:13), and the 2 min cooldown left it slow for
> minutes. Retry is now every 45 s while it stays slow.
> 2026-11-23 ~21:48 the Mac restarted: the bot app and wda.sh came back, the watchdog and tpslog did
> not. WDA launches hung until the iPad screen was woken (22:05). Then the bot read a stream minutes
> old (a past Chest Hunt) because it asked WDA for 60 fps and can't keep up: frames queue in the
> socket. It now asks for 30 fps (`mjpegServerFramerate` in isb.swift).
>
> **2026-11-24: Auto-upgrade and Giant priority.** Panel toggles Auto-buy (`buyEquipment`),
> Auto-upgrade (`buyUpgrades`, skips `upgradeSkip`: "vertical magnet") and Giant priority
> (`giantPriority`). Upgrade names come from Vision OCR on a WDA screenshot; checked offline on
> shots/events/1123-190543-shop-panel.png (magnet row read and skipped). Not yet run live in the shop,
> and giant detection is untested: no giant has been on screen yet (watch for `giant?` in isb.log).
>
> **Giant detection (2026-11-24 night).** Tall sprites by size were mostly scenery (Valley of Thanks
> tree trunks); adding "moves at >= 85 % of floor speed" and ">= 80 px wide" still left 8 of 11
> accepted sightings false (stumps, coin formations) and rejected 4 real ones. What every real giant
> (Fairy Queen) frame has and no other does: its **green health bar** (~100x10 px at 1180 wide,
> colours (24,174,35)-(63,211,71), ~44 % of the height). `giantHealthBar()` looks for a thin bar
> of that green with no green just above/below (jungle leaves). On all saved snapshots: 14 hits,
> all real Fairy Queens, no false ones (one miss with the shop panel open). `./isb giantbar <png…>`.
> Giant priority turned on 04:17; first live giant held taps 6 s, then released.
> Also tonight: boxes now get a max-height jump (`chaseBoxes`); auto-upgrade presses "Buy all
> available" but its first live round stopped at the list-tab check (not yet investigated); the
> shop is recognised on every tab and closed if found open outside a round (a stray rooms-walking
> tap had hit the Reddit link on its "more" tab, next to the paid Remove Ads buttons).
>
> **05:17 check:** last hour playing 90 % (Bonus Stages and Chest Hunts the rest), 5.1 presses/s
> sent, no stuck screens. 105 giant holds, longest 8.8 s, every snapshot checked a real Fairy Queen
> with its health bar (she is common here, ~1.7/min); souls 34.6K -> 53.2K. Giant priority stays on.
> Shop: every round failed the list-tab check, so nothing was bought. The Equipment tab has a dark
> "Buy 1/10/50/Max" bar, not the grey "Buy all available" one, and on Upgrades that bar's text
> covered the middle rows the check sampled. `shopListShowing()` now accepts either bar, counting
> mostly-grey rows; the "more" tab still fails it (`./isb shoplist <png>`). 05:21 round: bought the
> bottom equipment 10x and pressed Buy all available.
>
> **06:21 check:** WebDriverAgent last up 06:03; since ~06:07 every launch hangs right after Xcode
> picks the destination (iPad connected, 93 % and charging, no passcode; a `devicectl` app launch
> still works). Same stall as the evening before, which cleared the moment the iPad screen was
> woken: most likely the screen auto-locked once WDA dropped. Can't be woken from the Mac; the
> watchdog keeps retrying, so the bot resumes within ~1 min of someone waking the iPad. Set
> Auto-Lock to Never to prevent it. Until then (05:20-06:05): shop rounds every 5 min bought
> equipment 10x + Buy all available; 70 giant holds, longest 24.3 s.
> **07:27 check:** still down (the whole hour "iPad not reachable"); watchdog retrying each minute. Waiting for the iPad to be woken.
> 01:27-01:52 with 45 s retries: 5.9 presses/s sent, slow samples 28 of 128 (from 48). Bursts often
> flip to ~1.43 s within seconds of a restart. Filmed that state (01:55): one jump + one volley per
> ~1.45 s, ~0.7 s on the ground, and the stream itself down to ~16 fps (from ~30): real slow mode,
> so the tight cut (0.39 + span + 0.1 n) stays. The stream frame rate is a second slow-mode sign.

# Where we left off (2026-11-10)

How the bot works is in [README.md](README.md). This page is the state of the work: what runs,
what's proven, what isn't, and what to try next. Nothing below is committed yet.

## Running setup

- **Bot app**: `~/Desktop/Idle Slayer Bot.app` (rebuild with `./makeapp.sh`). Plays on the iPad
  through WebDriverAgent (`./wda.sh`, or `./isbctl wda start|stop`).
- **Watchdog**: `caffeinate -is ./watchdog.sh` (log: `watchdog.log`). Every 30 s it restarts
  WebDriverAgent if unreachable, unlocks the iPad, reopens the bot app, relaunches the game, and
  restarts the game when stuck (frozen 2 min, rooms 15 min, other states 5 min). It leaves a manual
  pause (`PAUSED`) alone. New: when the learned tap delay stays over 150 ms for 5 min during
  farming, it restarts WebDriverAgent and the bot.
- **Pause / resume**: the app's toggle, or `./isb pause` / `./isb resume`.

## Normal runs

- **Jump heights**: five curves measured on the iPad (`./isb calibrate 40 80 110 150 200`, saved in
  `jumps.json`): peaks 0.25, 0.29, 0.32, 0.38, 0.40 of the screen. The iPad now loads them; before,
  it only used 30/100/200 ms.
- **Predictive planner** (`predictive` in the config, on): every jump height, now or a moment later,
  is played forward against what's coming; boxes count most, then monsters (flying or ground), then
  each coin; fired mid-window. Coin misses measured at roughly the same level as the old one-target
  rules (24-31 % of coins passing the slayer per minute, noisy), so not a proven gain yet.
- **Speed**: read from coins when there are enough on screen (the snow floor's wave pattern made the
  floor reading jump to ~2500 px/s); floor readings capped at 1300 px/s.
- **Detection**: Young Yetis (white snow creatures) found by shape; coin outlines and the snow's
  colours no longer marked as monster colours; hornet flocks not treated as boxes; mushrooms are
  ground mobs. Map memory: one per map in `maps/`, popups/dim frames/Chest Hunt can't create a new map.
- **Chest Hunt**: board recognised (dark-brown framed popup), chests opened left to right until a
  Mimic ends it, then the result's red Close is tapped. Works end to end (seen twice live).
- **Popups**: red Close found down to 92 % of the screen; every popup acted on is saved to
  `shots/events/`.
- **Shop panel** (2026-11-11): a stray tap (probably a "popup" tap after a Chest Hunt) opened the
  shop panel; the bot didn't notice and played on with the right ~38 % of the screen hidden, so it
  saw coins and monsters late and missed many. `shopPanelClose` now spots it (grey "Buy all
  available" bar + red X) and taps X; 0 false hits on 1,500 recorded frames (`./isb shoppanel <frames>`).
  The A/B rules block 00:17-00:27 that night ran ~3 min with the panel open.
- **Miss counter** (new, `MissCounter` in `isb.swift`): follows each coin and box one by one as
  it reaches the slayer. It counts a pickup when the coin vanishes at the slayer, and a miss when
  it's last seen behind the slayer still scrolling away (the magnet holds some coins just behind
  the slayer, and those get picked up). Run it on a recording with
  `./isb misses <recording> [outdir]` (outdir: annotated frames). Checked by hand on
  `live60`, `normal1` and `jungle1`. The coin totals agree within ~8 % with a count of coins
  crossing a line ahead. Misses on recordings: 22–26 % on most maps, 32 % on `jungle1` (a burst
  of scattered coins). Gems aren't counted.
- **A/B test** (new, off): `"abTest": true` in `isb.json` alternates the predictive planner and the
  old one-target rules every `abBlockMinutes` (default 10) of normal running, and overrides
  `predictive` while on. Each block's coins / misses / boxes / jumps go to `ab.jsonl` (a block
  cut short by a stop is logged as `partial`; under 1 min isn't logged). `./isb abreport` sums
  them per planner. Running live since 2026-11-10 23:24.
- **Monster rows** (2026-11-11): the predictive planner scored a row of monsters (five slimes, a
  flock) as one target, so a jump over most of the row that landed on its last one scored full
  marks, and it often jumped coins over ground mobs. Monster blobs are now scored per ~0.045 screen
  width (each worth 6). The A/B log restarted then; earlier blocks are in `ab-before-2026-11-11.jsonl`.
- **Kills** (2026-11-11): each A/B block also logs `kills` / `killsPerMin`, counted from the game's
  purple soul popup under the slayer (`soulPops`, any planner). Kills close together can share one
  popup, so it reads a little low. `./isb misses <recording>` lists each popup (checked by eye on
  `live60`: 6 in 60 s, `normal1`: 12).

## Bonus Stage

**Approach now: replay a recorded good run.** The stage is the same every time: in three of your
recordings the gaps pass under the slayer at the same moments after each section's orb counter
appears (within 0.04 s). So `bonus-script.json` holds, per section, your liftoff times (seconds after
the counter appears) and the hold that matches each jump's height. Live, the bot starts a section
clock when the counter appears and sends each tap at `liftoff − curve liftoff − learned delay`,
scheduled to the millisecond; after a fall the script stops and the planner plays until the next
section.

- Script source: `shots/user-bonus1` (your full 4-section run). Rebuild: `./isb bonusscript <recording>`.
  Sections 1 and 3 stop where you slipped (about 16 s and 15 s in). Section 4 is partly unchecked.
- `./isb bonusfit <recording> [write]`: checks each scripted jump on a run's real frames with the
  simulator and proposes fixes (hold or ±0.12 s). Not trusted to write yet: the simulator was wrong
  about at least one fall.
- Every stage is recorded to `shots/live-bonus-*` (newest 4), including stages you play while paused.
  `HANDOFF_BONUS` (touch the file) makes the bot pause at the next stage's start screen for you.

**Live results so far:** with the section clock fixed (it now runs on frame *arrival* times, as the
recordings do), the bot's takeoffs line up with yours on average, but each run fails around the
5th–7th takeoff of section 1 because the tap delay is off by 0.15–0.3 s.

## The real problem: the iPad link's tap delay

- A tap's delay (send → feet leave the ground) **sits at one of two levels, about 0.15 s or about
  0.4 s, and jumps between them** every 1-5 minutes. Restarting WebDriverAgent brings back the fast
  level for a few minutes only.
- **Found (2026-11-10 night): it's WebDriverAgent's touch call, not the video stream.**
  - Stream lag measured against fresh `/screenshot`s (probe: `swift streamlag.swift [seconds]`): 56 ms on average in both modes.
  - Timed tap calls with the bot paused: a 40 ms `/actions` tap returns in ~355 ms (fast) or ~577 ms
    (slow), with almost no jitter; `touchAndHold` goes ~355 → ~930 ms, so it's no way out. Both slow
    down at the same moment, and a fresh WDA session is just as slow.
- **Fix in place:** `wdaTouch` times every call; time past its holds over ~450 ms means slow mode
  (`touch link: SLOW` in the log). Normal play learns a delay per mode (`ipad-fast`, `ipad-slow` in
  `learned.json`); in a Bonus Stage the replay's delay moves by the gap the moment the mode flips,
  instead of after a jump lands late.
- **Tested and ruled out**: sending several presses as one WebDriverAgent gesture (one finger or
  several). The iPad merges it into one long touch, so only the first press counts. The planner's
  "two presses in one gesture" for pillar hops never worked for the same reason; it's switched off.
- Watchdog fix: it never restarted a wedged WebDriverAgent (`isbctl wda start` said "already
  running" while nothing answered, ~4 h down tonight); it now runs `wda restart`.

## Next steps

1. Watch a Bonus Stage with the per-tap link-mode switch: do takeoffs 2-7 land on your times?
2. What flips WebDriverAgent into its slow mode is still unknown (not the stream, not the session).
   Worth trying: stream at a lower frame rate (`mjpegServerFramerate`, now 60) and see whether slow
   spells get rarer; or restart WDA right before a Bonus Stage when the link is slow.
3. Get one clean full run from you (pause the bot or use `HANDOFF_BONUS`) and rebuild the script
   from it, then let `bonusfit` suggest fixes on bot runs, checked by hand before writing.
4. Normal runs: a better miss measure than coin pixels passing the slayer, then A/B the predictive
   planner against the old rules.
5. iPad power: it ran down to 5 % on the Mac's USB while streaming; it needs a wall charger or a
   charging hub.

## Files added today

- `watchdog.sh`, `STATUS.md`
- `bonus-script.json` (the replay script), `bonus-jumps.json` (Bonus Stage jump curves, from the
  calibration), `bonus-copied.json` (copied-jump library; copying is switched off: it hopped at
  random on flat ground)
- Commands in `isb.swift`: `bonuseval`, `bonusscript`, `bonusfit`, `bonustimeline`, `bonuscopy`,
  `feettrack`, `chestboard` (plus `replay`/`bonusreplay` updates)
