# Idle Slayer bot

Plays Idle Slayer with the game in **landscape**, either **on an iPad** through WebDriverAgent (see [iPad](#ipad)) or through the iPhone Mirroring window. Every frame, in this order:

1. **Never touches a purple box** (the Special Random Box, which opens the Bonus Stage): while one is anywhere ahead or over the slayer, it doesn't tap at all, so no hop or bow shot can reach it.
2. **Sprints** whenever the button is charged (bottom left). The game ignores sprint mid-air, so hops pause until the slayer lands.
3. **Bumps regular boxes** (they start events) with a jump just high enough to hit them from below.
4. **Monsters before coins** (the magnet gets most coins anyway): it stays on the floor when a ground monster is coming, so the slayer runs into it, and times a jump into flying ones.
5. Otherwise it **spams short taps**: small hops, and every tap fires a new bow shot. On the iPad a burst of taps goes in one WebDriverAgent call (`spamTaps`, `spamGapMs`, `spamHoldMs`).

**Auto-buy** (off by default; the panel's *Auto-buy* menu, or `"buy"` in `isb.json`): every 2 minutes (`shopEveryMinutes`) it opens the shop, picks the Equipment (sword) or Upgrades (arrow) tab, scrolls to the bottom and buys the bottom-most item while its button is green. Red means it saves up. iPad only. The shop positions come from a screenshot of the iPad's shop panel and haven't been tried live yet: run `./isb shop equipment` once with the game open to check it.

It also closes popups, opens chests in the Chest Hunt, walks through the castle's rooms, and, if a Bonus Stage starts anyway, swipes its start slider and hops through it.

On the Mac (iPhone Mirroring) each tap borrows focus and the cursor for a moment and hands them back. Set `borrowFocus` to false in `isb.json` to have it tap only while iPhone Mirroring is in front.

## iPad

The bot can play on an iPad instead of the iPhone. It reads the screen from [WebDriverAgent](https://github.com/appium/WebDriverAgent)'s MJPEG stream (~25 frames a second) and taps through WDA's API, over USB. It never touches the Mac's mouse, keyboard or focus. The Prison Empire bot uses the same WebDriverAgent (cloned to `~/Documents/GitHub/WebDriverAgent`), and only one game can play on the iPad at a time.

1. `./isbctl ipad on` (or tick **Play on iPad** in the panel). This sets `"wda"` in `isb.json` and starts WebDriverAgent in the background (`./isbctl wda`, log `wda.log`). It needs `brew install libimobiledevice` for `iproxy`. With a Personal Team the signing lasts 7 days, so once a week run `./wda.sh build` (Ctrl-C when it's up), then `./isbctl wda start`.
2. Keep the iPad unlocked, on a charger, with Auto-Lock → Never and Idle Slayer open in landscape.
3. `./isbctl ipad off` goes back to iPhone Mirroring.

A tap takes ~0.4 s to reach the game through WDA (it takes ~0.6 s for WDA to return), so the iPad's jump curves start late. The bot plans further ahead to make up for it: it stops spamming early enough before a purple box, a ground monster or a planned jump that the last hop has landed. One WDA call takes the touch line for ~0.65 s past its holds, which is why spam goes in bursts. The iPad layout (slayer position, buttons, jump curves) is in `applyIPadDefaults()` in `isb.swift`; keys under `"ipad"` in `isb.json` override it there.

## App

`./makeapp.sh` builds **Idle Slayer Bot.app** on the Desktop (pass a folder to put it elsewhere). Open it to get a small floating panel: ▶ play, ❚❚ pause, ⟳ restart, and toggles:

- **Sprint**: press sprint whenever it's ready.
- **Spam taps**: spam short taps when nothing else needs the slayer.
- **Auto-buy**: every 5 minutes (`shopEveryMinutes`), buy the newest (bottom) equipment while its button is green.
- **Auto-upgrade**: every 5 minutes, open the Upgrades tab and press **Buy all available**. The bot only presses buy buttons after checking a list tab is showing (the shop's "more" tab has paid buttons and outside links), and closes the shop if it finds it open outside a shop round.
- **Boxes** (`chaseBoxes`, on): brown and purple boxes get a max-height jump timed so its peak meets the box (with the Vertical Magnets the boxes come to the slayer). A purple box starts the Bonus Stage: the bot swipes its slider and spam-taps through it.
- **Giant priority**: stop tapping while a giant is on screen, so the slayer runs into it instead of hopping over it. A giant is spotted by its green health bar floating over it (`giantHealthBar()`; test frames with `./isb giantbar <png>`); every sighting is logged (`giant: health bar at …`) and saved to `shots/events/*-giant.png`.
- **Rage** (Android, always on): the charged Rage button is pressed only at a mega horde or while a souls multiplier has `rageSoulsSeconds` (15) or more left; `"rageOnlyOnBonus": false` presses it whenever it's charged.
- **Chest Hunt**: `chestsBeforeSaver` (2) other chests are opened before the Saver.
- **Lid closed**: `./lidawake.sh install` (once, asks for your password) keeps the Mac awake only while the bot runs and isn't paused.
- **Device** (Auto / iPad / Android): Auto plays on the iPad (WebDriverAgent) when one is plugged in over USB, else on the Android emulator (AVD `slayer`, see `android.sh` and STATUS.md); with no emulator running the panel offers an **Open emulator** button.

On the Mac (iPhone Mirroring), the bot runs inside the app, so macOS asks for Screen Recording and Accessibility for "Idle Slayer Bot"; closing the panel stops it. The app is ad-hoc signed with its designated requirement pinned to its bundle id, so the permissions carry over when you rebuild. If the permissions ever get stuck, clear them with `tccutil reset ScreenCapture com.aron.idleslayerbot.panel` and `tccutil reset Accessibility com.aron.idleslayerbot.panel`, then open the app and allow both once. The panel shows NEEDS SCREEN RECORDING / NEEDS ACCESSIBILITY in red until they're allowed.

## Start at login

`./autostart.sh install` adds a login agent (`~/Library/LaunchAgents/com.aron.idleslayerbot.plist`) that opens **Idle Slayer Bot.app** when you log in. The app starts WebDriverAgent (it keeps retrying until an iPad is plugged in and unlocked), the watchdog (`watchdog.sh`) and the taps/s logger (`tpslog.sh` → `tps.csv`); the watchdog launches the game and restarts whatever stalls. The agent only opens the app because launchd itself can't read `~/Documents`; the app can, and its helpers inherit that. `./autostart.sh uninstall` removes it.

## Command line

```bash
./isbctl start      # builds isb if needed, then runs it in the background
./isbctl status
./isbctl log
./isbctl pause      # / resume
./isbctl stop
./isbctl ipad on    # / off: play on the iPad (restarts the bot)
./isbctl wda        # WebDriverAgent status; wda start | stop | restart
```

## How it sees

- **Game screen**: found inside the window by trimming the black margins, so resizing the window is fine. All positions in `isb.json` are fractions of the game screen.
- **Coins and boxes**: by colour (gold, orange).
- **Purple box**: its magenta-purple colour, in a box-sized patch from just behind the slayer to the edge of the view.
- **Mobs**: anything at jump height or on the ground whose colours aren't scenery. The bot learns scenery colours per map as it plays (`maps/`): colours present in most frames are background, and colours that make it past the slayer at ground level are scenery too, unless a ground monster was close (ground monsters die on contact). On a new map it just runs for 20 s while it learns. Lamp posts are recognised by their pole.
- **Speed**: from how far the floor moves between frames, so jump timing follows sprint.
- **Jump timing**: from measured jump curves (`isb.json` → `jumps`, defaults in `isb.swift`). `./isbctl calibrate` re-measures them and writes `jumps.json` for reference.

## Tuning

Edit `isb.json` while it runs (it reloads). Useful keys: `spam`, `spamTaps`, `spamGapMs`, `spamHoldMs`, `sprint`, `sprintSpamSeconds`, `buy` (`"off"`, `"equipment"`, `"upgrade"`), `shopEveryMinutes`, `shopMaxBuys`, `borrowFocus`, `minMobHits`, `bodyH`, `jumps`, `tap`, `sprintButton`. Tools:

- `isb shop [equipment|upgrade]`: run one shop round now.
- `isb shopbutton <frames…>`: which button it reads as the bottom item's on saved shop screenshots.
- `isb purplescan <dirs…>`: the frames where it would hold off for a purple box.
- `isb replay <dir> [outdir]`: what it would do on saved frames, with annotated copies (purple border: hands off; green: tapping).
