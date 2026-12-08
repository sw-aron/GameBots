// isb — Idle Slayer bot (landscape), on an iPad through WebDriverAgent or through iPhone Mirroring.
//
// Spams short taps (small hops, and every tap fires a bow shot), never touches a purple box,
// bumps regular boxes, stays down for ground monsters and jumps into flying ones, sprints
// whenever the button is charged, and can buy the bottom shop item now and then.
//
//   isb run                 play (only while iPhone Mirroring is the front app)
//   isb pause | resume      stop / start tapping (the process keeps running)
//   isb calibrate           tap once and print the jump curve (window must be in front)
//   isb replay <dir> [out]  run the detector over saved frames (c0000.png…) without tapping;
//                           with [out], also write annotated frames there
//   isb snap <file>         save one capture of the window
import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import ScreenCaptureKit
import ApplicationServices
import Vision
import CoreImage
import CoreMedia

// ══════════════════════════ paths ══════════════════════════
let HOME = FileManager.default.homeDirectoryForCurrentUser.path
let ROOT = ProcessInfo.processInfo.environment["ISB_ROOT"] ?? "\(HOME)/Documents/GitHub/GameBots/idle-slayer"
let CONFIG = "\(ROOT)/isb.json"
let PAUSEFILE = "\(ROOT)/PAUSED"
let STATUSFILE = "\(ROOT)/status.json"
// Scenery colours, one set per map (each map has its own scenery), and per device (colours
// look different through each): maps/<device>-<n>.bin, the current one named in maps/<device>-current.
var DEVICE: String { ANDROID != nil ? "android" : IPAD ? "ipad" : "mac" }   // computed: IPAD is set further down
let MAPSDIR = "\(ROOT)/maps"
var LEGACY_PALETTE: String { "\(ROOT)/" + (ANDROID != nil ? "palette-android.bin" : IPAD ? "palette-ipad.bin" : "palette.bin") }
func mapFile(_ id: Int) -> String { "\(MAPSDIR)/\(DEVICE)-\(id).bin" }
func storedMaps() -> [Int] {
    ((try? FileManager.default.contentsOfDirectory(atPath: MAPSDIR)) ?? [])
        .filter { $0.hasPrefix(DEVICE + "-") && $0.hasSuffix(".bin") }
        .compactMap { Int($0.dropFirst(DEVICE.count + 1).dropLast(4)) }.sorted()
}
// A map's look: a coarse colour histogram (3 bits a channel) of the backdrop. Two frames of
// the same map overlap a lot; the jungle and the castle hardly at all.
func backdropHist(_ im: Img, _ g: Geo, lookTo: Double) -> [Float] {
    var h = [Float](repeating: 0, count: 512)
    var n: Float = 0
    for y in stride(from: g.py(0.10), to: g.py(0.62), by: 8) {
        for x in stride(from: g.px(0.05), to: g.px(min(lookTo, 0.95)), by: 8) {
            let (r, gg, b) = im.rgb(x, y)
            h[((r >> 5) << 6) | ((gg >> 5) << 3) | (b >> 5)] += 1; n += 1
        }
    }
    return h.map { $0 / max(1, n) }
}
func overlap(_ a: [Float], _ b: [Float]) -> Double { Double(zip(a, b).reduce(0) { $0 + min($1.0, $1.1) }) }
func sigFile(_ id: Int) -> String { "\(MAPSDIR)/\(DEVICE)-\(id).sig" }
func loadSig(_ id: Int) -> [Float]? {
    guard let d = FileManager.default.contents(atPath: sigFile(id)), d.count == 512 * 4 else { return nil }
    return d.withUnsafeBytes { p in (0..<512).map { p.loadUnaligned(fromByteOffset: $0 * 4, as: Float.self) } }
}
/// Set by the offline tools (replay): nothing they learn or see is written to disk, so a replay
/// can never overwrite the maps the live bot learned.
var DRY = false
func saveSig(_ id: Int, _ s: [Float]) {
    if DRY { return }
    var s = s; try? Data(bytes: &s, count: 512 * 4).write(to: URL(fileURLWithPath: sigFile(id)))
}
let LEARNEDFILE = "\(ROOT)/learned.json"    // what the bot taught itself (tap delay)

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"
    print("[\(f.string(from: Date()))] \(s)"); fflush(stdout)
}

// iPad mode: with "wda" set in isb.json (or ISB_WDA), the bot plays on an iPad
// through WebDriverAgent instead of the iPhone Mirroring window. Frames come from
// WDA's MJPEG stream and taps go over its HTTP API, so it never touches the Mac's
// focus or cursor. Read once at start: restart the bot after switching.
let WDA: String? = ProcessInfo.processInfo.environment["ISB_WDA"] ?? {
    guard let d = FileManager.default.contents(atPath: CONFIG),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return j["wda"] as? String
}()
// Android mode: with "android" set in isb.json (or ISB_ANDROID) to an adb serial (e.g.
// "emulator-5554"), the bot plays on an Android emulator: frames from the emulator's window
// (ScreenCaptureKit, no focus needed), touches written straight into the emulator's touch screen
// over one long-lived adb pipe (see AndroidTouch). Wins over "wda".
let ANDROID: String? = ProcessInfo.processInfo.environment["ISB_ANDROID"] ?? {
    guard let d = FileManager.default.contents(atPath: CONFIG),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
    return j["android"] as? String
}()
let IPAD = WDA != nil && ANDROID == nil
/// A touch screen that plays the game on its own (iPad or Android): no Mac focus or cursor to
/// borrow, and the game logic for the Bonus Stage, rooms, Chest Hunt and shop applies.
let TOUCH = IPAD || ANDROID != nil

// ══════════════════════════ config ══════════════════════════
// All positions are fractions of the game screen: the non-black area inside the
// iPhone Mirroring window (the window adds black margins that change with its size).
struct Config {
    var floorY = 0.695            // top edge of the floor the slayer runs on
    var playerX0 = 0.165, playerX1 = 0.215  // slayer sprite, horizontally
    var behindX0 = 0.05, behindX1 = 0.15    // strip behind the slayer, used to learn scenery
    var groundIgnoreAhead = 0.025 // the slayer's sword and scarf poke into the ground band
    var ignoreAhead = 0.0         // skip this much just in front of the slayer (sword slash, sparkles)
    var lookX1 = 0.985            // right edge of the scan
    var airY0 = 0.22, airY1 = 0.555      // band where coins, boxes and flying mobs pass
    var groundY0 = 0.565, groundY1 = 0.69  // band where ground mobs walk
    var tapX = 0.38, tapY = 0.28  // where to tap (open sky, clear of the HUD buttons)
    var panelGreyMax = 0.06       // more neutral grey than this on screen = a menu is open, don't tap
    var holdMs = 120.0            // tap length for calibrate's default
    var leadSeconds = 0.30        // only for the cyan marker in replay images
    var bodyH = 0.12              // slayer's height (fraction of screen height)
    // Jumps the bot can make: how long the tap is held, and the feet height above the
    // floor (fraction of screen height) at t seconds after the tap. Measured with
    // `isb calibrate`; the longer the hold, the higher the jump.
    var jumps: [Jump] = [
        // 40 ms tap: median of three clean measurements (2026-11-09)
        Jump(holdMs: 40, pts: [(0, 0), (0.13, 0.01), (0.18, 0.06), (0.23, 0.12), (0.27, 0.155), (0.32, 0.20),
                               (0.37, 0.212), (0.42, 0.22), (0.47, 0.212), (0.51, 0.20), (0.56, 0.16), (0.60, 0.122),
                               (0.65, 0.08), (0.69, 0.03), (0.73, 0)]),
        Jump(holdMs: 250, pts: [(0, 0), (0.12, 0.03), (0.16, 0.10), (0.20, 0.13), (0.24, 0.19), (0.29, 0.24),
                                (0.33, 0.29), (0.38, 0.34), (0.42, 0.37), (0.46, 0.39), (0.50, 0.41), (0.58, 0.41),
                                (0.62, 0.39), (0.66, 0.37), (0.70, 0.35), (0.74, 0.31), (0.78, 0.27), (0.82, 0.22),
                                (0.86, 0.15), (0.90, 0.09), (0.94, 0.02), (0.97, 0)]),
    ]
    // Tap this much later than the jump curve alone says. Measured on live play
    // (share of reachable coins missed): 0.08 s later ≈ 9-37%, on time ≈ 14-72%, 0.16 s later 45%.
    var jumpLater = 0.08
    var spam = true               // spam short taps when nothing else needs the slayer
    var bonusDelayMs = 0.0        // Android: shift the stage timeline's presses later (+) or earlier (-)
    var bonusHandoff = false      // Android: at a Bonus Stage's start screen press Home and let the user play it, recording screen and touches
    var chaseBoxes = true         // go for boxes (brown and purple): a max-height jump timed to meet each one (the Vertical Magnets bring them to the slayer)
    var chaseCoins = true         // priority mode (spam off): jump into coins and gems when no box, giant or monster needs the slayer
    var giantPriority = true      // always on (the user, 12-03: no panel toggle; isb.json can't turn it off): stop tapping while a giant is ahead, so the slayer runs into it instead of hopping over
    var giantTapMs = 150.0         // giant priority: tap this often (ms) while the giant's health bar shows, instead of holding (0: hold)
    var giantMinPx = 160          // a giant: a non-scenery sprite standing on the floor at least this tall (frame pixels)
    var spamOnly = true           // nothing but spam (and sprint, and hands off purple boxes): no planned jumps or holds
    var spamTaps = 4              // iPad: taps per burst (one WebDriverAgent call carries them all)
    var spamGapMs = 180.0         // between taps in a burst (and the Mac's tap interval)
    var spamHoldMs = 30.0         // each spam tap's hold: the shortest hop
    var spamJitterPx = 0          // iPad: alternate each press in a burst this many WDA points left/right
    var spamMinPresses = 2        // iPad: at least this many presses per burst (the first takes off, the rest fire the bow in the air)
    var spamMinCycleSec = 0.7     // iPad: a new burst no sooner than this after the last one started (a takeoff needs the slayer back on the floor)
    var spamBurstSec = 1.3        // iPad: a burst lasts about this long (presses fit to the link's speed); 0 = always spamTaps
    var purpleFill = 0.35         // share of a purple patch's bounding box that must be purple to count as the box
    var sprint = true             // press the sprint button whenever it is charged (always on: the user, 12-03; isb.json can't turn it off)
    var sprintX = 0.142, sprintY = 0.808   // sprint button (bottom left)
    var sprintReady = 0.138       // share of near-white pixels in the button when it is charged
    var defaultSpeed = 300.0      // scroll speed in px/s until it has been measured
    var maxBoxPx = 110              // a box is at most this tall; taller orange clusters are stands or swarms
    var minBoxPx = 36               // a box is at least this tall (frame pixels); thinner orange is a flame
    var maxFlyingMobPx = 160        // taller than this in the air band = scenery, not a flying mob (frame pixels)
    var newMapLearnSeconds = 20.0   // on a new map, run without jumping for mobs this long while it learns the scenery
    var newMapShare = 0.45          // backdrop colours less alike than this to the map's usual look for ~1 s = another map
    // Scenery learned at ground level counts at jump height too, but only colours seen there
    // very often: a bee's stripes and wings get learned now and then by accident, and would
    // otherwise hide bees among the coins.
    var airDecorMin: Float = 100
    var maxLate = 0.12              // skip a jump that should have been tapped more than this long ago
    var sprintSpamSeconds = 4.0
    var sprintSweepMax = 0.19       // iPad: sprint is ready once the sweep is gone (a full button still reads ~0.18: the icon's shading)
    var sprintYield = 0.35          // iPad: sprint (on the ground) unless a box/mob jump is due within this (s)     // tap sprint at least this often, charged-looking or not
    var paletteThreshold = 0.20   // colours in at least this share of frames are background
    var paletteWindowFrames = 1500.0
    var minHits = 8               // sampled pixels a column bin needs to count as an object
    var minMobHits = 30           // sampled pixels a mob needs (bats are well over; lamp glows under)
    var buy = "off"               // (old setting: "equipment" / "upgrade" turn on buyEquipment / buyUpgrades)
    var buyEquipment = false      // auto-buy: the bottom (newest) equipment while its button is green
    var buyEquipmentWhenNew = false   // with buyEquipment off: turn it on once a new equipment item unlocks (the Cape, the user's wish, 11-25)
    var buyUpgrades = false       // auto-upgrade: every affordable upgrade, except those named in upgradeSkip
    var upgradeSkip = ["vertical magnet"]   // upgrades never bought (matched in the row's text, any case)
    var shopEveryMinutes = 2.0
    var sendMinions = true        // Android: claim finished Minion missions and send them out again (the user's wish, 11-25)
    var questMode = false         // Android: finish quests across maps (panel "Quest mode"): read the open quests, steer the portal by them
    var autoAscend = false        // Android (panel "Auto-ascend", the user's switch): ascend once the Ascension tab's CpS bonus reaches ascendAtPercent, then rebuild
    var ascendAtPercent = 100.0   // the Ascend card's "+N% CpS bonus" at which auto-ascend ascends (the user's spec, 12-03: 100%)
    var ascendCheckMinutes = 10.0 // how often auto-ascend reads the Ascension tab
    var rebuildMinutes = 60.0     // after an ascension: shop rounds every rebuildShopMinutes, equipment bought evenly in steps of 50, at most this long
    var rebuildShopMinutes = 1.0
    var rageMode = true           // Android: press the Rage button when it's charged (always on since 12-07, no panel checkbox)
    var rageOnlyOnBonus = true    // ...for now only while a souls multiplier has rageSoulsSeconds or more left, or at a MEGA HORDE (the user, 12-07); false: whenever charged
    var rageSoulsSeconds = 15.0
    var chestsBeforeSaver = 2     // Chest Hunt: the safe clicks spent on other chests before the Saver (two since the user's upgrade, 12-07)
    var followCape = true         // equipment: the Cape gets the Max buys once it's in the list (else the newest item)
    var questHold: [String] = []  // Android quest mode: no portal while an open quest names one of these monsters (the user, 12-03: cobras, scorpions)
    var claimQuests = true        // Android: press Claim Reward on finished quests (the shop's quests tab; the user's wish, 11-27)
    var shopMaxBuys = 10          // presses per round at most (the bottom item while its button stays green)
    // the iPad's shop panel (from a screenshot of it): the bag that opens it, its tabs and close X,
    // the column of Buy buttons and how far the list runs
    var bagButton = (0.903, 0.837), equipmentTab = (0.686, 0.902), upgradesTab = (0.739, 0.902), shopClose = (0.959, 0.902)
    var shopBuyX = 0.931, shopListY0 = 0.16, shopListY1 = 0.775
    var popupClose = (0.500, 0.764)
    var borrowFocus = true        // tap even while you use another app: borrow focus + cursor per tap, then give them back
    var focusSettleMs = 60.0      // wait after bringing iPhone Mirroring forward before it takes a tap

    init() {}
    init(path: String) {
        self.init()
        if ANDROID != nil {
            // the emulator's screen is made the iPad stream's shape and size (1180x820 landscape),
            // so the iPad's layout applies; its touches land at once, so the plain jump curves
            applyIPadDefaults()
            // Jump curves filmed on the emulator (2026-11-24, console taps, 60 fps screenrecord, the
            // helmet plume tracked): feet leave the floor ~0.13 s after the press is sent; every press
            // registers, 15 ms included; 160 ms and longer all give the full jump (0.42 of the height)
            jumps = [
                Jump(holdMs: 30, pts: [(0, 0), (0.12, 0), (0.16, 0.043), (0.2, 0.067), (0.24, 0.118), (0.28, 0.150), (0.32, 0.180), (0.36, 0.195),
                                       (0.40, 0.205), (0.44, 0.210), (0.48, 0.210), (0.52, 0.205), (0.56, 0.189), (0.6, 0.165), (0.64, 0.117), (0.68, 0.075), (0.72, 0.017), (0.76, 0)]),
                Jump(holdMs: 70, pts: [(0, 0), (0.12, 0), (0.16, 0.039), (0.2, 0.093), (0.24, 0.133), (0.28, 0.176), (0.32, 0.215), (0.36, 0.240), (0.4, 0.260),
                                       (0.44, 0.275), (0.48, 0.290), (0.52, 0.300), (0.56, 0.295), (0.6, 0.276), (0.64, 0.25), (0.68, 0.215), (0.72, 0.150), (0.76, 0.110), (0.8, 0.062), (0.84, 0.011), (0.88, 0)]),
                Jump(holdMs: 120, pts: [(0, 0), (0.12, 0), (0.16, 0.043), (0.2, 0.096), (0.24, 0.135), (0.28, 0.185), (0.32, 0.223), (0.36, 0.251), (0.4, 0.276),
                                        (0.44, 0.290), (0.48, 0.305), (0.52, 0.320), (0.56, 0.332), (0.6, 0.317), (0.64, 0.300), (0.68, 0.263), (0.72, 0.235), (0.76, 0.176), (0.8, 0.123), (0.84, 0.080), (0.88, 0.013), (0.92, 0)]),
                Jump(holdMs: 200, pts: [(0, 0), (0.12, 0), (0.16, 0.023), (0.2, 0.096), (0.24, 0.138), (0.28, 0.190), (0.32, 0.260), (0.36, 0.290), (0.4, 0.316),
                                        (0.44, 0.344), (0.48, 0.360), (0.52, 0.380), (0.56, 0.400), (0.6, 0.417), (0.64, 0.405), (0.68, 0.390), (0.72, 0.360), (0.76, 0.330),
                                        (0.8, 0.280), (0.84, 0.235), (0.88, 0.190), (0.92, 0.106), (0.96, 0.060), (1.0, 0)]),
            ]
            sprintSpamSeconds = 4
            for p in [\Config.sprintY, \Config.bagButton.1, \Config.equipmentTab.1, \Config.upgradesTab.1, \Config.shopClose.1, \Config.shopListY1] { self[keyPath: p] += BOTTOM_DY }
            // the tab tiles measured on the emulator: Equipment 0.636-0.692, Upgrades 0.697-0.749,
            // (gem shop 0.814-0.866, more 0.873-0.925: never), X 0.931-0.985
            equipmentTab.0 = 0.664; upgradesTab.0 = 0.723; shopClose.0 = 0.958
        }
        if IPAD {
            applyIPadDefaults()
            // curves measured on this iPad (isb calibrate) replace the defaults
            if let d = FileManager.default.contents(atPath: "\(ROOT)/jumps.json"),
               let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let cs = j["curves"] as? [[String: Any]] {
                let parsed = cs.compactMap { e -> Jump? in
                    guard let h = e["holdMs"] as? Double, let p = e["points"] as? [[Double]], p.count >= 3 else { return nil }
                    return Jump(holdMs: h, pts: p.filter { $0.count == 2 }.map { ($0[0], $0[1] > 0.01 ? $0[1] : 0) })
                }
                if parsed.count >= 3 { jumps = parsed.sorted { $0.peak < $1.peak } }
            }
        }
        guard let d = FileManager.default.contents(atPath: path),
              var j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        // layout for the iPad lives under "ipad" (its screen is a different shape)
        if IPAD, let ip = j["ipad"] as? [String: Any] { j.merge(ip) { _, b in b } }
        // and the Android emulator's under "android_layout"
        if ANDROID != nil, let an = j["android_layout"] as? [String: Any] { j.merge(an) { _, b in b } }
        func dbl(_ k: String, _ v: inout Double) { if let x = j[k] as? Double { v = x } }
        func boo(_ k: String, _ v: inout Bool) { if let x = j[k] as? Bool { v = x } }
        func pair(_ k: String, _ a: inout Double, _ b: inout Double) {
            if let x = j[k] as? [Double], x.count == 2 { a = x[0]; b = x[1] }
        }
        dbl("floorY", &floorY); pair("playerX", &playerX0, &playerX1)
        pair("behind", &behindX0, &behindX1); dbl("panelGreyMax", &panelGreyMax)
        dbl("ignoreAhead", &ignoreAhead); dbl("groundIgnoreAhead", &groundIgnoreAhead); dbl("lookX1", &lookX1)
        pair("airBand", &airY0, &airY1); pair("groundBand", &groundY0, &groundY1)
        pair("tap", &tapX, &tapY); dbl("holdMs", &holdMs)
        dbl("leadSeconds", &leadSeconds); dbl("bodyH", &bodyH); dbl("defaultSpeed", &defaultSpeed)
        dbl("jumpLater", &jumpLater)
        boo("spam", &spam); boo("spamOnly", &spamOnly); boo("chaseBoxes", &chaseBoxes); boo("chaseCoins", &chaseCoins); boo("bonusHandoff", &bonusHandoff); dbl("bonusDelayMs", &bonusDelayMs); dbl("giantTapMs", &giantTapMs); if let x = j["giantMinPx"] as? Int { giantMinPx = x }; dbl("spamGapMs", &spamGapMs); dbl("spamHoldMs", &spamHoldMs); dbl("spamBurstSec", &spamBurstSec); dbl("spamMinCycleSec", &spamMinCycleSec); if let x = j["spamMinPresses"] as? Int { spamMinPresses = x }; if let x = j["spamJitterPx"] as? Int { spamJitterPx = x }
        if let x = j["spamTaps"] as? Int { spamTaps = x }
        if let x = j["buy"] as? String { buy = x } else if j["buyWeapons"] as? Bool == true { buy = "equipment" }
        buyEquipment = j["buyEquipment"] as? Bool ?? (buy == "equipment")
        buyUpgrades = j["buyUpgrades"] as? Bool ?? (buy == "upgrade")
        buyEquipmentWhenNew = j["buyEquipmentWhenNew"] as? Bool ?? false
        if let x = j["upgradeSkip"] as? [String] { upgradeSkip = x }
        if let x = j["shopMaxBuys"] as? Int { shopMaxBuys = x }
        dbl("sprintSpamSeconds", &sprintSpamSeconds); dbl("sprintYield", &sprintYield); dbl("sprintSweepMax", &sprintSweepMax); dbl("maxLate", &maxLate); if let x = j["airDecorMin"] as? Double { airDecorMin = Float(x) }; dbl("newMapShare", &newMapShare); dbl("newMapLearnSeconds", &newMapLearnSeconds); if let x = j["maxFlyingMobPx"] as? Int { maxFlyingMobPx = x }; if let x = j["minBoxPx"] as? Int { minBoxPx = x }; pair("sprintButton", &sprintX, &sprintY); dbl("sprintReady", &sprintReady)
        if let js = j["jumps"] as? [[String: Any]] {
            let parsed = js.compactMap { e -> Jump? in
                guard let h = e["holdMs"] as? Double, let p = e["points"] as? [[Double]], p.count >= 3 else { return nil }
                return Jump(holdMs: h, pts: p.filter { $0.count == 2 }.map { ($0[0], $0[1]) })
            }
            if !parsed.isEmpty { jumps = parsed.sorted { $0.peak < $1.peak } }
        }
        dbl("paletteThreshold", &paletteThreshold); dbl("paletteWindowFrames", &paletteWindowFrames)
        if let x = j["minHits"] as? Int { minHits = x }
        if let x = j["chestsBeforeSaver"] as? Int { chestsBeforeSaver = x }
        if let x = j["minMobHits"] as? Int { minMobHits = x }
        dbl("shopEveryMinutes", &shopEveryMinutes); boo("sendMinions", &sendMinions); boo("claimQuests", &claimQuests); boo("questMode", &questMode); if let x = j["questHold"] as? [String] { questHold = x.map(mapKey) }
        boo("autoAscend", &autoAscend); dbl("ascendAtPercent", &ascendAtPercent); dbl("ascendCheckMinutes", &ascendCheckMinutes); dbl("rebuildMinutes", &rebuildMinutes); dbl("rebuildShopMinutes", &rebuildShopMinutes); boo("followCape", &followCape); boo("rageMode", &rageMode); boo("rageOnlyOnBonus", &rageOnlyOnBonus); dbl("rageSoulsSeconds", &rageSoulsSeconds)
        // shop and popup positions (so another screen can be laid out from isb.json)
        pair("bagButton", &bagButton.0, &bagButton.1); pair("equipmentTab", &equipmentTab.0, &equipmentTab.1)
        pair("upgradesTab", &upgradesTab.0, &upgradesTab.1); pair("shopClose", &shopClose.0, &shopClose.1)
        pair("popupClose", &popupClose.0, &popupClose.1); dbl("shopBuyX", &shopBuyX); pair("shopList", &shopListY0, &shopListY1)
        boo("borrowFocus", &borrowFocus); dbl("focusSettleMs", &focusSettleMs)
    }
}

// The iPad's screen is 4:3-ish rather than the iPhone's 19.5:9, so the game lays out
// differently: these are its positions (fractions of the game screen), measured on an
// iPad Air 11" in landscape.
extension Config {
    mutating func applyIPadDefaults() {
        // The game scales with the screen height, so heights (floor, bands, body, jump
        // curves) match the iPhone; across, the slayer sits further left.
        playerX0 = 0.100; playerX1 = 0.148
        behindX0 = 0.015; behindX1 = 0.085
        // the sword slash arc and the slayer's forward lean while sprinting reach ~60 px past
        // it; anything that close is too late to jump for anyway with WDA's tap delay
        ignoreAhead = 0.05; groundIgnoreAhead = 0.05
        tapX = 0.42; tapY = 0.30
        sprintX = 0.0985; sprintY = 0.837
        popupClose = (0.498, 0.768)
        sprintSpamSeconds = 15      // the ready check is exact here; a blind tap costs WDA ~0.6 s
        defaultSpeed = 250
        // Jump curves measured through WebDriverAgent (2026-11-09): the feet leave the floor
        // ~0.40 s after the tap is sent (the touch itself takes ~0.3 s to reach the game), so
        // the curves start late. 200 ms and longer all give the full jump.
        jumps = [
            Jump(holdMs: 30, pts: [(0, 0), (0.37, 0), (0.42, 0.026), (0.46, 0.082), (0.49, 0.147), (0.54, 0.162),
                                   (0.58, 0.199), (0.62, 0.21), (0.66, 0.217), (0.70, 0.217), (0.74, 0.213), (0.78, 0.196),
                                   (0.82, 0.172), (0.86, 0.149), (0.90, 0.112), (0.94, 0.079), (0.98, 0.015), (1.03, 0)]),
            Jump(holdMs: 100, pts: [(0, 0), (0.37, 0), (0.42, 0.033), (0.46, 0.117), (0.50, 0.156), (0.54, 0.204),
                                    (0.58, 0.261), (0.62, 0.289), (0.66, 0.297), (0.70, 0.317), (0.74, 0.324), (0.78, 0.324),
                                    (0.82, 0.315), (0.86, 0.302), (0.90, 0.272), (0.94, 0.248), (0.98, 0.198), (1.02, 0.15),
                                    (1.06, 0.092), (1.10, 0.028), (1.14, 0)]),
            Jump(holdMs: 200, pts: [(0, 0), (0.36, 0), (0.40, 0.05), (0.44, 0.091), (0.49, 0.13), (0.53, 0.17),
                                    (0.57, 0.243), (0.61, 0.29), (0.64, 0.333), (0.68, 0.356), (0.72, 0.382), (0.76, 0.397),
                                    (0.80, 0.402), (0.84, 0.401), (0.89, 0.39), (0.93, 0.365), (0.97, 0.336), (1.01, 0.308),
                                    (1.05, 0.277), (1.09, 0.214), (1.13, 0.156), (1.17, 0.107), (1.21, 0.045), (1.23, 0)]),
        ]
    }
}

struct Jump {
    let holdMs: Double
    let pts: [(Double, Double)]        // (seconds after tap, feet height)
    var peak: Double { pts.map(\.1).max() ?? 0 }
    var air: Double { pts.last?.0 ?? 0.9 }
    /// When the feet first reach height `h` (seconds after the tap).
    func timeTo(_ h: Double) -> Double? {
        for i in 1..<pts.count where pts[i].1 >= h {
            let (t0, h0) = pts[i - 1], (t1, h1) = pts[i]
            return h1 == h0 ? t1 : t0 + (t1 - t0) * (h - h0) / (h1 - h0)
        }
        return nil
    }
    func height(at t: Double) -> Double {
        guard t > 0, let last = pts.last, t < last.0 else { return 0 }
        for i in 1..<pts.count where pts[i].0 >= t {
            let (t0, h0) = pts[i - 1], (t1, h1) = pts[i]
            return t1 == t0 ? h1 : h0 + (h1 - h0) * (t - t0) / (t1 - t0)
        }
        return 0
    }
    /// Height past the curve's end too: back at takeoff height it keeps falling (onto lower
    /// ground, or into a pit) under gravity (~5.5 screen heights/s², measured in the Bonus Stage).
    func heightFalling(at t: Double) -> Double {
        guard let last = pts.last, t >= last.0, pts.count >= 2 else { return height(at: t) }
        let a = pts[pts.count - 2], b = last
        let v0 = max(0.8, (a.1 - b.1) / max(0.01, b.0 - a.0))
        let dt = t - last.0
        return -(v0 * dt + 0.5 * 5.5 * dt * dt)
    }
    var fallSpeedAtEnd: Double {   // screen heights/s, downwards
        guard pts.count >= 2 else { return 0.8 }
        let a = pts[pts.count - 2], b = pts[pts.count - 1]
        return max(0.8, (a.1 - b.1) / max(0.01, b.0 - a.0))
    }
    // Time window during which the feet are between lo and hi.
    func window(lo: Double, hi: Double) -> (Double, Double)? {
        var first: Double?, lastT: Double?
        var t = 0.0
        while t < air { let h = height(at: t); if h >= lo && h <= hi { if first == nil { first = t }; lastT = t }; t += 0.01 }
        guard let a = first, let b = lastT else { return nil }
        return (a, b)
    }
}

// ══════════════════════════ window + capture ══════════════════════════
struct Win { let id: CGWindowID; let rect: CGRect }

func findWindow() -> Win? {
    // iPad: a stand-in "window" the size of the stream's frames, so positions in it are
    // frame pixels; wdaTouch maps them to the iPad's points.
    if IPAD {
        guard wdaSession() != nil, ipadStream.start(), let sz = ipadStream.frameSize else { return nil }
        return Win(id: 0, rect: CGRect(x: 0, y: 0, width: sz.w, height: sz.h))
    }
    // Android: the emulator's window, captured even behind other windows; touches go over adb
    if ANDROID != nil { guard androidTouch.ready() else { return nil }; return emulatorWindow() }
    guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                               kCGNullWindowID) as? [[String: Any]] else { return nil }
    var best: Win?
    for w in raw {
        let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
        guard owner.contains("iPhone Mirroring") || owner.contains("ScreenContinuity"),
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let x = b["X"] as? Double, let y = b["Y"] as? Double,
              let ww = b["Width"] as? Double, let hh = b["Height"] as? Double,
              let id = w[kCGWindowNumber as String] as? Int, ww > 200, hh > 200 else { continue }
        if best == nil || ww * hh > best!.rect.width * best!.rect.height {
            best = Win(id: CGWindowID(id), rect: CGRect(x: x, y: y, width: ww, height: hh))
        }
    }
    return best
}

struct Img {
    let px: [UInt8]; let w: Int; let h: Int
    @inline(__always) func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        let o = (y * w + x) * 4
        return (Int(px[o]), Int(px[o + 1]), Int(px[o + 2]))
    }
}

func rgbaImg(_ img: CGImage) -> Img? {
    let w = img.width, h = img.height
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return Img(px: buf, w: w, h: h)
}

func loadPNG(_ path: String) -> Img? {
    // (also the iPad's recorded JPEGs, which need their EXIF rotation applied)
    let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                 kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 4096]
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
    return rgbaImg(img)
}

/// A PNG at its full size (loadPNG caps the longer side at 4096 px; a stitched stage map is wider)
func loadPNGFull(_ path: String) -> Img? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
          let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    return rgbaImg(img)
}

func savePNG(_ im: Img, _ path: String) {
    var buf = im.px
    guard let ctx = CGContext(data: &buf, width: im.w, height: im.h, bitsPerComponent: 8, bytesPerRow: im.w * 4,
                              space: CGColorSpaceCreateDeviceRGB(),
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let cg = ctx.makeImage(),
          let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL,
                                                  UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(d, cg, nil); CGImageDestinationFinalize(d)
}

// ScreenCaptureKit single-frame capture, ~30-50 ms.
var sck: (key: String, filter: SCContentFilter, conf: SCStreamConfiguration)?
var androidCrop: CGRect?          // the emulator's display in the window capture (pixels)
var lastCropProbe = Date.distantPast

/// The emulator window as a continuous ScreenCaptureKit stream (30 fps at most). A one-shot
/// screenshot per frame cost macOS's privacy services (tccd, syspolicyd, trustd) about half a core
/// on top of WindowServer, measured 2026-11-24; a stream pays those checks once.
final class WinStream: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?, conf: SCStreamConfiguration?, fps = 0
    private(set) var key = ""
    private let cond = NSCondition()
    private var latest: CGImage?, seq = 0, taken = 0
    private let ci = CIContext(options: [.useSoftwareRenderer: false])
    private let q = DispatchQueue(label: "isb.winstream")
    var failed = false

    func start(_ f: SCContentFilter, _ c: SCStreamConfiguration, key k: String) {
        stop()
        fps = wantFps
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        c.pixelFormat = kCVPixelFormatType_32BGRA
        c.queueDepth = 4
        let s = SCStream(filter: f, configuration: c, delegate: self)
        do { try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q) } catch { failed = true; return }
        let sem = DispatchSemaphore(value: 0)
        var err: Error?
        s.startCapture { e in err = e; sem.signal() }
        _ = sem.wait(timeout: .now() + 3)
        if err != nil { failed = true; return }
        stream = s; conf = c; key = k; failed = false
    }
    func setFps(_ n: Int) {
        guard n != fps, let s = stream, let c = conf else { return }
        fps = n; c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(n))
        s.updateConfiguration(c) { _ in }
        log("capture: \(n) frames/s")
    }
    func stop() {
        if let s = stream { let sem = DispatchSemaphore(value: 0); s.stopCapture { _ in sem.signal() }; _ = sem.wait(timeout: .now() + 2) }
        stream = nil; key = ""
        cond.lock(); latest = nil; cond.unlock()
    }
    func stream(_ s: SCStream, didStopWithError error: Error) { failed = true; key = "" }
    func stream(_ s: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        if let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = att.first?[.status] as? Int, raw != SCFrameStatus.complete.rawValue { return }
        let im = CIImage(cvPixelBuffer: pb)
        guard let cg = ci.createCGImage(im, from: im.extent) else { return }
        cond.lock(); latest = cg; seq += 1; cond.broadcast(); cond.unlock()
    }
    /// The next frame not handed out yet (waits up to `wait` s for one; the game is always moving,
    /// so a frame that doesn't come means the picture hasn't changed: then the last one again).
    func next(wait: Double = 0.25) -> CGImage? {
        cond.lock(); defer { cond.unlock() }
        let until = Date().addingTimeInterval(wait)
        while seq == taken && cond.wait(until: until) {}
        taken = seq
        return latest
    }
}
let winStream = WinStream()
/// Frames per second asked of the stream: 15 for the run (spam needs none, giants and parked boxes
/// are slow), 30 through a Bonus Stage, where jumps over pits are timed tighter.
var wantFps = 15
var resizeKey = "", resizeSince = Date.distantPast
func capture(_ win: Win) -> Img? {
    if IPAD { return ipadStream.next() }
    let key = "\(win.id) \(win.rect.width)x\(win.rect.height)"
    // while the emulator window is being resized, its frames show odd in-between layouts that put the
    // display in the wrong place (taps then land beside buttons): wait for its size to hold still
    if ANDROID != nil, let k = sck?.key, k != key {
        if resizeKey != key { resizeKey = key; resizeSince = Date() }
        if Date().timeIntervalSince(resizeSince) < 0.8 { return nil }
    }
    let sem = DispatchSemaphore(value: 0)
    var out: CGImage?
    Task.detached {
        defer { sem.signal() }
        // (the display measured once per window size went wrong once, 11:52: the whole window, toolbar too,
        // probably caught while the window was being restored. Every taps then landed off by up to 4% and
        // the Chest Hunt's Close was missed for 40 minutes. Measured again every 30 s.)
        if ANDROID != nil, let sc = sck, sc.key == key, Date().timeIntervalSince(lastCropProbe) > 30 {
            lastCropProbe = Date()
            if let probe = try? await SCScreenshotManager.captureImage(contentFilter: sc.filter, configuration: sc.conf), let im = rgbaImg(probe),
               let r = emulatorDisplayRect(im, pxPerPt: Double(im.w) / Double(sc.filter.contentRect.width)),
               let old = androidCrop, abs(old.width - r.width) > 4 || abs(old.minY - r.minY) > 4 || abs(old.minX - r.minX) > 4 {
                log(String(format: "android: display measured again: (%.0f,%.0f) %.0fx%.0f px, was %.0fx%.0f", r.minX, r.minY, r.width, r.height, old.width, old.height))
                androidCrop = r
            }
        }
        if sck?.key != key {
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let w = content.windows.first(where: { $0.windowID == win.id }) else { sck = nil; return }
            let f = SCContentFilter(desktopIndependentWindow: w)
            let c = SCStreamConfiguration()
            c.width = Int(f.contentRect.width * CGFloat(f.pointPixelScale))
            c.height = Int(f.contentRect.height * CGFloat(f.pointPixelScale))
            c.showsCursor = false
            if ANDROID != nil {
                // the emulator's window holds a title bar, the toolbar and margins around the display:
                // find the display on one capture; each frame is then cropped to it and scaled to the
                // display's own size (1180x820: the iPad stream's frame size). One pixel per point when
                // the window is at least as wide as the display, else full Retina so a small window isn't upscaled blurry
                // (ISB_ANDROID_RETINA=0/1 forces it)
                let retina = ProcessInfo.processInfo.environment["ISB_ANDROID_RETINA"].map { $0 != "0" } ?? (Double(f.contentRect.width) < 0.95 * Double(max(androidTouch.screen.w, androidTouch.screen.h, 1180)))
                if !retina { c.width = Int(f.contentRect.width); c.height = Int(f.contentRect.height) }
                guard let probe = try? await SCScreenshotManager.captureImage(contentFilter: f, configuration: c),
                      let im = rgbaImg(probe) else { sck = nil; return }
                if let p = ProcessInfo.processInfo.environment["ISB_ANDROID_PROBE"] { savePNG(im, p) }
                guard let r = emulatorDisplayRect(im, pxPerPt: Double(im.w) / Double(f.contentRect.width)) else {
                    log("android: no display found in a \(im.w)x\(im.h) capture (saved to probe.png)"); savePNG(im, "\(ROOT)/probe.png")
                    sck = nil; return }
                androidCrop = r; lastCropProbe = Date()
                log(String(format: "android: display at (%.0f,%.0f) %.0fx%.0f px in a %dx%d capture of the emulator window (%.2f px/pt)", r.minX, r.minY, r.width, r.height, im.w, im.h, Double(im.w) / Double(f.contentRect.width)))
            }
            sck = (key, f, c)
        }
        if ANDROID == nil || ProcessInfo.processInfo.environment["ISB_ANDROID_SHOTS"] != nil {
            out = try? await SCScreenshotManager.captureImage(contentFilter: sck!.filter, configuration: sck!.conf)
        }
    }
    // (a capture can hang for good, e.g. while another process captures the same window: drop it)
    if sem.wait(timeout: .now() + 2) == .timedOut { log("capture: no frame in 2 s, retrying"); sck = nil; return nil }
    if ANDROID != nil && ProcessInfo.processInfo.environment["ISB_ANDROID_SHOTS"] == nil, let sc = sck {
        // the stream (started once per window size; ISB_ANDROID_SHOTS=1 goes back to a screenshot per frame)
        if winStream.key != sc.key || winStream.failed {
            winStream.start(sc.filter, sc.conf, key: sc.key)
            if winStream.failed { log("capture: the stream didn't start, retrying"); sck = nil; return nil }
        }
        winStream.setFps(wantFps)
        out = winStream.next()
    }
    guard let cg = out else { sck = nil; return nil }
    if ANDROID != nil, let r = androidCrop, let part = cg.cropping(to: r) {
        let scr = androidTouch.screen
        let w = scr.w > 0 ? max(scr.w, scr.h) : Int(r.width), h = scr.w > 0 ? min(scr.w, scr.h) : Int(r.height)
        var buf = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .low
        ctx.draw(part, in: CGRect(x: 0, y: 0, width: w, height: h))
        return Img(px: buf, w: w, h: h)
    }
    return rgbaImg(cg)
}

/// The emulator's display inside a 1-px-per-point capture of its window: below the macOS title bar
/// (uniform rows at the top), above the black band at the bottom, starting at the left edge, as wide
/// as the display's shape says (the toolbar sits to its right).
func emulatorDisplayRect(_ im: Img, pxPerPt: Double = 0) -> CGRect? {
    let cols = stride(from: im.w / 20, to: im.w * 3 / 5, by: max(1, im.w / 40)).map { $0 }
    // title bar: dark grey rows (its title text spoils a few columns). The frame may also hold the
    // side toolbar, scaled in, so the display's width comes from its height, not the capture's width
    func grey(_ c: (Int, Int, Int)) -> Bool { max(c.0, c.1, c.2) < 110 && max(c.0, c.1, c.2) - min(c.0, c.1, c.2) < 14 }
    let tcols = stride(from: im.w / 30, to: im.w / 4, by: max(1, im.w / 80)).map { $0 }   // left of the title
    var top = 0
    for y in 3..<min(im.h / 4, 120) {   // (row 0-2: the window's light edge)
        let same = tcols.filter { grey(im.rgb($0, y)) }.count
        if same * 3 < tcols.count * 2 { top = y; break }
    }
    // the title bar is a fixed height in points (26.5 pt, measured 2026-11-24). A popup dims the game's
    // top rows to the same grey, which pushed `top` 46 px too low: trust the measured height instead
    if pxPerPt > 0 {
        let expect = Int((26.5 * pxPerPt).rounded())
        if abs(top - expect) > max(3, expect / 12) { top = expect }
    }
    var bottom = im.h
    for y in stride(from: im.h - 1, to: im.h / 2, by: -1) {
        if cols.contains(where: { let c = im.rgb($0, y); return max(c.0, c.1, c.2) > 8 }) { bottom = y + 1; break }
    }
    let scr = androidTouch.screen
    let aspect = scr.w > 0 ? Double(max(scr.w, scr.h)) / Double(min(scr.w, scr.h)) : 1180.0 / 820.0
    let h = Double(bottom - top), w = min(Double(im.w), (h * aspect).rounded(.down))
    guard h > 100 else { return nil }
    // the toolbar's left edge, when it's in the window: light grey columns, the same top to bottom. With no
    // black band under the display (13:04) the height above came out the window's, and the width with it,
    // toolbar included: every tap then landed up to 4% off. The edge gives the width directly.
    if let tb = toolbarLeft(im, top: top), Double(tb) < w - 4 { return CGRect(x: 0, y: Double(top), width: Double(tb), height: Double(tb) / aspect) }
    return CGRect(x: 0, y: Double(top), width: w, height: w / aspect)
}
/// The left edge of the emulator's toolbar strip in a capture of its window (nil if none at the right).
func toolbarLeft(_ im: Img, top: Int) -> Int? {
    func light(_ x: Int) -> Bool {
        var n = 0, k = 0
        for y in stride(from: top + 10, to: min(im.h, top + (im.h - top) * 3 / 4), by: 6) {
            let (r, g, b) = im.rgb(x, y); k += 1
            if min(r, g, b) > 200 && max(r, g, b) - min(r, g, b) < 20 { n += 1 }
        }
        return k > 0 && n * 10 >= k * 7
    }
    var x = im.w - 3, found = false
    while x > im.w * 3 / 4 {
        if light(x) { found = true } else if found { return x + 1 }
        x -= 1
    }
    return nil
}

// ══════════════════════════ iPad (WebDriverAgent) ══════════════════════════
func wda(_ method: String, _ path: String, _ body: [String: Any]? = nil, timeout: Double = 5) -> [String: Any]? {
    guard let base = WDA, let url = URL(string: base + path) else { return nil }
    var req = URLRequest(url: url, timeoutInterval: timeout)
    req.httpMethod = method
    if let b = body {
        req.httpBody = try? JSONSerialization.data(withJSONObject: b)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let sem = DispatchSemaphore(value: 0)
    var out: [String: Any]?
    URLSession.shared.dataTask(with: req) { d, _, _ in
        out = d.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        sem.signal()
    }.resume()
    sem.wait()
    return out
}

// A session (touches need one) and the screen size in points, which touch
// coordinates are in. Made again whenever a call fails (WDA restarted).
var wdaSid: String?
var wdaSize = (w: 0.0, h: 0.0)
let wdaLock = NSLock()

func wdaSession() -> String? {
    wdaLock.lock(); defer { wdaLock.unlock() }
    if let s = wdaSid { return s }
    // a game never goes idle, so don't let XCTest wait for quiet before each touch
    let caps: [String: Any] = ["shouldWaitForQuiescence": false, "waitForIdleTimeout": 0]
    guard let r = wda("POST", "/session", ["capabilities": ["alwaysMatch": caps]]),
          let v = r["value"] as? [String: Any], let sid = (v["sessionId"] as? String) ?? (r["sessionId"] as? String),
          let sz = wda("GET", "/session/\(sid)/window/size")?["value"] as? [String: Any],
          let w = sz["width"] as? Double, let h = sz["height"] as? Double else { return nil }
    // the MJPEG stream at half the pixels (still plenty for pixel art), 30 fps: at 60 the bot can't
    // keep up and frames queue in the socket until the picture is minutes old (2026-11-23)
    _ = wda("POST", "/session/\(sid)/appium/settings",
            ["settings": ["waitForIdleTimeout": 0, "animationCoolOffTimeout": 0, "mjpegServerFramerate": 30,
                          "mjpegScalingFactor": 50, "mjpegServerScreenshotQuality": 70]])
    wdaSid = sid; wdaSize = (w, h)
    log("iPad session: screen \(Int(w))x\(Int(h)) points")
    return sid
}

// WebDriverAgent's touch runs at one of two speeds and switches between them every few minutes
// (measured 2026-11-10, bot paused: a 40 ms /actions tap returns in ~355 ms fast, ~577 ms slow, with
// almost no jitter; a fresh session is just as slow, and the video stream's lag doesn't change). The
// slow mode also lands the touch ~0.22 s later. So the call's own time past its holds says which mode
// the link is in after every tap, long before a liftoff could.
var linkSlow = false
var linkExcessMs = 0.0
func noteTouchTime(_ ms: Double, heldMs: Double) {
    let ex = ms - heldMs
    guard ex > 150, ex < 1500 else { return }       // outside both levels: a hiccup, not a mode
    linkExcessMs = ex
    let slow = linkSlow ? ex > 400 : ex > 450       // levels ~315 / ~535 ms: switch with some hysteresis
    if slow != linkSlow {
        linkSlow = slow
        log(String(format: "touch link: %@ (call %.0f ms past its holds)", slow ? "SLOW" : "fast", ex))
    }
}

/// One finger, in stream-frame pixels: press at the first point, glide through the rest
/// (`ms` per leg), hold `holdMs`, lift. Blocks until WDA has played it.
@discardableResult
func wdaTouch(_ pts: [(Double, Double)], ms: Double = 0, holdMs: Double = 50, then: (Double, Double)? = nil) -> Bool {
    guard let sid = wdaSession(), let fs = ipadStream.frameSize else { return false }
    let kx = wdaSize.w / fs.w, ky = wdaSize.h / fs.h
    func p(_ f: (Double, Double)) -> (Int, Int) { (Int(f.0 * kx), Int(f.1 * ky)) }
    let a = p(pts[0])
    var acts: [[String: Any]] = [["type": "pointerMove", "duration": 0, "x": a.0, "y": a.1],
                                 ["type": "pointerDown", "button": 0]]
    for f in pts.dropFirst() {
        let q = p(f)
        acts.append(["type": "pointerMove", "duration": Int(ms), "x": q.0, "y": q.1])
    }
    acts.append(["type": "pause", "duration": Int(holdMs)])
    acts.append(["type": "pointerUp", "button": 0])
    if let (gap, hold2) = then {   // a second press, timed by the iPad itself (no second round trip)
        acts.append(["type": "pause", "duration": Int(gap)])
        acts.append(["type": "pointerDown", "button": 0])
        acts.append(["type": "pause", "duration": Int(hold2)])
        acts.append(["type": "pointerUp", "button": 0])
    }
    let body: [String: Any] = ["actions": [["type": "pointer", "id": "finger",
                                            "parameters": ["pointerType": "touch"], "actions": acts]]]
    let sent = Date()
    let r = wda("POST", "/session/\(sid)/actions", body)
    if r != nil {
        let held = holdMs + ms * Double(pts.count - 1) + (then.map { $0.0 + $0.1 } ?? 0)
        noteTouchTime(Date().timeIntervalSince(sent) * 1000, heldMs: held)
    }
    if r == nil || (r?["value"] as? [String: Any])?["error"] != nil {
        wdaLock.lock(); wdaSid = nil; wdaLock.unlock()
        return false
    }
    return true
}

/// A whole run of presses in one gesture: (start ms from the first press, hold ms). The iPad times
/// the gaps itself, so only the gesture's start carries the link's delay.
@discardableResult
func wdaTouchSequence(_ pt: (Double, Double), _ presses: [(Double, Double)], first: (Double, Double)? = nil) -> Bool {
    guard let sid = wdaSession(), let fs = ipadStream.frameSize, !presses.isEmpty else { return false }
    let kx = wdaSize.w / fs.w, ky = wdaSize.h / fs.h
    let x = Int(pt.0 * kx), y = Int(pt.1 * ky)
    var acts: [[String: Any]] = []
    if let f = first {   // one press there first (the sprint button), in the same gesture: no extra round trip
        acts += [["type": "pointerMove", "duration": 0, "x": Int(f.0 * kx), "y": Int(f.1 * ky)],
                 ["type": "pointerDown", "button": 0], ["type": "pause", "duration": 40],
                 ["type": "pointerUp", "button": 0], ["type": "pause", "duration": 30]]
    }
    acts.append(["type": "pointerMove", "duration": 0, "x": x, "y": y])
    var end = 0.0
    for (k, (start, hold)) in presses.enumerated() {
        let gap = max(30, start - end)                  // the finger has to lift in between
        if end > 0 || start > 0 { acts.append(["type": "pause", "duration": Int(end == 0 ? start : gap)]) }
        if burstJitterPx > 0 && k > 0 {                 // each press a little left/right of the last (same-spot presses may merge)
            acts.append(["type": "pointerMove", "duration": 0, "x": x + (k % 2 == 1 ? burstJitterPx : -burstJitterPx), "y": y])
        }
        acts.append(["type": "pointerDown", "button": 0])
        acts.append(["type": "pause", "duration": Int(hold)])
        acts.append(["type": "pointerUp", "button": 0])
        end = (end == 0 ? start : end + gap) + hold
    }
    let body: [String: Any] = ["actions": [["type": "pointer", "id": "finger", "parameters": ["pointerType": "touch"], "actions": acts]]]
    let r = wda("POST", "/session/\(sid)/actions", body, timeout: end / 1000 + 10)
    if r == nil || (r?["value"] as? [String: Any])?["error"] != nil {   // a stale session (WDA restarted): make a new one next time
        wdaLock.lock(); wdaSid = nil; wdaLock.unlock()
        usleep(300_000)
        return false
    }
    return true
}
/// A tap held `holdMs`, through WDA's own touch-and-hold (about 200 ms quicker than /actions).
@discardableResult
func wdaTap(_ pt: (Double, Double), holdMs: Double) -> Bool {
    guard let sid = wdaSession(), let fs = ipadStream.frameSize else { return false }
    let x = pt.0 * wdaSize.w / fs.w, y = pt.1 * wdaSize.h / fs.h
    let r = wda("POST", "/session/\(sid)/wda/touchAndHold", ["x": x, "y": y, "duration": max(0.01, holdMs / 1000)])
    if r == nil || (r?["value"] as? [String: Any])?["error"] != nil {
        wdaLock.lock(); wdaSid = nil; wdaLock.unlock()
        return false
    }
    return true
}

// WDA's MJPEG stream (port 9100, through iproxy): ~25-30 frames a second, against
// ~7 for /screenshot. The newest JPEG is kept; next() waits for one newer than the
// last it returned and decodes it.
final class MJPEGStream: NSObject, URLSessionDataDelegate {
    private let lock = NSCondition()
    private var buf = Data()
    private var latest: Data?
    private var latestAt = Date()
    var lastArrival = Date()          // when the frame next() last handed out came off the stream
    private var seq = 0, taken = 0
    private var lastData = Date.distantPast
    private var task: URLSessionDataTask?
    private lazy var session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    private(set) var frameSize: (w: Double, h: Double)?
    var url: URL? {
        guard let b = WDA, var c = URLComponents(string: b) else { return nil }
        c.port = Int(ProcessInfo.processInfo.environment["ISB_MJPEG_PORT"] ?? "") ?? 9100
        c.path = "/"
        return c.url
    }

    /// Connect (or reconnect when it has gone quiet) and wait for the first frame.
    func start() -> Bool {
        lock.lock()
        let stale = Date().timeIntervalSince(lastData) > 2
        lock.unlock()
        if task == nil || stale {
            task?.cancel()
            guard let u = url else { return false }
            lock.lock(); buf = Data(); lastData = Date(); lock.unlock()
            task = session.dataTask(with: u)
            task!.resume()
        }
        if frameSize == nil, let im = next(timeout: 3) { frameSize = (Double(im.w), Double(im.h)) }
        return frameSize != nil
    }

    func urlSession(_ s: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        lastData = Date()
        buf.append(data)
        // frames are whole JPEGs between the multipart boundaries: SOI (FFD8) … EOI (FFD9)
        while let a = buf.range(of: Data([0xFF, 0xD8])),
              let b = buf.range(of: Data([0xFF, 0xD9]), in: a.upperBound..<buf.endIndex) {
            latest = buf.subdata(in: a.lowerBound..<b.upperBound); latestAt = Date()
            seq += 1
            buf.removeSubrange(buf.startIndex..<b.upperBound)
        }
        if buf.count > 4_000_000 { buf.removeAll() }
        lock.broadcast()
        lock.unlock()
    }
    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock(); lastData = .distantPast; lock.unlock()
    }

    var lastJPEG: Data?          // the frame next() last handed out, as it came (for recording Bonus Stages)
    /// The next new JPEG as it came off the stream (no decode), for recording.
    func nextJPEG(timeout: Double = 1) -> Data? {
        lock.lock(); defer { lock.unlock() }
        let deadline = Date().addingTimeInterval(timeout)
        while seq == taken { if !lock.wait(until: deadline) { break } }
        guard seq != taken else { return nil }
        taken = seq
        return latest
    }

    func next(timeout: Double = 1) -> Img? {
        lock.lock()
        let deadline = Date().addingTimeInterval(timeout)
        while seq == taken { if !lock.wait(until: deadline) { break } }
        guard seq != taken, let jpg = latest else { lock.unlock(); return nil }
        taken = seq
        lastJPEG = jpg; lastArrival = latestAt
        lock.unlock()
        // the frames are stored portrait with an EXIF rotation: apply it (~8 ms)
        let opts: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                     kCGImageSourceCreateThumbnailWithTransform: true,
                                     kCGImageSourceThumbnailMaxPixelSize: 4096]
        guard let src = CGImageSourceCreateWithData(jpg as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return rgbaImg(cg)
    }
}
let ipadStream = MJPEGStream()

// ══════════════════════════ Android (emulator) ══════════════════════════
// Touches go to the emulator's own console (TCP localhost:<port>, the port in the adb serial
// "emulator-5554"): `event send` puts multi-touch events straight into the virtual touch screen's
// kernel device, a few ms per command, each press a tap of its own. (Writing to /dev/input over adb
// is refused by SELinux on Android 35, and `adb shell input tap` starts a Java process per tap.)
// Positions are fractions of the game screen; the touch axes run 0-32767 across the display in its
// natural orientation (this AVD is made natively landscape, so no turning is needed).
let ADB: String = ProcessInfo.processInfo.environment["ISB_ADB"] ?? {
    for p in ["\(HOME)/Library/Android/sdk/platform-tools/adb", "/opt/homebrew/share/android-commandlinetools/platform-tools/adb",
              "/opt/homebrew/bin/adb"] where FileManager.default.isExecutableFile(atPath: p) { return p }
    return "adb"
}()

/// Run adb once and return its output (stdout), or nil if it failed.
func adb(_ args: [String], timeout: Double = 10) -> String? {
    let p = Process(); p.executableURL = URL(fileURLWithPath: ADB)
    p.arguments = (ANDROID.map { ["-s", $0] } ?? []) + args
    let out = Pipe(); p.standardOutput = out; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    var data = Data()
    let sem = DispatchSemaphore(value: 0)
    DispatchQueue.global().async { data = out.fileHandleForReading.readDataToEndOfFile(); sem.signal() }
    if sem.wait(timeout: .now() + timeout) == .timedOut { p.terminate(); return nil }
    p.waitUntilExit()
    return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
}

final class AndroidTouch {
    private var fd: Int32 = -1
    private let lock = NSLock()
    private(set) var screen = (w: 0, h: 0)     // the display in its natural orientation (pixels)
    private var trackingId = 1
    private var isDown = false
    var taps = 0                               // presses sent
    var port: UInt16 { UInt16(ANDROID.flatMap { $0.split(separator: "-").last.flatMap { Int($0) } } ?? 5554) }

    /// Connect to the console and authenticate (again after the emulator restarted).
    func ready() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if fd >= 0 { return true }
        let s = socket(AF_INET, SOCK_STREAM, 0); guard s >= 0 else { return false }
        var addr = sockaddr_in(); addr.sin_family = sa_family_t(AF_INET); addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { close(s); return false }
        var one: Int32 = 1; setsockopt(s, IPPROTO_TCP, TCP_NODELAY, &one, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: 2, tv_usec: 0); setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        fd = s
        _ = readUntilOK()                                    // the banner
        let token = (try? String(contentsOfFile: "\(HOME)/.emulator_console_auth_token", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard send("auth \(token)"), readUntilOK() else { log("android: emulator console auth failed (port \(port))"); close(fd); fd = -1; return false }
        if screen.w == 0, let sz = adb(["shell", "wm", "size"], timeout: 5) {
            let nums = sz.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
            if nums.count >= 2 { screen = (nums[nums.count - 2], nums[nums.count - 1]) }   // the override if there is one, else the physical size
        }
        log("android: emulator console on port \(port), display \(screen.w)x\(screen.h)")
        return true
    }
    private func send(_ cmd: String) -> Bool {
        let d = Array((cmd + "\r\n").utf8)
        let n = d.withUnsafeBufferPointer { write(fd, $0.baseAddress, $0.count) }
        return n == d.count
    }
    /// Read the console's reply up to its "OK" (or "KO: …"): one per command, so replies never pile up.
    private func readUntilOK() -> Bool {
        var acc = [UInt8](); var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { return false }
            acc += buf[0..<n]
            if let s = String(bytes: acc, encoding: .utf8) {
                if s.hasSuffix("OK\r\n") { return true }
                if s.contains("KO") && s.hasSuffix("\r\n") { log("android console: \(s.trimmingCharacters(in: .whitespacesAndNewlines))"); return false }
            }
        }
    }
    private func cmd(_ c: String) -> Bool {
        if fd < 0 { lock.unlock(); let r = ready(); lock.lock(); if !r { return false } }
        if send(c) && readUntilOK() { return true }
        close(fd); fd = -1; isDown = false              // a dead console (emulator restarted): reconnect next time
        return false
    }
    private func axes(_ f: (Double, Double)) -> (Int, Int) {
        let fx = min(1, max(0, f.0)), fy = min(1, max(0, f.1))
        if screen.h > screen.w { return (Int((1 - fy) * 32767), Int(fx * 32767)) }   // a portrait-natural screen turned to landscape
        return (Int(fx * 32767), Int(fy * 32767))
    }
    func down(_ f: (Double, Double)) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let (x, y) = axes(f)
        trackingId = trackingId % 60000 + 1
        isDown = true; taps += 1; noteTouch(f)
        return cmd("event send EV_ABS:ABS_MT_SLOT:0 EV_ABS:ABS_MT_TRACKING_ID:\(trackingId) EV_ABS:ABS_MT_POSITION_X:\(x) EV_ABS:ABS_MT_POSITION_Y:\(y) EV_ABS:ABS_MT_PRESSURE:50 EV_KEY:BTN_TOUCH:1 EV_SYN:0:0")
    }
    func move(_ f: (Double, Double)) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let (x, y) = axes(f)
        return cmd("event send EV_ABS:ABS_MT_POSITION_X:\(x) EV_ABS:ABS_MT_POSITION_Y:\(y) EV_SYN:0:0")
    }
    func up() -> Bool {
        lock.lock(); defer { lock.unlock() }
        isDown = false
        return cmd("event send EV_ABS:ABS_MT_TRACKING_ID:-1 EV_KEY:BTN_TOUCH:0 EV_SYN:0:0")
    }
    /// A tap: down, hold, up (blocks for the hold).
    @discardableResult
    func tap(_ f: (Double, Double), holdMs: Double) -> Bool {
        // one gesture at a time: the shop's presses (main thread) and the spam (tap queue) share the
        // one finger, and a spam tap landing between a press's down and up moved it off the buy button,
        // so the game cancelled the press (10 "buys" in a row with the button still green, 13:52)
        gesture.lock(); defer { gesture.unlock() }
        guard down(f) else { return false }
        usleep(UInt32(max(5, holdMs) * 1000))
        return up()
    }
    private let gesture = NSLock()
    /// A drag through the points, `ms` per leg, in ~16 ms steps.
    @discardableResult
    func drag(_ pts: [(Double, Double)], ms: Double, holdMs: Double = 30) -> Bool {
        gesture.lock(); defer { gesture.unlock() }
        guard let a = pts.first, down(a) else { return false }
        var p = a
        for q in pts.dropFirst() {
            let steps = max(1, Int(ms / 16))
            for i in 1...steps {
                let k = Double(i) / Double(steps)
                _ = move((p.0 + (q.0 - p.0) * k, p.1 + (q.1 - p.1) * k)); usleep(UInt32(ms * 1000) / UInt32(steps))
            }
            p = q
        }
        usleep(UInt32(holdMs * 1000))
        return up()
    }
}
let androidTouch = AndroidTouch()

// Only play while Idle Slayer is the emulator's front app: its taps would otherwise land on whatever
// is open (the Play Store, a system dialog). Checked over adb every 2 s on a background thread.
let ANDROID_GAME = ProcessInfo.processInfo.environment["ISB_ANDROID_PACKAGE"] ?? "com.pabloleban.IdleSlayer"
var androidFront: String? = nil          // package with input focus, nil until known
var androidFrontAt = Date.distantPast
let androidFrontLock = NSLock()
func androidGameInFront() -> Bool {
    androidFrontLock.lock()
    let stale = Date().timeIntervalSince(androidFrontAt) > 2, front = androidFront
    if stale { androidFrontAt = Date() }
    androidFrontLock.unlock()
    if stale {
        DispatchQueue.global().async {
            let out = adb(["shell", "dumpsys", "window"], timeout: 4) ?? ""
            // "mCurrentFocus=Window{… u0 com.pabloleban.IdleSlayer/com.unity3d.player.UnityPlayerActivity}"
            let line = out.split(separator: "\n").first { $0.contains("mCurrentFocus") }.map(String.init) ?? ""
            let pkg = line.split(separator: " ").last.map { String($0.split(separator: "/").first ?? "") } ?? ""
            androidFrontLock.lock(); androidFront = pkg.isEmpty ? "?" : pkg; androidFrontLock.unlock()
        }
    }
    return front == ANDROID_GAME
}

/// The emulator's window (owner qemu-system-*, title "Android Emulator - <avd>:<port>"): the largest one.
func emulatorWindow() -> Win? {
    guard let raw = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
    let port = ANDROID.flatMap { $0.split(separator: "-").last.map(String.init) } ?? ""
    var best: Win?, bestTitled = false
    for w in raw {
        let owner = (w[kCGWindowOwnerName as String] as? String) ?? ""
        let name = (w[kCGWindowName as String] as? String) ?? ""
        guard owner.hasPrefix("qemu-system") || name.hasPrefix("Android Emulator"),
              port.isEmpty || name.isEmpty || name.hasSuffix(":" + port),
              (w[kCGWindowLayer as String] as? Int) == 0,
              let b = w[kCGWindowBounds as String] as? [String: Any],
              let x = b["X"] as? Double, let y = b["Y"] as? Double,
              let ww = b["Width"] as? Double, let hh = b["Height"] as? Double,
              let id = w[kCGWindowNumber as String] as? Int, ww > 300, hh > 200 else { continue }
        // the titled window ("Android Emulator - slayer:5554") wins; the emulator also keeps untitled
        // helper windows (one 500x500), which beat a small main window on size alone
        let titled = name.hasPrefix("Android Emulator")
        if best == nil || (titled && !bestTitled) || (titled == bestTitled && ww * hh > best!.rect.width * best!.rect.height) {
            best = Win(id: CGWindowID(id), rect: CGRect(x: x, y: y, width: ww, height: hh)); bestTitled = titled
        }
    }
    return best
}

// The game screen inside the captured image: iPhone Mirroring draws the phone
// screen with black margins whose size depends on the window size.
struct Geo {
    let x: Int, y: Int, w: Int, h: Int
    @inline(__always) func px(_ f: Double) -> Int { x + Int(f * Double(w)) }
    @inline(__always) func py(_ f: Double) -> Int { y + Int(f * Double(h)) }
}
var geoCache: (key: String, geo: Geo)?
func findGeo(_ im: Img) -> Geo {
    // (on Android the capture is already cropped to the emulator's display: it is the game screen. A
    // frame read during boot or the title screen once gave 73x1 px, kept for the session, 12:01)
    if ANDROID != nil { return Geo(x: 0, y: 0, w: im.w, h: im.h) }
    let key = "\(im.w)x\(im.h)"
    if let g = geoCache, g.key == key { return g.geo }
    func lit(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = im.rgb(x, y); return max(r, g, b) > 12 }
    var top = 0, bot = im.h - 1, left = 0, right = im.w - 1
    // several probe lines, so a dark patch of scenery can't fool it
    let xs = [0.3, 0.5, 0.7].map { Int($0 * Double(im.w)) }, ys = [0.4, 0.5, 0.6].map { Int($0 * Double(im.h)) }
    top = xs.map { x in (0..<im.h).first { lit(x, $0) } ?? 0 }.min()!
    bot = xs.map { x in (0..<im.h).reversed().first { lit(x, $0) } ?? im.h - 1 }.max()!
    left = ys.map { y in (0..<im.w).first { lit($0, y) } ?? 0 }.min()!
    right = ys.map { y in (0..<im.w).reversed().first { lit($0, y) } ?? im.w - 1 }.max()!
    let g = Geo(x: left, y: top, w: max(1, right - left + 1), h: max(1, bot - top + 1))
    geoCache = (key, g)
    log("game screen \(g.w)x\(g.h) at (\(g.x),\(g.y)) in a \(im.w)x\(im.h) capture")
    return g
}

// Menus (the store, upgrades...) are drawn as neutral grey panels; the run's
// scenery is tinted. The store sits on the right, so the bot keeps playing beside
// it: `panelOpen` (left part covered, taps would hit a menu) stops tapping, and
// `rightPanelEdge` shortens the look-ahead to the store's left edge.
func greyShare(_ im: Img, _ g: Geo, x0: Double, x1: Double) -> Double {
    var n = 0, tot = 0
    var y = g.py(0.05)
    while y < g.py(0.95) {
        var x = g.px(x0)
        while x < g.px(x1) {
            let (r, gg, b) = im.rgb(x, y)
            if r > 45 && r < 120 && abs(r - gg) < 6 && abs(r - b) < 6 { n += 1 }
            tot += 1; x += 8
        }
        y += 8
    }
    return Double(n) / Double(max(1, tot))
}
// A popup over a dimmed game (achievement unlocked, …) with a red Close button: the game is
// paused until it's closed.
func popupClose(_ im: Img, _ g: Geo, _ cfg: Config) -> (Double, Double)? {
    func lum(_ fx: Double, _ fy: Double) -> Int { let (r, gg, b) = im.rgb(g.px(fx), g.py(fy)); return r + gg + b }
    // the game around the popup is dimmed
    guard [(0.05, 0.3), (0.95, 0.3), (0.05, 0.5), (0.95, 0.5), (0.2, 0.15), (0.8, 0.15)].allSatisfy({ lum($0.0, $0.1) < 180 }) else { return nil }
    // the red Close button: wherever it sits along the popup's lower part (in the middle on an
    // achievement, to the right of a green "watch a video" button on Second Wind). Never green.
    var rx = 0, ry = 0, rn = 0
    for y in stride(from: g.py(0.70), to: g.py(0.92), by: 3) {   // (the Chest Hunt result's Close sits at ~0.88)
        for x in stride(from: g.px(0.30), to: g.px(0.72), by: 3) {
            let (r, gg, b) = im.rgb(x, y); if r > 150 && gg < 50 && b < 50 { rx += x; ry += y; rn += 1 }
        }
    }
    guard rn >= 40 else { return nil }
    let fx = Double(rx / rn - g.x) / Double(g.w), fy = Double(ry / rn - g.y) / Double(g.h)
    // (the Ascension/Minions menu's own red X, at 0.442, further left while it slides in (the user's menu closed
    // as a popup, 10:15 12-07): in the dark castle, scenery and menu are as dark as a
    // popup's dimming, and the bot waited on the user's open menu twice a second, 10:42 12-07. A real popup dims that X.)
    if ANDROID != nil && fx < 0.475 && fy > 0.86 { return nil }
    return (fx, fy)
}

/// The shop panel on the right (upgrades / weapons list, opened by a stray tap on the bag button):
/// its light-grey "Buy all available" bar and the dark-red X square under it. The game keeps
/// running behind it, but it hides the right ~38% of the screen, where coins and monsters come in,
/// and `panelOpen` (grey on the left half) never saw it. Returns where to tap to close it.
/// How much lower the game's bottom-anchored UI sits (fraction of the height): the iPad keeps a
/// strip free for its home indicator; the emulator's Android doesn't, so the sprint button, the bag
/// and the whole shop panel are 24 px (of 820) lower there.
let BOTTOM_DY = ANDROID != nil ? 0.029 : 0.0
/// A list tab of the shop (Equipment, Upgrades…) is showing: its grey "Buy all available" bar.
/// (The "more" tab, with paid buttons and outside links, has none.) Only buy when this holds.
func shopListShowing(_ im: Img, _ g: Geo) -> Bool {
    // Upgrades-style tabs: a light-grey (~168) "Buy all available" bar; its text covers the middle
    // rows, so count rows that are mostly grey. Equipment: a dark (~38) "Buy 1/10/50/Max" bar with
    // white number boxes. The "more" tab (paid buttons, outside links) has neither.
    var greyRows = 0, darkRows = 0
    for y in stride(from: 0.775 + BOTTOM_DY, to: 0.865 + BOTTOM_DY, by: 0.005) {
        var grey = 0, dark = 0, white = 0, box = 0
        for i in 0..<16 {
            let (r, gg, b) = im.rgb(g.px(0.66 + 0.019 * Double(i)), g.py(y))
            let lo = min(r, gg, b), hi = max(r, gg, b)
            if lo > 140 && hi < 215 && hi - lo < 20 { grey += 1 }
            if lo >= 28 && hi <= 48 && hi - lo < 6 { dark += 1 }
            if lo > 240 { white += 1 }
            if lo >= 125 && hi <= 150 && hi - lo < 6 { box += 1 }
        }
        if grey >= 11 { greyRows += 1 }
        if dark >= 3 && box >= 3 && dark + box + white >= 12 { darkRows += 1 }
    }
    return greyRows >= 3 || darkRows >= 3
}
func shopPanelClose(_ im: Img, _ g: Geo) -> (Double, Double)? {
    // the shop's bottom bar, on every tab (the "more" tab has no "Buy all available" bar, so that
    // can't be the sign): brown (~138,53,37) left of the icons' rows, and the red close X
    var brown = 0, tot = 0
    for y in [0.865 + BOTTOM_DY, 0.935 + BOTTOM_DY] {
        for i in 0..<12 {
            let (r, gg, b) = im.rgb(g.px(0.645 + 0.017 * Double(i)), g.py(y))
            if r >= 85 && r <= 165 && gg >= 30 && gg <= 70 && b >= 18 && b <= 55 && r > 2 * gg { brown += 1 }
            tot += 1
        }
    }
    // or the multiplier bar (Buy | 1 | 10 | 50 | Max: grey and white boxes) over the red X: the tab icons pulse
    // when something is affordable, the brown test missed the open shop for up to 50 s, and the rooms' walking
    // taps landed in it (an item's stats popup opened, 15:39, 12-06)
    var light = 0, lt = 0
    for y in [0.825, 0.835, 0.845] {
        for x in stride(from: 0.745, to: 0.975, by: 0.006) {
            let (r, gg, b) = im.rgb(g.px(x), g.py(y + BOTTOM_DY - 0.029 + 0.029))
            if min(r, gg, b) > 120 && max(r, gg, b) - min(r, gg, b) < 25 { light += 1 }
            lt += 1
        }
    }
    guard Double(brown) / Double(tot) > 0.6 || Double(light) / Double(lt) > 0.55 else { return nil }
    var red = 0, rt = 0
    for y in stride(from: 0.865 + BOTTOM_DY, to: 0.94 + BOTTOM_DY, by: 0.012) {
        for x in stride(from: 0.93, to: 0.985, by: 0.008) {
            let (r, gg, b) = im.rgb(g.px(x), g.py(y))
            if r > 120 && gg < 50 && b < 50 { red += 1 }
            rt += 1
        }
    }
    return Double(red) / Double(rt) > 0.3 ? (0.955, 0.90 + BOTTOM_DY) : nil
}

/// The panel behind the top-left blue icon (Minions, Ascension and its other tabs) on screen: its brown
/// tab bar along the bottom left and its red X at ~0.44. (ascensionPanelOpen knows the Minions tab only,
/// and the grey test missed the Ascension tab on some frames: with it open, 11:49, the bot took the
/// hidden sprint button for the rooms and a Bonus Stage, and walked the rooms with taps inside it.)
func leftPanelBar(_ im: Img, _ g: Geo) -> Bool {
    var brown = 0, tot = 0
    for y in [0.875 + BOTTOM_DY, 0.955 + BOTTOM_DY] {
        for i in 0..<14 {
            let (r, gg, b) = im.rgb(g.px(0.02 + 0.026 * Double(i)), g.py(y))
            if r >= 85 && r <= 165 && gg >= 30 && gg <= 70 && b >= 18 && b <= 55 && r > 2 * gg { brown += 1 }
            tot += 1
        }
    }
    guard Double(brown) / Double(tot) > 0.6 else { return false }
    var red = 0, rt = 0
    for y in stride(from: 0.875 + BOTTOM_DY, to: 0.955 + BOTTOM_DY, by: 0.012) {
        for x in stride(from: 0.40, to: 0.48, by: 0.008) {
            let (r, gg, b) = im.rgb(g.px(x), g.py(y))
            if r > 140 && gg < 45 && b < 45 { red += 1 }
            rt += 1
        }
    }
    return Double(red) / Double(rt) > 0.3
}

func panelOpen(_ im: Img, _ g: Geo, _ cfg: Config) -> Bool {
    greyShare(im, g, x0: 0.02, x1: 0.55) > cfg.panelGreyMax
}
// Left edge (fraction) of a panel covering the right side, or nil: the leftmost
// 2% strip that is mostly grey, less a margin for the panel's frame.
/// Right edge (fraction) of a panel covering the left side (the menus behind the top-left icons), or
/// nil: the rightmost column below `below` (the shop's edge, when it's open too) whose grey share (the
/// panels' list rows) passes 0.25.
func leftPanelRight(_ im: Img, _ g: Geo, below: Double = 0.66) -> Double? {
    var f = below - 0.02
    while f >= 0.10 {
        if greyShare(im, g, x0: f, x1: f + 0.02) > 0.25 { return f + 0.02 }
        f -= 0.02
    }
    return nil
}
/// Where to tap to play while the user has a menu or the shop open: the middle of the game strip left
/// free between the panels, at the usual height, kept clear of each panel; nil when the strip is too
/// narrow (nowhere safe to tap). (The user, 12-01: "with both the menu and the shop, it
/// can keep tapping, as long as its not hitting the open menu"; a tap outside the shop doesn't close it.)
func freePlayTap(_ im: Img, _ g: Geo, _ cfg: Config, left: Bool, right: Bool) -> (Double, Double)? {
    let re = right ? (rightPanelEdge(im, g, cfg) ?? 0.58) : 1.0
    // (the Minions/Ascension panel ends at ~0.50, its X at 0.442, but its purple buttons right of the
    // grey rows read as 0.36: so 0.50 at least. rightPanelEdge already keeps 0.04 off the shop.)
    let l = left ? max(leftPanelRight(im, g, below: min(0.66, re)) ?? 0, 0.50) + 0.03 : 0.0
    let r = right ? re : 1.0
    if l <= cfg.tapX && cfg.tapX <= r { return (cfg.tapX, cfg.tapY) }
    return r - l >= 0.04 ? ((l + r) / 2, cfg.tapY) : nil
}
var playTapOverride: (Double, Double)?        // set while the user has a panel open: taps go here
var userLeftPanel = false, userShop = false, lastUserPanel = ""   // the user's menu / shop on screen this frame
var userPanelOpen: Bool { userLeftPanel || userShop }

func rightPanelEdge(_ im: Img, _ g: Geo, _ cfg: Config) -> Double? {
    guard greyShare(im, g, x0: 0.6, x1: 0.98) > cfg.panelGreyMax else { return nil }
    var f = 0.40
    while f < 0.96 {
        if greyShare(im, g, x0: f, x1: f + 0.02) > 0.25 { return max(0.35, f - 0.04) }
        f += 0.02
    }
    return nil
}

// ══════════════════════════ input ══════════════════════════
func frontOwner() -> String? {
    guard let ws = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in ws where (w[kCGWindowLayer as String] as? Int) == 0 {
        return w[kCGWindowOwnerName as String] as? String
    }
    return nil
}
func mirroringInFront() -> Bool {
    if TOUCH { return true }
    guard let o = frontOwner() else { return false }
    return o.contains("iPhone Mirroring") || o.contains("ScreenContinuity")
}

// Taps run on their own queue so a held tap doesn't stall the vision loop.
//
// iPhone Mirroring only takes clicks while it is the active app. If you're using
// another app, each tap borrows focus and the cursor for a moment (well under a
// second) and then hands both straight back, so you can keep working while it plays.
let tapQueue = DispatchQueue(label: "isb.tap")
var tapBusyUntil = Date.distantPast    // the iPad's touch line is taken until then (a hold plus ~0.35 s)
var lastOwnInput = Date.distantPast
// the bot's last touch in the bottom-right corner (the bag button, the shop's tabs and X): a shop that
// shows up within a few seconds of one is the bot's (a stray tap or a round cut short) and is closed;
// any other shop is the user's and left open, like the top-left menu
var lastShopAreaTouch = Date.distantPast
func noteTouch(_ f: (Double, Double)) { if f.0 > 0.55 && f.1 > 0.7 { lastShopAreaTouch = Date() } }
var shopOpenMine: Bool?                       // the shop on screen: opened by the bot? (nil: not showing)
var userShopSeenAt = Date.distantPast          // the user's shop last read on screen
let MIRROR_ID = "com.apple.ScreenContinuity"

func frontApp() -> NSRunningApplication? {
    guard let ws = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                              kCGNullWindowID) as? [[String: Any]] else { return nil }
    for w in ws where (w[kCGWindowLayer as String] as? Int) == 0 {
        if let pid = w[kCGWindowOwnerPID as String] as? Int { return NSRunningApplication(processIdentifier: pid_t(pid)) }
    }
    return nil
}
// Bring an app forward. NSRunningApplication.activate blocks for about a second when
// called off the main thread (the tap queue), so go through LaunchServices instead (~35 ms).
func activateApp(_ bundleID: String, wait: Bool = false) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-b", bundleID]
    try? p.run()
    if wait { p.waitUntilExit() }
}

// You're typing or holding the mouse button: don't yank focus away mid-action.
func userBusy() -> Bool {
    if TOUCH { return false }   // the iPad / emulator doesn't share your mouse or keyboard
    let typing = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .keyDown) < 0.35
    let dragging = CGEventSource.buttonState(.combinedSessionState, button: .left)
    return typing || dragging
}

func tap(_ win: Win, _ cfg: Config, _ g: Geo, imgW: Int, holdMs: Double? = nil, at f: (Double, Double)? = nil, then: (Double, Double)? = nil, afterMs: Double = 0, sequence: [(Double, Double)]? = nil, sequenceFirst: (Double, Double)? = nil) {
    let k = win.rect.width / Double(imgW)          // image pixels → screen points
    let (fx, fy) = f ?? playTapOverride ?? (cfg.tapX, cfg.tapY)
    let pt = CGPoint(x: win.rect.minX + Double(g.px(fx)) * k, y: win.rect.minY + Double(g.py(fy)) * k)
    let hold = UInt32(max(10, holdMs ?? cfg.holdMs) * 1000)
    let settle = UInt32(max(0, cfg.focusSettleMs) * 1000)
    lastOwnInput = Date().addingTimeInterval(Double(hold) / 1e6 + 0.05)
    if ANDROID != nil {   // real touches on the emulator, each its own tap, landing within a few ms
        let gf = f ?? playTapOverride ?? (cfg.tapX, cfg.tapY)
        let holdMsV = Double(hold) / 1000
        let total = (sequence.map { ($0.last.map { $0.0 + $0.1 } ?? 0) } ?? holdMsV) + (then.map { $0.0 + $0.1 } ?? 0)
        tapBusyUntil = max(tapBusyUntil, Date().addingTimeInterval(afterMs / 1000)).addingTimeInterval(total / 1000 + 0.01)
        tapQueue.asyncAfter(deadline: .now() + afterMs / 1000) {
            if let sf = sequenceFirst { androidTouch.tap(sf, holdMs: 40); usleep(30_000) }
            if let seq = sequence {
                let t0 = Date()
                for (start, h) in seq {
                    let wait = start / 1000 - Date().timeIntervalSince(t0)
                    if wait > 0 { usleep(UInt32(wait * 1e6)) }
                    androidTouch.tap(gf, holdMs: h)
                }
            } else {
                androidTouch.tap(gf, holdMs: holdMsV)
                if let (gap, h2) = then { usleep(UInt32(gap * 1000)); androidTouch.tap(gf, holdMs: h2) }
            }
        }
        return
    }
    if IPAD {   // no focus to borrow: the touch goes straight to the iPad
        let busy = Double(hold) / 1e6 + (then.map { ($0.0 + $0.1) / 1000 } ?? 0) + 0.65   // (a WebDriverAgent touch call can take ~0.65 s past its hold)
        tapBusyUntil = max(tapBusyUntil, Date().addingTimeInterval(afterMs / 1000)).addingTimeInterval(busy)
        if let seq = sequence {
            let total = (seq.last.map { $0.0 + $0.1 } ?? 0) / 1000
            // busy until WDA actually returns (its overhead is ~1 s and varies), so bursts go back to back without queueing up
            tapBusyUntil = Date().addingTimeInterval(afterMs / 1000 + total + 5)
            tapQueue.asyncAfter(deadline: .now() + afterMs / 1000) {
                let first = sequenceFirst.map { (win.rect.minX + Double(g.px($0.0)) * k, win.rect.minY + Double(g.py($0.1)) * k) }
                let t0 = Date()
                if wdaTouchSequence((pt.x, pt.y), seq, first: first) { noteBurstTime(Date().timeIntervalSince(t0), presses: seq.count + (first == nil ? 0 : 1), withSprint: first != nil) }
                tapBusyUntil = max(Date(), t0.addingTimeInterval(cfg.spamMinCycleSec))
            }
            return
        }
        if afterMs > 1 { tapQueue.asyncAfter(deadline: .now() + afterMs / 1000) { _ = wdaTouch([(pt.x, pt.y)], holdMs: Double(hold) / 1000, then: then) } }
        else { tapQueue.async { wdaTouch([(pt.x, pt.y)], holdMs: Double(hold) / 1000, then: then) } }
        return
    }
    tapQueue.async {
        let prevCursor = CGEvent(source: nil)?.location ?? pt
        let prevApp = frontApp()
        let borrowed = prevApp?.bundleIdentifier != MIRROR_ID
        let t0 = Date()
        var marks: [String] = []
        func mark(_ s: String) { marks.append(String(format: "%@ %.0f", s, Date().timeIntervalSince(t0) * 1000)) }
        if borrowed {
            guard cfg.borrowFocus, !userBusy() else { return }
            activateApp(MIRROR_ID)
            while frontApp()?.bundleIdentifier != MIRROR_ID && Date().timeIntervalSince(t0) < 0.3 { usleep(3000) }
            mark("front")
            usleep(settle)
        }
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt,
                mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(hold)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt,
                mouseButton: .left)?.post(tap: .cghidEventTap)
        mark("up")
        usleep(15_000)
        // put the cursor back, and the app you were using
        CGWarpMouseCursorPosition(prevCursor)
        CGAssociateMouseAndMouseCursorPosition(1)   // warping briefly freezes the mouse otherwise
        if borrowed, let app = prevApp {
            if let id = app.bundleIdentifier { activateApp(id) }
            let t1 = Date()
            while frontApp()?.processIdentifier != app.processIdentifier && Date().timeIntervalSince(t1) < 0.3 { usleep(3000) }
            mark("back")
            log("borrowed focus from \(app.localizedName ?? "?"): " + marks.joined(separator: ", ") + " ms")
        }
    }
}

// Scroll wheel over a point (lists in the store). Negative lines scroll the list down.
func scroll(_ win: Win, _ g: Geo, imgW: Int, at f: (Double, Double), lines: Int32) {
    let k = win.rect.width / Double(imgW)
    let pt = CGPoint(x: win.rect.minX + Double(g.px(f.0)) * k, y: win.rect.minY + Double(g.py(f.1)) * k)
    if ANDROID != nil { androidTouch.drag([f, (f.0, f.1 + Double(lines) * 0.05)], ms: 250); return }
    if IPAD {   // no scroll wheel on a touch screen: drag the list instead
        let dy = Double(lines) * 40
        wdaTouch([(pt.x, pt.y), (pt.x, pt.y + dy)], ms: 250, holdMs: 30); return
    }
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(50_000)
    let step: Int32 = lines < 0 ? -1 : 1
    for _ in 0..<abs(lines) {
        CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: step, wheel2: 0, wheel3: 0)?.post(tap: .cghidEventTap)
        usleep(20_000)
    }
}

// ══════════════════════════ vision ══════════════════════════
// Background palette: pixel-art scenes use a small set of exact colours. Every
// colour (5 bits per channel) gets the share of recent frames it appeared in;
// colours that show up in most frames are scenery, the rest are things passing by.
final class Palette {
    var presence = [Float](repeating: 0, count: 32768)
    // Colours seen at ground level *behind* the slayer while it stayed on the
    // ground: ground mobs die when they reach it, so whatever gets past is scenery
    // (hydrants, hedges, fences...). Counts frames, capped.
    var decor = [Float](repeating: 0, count: 32768)
    // Colours of confirmed kills: something reached the slayer on the floor and never came out
    // behind it, so it died, so it was a monster. These are never learned as scenery.
    var monster = [Float](repeating: 0, count: 32768)
    var frames = 0.0
    var mapId = 1
    init() {
        try? FileManager.default.createDirectory(atPath: MAPSDIR, withIntermediateDirectories: true)
        if let s = try? String(contentsOfFile: "\(MAPSDIR)/\(DEVICE)-current", encoding: .utf8), let id = Int(s.trimmingCharacters(in: .whitespacesAndNewlines)) {
            mapId = id
        } else if FileManager.default.fileExists(atPath: LEGACY_PALETTE), !FileManager.default.fileExists(atPath: mapFile(1)) {
            try? FileManager.default.moveItem(atPath: LEGACY_PALETTE, toPath: mapFile(1))   // the one map learned so far
        }
        if !load(mapFile(mapId)) { reset() }
    }
    @discardableResult
    func load(_ path: String) -> Bool {
        // (older files have no monster marks)
        if let d = FileManager.default.contents(atPath: path), d.count == 32768 * 8 + 8 || d.count == 32768 * 12 + 8 {
            let withMonsters = d.count == 32768 * 12 + 8
            d.withUnsafeBytes { p in
                frames = p.loadUnaligned(as: Double.self)
                for i in 0..<32768 {
                    presence[i] = p.loadUnaligned(fromByteOffset: 8 + i * 4, as: Float.self)
                    decor[i] = p.loadUnaligned(fromByteOffset: 8 + 32768 * 4 + i * 4, as: Float.self)
                    monster[i] = withMonsters ? p.loadUnaligned(fromByteOffset: 8 + 32768 * 8 + i * 4, as: Float.self) : 0
                }
            }
            return true
        }
        return false
    }
    /// Share of the scenery in this frame (sky and backdrop, left of any store panel) whose
    /// colours this palette knows as background. Low on a map it hasn't seen.
    func knownShare(_ im: Img, _ g: Geo, _ cfg: Config, lookTo: Double) -> Double {
        var n = 0, tot = 0
        var y = g.py(0.10)
        while y < g.py(cfg.airY1) {
            var x = g.px(0.05)
            while x < g.px(min(lookTo, 0.95)) {
                let (r, gg, b) = im.rgb(x, y)
                let bn = Palette.bin(r, gg, b)
                // only well-established scenery: a new map's colours become decor within a few frames
                if presence[bn] >= Float(cfg.paletteThreshold) || decor[bn] >= 50 { n += 1 }
                tot += 1; x += 8
            }
            y += 8
        }
        return Double(n) / Double(max(1, tot))
    }
    init(empty: Bool) {}
    func reset() { presence = [Float](repeating: 0, count: 32768); decor = presence; monster = presence; frames = 0 }
    func save() {
        if DRY { return }
        try? "\(mapId)".write(toFile: "\(MAPSDIR)/\(DEVICE)-current", atomically: true, encoding: .utf8)
        var d = Data(); var f = frames
        d.append(Data(bytes: &f, count: 8))
        presence.withUnsafeBytes { d.append(contentsOf: $0) }
        decor.withUnsafeBytes { d.append(contentsOf: $0) }
        monster.withUnsafeBytes { d.append(contentsOf: $0) }
        try? d.write(to: URL(fileURLWithPath: mapFile(mapId)))
    }
    func isMonster(_ bin: Int) -> Bool { monster[bin] >= 3 && decor[bin] < 2 }   // in three separate kills, and never seen behind the slayer
    func isDecor(_ bin: Int) -> Bool { decor[bin] >= 3 }   // scenery wins: a monster never passes behind the slayer
    func isAirDecor(_ bin: Int, _ cfg: Config) -> Bool { decor[bin] >= cfg.airDecorMin && !isMonster(bin) }
    // Every colour fades a little each time (half-life ~17 min of learning at 1/1500 a frame):
    // scenery keeps coming back and stays, while a monster's colours that slipped in once
    // (one it flew over) drop back out in a couple of minutes instead of hiding it for good.
    func learnDecor(_ bins: Set<Int>) {
        let keep: Float = 1 - 1 / 1500
        for i in 0..<decor.count where decor[i] > 0 { decor[i] *= keep }
        for b in bins where !isMonster(b) { decor[b] = min(1000, decor[b] + 1) }
    }
    @inline(__always) static func bin(_ r: Int, _ g: Int, _ b: Int) -> Int { ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3) }
    func isBackground(_ bin: Int, _ cfg: Config) -> Bool {
        frames < 30 || (presence[bin] >= Float(cfg.paletteThreshold) && !isMonster(bin))   // warm-up: everything is scenery
    }
    func update(_ seen: [Bool], _ cfg: Config) {
        frames += 1
        let a = Float(max(1.0 / frames, 1.0 / cfg.paletteWindowFrames))
        for i in 0..<32768 { presence[i] += a * ((seen[i] ? 1 : 0) - presence[i]) }
    }
}

enum Kind: String { case coin, box, purple, mob }
struct Thing { var kind: Kind; var x0: Int; var x1: Int; var y0: Int; var y1: Int; var hits: Int }

@inline(__always) func isCoin(_ r: Int, _ g: Int, _ b: Int) -> Bool { r > 200 && g > 140 && g < 225 && b < 110 && r - b > 120 }
// Boxes: the brown/orange random box, and the purple Special Random Box (portal to the Bonus
// Stage): magenta face ~(185,40,220), darker purple shading ~(120,20,150).
// (Android's sharp frames: the box's orange is (200-220, 100, 20-40); coin edges (180,120,20) and
// (200,100,80) passed the looser iPad test, so coin showers were chased as boxes)
@inline(__always) func isBox(_ r: Int, _ g: Int, _ b: Int) -> Bool {
    (ANDROID != nil ? (r > 185 && g >= 85 && g <= 125 && b < 60 && r - g >= 75) : (r > 180 && g >= 90 && g <= 140 && b < 90)) || isPurpleBox(r, g, b)
}
@inline(__always) func isPurpleBox(_ r: Int, _ g: Int, _ b: Int) -> Bool { r > 100 && b > 130 && g < 70 && b > r + 10 && r > g + 60 }
/// Boxes found directly, as solid squares (Android): 4-px cells of box orange (or thick purple)
/// grouped into blobs 34-80 px across and mostly filled. The band scan merges a box with the coin
/// shower around it on some maps; a box's fill is denser and squarer than any coin cluster.
let SILVER_DEBUG = ProcessInfo.processInfo.environment["ISB_SILVER"] != nil
func findBoxes(_ im: Img, _ g: Geo, x0: Int, y0: Int, y1: Int) -> [Thing] {
    let cell = 4, nx = (im.w - x0) / cell, ny = (y1 - y0) / cell
    guard nx > 0, ny > 0 else { return [] }
    var k = [UInt8](repeating: 0, count: nx * ny)      // 1 orange, 2 purple
    for j in 0..<ny { for i in 0..<nx {
        let x = x0 + i * cell, y = y0 + j * cell
        let (r, gg, b) = im.rgb(x, y)
        if r > 185 && gg >= 85 && gg <= 125 && b < 60 && r - gg >= 75 { k[j * nx + i] = 1 }
        else if isPurpleBox(r, gg, b) && thickPurple(im, x, y) { k[j * nx + i] = 2 }
    } }
    var seen = [Bool](repeating: false, count: nx * ny), out: [Thing] = []
    for start in 0..<(nx * ny) where k[start] != 0 && !seen[start] {
        var stack = [start], n = 0, purple = 0, i0 = Int.max, i1 = 0, j0 = Int.max, j1 = 0
        seen[start] = true
        while let c = stack.popLast() {
            n += 1; if k[c] == 2 { purple += 1 }
            let i = c % nx, j = c / nx
            i0 = min(i0, i); i1 = max(i1, i); j0 = min(j0, j); j1 = max(j1, j)
            // (a 1-cell gap is bridged: the box's icon and outline break its fill)
            for dj in -2...2 { for di in -2...2 where abs(di) + abs(dj) <= 2 {
                let ii = i + di, jj = j + dj
                guard ii >= 0, jj >= 0, ii < nx, jj < ny else { continue }
                let q = jj * nx + ii
                if k[q] != 0 && !seen[q] { seen[q] = true; stack.append(q) }
            } }
        }
        let w = (i1 - i0 + 1) * cell, h = (j1 - j0 + 1) * cell
        guard w >= 34, h >= 34, w <= 80, h <= 80, Double(max(w, h)) / Double(min(w, h)) < 1.5 else { continue }
        guard Double(n) / Double((i1 - i0 + 1) * (j1 - j0 + 1)) > 0.4 else { continue }
        // (purple around the slayer is its skin's glow, not a box: it stopped the taps 1.5 s every few seconds and made
        // every jump read as a miss, 12-07)
        if ANDROID != nil && purple * 2 >= n && Double(x0 + (i0 + i1 + 1) * cell / 2) < Double(g.px(0.20)) { continue }
        out.append(Thing(kind: purple * 2 >= n ? .purple : .box, x0: x0 + i0 * cell, x1: x0 + (i1 + 1) * cell,
                         y0: y0 + j0 * cell, y1: y0 + (j1 + 1) * cell, hits: n))
    }
    // Silver Random Boxes (from the top bonus tab): a pale silver square (~240,240,240, a little blue)
    // inside a near-black outline, ~54 px, with a dark sword mark (filmed 11:04, shots/silver-1125-110335.mp4).
    // Found by their outline: near-black cells grouped into a square ring around a bright inside.
    var dk = [Bool](repeating: false, count: nx * ny)
    for j in 0..<ny { for i in 0..<nx {
        let (r, gg, b) = im.rgb(x0 + i * cell, y0 + j * cell); dk[j * nx + i] = max(r, gg, b) < 60
    } }
    var dseen = [Bool](repeating: false, count: nx * ny)
    for start in 0..<(nx * ny) where dk[start] && !dseen[start] {
        var stack = [start], cells: [Int] = [], i0 = Int.max, i1 = 0, j0 = Int.max, j1 = 0
        dseen[start] = true
        while let c = stack.popLast() {
            cells.append(c); let i = c % nx, j = c / nx
            i0 = min(i0, i); i1 = max(i1, i); j0 = min(j0, j); j1 = max(j1, j)
            if cells.count > 2000 { break }
            for dj in -1...1 { for di in -1...1 {
                let ii = i + di, jj = j + dj
                guard ii >= 0, jj >= 0, ii < nx, jj < ny else { continue }
                let q = jj * nx + ii
                if dk[q] && !dseen[q] { dseen[q] = true; stack.append(q) }
            } }
        }
        let w = (i1 - i0 + 1) * cell, h = (j1 - j0 + 1) * cell
        guard w >= 44, h >= 44, w <= 72, h <= 72, Double(max(w, h)) / Double(min(w, h)) < 1.3 else { continue }
        // a ring: most dark cells within 2 cells of the edge, on at least 3 sides
        let edge = cells.filter { let i = $0 % nx, j = $0 / nx; return i - i0 <= 1 || i1 - i <= 1 || j - j0 <= 1 || j1 - j <= 1 }
        guard edge.count * 10 >= cells.count * 6 else { continue }
        let sides = [cells.contains { $0 % nx - i0 <= 1 && $0 / nx > j0 + 2 && $0 / nx < j1 - 2 }, cells.contains { i1 - $0 % nx <= 1 && $0 / nx > j0 + 2 && $0 / nx < j1 - 2 },
                     cells.contains { $0 / nx - j0 <= 1 && $0 % nx > i0 + 2 && $0 % nx < i1 - 2 }, cells.contains { j1 - $0 / nx <= 1 && $0 % nx > i0 + 2 && $0 % nx < i1 - 2 }].filter { $0 }.count
        guard sides >= 3 else { continue }
        // straight outline lines: three sides fully covered (white text with a black outline, "You've found",
        // "Equipment ... % per", isn't), and not up at the portal timer (top right, a dark square, 10:00)
        let cs = Set(cells)
        func cover(_ along: ClosedRange<Int>, _ hit: (Int) -> Bool) -> Double { Double(along.filter(hit).count) / Double(max(1, along.count)) }
        let rows = (j0 + 1)...max(j0 + 1, j1 - 1), cols = (i0 + 1)...max(i0 + 1, i1 - 1)
        let cov = [cover(rows) { j in cs.contains(j * nx + i0) || cs.contains(j * nx + i0 + 1) }, cover(rows) { j in cs.contains(j * nx + i1) || cs.contains(j * nx + i1 - 1) },
                   cover(cols) { i in cs.contains(j0 * nx + i) || cs.contains((j0 + 1) * nx + i) }, cover(cols) { i in cs.contains(j1 * nx + i) || cs.contains((j1 - 1) * nx + i) }]
        if SILVER_DEBUG { print("  candidate \(x0 + i0 * cell),\(y0 + j0 * cell) \(w)x\(h) sides \(cov.map { Int($0 * 100) })") }
        // (the real one: three sides 100%; text ≤ 92%. Not the portal timer, top right; a silver box parks
        // over the slayer with its top at ~0.16, so the old "below 0.17" rule threw away every parked one, 12-03)
        guard cov.filter({ $0 >= 0.95 }).count >= 3, !(x0 + i0 * cell > g.px(0.85) && y0 + j0 * cell < g.py(0.25)), y0 + j0 * cell > g.py(0.06) else { continue }
        // a bright, pale inside
        let bx0 = x0 + i0 * cell, by0 = y0 + j0 * cell
        var bright = 0, tot = 0
        for y in stride(from: by0 + h / 4, to: by0 + h * 3 / 4, by: 3) { for x in stride(from: bx0 + w / 4, to: bx0 + w * 3 / 4, by: 3) where x < im.w && y < im.h {
            let (r, gg, b) = im.rgb(x, y); tot += 1
            if min(r, gg, b) > 170 && b - r < 60 { bright += 1 }
        } }
        guard tot > 0, bright * 10 >= tot * 4 else { continue }
        if SILVER_DEBUG { print("  silver box at \(bx0),\(by0) \(w)x\(h) (\(cells.count) outline cells, \(bright * 100 / tot)% bright inside)") }
        out.append(Thing(kind: .box, x0: bx0, x1: bx0 + w, y0: by0, y1: by0 + h, hits: cells.count))
    }
    // The same silver box on a dark map (Factory, night sky): its black outline runs into the dark
    // background, so the ring above is never closed (11:29 film, 12-03: parked over the slayer 2 s, not
    // found). Found instead by its pale inside: a filled pale square, 36-64 px, dark just outside on 3 sides.
    var pl = [Bool](repeating: false, count: nx * ny)
    for j in 0..<ny { for i in 0..<nx {
        let (r, gg, b) = im.rgb(x0 + i * cell, y0 + j * cell); pl[j * nx + i] = min(r, gg, b) > 170 && Int(b) - Int(r) < 60
    } }
    var pseen = [Bool](repeating: false, count: nx * ny)
    for start in 0..<(nx * ny) where pl[start] && !pseen[start] {
        var stack = [start], n = 0, i0 = Int.max, i1 = 0, j0 = Int.max, j1 = 0
        pseen[start] = true
        while let c = stack.popLast() {
            n += 1; let i = c % nx, j = c / nx
            i0 = min(i0, i); i1 = max(i1, i); j0 = min(j0, j); j1 = max(j1, j)
            if n > 600 { break }
            for dj in -1...1 { for di in -1...1 {
                let ii = i + di, jj = j + dj
                guard ii >= 0, jj >= 0, ii < nx, jj < ny else { continue }
                let q = jj * nx + ii
                if pl[q] && !pseen[q] { pseen[q] = true; stack.append(q) }
            } }
        }
        let w = (i1 - i0 + 1) * cell, h = (j1 - j0 + 1) * cell
        guard n <= 600, w >= 36, h >= 36, w <= 64, h <= 64, Double(max(w, h)) / Double(min(w, h)) < 1.3,
              Double(n) / Double((i1 - i0 + 1) * (j1 - j0 + 1)) > 0.55 else { continue }
        let bx0 = x0 + i0 * cell, by0 = y0 + j0 * cell, bx1 = bx0 + w, by1 = by0 + h
        guard !(bx0 > g.px(0.85) && by0 < g.py(0.25)), by0 > g.py(0.06) else { continue }
        // dark just outside each side, along most of it
        func darkRun(_ pts: [(Int, Int)]) -> Bool {
            let ok = pts.filter { (x, y) in x >= 0 && y >= 0 && x < im.w && y < im.h && { let (r, gg, b) = im.rgb(x, y); return max(r, gg, b) < 70 }() }
            return ok.count * 10 >= pts.count * 7
        }
        let ys = Array(stride(from: by0 + h / 6, to: by1 - h / 6, by: 3)), xs = Array(stride(from: bx0 + w / 6, to: bx1 - w / 6, by: 3))
        func side(_ f: (Int) -> [(Int, Int)]) -> Bool { (2...6).contains { d in darkRun(f(d)) } }
        let dsides = [side { d in ys.map { (bx0 - d, $0) } }, side { d in ys.map { (bx1 - 1 + d, $0) } },
                      side { d in xs.map { ($0, by0 - d) } }, side { d in xs.map { ($0, by1 - 1 + d) } }].filter { $0 }.count
        if SILVER_DEBUG { print("  pale square \(bx0),\(by0) \(w)x\(h) fill \(n * 100 / ((i1 - i0 + 1) * (j1 - j0 + 1)))% dark sides \(dsides)") }
        guard dsides >= 3 else { continue }
        if out.contains(where: { abs($0.x0 - bx0) < 30 && abs($0.y0 - by0) < 30 }) { continue }
        if SILVER_DEBUG { print("  silver box at \(bx0),\(by0) \(w)x\(h) (pale inside, dark map)") }
        out.append(Thing(kind: .box, x0: bx0 - 4, x1: bx1 + 4, y0: by0 - 4, y1: by1 + 4, hits: n))
    }
    return out
}
/// Grey/silver solid squares in the air, right of the slayer: candidates for the silver boxes the
/// orange finder can't see (the user, 11-25: "we're missing silver boxes"). Only collected for now
/// (shots/events/*-silver.png), to learn what one looks like before jumping for it.
func greySquares(_ im: Img, _ g: Geo) -> [(x: Int, y: Int, w: Int, h: Int, fill: Int)] {
    let cell = 4, y0 = g.py(0.12), y1 = g.py(0.64), x0 = g.px(0.2), nx = (g.px(1.0) - x0) / cell, ny = (y1 - y0) / cell
    guard nx > 0, ny > 0 else { return [] }
    var k = [Bool](repeating: false, count: nx * ny)
    for j in 0..<ny { for i in 0..<nx { let (r, gg, b) = im.rgb(x0 + i * cell, y0 + j * cell); k[j * nx + i] = max(r, gg, b) - min(r, gg, b) < 28 && r > 110 && r < 235 } }
    var seen = [Bool](repeating: false, count: nx * ny), found: [(x: Int, y: Int, w: Int, h: Int, fill: Int)] = [], all: [(cx: Int, cy: Int)] = []
    for st in 0..<(nx * ny) where k[st] && !seen[st] {
        var stack = [st], n = 0, i0 = Int.max, i1 = 0, j0 = Int.max, j1 = 0; seen[st] = true
        while let c = stack.popLast() { n += 1; let i = c % nx, j = c / nx; i0 = min(i0, i); i1 = max(i1, i); j0 = min(j0, j); j1 = max(j1, j)
            for dj in -1...1 { for di in -1...1 { let ii = i + di, jj = j + dj; guard ii >= 0, jj >= 0, ii < nx, jj < ny else { continue }; let q = jj * nx + ii; if k[q] && !seen[q] { seen[q] = true; stack.append(q) } } } }
        let w = (i1 - i0 + 1) * cell, h = (j1 - j0 + 1) * cell, fill = n * 100 / ((i1 - i0 + 1) * (j1 - j0 + 1))
        if w >= 12 && h >= 16 && w <= 90 && h <= 90 { all.append((x0 + i0 * cell + w / 2, y0 + j0 * cell + h / 2)) }
        // (not the "You've found 622 No" text a box leaves mid-screen: its letters are shaded grey)
        let cx = Double(x0 + i0 * cell + w / 2) / Double(g.w), cy = Double(y0 + j0 * cell + h / 2) / Double(g.h)
        if cx > 0.38 && cx < 0.62 && cy > 0.38 && cy < 0.55 { continue }
        if cx > 0.9 { continue }   // (a stone giant walking in at the edge, before its health bar shows; a box comes further in)
        if w >= 30 && h >= 30 && w <= 90 && h <= 90 && Double(max(w, h)) / Double(min(w, h)) < 1.5 && fill > 50 { found.append((x0 + i0 * cell, y0 + j0 * cell, w, h, fill)) }
    }
    // (a banner's letters, "HORDE INCOMING", "Now entering Hills": grey-shaded blocks side by side; a box is alone)
    return found.filter { q in let cy = q.y + q.h / 2, cx = q.x + q.w / 2; return all.filter { abs($0.cy - cy) < 10 && abs($0.cx - cx) < 400 && abs($0.cx - cx) > 4 }.count < 2 }
}
func thickPurple(_ im: Img, _ x: Int, _ y: Int) -> Bool {
    guard y >= 12 && y + 12 < im.h else { return false }
    let a = im.rgb(x, y - 12), b = im.rgb(x, y + 12)
    return isPurpleBox(a.0, a.1, a.2) && isPurpleBox(b.0, b.1, b.2)
}
@inline(__always) func isGlare(_ r: Int, _ g: Int, _ b: Int) -> Bool { r > 205 && g > 205 && b > 205 }  // text, sparkles, slash

// A regular box hovering over the slayer: box-coloured pixels in its columns, above its head.
// (Not the purple box: that one is left alone.)
func overheadBox(_ im: Img, _ g: Geo, _ cfg: Config) -> (y0: Int, y1: Int)? {
    var n = 0, y0 = Int.max, y1 = -1
    var y = g.py(cfg.airY0)
    let yEnd = g.py(cfg.floorY - cfg.bodyH - 0.01)
    while y < yEnd {
        var x = g.px(cfg.playerX0 - 0.02)
        while x < g.px(cfg.playerX1 + 0.015) {
            let (r, gg, b) = im.rgb(x, y)
            if isBox(r, gg, b) && !isPurpleBox(r, gg, b) { n += 1; y0 = min(y0, y); y1 = max(y1, y) }
            x += 2
        }
        y += 2
    }
    return n >= 40 ? (y0, y1) : nil
}

// Lamp posts: a thin column of one colour running from under the thing down to
// the floor, clearly different from what's either side of it. Flying mobs have
// nothing like that beneath them.
func onPole(_ im: Img, _ t: Thing, floorY: Int) -> Bool {
    let ya = t.y1 + 6, yb = floorY - 6
    guard yb - ya > 20 else { return false }
    func diff(_ a: (Int, Int, Int), _ b: (Int, Int, Int)) -> Int { abs(a.0 - b.0) + abs(a.1 - b.1) + abs(a.2 - b.2) }
    for x in max(6, t.x0 - 8)..<min(im.w - 6, t.x1 + 8) {
        let c = im.rgb(x, ya)
        var same = 0, rows = 0
        for y in stride(from: ya, to: yb, by: 2) {
            rows += 1
            let p = im.rgb(x, y)
            if diff(p, c) < 15 && diff(im.rgb(x - 5, y), c) > 40 && diff(im.rgb(x + 5, y), c) > 40 { same += 1 }
        }
        if Double(same) >= Double(rows) * 0.75 { return true }
    }
    return false
}

/// A giant's health bar: a thin bright-green bar (~100 px wide, ~10 tall at 1180 px wide, at
/// 43-45 % of the height in Valley of Thanks) floating over the giant. Giants show it from the
/// moment they appear; nothing else on the run screen does. Checked as a bar, with no green just
/// above and below it (the jungle's leaves are bright green too). Returns its left/right x and top.
func giantHealthBar(_ im: Img, _ g: Geo, _ cfg: Config, lookTo: Double) -> (x0: Int, x1: Int, y: Int)? {
    @inline(__always) func green(_ x: Int, _ y: Int) -> Bool { let (r, gg, b) = im.rgb(x, y); return gg > 150 && r < 130 && b < 110 && gg > r + 60 }
    // the bar's lost part is red: counted as bar too, or a giant half beaten (green under minW)
    // stopped being seen (castle demon, 11-30: seen 1.4 s of a 3.8 s fight)
    @inline(__always) func red(_ x: Int, _ y: Int) -> Bool { let (r, gg, b) = im.rgb(x, y); return r > 150 && gg < 90 && b < 90 }
    @inline(__always) func bar(_ x: Int, _ y: Int) -> Bool { green(x, y) || red(x, y) }
    let xa = g.px(cfg.playerX0), xb = g.px(lookTo)
    let minW = Int(Double(g.w) * 0.045), maxW = Int(Double(g.w) * 0.14)
    var y = g.py(0.26)
    while y < g.py(0.62) {
        var x = xa
        while x < xb {
            guard green(x, y) else { x += 1; continue }   // (starts green: the bar's left end)
            let x0 = x
            while x < xb {   // (a pixel or two of blend sits between the green and the red)
                if bar(x, y) { x += 1 } else if x + 4 < xb && (1...4).contains(where: { bar(x + $0, y) }) { x += 1 } else { break }
            }
            let x1 = x
            if x1 - x0 >= minW && x1 - x0 <= maxW {
                // the bar's height: rows below where most of [x0,x1) stays green
                func share(_ yy: Int) -> Double { guard yy >= 0 && yy < g.h else { return 0 }; var n = 0, k = 0; var xx = x0; while xx < x1 { if bar(xx, yy) { n += 1 }; k += 1; xx += 3 }; return Double(n) / Double(max(k, 1)) }
                var h = 1; while h < 30 && share(y + h) > 0.7 { h += 1 }
                let lo = max(4, g.h / 160), hi = max(lo + 4, g.h / 45)
                if h >= lo && h <= hi && share(y - 3) < 0.3 && share(y + h + 3) < 0.3 { return (x0, x1, y) }
            }
        }
        y += 2
    }
    return nil
}
struct Scan { var air: [Thing]; var ground: [Thing]; var seen: [Bool]; var behind: Set<Int>; var giants: [Thing] = [] }
var tallStanding: [Thing] = []   // filled by scanBand: tall sprites standing on the floor in the air band

// Group sampled hits into 12px column bins, then merge neighbouring bins into things.
func scanBand(_ im: Img, _ cfg: Config, _ pal: Palette, x0: Int, x1: Int, y0: Int, y1: Int,
              ground: Bool, floorY: Int, seen: inout [Bool]) -> [Thing] {
    let binW = 12
    let nb = (x1 - x0) / binW + 1
    var hits = [Int](repeating: 0, count: nb), coin = [Int](repeating: 0, count: nb), box = [Int](repeating: 0, count: nb)
    var purple = [Int](repeating: 0, count: nb)
    var ylo = [Int](repeating: Int.max, count: nb), yhi = [Int](repeating: -1, count: nb)
    // the non-coin, non-box part of each column on its own, so a mob above or below a row of
    // coins in the same columns isn't swallowed by them
    var mhits = [Int](repeating: 0, count: nb)
    var mylo = [Int](repeating: Int.max, count: nb), myhi = [Int](repeating: -1, count: nb)
    var y = y0
    while y < y1 {
        var x = x0
        while x < x1 {
            let (r, g, b) = im.rgb(x, y)
            let bn = Palette.bin(r, g, b)
            seen[bn] = true
            var hit = false
            if isCoin(r, g, b) { coin[(x - x0) / binW] += 1; hit = true }
            // (on the ground strip box colour is a monster's: boxes float overhead, while the
            // jungle's mushrooms have box-orange stems)
            // (a purple pixel only counts when purple goes on 12 px above and below it: the purple box is a
            // ~50 px square, while the bow's arrows leave thin purple streaks ~8 px thick, which were
            // taken for purple boxes and chased with a max jump every second or two)
            else if isBox(r, g, b) && !ground && (!isPurpleBox(r, g, b) || thickPurple(im, x, y)) { box[(x - x0) / binW] += 1; if isPurpleBox(r, g, b) { purple[(x - x0) / binW] += 1 }; hit = true }
            else if isBox(r, g, b) && ground && !(pal.isDecor(bn)) {
                hit = true
                let i = (x - x0) / binW
                mhits[i] += 1; mylo[i] = min(mylo[i], y); myhi[i] = max(myhi[i], y)
            }
            // decor = colours that have passed behind the slayer at ground level (ruins, bushes,
            // posts): scenery in the air band too, since flying mobs never pass there
            else if !isGlare(r, g, b) && !pal.isBackground(bn, cfg) && !(ground ? pal.isDecor(bn) : pal.isAirDecor(bn, cfg)) {
                hit = true
                // a coin's outline and shine (right next to its gold) belong to the coin, not a mob
                var nearCoin = false
                for (dx, dy) in [(-4, 0), (4, 0), (0, -4), (0, 4)] {
                    let xx = x + dx, yy = y + dy
                    if xx >= 0 && yy >= 0 && xx < im.w && yy < im.h { let c = im.rgb(xx, yy); if isCoin(c.0, c.1, c.2) { nearCoin = true; break } }
                }
                let i = (x - x0) / binW
                if nearCoin { coin[i] += 1 } else { mhits[i] += 1; mylo[i] = min(mylo[i], y); myhi[i] = max(myhi[i], y) }
            }
            if hit {
                let i = (x - x0) / binW
                hits[i] += 1; ylo[i] = min(ylo[i], y); yhi[i] = max(yhi[i], y)
            }
            x += 2
        }
        y += 2
    }
    var out: [Thing] = []
    var i = 0
    while i < nb {
        guard hits[i] >= cfg.minHits else { i += 1; continue }
        var t = Thing(kind: .mob, x0: x0 + i * binW, x1: x0 + (i + 1) * binW, y0: ylo[i], y1: yhi[i], hits: 0)
        var c = 0, bx = 0, pb = 0
        var m = Thing(kind: .mob, x0: Int.max, x1: 0, y0: Int.max, y1: -1, hits: 0)
        while i < nb && hits[i] >= cfg.minHits {
            t.x1 = x0 + (i + 1) * binW; t.y0 = min(t.y0, ylo[i]); t.y1 = max(t.y1, yhi[i])
            t.hits += hits[i]; c += coin[i]; bx += box[i]; pb += purple[i]
            if mhits[i] >= 4 {
                m.x0 = min(m.x0, x0 + i * binW); m.x1 = x0 + (i + 1) * binW
                m.y0 = min(m.y0, mylo[i]); m.y1 = max(m.y1, myhi[i]); m.hits += mhits[i]
            }
            i += 1
        }
        // a box among coins still counts as a box (it decides the jump height)
        if bx >= 40 || bx * 4 >= t.hits { t.kind = .box } else if c * 3 >= t.hits { t.kind = .coin }
        // a box is a solid square: box colour scattered thinly over a wide area is a flock
        // (the jungle's orange hornets)
        if t.kind == .box {
            let area = max(1, (t.x1 - t.x0) / 2) * max(1, (t.y1 - t.y0) / 2)
            if bx * 4 < area && t.x1 - t.x0 > cfg.maxBoxPx { t.kind = .mob }
        }
        // a box is big; a sliver of box-orange is a candle flame, torch or lamp
        if t.kind == .box && t.y1 - t.y0 < cfg.minBoxPx { if bx * 2 >= t.hits { continue }; t.kind = .mob }
        // and not huge: a tall "box" is a torch stand (standing on the ground) or a swarm with
        // coins and flames in it (floating: a mob, worth jumping into)
        let standing = !ground && t.y1 >= y1 - 6
        if t.kind == .box && t.y1 - t.y0 > cfg.maxBoxPx { if standing { continue }; t.kind = .mob }
        if t.kind == .box && pb * 2 >= bx { t.kind = .purple }   // the purple (Special Random) box: never bumped
        // coins (or a box) with a sizeable mob among them: report the mob too
        if !ground && t.kind != .mob && m.hits >= cfg.minMobHits * 2 && m.y1 - m.y0 >= 10 && !(m.y1 >= y1 - 6 && m.y1 - m.y0 > cfg.maxFlyingMobPx)
            && !onPole(im, m, floorY: floorY) { out.append(m) }
        // a mob must be a real sprite, not a speck (lamp glow, star, stray pixels)
        if t.kind == .mob && (t.hits < cfg.minMobHits || t.y1 - t.y0 < 10) { continue }
        if t.kind == .mob && !ground && onPole(im, t, floorY: floorY) { continue }   // lamp posts
        // flying mobs are small; something filling most of the band's height is scenery
        // (pillars, tall windows, ruins)
        // (only when it stands on the ground: a swarm of bats is tall too, but floats)
        if t.kind == .mob && standing && t.y1 - t.y0 > cfg.maxFlyingMobPx {
            if t.y1 - t.y0 >= cfg.giantMinPx { tallStanding.append(t) }   // a giant, or scenery: scan() decides
            continue
        }
        // the top of something standing on the ground (bush, candle) poking up into the band
        if t.kind == .mob && !ground && t.y1 >= y1 - 6 && t.y0 > y1 - 70 { continue }
        out.append(t)
    }
    return out
}

func scan(_ im: Img, _ g: Geo, _ cfg: Config, _ pal: Palette, lookTo: Double) -> Scan {
    var seen = [Bool](repeating: false, count: 32768)
    tallStanding = []
    let x0 = g.px(cfg.playerX1 + cfg.ignoreAhead), x1 = g.px(lookTo)
    var air = scanBand(im, cfg, pal, x0: x0, x1: x1, y0: g.py(cfg.airY0), y1: g.py(cfg.airY1), ground: false, floorY: g.py(cfg.floorY), seen: &seen)
    // (Android: a flying monster is 20+ px wide and 18-90 px tall. On the castle map the false ones
    // were the souls' purple sparks, 12-24 x 12-14 px, and curtains, pillars and window stains hanging
    // into the band from its top, 100-260 px tall, while bats, ghouls and imps measured 24-72 x 22-70;
    // (only from the band's top: a group of bats merged with a window below them made one 150 px box)
    let airTop = g.py(cfg.airY0)
    if ANDROID != nil { air = air.filter { $0.kind != .mob || ($0.x1 - $0.x0 >= 20 && $0.y1 - $0.y0 >= 18 && ($0.y1 - $0.y0 <= 90 || $0.y0 > airTop + 6)) } }
    let gnd = scanBand(im, cfg, pal, x0: g.px(cfg.playerX1 + cfg.groundIgnoreAhead), x1: x1, y0: g.py(cfg.groundY0), y1: g.py(cfg.groundY1), ground: true, floorY: g.py(cfg.floorY), seen: &seen)
    var behind = Set<Int>()
    var y = g.py(cfg.groundY0)
    while y < g.py(cfg.groundY1) {
        var x = g.px(cfg.behindX0)
        while x < g.px(cfg.behindX1) { let (r, gg, b) = im.rgb(x, y); behind.insert(Palette.bin(r, gg, b)); x += 2 }
        y += 2
    }
    var ground = gnd.filter { $0.kind == .mob }
    // white creatures (the snow map's): coloured exactly like the snow, so colour learning can't
    // tell them apart; their shape can
    for w in whiteCreatures(im, x0: g.px(cfg.playerX1 + cfg.groundIgnoreAhead), x1: x1, y0: g.py(cfg.groundY0), y1: g.py(cfg.groundY1))
        where !ground.contains(where: { $0.x0 < w.x1 && w.x0 < $0.x1 }) { ground.append(w) }
    // giants (Hills' Giant, Giant Gorilla, Adult Yeti…): a tall sprite standing on the floor (the air
    // band drops those as scenery) with a ground-band body under it, and not wider than ~a third
    // of the screen (a building or a row of pillars is)
    // (at least 80 px wide and fully on screen: a column of coins over a group of small monsters at
    // the right edge was taken for one; the Fairy Queen measured 312 px)
    let giants = tallStanding.filter { t in t.x1 - t.x0 < g.w / 3 && t.x1 - t.x0 >= 80 && t.x1 < x1 - 8 && ground.contains { $0.x0 < t.x1 && t.x0 < $0.x1 } }
    return Scan(air: air, ground: ground.sorted { $0.x0 < $1.x0 }, seen: seen, behind: behind, giants: giants)
}

/// A white blob standing on the floor with dark eyes inside it: 14-60 px wide, 14-70 tall.
/// (Snow patches have nothing dark inside; a rock's white cap has its dark rock below, not around.)
func whiteCreatures(_ im: Img, x0: Int, x1: Int, y0: Int, y1: Int) -> [Thing] {
    func white(_ x: Int, _ y: Int) -> Bool { let c = im.rgb(x, y); return min(c.0, c.1, c.2) > 205 }
    var cols: [(x: Int, top: Int, bottom: Int)] = []
    for x in stride(from: max(0, x0), to: min(im.w, x1), by: 2) {
        var n = 0, top = Int.max, bottom = -1
        for y in stride(from: y0, to: y1, by: 2) where white(x, y) { n += 1; top = min(top, y); bottom = max(bottom, y) }
        if n >= 6 { cols.append((x, top, bottom)) }
    }
    var out: [Thing] = []
    var i = 0
    while i < cols.count {
        var j = i
        while j + 1 < cols.count && cols[j + 1].x - cols[j].x <= 4 { j += 1 }
        let xa = cols[i].x, xb = cols[j].x + 2
        let ya = cols[i...j].map(\.top).min()!, yb = cols[i...j].map(\.bottom).max()!
        i = j + 1
        guard xb - xa >= 14, xb - xa <= 60, yb - ya >= 14, yb - ya <= 70, yb >= y1 - 12 else { continue }
        // eyes: dark pixels with white above, below, left and right of them close by
        var eyes = 0
        for y in stride(from: ya + 2, to: yb - 2, by: 2) {
            for x in stride(from: xa + 2, to: xb - 2, by: 2) {
                let c = im.rgb(x, y); guard c.0 + c.1 + c.2 < 200 else { continue }
                let up = (2...8).contains { y - $0 >= 0 && white(x, y - $0) }, down = (2...8).contains { white(x, min(im.h - 1, y + $0)) }
                let left = (2...8).contains { x - $0 >= 0 && white(x - $0, y) }, right = (2...8).contains { white(min(im.w - 1, x + $0), y) }
                if up && down && left && right { eyes += 1 }
            }
        }
        if eyes >= 2 { out.append(Thing(kind: .mob, x0: xa, x1: xb, y0: ya, y1: yb, hits: eyes)) }
    }
    return out
}

// Scroll speed: horizontal shift of the floor bricks between two frames.
func floorProfile(_ im: Img, _ g: Geo, _ cfg: Config) -> [Int] {
    let ya = g.py(cfg.floorY + 0.005), yb = min(im.h - 1, g.py(cfg.floorY + 0.09))
    var prof = [Int](repeating: 0, count: im.w)
    for x in 0..<im.w {
        var s = 0
        var y = ya
        while y < yb { let (r, g, b) = im.rgb(x, y); s += r + g + b; y += 3 }
        prof[x] = s
    }
    return prof
}
/// Coin pixels per column across the air band (coins move exactly with the scroll).
func coinProfile(_ im: Img, _ g: Geo, _ cfg: Config) -> [Int] {
    var col = [Int](repeating: 0, count: im.w / 2)
    for y in stride(from: g.py(cfg.airY0), to: g.py(cfg.floorY), by: 3) {
        for x in stride(from: 0, to: im.w - 1, by: 2) { let (r, gg, b) = im.rgb(x, y); if isCoin(r, gg, b) { col[x / 2] += 1 } }
    }
    return col
}
/// How far (frame px) the coins moved left between two coin profiles (in 2-px columns).
func coinShift(_ prev: [Int], _ cur: [Int], maxShift: Int) -> Int? {
    var best: (Int, Double)?
    for s in 0...(maxShift / 2) {
        var d = 0, n = 0
        for x in 0..<(cur.count - s) { d += abs(prev[x + s] - cur[x]); n += prev[x + s] + cur[x] }
        guard n > 0 else { continue }
        let e = Double(d) / Double(n)
        if best == nil || e < best!.1 { best = (s, e) }
    }
    guard let b = best, b.1 < 0.5 else { return nil }   // (no good match: coins appeared or were picked up)
    return b.0 * 2
}
// The floor tiles repeat every ~45 px, so several shifts fit almost equally well;
// take the good fit closest to the shift the current speed predicts.
func floorShift(_ prev: [Int], _ cur: [Int], maxShift: Int, predicted: Double) -> Int? {
    // content moves left: cur[x] ≈ prev[x + s]
    let a = Int(Double(cur.count) * 0.25), b = Int(Double(cur.count) * 0.7)
    guard b + maxShift < prev.count else { return nil }
    var errs = [Double](repeating: 0, count: maxShift + 1)
    for sft in 0...maxShift {
        var e = 0.0
        var x = a
        while x < b { e += Double(abs(cur[x] - prev[x + sft])); x += 2 }
        errs[sft] = e
    }
    let best = errs.min()!
    if errs[0] <= best * 1.05 { return 0 }     // nothing moved (paused, menu)
    var pick: Int?
    for sft in 1..<maxShift where errs[sft] <= errs[sft - 1] && errs[sft] <= errs[sft + 1] && errs[sft] <= best * 1.3 {
        if pick == nil || abs(Double(sft) - predicted) < abs(Double(pick!) - predicted) { pick = sft }
    }
    return pick
}

// ══════════════════════════ brain ══════════════════════════
// What it does, every frame, in this order:
//   1. never touch a purple (Special Random) box: while one is anywhere ahead or over the slayer,
//      no taps at all (a hop could reach it, and a bow shot could too)
//   2. sprint whenever the button is charged (the game ignores it mid-air, so hops stop until
//      the slayer lands)
//   3. bump regular boxes (they start events) with a jump high enough to hit them from below
//   4. monsters before coins (the magnet gets most coins anyway): stay on the floor for a ground
//      monster so the slayer runs into it, and jump into flying ones
//   5. otherwise spam short taps: small hops, and every tap fires a bow shot
final class Brain {
    var cfg: Config
    let pal = Palette()
    var prevProfile: [Int]?, prevCoins: [Int]?
    var longSamples: [(t: Double, v: Double)] = [], lastCoinSpeed: (t: Double, v: Double)?
    var speedSamples: [(t: Double, v: Double)] = []
    var prevT = 0.0
    var speed: Double
    var giantFrames = 0, giantSeen = false, giantGoneT = -9.0
    var giantPrevX: Int? = nil, giantPrevT = 0.0, giantVx = 0.0
    var giantTapT = -9.0, giantTaps = 0, giantSeenT = 0.0
    var airborneUntil = 0.0       // a planned jump is still in the air until then
    var floorSince: Double?       // on the floor since (nil: in the air)
    var lastJumpT = -100.0        // the last tap that put the slayer in the air (planned jump or spam)
    var lastSpamT = -100.0
    var jumps = 0, spams = 0, frames = 0
    var lastSprintT = -100.0, sprints = 0
    var sprintWaitSince: Double?  // sprint is charged but the slayer is in the air: no hops until it lands
    var lastGroundMobT = -100.0   // a ground monster was close (scenery learning waits for it to be gone)
    var lastPurpleT = -100.0, lastPurpleX = 0   // the purple box was last seen then, there
    var boxNearUntil = 0.0        // a box was just bumped (it flashes white, so colour alone loses it)
    var extraLead = 0.0           // seconds a tap takes to land beyond what the jump curves include
    var delays: [String: Double] = [:]
    init(_ cfg: Config) { self.cfg = cfg; speed = cfg.defaultSpeed }

    struct Decision {
        var why = ""
        var scan: Scan; var geo: Geo
        var sprint = false
        var holdMs: Double?       // a planned jump: one press held this long (longer = higher)
        var spam = false          // a burst of short taps
        var purple = false        // a purple box is about: nothing else (the store included) may tap
        var jump: Bool { holdMs != nil || spam }
    }

    // Lowest jump whose head reaches the box's underside while the feet stay below its
    // top (so the slayer bumps it rather than landing on it); else the lowest that reaches.
    // ── boxes on Android ──
    // A box is broken by the slayer's head hitting its underside. The Vertical Magnets pull boxes
    // toward the slayer (down and left, faster than the ground scrolls), so a box is tracked across
    // frames for its own velocity, and the max jump is sent when the head, rising, will reach the
    // box's bottom edge just as the box is over the slayer. Each jump is checked afterwards: a box
    // still there 0.5 s past the crossing is logged as a miss.
    var boxTrack: (t: Double, cx: Double, by: Double, vx: Double, vy: Double, ax: Double, n: Int)?
    var boxCheck: (from: Double, until: Double, need: Double, seen: Bool, why: String)?
    // how high the head really gets: a max jump mid-sprint peaked with the head at ~0.30 of the height,
    // well short of the filmed 0.42 rise (10:45 film), so a box parked higher drew jump after jump.
    // Learned from misses (lowered to just under the missed box), crept back up a little each minute.
    var reach: Double? = nil, reachT = 0.0
    var boxHits = 0, boxMisses = 0, boxLogT = 0.0
    let headUp = 0.13          // the plume's height over the feet (fraction of the screen height)

    var feetSeen: [Double] = []              // the feet's height over the floor, the last 300 readings
    var landWaitSince = 0.0, landWaitT = -9.0
    struct BoxDecision { var holdMs: Double?; var why: String }
    func androidBox(_ im: Img, _ g: Geo, t: Double, onFloor: Bool, tapFree: Bool) -> BoxDecision? {
        let W = Double(g.w), H = Double(g.h)
        // (only above head height: down by the floor the slayer's own purple aura reads as a box)
        let boxes = findBoxes(im, g, x0: g.px(max(0, cfg.playerX0 - 0.08)), y0: g.py(0.06), y1: g.py(cfg.floorY - 0.09))
        let col0 = cfg.playerX0 * W, col1 = cfg.playerX1 * W
        // the slayer's purple aura reads as a purple box around its own body (up to 0.60 of the
        // height, seen 10:25): in its column a purple box counts only clearly above the head, on the floor
        let auraTop = (cfg.floorY - cfg.bodyH - 0.05) * H
        let real = boxes.filter { b in
            guard b.kind == .purple else { return true }
            let c = Double(b.x0 + b.x1) / 2
            guard c > col0 - 0.05 * W && c < col1 + 0.06 * W else { return true }
            return onFloor && Double(b.y1) < auraTop
        }
        // the box nearest the slayer that isn't behind it
        let bx = real.filter { Double($0.x1) > col0 - 0.02 * W }.min { $0.x0 < $1.x0 }
        // the last jump's verdict: a box still around the slayer in any frame from just after the head
        // should have met it until 0.6 s later is a miss (one frame alone once passed a box that was
        // flashing white, or hidden behind coins, for a hit)
        if var c = boxCheck {
            if t >= c.from && t <= c.until && boxes.contains(where: { Double($0.x0) < col1 + 0.25 * W && Double($0.x1) > col0 - 0.05 * W }) { c.seen = true }
            boxCheck = c
            if t > c.until {
                // (only a high box's miss says the head fell short: a low one missed on timing)
                if c.seen { snapEvent(im, "box-miss") }
                if c.seen { boxMisses += 1; if c.need >= 0.25 { reach = max(0.25, c.need - 0.02); reachT = t } } else { boxHits += 1; if let r = reach, c.need > r { reach = c.need } }
                log(String(format: "box %@ (%d hit, %d missed; reach now %.2f): %@", c.seen ? "MISSED" : "hit", boxHits, boxMisses, reach ?? 0.42, c.why))
                boxCheck = nil
            }
        }
        if let r = reach, t - reachT > 60 { reach = r + 0.02; reachT = t; if reach! > 0.42 { reach = nil } }
        // (a box drops out of a frame now and then, behind coins or mid-flash: keep its track 0.4 s)
        // (a box drops out of the finder for a frame or two near the slayer: keep holding while its track is
        // fresh, or a spam hop goes out and spoils the standing start of the max jump, 10:35 12-03)
        guard let b = bx else {
            // (a box parked at the slayer during a top bonus is found on only some frames, 0.5-1 s apart: its
            // track is kept 1.5 s so the spam stays off and the next sighting still counts, 10:59 12-03)
            if let p = boxTrack, t - p.t > (p.cx < 0.30 * W ? 1.5 : 0.4) { boxTrack = nil }
            if let p = boxTrack, p.cx < 0.30 * W, tapFree, t >= airborneUntil { return BoxDecision(holdMs: nil, why: "hold: box out of sight a moment") }
            return nil
        }
        let cx = Double(b.x0 + b.x1) / 2, by = Double(b.y1), bw = Double(b.x1 - b.x0)
        if boxTrack == nil { log(String(format: "box seen: %@ at x %.0f, y %d-%d, %dx%d px", b.kind.rawValue, cx, b.y0, b.y1, b.x1 - b.x0, b.y1 - b.y0)) }
        // velocity from the last frame (smoothed); a fresh box moves with the ground
        // and its acceleration: the magnet speeds a box up as it closes in (a steady-speed guess sent
        // the jump late, 10:27)
        var vx = -max(speed, 50), vy = 0.0, ax = 0.0, n = 1
        if let p = boxTrack, t - p.t > 0.01, t - p.t < (p.cx < 0.30 * W ? 1.5 : 0.4), abs(cx - p.cx) < 0.15 * W {
            n = p.n + 1
            let dt = t - p.t
            let ivx = (cx - p.cx) / dt, ivy = (by - p.by) / dt
            vx = p.vx * 0.4 + ivx * 0.6; vy = p.vy * 0.4 + ivy * 0.6
            ax = max(-6000, min(6000, p.ax * 0.5 + (vx - p.vx) / dt * 0.5))
        }
        boxTrack = (t, cx, by, vx, vy, ax, n)
        if vx > -20 { ax = 0 }                                   // parked or drifting: no extrapolated pull
        let lag = 0.04                                           // the frame's age by the time the tap goes out
        func xAt(_ dt: Double) -> Double { cx + vx * dt + 0.5 * min(0, ax) * dt * dt }
        guard tapFree, t >= airborneUntil, let hi = cfg.jumps.max(by: { $0.peak < $1.peak }) else { return nil }
        let floor = cfg.floorY * H
        // the rise the head needs to touch the box's bottom when it gets there (box falling: less)
        func need(_ dt: Double) -> Double { (floor - (by + vy * dt)) / H - headUp }
        var tc = hi.timeTo(max(0.01, need(0.3))) ?? 0.3
        tc = hi.timeTo(max(0.01, need(tc))) ?? tc
        let h = need(tc)
        // (no waiting under a high box: a parked box doesn't move, so it gets max jumps until it breaks,
        // the user's call 11:00; `reach` is only logged)
        let limit = hi.peak + 0.15
        if h > limit - 0.01 {
            if t - boxLogT > 2 { boxLogT = t; log(String(format: "box out of reach: needs %.2f, reach %.2f (waiting for it to come down)", h, limit)) }
            return nil
        }
        let atx = xAt(tc + lag)                                  // where it'll be when the head gets there
        let over = atx > col0 - bw * 0.5 && atx < col1 + bw * 0.5
        // seconds until the box is over the slayer, minus the rise time: <= 0 means send now
        var due = over ? 0.0 : 9.0
        if !over && vx < -20 {
            var tau = 0.0
            while tau < 2.0 && xAt(tau) > col1 + bw * 0.5 { tau += 0.01 }
            due = tau - tc - lag
        }
        // The magnet parks every box over the slayer (x ~190, bottom ~0.44 of the height) and holds it
        // there a moment (10:35 film): jump when it has parked. Jumps timed to meet a box in flight
        // missed about a third of the time. A box still flying in stops the spam in time for the
        // slayer to be on the floor when it parks.
        let overNow = cx > col0 - bw * 0.5 && cx < col1 + bw * 0.5
        // (settled and over the head: every box at x ~204, moving or at rest, was missed; hits were all at
        // 184-196, and a box resting there creeps left. The head's column on the 1720-wide screen ends ~200)
        let headX1 = 0.1165 * W
        let parked = overNow && cx <= headX1 && abs(vx) < 80 && abs(vy) < 80 && n >= 2
        if parked {
            // (no hop lasts a second without taps: after that it has landed, whatever the feet read)
            var landed = onFloor
            if !landed {
                if t - landWaitT > 0.6 { landWaitSince = t }
                landWaitT = t
                landed = t - landWaitSince > 1
                if !landed { return BoxDecision(holdMs: nil, why: "hold: box due, waiting to land") }
            }
            // A box parked near the top of the reach is met only by a clean max jump: (1) once it has
            // settled (the first max jump at every such box went while it still drifted, -80,-6 / -52,0 /
            // -5,56 px/s, and missed), (2) from a standing start: 0.15 s on the floor, not the tail of a
            // spam hop (within ONFLOOR of the floor but still coming down, the game took it as an air tap:
            // film 11:44:27, jumps peaking 274-300 px missed a box at bottom 182, the clean one at 236 hit)
            // (any box above the head: the model's reach is 0.57 but misses put the learned one at 0.25-0.32,
            // and boxes at a rise of ~0.36 were missed while drifting at -37..-59 px/s, 12:00-12:08)
            let high = h > 0.25
            if high && (abs(vx) > 25 || abs(vy) > 25 || n < 3) {
                return BoxDecision(holdMs: nil, why: String(format: "hold: high box settling, v (%.0f,%.0f)", vx, vy))
            }
            if high && onFloor && t - (floorSince ?? t) < 0.15 {
                return BoxDecision(holdMs: nil, why: "hold: high box, standing still before the max jump")
            }
            airborneUntil = t + hi.air; lastJumpT = t; jumps += 1; boxNearUntil = t + hi.air + 0.5
            let why = String(format: "%@ box at x %.0f, bottom %.2f, v (%.0f,%.0f) a %.0f px/s, head meets it in %.2fs",
                             b.kind.rawValue, cx, by / H, vx, vy, ax, tc)
            boxCheck = (t + tc + 0.15, t + tc + 0.75, h, false, why)
            return BoxDecision(holdMs: max(hi.holdMs, 300), why: String(format: "jump %.0fms (max): ", max(hi.holdMs, 300)) + why)
        }
        _ = over
        // coming: stop spamming in time to be on the floor when it parks
        if due + tc < spamHorizon { return BoxDecision(holdMs: nil, why: String(format: "hold: %@ box parks in ~%.2fs", b.kind.rawValue, max(0, due + tc))) }
        return nil
    }

    func boxJump(top: Double, bottom: Double) -> Jump? {
        let reach = cfg.jumps.filter { $0.peak + cfg.bodyH >= bottom + 0.01 }
        return reach.first { $0.peak <= top - 0.03 } ?? reach.first ?? cfg.jumps.first
    }
    var hop: Jump { cfg.jumps.min { $0.holdMs < $1.holdMs }! }
    /// Seconds from sending a spam burst until its last hop has landed.
    var spamHorizon: Double {
        let n = IPAD ? max(1, cfg.spamTaps) : 1
        return extraLead + Double(n - 1) * cfg.spamGapMs / 1000 + (hop.pts.last?.0 ?? 1.0)
    }

    // ── tap timing ──
    // The iPad's touch link has a fast and a slow mode (see `linkSlow`); learned.json holds how
    // late taps land in each (measured by the old self-tuning code), else these defaults.
    func loadDelays() {
        guard let d = FileManager.default.contents(atPath: LEARNEDFILE),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        delays = (j["tapDelay"] as? [String: Double]) ?? [:]
    }
    func useLink(ipad: Bool, front: Bool) {
        let fast = delays["ipad-fast"] ?? 0.02
        let key = ipad ? (linkSlow ? "ipad-slow" : "ipad-fast") : front ? "mac-front" : "mac-borrowed"
        let def = !ipad ? (front ? 0 : (cfg.focusSettleMs + 25) / 1000) : linkSlow ? fast + 0.22 : fast
        extraLead = delays[key] ?? def
    }

    // ── kill confirmation ──
    // A ground mob about to reach the slayer while it runs on the floor: note its colours. If
    // the game's kill popup shows up in time, they were a monster's: mark them so they're never
    // learned as scenery.
    var pendingKills: [(bins: Set<Int>, t: Double, until: Double, what: String)] = []
    var kills = 0
    var soulOn = false, lastSoulT = -100.0
    var lastBehind = [Double](repeating: -1000, count: 32768)   // when each colour last passed behind the slayer
    /// The unfamiliar colours inside a thing's box.
    func colours(_ im: Img, _ th: Thing) -> Set<Int> {
        var bins = Set<Int>()
        for y in stride(from: th.y0, through: th.y1, by: 2) {
            for x in stride(from: th.x0, to: th.x1, by: 2) {
                let (r, gg, b) = im.rgb(x, y)
                let bn = Palette.bin(r, gg, b)
                guard !isCoin(r, gg, b) && !isBox(r, gg, b) && !isGlare(r, gg, b) && !pal.isBackground(bn, cfg) && pal.decor[bn] < 2 else { continue }
                var nearCoin = false
                for (dx, dy) in [(-4, 0), (4, 0), (0, -4), (0, 4), (-3, -3), (3, 3), (-3, 3), (3, -3)] {
                    let xx = x + dx, yy = y + dy
                    if xx >= 0 && yy >= 0 && xx < im.w && yy < im.h { let c = im.rgb(xx, yy); if isCoin(c.0, c.1, c.2) { nearCoin = true; break } }
                }
                if !nearCoin { bins.insert(bn) }
            }
        }
        return bins
    }
    func expectKill(_ im: Img, _ th: Thing, t: Double, within: Double, what: String) {
        let bins = colours(im, th)
        guard bins.count >= 4, t - lastSoulT > 0.5, !pendingKills.contains(where: { $0.what == what && t - $0.t < 0.5 }) else { return }
        pendingKills.append((bins, t, t + within, what))
    }
    func watchKills(_ im: Img, _ g: Geo, _ sc: Scan, t: Double, onFloor: Bool) {
        let n = soulPixels(im, g)   // the kill popup (soul icon), with hysteresis against its fade
        if !soulOn && n >= 20 { soulOn = true; lastSoulT = t } else if soulOn && n < 8 { soulOn = false }
        for b in sc.behind { lastBehind[b] = t }
        for k in pendingKills where lastSoulT > k.t && lastSoulT <= k.until {
            for b in k.bins where t - lastBehind[b] > 15 { pal.monster[b] = min(50, pal.monster[b] + 1) }
            kills += 1
        }
        pendingKills.removeAll { (lastSoulT > $0.t && lastSoulT <= $0.until) || t > $0.until }
        let front = g.px(cfg.playerX1)
        guard onFloor, t >= airborneUntil + 0.1 else { return }
        guard let m = sc.ground.filter({ $0.x0 - front > 0 && $0.x0 - front < 160 }).min(by: { $0.x0 < $1.x0 }) else { return }
        expectKill(im, m, t: t, within: Double(m.x0 - front) / max(speed, 80) + 0.5, what: "ground")
    }

    // ── maps ──
    // Each map has its own scenery. When most of the backdrop stops matching the learned
    // colours for about a second, the bot has moved to another map: it keeps what it learned
    // about this one, then picks up a map it knows, or starts learning a new one.
    var unknownSince: Double?, unknownHist: [Float] = [], unknownN = 0, lumAvg = 0.0
    // On a map it's just started learning, everything unfamiliar looks like a mob: for a while it
    // just runs (no hops, no monster jumps) while it learns the scenery.
    var learningUntil = 0.0
    var sig: [Float]?             // this map's look, averaged over its frames
    var sigFrames = 0
    func watchForNewMap(_ im: Img, _ g: Geo, lookTo: Double, t: Double) {
        if chestBoard(im, g) { return }         // the Chest Hunt's board isn't a map
        if pal.frames < 30 && learningUntil == 0 { learningUntil = t + cfg.newMapLearnSeconds }
        // fades and loading screens are dark: don't decide anything on those
        var lum = 0, cnt = 0
        for y in stride(from: g.py(0.1), to: g.py(0.6), by: 16) {
            for x in stride(from: g.px(0.05), to: g.px(0.95), by: 16) { let (r, gg, b) = im.rgb(x, y); lum += r + gg + b; cnt += 1 }
        }
        let lumMean = Double(lum) / Double(max(1, cnt * 3))
        if lumMean < 40 { return }
        if lumAvg > 0 && lumMean < 0.7 * lumAvg { return }   // a popup or menu dims the screen
        let h = backdropHist(im, g, lookTo: lookTo)
        if sig == nil { sig = loadSig(pal.mapId); sigFrames = sig == nil ? 0 : 300 }
        guard let cur = sig else { sig = h; sigFrames = 1; return }
        let sim = overlap(h, cur)
        if sim >= cfg.newMapShare || sigFrames < 60 {
            unknownSince = nil
            lumAvg = lumAvg == 0 ? lumMean : lumAvg * 0.995 + lumMean * 0.005
            let a = Float(max(1.0 / Double(sigFrames + 1), 1.0 / 300))
            sig = zip(cur, h).map { $0 + a * ($1 - $0) }; sigFrames += 1
            if sigFrames % 300 == 0 { saveSig(pal.mapId, sig!) }
            return
        }
        // a real new map looks the same frame after frame for a while (10 s); a transition,
        // a popup or a menu doesn't
        if unknownSince != nil, overlap(h, unknownHist) >= 0.6 {
            unknownN += 1; let a = Float(1.0 / Double(unknownN))
            unknownHist = zip(unknownHist, h).map { $0 + a * ($1 - $0) }
        } else { unknownSince = t; unknownHist = h; unknownN = 1 }
        guard let since = unknownSince, t - since >= 10, unknownN >= 60 else { return }
        unknownSince = nil
        let seen = unknownHist
        let old = pal.mapId
        pal.save(); saveSig(old, cur)
        var best: (id: Int, sim: Double)?
        for id in storedMaps() where id != old {
            if let s2 = loadSig(id) { let o = overlap(seen, s2); if o > (best?.sim ?? 0) { best = (id, o) } }
        }
        if let b = best, b.sim >= cfg.newMapShare {
            _ = pal.load(mapFile(b.id)); pal.mapId = b.id; sig = loadSig(b.id); sigFrames = 300; lumAvg = 0
            log(String(format: "map changed (%.0f%% alike): back on map %d", sim * 100, b.id)); snapEvent(im, "map-back-\(b.id)")
        } else {
            pal.reset(); pal.mapId = (storedMaps().max() ?? old) + 1; sig = seen; sigFrames = 60; lumAvg = 0
            learningUntil = t + cfg.newMapLearnSeconds
            snapEvent(im, "map-new")
            log(String(format: "map changed (%.0f%% alike): new map %d, learning its scenery (just running for %.0f s)",
                       sim * 100, pal.mapId, cfg.newMapLearnSeconds))
        }
        pal.save()
    }

    // ── scroll speed ──
    func measureSpeed(_ im: Img, _ g: Geo, t: Double) {
        let prof = floorProfile(im, g, cfg)
        let cprof = coinProfile(im, g, cfg)
        let dt = t - prevT
        defer { prevProfile = prof; prevCoins = cprof; prevT = t }
        guard dt > 0.005 && dt < 0.25 else { return }
        var sample: Double?
        // coins sit still in the world, so they move exactly with the scroll: the best reading
        // when there are enough of them in both frames
        if let pc = prevCoins, pc.reduce(0, +) >= 150, cprof.reduce(0, +) >= 150, let cs = coinShift(pc, cprof, maxShift: 120), cs > 0 {
            sample = Double(cs) / dt; lastCoinSpeed = (t, sample!)
        } else if let p = prevProfile, p.count == prof.count {
            // the floor's pattern repeats, so several shifts fit: take the one closest to the
            // speed coins showed lately, else the 2 s median
            let recentCoin = lastCoinSpeed.flatMap { t - $0.t < 3 ? $0.v : nil }
            let longMed = longSamples.isEmpty ? speed : longSamples.map(\.v).sorted()[longSamples.count / 2]
            if let sft = floorShift(p, prof, maxShift: 120, predicted: (recentCoin ?? longMed) * dt), sft > 0 {
                let v = Double(sft) / dt
                if v <= 1300 || (recentCoin ?? 0) > 1000 { sample = v }
            }
        }
        guard let v = sample else { return }
        // one reading is ±25%, but sprint triples the speed within a fraction of a second: the
        // median of the last 0.3 s
        speedSamples.append((t, v)); speedSamples.removeAll { t - $0.t > 0.3 }
        longSamples.append((t, v)); longSamples.removeAll { t - $0.t > 2 }
        let vs = speedSamples.map(\.v).sorted()
        speed = vs[vs.count / 2]
    }

    /// `tapFree`: the touch line can take a tap now (the iPad's is busy ~0.65 s per call).
    func step(_ im: Img, t: Double, tapFree: Bool = true) -> Decision {
        frames += 1
        let g = findGeo(im)
        measureSpeed(im, g, t: t)
        // with the store open on the right, only look as far as its left edge
        let lookTo = rightPanelEdge(im, g, cfg).map { min($0, cfg.lookX1) } ?? cfg.lookX1
        watchForNewMap(im, g, lookTo: lookTo, t: t)
        let sc = scan(im, g, cfg, pal, lookTo: lookTo)
        pal.update(sc.seen, cfg)
        let floorPx = g.py(cfg.floorY), front = g.px(cfg.playerX1), mid = g.px((cfg.playerX0 + cfg.playerX1) / 2)
        let feet = feetY(im, g, cfg)
        // (the feet are read by their warm colour: a character with dark boots reads at its coat's hem, 0.062-0.071 up on
        // the floor, so it never counted as landed and no box was jumped at, 09:48-10:13 12-07. The limit goes by where
        // the lowest readings of the last ~20 s sit, a little above them)
        var floorLimit = ONFLOOR
        if ANDROID != nil {
            if feet >= 0 { feetSeen.append(Double(floorPx - feet) / Double(g.h)); if feetSeen.count > 300 { feetSeen.removeFirst() } }
            if feetSeen.count >= 30 { floorLimit = min(0.08, max(ONFLOOR, feetSeen.sorted()[feetSeen.count * 15 / 100] + 0.015)) }
        }
        let onFloor = feet < 0 || Double(floorPx - feet) / Double(g.h) < floorLimit
        floorSince = onFloor ? (floorSince ?? t) : nil
        watchKills(im, g, sc, t: t, onFloor: onFloor)
        let learning = t < learningUntil
        let groundMob = sc.ground.first { $0.x1 > g.px(cfg.playerX0) && Double($0.x0 - front) / max(speed, 50) < spamHorizon + 0.2 }
        if groundMob != nil && !learning { lastGroundMobT = t }
        // Scenery: whatever passes the strip behind the slayer, unless a ground monster was close
        // lately (one that got past would be learned as scenery)
        let pass = Double(g.px(cfg.playerX1 + cfg.ignoreAhead) - g.px(cfg.behindX0)) / max(speed, 50)
        if learning || t - lastGroundMobT > pass + 1 { pal.learnDecor(sc.behind) }
        if frames % 750 == 0 { pal.save() }

        var d = Decision(scan: sc, geo: g)
        let charged = cfg.sprint && t - lastSprintT > 2 && (sprintCharged(im, g, cfg) || t - lastSprintT > cfg.sprintSpamSeconds)
        // 1. a purple box anywhere ahead or overhead: hands off until it's behind the slayer
        //    (only the sprint button: a tap there doesn't jump)
        // (it pulses white now and then, so a frame or two without it doesn't end the hold)
        if let p = purpleBoxNear(im, g, cfg, lookTo: lookTo) { lastPurpleT = t; lastPurpleX = p }
        if !cfg.chaseBoxes && t - lastPurpleT < 0.8 {
            d.purple = true
            d.why = "hold: purple box at +\(lastPurpleX - front), not touching it"
            if tapFree && charged && onFloor { d.sprint = true; lastSprintT = t; sprints += 1; sprintWaitSince = nil }
            return d
        }
        // a giant ahead (3 frames in a row, so a flicker of scenery doesn't count): always noted,
        // and with "giant priority" the slayer stays on the floor and runs into it (it takes many
        // hits; hopping over it skips them). Held ~1 s past its last sighting.
        // A giant on screen: its green health bar, ahead of the slayer, in 2 frames in a row.
        // (Tall sprites by size and motion were tried first: tree trunks and coin columns got through.)
        if let bar = giantHealthBar(im, g, cfg, lookTo: lookTo) {
            giantFrames += 1
            if giantFrames == 2 && !giantSeen {
                giantSeen = true; giantSeenT = t; giantTaps = 0
                log("giant: health bar at +\(bar.x0 - front)" + (cfg.giantPriority ? (cfg.giantTapMs > 0 ? ": tapping it" : ": holding taps") : " (giant priority off)"))
                snapEvent(im, "giant")
            }
        } else {
            if giantSeen && giantFrames > 0 { giantGoneT = t }
            giantFrames = 0
            if giantSeen && t - giantGoneT > 0.7 { giantSeen = false; log(String(format: "giant gone: bar shown %.1fs, %d taps", giantGoneT - giantSeenT, giantTaps)) }
        }
        // boxes on Android: tracked frame to frame and hit from below
        // (not while fighting a giant: jumps then don't break the box, four in a row at 11:08, and the
        // parked box waits for the giant to fall anyway)
        if ANDROID != nil && cfg.chaseBoxes && !(cfg.giantPriority && giantSeen), let bd = androidBox(im, g, t: t, onFloor: onFloor, tapFree: tapFree) {
            d.holdMs = bd.holdMs; d.why = bd.why
            return d
        }
        if cfg.giantPriority && giantSeen {
            // (tapping it: the user's report 11-30, "you don't tap when the slayer attacks the giant")
            if cfg.giantTapMs > 0 && tapFree && t - giantTapT >= cfg.giantTapMs / 1000 {
                giantTapT = t; giantTaps += 1
                d.holdMs = 30; d.why = "tap: giant"
                return d
            }
            d.why = cfg.giantTapMs > 0 ? "giant: between taps" : "hold: giant ahead (giant priority)"
            return d
        }
        guard tapFree, t >= airborneUntil else { return d }
        // boxes (brown or purple): one max-height jump, timed so its peak meets the box (the jump
        // curve's times include the touch link's delay). Stay on the floor for the last moment
        // before, so the takeoff isn't lost to a hop in the air.
        if cfg.chaseBoxes && ANDROID == nil, let hi = cfg.jumps.max(by: { $0.peak < $1.peak }) {
            let tPeak = hi.pts.max(by: { $0.1 < $1.1 })?.0 ?? 0.6
            var boxes = ANDROID != nil ? findBoxes(im, g, x0: g.px(cfg.playerX0), y0: g.py(0.08), y1: g.py(0.62))
                : sc.air.filter { ($0.kind == .box || $0.kind == .purple) && $0.x1 > g.px(cfg.playerX0) }
            if t - lastPurpleT < 0.3 { boxes.append(Thing(kind: .purple, x0: lastPurpleX, x1: lastPurpleX + 40, y0: 0, y1: 0, hits: 0)) }
            if let bx = boxes.min(by: { $0.x0 < $1.x0 }) {
                let c = (bx.x0 + bx.x1) / 2
                let due = Double(c - mid) / max(speed, 50) - tPeak
                if due <= 0.05 && due > -0.3 {
                    guard onFloor else { d.why = "hold: \(bx.kind.rawValue) box due, waiting to land"; return d }
                    airborneUntil = t + hi.air; lastJumpT = t; jumps += 1; boxNearUntil = t + hi.air + 0.5
                    d.holdMs = hi.holdMs
                    d.why = String(format: "jump %.0fms (max): %@ box at +%d", hi.holdMs, bx.kind.rawValue, bx.x0 - front)
                    return d
                }
                if due < spamHorizon { d.why = String(format: "hold: %@ box in %.2fs", bx.kind.rawValue, due); return d }
            }
        }
        // spam-only: the bow and the hop both recover fast, so just keep tapping
        // (on the iPad each burst starts with a sprint press, while the slayer is on the floor)
        // (with spam off, the panel's priority mode: boxes, giants, monsters, then coins and gems; the
        // user's wish after the reset took the bow, 11-30)
        if cfg.spamOnly && cfg.spam {
            lastSpamT = t; lastJumpT = t; spams += 1
            if IPAD && cfg.sprint && cfg.spamTaps > 1 { if charged { sprintNext = true; lastSprintT = t; sprints += 1 } } else if charged { d.sprint = true; lastSprintT = t; sprints += 1; return d }
            d.spam = true; d.why = "spam"
            return d
        }
        // 2. sprint whenever it's charged (and every so often anyway, in case the reading misses);
        //    in the air the game ignores it, so wait for the slayer to land (at most ~1.5 s)
        if charged {
            if sprintWaitSince == nil { sprintWaitSince = t }
            if onFloor || t - sprintWaitSince! > 1.5 {
                d.sprint = true; d.why = "sprint"; lastSprintT = t; sprints += 1; sprintWaitSince = nil
                return d
            }
            d.why = "hold: sprint is charged, waiting to land"
            return d
        }
        sprintWaitSince = nil
        func fire(_ jp: Jump, _ why: String) -> Decision {
            airborneUntil = t + jp.air; lastJumpT = t; jumps += 1
            d.holdMs = jp.holdMs; d.why = String(format: "jump %.0fms: %@ (speed %d)", jp.holdMs, why, Int(speed))
            return d
        }
        // 3. a regular box parked over the slayer's head: hop just high enough to bump it
        if onFloor, let ob = overheadBox(im, g, cfg) {
            let top = Double(floorPx - ob.y0) / Double(g.h), bottom = Double(floorPx - ob.y1) / Double(g.h)
            if let jp = boxJump(top: top, bottom: bottom) { boxNearUntil = t + jp.air + 1.5; return fire(jp, "box overhead") }
        }
        // 3-4. regular boxes and flying monsters: a jump timed to meet each one. `due` is how long
        // until it must be tapped (<= 0: now).
        struct Plan { let th: Thing; let jp: Jump; let due: Double }
        var plans: [Plan] = []
        // (and coins and gems, last, in priority mode: spam off)
        let coinsToo = cfg.chaseCoins && !cfg.spam
        for th in sc.air where th.x1 > g.px(cfg.playerX0) && (th.kind == .box || (th.kind == .mob && !learning) || (th.kind == .coin && coinsToo)) {
            let top = Double(floorPx - th.y0) / Double(g.h), bottom = Double(floorPx - th.y1) / Double(g.h)
            let lo = bottom - cfg.bodyH + 0.02          // feet this high: head touches its bottom
            if lo <= 0 { continue }                     // at body height already: running gets it
            let pick = th.kind == .box ? boxJump(top: top, bottom: bottom)
                : (cfg.jumps.first(where: { $0.peak >= lo + 0.02 && $0.peak + cfg.bodyH >= top }) ?? cfg.jumps.last)
            guard let jp = pick, let w = jp.window(lo: min(lo, jp.peak - 0.01), hi: max(top, lo)) else { continue }
            let c = th.x0 + min(20, (th.x1 - th.x0) / 2)
            let due = Double(c - mid) / max(speed, 50) - (w.0 + w.1) / 2 - extraLead + cfg.jumpLater
            if due < -cfg.maxLate { continue }          // too late to reach it
            plans.append(Plan(th: th, jp: jp, due: due))
        }
        let v = max(speed, 50); let span = { (jp: Jump) in Int(v * jp.air) }   // ground passed over during a jump
        // boxes, then monsters, then coins. A "monster" in a row of coins, level with one and close
        // beside it, is a red gem of the pattern (castle, 11-30): ranked as a coin.
        let coins = sc.air.filter { $0.kind == .coin }
        func rank(_ th: Thing) -> Int {
            if th.kind == .box { return 0 }
            if th.kind == .mob { return coins.contains(where: { abs($0.y0 - th.y0) <= 10 && abs($0.y1 - th.y1) <= 14 && $0.x0 - th.x1 < 70 && th.x0 - $0.x1 < 70 }) ? 2 : 1 }
            return 2
        }
        // a coin jump that would still be in the air when a monster's or box's jump comes due waits
        // for that one (else the hop takes the gem row and the bat goes by: 87 of 185 bat plans, 11-30)
        if let pl = plans.filter({ $0.due <= 0 }).min(by: { (rank($0.th), $0.due) < (rank($1.th), $1.due) }),
           let up = plans.filter({ rank($0.th) < rank(pl.th) && $0.due < pl.jp.air + 0.1 }).min(by: { $0.due < $1.due }) {
            d.why = String(format: "hold: %@ jump due in %.2fs before the %@", up.th.kind.rawValue, up.due, rank(pl.th) == 2 ? "coins" : pl.th.kind.rawValue)
            return d
        }
        if let pl = plans.filter({ $0.due <= 0 }).min(by: { (rank($0.th), $0.due) < (rank($1.th), $1.due) }) {
            // a ground monster that comes first and would pass under the jump: stay down for it
            // (a box still wins: it starts an event; monsters come before coins)
            if pl.th.kind != .box, !learning, let m = sc.ground.first(where: { $0.x0 - front < span(pl.jp) && $0.x1 > front }), m.x0 <= pl.th.x0 {
                d.why = "hold: ground monster at +\(m.x0 - front) before the flying one"
                return d
            }
            guard onFloor else { d.why = "hold: \(pl.th.kind.rawValue) jump due, waiting to land"; return d }
            if pl.th.kind == .box { boxNearUntil = t + pl.jp.air + 1.5 }
            if pl.th.kind == .mob { expectKill(im, pl.th, t: t, within: pl.jp.air + 0.3, what: "flying") }
            return fire(pl.jp, "\(pl.th.kind.rawValue) at +\(pl.th.x0 - front) y\(pl.th.y0)-\(pl.th.y1)")
        }
        // a jump due before a spam burst would be down again: stay on the floor for it
        if let pl = plans.filter({ $0.due < spamHorizon }).min(by: { (rank($0.th), $0.due) < (rank($1.th), $1.due) }) {
            d.why = String(format: "hold: %@ jump due in %.2fs", pl.th.kind.rawValue, pl.due)
            return d
        }
        // 4. a ground monster on its way: stay on the floor so the slayer runs into it
        if let m = groundMob, !learning { d.why = "hold: ground monster at +\(m.x0 - front)"; return d }
        // a new map: just run while it learns what's scenery
        if learning { return d }
        // a box was just bumped or sits close: a hop would land on it
        if t < boxNearUntil || sc.air.contains(where: { $0.kind == .box && $0.x0 < g.px(cfg.playerX1 + 0.08) }) { return d }
        // 5. spam short taps
        guard cfg.spam, t - lastSpamT >= cfg.spamGapMs / 1000 else { return d }
        lastSpamT = t; lastJumpT = t; spams += 1
        d.spam = true
        return d
    }
}

/// The purple (Special Random) box's x (left edge, image pixels) when one is anywhere from just
/// behind the slayer to the edge of the view, from the top of the jump band down to head height.
func purpleBoxNear(_ im: Img, _ g: Geo, _ cfg: Config, lookTo: Double) -> Int? {
    var n = 0, x0 = Int.max, x1 = 0, y0 = Int.max, y1 = 0
    for y in stride(from: g.py(cfg.airY0), to: g.py(cfg.floorY - cfg.bodyH * 0.5), by: 3) {
        for x in stride(from: g.px(ANDROID != nil ? 0.20 : cfg.playerX0 - 0.05), to: g.px(lookTo), by: 3) {
            let (r, gg, b) = im.rgb(x, y)
            if isPurpleBox(r, gg, b) { n += 1; x0 = min(x0, x); x1 = max(x1, x); y0 = min(y0, y); y1 = max(y1, y) }
        }
    }
    // box-sized: a few dozen purple pixels in a square well under a fifth of the screen, filling
    // much of it (the purple soul particles flying to the counter are scattered specks)
    let samples = Double((x1 - x0) / 3 + 1) * Double((y1 - y0) / 3 + 1)
    if ProcessInfo.processInfo.environment["ISB_DEBUG_PURPLE"] != nil && n >= 10 {
        print(String(format: "purple: %d px over %dx%d (fill %.2f)", n, x1 - x0, y1 - y0, Double(n) / samples))
    }
    // (the box is ~42 px square with ~120-160 purple samples, at least half filled)
    let lo = g.h * 3 / 100, hi = g.h / 5
    guard n >= 50, (lo...hi).contains(x1 - x0), (lo...hi).contains(y1 - y0), Double(n) >= samples * cfg.purpleFill else { return nil }
    return x0
}

/// Share of the sprint button still under the recharge sweep (dark navy). The white runner is
/// uncovered long before the sweep finishes, so whiteness alone says "ready" seconds too early.
func sprintSweepShare(_ im: Img, _ g: Geo, _ cfg: Config) -> Double {
    let x0 = g.px(cfg.sprintX - 0.040), x1 = g.px(cfg.sprintX + 0.040)
    let y0 = g.py(cfg.sprintY - 0.057), y1 = g.py(cfg.sprintY + 0.053)
    var dark = 0, blue = 0
    for y in stride(from: y0, to: y1, by: 2) { for x in stride(from: x0, to: x1, by: 2) {
        let (r, gg, b) = im.rgb(x, y)
        if r < 50 && b > 120 && b - gg > 60 { blue += 1 }                       // lit button blue
        else if r < 45 && gg < 70 && b >= 30 && b <= 120 && b - r > 20 { dark += 1 }  // swept (dimmed) blue
    } }
    return Double(dark) / Double(max(1, dark + blue))
}

/// Purple pixels of the soul icon in the kill popup ("+124 <soul>" over "+53 Qi"): every kill
/// shows it, a coin pickup doesn't. The game's own word that something was a monster.
func soulPixels(_ im: Img, _ g: Geo) -> Int {
    var n = 0
    for y in stride(from: g.py(0.80), to: g.py(0.90), by: 2) {
        for x in stride(from: g.px(0.38), to: g.px(0.64), by: 2) {
            let (r, gg, b) = im.rgb(x, y)
            if b > 170 && r > 90 && r < 190 && gg < 130 && b - gg > 80 { n += 1 }
        }
    }
    return n
}

// ── the rooms (castle map) ──
// Now and then the run stops in a series of rooms the slayer walks through: no sprint button,
// hold a side of the screen to walk, and at a door a "!" bubble shows over it; tap the
// bubble to go through.
func sprintButtonVisible(_ im: Img, _ g: Geo, _ cfg: Config) -> Bool {
    var n = 0, tot = 0
    for y in stride(from: g.py(cfg.sprintY - 0.05), to: g.py(cfg.sprintY + 0.05), by: 3) {
        for x in stride(from: g.px(cfg.sprintX - 0.035), to: g.px(cfg.sprintX + 0.035), by: 3) {
            let (r, gg, b) = im.rgb(x, y)
            // button blue, lit (10,67,180) or swept (6,27,52): more green than red, which room
            // floors (30,27,58) don't have
            if r < 60 && gg - r >= 12 && b - gg >= 15 { n += 1 }
            else if r > 110 && b > 190 && b - r > 35 && gg > r { n += 1 }   // the pale flash as sprint fires
            tot += 1
        }
    }
    return Double(n) / Double(max(1, tot)) > 0.35
}
/// The shop's bag button (bottom right): a grey square (yellow when something is affordable) with a peach bag in it. It shows in every normal
/// run; with it up, a missing sprint button isn't the rooms: after an ascension Sprint is unbought and
/// the bot walked "rooms" through the fresh run for 14 minutes, no shop rounds, no rebuild (12-05 10:20).
func bagShares(_ im: Img, _ g: Geo, _ cfg: Config) -> (grey: Double, tan: Double) {
    var grey = 0, tan = 0, tot = 0
    for y in stride(from: g.py(cfg.bagButton.1 + BOTTOM_DY - 0.05), to: g.py(cfg.bagButton.1 + BOTTOM_DY + 0.05), by: 3) {
        for x in stride(from: g.px(cfg.bagButton.0 - 0.03), to: g.px(cfg.bagButton.0 + 0.03), by: 3) {
            let (r, gg, b) = im.rgb(x, y)
            if abs(r - gg) < 22 && abs(gg - b) < 28 && r > 100 && r < 200 { grey += 1 }        // the button's green-grey
            else if r > 190 && gg > 170 && b < 120 && abs(r - gg) < 45 { grey += 1 }   // lit yellow (something affordable)
            else if r > 190 && r - gg > 20 && gg > 120 && b > 95 && gg - b > 10 { tan += 1 }   // the bag's peach (lava, sand: b low)
            tot += 1
        }
    }
    return (Double(grey) / Double(max(1, tot)), Double(tan) / Double(max(1, tot)))
}
/// (the button's colour alone: lava and sand read 0.00, the button 0.31-0.45; mid-pulse it can read low,
/// but the rooms take 15 frames in a row without it)
func bagVisible(_ im: Img, _ g: Geo, _ cfg: Config) -> Bool { bagShares(im, g, cfg).grey > 0.25 }
/// The "!" bubble: red exclamation pixels with white bubble around them. Returns its centre.
func exclaimBubble(_ im: Img, _ g: Geo) -> (Double, Double)? {
    var rx = 0, ry = 0, rn = 0
    for y in stride(from: g.py(0.30), to: g.py(0.70), by: 2) {
        for x in stride(from: g.px(0.05), to: g.px(0.95), by: 2) {
            let (r, gg, b) = im.rgb(x, y)
            guard r > 170 && gg < 70 && b < 70 else { continue }
            // white bubble just beside it
            // (the bubble is a light blue-grey, ~192,204,220)
            func pale(_ c: (Int, Int, Int)) -> Bool { c.0 > 175 && c.1 > 185 && c.2 > 200 }
            if pale(im.rgb(min(im.w - 1, x + 10), y)) && pale(im.rgb(max(0, x - 10), y)) { rx += x; ry += y; rn += 1 }
        }
    }
    guard rn >= 5 else { return nil }
    return (Double(rx / rn - g.x) / Double(g.w), Double(ry / rn - g.y) / Double(g.h))
}
/// The slayer's x in the rooms (fraction): the column with the most changed... no — the most
/// skin/hair pixels between the room's floor height and above it.
func slayerX(_ im: Img, _ g: Geo) -> Double? {
    var cols = [Int](repeating: 0, count: im.w / 4 + 1)
    for y in stride(from: g.py(0.50), to: g.py(0.80), by: 2) {
        for x in stride(from: 0, to: im.w, by: 4) {
            let (r, gg, b) = im.rgb(x, y)
            if r > 150 && r - gg > 40 && r - b > 50 && gg > 60 { cols[x / 4] += 1 }   // skin, light hair
        }
    }
    guard let best = cols.indices.max(by: { cols[$0] < cols[$1] }), cols[best] >= 3 else { return nil }
    return Double(best * 4 - g.x) / Double(g.w)
}
/// Change between two frames in the band the slayer walks in.
func bandDiff(_ a: Img, _ b: Img, _ g: Geo) -> Double {
    guard a.w == b.w && a.h == b.h else { return 999 }
    var best = 0
    for x in stride(from: 0, to: a.w, by: 6) {
        var d = 0
        for y in stride(from: g.py(0.50), to: g.py(0.80), by: 4) {
            let (r1, g1, b1) = a.rgb(x, y), (r2, g2, b2) = b.rgb(x, y); d += abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2)
        }
        best = max(best, d)
    }
    return Double(best) / 100
}
/// How different two frames are (mean abs difference on a coarse grid): ~0 when nothing moves.
func frameDiff(_ a: Img, _ b: Img) -> Double {
    guard a.w == b.w && a.h == b.h else { return 999 }
    var d = 0, n = 0
    for y in stride(from: a.h / 10, to: a.h * 9 / 10, by: 12) {
        for x in stride(from: 0, to: a.w, by: 12) {
            let (r1, g1, b1) = a.rgb(x, y), (r2, g2, b2) = b.rgb(x, y)
            d += abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2); n += 1
        }
    }
    return Double(d) / Double(max(1, n))
}

func sprintCharged(_ im: Img, _ g: Geo, _ cfg: Config) -> Bool {
    if TOUCH { return sprintSweepShare(im, g, cfg) < cfg.sprintSweepMax && sprintWhite(im, g, cfg) >= cfg.sprintReady }
    return sprintWhite(im, g, cfg) >= cfg.sprintReady
}
func sprintWhite(_ im: Img, _ g: Geo, _ cfg: Config) -> Double {
    let x0 = g.px(cfg.sprintX - 0.027), x1 = g.px(cfg.sprintX + 0.028)
    let y0 = g.py(cfg.sprintY - 0.048), y1 = g.py(cfg.sprintY + 0.052)
    var n = 0, tot = 0
    for y in stride(from: y0, to: y1, by: 2) { for x in stride(from: x0, to: x1, by: 2) {
        let (r, gg, b) = im.rgb(x, y); if r > 200 && gg > 200 && b > 200 { n += 1 }; tot += 1 } }
    return Double(n) / Double(max(1, tot))
}



// ══════════════════════════ Bonus Stage player (Android) ══════════════════════════
// The stage scrolls the slayer right over platforms and pits; falling costs time. With the
// emulator's touches landing ~0.13 s after they're sent, every time, it plays reactively: read the
// ground ahead (groundMap, from the iPad-era player), track the scroll speed by matching the ground
// between frames, and at the last moment before running into a pit or a wall, jump with the
// shortest hold whose filmed curve (cfg.jumps) lands on ground. No spam taps in here: a tap in
// the air is a hop of its own.
func bonusSolid(_ c: (Int, Int, Int)) -> Bool {
    let (r, g, b) = c
    if g > r + 40 && g + 10 > b && g > 90 && !(r < 90 && g > 195 && b > 175) { return true }   // grass (not an orb)
    if r > 95 && r < 215 && g > 50 && g < 145 && b > 50 && b < 115 && r > g + 30 { return true }   // dirt, wood
    if abs(r - g) < 28 && abs(g - b) < 22 && r > 80 && r < 205 && g <= r + 6 { return true }   // stone, blocks, carved columns
    return false
}
func isOrb(_ c: (Int, Int, Int)) -> Bool { c.0 < 95 && c.1 > 190 && c.2 > 170 && c.2 < c.1 + 30 }
/// Film the emulator's screen for the next ~3 minutes (a Bonus Stage) to shots/bonus-<time>.mp4,
/// with Android's own screenrecord (a second capture of the window could stall the bot's).
/// The user playing a Bonus Stage: the screen (back-to-back 170 s screenrecord pieces, the most one
/// can run) and every touch (`getevent -lt`: press times and hold lengths), into shots/user-bonus-<time>*.
final class UserRecorder {
    private var procs: [Process] = []
    private var stopFile = ""
    private(set) var base = ""
    func start(name: String = "user-bonus") {
        let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
        base = "\(ROOT)/shots/\(name)-\(f.string(from: Date()))"
        stopFile = base + ".stop"
        try? FileManager.default.createDirectory(atPath: "\(ROOT)/shots", withIntermediateDirectories: true)
        let a = "'\(ADB)' -s \(ANDROID ?? "emulator-5554")"
        func run(_ cmd: String) { let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", cmd]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run(); procs.append(p) }
        // (pull only once the emulator's screenrecord has really exited: pulled at once, a stage film
        // came out a 3 KB stub while the recorder was still writing, 14:46)
        // (a file of its own on the emulator: two recorders sharing one name overwrote a stage's film, 14:48)
        let dev = "/sdcard/isb-" + (base as NSString).lastPathComponent + ".mp4"
        run("i=1; while [ ! -f '\(stopFile)' ] && kill -0 \(getpid()) 2>/dev/null; do \(a) shell screenrecord --time-limit 170 '\(dev)'; n=0; while \(a) shell pgrep -f '\(dev)' >/dev/null && [ $n -lt 40 ]; do sleep 0.5; n=$((n+1)); done; sleep 1; \(a) pull '\(dev)' '\(base)-'$i'.mp4'; \(a) shell rm -f '\(dev)'; i=$((i+1)); done")
        // (the device's uptime first: getevent's timestamps are on that clock, to line touches up with the film)
        run("(echo uptime $(\(a) shell cat /proc/uptime); \(a) shell getevent -lt) > '\(base).events'")
    }
    func stop() {
        guard !base.isEmpty else { return }
        FileManager.default.createFile(atPath: stopFile, contents: Data())
        let a = "'\(ADB)' -s \(ANDROID ?? "emulator-5554")"
        let k = Process(); k.executableURL = URL(fileURLWithPath: "/bin/sh")
        k.arguments = ["-c", "\(a) shell pkill -INT screenrecord; \(a) shell pkill getevent"]; try? k.run(); k.waitUntilExit()
        for p in procs where p.isRunning && p == procs.last { p.terminate() }   // (the local getevent pipe)
        procs = []; base = ""
    }
    /// stop, then (in the background, once its first piece is pulled) map the film and merge it into
    /// the master map: the next stage plans from what this one saw
    func stopAndLearn() {
        let b = base
        stop()
        guard !b.isEmpty else { return }
        let me = CommandLine.arguments[0], mp = "\(ROOT)/maps/stage-" + (b as NSString).lastPathComponent
        let env = "ISB_ROOT='\(ROOT)' ISB_ANDROID='\(ANDROID ?? "")'"
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "export PATH=/opt/homebrew/bin:$PATH; n=0; while [ ! -s '\(b)-1.mp4' ] && [ $n -lt 60 ]; do sleep 1; n=$((n+1)); done; sleep 3; ffmpeg -v error -i '\(b)-1.mp4' -vf fps=30 -f rawvideo -pix_fmt rgba - | \(env) '\(me)' bonusmap 1720 820 '\(mp)' 30 >> '\(ROOT)/maps/learn.log' 2>&1; \(env) '\(me)' bonusmerge '\(ROOT)/maps/bonus' '\(mp)' >> '\(ROOT)/maps/learn.log' 2>&1"]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
let userRecorder = UserRecorder()
let stageRecorder = UserRecorder()

/// How far the terrain moved left between two frames (px), by matching a textured band of it
/// (ground, dirt dots, grass, rock) pixel by pixel; nil if nothing matches well. More reliable than the
/// ground outline on flat stretches, where the outline is the same at every shift.
func bandShift(_ a: Img, _ b: Img, maxShift: Int = 90) -> Int? {
    let W = a.w, H = a.h, y0 = Int(0.30 * Double(H)), y1 = Int(0.95 * Double(H))
    let x0 = Int(0.30 * Double(W)), x1 = W - maxShift - 4
    var best = Double.infinity, bestS = -1, second = Double.infinity
    for s in 0...maxShift {
        var sad = 0, n = 0
        var y = y0
        while y < y1 {
            var x = x0
            while x < x1 {
                let (r1, g1, b1) = a.rgb(x + s, y), (r2, g2, b2) = b.rgb(x, y)
                // (ground and rock only: the sky and its clouds scroll slower, which pulled the
                // measured speed ~25% short, 16:05)
                if (b2 > r2 + 40 && b2 > g2 + 30) || (b1 > r1 + 40 && b1 > g1 + 30) { x += 6; continue }
                sad += abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2); n += 1
                x += 6
            }
            y += 10
        }
        guard n > 200 else { continue }
        let e = Double(sad) / Double(n)
        if e < best { second = best; best = e; bestS = s } else if e < second { second = e }
    }
    return bestS >= 0 ? bestS : nil
}

/// A Bonus Stage stretch planned on its map (see `isb bonusmap`): the slayer runs right at the
/// section's speed; a press makes the jump of that hold (cfg.jumps: feet height over time, the touch
/// delay included); past a curve's peak it falls freely; a ceiling stops the rise; a wall stops the
/// run; a pit, water or the bottom of the screen loses the run. Every grounded moment is a node: walk
/// on, or press one of the holds; the plan keeps the path with the most orbs, then the fewest jumps.
final class BonusPlan {
    let grid: [[UInt8]], gx0: Int, cell = 4, rows: Int
    let jumps: [Jump]
    let H = 820.0
    // (no stepping up: a one-block step in the ground stopped the slayer for the rest of a stage, 13:39)
    let bodyHalf = 22, bodyH = 108, step = 4
    let gravity = 4000.0                     // px/s², from the descents of the filmed curves
    let dt = 1.0 / 60
    init(grid: [[UInt8]], x0: Int, cfg: Config) {
        self.grid = grid; gx0 = x0; rows = grid.first?.count ?? 0
        jumps = cfg.jumps.sorted { $0.holdMs < $1.holdMs }
    }
    @inline(__always) func at(_ x: Int, _ y: Int) -> UInt8 {
        let c = (x - gx0) / cell, r = y / cell
        guard c >= 0, c < grid.count, r >= 0 else { return UInt8(ascii: ".") }
        guard r < rows else { return UInt8(ascii: "#") }
        let v = grid[c][r]
        return v == UInt8(ascii: "?") ? (c > 0 ? grid[c - 1][r] : UInt8(ascii: ".")) : v
    }
    @inline(__always) func solid(_ x: Int, _ y: Int) -> Bool { at(x, y) == UInt8(ascii: "#") }
    /// solid under the feet span at height y
    func support(_ x: Int, _ y: Int) -> Bool { stride(from: x - bodyHalf, through: x + bodyHalf, by: 4).contains { solid($0, y) } }
    func wall(_ x: Int, _ y: Int) -> Bool {
        stride(from: y - bodyH, through: y - step, by: 4).contains { solid(x + bodyHalf + 2, $0) }
    }
    func ceiling(_ x: Int, _ y: Int) -> Bool { stride(from: x - bodyHalf + 6, through: x + bodyHalf - 6, by: 4).contains { solid($0, y - bodyH) } }
    func orbsIn(_ x: Int, _ y: Int, _ seen: inout Set<Int>) -> Int {
        var n = 0
        for yy in stride(from: y - bodyH, through: y, by: 4) { for xx in stride(from: x - bodyHalf - 8, through: x + bodyHalf + 8, by: 4) {
            if at(xx, yy) == UInt8(ascii: "o") { let k = ((xx - gx0) / cell) * 1000 + yy / cell; if seen.insert(k).inserted { n += 1 } }
        } }
        return n
    }
    /// the ground top under x near y (snap within a step), else nil
    func groundTop(_ x: Int, _ y: Int) -> Int? {
        var yy = y - step
        while yy <= y + 4 { if support(x, yy) { return yy } ; yy += 2 }
        return nil
    }
    struct Out { var x: Int; var y: Int; var t: Double; var orbs: Int; var dead: Bool; var trace: [(Int, Int)] }
    /// fly from (x, y) with an optional jump curve until grounded again (or lost)
    func fly(_ x0: Int, _ y0: Int, _ j: Jump?, _ speed: Double) -> Out {
        var x = Double(x0), y = Double(y0), t = 0.0, vy = 0.0, rising = j != nil, orbs = 0
        var seen = Set<Int>(), tr: [(Int, Int)] = []
        let peakT = j?.pts.max(by: { $0.1 < $1.1 })?.0 ?? 0
        var freeFrom = -1.0
        while t < 3 {
            t += dt
            let nx = x + speed * dt
            if !wall(Int(nx), Int(y)) { x = nx }
            if rising, let jj = j {
                if t <= peakT {
                    let h = interp(jj, t) * H
                    let ny = Double(y0) - h
                    if ceiling(Int(x), Int(ny)) { rising = false; vy = 0; freeFrom = t } else { y = ny }
                } else { rising = false; vy = 0; freeFrom = t }
            } else {
                if freeFrom < 0 { freeFrom = t }
                let ny = y + vy * dt + 0.5 * gravity * dt * dt
                vy += gravity * dt
                // landing: crossed a solid top on the way down
                var yy = Int(y); var landed: Int? = nil
                while yy <= Int(ny) { if support(Int(x), yy) { landed = yy; break }; yy += 2 }
                if let l = landed, vy > 0 { y = Double(l); orbs += orbsIn(Int(x), Int(y), &seen); tr.append((Int(x), Int(y))); return Out(x: Int(x), y: l, t: t, orbs: orbs, dead: false, trace: tr) }
                y = ny
            }
            orbs += orbsIn(Int(x), Int(y), &seen)
            tr.append((Int(x), Int(y)))
            if y > H - 4 || at(Int(x), Int(y)) == UInt8(ascii: "~") { return Out(x: Int(x), y: Int(y), t: t, orbs: orbs, dead: true, trace: tr) }
            // a jump's own start: still on the floor until the curve leaves it
            if rising, let jj = j, t < peakT, interp(jj, t) == 0 { continue }
        }
        return Out(x: Int(x), y: Int(y), t: t, orbs: orbs, dead: true, trace: tr)
    }
    func interp(_ j: Jump, _ t: Double) -> Double {
        for i in 1..<j.pts.count where j.pts[i].0 >= t {
            let (t0, h0) = j.pts[i - 1], (t1, h1) = j.pts[i]
            return h0 + (h1 - h0) * (t - t0) / max(1e-6, t1 - t0)
        }
        return 0
    }
    struct Press { let x: Int; let hold: Double }
    struct Result { var presses: [Press]; var orbs: Int; var endX: Int; var dead: Bool; var trace: [(Int, Int)] }
    func solve(from x0: Int, to x1: Int, speed: Double, feetY: Int? = nil, blocked: Bool = false) -> Result {
        // the starting ground: under the given feet (snapped to the ground near them), else the topmost
        var y0 = 0
        if let fy = feetY, let g = stride(from: fy - 40, through: fy + 40, by: 2).first(where: { support(x0, $0) }) { y0 = g }
        else { for yy in stride(from: 0, to: Int(H), by: 2) where support(x0, yy) { y0 = yy; break } }
        struct Node { var x: Int; var y: Int; var orbs: Int; var jumps: Int; var parent: Int; var press: Press?; var trace: [(Int, Int)] }
        var nodes: [Node] = [Node(x: x0, y: y0, orbs: 0, jumps: 0, parent: -1, press: nil, trace: [])]
        var best: [Int: Int] = [:]            // key -> node index
        func key(_ x: Int, _ y: Int) -> Int { (x / 6) * 1000 + y / 6 }
        var queue = [0]
        var farthest = 0
        func better(_ a: Node, _ b: Node) -> Bool { a.orbs != b.orbs ? a.orbs > b.orbs : a.jumps < b.jumps }
        func add(_ n: Node) {
            let k = key(n.x, n.y)
            if let i = best[k] { if better(n, nodes[i]) { nodes[i] = n } ; return }
            nodes.append(n); best[k] = nodes.count - 1; queue.append(nodes.count - 1)
        }
        var qi = 0
        while qi < queue.count {
            // process in order of x
            queue[qi...].sort { nodes[$0].x < nodes[$1].x }
            let i = queue[qi]; qi += 1
            let n = nodes[i]
            if nodes[farthest].x < n.x || (nodes[farthest].x == n.x && better(n, nodes[farthest])) { farthest = i }
            if n.x >= x1 { continue }
            var seen = Set<Int>()
            // walk one step (not from the start when the slayer is seen standing still: something there
            // stops it that the map doesn't show, so the plan has to jump now, 14:45-15:50)
            let nx = n.x + Int((speed * dt).rounded())
            if !(blocked && i == 0) && !wall(nx, n.y) {
                if let g = groundTop(nx, n.y) {
                    let o = orbsIn(nx, g, &seen)
                    add(Node(x: nx, y: g, orbs: n.orbs + o, jumps: n.jumps, parent: i, press: nil, trace: [(nx, g)]))
                } else {
                    let f = fly(n.x, n.y, nil, speed)
                    if !f.dead { add(Node(x: f.x, y: f.y, orbs: n.orbs + f.orbs, jumps: n.jumps, parent: i, press: nil, trace: f.trace)) }
                }
            }
            // or jump
            for j in jumps {
                let f = fly(n.x, n.y, j, speed)
                if !f.dead && f.x > n.x { add(Node(x: f.x, y: f.y, orbs: n.orbs + f.orbs, jumps: n.jumps + 1, parent: i, press: Press(x: n.x, hold: j.holdMs), trace: f.trace)) }
            }
        }
        // the best node at or past x1 (else the farthest reached)
        let ends = nodes.indices.filter { nodes[$0].x >= x1 }
        let endI = ends.max { better(nodes[$1], nodes[$0]) } ?? farthest
        var presses: [Press] = [], trace: [(Int, Int)] = []
        var c = endI
        while c >= 0 { if let p = nodes[c].press { presses.append(p) }; trace = nodes[c].trace + trace; c = nodes[c].parent }
        return Result(presses: presses.reversed(), orbs: nodes[endI].orbs, endX: nodes[endI].x, dead: ends.isEmpty, trace: trace)
    }
    /// the stretch's grid with the planned path drawn on it (one pixel per cell)
    func render(_ r: Result, from x0: Int, to x1: Int, out: String) {
        let c0 = max(0, (x0 - gx0) / cell), c1 = min(grid.count, (x1 - gx0) / cell + 40)
        let w = c1 - c0, h = rows
        var px = [UInt8](repeating: 0, count: w * h * 4)
        for c in 0..<w { for rr in 0..<h {
            let v = grid[c0 + c][rr]
            let col: (UInt8, UInt8, UInt8) = v == UInt8(ascii: "#") ? (150, 90, 80) : v == UInt8(ascii: "~") ? (60, 120, 230) : v == UInt8(ascii: "o") ? (0, 255, 230) : v == UInt8(ascii: "x") ? (220, 60, 220) : (30, 30, 60)
            let i = (rr * w + c) * 4; px[i] = col.0; px[i + 1] = col.1; px[i + 2] = col.2; px[i + 3] = 255
        } }
        for (x, y) in r.trace { let c = (x - gx0) / cell - c0, rr = y / cell
            for dy in 0..<(bodyH / cell) where c >= 0 && c < w && rr - dy >= 0 && rr - dy < h && dy % 6 == 0 { let i = ((rr - dy) * w + c) * 4; px[i] = 255; px[i + 1] = 255; px[i + 2] = 0 } }
        for p in r.presses { let c = (p.x - gx0) / cell - c0; if c >= 0 && c < w { for rr in 0..<6 { let i = (rr * w + c) * 4; px[i] = 255; px[i + 1] = 0; px[i + 2] = 0 } } }
        savePNG(Img(px: px, w: w, h: h), out)
    }
}

/// A Bonus Stage played from its map (android/maps/bonus.json + .png, from `isb bonusmap`): the
/// stretch is planned once (BonusPlan, one plan per section speed), the slayer is placed on the map
/// every frame (the frame matched against the stitched picture: everywhere at the start or after a
/// fall, near the last place otherwise, scroll from frame to frame in between), and each planned
/// press is sent as the slayer reaches its spot. Past the map's end it hands back (nil) to the
/// reactive player.
final class MapReplay {
    let pic: Img, mapEnd: Int
    var plan: [BonusPlan.Press]
    let bp: BonusPlan
    var segs: [(x0: Int, x1: Int, v: Double)] = []
    var stalledSince: Double? = nil
    let slayerX = 172.0                       // the slayer's centre on the 1720-wide screen (its plume)
    var X: Double? = nil, last: Img? = nil, lastT = 0.0, speed = 0.0, next = 0, frames = 0, lostFrames = 0
    var known = 0.0, lastErr = 0.0          // the last place it was surely placed (world x of the screen's left edge)
    // the stage's first water (a pit near section 1's start): seeing its left edge on screen fixes
    // where the slayer is exactly; flat ground alone can't (both matchers guessed 1,300 px early, 14:51)
    var water0: Int? = nil, anchored = false
    var recorded: (Int, Int)? = nil
    init?(prefix: String, cfg: Config) {
        guard let d = FileManager.default.contents(atPath: prefix + ".json"),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let gridS = m["grid"] as? [String], let gx0 = m["gridX0"] as? Int,
              let fr = m["frames"] as? [[Double]], let pic = loadPNGFull(prefix + ".png") else { return nil }
        self.pic = pic
        bp = BonusPlan(grid: gridS.map { Array($0.utf8) }, x0: gx0, cfg: cfg)
        mapEnd = gx0 + gridS.count * 4
        let tilde = UInt8(ascii: "~")
        if let i = gridS.firstIndex(where: { col in col.utf8.dropFirst(150).filter { $0 == tilde }.count >= 3 }) { water0 = gx0 + i * 4 }
        // sections: stretches the film ran at a steady speed (dX/dt over 1 s), each planned at its own
        var segs: [(x0: Int, x1: Int, v: Double)] = []
        var i = 0
        while i + 30 < fr.count {
            let v = (fr[i + 30][1] - fr[i][1]) / max(0.001, fr[i + 30][0] - fr[i][0])
            let x = Int(fr[i][1]) + Int(slayerX)
            if v > 300 {
                if let l = segs.last, abs(l.v - v) < 60, x - l.x1 < 400 { segs[segs.count - 1].x1 = x + Int(v) }
                else { segs.append((x, x + Int(v), v)) }
            }
            i += 15
        }
        // the plan is saved next to the map (planning takes a few seconds) and reused while the map is unchanged
        let cache = prefix + ".plan.json"
        let mapDate = (try? FileManager.default.attributesOfItem(atPath: prefix + ".json")[.modificationDate] as? Date) ?? Date()
        if let cd = (try? FileManager.default.attributesOfItem(atPath: cache)[.modificationDate] as? Date), cd > mapDate,
           let pd = FileManager.default.contents(atPath: cache), let pj = try? JSONSerialization.jsonObject(with: pd) as? [[Double]] {
            plan = pj.map { BonusPlan.Press(x: Int($0[0]), hold: $0[1]) }
            self.segs = segs
            useRecorded(prefix)
            return
        }
        var all: [BonusPlan.Press] = []
        for sg in segs where sg.x1 - sg.x0 > 1500 {
            let r = bp.solve(from: max(sg.x0, gx0 + 200), to: min(sg.x1, mapEnd - 200), speed: sg.v)
            log(String(format: "bonus map: x %d-%d at %.0f px/s: %d jumps planned%@", sg.x0, sg.x1, sg.v, r.presses.count, r.dead ? " (no safe way past x \(r.endX))" : ""))
            all += r.presses
        }
        plan = all
        self.segs = segs
        try? ("[" + all.map { "[\($0.x),\($0.hold)]" }.joined(separator: ",") + "]").write(toFile: cache, atomically: true, encoding: .utf8)
        useRecorded(prefix)
    }
    /// A run that cleared a stretch (`<prefix>.recorded.json`: {from, to, presses [[x, holdMs]]}, the
    /// user's 11:22 section 1, 50/50): its presses replace the planned ones there. The stage is fixed,
    /// so the same presses at the same places should clear it again; the planner keeps the rest.
    func useRecorded(_ prefix: String) {
        guard let d = FileManager.default.contents(atPath: prefix + ".recorded.json"),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        // {"runs": [{from, to, presses, source}]} (one run per stretch that someone cleared), or one run
        let runs = (j["runs"] as? [[String: Any]]) ?? [j]
        for r in runs {
            guard let a = r["from"] as? Int, let b = r["to"] as? Int, let ps = r["presses"] as? [[Double]] else { continue }
            let rec = ps.map { BonusPlan.Press(x: Int($0[0]), hold: $0[1]) }
            plan = (plan.filter { $0.x < a || $0.x > b } + rec).sorted { $0.x < $1.x }
            recorded = (a, b)
            log("bonus map: \(rec.count) recorded presses for x \(a)-\(b) (\(r["source"] as? String ?? "a run that cleared it"))")
        }
    }
    /// The map column (quarter scale) where this frame's left edge is, near `around` (or anywhere)
    /// (terrain pixels only: the sky scrolls at its own pace, and section 1 repeats one pattern three
    /// times, so the search stays between `lo` and `hi` map columns)
    func locate(_ im: Img, lo: Int, hi: Int, step: Int = 1) -> (col: Int, err: Double) {
        var pts: [(Int, Int, Int, Int, Int)] = []      // live x, y, r, g, b of terrain samples
        for y in stride(from: Int(0.25 * Double(im.h)), to: Int(0.95 * Double(im.h)), by: 10) {
            for x in stride(from: 320, to: im.w - 8, by: 8) {
                let (r, g, b) = im.rgb(x, y)
                if b > r + 40 && b > g + 30 { continue }      // sky
                pts.append((x / 4, y / 4, r, g, b))
            }
        }
        let lo = max(0, lo), hi = min(pic.w - im.w / 4 - 1, hi)
        guard hi > lo, pts.count > 50 else { return (0, .infinity) }
        var best = Double.infinity, bestC = lo
        for c in stride(from: lo, through: hi, by: step) {
            var sad = 0
            for p in pts { let (r2, g2, b2) = pic.rgb(c + p.0, p.1); sad += abs(p.2 - r2) + abs(p.3 - g2) + abs(p.4 - b2) }
            let e = Double(sad) / Double(pts.count)
            if e < best { best = e; bestC = c }
        }
        return (bestC, best)
    }
    /// The world x of this frame's left edge, by matching which cells are rock in the frame against the
    /// map's grid (colour-free: orbs, the slayer, shading and the sky don't count). Searched between
    /// lo and hi (world px); returns the best x and its share of mismatched cells.
    func locateGrid(_ im: Img, lo: Int, hi: Int, step: Int = 4, at here: Int? = nil) -> (x: Int, err: Double, hereErr: Double) {
        var pts: [(Int, Int, Bool)] = []                 // live x, map row, rock?
        for y in stride(from: Int(0.30 * Double(im.h)), to: Int(0.95 * Double(im.h)), by: 8) {
            for x in stride(from: 320, to: im.w - 8, by: 8) {
                let c = im.rgb(x, y); if isOrb(c) { continue }
                pts.append((x, y, bonusSolid(c)))
            }
        }
        guard pts.count > 100 else { return (0, 1, 1) }
        func err(_ X: Int) -> Double { var bad = 0; for p in pts { if bp.solid(X + p.0, p.1) != p.2 { bad += 1 } }; return Double(bad) / Double(pts.count) }
        var best = 1.0, bestX = lo
        for X in stride(from: lo, through: hi, by: step) { let e = err(X); if e < best { best = e; bestX = X } }
        return (bestX, best, here.map { err($0) } ?? 1)
    }
    /// this frame: the hold to send now (and the delay before it), or nil past the map
    func step(_ im: Img, t: Double) -> (hold: Double?, delay: Double, why: String)? {
        frames += 1
        if let x = X, let l = last, let s = bandShift(l, im) { X = x + Double(s); if t > lastT { speed = speed * 0.7 + Double(s) / (t - lastT) * 0.3 } }
        // place it on the map: from the last sure place onward when lost (the stage starts at the
        // map's start), else near the dead-reckoned place every 4th frame; a poor match keeps dead reckoning
        // (by the rock grid, not colours: colour matching placed the slayer 250 px early at the stone
        // steps, on "flat ground", so the plan walked on into them, 14:45)
        // the anchor: the first water's left edge, once it's well inside the screen
        if !anchored, let w0 = water0, frames < 600 {
            let ys = stride(from: Int(0.80 * Double(im.h)), to: Int(0.95 * Double(im.h)), by: 6).map { $0 }
            func water(_ c: (Int, Int, Int)) -> Bool { c.2 >= 140 && c.2 > c.0 + 50 && c.1 > c.0 + 20 && c.0 < 120 && c.2 > c.1 + 25 }
            var edge: Int? = nil
            var x = 360
            while x < im.w - 40 { if ys.filter({ water(im.rgb(x, $0)) }).count >= 2 { edge = x; break }; x += 4 }
            if let e = edge, e > 400, e < im.w - 200 {
                X = Double(w0 - e); known = X!; anchored = true; lostFrames = 0
                log(String(format: "bonus map: anchored on the first water (screen x %d): slayer at map x %.0f", e, X! + slayerX))
            }
        }
        // Finding it (start, or lost): colours, distinctive (the rock grid alone is the same anywhere the
        // ground is flat, and the stage starts on flat ground: it guessed 1,300 px early). Tracking: the
        // grid near the dead-reckoned place, taken only when clearly better than staying put.
        if X == nil {
            let k = Int(known) / 4
            let r = locate(im, lo: k - 400, hi: k + 1600, step: 2)
            lastErr = r.err
            if r.err < 70 { X = Double(r.col * 4); known = X!; lostFrames = 0 }
        } else if frames % 3 == 0, let x = X {
            let r = locateGrid(im, lo: Int(x) - 160, hi: Int(x) + 160, at: Int(x))
            lastErr = r.err * 100
            if r.err < 0.15 { lostFrames = 0; if r.err < r.hereErr - 0.02 { X = Double(r.x) }; known = X! }
            else { lostFrames += 1; if lostFrames > 30 { X = nil } }
        }
        last = im; lastT = t
        guard let x = X else { return (nil, 0, "bonus map: finding the slayer on the map") }
        let xs = x + slayerX
        if Int(xs) > mapEnd - 400 { return nil }
        // stalled (stopped against something the plan didn't foresee): plan again from where it is
        if speed < 80 && next < plan.count {
            if stalledSince == nil { stalledSince = t }
            if t - stalledSince! > 0.6 {
                let v = segs.first(where: { Int(xs) >= $0.x0 && Int(xs) <= $0.x1 })?.v ?? 600
                // (from the slayer's real height: its red plume, the feet ~105 px under it; the topmost
                // ground near it was a taller block beside it, so the plan walked on, 13:54)
                var py = 0, pn = 0
                for y in stride(from: 80, to: im.h - 40, by: 3) { for x in stride(from: 80, to: 320, by: 3) {
                    let (r, g, b) = im.rgb(x, y); if r > 190 && g < 60 && b < 70 { py += y; pn += 1 } } }
                let feet = pn >= 4 ? py / pn + 105 : nil
                let r = bp.solve(from: Int(xs), to: min(Int(xs) + 2500, mapEnd - 200), speed: v, feetY: feet, blocked: true)
                let keep = plan.filter { $0.x > Int(xs) + 2500 }
                plan = plan.filter { $0.x < Int(xs) } + r.presses + keep
                next = plan.firstIndex { $0.x >= Int(xs) } ?? plan.count
                stalledSince = t
                log(String(format: "bonus map: stalled at x %.0f, planned again: %d presses for the next 2500 px", xs, r.presses.count))
                if let p = r.presses.first, p.x <= Int(xs) + 20 { next += 1; return (p.hold, 0, String(format: "bonus map: press %.0f ms at x %d (from the new plan)", p.hold, p.x)) }
            }
        } else { stalledSince = nil }
        while next < plan.count && Double(plan[next].x) < xs - 40 { next += 1 }
        guard next < plan.count, speed > 100 else { return (nil, 0, String(format: "bonus map: at x %.0f", xs)) }
        let p = plan[next], eta = (Double(p.x) - xs) / speed
        if eta < 0.09 {
            next += 1
            return (p.hold, max(0, eta - 0.02), String(format: "bonus map: press %.0f ms at x %d (slayer at %.0f, %.0f px/s)", p.hold, p.x, xs, speed))
        }
        return (nil, 0, String(format: "bonus map: at x %.0f, next press at %d (match %.0f)", xs, p.x, lastErr))
    }
}

/// Line a new stage map up with the master map (pictures matched on terrain over a long window, so
/// section 1's repeats can't fool it), then take from the new one every column the master lacks
/// (beyond either end, or unread '?'), with its frames (for the sections' speeds). The master is
/// rewritten (the plan cache goes stale with it). Returns what it did.
var lastMergeOffset: Int? = nil
func mergeBonusMaps(master: String, new: String) -> String {
    func load(_ p: String) -> ([String: Any], Img)? {
        guard let d = FileManager.default.contents(atPath: p + ".json"), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let im = loadPNGFull(p + ".png") else { return nil }
        return (j, im)
    }
    guard let (nm, npic) = load(new) else { return "merge: no new map" }
    guard let (mm, mpic) = load(master) else {
        for ext in [".json", ".png"] { try? FileManager.default.removeItem(atPath: master + ext); try? FileManager.default.copyItem(atPath: new + ext, toPath: master + ext) }
        return "merge: no master yet, the new map becomes it"
    }
    // offset in picture columns: new col + off = master col
    // (the film starts as the stage does: a short window from its start, searched near the master's start)
    let win = min(800, npic.w - 10), y0 = 50, y1 = min(npic.h, mpic.h) - 5
    var pts: [(Int, Int, Int, Int, Int)] = []
    for y in stride(from: y0, to: y1, by: 3) { for x in stride(from: 0, to: win, by: 3) {
        let (r, g, b) = npic.rgb(x, y); if b > r + 40 && b > g + 30 { continue }; pts.append((x, y, r, g, b)) } }
    var best = Double.infinity, off = 0
    func search(_ lo: Int, _ hi: Int) {
        for o in stride(from: lo, through: hi, by: 1) {
            var sad = 0, n = 0
            for p in pts { let mx = p.0 + o; if mx < 0 || mx >= mpic.w { continue }; let (r, g, b) = mpic.rgb(mx, p.1); sad += abs(p.2 - r) + abs(p.3 - g) + abs(p.4 - b); n += 1 }
            if n > pts.count * 2 / 3 { let e = Double(sad) / Double(n); if e < best { best = e; off = o } }
        }
    }
    search(-200, min(1500, mpic.w - win - 1))
    // (a film that starts mid-stage, e.g. a user's run from section 2: search the whole master, and
    // past its end as far as half the new film, for a stage that continues beyond what's mapped)
    if best >= 60 { search(-200, mpic.w - win / 3) }
    guard best < 60 else { return String(format: "merge: no good alignment (best %.0f), skipped", best) }
    let d = off * 4                                       // world px
    lastMergeOffset = d
    // where the stage ends in a film: 60 columns in a row of an ordinary map's sky (light blue,
    // green-ish, pink) with no stage sky (deep blue-purple) or rock up top. Nothing past it is taken
    // from the new film, and the master's own columns past its end are leftovers to be replaced.
    func stageEnd(_ pic: Img) -> Int {
        var run = 0
        for x in 0..<pic.w {
            var stage = false
            for y in stride(from: 8, to: 44, by: 4) {
                let c = pic.rgb(x, y)
                if (c.2 > 170 && c.1 < 140 && c.0 < 170) || bonusSolid(c) { stage = true; break }
            }
            run = stage ? 0 : run + 1
            if run >= 60 { return x - 60 }
        }
        return pic.w
    }
    let cut = stageEnd(npic), mCut = stageEnd(mpic)
    let nCutX = cut * 4                                   // new-map world x past which nothing is taken
    guard var mg = mm["grid"] as? [String], let mx0 = mm["gridX0"] as? Int, let ng = nm["grid"] as? [String], let nx0 = nm["gridX0"] as? Int,
          var mf = mm["frames"] as? [[Double]], let nf = nm["frames"] as? [[Double]] else { return "merge: bad maps" }
    var gx0 = mx0, filled = 0, added = 0
    let blank = String(repeating: "?", count: mg.first?.count ?? 205)
    let nStart = nx0 + d, nEnd = min(nStart + ng.count * 4, nCutX + d)
    if nStart < gx0 { let k = (gx0 - nStart) / 4; mg = Array(repeating: blank, count: k) + mg; gx0 -= k * 4; added += k }
    let mEnd = gx0 + mg.count * 4
    if nEnd > mEnd { let k = (nEnd - mEnd) / 4; mg += Array(repeating: blank, count: k); added += k }
    for (i, col) in ng.enumerated() where nx0 + i * 4 < nCutX {
        let mi = (nStart + i * 4 - gx0) / 4
        guard mi >= 0, mi < mg.count, !col.hasPrefix("?") else { continue }
        if mg[mi].hasPrefix("?") || gx0 + mi * 4 >= mCut * 4 { mg[mi] = col; filled += 1 }
    }
    filled -= added
    // frames past the master's farthest X carry the new stretch's speeds
    let mMaxX = mf.map { $0[1] }.max() ?? 0, mLastT = mf.last?[0] ?? 0
    if let j = nf.firstIndex(where: { $0[1] + Double(d) > mMaxX }) {
        let dt = mLastT + 1.0 / 30 - nf[j][0]
        mf += nf[j...].filter { $0[1] < Double(nCutX) }.map { [$0[0] + dt, $0[1] + Double(d), $0[2]] }
    }
    // the picture: widen and copy the new columns in where the master had none
    let pOff0 = min(0, off), newW = max(mpic.w, min(npic.w, cut) + off) - pOff0
    var px = [UInt8](repeating: 0, count: newW * mpic.h * 4)
    for y in 0..<mpic.h { for x in 0..<mpic.w { let s = (y * mpic.w + x) * 4, t = (y * newW + x - pOff0) * 4; for k in 0..<4 { px[t + k] = mpic.px[s + k] } } }
    for y in 0..<min(mpic.h, npic.h) { for x in 0..<min(npic.w, cut) {
        let tx = x + off - pOff0; if x + off >= 0 && x + off < min(mpic.w, mCut) { continue }
        let s = (y * npic.w + x) * 4, t = (y * newW + tx) * 4; for k in 0..<4 { px[t + k] = npic.px[s + k] } } }
    if pOff0 < 0 { return "merge: the new film starts before the master's; not handled yet" }
    savePNG(Img(px: px, w: newW, h: mpic.h), master + ".png")
    var out = mm
    out["grid"] = mg; out["gridX0"] = gx0; out["frames"] = mf
    if let data = try? JSONSerialization.data(withJSONObject: out) { try? data.write(to: URL(fileURLWithPath: master + ".json")) }
    return String(format: "merge: aligned at %+d px (match %.0f); stage ends at new x %d; %d columns added, %d gaps filled", d, best, nCutX, added, max(0, filled))
}

func filmBonusStage() {
    let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
    let out = "\(ROOT)/shots/bonus-\(f.string(from: Date())).mp4"
    try? FileManager.default.createDirectory(atPath: "\(ROOT)/shots", withIntermediateDirectories: true)
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
    let a = "'\(ADB)' -s \(ANDROID ?? "emulator-5554")"
    // then the film becomes a map and joins the master map (the next stage plans from it)
    let me = CommandLine.arguments[0], mp = "\(ROOT)/maps/stage-\(f.string(from: Date()))"
    let learn = "ffmpeg -v error -i '\(out)' -vf fps=30 -f rawvideo -pix_fmt rgba - | ISB_ROOT='\(ROOT)' ISB_ANDROID='\(ANDROID ?? "")' '\(me)' bonusmap 1720 820 '\(mp)' 30 >> '\(ROOT)/maps/learn.log' 2>&1; ISB_ROOT='\(ROOT)' ISB_ANDROID='\(ANDROID ?? "")' '\(me)' bonusmerge '\(ROOT)/maps/bonus' '\(mp)' >> '\(ROOT)/maps/learn.log' 2>&1"
    p.arguments = ["-c", "\(a) shell screenrecord --time-limit 170 /sdcard/isb-bonus.mp4; \(a) pull /sdcard/isb-bonus.mp4 '\(out)'; export PATH=/opt/homebrew/bin:$PATH; \(learn)"]
    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    try? p.run()
}
let SIMDEBUG = ProcessInfo.processInfo.environment["ISB_SIMDEBUG"] != nil
final class BonusPlayer {
    static let colW = 4
    static let wall = 22            // a step up of this many px is a wall; less is the floor's own bumps and misreads
    let cfg: Config
    var blocks: [Int] = []
    var prev: (t: Double, gr: [Int])?
    var speed = 0.0                 // scroll speed, px/s (frame px)
    var speeds: [Double] = []
    var hist: [(t: Double, gr: [Int])] = []
    var busyUntil = 0.0             // in the air from our own jump
    var lastLog = ""
    // (bodyW is in widths of the iPad-shaped 1180x820 screen: the slayer's size follows the height,
    // so on a wider emulator screen it's converted through the height)
    let front = 0.135, bodyW = 0.075, delay = 0.13
    init(_ cfg: Config) { self.cfg = cfg }
    func reset() { prev = nil; speed = 0; speeds = []; hist = []; busyUntil = 0 }

    func groundMap(_ im: Img, _ g: Geo) -> [Int] {
        let colW = BonusPlayer.colW
        var out: [Int] = [], blk: [Int] = []
        func grass(_ c: (Int, Int, Int)) -> Bool { c.1 > c.0 + 40 && c.1 + 10 > c.2 && c.1 > 90 && !isOrb(c) }
        // the body of the ground: dirt, wood, stone, water (not grass: bushes stand on it)
        func base(_ c: (Int, Int, Int)) -> Bool {
            (bonusSolid(c) && !grass(c)) || (c.2 >= 140 && c.2 > c.0 + 50 && c.1 > c.0 + 20 && c.0 < 120 && c.2 > c.1 + 25)   // water: a strong blue
        }
        for x in stride(from: 0, to: im.w, by: colW) {
            var top = -1, y = g.py(0.985)
            if base(im.rgb(x, y)) || base(im.rgb(x, y - 6)) {
                // climb up through it (allowing 6-px gaps: dirt dots, edges)
                var gap = 0
                while y > g.py(0.20) {
                    y -= 2
                    if base(im.rgb(x, y)) { gap = 0; top = y } else { gap += 2; if gap > 6 { break } }
                }
                // its grass: at most 20 px of it (taller green is a bush, walked through)
                if top > 0 { let limit = top - 30; var yy = top - 2; while yy > limit { if grass(im.rgb(x, yy)) { top = yy }; yy -= 2 } }
            }
            // a floating block above it: a solid run of 20+ px with sky below
            // (things standing on the ground - signs, bushes - end right at it: not floating)
            var btop = -1, run = 0, start = 0
            var yy = g.py(0.20)
            while yy < (top > 0 ? top - 16 : g.py(0.95)) {
                if bonusSolid(im.rgb(x, yy)) && !grass(im.rgb(x, yy)) { if run == 0 { start = yy }; run += 2 }
                else { if run >= 24 { btop = start; break }; run = 0 }
                yy += 2
            }
            out.append(top); blk.append(btop)
        }
        // a block sitting on the ground (no room for the slayer under it) is just more ground
        for i in 0..<out.count where blk[i] >= 0 && out[i] >= 0 && out[i] - blk[i] < 90 { out[i] = blk[i]; blk[i] = -1 }
        // clean up: a pit narrower than 3 columns between ground at the same height is a misread;
        // then a 5-column median smooths single stray columns
        for i in 1..<(out.count - 3) where out[i] < 0 && out[i - 1] >= 0 {
            var j = i; while j < out.count && out[j] < 0 { j += 1 }
            if j - i < 3 && j < out.count && abs(out[j] - out[i - 1]) < 10 { for k in i..<j { out[k] = out[i - 1] } }
        }
        // each platform is flat: split into runs (a pit or a jump of 14+ px ends one) and give
        // every column its run's median height
        var sm = out
        var i = 0
        while i < out.count {
            guard out[i] >= 0 else { i += 1; continue }
            var j = i + 1
            while j < out.count && out[j] >= 0 && abs(out[j] - out[j - 1]) < 14 { j += 1 }
            let v = out[i..<j].sorted(); let m = v[v.count / 2]
            for k in i..<j { sm[k] = m }
            i = j
        }
        // a sliver (1-2 columns) of ground 30+ px off its neighbours is a misread: between two
        // pieces of ground it's that ground (a pole top, a dark dot); lower, beside a pit, it's the
        // platform's shaded cliff side (pit); higher, beside a pit, it's the platform's edge
        var i2 = 0
        while i2 < sm.count {
            guard sm[i2] >= 0 else { i2 += 1; continue }
            var j = i2; while j < sm.count && sm[j] >= 0 && abs(sm[j] - sm[i2]) < 14 { j += 1 }
            if j - i2 <= 2 {
                let l = i2 > 0 ? sm[i2 - 1] : -1, r = j < sm.count ? sm[j] : -1
                let v = sm[i2]
                if l >= 0 && r >= 0 && (abs(v - l) > 30 || abs(v - r) > 30) { for k in i2..<j { sm[k] = l } }
                else if let n = [l, r].first(where: { $0 >= 0 }), abs(v - n) > 30 { for k in i2..<j { sm[k] = v > n ? -1 : n } }
            }
            i2 = j
        }
        // a narrow spike (under 20 px wide) standing up out of the floor is a sign post or a misread
        var k = 1
        while k < sm.count - 1 {
            guard sm[k] >= 0, sm[k - 1] >= 0, sm[k] < sm[k - 1] - 10 else { k += 1; continue }
            var j = k; while j < sm.count && sm[j] >= 0 && sm[j] < sm[k - 1] - 10 { j += 1 }
            if j - k < 5 && j < sm.count && sm[j] >= 0 && abs(sm[j] - sm[k - 1]) < BonusPlayer.wall { for q in k..<j { sm[q] = sm[k - 1] } }
            k = j
        }
        blocks = blk
        return sm
    }

    /// The scroll since the last frame, in columns: the shift that best lines up the two ground maps.
    func matchShift(_ a: [Int], _ b: [Int]) -> Int? {
        var best: (s: Int, err: Double)?
        for sft in 0...60 {
            var err = 0.0, n = 0
            for i in 0..<(b.count - sft) where i + sft < a.count {
                let x = a[i + sft], y = b[i]
                if x < 0 && y < 0 { n += 1; continue }
                n += 1; err += (x < 0) != (y < 0) ? 40 : Double(min(40, abs(x - y)))
            }
            guard n > b.count / 2 else { continue }
            let e = err / Double(n)
            if best == nil || e < best!.err { best = (sft, e) }
        }
        guard let b2 = best, b2.err < 6 else { return nil }
        return b2.s
    }
    /// Where a jump with hold `j`, starting `lead` seconds from now, comes down: nil if into a pit
    /// or against a wall. Returns the landing column and the distance (px) to the next pit edge there.
    func simulate(_ j: Jump, gr: [Int], g0: Int, g: Geo, lead: Double) -> (col: Int, margin: Int)? {
        let H = Double(g.h), fx = Double(g.px(front)), bw = bodyW * Double(g.h) * 1180 / 820
        var feet = Double(g0), vy = 0.0, t = 0.0, airborne = false
        let dt = 0.01
        // running up to the takeoff on the current ground
        func colAt(_ x: Double) -> Int { min(gr.count - 1, max(0, Int(x) / BonusPlayer.colW)) }
        let x0 = fx + speed * lead
        for c in colAt(fx)...colAt(x0) { if gr[c] < 0 || gr[c] < g0 - BonusPlayer.wall { if SIMDEBUG { print("      fail: pit/wall before the lead") }; return nil } }   // a pit or wall before takeoff
        while t < 3 {
            t += dt
            let x = x0 + speed * t
            let prevFeet = feet
            if t < j.air { feet = Double(g0) - j.height(at: t) * H; vy = (feet - prevFeet) / dt }
            else { vy += 5.5 * H * dt; feet += vy * dt }
            if feet > H { if SIMDEBUG { print(String(format: "      fail t %.2f x %.0f feet %.0f vy %.0f: %@", t, x, feet, vy, "off screen")) }; return nil }                                 // fell off the screen: a pit
            // the body's columns against the ground
            let cb = colAt(x - bw), cf = colAt(x)
            if x >= Double(gr.count * BonusPlayer.colW) { return (cf, 999) }   // past what we can see: fine
            if !airborne {
                // still on the floor (before the feet leave it): a wall stops it, ground must stay under it
                if cfg.jumps.isEmpty || feet < Double(g0) - 6 { airborne = true }
                else {
                    if (cb...cf).contains(where: { gr[$0] >= 0 && gr[$0] < g0 - BonusPlayer.wall }) { if SIMDEBUG { print(String(format: "      fail t %.2f x %.0f feet %.0f vy %.0f: %@", t, x, feet, vy, "wall before takeoff")) }; return nil }
                    if !(cb...cf).contains(where: { gr[$0] >= 0 && abs(gr[$0] - g0) < BonusPlayer.wall }) { if SIMDEBUG { print(String(format: "      fail t %.2f x %.0f feet %.0f vy %.0f: %@", t, x, feet, vy, "no floor before takeoff")) }; return nil }
                    continue
                }
            }
            for c in cb...cf where gr[c] >= 0 {
                let top = Double(gr[c])
                if feet >= top - 2 {
                    // (coming down onto it: landed; a top within 14 px of the feet is the same floor's
                    // bumps - grass tufts, the slayer's own trail - and lands too, unless still rising)
                    if (prevFeet <= top + 2 && vy > 0) || (vy > 0 && feet - top < Double(BonusPlayer.wall)) {
                        var e = cf; while e < gr.count && gr[e] >= 0 && abs(gr[e] - gr[c]) < 14 { e += 1 }
                        // and how far onto the platform the front of the slayer is (landing on its very
                        // edge with the body over the pit is a coin toss)
                        var st = c; while st > 0 && gr[st - 1] >= 0 && abs(gr[st - 1] - gr[c]) < 14 { st -= 1 }
                        let onto = (cf - st) * BonusPlayer.colW
                        return (c, min(e >= gr.count ? 999 : (e - cf) * BonusPlayer.colW, onto))
                    }
                    if feet - top < Double(BonusPlayer.wall) { continue }                     // rising past a bump
                    if SIMDEBUG { print(String(format: "      fail t %.2f x %.0f feet %.0f vy %.0f: %@", t, x, feet, vy, "side of column \(c) top \(Int(top))")) }; return nil                                          // hit its side
                }
            }
        }
        return nil
    }
    /// One frame: the hold to jump with now, or nil.
    func step(_ im: Img, _ g: Geo, t: Double) -> (hold: Double?, why: String) {
        let gr = groundMap(im, g)
        // (matched against the frame ~0.1 s back, so a column's rounding is a small share of the shift)
        hist.append((t, gr)); while let f = hist.first, t - f.t > 0.2 { hist.removeFirst() }
        if let p = hist.last(where: { t - $0.t >= 0.08 }) ?? (hist.count > 1 ? hist.first : nil), t - p.t > 0.005, let s = matchShift(p.gr, gr) {
            // (a running median: single matches are off by a column or two, and now and then far off)
            speeds.append(Double(s * BonusPlayer.colW) / (t - p.t)); if speeds.count > 15 { speeds.removeFirst() }
            speed = speeds.sorted()[speeds.count / 2]
        }
        prev = (t, gr)
        guard speed > 100 else { return (nil, String(format: "bonus: waiting for the run (speed %.0f)", speed)) }
        guard t >= busyUntil else { return (nil, "bonus: in the air") }
        let fc = g.px(front) / BonusPlayer.colW
        // the ground under the slayer: just ahead of its feet, else behind
        let near = (fc + 1...min(gr.count - 1, fc + 5)).compactMap { gr[$0] >= 0 ? gr[$0] : nil }
        guard near.count >= 3 else { return (nil, "bonus: no ground under the slayer (falling?)") }
        let g0 = near.sorted()[near.count / 2]
        // walking on: fine for the next frame + the touch delay? (pit or wall ahead = not fine)
        let lookPx = speed * (delay + 0.06) + Double(g.w) * 0.01
        var walkOK = true
        for c in fc...min(gr.count - 1, fc + Int(lookPx) / BonusPlayer.colW) where gr[c] < 0 || gr[c] < g0 - BonusPlayer.wall { walkOK = false; break }
        if walkOK { return (nil, String(format: "bonus: running (%.0f px/s)", speed)) }
        // jump now: the shortest hold that lands with room to spare, else the safest
        let opts = cfg.jumps.sorted { $0.holdMs < $1.holdMs }.compactMap { j in simulate(j, gr: gr, g0: g0, g: g, lead: 0).map { (j, $0) } }
        let room = Int(bodyW * Double(g.h) * 1180 / 820)
        guard let pick = opts.first(where: { $0.1.margin >= room }) ?? opts.max(by: { $0.1.margin < $1.1.margin }) else {
            let j = cfg.jumps.max { $0.peak < $1.peak }!
            busyUntil = t + j.air + 0.05
            return (j.holdMs, String(format: "bonus: no safe jump found, max jump (%.0f px/s)", speed))
        }
        busyUntil = t + pick.0.air + 0.05
        return (pick.0.holdMs, String(format: "bonus: jump %.0f ms, lands %d px ahead with %d px to the next edge (%.0f px/s)",
                                      pick.0.holdMs, (pick.1.col - fc) * BonusPlayer.colW, pick.1.margin, speed))
    }
}

// ══════════════════════════ Bonus Stage, Chest Hunt, events ══════════════════════════
// The Bonus Stage is behind the purple box, which the bot leaves alone; these only recognise
// it (pink sky or its orb counter) and its start slider, in case one starts anyway.
func bonusPink(_ c: (Int, Int, Int)) -> Bool { c.0 > 185 && c.2 > 165 && c.1 < c.0 - 25 }
/// The game's title screen: most of the upper half its flat orange (255,165,0)-ish sky.
/// Where in the user's run of a Bonus Stage section the bot is: the stage is the same every time, so
/// its scenery at each moment of the user's film (a small picture every 1/30 s from the section's start,
/// maps/bonus.track<n>.bin) says how far along the bot is, even after a fall sends it back to a
/// checkpoint (20:30: the clock-timed presses kept falling into the same pit after the first respawn).
let TRACK_W = 64, TRACK_H = 24, TRACK_FPS = 30.0
func trackSig(_ im: Img, _ g: Geo) -> [UInt8] {
    // the scenery right of the slayer, below most of the sky (the slayer's pose and the clouds vary)
    var out = [UInt8](repeating: 0, count: TRACK_W * TRACK_H * 3)
    let x0 = g.px(0.12), x1 = g.px(1.0) - 1, y0 = g.py(0.30), y1 = g.py(0.97)
    for j in 0..<TRACK_H { for i in 0..<TRACK_W {
        let ax = x0 + (x1 - x0) * i / TRACK_W, bx = x0 + (x1 - x0) * (i + 1) / TRACK_W
        let ay = y0 + (y1 - y0) * j / TRACK_H, by = y0 + (y1 - y0) * (j + 1) / TRACK_H
        var r = 0, gg = 0, b = 0
        for fy in 0..<4 { for fx in 0..<4 {
            let x = min(im.w - 1, ax + (bx - ax) * (2 * fx + 1) / 8), y = min(im.h - 1, ay + (by - ay) * (2 * fy + 1) / 8)
            let c = im.rgb(x, y); r += c.0; gg += c.1; b += c.2
        } }
        let o = (j * TRACK_W + i) * 3
        out[o] = UInt8(r / 16); out[o + 1] = UInt8(gg / 16); out[o + 2] = UInt8(b / 16)
    } }
    return out
}
/// The slayer's column (the left edge of the screen, where it runs): compared with the user's at the
/// same place, it shows where the bot's jumps leave the user's path (and miss orbs the user took).
let STRIP_W = 8, STRIP_H = 40
func stripSig(_ im: Img, _ g: Geo) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: STRIP_W * STRIP_H * 3)
    let x0 = g.px(0.0), x1 = g.px(0.12) - 1, y0 = g.py(0.10), y1 = g.py(0.97)
    for j in 0..<STRIP_H { for i in 0..<STRIP_W {
        let ax = x0 + (x1 - x0) * i / STRIP_W, bx = x0 + (x1 - x0) * (i + 1) / STRIP_W
        let ay = y0 + (y1 - y0) * j / STRIP_H, by = y0 + (y1 - y0) * (j + 1) / STRIP_H
        var r = 0, gg = 0, b = 0
        for fy in 0..<3 { for fx in 0..<3 {
            let x = min(im.w - 1, ax + (bx - ax) * (2 * fx + 1) / 6), y = min(im.h - 1, ay + (by - ay) * (2 * fy + 1) / 6)
            let c = im.rgb(x, y); r += c.0; gg += c.1; b += c.2
        } }
        let o = (j * STRIP_W + i) * 3
        out[o] = UInt8(r / 9); out[o + 1] = UInt8(gg / 9); out[o + 2] = UInt8(b / 9)
    } }
    return out
}
/// How much of the view around the slayer is a Bonus Stage tunnel's dark brown (70,34,48): 0.05-0.67 inside
/// section 2's tunnels, 0.01 at most anywhere else (the films of 12-07).
func caveShare(_ im: Img, _ g: Geo) -> Double {
    var n = 0, c = 0
    for y in stride(from: g.py(0.10), to: g.py(0.65), by: 8) { for x in stride(from: g.px(0.05), to: g.px(0.35), by: 8) {
        let (r, gg, b) = im.rgb(x, y); n += 1
        if abs(r - 70) < 14 && abs(gg - 34) < 14 && abs(b - 48) < 14 { c += 1 }
    } }
    return Double(c) / Double(max(n, 1))
}
final class StageTrack {
    let sigs: [UInt8]; let n: Int
    static let size = TRACK_W * TRACK_H * 3
    let strips: [UInt8]
    static let stripSize = STRIP_W * STRIP_H * 3
    init?(path: String) {
        guard let d = FileManager.default.contents(atPath: path), d.count >= StageTrack.size else { return nil }
        sigs = [UInt8](d); n = d.count / StageTrack.size
        let sp = (path as NSString).deletingLastPathComponent + "/" + ((path as NSString).lastPathComponent.replacingOccurrences(of: "track", with: "strip"))
        strips = FileManager.default.contents(atPath: sp).map { [UInt8]($0) } ?? []
    }
    /// how far the slayer's column differs from the user's at track frame `k` (nil without strips)
    func stripErr(_ sig: [UInt8], _ k: Int) -> Double? {
        guard strips.count >= (k + 1) * StageTrack.stripSize, k >= 0 else { return nil }
        var s = 0; let o = k * StageTrack.stripSize
        for i in 0..<StageTrack.stripSize { s += abs(Int(sig[i]) - Int(strips[o + i])) }
        return Double(s) / Double(StageTrack.stripSize)
    }
    /// mean channel difference between `sig` and the track's frame `k`
    func err(_ sig: [UInt8], _ k: Int) -> Double {
        var s = 0; let o = k * StageTrack.size
        sigs.withUnsafeBufferPointer { t in sig.withUnsafeBufferPointer { a in
            for i in 0..<StageTrack.size { s += abs(Int(a[i]) - Int(t[o + i])) }
        } }
        return Double(s) / Double(StageTrack.size)
    }
    /// the best frame in lo...hi: (frame, its difference, the best difference more than 0.5 s away)
    func best(_ sig: [UInt8], _ lo: Int, _ hi: Int) -> (k: Int, err: Double, other: Double) {
        let a = max(0, lo), b = min(n - 1, hi)
        guard a <= b else { return (0, 999, 999) }
        var errs = [Double](repeating: 999, count: b - a + 1)
        for k in a...b { errs[k - a] = err(sig, k) }
        let i = errs.indices.min { errs[$0] < errs[$1] }!
        let other = errs.indices.filter { abs($0 - i) > 15 }.map { errs[$0] }.min() ?? 999
        return (a + i, errs[i], other)
    }
}

/// Follows the bot along a section's track frame by frame. The scenery repeats (section 1's comes round
/// every ~8 s), so it searches near the last place only, and moves back to an earlier place only when
/// that clearly fits better for a few frames in a row: a fall's respawn at a checkpoint.
final class TrackFollower {
    let tr: StageTrack
    var pos = 0, lastT = 0.0, backVotes = 0, backTo = -1, n = 0
    var lastErr = 0.0
    init(_ tr: StageTrack) { self.tr = tr }
    func start(_ t: Double) { pos = 0; lastT = t; backVotes = 0; backTo = -1; n = 0 }
    /// the place on the track for this frame (taken at `t` s); `back` is true on the frame a respawn is seen
    func update(_ sig: [UInt8], _ t: Double) -> (pos: Int, err: Double, back: Bool) {
        n += 1
        let ahead = Int(((t - lastT) * TRACK_FPS).rounded()) + 4
        lastT = t
        let w = tr.best(sig, pos - 2, pos + ahead)
        var back = false
        if n % 3 == 0 && pos > 30 {
            let g = tr.best(sig, 0, pos - 30)
            if g.err + 2.5 < w.err && g.err < 7 {
                if backTo >= 0 && abs(g.k - backTo) < 20 { backVotes += 1 } else { backVotes = 1 }
                backTo = g.k
            } else { backVotes = 0; backTo = -1 }
            if backVotes >= 2 { pos = g.k + 3; backVotes = 0; backTo = -1; lastErr = g.err; return (pos, g.err, true) }
        }
        if w.k >= pos { pos = w.k }
        lastErr = w.err
        return (pos, w.err, back)
    }
}

/// A Bonus Stage played from the user's runs (maps/bonus.timeline.json: per section, presses [s after
/// the section's start, holdMs]; the stage is fixed, the user's idea, 16:25). A section starts on the
/// frame its orb counter appears. With a track for the section (maps/bonus.track<n>.bin) each press
/// goes when the bot reaches the place in the user's run where the user pressed, not at the user's
/// clock time: a bump or a fall costs the bot time, and clock-timed presses then came later and later
/// in the scenery (20:30: ~1 s behind by the end, the section's time ran out at 45/50). While the
/// scenery stands still (the slayer blocked), the script goes on by the clock from there.
///
/// It learns slowly (the user's wish, 20:40), one change at a time: each section keeps the best
/// settings so far (a cleared section beats one that timed out; a quicker clear beats a slower one).
/// Every stage plays the best plus ONE change: the next small adjustment (earlier, later, a longer or
/// shorter hold) to the earliest press that went wrong in the best run (where the bot lost time
/// against the user's run or left the user's path). Better than the best: it becomes the best; not:
/// back to the best, and that press tries its next adjustment. (Changing every blamed press at once
/// was a random walk: 22:35 cleared section 1 as the user played it, 23:57 with 10 changes missed 4
/// orbs.) maps/bonus.learn.json holds it; maps/learn.log one line per section played.
///
/// The sharpest signal is the orb counter (read ~3 times a second): the first place where the bot's
/// count falls behind the user's at the same place (maps/bonus.orbs<n>.json) is where it missed orbs,
/// and the press before it is the one to work on (01-25: section 1 failed at 48/50 and 49/50, both
/// falling behind around 10.9-11.6 s of the user's run, while the time/path signals blamed press 1).
/// Those presses are tried first ("trouble"), and a timed-out section scores by the orbs it missed,
/// so 49/50 beats 48/50.
final class StageTimeline {
    var sections: [String: [(Double, Double)]] = [:]
    var clock: () -> Date = { Date() }   // (a film's time in isb stagesim)
    var tracks: [String: StageTrack] = [:]
    var index = 0, on = false, offFrames = 99, active = false
    let learnPath: String, logPath: String
    var learn: [String: [String: Any]] = [:]   // section -> {best: {k: {press: k}, score, blamed: [press]}, trial: {press: k}, trialPress, tried: {press: [k]}}
    var pending: (sec: String, used: [String: Int], score: Double, mistakes: Int, blamed: [Int], missing: Int?, orbPress: Int?, lead: Double)? = nil
    var userOrbs: [String: [(Double, Int)]] = [:], userTakeoffs: [String: [Double]] = [:]
    var plumeLog: [(Double, Int)] = []
    /// all presses go this much earlier (-) or later (+), learned from where the bot's jumps take off
    /// against the user's at the same places (01-25: ~0.15 s late on every press, the time from a frame
    /// to the game taking the tap)
    var lead: Double { (learn["_lead"]?["s"] as? Double) ?? -0.15 }
    /// each section's own lead (section 1's jumps came out +40-60 ms late while 2-4 were on time,
    /// and one shared lead pushed those early); the shared one for a section not measured yet
    func lead(_ sec: String) -> Double {
        // (the delay is the same machine's in every section: a section's own lead stays within 40 ms of
        // the middle one. Section 1's readings ran late and walked it to -277 ms against -195..-217 for
        // the rest, and it went off course at 8 s, 13:25)
        var own = (learn[sec]?["lead"] as? Double) ?? lead
        // (and within 30 ms of the lead its best run was sent with: section 2 cleared at -217 ms, then the
        // take-off readings walked it to -168 ms over three stages, each ending at press 2, 23:35)
        // (that replaces the middle-section rule below: the middle moved with section 2's reset and held
        // section 1 at -222 ms, both its runs there failed, 3 of 4 at -235 cleared, 05:00)
        if let bl = (learn[sec]?["best"] as? [String: Any])?["lead"] as? Double { return min(bl + 0.03, max(bl - 0.03, own)) }
        let all = sections.keys.compactMap { learn[$0]?["lead"] as? Double }.sorted()
        guard all.count >= 3 else { return own }
        let mid = all[all.count / 2]
        return min(mid + 0.04, max(mid - 0.04, own))
    }
    var orbLog: [(pos: Double, got: Int, of: Int)] = [], orbLock = NSLock(), frameN = 0
    /// the changes tried in turn: (seconds earlier(-)/later(+), hold ×)
    static let tries: [(Double, Double)] = [(0, 1), (-0.05, 1), (0.05, 1), (0, 1.35), (0, 0.7), (-0.1, 1), (0.1, 1),
                                            (-0.05, 1.35), (0.05, 1.35), (-0.05, 0.7), (0.05, 0.7), (-0.15, 1), (0.15, 1)]
    // the section being played
    var follower: TrackFollower? = nil
    var secStart = Date(), plan: [(t: Double, hold: Double)] = [], fired: [Bool] = []
    var lastPos = -1, lastAdvanceAt = Date(), stallFrom = 0.0
    // (pickStage: how many frames past the clock this kind may be. The no-pink kind can start 1.2 s along: at 14:21
    // 12-07 it was taken for the pink one, whose course is the same ground 1.2 s on, and section 2 was lost)
    var pickAhead = 6
    var aligned = true, alignVotes = 0, alignAt = 0, alignFrom = 0, alignErrs: [Double] = []
    var clockErrs: [Double] = []   // how unlike the user's run the first section's start is at the same clock time (pickStage)
    var posLog: [(t: Double, pos: Double)] = [], errs: [Double] = [], offPath: [(pos: Double, d: Double)] = [], fireLog: [(i: Int, at: Double, byClock: Bool)] = [], backs: [Double] = []
    init?(path: String) {
        if path.contains("/plain/") { pickAhead = 48 }
        guard let d = FileManager.default.contents(atPath: path), let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let secs = j["sections"] as? [String: [[Double]]] else { return nil }
        for (k, v) in secs { sections[k] = v.map { ($0[0], $0[1]) } }
        let dir = (path as NSString).deletingLastPathComponent
        for k in sections.keys { if let t = StageTrack(path: "\(dir)/bonus.track\(k).bin") { tracks[k] = t } }
        for k in sections.keys {
            if let d = FileManager.default.contents(atPath: "\(dir)/bonus.orbs\(k).json"), let a = try? JSONSerialization.jsonObject(with: d) as? [[Double]] { userOrbs[k] = a.map { ($0[0], Int($0[1])) } }
            if let d = FileManager.default.contents(atPath: "\(dir)/bonus.takeoffs\(k).json"), let a = try? JSONSerialization.jsonObject(with: d) as? [Double] { userTakeoffs[k] = a }
        }
        learnPath = "\(dir)/bonus.learn.json"; logPath = "\(dir)/learn.log"
        if let d = FileManager.default.contents(atPath: learnPath), let j = try? JSONSerialization.jsonObject(with: d) as? [String: [String: Any]] {
            learn = j.filter { $0.key == "_lead" || $0.value["best"] != nil || $0.value["trial"] != nil }   // (the older per-press format starts over)
        }
    }
    /// not this one's stage: stop, learn nothing
    func drop() { active = false; follower = nil; index = max(0, index - 1) }
    @discardableResult func reset() -> [String] {
        var m = finish()
        // the stage is over: a section that didn't lead to the next timed out (the last one can't tell)
        if let p = pending { m += commit(failed: Int(p.sec) ?? 0 < sections.count) }
        index = 0; on = false; offFrames = 99; active = false; return m
    }
    /// the settings this section plays now: the trial (best + one change), else the best, else none
    func settings(_ sec: String) -> [String: Int] {
        let L = learn[sec] ?? [:]
        return (L["trial"] as? [String: Int]) ?? ((L["best"] as? [String: Any])?["k"] as? [String: Int]) ?? [:]
    }
    func change(_ sec: String, _ i: Int) -> (Double, Double) {
        let k = settings(sec)[String(i)] ?? 0
        return StageTimeline.tries[min(max(0, k), StageTimeline.tries.count - 1)]
    }
    func describe(_ k: Int) -> String {
        let t = StageTimeline.tries[k]; return t == (0, 1) ? "as the user pressed it" : String(format: "%+.0f ms, hold ×%.2f", t.0 * 1000, t.1)
    }
    /// a played section's result against the best: keep it or go back, and set up the next one change
    func commit(failed: Bool) -> [String] {
        guard let p = pending else { return [] }
        pending = nil
        var L = learn[p.sec] ?? [:], msgs: [String] = []
        // (timed out: by the orbs it missed, so 49/50 beats 48/50)
        let score = failed ? 100 + Double(p.missing ?? 50) : p.score
        var trouble = (L["trouble"] as? [String: Int]) ?? [:]
        if let op = p.orbPress, failed { trouble[String(op), default: 0] += 1 }
        L["trouble"] = trouble
        // (each tried change's score, per press: which way of moving it helps)
        var scores = (L["scores"] as? [String: [String: Double]]) ?? [:]
        if let tp = L["trialPress"] as? Int, let k = p.used[String(tp)] { scores[String(tp), default: [:]][String(k)] = min(scores[String(tp)]?[String(k)] ?? 9999, score) }
        L["scores"] = scores
        var best = L["best"] as? [String: Any]
        var tried = (L["tried"] as? [String: [Int]]) ?? [:]
        // each set of settings is rated over its runs, not by its single best run (section 2's best was
        // one lucky clear: replayed it missed by 6, 5, 15, 2, 2, 1, 2, 14 orbs, while a trial that cleared
        // at 02:37 went back to it, 11-27). A run's result: 0 for a clear; a miss 1, plus 0.5 an orb past
        // the first, at most 5.5 (a miss is a miss: a 14-orb outlier mustn't outweigh two clears); the
        // rating is the mean of the last 8 with one 3.0 run added, so one lucky run counts for less.
        // The best-rated settings are the base; a trial that rates better becomes the base.
        func key(_ k: [String: Int]) -> String { k.filter { $0.value != 0 }.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }.joined(separator: ",") }
        let result = failed ? min(5.5, (1 + Double(p.missing ?? 10)) / 2) : 0
        var hist = (L["history"] as? [String: [String: Any]]) ?? [:]
        // (no runs on record yet, from before the ratings: the old best counts as one run of its own)
        if hist.isEmpty, let b = best, let k = b["k"] as? [String: Int], let sc = b["score"] as? Double {
            hist[key(k)] = ["k": k.filter { $0.value != 0 }, "s": [sc < 100 ? 0 : min(5.5, (1 + (sc - 100)) / 2)]]
        }
        let uk = key(p.used)
        var runs = (hist[uk]?["s"] as? [Double]) ?? []
        runs.append(result); if runs.count > 8 { runs.removeFirst(runs.count - 8) }
        hist[uk] = ["k": p.used.filter { $0.value != 0 }, "s": runs]
        if hist.count > 40, let drop = hist.filter({ $0.key != uk }).min(by: { (($0.value["s"] as? [Double])?.count ?? 0) < (($1.value["s"] as? [Double])?.count ?? 0) })?.key { hist[drop] = nil }
        L["history"] = hist
        func rating(_ k: String) -> Double { let r = (hist[k]?["s"] as? [Double]) ?? []; return (r.reduce(0, +) + 3) / Double(r.count + 1) }
        let baseKey = key((best?["k"] as? [String: Int]) ?? [:])
        let bestKey = hist.keys.min { (rating($0), $0 == baseKey ? 0 : 1) < (rating($1), $1 == baseKey ? 0 : 1) } ?? uk
        let what = failed ? "ended \(p.missing.map { "\($0) orbs short, the stage stopped there" } ?? "orbs unread")" : String(format: "cleared in %.1f s", p.score)
        // (a trial that cleared but doesn't rate above the base yet plays again next stage, up to 3 runs:
        // marked tried after one clear it never ran again, 14:10)
        // (only when one more clear would rate it above the base: section 3's base rated 0.83, a trial that
        // cleared once would still rate 1.00 after a second, and the replay only risked the section, 19:26)
        let confirm = uk != baseKey && uk != bestKey && !failed && runs.count < 3
            && (runs.reduce(0, +) + 3) / Double(runs.count + 2) < rating(baseKey)
        let prevTrialPress = L["trialPress"]
        if best == nil || bestKey != baseKey {
            let k = (hist[bestKey]?["k"] as? [String: Int]) ?? [:]
            best = ["k": k, "score": rating(bestKey), "blamed": bestKey == uk ? p.blamed : ((best?["blamed"] as? [Int]) ?? p.blamed),
                    "lead": bestKey == uk ? p.lead : ((best?["lead"] as? Double) ?? p.lead)]
            if bestKey == uk { tried = [:] }
            let desc = k.isEmpty ? "the presses as the user made them" : k.sorted { (Int($0.key) ?? 0) < (Int($1.key) ?? 0) }.map { e in String(format: "press %d %@", (Int(e.key) ?? 0) + 1, describe(e.value)) }.joined(separator: ", ")
            msgs.append(String(format: "Bonus Stage: section %@ %@; new base: %@ (%@), rated %.2f over %d runs (0 = clears every time), against %.2f for the old base", p.sec, what, bestKey == uk ? "these settings" : "other settings", desc, rating(bestKey), (hist[bestKey]?["s"] as? [Double])?.count ?? 0, hist[baseKey] != nil ? rating(baseKey) : 99))
        } else {
            best?["score"] = rating(baseKey)
            if uk != baseKey && !confirm, let tp = L["trialPress"] as? Int, let k = p.used[String(tp)] { tried[String(tp), default: []].append(k) }
            msgs.append(String(format: "Bonus Stage: section %@ %@: %@ (base rated %.2f over %d runs, 0 = clears every time)", p.sec, what, uk == baseKey ? "the base settings" : String(format: confirm ? "a trial, rated %.2f, not above the base yet" : "a trial, rated %.2f: back to the base", rating(uk)), rating(baseKey), (hist[baseKey]?["s"] as? [Double])?.count ?? 0))
        }
        // the next trial: the earliest press that went wrong in the best run with an adjustment left to try
        let base = (best?["k"] as? [String: Int]) ?? [:]
        // (the presses where orbs were missed come first, most often first; then the best run's other mistakes)
        let hot = trouble.sorted { $0.value > $1.value }.compactMap { Int($0.key) }
        // (a section whose best is a clear is left alone unless orbs were missed somewhere: clearing is what
        // counts, not a quicker clear, and every trial risks it; 06:26 cleared section 1 in 21.7 s)
        let cleared = ((hist[key(base)]?["s"] as? [Double]) ?? []).contains(0)
        let blamed = cleared ? hot : hot + ((best?["blamed"] as? [Int]) ?? []).filter { !hot.contains($0) }
        L["trial"] = nil; L["trialPress"] = nil
        // (a section with a clear on record plays its best settings unchanged; a change is tried only after
        // those settings themselves failed. Trying one every stage cost the clear: section 1 failed 1 orb
        // short four stages running, each a trial, and each miss made the next trial, 00:15-01:19)
        let usedBase = p.used.filter { $0.value != 0 } == base.filter { $0.value != 0 }
        let explore = !confirm && (!cleared || (failed && usedBase))
        if confirm {
            L["trial"] = p.used; L["trialPress"] = prevTrialPress
            msgs.append("Bonus Stage: section \(p.sec) next time: that trial again, to see whether its clear holds")
        } else if !explore { msgs.append("Bonus Stage: section \(p.sec) next time: its best settings, unchanged") }
        for i in (explore ? blamed : []) {
            let done = Set(tried[String(i)] ?? []).union([base[String(i)] ?? 0])
            // 50 ms earlier and later first; then further the way that did better (05:27: press 4 later
            // was 1 orb short, earlier 2: in the film the press came before the landing), then the holds
            let sc = scores[String(i)] ?? [:]
            var order = Array(1..<StageTimeline.tries.count)
            if let e = sc["1"], let l = sc["2"], e != l {
                order = l < e ? [1, 2, 6, 12, 8, 10, 3, 4, 5, 11, 7, 9] : [1, 2, 5, 11, 7, 9, 3, 4, 6, 12, 8, 10]
                // (no further that way once a step there did worse: 05:49, +100 ms worse than +50)
                if let a = sc["6"], a > l { order.removeAll { $0 == 12 } }
                if let a = sc["5"], a > e { order.removeAll { $0 == 11 } }
            }
            if let k = order.first(where: { !done.contains($0) }) {
                var t = base; t[String(i)] = k; L["trial"] = t; L["trialPress"] = i
                let ps = sections[p.sec] ?? []
                msgs.append(String(format: "Bonus Stage: section %@ next time: press %d (%.2f s) %@", p.sec, i + 1, ps.indices.contains(i) ? ps[i].0 : 0, describe(k)))
                break
            }
        }
        L["best"] = best; L["tried"] = tried; learn[p.sec] = L
        if let d = try? JSONSerialization.data(withJSONObject: learn, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: learnPath)) }
        return msgs
    }
    /// this frame: starts a section when its counter appears, and sends the presses that are due
    func step(_ im: Img, _ g: Geo, at: DispatchTime, cfg: Config, press: @escaping (Double) -> Void) -> [String] {
        let c = sectionCounter(im, g)
        var msgs: [String] = []
        if c && !on && offFrames >= 60 {
            msgs += finish()
            index += 1
            let sec = String(index)
            if let ps = sections[sec] {
                active = true; secStart = clock(); fired = Array(repeating: false, count: ps.count)
                let ld = lead(sec)
                plan = ps.enumerated().map { (i, p) in let ch = change(sec, i); return (p.0 + ch.0 + ld + cfg.bonusDelayMs / 1000, p.1 * ch.1) }
                orbLock.lock(); orbLog = []; orbLock.unlock(); plumeLog = []; posLog = []; errs = []; clockErrs = []; alignVotes = 0; alignErrs = []; aligned = index == 1; offPath = []; fireLog = []; backs = []; lastPos = -1; lastAdvanceAt = clock(); stallFrom = 0
                let changed = (0..<ps.count).filter { change(sec, $0) != (0, 1) }.count
                if let tr = tracks[sec] {
                    follower = TrackFollower(tr); follower!.start(0)
                    msgs.append(String(format: "Bonus Stage: section %d started: %d presses, sent by place in the user's run, %+.0f ms (%d with learned changes)", index, ps.count, (ld + cfg.bonusDelayMs / 1000) * 1000, changed))
                } else {
                    follower = nil
                    for (i, p) in plan.enumerated() {
                        fired[i] = true
                        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: at + max(0, p.t)) { press(p.hold) }
                    }
                    msgs.append("Bonus Stage: section \(index) started: \(ps.count) presses by the clock (no track for it)")
                }
            } else { active = false; follower = nil; msgs.append("Bonus Stage: section \(index) started: no timeline for it, playing from the map") }
        }
        // (the counter can vanish for a moment mid-section, 11:22 at 22 s: the section ends only after 2 s without it)
        if c { on = true; offFrames = 0 } else { offFrames += 1; if offFrames == 60 { on = false; msgs += finish() } }
        guard active, let fol = follower else { return msgs }
        let now = clock(), t = now.timeIntervalSince(secStart)
        let sig = trackSig(im, g)
        // sections 2-4: nothing until the scenery says where in the user's run this is. The counter comes up to
        // 2.2 s before the place the user's did, or 1.5 s after it (the speed left from finishing the section before)
        if !aligned {
            let b = fol.tr.best(sig, 0, 120)
            alignErrs.append(b.err)
            // (the clouds behind can sit differently from the user's run: a right place then errs 7-11. At 10:33 12-07
            // a limit of 9.5 found none of section 3, and it stood at the first wall with no presses. So a worse match
            // counts too once the place moves forward steadily for 8 frames; a popup's scenery errs 23-65)
            if b.err < 18 {
                if alignVotes > 0 && b.k >= alignAt && b.k - alignAt < 6 { alignVotes += 1 } else { alignVotes = 1; alignFrom = b.k }
                alignAt = b.k
            } else { alignVotes = 0 }
            let good = alignErrs.suffix(3).allSatisfy { $0 < 9.5 }
            // (none by 2 s, with scenery that is the section's: the best place there is, rather than no presses)
            let late = t > 2 && b.err < 18 && alignErrs.sorted()[alignErrs.count / 2] < 18
            if (alignVotes >= 3 && good) || (alignVotes >= 8 && b.k - alignFrom >= 5) || late {
                aligned = true; alignVotes = 0; fol.pos = b.k; fol.lastT = t; lastPos = b.k; lastAdvanceAt = now; stallFrom = Double(b.k) / TRACK_FPS
                for i in plan.indices where plan[i].t < stallFrom - 0.1 { fired[i] = true }
                msgs.append(String(format: "Bonus Stage: at %.2f s of the user's run %.2f s after the start", stallFrom, t))
                if let p = pending, p.sec != String(index) { msgs += commit(failed: false) }
            } else {
                if t > 4.5 { drop(); msgs.append("Bonus Stage: not a section start after all (nowhere in the user's run)") }
                return msgs
            }
        }
        var r = fol.update(sig, t)
        // a section can start further along the user's run (the speed left over from finishing the one before, or a
        // pink orb: section 2 began 1.5 s in and was dropped as a false start, 09:33 12-07): in its first 2 s, where it
        // is off the track, look for its place in the run's first 4 s
        if t < (index > 1 ? 5 : 2) && r.err > 8 {
            let b = fol.tr.best(sig, 0, 120)
            if b.err < 9 && b.err + 3 < r.err && abs(b.k - fol.pos) > 4 {
                alignVotes = alignVotes > 0 && b.k >= alignAt && b.k - alignAt < 6 ? alignVotes + 1 : 1; alignAt = b.k
                if alignVotes >= 3 {
                    msgs.append(String(format: "Bonus Stage: at %.2f s of the user's run %.2f s after the start", Double(b.k) / TRACK_FPS, t))
                    fol.pos = b.k; r = (b.k, b.err, false); errs = []; alignVotes = 0
                    for i in plan.indices where plan[i].t < Double(b.k) / TRACK_FPS - 0.1 { fired[i] = true }
                }
            } else { alignVotes = 0 }
        }
        if t >= 2.4 && t < PICK_AT { let k = Int(t * TRACK_FPS); clockErrs.append(fol.tr.best(sig, k - 6, k + pickAhead).err) }
        var posT = Double(r.pos) / TRACK_FPS
        if r.back {
            backs.append(posT)
            for i in plan.indices where plan[i].t > posT { fired[i] = false }
            lastPos = r.pos; lastAdvanceAt = now
            msgs.append(String(format: "Bonus Stage: back at %.2f s of the user's run (a fall)", posT))
        }
        if r.pos > lastPos { lastPos = r.pos; lastAdvanceAt = now; stallFrom = posT }
        // the scenery standing still: go on by the clock from where it stopped (after a moment's grace)
        let stall = now.timeIntervalSince(lastAdvanceAt)
        let byClock = stall > 0.2
        if byClock { posT = max(posT, stallFrom + stall - 0.2) }
        // blocked for 0.3 s (against a wall: 22:36, it stood 3-4 s at three steps of section 2 waiting for
        // the clock): the user's next press goes now, if it's within 3 s; then another 0.3 s for the next
        // The press sent is an extra one with the next press's hold: the planned press still goes at its own
        // place (07:54: using up presses 11-12 2.6 s early to get unstuck left none where the user pressed them)
        if stall > 0.3 && t > 1.6, let i = plan.indices.first(where: { !fired[$0] }), plan[i].t - posT < 3 {
            press(plan[i].hold); lastAdvanceAt = now
            msgs.append(String(format: "Bonus Stage: blocked at %.2f s of the user's run: an extra jump like press %d (%.0f ms)", posT, i + 1, plan[i].hold))
        }
        // (a false start: the counter back after the "Second Wind" popup, 20:30. The real sections' scenery
        // matches the user's run within ~9; those didn't, 23-65)
        errs.append(r.err)
        if index == 1 && t < 1.8 && errs.count >= 40 && errs.sorted()[errs.count / 2] > 15 {
            active = false; follower = nil; index -= 1
            msgs.append(String(format: "Bonus Stage: not a section start after all (its scenery doesn't match the user's run, %.0f)", errs.sorted()[errs.count / 2]))
            return msgs
        }
        // the orb count, ~3 times a second, off the frame loop (text reading takes a while)
        frameN += 1
        if frameN % 10 == 0 && r.err < 8 {
            let im2 = im, p = Double(r.pos) / TRACK_FPS
            DispatchQueue.global(qos: .utility).async { [weak self] in
                guard let o = readOrbs(im2), let me = self else { return }
                me.orbLock.lock(); me.orbLog.append((p, o.got, o.of)); me.orbLock.unlock()
            }
        }
        // (the next section confirmed: the one before was cleared)
        if t >= 1.6, let p = pending, p.sec != String(index) { msgs += commit(failed: false) }
        // (frames that don't match well, e.g. a popup dimming the screen, don't count for the learning)
        if r.err < 8 {
            posLog.append((t, Double(r.pos) / TRACK_FPS))
            if let y = plumeY(im, g) { plumeLog.append((Double(r.pos) / TRACK_FPS, y)) }
            if let d = fol.tr.stripErr(stripSig(im, g), r.pos) { offPath.append((Double(r.pos) / TRACK_FPS, d)) }
        }
        for i in plan.indices where !fired[i] {
            let rem = plan[i].t - posT
            if rem > 1.5 / TRACK_FPS { break }
            fired[i] = true; fireLog.append((i, plan[i].t, byClock))
            let h = plan[i].hold
            if rem > 0.002 { DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: at + rem) { press(h) } } else { press(h) }
        }
        return msgs
    }
    /// the section just played: where it lost time against the user's run, which press gets the next
    /// change, saved; nil when nothing was being followed
    func finish() -> [String] {
        guard active, follower != nil, posLog.count > 30 else { follower = nil; return [] }
        follower = nil
        let sec = String(index), ps = sections[sec] ?? []
        // losses: the lag (place minus clock) dropping by 70 ms or more within half a second
        var losses: [(at: Double, lost: Double)] = []
        var j = 0
        for k in posLog.indices {
            while posLog[k].t - posLog[j].t > 0.5 { j += 1 }
            let lagNow = posLog[k].pos - posLog[k].t, lagThen = posLog[j].pos - posLog[j].t
            if lagThen - lagNow >= 0.07 {
                if let l = losses.last, posLog[k].pos - l.at < 0.7 { losses[losses.count - 1].lost = max(l.lost, lagThen - lagNow) }
                else { losses.append((posLog[j].pos, lagThen - lagNow)) }
            }
        }
        for b in backs where !losses.contains(where: { abs($0.at - b) < 1 }) { losses.append((b, 0.3)) }
        // off the user's path: the slayer's column unlike the user's at that place (10+, ~2-5 on it) for
        // 3 frames or more; a jump that leaves the path misses the orbs the user took there
        var run = 0, offs: [Double] = []
        for (k, o) in offPath.enumerated() {
            if o.d >= 10 { run += 1; if run == 3 { let p = offPath[k - 2].pos; if offs.last.map({ p - $0 > 0.7 }) ?? true { offs.append(p) } } } else { run = 0 }
        }
        for p in offs where !losses.contains(where: { abs($0.at - p) < 0.7 }) { losses.append((p, 0)) }
        losses.sort { $0.at < $1.at }
        let endLag = (posLog.last!.pos - posLog.last!.t)
        var msgs: [String] = [], blamed: [Int] = []
        for l in losses {
            // the last press sent before that place (within 1.5 s of it)
            guard let f = fireLog.last(where: { $0.at <= l.at + 0.1 }), l.at - f.at < 1.5, !blamed.contains(f.i) else { continue }
            blamed.append(f.i)
            let u = ps.indices.contains(f.i) ? ps[f.i] : (0, 0)
            msgs.append(String(format: "Bonus Stage: section %@ %@ at %.2f s of the user's run, after press %d (%.2f s, %.0f ms)", sec, l.lost > 0 ? String(format: "lost %.2f s", l.lost) : "off the user's path", l.at, f.i + 1, u.0, u.1))
        }
        // where it fell behind the user's orb count (two readings in a row, 0.35 s of slack)
        orbLock.lock(); let ol = orbLog.sorted { $0.pos < $1.pos }; orbLock.unlock()
        let uo = userOrbs[sec] ?? []
        func userAt(_ p: Double) -> Int { uo.last(where: { $0.0 <= p })?.1 ?? 0 }
        var orbPress: Int? = nil, behind = 0
        for (k, o) in ol.enumerated() where !uo.isEmpty && o.pos <= (uo.last?.0 ?? 0) + 0.5 {
            if o.got < userAt(o.pos - 0.35) { behind += 1 } else { behind = 0 }
            if behind == 2 {
                // (the orb it lacks was the user's got+1st: the user picked it up after the reading before
                // that count, so blame the press before that place, not where the shortfall showed: 03:11,
                // short at 11.8 s, but the user had those orbs by 11.30, before press 5 even went)
                let got = ol[k - 1].got
                let ui = uo.firstIndex(where: { $0.1 > got }) ?? 0
                let at = ui > 0 ? uo[ui - 1].0 + 0.05 : ol[k - 1].pos
                if let f = fireLog.last(where: { $0.at <= at }), at - f.at < 2 {
                    orbPress = f.i; blamed.removeAll { $0 == f.i }; blamed.insert(f.i, at: 0)
                    let u = ps.indices.contains(f.i) ? ps[f.i] : (0, 0)
                    msgs.insert(String(format: "Bonus Stage: section %@ fell behind the user's orbs at %.2f s of the user's run (%d vs %d), missed by %.2f s: press %d (%.2f s, %.0f ms)", sec, ol[k - 1].pos, got, userAt(ol[k - 1].pos - 0.35), ui < uo.count ? uo[ui].0 : at, f.i + 1, u.0, u.1), at: 0)
                }
                break
            }
        }
        let missing = ol.last.map { $0.of - $0.got }
        // how late the bot's jumps take off against the user's at the same places: half of it goes into the lead
        let usedLead = lead(sec)   // (what this run's presses were sent with: kept with a new best)
        let bt = takeoffs(plumeLog), ut = userTakeoffs[sec] ?? []
        var lags: [Double] = []
        for u in ut { if let b = bt.first(where: { $0 >= u - 0.1 && $0 <= u + 0.45 }) { lags.append(b - u) } }
        if lags.count >= 3 {
            let med = lags.sorted()[lags.count / 2], old = lead(sec)
            // (each stage's reading says which lead would have taken off with the user's: the one used minus
            // the lag. The lead goes toward the middle of the last 8 of those, at most 15 ms a stage: moving
            // by each stage's own reading chased the 30 fps noise, section 2 went -213 → -183 → -213 → -198 →
            // -166 ms over five stages, 11-27)
            var L = learn[sec] ?? [:]
            var est = (L["leadEst"] as? [Double]) ?? []
            est.append(old - med); if est.count > 8 { est.removeFirst(est.count - 8) }
            L["leadEst"] = est
            let target = est.sorted()[est.count / 2]
            let nl = min(0.2, max(-0.5, old + min(0.015, max(-0.015, target - old))))
            L["lead"] = nl; learn[sec] = L
            learn["_lead"] = ["s": nl]   // (the latest, for sections not measured yet)
            if let d = try? JSONSerialization.data(withJSONObject: learn, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: learnPath)) }
            msgs.insert(String(format: "Bonus Stage: section %@: jumps took off %+.0f ms from the user's (%d compared): its presses now %+.0f ms (was %+.0f; the middle of the last %d readings says %+.0f)", sec, med * 1000, lags.count, nl * 1000, old * 1000, est.count, target * 1000), at: 0)
        }
        // (how long the section ran: its counter went 2 s before this)
        let dur = clock().timeIntervalSince(secStart) - 2
        pending = (sec, settings(sec), dur, losses.count, blamed, missing, orbPress, usedLead)
        let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm:ss"
        let line = String(format: "%@ section %@: %d presses sent, %d mistakes, %.2f s behind the user at the end, ran %.1f s\n", f.string(from: Date()), sec, fireLog.count, losses.count, -endLag, dur)
        if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile() }
        else { try? line.write(toFile: logPath, atomically: true, encoding: .utf8) }
        msgs.insert("Bonus Stage: " + line.trimmingCharacters(in: .whitespacesAndNewlines).components(separatedBy: " ").dropFirst(2).joined(separator: " "), at: 0)
        return msgs
    }
}

/// Which of the user's runs a stage's first section is. The course is the same, but with a "Spirit Boost" it has
/// pink orbs (each a burst of speed, 0.33 to 0.60-0.80 screens/s) and starts 1.2 s further on, so each kind needs
/// its own presses (12-07: the pink-orb run's script was dropped on every stage without them). The flat run-in
/// before the course varies; by 2.4-3.2 s the course is in sight and the right run, at the same clock time, is
/// 2-9 off and the wrong one 15-18 (22 stages, 12-06/07). No run presses before that.
let PICK_AT = 3.2
func pickStage(_ tls: [StageTimeline]) -> (done: Bool, pick: Int?, why: String) {
    let live = tls.indices.filter { tls[$0].active && tls[$0].follower != nil }
    guard let f = live.first, tls[f].clock().timeIntervalSince(tls[f].secStart) >= PICK_AT else { return (false, nil, "") }
    let med = live.map { i -> (Int, Double) in let e = tls[i].clockErrs.sorted(); return (i, e.isEmpty ? 999 : e[e.count / 2]) }
    // (the first, pink orbs, only when clearly better: all 10 stages filmed on 12-07 were the other kind)
    let best = med.min { ($0.0 == 0 && tls.count > 1 ? $0.1 + 1 : $0.1) < ($1.0 == 0 && tls.count > 1 ? $1.1 + 1 : $1.1) }!
    let pick = best.1 < 12 ? best.0 : nil
    for i in tls.indices where i != pick { tls[i].drop() }
    return (true, pick, med.map { String(format: "%.1f", $0.1) }.joined(separator: " vs "))
}

/// The slayer's height in a Bonus Stage frame: the y of its red plume (the reddest pixels in the left
/// strip where it runs), nil if not found. Bigger y = lower on screen.
func plumeY(_ im: Img, _ g: Geo) -> Int? {
    var ys: [Int] = []
    for y in stride(from: g.py(0.05), to: g.py(0.98), by: 2) { for x in stride(from: g.px(0.0), to: g.px(0.10), by: 2) {
        let (r, gg, b) = im.rgb(x, y); if r > 190 && gg < 70 && b < 80 { ys.append(y) } } }
    guard ys.count >= 4 else { return nil }
    return ys.sorted()[ys.count / 2]
}
/// Where the slayer's jumps took off, from (place, plume y) readings: a rise of 15+ px right after
/// three steady readings (on the ground or a platform).
func takeoffs(_ r: [(Double, Int)]) -> [Double] {
    var out: [Double] = [], steady: [Int] = []
    for (p, y) in r {
        if steady.count >= 3, let lo = steady.min(), let hi = steady.max(), hi - lo <= 8, y < steady.last! - 15 {
            if out.last.map({ p - $0 > 0.25 }) ?? true { out.append(p) }
            steady = []
        } else { steady.append(y); if steady.count > 3 { steady.removeFirst() } }
    }
    return out
}
/// The Bonus Stage's orb count ("40/50" at the top middle), read as text; nil if unreadable.
func readOrbs(_ im: Img) -> (got: Int, of: Int)? {
    let t = readText(im, x0: 0.42, x1: 0.58, y0: 0.02, y1: 0.12).map(\.text).joined(separator: " ").replacingOccurrences(of: " ", with: "")
    let parts = t.split(separator: "/")
    guard parts.count == 2, let a = Int(parts[0].filter(\.isNumber)), let b = Int(parts[1].filter(\.isNumber).prefix(3)), b > 0, a <= b else { return nil }
    return (a, b)
}
/// A Bonus Stage section is running: its orb counter ("0/45") shows at the top middle, the "/45" in
/// teal; the countdown ("3... 2... 1... Go!") and "Section Completed!" are white only. The frame it
/// appears in is the section's start (the same moment in every run).
func sectionCounter(_ im: Img, _ g: Geo) -> Bool {
    var n = 0
    for y in stride(from: g.py(0.025), to: g.py(0.085), by: 2) { for x in stride(from: g.px(0.42), to: g.px(0.58), by: 2) {
        let (r, gg, b) = im.rgb(x, y); if r < 70 && gg > 110 && b > 110 && abs(gg - b) < 50 { n += 1 } } }
    return n >= 25
}
/// The bonus tab hanging from the top middle of the screen (since the user's no-ads purchase): a
/// yellow tab with a picture on it; one tap claims the bonus ("5 ... left" under the coins), no popup.
/// ~670 yellow samples with it, 0 without (17:58).
func topBonusTab(_ im: Img, _ g: Geo) -> Bool {
    var n = 0
    for y in stride(from: 0, to: g.py(0.041), by: 2) { for x in stride(from: g.px(0.442), to: g.px(0.558), by: 2) {
        let (r, gg, b) = im.rgb(x, y); if r > 170 && gg > 120 && gg < 215 && b < 70 && r - gg > 25 && r - gg < 90 { n += 1 } } }
    return n >= 200
}
/// A quarter or more of the picture near-black (no game screen is; the Chest Hunt's board is ~35,29,17):
/// the emulator window captured black (10:28: a black display in one corner, the toolbar and white beside it).
func mostlyBlack(_ im: Img) -> Bool {
    var n = 0, k = 0
    for y in stride(from: 0, to: im.h, by: max(1, im.h / 30)) { for x in stride(from: 0, to: im.w, by: max(1, im.w / 40)) {
        let (r, g, b) = im.rgb(x, y); k += 1; if r < 12 && g < 12 && b < 12 { n += 1 } } }
    return n * 4 >= k
}
func titleScreen(_ im: Img, _ g: Geo) -> Bool {
    var n = 0, k = 0
    for y in stride(from: g.py(0.05), to: g.py(0.45), by: 12) { for x in stride(from: g.px(0.05), to: g.px(0.95), by: 24) {
        let (r, gg, b) = im.rgb(x, y); k += 1; if r > 235 && gg > 140 && gg < 185 && b < 40 { n += 1 } } }
    return n * 10 > k * 6
}
/// The run's two top-left icons (blue, then orange): up in every run, also with the shop open over the bag button.
func runIconShares(_ im: Img, _ g: Geo) -> (blue: Double, orange: Double) {
    func share(_ x0: Double, _ x1: Double, _ ok: (Int, Int, Int) -> Bool) -> Double {
        var n = 0, c = 0
        for y in stride(from: g.py(0.058), to: g.py(0.135), by: 3) { for x in stride(from: g.px(x0), to: g.px(x1), by: 3) { let (r, gg, b) = im.rgb(x, y); n += 1; if ok(r, gg, b) { c += 1 } } }
        return Double(c) / Double(max(n, 1))
    }
    return (share(0.053, 0.091) { $0 < 60 && $1 > 30 && $1 < 110 && $2 > 110 }, share(0.1, 0.139) { $0 > 215 && $1 > 130 && $1 < 195 && $2 < 110 })
}
func runIcons(_ im: Img, _ g: Geo) -> Bool { runIconShares(im, g).orange > 0.25 }   // (the blue one turns green at times)
func isBonusStage(_ im: Img, _ g: Geo, _ cfg: Config) -> Bool {
    // (some maps have a pink sky too, e.g. Valley of Thanks; the Bonus Stage has no sprint button)
    if [(0.3, 0.18), (0.7, 0.25), (0.5, 0.35), (0.85, 0.15)].filter({ bonusPink(im.rgb(g.px($0.0), g.py($0.1))) }).count >= 3 && !sprintButtonVisible(im, g, cfg) { return true }
    return bonusCounter(im, g)
}
/// The Bonus Stage's orb counter at the top ("7/15"): white digits, a dark-teal total. (In case
/// a stage's sky isn't the usual pink.)
func bonusCounter(_ im: Img, _ g: Geo) -> Bool {
    var teal = 0, white = 0
    for y in stride(from: g.py(0.02), to: g.py(0.09), by: 2) {
        for x in stride(from: g.px(0.44), to: g.px(0.56), by: 2) {
            let (r, gg, b) = im.rgb(x, y)
            if r < 50 && gg > 128 && gg < 176 && b > 148 && b < 192 && b > gg { teal += 1 }
            else if r > 230 && gg > 230 && b > 230 { white += 1 }
        }
    }
    return teal >= 30 && white >= 30
}
/// The Chest Hunt board: the framed dark-brown popup the chests sit on.
func chestBoard(_ im: Img, _ g: Geo) -> Bool {
    // (texts appear over parts of it as chests open: most of these points will do)
    let pts = [(0.08, 0.3), (0.92, 0.3), (0.08, 0.7), (0.92, 0.7), (0.06, 0.12), (0.94, 0.12), (0.5, 0.85), (0.2, 0.85)]
    // dark brown: (35,29,17) on the result screen, (48,36,12) while picking
    // (it brightens to ~(64,44,7) as chests open)
    return pts.filter { let (r, gg, b) = im.rgb(g.px($0.0), g.py($0.1)); return r >= 25 && r <= 80 && gg >= 18 && gg <= 58 && b <= 30 && r > gg && gg > b && r - b >= 15 }.count >= 6
}
/// Where the 30 chests sit (9 + 9 + 9 + 3), in the order they get opened.
let chestCells: [(Double, Double)] = {
    var c: [(Double, Double)] = []
    for y in [0.36, 0.48, 0.61] { for k in 0..<9 { c.append((0.149 + 0.0876 * Double(k), y)) } }
    for x in [0.412, 0.500, 0.588] { c.append((x, 0.73)) }
    return c
}()
var chestIdx = 0, chestLastSeen = Date.distantPast, chestNextTap = Date.distantPast
/// the chest last tapped and the frame just before the tap: the game ignores taps while a chest is still
/// opening, so the next chest is only tapped once this one has visibly changed (20:31: blind taps every
/// 0.9 s lost the Saver's tap and it was opened 4th instead of 2nd)
var chestPending: (cell: (Double, Double), before: Img, at: Date, changed: Int)? = nil, chestRetaps = 0, chestMaxChange = 0.0
/// Hunts in a row with no Saver marked: after one, the wait for its bracket is 1.5 s instead of 5
/// (it showed 0.7-3.9 s after the board read while the user had it; after the reset every hunt waited
/// the full 6 s for nothing, 11-30)
var chestNoSaverRun = 0
/// How much a chest's inside differs between two frames (mean channel difference, 0-255).
func chestChange(_ a: Img, _ b: Img, _ g: Geo, _ c: (Double, Double)) -> Double {
    let hw = Int(0.04 * Double(g.h)), hh = Int(0.028 * Double(g.h)), cx = g.px(c.0), cy = g.py(c.1)
    var sum = 0, n = 0
    for y in stride(from: cy - hh, through: cy + hh, by: 2) { for x in stride(from: cx - hw, through: cx + hw, by: 2) where x > 0 && y > 0 && x < min(a.w, b.w) && y < min(a.h, b.h) {
        let (r1, g1, b1) = a.rgb(x, y), (r2, g2, b2) = b.rgb(x, y)
        sum += abs(Int(r1) - Int(r2)) + abs(Int(g1) - Int(g2)) + abs(Int(b1) - Int(b2)); n += 3
    } }
    return n == 0 ? 0 : Double(sum) / Double(n)
}
var chestFound: [(Double, Double)] = [], chestRead: [(Double, Double)] = [], chestStable = false, chestReadSince = Date.distantPast
var chestSaverDone = false, chestStableAt = Date.distantPast
var chestSaverCell: (Double, Double)?          // the Saver this hunt: never skipped as "already open"
/// The chest the game marks as the Saver (since the user's purchase): after "Locating Saver..." a
/// yellow dashed bracket stays round one chest. Yellow is also the chests' own trim, so only the dark
/// gap just outside each chest is counted (on a filmed board: 24 yellow samples round the Saver, 0 round
/// every other chest, 17:45). Returns its index in `cells`, or nil while there's no clear one.
func saverChest(_ im: Img, _ g: Geo, _ cells: [(Double, Double)]) -> Int? {
    func yel(_ x: Int, _ y: Int) -> Bool { let (r, gg, b) = im.rgb(x, y); return r > 200 && gg > 160 && b < 90 }
    let hw = Int(0.065 * Double(g.h)), hh = Int(0.048 * Double(g.h))      // a chest's half width/height plus the gap (~53, ~40 px)
    var scores: [(Int, Int)] = []
    for (i, c) in cells.enumerated() {
        let cx = g.px(c.0), cy = g.py(c.1); var n = 0
        for y in stride(from: cy - hh, through: cy + hh, by: 2) { for x in [cx - hw - 3, cx - hw + 3, cx + hw - 3, cx + hw + 3] where x > 0 && x < im.w { if yel(x, y) { n += 1 } } }
        for x in stride(from: cx - hw, through: cx + hw, by: 2) { for y in [cy - hh - 2, cy - hh + 4, cy + hh - 4, cy + hh + 2] where y > 0 && y < im.h { if yel(x, y) { n += 1 } } }
        scores.append((n, i))
    }
    scores.sort { $0.0 > $1.0 }
    guard let best = scores.first, best.0 >= 8, scores.count < 2 || scores[1].0 * 3 <= best.0 else { return nil }
    return best.1
}
/// How much of a chest's cell shows the closed chest's orange (0-1): ~0.3+ closed, an opened chest
/// (dark inside) much less. (The game can open a chest by itself: the Saver opened before its tap,
/// and three taps waited 10 s for it to change, 17:50.)
func chestClosedShare(_ im: Img, _ g: Geo, _ c: (Double, Double)) -> Double {
    let hw = Int(0.035 * Double(g.h)), hh = Int(0.03 * Double(g.h)), cx = g.px(c.0), cy = g.py(c.1)
    var n = 0, k = 0
    for y in stride(from: cy - hh, through: cy + hh, by: 2) { for x in stride(from: cx - hw, through: cx + hw, by: 2) where x > 0 && y > 0 && x < im.w && y < im.h {
        let (r, gg, b) = im.rgb(x, y); k += 1
        if r > 170 && gg > 80 && gg < 180 && b < 80 && r - b > 110 { n += 1 }
    } }
    return k == 0 ? 0 : Double(n) / Double(k)
}
/// The closed chests on the board, found by colour (the board's layout follows the screen's shape:
/// 9+9+9+3 on the iPad's, 12+12+6 on the wide emulator), top row first, left to right; empty if it
/// doesn't look like a full board.
func findChests(_ im: Img, _ g: Geo) -> [(Double, Double)] {
    let cell = 4, x0 = g.px(0.05), x1 = g.px(0.95), y0 = g.py(0.2), y1 = g.py(0.85)
    let nx = (x1 - x0) / cell, ny = (y1 - y0) / cell
    guard nx > 0, ny > 0 else { return [] }
    var k = [Bool](repeating: false, count: nx * ny)
    for j in 0..<ny { for i in 0..<nx {
        let (r, gg, b) = im.rgb(x0 + i * cell, y0 + j * cell)
        k[j * nx + i] = r > 170 && gg > 80 && gg < 180 && b < 80 && r - b > 110      // chest orange and its brown
    } }
    var seen = [Bool](repeating: false, count: nx * ny), boxes: [(x0: Int, x1: Int, y0: Int, y1: Int)] = []
    for start in 0..<(nx * ny) where k[start] && !seen[start] {
        var stack = [start], minX = nx, maxX = 0, minY = ny, maxY = 0, n = 0
        seen[start] = true
        while let c = stack.popLast() {
            let i = c % nx, j = c / nx; n += 1
            minX = min(minX, i); maxX = max(maxX, i); minY = min(minY, j); maxY = max(maxY, j)
            for dj in -4...4 { for di in -2...2 {   // (rows bridge the chest's dark middle band)
                let ii = i + di, jj = j + dj
                guard ii >= 0, ii < nx, jj >= 0, jj < ny else { continue }
                let q = jj * nx + ii
                if k[q] && !seen[q] { seen[q] = true; stack.append(q) }
            } }
        }
        let w = (maxX - minX + 1) * cell, h = (maxY - minY + 1) * cell
        let hh = Double(g.h)
        if ProcessInfo.processInfo.environment["ISB_CHESTDEBUG"] != nil { print("blob", minX * cell + x0, minY * cell + y0, w, h, n) }
        // (half a chest counts: on the 42-chest board most chests came apart into a left and a right
        // blob ~19 px apart, both kept as chests; the second tap hit the chest just opened and waited
        // 3 taps for it to change, 10 s a chest, 11-30. Halves are joined below.)
        guard w >= 8, Double(w) < 0.16 * hh, h >= 8, Double(h) < 0.12 * hh, n >= 8 else { continue }
        boxes.append((x0 + minX * cell, x0 + (maxX + 1) * cell, y0 + minY * cell, y0 + (maxY + 1) * cell))
    }
    // join pieces that overlap or nearly touch: within 10 px side by side and 36 px up and down (a
    // chest's lid and base bands can come apart; neighbouring chests are ~48 px apart, rows ~52)
    let gap = 10, vgap = 36
    var merged = true
    while merged {
        merged = false
        outer: for i in 0..<boxes.count { for j in (i + 1)..<boxes.count {
            let a = boxes[i], b = boxes[j]
            if a.y0 - b.y1 < vgap && b.y0 - a.y1 < vgap && a.x0 - b.x1 < gap && b.x0 - a.x1 < gap {
                boxes[i] = (min(a.x0, b.x0), max(a.x1, b.x1), min(a.y0, b.y0), max(a.y1, b.y1)); boxes.remove(at: j); merged = true; break outer
            }
        } }
    }
    let hh = Double(g.h)
    var out: [(Double, Double, Int)] = []
    for b in boxes where Double(b.x1 - b.x0) > 0.06 * hh && Double(b.x1 - b.x0) < 0.16 * hh && Double(b.y1 - b.y0) > 0.04 * hh && Double(b.y1 - b.y0) < 0.12 * hh {
        let cx = Double(b.x0 + b.x1) / 2, cy = Double(b.y0 + b.y1) / 2
        out.append(((cx - Double(g.x)) / Double(g.w), (cy - Double(g.y)) / Double(g.h), Int(cy) / 30))
    }
    if ProcessInfo.processInfo.environment["ISB_CHESTDEBUG"] != nil { print("boxes", boxes.map { "\($0.x0)-\($0.x1)x\($0.y0)-\($0.y1)" }.joined(separator: " "), "h", g.h) }
    guard out.count >= 12 else { return [] }
    return out.sorted { $0.2 != $1.2 ? $0.2 < $1.2 : $0.0 < $1.0 }.map { ($0.0, $0.1) }
}
/// A frame worth looking at later (a slider swiped, the rooms, a new map): shots/events/, at most
/// one per kind every 30 s, the oldest dropped past 300.
var lastEventSnap: [String: Date] = [:]
func snapEvent(_ im: Img, _ kind: String) {
    if DRY { return }
    if let l = lastEventSnap[kind], Date().timeIntervalSince(l) < 30 { return }
    lastEventSnap[kind] = Date()
    let dir = "\(ROOT)/shots/events"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
    savePNG(im, "\(dir)/\(f.string(from: Date()))-\(kind).png")
    if let all = try? FileManager.default.contentsOfDirectory(atPath: dir).sorted(), all.count > 300 {
        for x in all.prefix(all.count - 300) { try? FileManager.default.removeItem(atPath: "\(dir)/\(x)") }
    }
}
/// The "Swipe to Start" slider on the Bonus Stage popup: a green bar with a white handle at one
/// end (left or right, and the bar's height varies with the popup's text). Returns the swipe:
/// from the handle to the bar's far end, as fractions of the screen.
func bonusStartSlider(_ im: Img, _ g: Geo) -> (from: (Double, Double), to: (Double, Double))? {
    func green(_ x: Int, _ y: Int) -> Bool { let (r, gg, b) = im.rgb(x, y); return gg > 140 && gg > r + 60 && gg > b + 60 && b < 120 }   // the bar's pure green (jungle leaves are bluer/duller)
    func white(_ x: Int, _ y: Int) -> Bool { let (r, gg, b) = im.rgb(x, y); return min(r, gg, b) > 150 && max(r, gg, b) - min(r, gg, b) < 25 }   // white or grey handle
    let minRun = Int(Double(g.w) * 0.15)
    var rows: [(y: Int, x0: Int, x1: Int, handleRight: Bool)] = []
    for y in stride(from: g.py(0.60), to: g.py(0.92), by: 3) {
        var bestX0 = 0, bestX1 = -1, x0 = -1, gap = 0
        for x in stride(from: g.px(0.25), to: g.px(0.75), by: 2) {
            if green(x, y) { if x0 < 0 { x0 = x }; gap = 0; if x - x0 > bestX1 - bestX0 { bestX0 = x0; bestX1 = x } }
            else if x0 >= 0 { gap += 2; if gap > 30 { x0 = -1; gap = 0 } }   // text on the bar breaks it up a little
        }
        guard bestX1 - bestX0 >= minRun else { continue }
        func whiteShare(_ a: Int, _ b: Int) -> Double {
            var n = 0, t = 0; for x in stride(from: a, to: b, by: 2) { if white(x, y) { n += 1 }; t += 1 }; return Double(n) / Double(max(1, t)) }
        let hw = Int(Double(g.w) * 0.04)
        let right = whiteShare(bestX1 + 3, bestX1 + 3 + hw), left = whiteShare(bestX0 - 3 - hw, bestX0 - 3)
        if right > 0.5 || left > 0.5 { rows.append((y, bestX0, bestX1, right >= left)) }
    }
    guard rows.count >= 4 else { return nil }
    let mid = rows[rows.count / 2]
    // the popup around it is dark
    let dy = Int(Double(g.h) * 0.07)
    let dark = [mid.y - dy, mid.y + dy].filter { $0 >= 0 && $0 < im.h }.contains { y in
        [mid.x0 + 10, (mid.x0 + mid.x1) / 2, mid.x1 - 10].allSatisfy { let c = im.rgb($0, y); return max(c.0, c.1, c.2) < 60 } }   // the popup: near black, not dark foliage
    guard dark else { return nil }
    func fx(_ x: Double) -> Double { (x - Double(g.x)) / Double(g.w) }
    let y = Double(mid.y - g.y) / Double(g.h), hx = Double(g.w) * 0.025
    // the bar's far end: the green run stops at the white "Swipe to Start" lettering, so carry on
    // over green and white to the last green before the popup's dark (the swipe ended at 0.566 of a
    // bar ending at 0.66, and 9212 swipes in 6.5 h never started the stage, 12-01 02:15)
    var far = mid.handleRight ? mid.x0 : mid.x1, x = far, miss = 0
    while x > 0 && x < im.w - 1 && miss < 40 {   // (the lettering has dark outlines up to ~24 px)
        x += mid.handleRight ? -1 : 1
        if green(x, mid.y) { far = x; miss = 0 } else if white(x, mid.y) { miss = 0 } else { miss += 1 }
    }
    if mid.handleRight { return ((fx(Double(mid.x1) + hx), y), (fx(Double(far)) - 0.01, y)) }
    return ((fx(Double(mid.x0) - hx), y), (fx(Double(far)) + 0.01, y))
}

// ══════════════════════════ debug drawing ══════════════════════════
func annotate(_ im: Img, _ d: Brain.Decision, _ cfg: Config, speed: Double) -> Img {
    var px = im.px
    func rect(_ x0: Int, _ y0: Int, _ x1: Int, _ y1: Int, _ c: (UInt8, UInt8, UInt8)) {
        for x in max(0, x0)..<min(im.w, x1) { for y in [y0, y1] where y >= 0 && y < im.h {
            let o = (y * im.w + x) * 4; px[o] = c.0; px[o+1] = c.1; px[o+2] = c.2 } }
        for y in max(0, y0)..<min(im.h, y1) { for x in [x0, x1 - 1] where x >= 0 && x < im.w {
            let o = (y * im.w + x) * 4; px[o] = c.0; px[o+1] = c.1; px[o+2] = c.2 } }
    }
    let g = d.geo
    let front = g.px(cfg.playerX1)
    rect(g.px(cfg.playerX1 + cfg.ignoreAhead), g.py(cfg.airY0), g.px(cfg.lookX1), g.py(cfg.airY1), (80, 80, 80))
    rect(g.px(cfg.playerX1 + cfg.ignoreAhead), g.py(cfg.groundY0), g.px(cfg.lookX1), g.py(cfg.groundY1), (80, 80, 80))
    rect(g.px(cfg.behindX0), g.py(cfg.groundY0), g.px(cfg.behindX1), g.py(cfg.groundY1), (0, 120, 255))
    rect(g.px(cfg.playerX0), g.py(cfg.floorY) - 2, g.px(cfg.playerX1), g.py(cfg.floorY), (255, 255, 255))
    let reach = front + Int(speed * cfg.leadSeconds)
    rect(reach, g.py(cfg.airY0), reach + 2, g.py(cfg.groundY1), (0, 255, 255))
    for t in d.scan.air {
        rect(t.x0, t.y0 - 2, t.x1, t.y1 + 2, t.kind == .coin ? (255, 220, 0) : t.kind == .box ? (255, 120, 0) : t.kind == .purple ? (160, 0, 255) : (255, 0, 255))
    }
    for t in d.scan.ground { rect(t.x0, t.y0 - 2, t.x1, t.y1 + 2, (255, 0, 0)) }
    if d.jump { rect(5, 5, im.w - 5, im.h - 5, (0, 255, 0)); rect(7, 7, im.w - 7, im.h - 7, (0, 255, 0)) }
    if d.purple { rect(5, 5, im.w - 5, im.h - 5, (160, 0, 255)); rect(7, 7, im.w - 7, im.h - 7, (160, 0, 255)) }
    return Img(px: px, w: im.w, h: im.h)
}

// ══════════════════════════ store ══════════════════════════
// Auto-buy ("buy" in isb.json: "equipment", "upgrade" or "off"): every few minutes open the shop,
// pick the Equipment (sword) or Upgrades (arrow) tab, scroll to the bottom of the list, and buy
// the bottom-most item for as long as its button is green. A red button means saving up.
// iPad only: the positions are the iPad's shop panel.

// Synchronous press for multi-step routines (the caller already holds focus).
func press(_ win: Win, _ g: Geo, imgW: Int, _ f: (Double, Double), holdMs: Double = 60) {
    let k = win.rect.width / Double(imgW)
    let pt = CGPoint(x: win.rect.minX + Double(g.px(f.0)) * k, y: win.rect.minY + Double(g.py(f.1)) * k)
    if ANDROID != nil { androidMenuTap(f); return }
    if IPAD { wdaTouch([(pt.x, pt.y)], holdMs: holdMs); return }
    CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(20_000)
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
    usleep(UInt32(holdMs * 1000))
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
}
/// A menu press on the emulator (shop tabs and buy buttons, popups, the shop's X) through `adb input
/// tap`: the shop's buttons ignored the console's touches, ten presses on a green Buy with nothing
/// bought, while one `adb input tap` bought at once (13:59). Slower (~0.2 s), fine for menus; gameplay
/// taps stay on the console.
func androidMenuTap(_ f: (Double, Double)) {
    noteTouch(f)
    let W = androidTouch.screen.w > 0 ? max(androidTouch.screen.w, androidTouch.screen.h) : 1720
    let H = androidTouch.screen.w > 0 ? min(androidTouch.screen.w, androidTouch.screen.h) : 820
    let p = Process(); p.executableURL = URL(fileURLWithPath: ADB)
    p.arguments = ["-s", ANDROID ?? "emulator-5554", "shell", "input", "tap", "\(Int(f.0 * Double(W)))", "\(Int(f.1 * Double(H)))"]
    try? p.run(); p.waitUntilExit()
}
// A swipe (touch drag). Long and quick, so the game never reads it as a tap on an item.
func swipe(_ win: Win, _ g: Geo, imgW: Int, from a: (Double, Double), to b: (Double, Double), ms: Double = 250) {
    let k = win.rect.width / Double(imgW)
    func pt(_ f: (Double, Double)) -> CGPoint { CGPoint(x: win.rect.minX + Double(g.px(f.0)) * k, y: win.rect.minY + Double(g.py(f.1)) * k) }
    let p0 = pt(a), p1 = pt(b), steps = 12
    // (through adb: the Bonus Stage's start slider ignored the console's drags, 40 tries at 15:49,
    // and went at once to `adb input swipe`; the shop's buttons were the same)
    if ANDROID != nil {
        let W = Double(androidTouch.screen.w > 0 ? max(androidTouch.screen.w, androidTouch.screen.h) : 1720)
        let H = Double(androidTouch.screen.w > 0 ? min(androidTouch.screen.w, androidTouch.screen.h) : 820)
        let p = Process(); p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", ANDROID!, "shell", "input", "swipe", "\(Int(a.0 * W))", "\(Int(a.1 * H))", "\(Int(b.0 * W))", "\(Int(b.1 * H))", "\(Int(ms))"]
        try? p.run(); p.waitUntilExit(); return
    }
    if IPAD { wdaTouch([(p0.x, p0.y), (p1.x, p1.y)], ms: ms, holdMs: 30); return }
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: p0, mouseButton: .left)?.post(tap: .cghidEventTap)
    for i in 1...steps {
        usleep(UInt32(ms * 1000) / UInt32(steps))
        let f = Double(i) / Double(steps)
        let p = CGPoint(x: p0.x + (p1.x - p0.x) * f, y: p0.y + (p1.y - p0.y) * f)
        CGEvent(mouseEventSource: nil, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    }
    CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: p1, mouseButton: .left)?.post(tap: .cghidEventTap)
}

enum ButtonColour: String { case green, red, grey }
/// The bottom-most item's button in the shop list: walk up the buttons' column from the list's
/// bottom edge; the first button met is the bottom row's. Returns its middle and colour.
func bottomShopButton(_ im: Img, _ g: Geo, _ cfg: Config) -> (y: Double, colour: ButtonColour)? {
    func colour(_ y: Double) -> ButtonColour? {
        var c: [ButtonColour: Int] = [:]
        for dx in [-0.02, -0.01, 0.0, 0.01, 0.02] {
            let (r, gg, b) = im.rgb(g.px(cfg.shopBuyX + dx), g.py(y))
            // (red is dark, ~(138,24,10); grey "Quest Reward" ~(140,140,140); white text is neither)
            if gg > 130 && gg > r + 50 && gg > b + 50 { c[.green, default: 0] += 1 }
            else if r > 100 && gg < 60 && b < 60 && r > 2 * gg + 20 { c[.red, default: 0] += 1 }
            else if r > 110 && r < 200 && max(r, gg, b) - min(r, gg, b) < 16 { c[.grey, default: 0] += 1 }
        }
        return c.max { $0.value < $1.value }.flatMap { $0.value >= 3 ? $0.key : nil }
    }
    // the button's text breaks its colour up: gaps up to ~0.03 belong to it; another colour
    // (the row above's button) ends it
    var y = cfg.shopListY1
    while y > cfg.shopListY0 {
        if let c = colour(y) {
            var top = y, probe = y - 0.004
            while probe > cfg.shopListY0 && probe > top - 0.03 {
                if let c2 = colour(probe) { if c2 != c { break }; top = probe }
                probe -= 0.004
            }
            // (a run taller than one button is several green buttons run together across their thin
            // borders: on the wide emulator the bot pressed the middle of that run, the row above the
            // bottom, 10 times, 14:02. Then press just above the bottom edge, inside the bottom one.)
            if y - top >= 0.04 { return (y - top > 0.15 ? y - 0.055 : (y + top) / 2, c) }   // a button, not a stray pixel run
            y = top
        }
        y -= 0.004
    }
    return nil
}

/// Every button in the visible shop list, top to bottom: middle, extent and colour. Rows cut off
/// at the list's top or bottom edge are left out (their text can't be read in full).
func shopButtons(_ im: Img, _ g: Geo, _ cfg: Config) -> [(y: Double, top: Double, bottom: Double, colour: ButtonColour)] {
    func colour(_ y: Double) -> ButtonColour? {
        var c: [ButtonColour: Int] = [:]
        for dx in [-0.02, -0.01, 0.0, 0.01, 0.02] {
            let (r, gg, b) = im.rgb(g.px(cfg.shopBuyX + dx), g.py(y))
            if gg > 130 && gg > r + 50 && gg > b + 50 { c[.green, default: 0] += 1 }
            else if r > 100 && gg < 60 && b < 60 && r > 2 * gg + 20 { c[.red, default: 0] += 1 }
            else if r > 110 && r < 200 && max(r, gg, b) - min(r, gg, b) < 16 { c[.grey, default: 0] += 1 }
        }
        return c.max { $0.value < $1.value }.flatMap { $0.value >= 3 ? $0.key : nil }
    }
    var out: [(y: Double, top: Double, bottom: Double, colour: ButtonColour)] = []
    var y = cfg.shopListY0
    while y < cfg.shopListY1 {
        guard let c = colour(y) else { y += 0.004; continue }
        // the button's text breaks its colour up: gaps up to ~0.03 belong to it
        let top = y; var bottom = y, probe = y + 0.004
        while probe < cfg.shopListY1 && probe < bottom + 0.03 {
            if let c2 = colour(probe) { if c2 != c { break }; bottom = probe }
            probe += 0.004
        }
        // neighbouring rows with the same colour run together (their border is thin): split by
        // the row pitch (~0.128 of the screen)
        if bottom - top >= 0.04 {
            let n = max(1, Int(((bottom - top) + 0.01) / 0.128 + 0.4)), step = (bottom - top) / Double(n)
            for k in 0..<n {
                let a = top + Double(k) * step, b = a + step
                if a > cfg.shopListY0 + 0.01 && b < cfg.shopListY1 - 0.01 { out.append(((a + b) / 2, a, b, c)) }
            }
        }
        y = bottom + 0.008
    }
    return out
}

/// Text in a region of the screen (fractions), with each line's middle height (a fraction of
/// the whole image), read by macOS's Vision.
func readText(_ im: Img, x0: Double, x1: Double, y0: Double, y1: Double) -> [(text: String, y: Double)] {
    var buf = im.px
    guard let ctx = CGContext(data: &buf, width: im.w, height: im.h, bitsPerComponent: 8, bytesPerRow: im.w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let full = ctx.makeImage(),
          let crop = full.cropping(to: CGRect(x: Double(im.w) * x0, y: Double(im.h) * y0,
                                              width: Double(im.w) * (x1 - x0), height: Double(im.h) * (y1 - y0))) else { return [] }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate; req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([req])
    return (req.results ?? []).compactMap { o in
        guard let t = o.topCandidates(1).first?.string else { return nil }
        return (t, y0 + (1 - o.boundingBox.midY) * (y1 - y0))     // Vision's origin is bottom-left
    }
}

/// Text lines in a region with their horizontal extent (fractions of the whole image); `fast` uses
/// Vision's quick recognizer (a few tens of ms: fine for large print like a portal's map name).
func readTextBoxes(_ im: Img, x0: Double, x1: Double, y0: Double, y1: Double, fast: Bool = true) -> [(text: String, left: Double, right: Double)] {
    var buf = im.px
    guard let ctx = CGContext(data: &buf, width: im.w, height: im.h, bitsPerComponent: 8, bytesPerRow: im.w * 4,
                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
          let full = ctx.makeImage(),
          let crop = full.cropping(to: CGRect(x: Double(im.w) * x0, y: Double(im.h) * y0,
                                              width: Double(im.w) * (x1 - x0), height: Double(im.h) * (y1 - y0))) else { return [] }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = fast ? .fast : .accurate; req.usesLanguageCorrection = false
    try? VNImageRequestHandler(cgImage: crop, options: [:]).perform([req])
    return (req.results ?? []).compactMap { o in
        guard let t = o.topCandidates(1).first?.string else { return nil }
        return (t, x0 + o.boundingBox.minX * (x1 - x0), x0 + o.boundingBox.maxX * (x1 - x0))
    }
}

/// A full-resolution screenshot from WebDriverAgent (the stream is half size: too small to read
/// the shop's small print).
func wdaScreenshot() -> Img? {
    guard let r = wda("GET", "/screenshot", timeout: 10), let s = r["value"] as? String,
          let d = Data(base64Encoded: s), let src = CGImageSourceCreateWithData(d as CFData, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    return rgbaImg(cg)
}
/// A full-size picture for reading the shop: the iPad's screenshot, else a capture.
func fullShot(_ win: Win) -> Img? { IPAD ? wdaScreenshot() : capture(win) }

/// The Upgrades tab (already open, scrolled to the top): buy every green "Unlock" whose row text
/// is read and names none of cfg.upgradeSkip, a few pages down. A row whose text can't be read is
/// never bought (it might be a skipped one).
func buyUpgrades(_ win: Win, _ cfg: Config) -> String {
    var bought: [String] = [], skippedNames = Set<String>()
    let skip = cfg.upgradeSkip.map { $0.lowercased().replacingOccurrences(of: " ", with: "") }
    for page in 0..<3 {
        var tries = 0
        while tries < cfg.shopMaxBuys {
            tries += 1
            guard let im = fullShot(win) else { return "upgrades: screenshot failed" }
            let g = findGeo(im)
            let lines = readText(im, x0: 0.715, x1: 0.895, y0: cfg.shopListY0, y1: cfg.shopListY1)
            var pick: (y: Double, name: String)? = nil
            for b in shopButtons(im, g, cfg) where b.colour == .green {
                let text = lines.filter { $0.y >= b.top - 0.01 && $0.y <= b.bottom + 0.01 }.map(\.text).joined(separator: " ")
                let squashed = text.lowercased().replacingOccurrences(of: " ", with: "")
                if text.count < 6 { skippedNames.insert("(unreadable row)"); continue }
                if skip.contains(where: { squashed.contains($0) }) { skippedNames.insert(String(text.prefix(40))); continue }
                pick = (b.y, String(text.prefix(40))); break
            }
            guard let p = pick else { break }
            press(win, g, imgW: im.w, (cfg.shopBuyX, p.y)); bought.append(p.name)
            log("upgrades: bought \"\(p.name)\"")
            usleep(700_000)
        }
        if page < 2, let im = fullShot(win) {   // next page
            swipe(win, findGeo(im), imgW: im.w, from: (0.80, cfg.shopListY1 - 0.05), to: (0.80, cfg.shopListY0 + 0.12)); usleep(900_000)
        }
    }
    return "upgrades: " + (bought.isEmpty ? "nothing affordable" : "bought \(bought.count)") +
        (skippedNames.isEmpty ? "" : " (skipped: \(skippedNames.sorted().joined(separator: "; ")))")
}

/// How many letters must change to turn one text into the other.
func editDistance(_ a: String, _ b: String) -> Int {
    let x = Array(a), y = Array(b)
    if x.isEmpty { return y.count }; if y.isEmpty { return x.count }
    var row = Array(0...y.count)
    for i in 1...x.count {
        var prev = row[0]; row[0] = i
        for j in 1...y.count { let t = row[j]; row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (x[i - 1] == y[j - 1] ? 0 : 1)); prev = t }
    }
    return row[y.count]
}
/// The text of the equipment list's bottom row (scrolled to the end): "Lv. 168 Dash Gloves".
func bottomEquipmentText(_ im: Img) -> String {
    readText(im, x0: 0.70, x1: 0.80, y0: 0.665 + BOTTOM_DY, y1: 0.795 + BOTTOM_DY).map(\.text).joined(separator: " ")
}
var lastShop = Date()     // (a start or an unpause waits a full shopEveryMinutes before the first round: the user asked, 12-01)
/// One shop round, if one is due. Returns a short report of what it did, or nil if it didn't run.
func shopRound(_ win: Win, _ cfg0: Config, force: Bool = false) -> String? {
    var cfg = cfg0
    // (after an auto-ascension: every rebuildShopMinutes, equipment and upgrades both, equipment evenly in steps of 50)
    let rebuild = ANDROID != nil && rebuildSince(cfg) != nil   // (ascend.json, written only by an ascension the bot made: the checkbox's or one the user asked for)
    if rebuild { cfg.buyEquipment = true; cfg.buyUpgrades = true }
    guard cfg.buyEquipment || cfg.buyUpgrades else { return nil }
    guard force || Date().timeIntervalSince(lastShop) > (rebuild ? cfg.rebuildShopMinutes : cfg.shopEveryMinutes) * 60 else { return nil }
    lastShop = Date()
    guard TOUCH else { return "store: only calibrated on the iPad / Android, skipped" }
    tapQueue.sync {}                               // let any pending tap finish
    func shot() -> (Img, Geo)? { guard let im = capture(win) else { return nil }; return (im, findGeo(im)) }
    guard var (im, g) = shot() else { return "store: capture failed" }
    if panelOpen(im, g, cfg) { return "store: a menu covers the screen, skipped" }
    if shopPanelClose(im, g) == nil {
        press(win, g, imgW: im.w, cfg.bagButton)
        // the panel slides in, and the stream can lag: check full screenshots for ~2.4 s
        var opened = false
        for _ in 0..<4 {
            usleep(600_000)
            if let hi = fullShot(win), shopPanelClose(hi, findGeo(hi)) != nil { opened = true; break }
        }
        guard opened else {
            if let hi = fullShot(win) { snapEvent(hi, "shop-not-open") }
            return "store: didn't open"
        }
        guard let s = shot() else { return "store: capture failed" }
        (im, g) = s
    }
    var report = "store:"
    func closeShop() { if let s = shot(), let c = shopPanelClose(s.0, s.1) { press(win, s.1, imgW: s.0.w, c); usleep(400_000) } }
    func onListTab(_ name: String) -> Bool {
        guard let hi = fullShot(win) else { return false }
        if shopListShowing(hi, findGeo(hi)) { return true }
        snapEvent(hi, "shop-\(name)-tab-unread")     // to see what that tab looks like
        return false
    }
    // waiting for a new equipment item (equipment buying off): the bottom item's name, against the last
    // round's; a new one (the Cape) turns equipment auto-buy on. (A name read differently needs two
    // rounds in a row, against a misread.)
    if !cfg.buyEquipment && cfg.buyEquipmentWhenNew, let s = shot() {
        (im, g) = s
        press(win, g, imgW: im.w, cfg.equipmentTab); usleep(600_000)
        if onListTab("equipment") {
            for _ in 0..<5 { swipe(win, g, imgW: im.w, from: (0.80, cfg.shopListY1 - 0.05), to: (0.80, cfg.shopListY0 + 0.02)); usleep(120_000) }
            usleep(700_000)
            if let hi = fullShot(win) {
                // (the bottom row's name, where it sits with the list scrolled to the end: the green buttons
                // run together, so the rows can't be split by them)
                let text = bottomEquipmentText(hi)
                let name = String(text.lowercased().filter { $0.isLetter || $0 == " " }.split(separator: " ").filter { $0 != "lv" }.joined(separator: " "))
                let path = "\(ROOT)/equipment-bottom.json"
                let saved = (FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }) ?? [:]
                func save(_ d: [String: String]) { if let j = try? JSONSerialization.data(withJSONObject: d) { try? j.write(to: URL(fileURLWithPath: path)) } }
                if name.count < 3 {
                    report += " equipment: bottom item's name unreadable;"; snapEvent(hi, "shop-bottom-unread")
                } else if saved["name"] == nil {
                    save(["name": name]); report += " equipment: watching for a new item (bottom now \"\(name)\");"
                } else if let old = saved["name"], editDistance(old, name) <= 2 {   // (a misread, "dash glove" for "dash gloves", 10:33: the same item)
                    if saved["candidate"] != nil { save(["name": name]) }
                } else if name.contains("cape") || saved["candidate"].map({ editDistance($0, name) <= 2 }) == true {
                    save(["name": name]); snapEvent(hi, "new-equipment")
                    // (load-edit-save: the panel writes this file too)
                    if let d = FileManager.default.contents(atPath: CONFIG), var j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
                        j["buyEquipment"] = true; j["buyEquipmentWhenNew"] = false
                        if let o = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) { try? o.write(to: URL(fileURLWithPath: CONFIG)) }
                    }
                    report += " equipment: new item \"\(name)\" unlocked: equipment auto-buy turned on;"
                    cfg.buyEquipment = true   // (and bought in this same round, below)
                    log("store: new equipment \"\(name)\" (was \"\(saved["name"]!)\"): equipment auto-buy on")
                } else {
                    save(["name": saved["name"]!, "candidate": name]); report += " equipment: bottom item now reads \"\(name)\", checking again next round;"
                }
            }
        }
    }
    var equipmentOK = false
    if cfg.buyEquipment {
        press(win, g, imgW: im.w, cfg.equipmentTab); usleep(600_000)
        equipmentOK = onListTab("equipment")
        if !equipmentOK { report += " equipment: tab not recognised (screenshot saved), skipped;" }
    }
    if equipmentOK && rebuild {
        let (r, bottom) = rebuildEquipment(win, cfg)
        report += " " + r + ";"
        // the rebuild is over once the newest item before the ascension is back and at 50 or more
        var st = ascendState()
        if let want = st["bottomItem"] as? String, !want.isEmpty, let b = bottom, editDistance(b.name, want) <= 2, b.level >= 50 {
            st["phase"] = "done"; st["doneWhy"] = "\(b.name) back at \(b.level)"; st["doneAt"] = Date().timeIntervalSince1970; saveAscendState(st)
            report += " rebuild done (\(b.name) at \(b.level)), back to normal buying;"
            log("rebuild: \(b.name) back at level \(b.level): normal buying from now on")
        }
    } else if equipmentOK {
        if ANDROID != nil { shopListFling(win, cfg, end: true) } else { for _ in 0..<5 { swipe(win, g, imgW: im.w, from: (0.80, cfg.shopListY1 - 0.05), to: (0.80, cfg.shopListY0 + 0.02)); usleep(120_000) }
        usleep(700_000) }
        // the multiplier on Max (the bar under the list: Buy | 1 | 10 | 50 | Max): one press then buys
        // as many as the coins allow (the user's call, 14:06); the game keeps the choice
        press(win, g, imgW: im.w, (0.946, 0.806 + BOTTOM_DY)); usleep(500_000)
        var bought = 0
        // the Cape leads once it's unlocked, newest item or not: a new item (Claw, 12-06 14:18) unlocked below it,
        // took the Max buys. With a Cape in the list, its button gets the Max presses
        let cape = cfg.followCape ? capeFirst(win, cfg, maxPresses: 3) : (level: nil, presses: 0, bottom: nil)
        if cape.level != nil { report += cape.presses > 0 ? " equipment: pressed the cape's Max buy \(cape.presses)×;" : " equipment: cape not affordable yet;" }
        for _ in 0..<(cape.level == nil ? 3 : 0) {
            guard let s = shot() else { break }
            (im, g) = s
            guard let b = bottomShopButton(im, g, cfg) else { report += " equipment: couldn't find the bottom item's button;"; snapEvent(im, "shop-unread"); break }
            guard b.colour == .green else { report += b.colour == .red ? " equipment: bottom item not affordable yet;" : " equipment: bottom item can't be bought (grey);"; break }
            press(win, g, imgW: im.w, (cfg.shopBuyX, b.y)); bought += 1
            usleep(500_000)
        }
        if bought > 0 { report += " equipment: pressed the bottom item's Max buy \(bought)×;" }
        // (no pass over the other items on 50x any more: the slow scroll bought nothing, removed at the user's
        // request 12-07. Only the rebuild after an auto-ascension still makes it.)
    }
    if cfg.buyUpgrades, let s = shot() {
        (im, g) = s
        press(win, g, imgW: im.w, cfg.upgradesTab); usleep(600_000)
        guard onListTab("upgrades") else { closeShop(); return report + " Upgrades tab didn't show, closed the shop" }
        // "Buy all available": every affordable upgrade (Vertical Magnets included: the bot chases boxes)
        if let s2 = shot() { press(win, s2.1, imgW: s2.0.w, (0.81, 0.815 + BOTTOM_DY)); usleep(900_000) }
        report += " upgrades: pressed Buy all available"
    }
    if let s = shot(), shopPanelClose(s.0, s.1) != nil { press(win, s.1, imgW: s.0.w, cfg.shopClose); usleep(400_000) }
    return report + String(format: " (%.0f s)", Date().timeIntervalSince(lastShop))
}

/// The Mac stays awake (lid closed too) only while the bot runs and isn't paused: lidawake.sh, next to the code,
/// watches this process and switches macOS's `pmset disablesleep` (needs `./lidawake.sh install`, once).
func keepAwakeWhileRunning() {
    let script = "\(HOME)/Documents/GitHub/GameBots/idle-slayer/lidawake.sh"
    guard FileManager.default.fileExists(atPath: script) else { return }
    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/zsh"); p.arguments = [script, "watch", String(getpid()), PAUSEFILE]
    p.standardInput = FileHandle.nullDevice; p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { log("lid: couldn't start lidawake.sh: \(error)") }
}

// ══════════════════════════ rage mode ══════════════════════════
// The Rage button (top right, left of the portal timer; the user's toggle "Rage mode", 12-05): charged it is a
// bright red square with a flaming face; pressed, the slayer rages (red trail, a big souls gain) and the
// button turns dark with a ~10 minute countdown. Filmed 10:00 12-05.
let RAGE_BUTTON = (0.883, 0.157)
/// The Rage button's look: share of bright red (its frame) and of flame yellow/orange in its square.
func rageShares(_ im: Img, _ g: Geo) -> (red: Double, fire: Double) {
    var red = 0, fire = 0, n = 0
    for j in 0..<20 { for i in 0..<20 {
        let x = g.px(0.859 + 0.048 * Double(i) / 19), y = g.py(0.110 + 0.095 * Double(j) / 19)
        let (r, gg, b) = im.rgb(x, y); n += 1
        if r > 150 && gg < 50 && b < 50 { red += 1 }
        if r > 220 && gg > 120 && b < 90 { fire += 1 }
    } }
    return (Double(red) / Double(n), Double(fire) / Double(n))
}
func rageReady(_ im: Img, _ g: Geo) -> Bool { let s = rageShares(im, g); return s.red > 0.20 && s.fire > 0.02 }
var lastRageTap = Date.distantPast
/// When to spend a charged Rage: the souls multiplier's timer ("38x Souls 00:46", the line under the CpS; a CpS
/// boost uses the same line) and the "MEGA HORDE INCOMING!" banner, read by Vision off the frame loop.
func soulsTimer(_ text: String) -> Double? {
    let s = text as NSString
    guard !text.contains("%"), let re = try? NSRegularExpression(pattern: "S[oO0][a-z]{2,3} +(\\d{2})[:;., ]?(\\d{2})$"),
          let m = re.firstMatch(in: text, range: NSRange(location: 0, length: s.length)),
          let a = Double(s.substring(with: m.range(at: 1))), let b = Double(s.substring(with: m.range(at: 2))), a < 5, b < 60 else { return nil }
    return a * 60 + b
}
func isMegaHorde(_ text: String) -> Bool { text.uppercased().replacingOccurrences(of: "0", with: "O").range(of: "ME[A-Z6]A ?HORD", options: .regularExpression) != nil }
func rageCues(_ im: Img) -> (souls: Double?, horde: Bool, text: String) {
    let a = readText(im, x0: 0.38, x1: 0.62, y0: 0.13, y1: 0.22).map(\.text), b = readText(im, x0: 0.25, x1: 0.75, y0: 0.27, y1: 0.53).map(\.text)
    return (a.compactMap(soulsTimer).max(), b.contains(where: isMegaHorde), (a + ["|"] + b).joined(separator: " / "))
}
final class RageWatch {
    private let lock = NSLock(); private var busy = false, last = Date.distantPast, soulsEnd = Date.distantPast, soulsSeen = Date.distantPast, hordeAt = Date.distantPast
    /// reads this frame in the background, at most twice a second
    func look(_ im: Img) {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard !busy, now.timeIntervalSince(last) > 0.5 else { return }
        busy = true; last = now
        DispatchQueue.global(qos: .utility).async { [self] in
            let c = rageCues(im)
            lock.lock(); busy = false
            // (two readings that agree on when it ends: one misread digit mustn't spend the Rage)
            if let s = c.souls {
                let end = now.addingTimeInterval(s)
                if abs(end.timeIntervalSince(soulsSeen)) < 2.5 { soulsEnd = end }
                soulsSeen = end
            }
            if c.horde { hordeAt = now }
            lock.unlock()
        }
    }
    func why(_ cfg: Config) -> String? {
        lock.lock(); defer { lock.unlock() }
        if Date().timeIntervalSince(hordeAt) < 5 { return "a mega horde" }
        let left = soulsEnd.timeIntervalSinceNow
        return left >= cfg.rageSoulsSeconds ? String(format: "a souls multiplier with %.0f s left", left) : nil
    }
}
let rageWatch = RageWatch()

// ══════════════════════════ auto-ascend ══════════════════════════
// The user's switch (panel "Auto-ascend", 12-03: "learn how to auto-ascend and get to this point again").
// Learned from the user's own ascension, filmed 14:48 12-03 (shots/user-ascend-1203-144844): the top-left
// icon opens the panel; its FIRST tab shows "Ascension" and a purple Ascend card reading "+N Slayer
// Points, +N% CpS bonus, +N% Souls bonus"; pressing the card asks "Ascend — Are you sure?" with a green
// Yes and a red Close. After Yes the coins are 0 and the run starts over on the first map.
// Rebuild (the user's own after that ascension): the shop's Equipment tab, every item bought up the list,
// the multiplier on "50" (it buys up to the next multiple of 50), Upgrades → Buy all available, round
// after round, sprinting and bow spamming between. Never pressed here: the panel's other tabs (the
// Ascension Tree spends Slayer Points), "Stones of Time", and anything not read as Ascend / Yes.
let ASC_TAB = (0.058, 0.924), ASC_CARD = (0.249, 0.70)
let MULT_50 = (0.871, 0.806 + BOTTOM_DY), MULT_MAX = (0.946, 0.806 + BOTTOM_DY)
var nextAscendCheck = Date().addingTimeInterval(180)
let ASCEND_STATE = "\(ROOT)/ascend.json"

/// The Ascension tab's reading: the Ascend card's CpS bonus (nil: not read), and whether the tab shows.
func ascensionTabRead(_ im: Img) -> (showing: Bool, cps: Double?, text: String) {
    let lines = readText(im, x0: 0.0, x1: 0.5, y0: 0.08, y1: 0.86).map(\.text)
    let all = lines.joined(separator: " | ")
    let low = all.lowercased()
    let showing = low.contains("ascension") && low.contains("ascend") && !low.contains("available")   // (the tree tab says "N available")
    // the card's first "bonus" line is the CpS one ("+58.4% CpS bonus."; dimmed it reads "+58.47. LpS bonus.":
    // the % as "7.", so one decimal at most)
    var cps: Double? = nil
    if let l = lines.first(where: { $0.lowercased().contains("bonus") }) {
        let t = l.replacingOccurrences(of: ",", with: "")
        if let r = t.range(of: #"\+\s*[0-9]{1,5}(\.[0-9])?"#, options: .regularExpression) {
            cps = Double(t[r].filter { $0.isNumber || $0 == "." })
        }
    }
    if cps == nil && showing && low.contains("+0") && !low.contains("%") { cps = 0 }   // (just after an ascension the card reads "+0")
    return (showing, cps, all)
}
/// The "Ascend / Are you sure?" dialog: where its Yes button is (nil: not that dialog).
func ascendConfirmYes(_ im: Img) -> (Double, Double)? {
    // (the dialog sits in the screen's middle, 0.36-0.64; Yes at ~0.434, Close at ~0.564, both at 0.761)
    let all = readText(im, x0: 0.33, x1: 0.67, y0: 0.10, y1: 0.70).map(\.text).joined(separator: " ").lowercased()
    guard all.contains("are you sure"), all.contains("ascend") || all.contains("rewards") else { return nil }
    for b in readTextBoxes(im, x0: 0.36, x1: 0.50, y0: 0.70, y1: 0.82, fast: false) where b.text.lowercased().trimmingCharacters(in: .whitespaces) == "yes" {
        return ((b.left + b.right) / 2, 0.761)
    }
    return nil
}

/// The visible rows of the shop's Equipment list: level, name, button colour and middle. Rows are found by
/// their "Lv. N" line and the name under it (the green buttons run together, so they can't split the rows);
/// a "Lv." whose number isn't read is level 0 (Vision drops a lone "0").
func equipmentRows(_ im: Img, _ g: Geo, _ cfg: Config) -> [(y: Double, level: Int, name: String, colour: ButtonColour)] {
    let lines = readText(im, x0: 0.70, x1: 0.80, y0: cfg.shopListY0, y1: cfg.shopListY1).sorted { $0.y < $1.y }
    func colour(_ y: Double) -> ButtonColour? {
        var c: [ButtonColour: Int] = [:]
        for dx in [-0.02, -0.01, 0.0, 0.01, 0.02] { for dy in [-0.012, 0.0, 0.012] {
            let (r, gg, b) = im.rgb(g.px(cfg.shopBuyX + dx), g.py(y + dy))
            if gg > 130 && gg > r + 50 && gg > b + 50 { c[.green, default: 0] += 1 }
            else if r > 100 && gg < 60 && b < 60 && r > 2 * gg + 20 { c[.red, default: 0] += 1 }
            else if r > 110 && r < 200 && max(r, gg, b) - min(r, gg, b) < 16 { c[.grey, default: 0] += 1 }
        } }
        return c.max { $0.value < $1.value }.flatMap { $0.value >= 6 ? $0.key : nil }
    }
    var out: [(y: Double, level: Int, name: String, colour: ButtonColour)] = []
    for (i, l) in lines.enumerated() {
        guard let r = l.text.range(of: #"^\s*[Ll][vV]\.?"#, options: .regularExpression) else { continue }
        let lv = Int(l.text[r.upperBound...].filter(\.isNumber)) ?? 0
        guard i + 1 < lines.count, lines[i + 1].y - l.y < 0.06, lines[i + 1].y - l.y > 0.005 else { continue }
        // (a two-line name: "Champions / Cape" is the Cape)
        var raw = lines[i + 1].text
        if i + 2 < lines.count, lines[i + 2].y - lines[i + 1].y < 0.04, lines[i + 2].text.range(of: #"^\s*[Ll][vV]\.?"#, options: .regularExpression) == nil, !lines[i + 2].text.contains(where: \.isNumber) { raw += " " + lines[i + 2].text }
        let name = raw.lowercased().filter { $0.isLetter || $0 == " " }.split(separator: " ").joined(separator: " ")
        let y = (l.y + lines[i + 1].y) / 2
        // (rows cut off at the list's edges are left out: their button may be half hidden)
        guard name.count >= 3, y > cfg.shopListY0 + 0.04, y < cfg.shopListY1 - 0.04, let c = colour(y) else { continue }
        out.append((y, lv, name, c))
    }
    return out
}
/// Open the shop on its Equipment tab (nil: it didn't open or the tab didn't show).
func openEquipmentTab(_ win: Win, _ cfg: Config) -> Img? {
    guard let im = capture(win) else { return nil }
    var g = findGeo(im)
    if shopPanelClose(im, g) == nil {
        press(win, g, imgW: im.w, cfg.bagButton)
        var opened = false
        for _ in 0..<4 { usleep(600_000); if let hi = fullShot(win), shopPanelClose(hi, findGeo(hi)) != nil { opened = true; break } }
        guard opened else { return nil }
    }
    guard let im2 = capture(win) else { return nil }
    g = findGeo(im2)
    press(win, g, imgW: im2.w, cfg.equipmentTab); usleep(700_000)
    guard let hi = fullShot(win), shopListShowing(hi, findGeo(hi)) else { return nil }
    return hi
}
/// The shop list's white scrollbar thumb (x 0.982) reaches the list's bottom / top end.
func shopThumbAt(_ im: Img, _ g: Geo, end: Bool, _ cfg: Config) -> Bool {
    let ys = end ? [0.008, 0.016, 0.024].map { cfg.shopListY1 - $0 } : [0.185, 0.195, 0.205]
    return ys.filter { y in let (r, gg, b) = im.rgb(g.px(0.9825), g.py(y)); return min(r, gg, b) > 240 }.count >= 2
}
/// Flicks the shop list to its end (or its top), and stops as soon as its scrollbar is there (the user, 12-07: "i bet
/// we can scroll much faster": it was 11 fixed 250 ms swipes a round, the list at its end after the first few).
func shopListFling(_ win: Win, _ cfg: Config, end: Bool) {
    let lo = (0.80, cfg.shopListY1 - 0.05), hi = (0.80, cfg.shopListY0 + 0.05)
    for _ in 0..<8 {
        guard let im = fullShot(win) else { return }
        if shopThumbAt(im, findGeo(im), end: end, cfg) { break }
        swipe(win, findGeo(im), imgW: im.w, from: end ? lo : hi, to: end ? hi : lo, ms: 70); usleep(150_000)
    }
    usleep(300_000)   // (its bounce)
}
func shopListToTop(_ win: Win, _ cfg: Config, _ im: Img) {
    if ANDROID != nil { shopListFling(win, cfg, end: false); return }
    let g = findGeo(im)
    for _ in 0..<8 { swipe(win, g, imgW: im.w, from: (0.80, cfg.shopListY0 + 0.05), to: (0.80, cfg.shopListY1 - 0.02)); usleep(120_000) }
    usleep(600_000)
}
func shopListPageDown(_ win: Win, _ cfg: Config, _ im: Img) {
    // (about two rows a page, so pages overlap: a longer swipe skipped items, 12-05)
    swipe(win, findGeo(im), imgW: im.w, from: (0.80, cfg.shopListY1 - 0.05), to: (0.80, cfg.shopListY0 + 0.30), ms: 800); usleep(400_000)
}
/// Every equipment item and its level, read page by page from the top of the list (the shop open on Equipment).
func readAllEquipment(_ win: Win, _ cfg: Config) -> [(name: String, level: Int)] {
    guard let im0 = fullShot(win) else { return [] }
    shopListToTop(win, cfg, im0)
    var items: [(name: String, level: Int)] = []
    for _ in 0..<12 {
        guard let im = fullShot(win) else { break }
        let rows = equipmentRows(im, findGeo(im), cfg)
        let new = rows.filter { r in !items.contains { editDistance($0.name, r.name) <= 2 } }
        items += new.map { ($0.name, $0.level) }
        if new.isEmpty && !items.isEmpty { break }
        shopListPageDown(win, cfg, im)
    }
    return items
}
/// "This point": every equipment item's level and the HUD's coins / CpS, saved under ascend-snapshots/.
func progressSnapshot(_ win: Win, _ cfg: Config, why: String) -> (path: String, items: [(name: String, level: Int)])? {
    guard let hi0 = fullShot(win) else { return nil }
    let hud = readText(hi0, x0: 0.30, x1: 0.70, y0: 0.0, y1: 0.12).map(\.text)
    guard openEquipmentTab(win, cfg) != nil else { return nil }
    let items = readAllEquipment(win, cfg)
    if let s = capture(win), shopPanelClose(s, findGeo(s)) != nil { press(win, findGeo(s), imgW: s.w, cfg.shopClose); usleep(400_000) }
    let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
    let dir = "\(ROOT)/ascend-snapshots"; try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let path = "\(dir)/\(f.string(from: Date()))-\(why).json"
    let j: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "why": why, "hud": hud,
                            "equipment": items.map { ["name": $0.name, "level": $0.level] }]
    if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: path)) }
    return (path, items)
}
func ascendState() -> [String: Any] { (FileManager.default.contents(atPath: ASCEND_STATE).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:] }
func saveAscendState(_ j: [String: Any]) { if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) { try? d.write(to: URL(fileURLWithPath: ASCEND_STATE)) } }
/// The rebuild after an ascension is on (and since when).
func rebuildSince(_ cfg: Config) -> Date? {
    let j = ascendState()
    guard j["phase"] as? String == "rebuild", let t = j["at"] as? Double else { return nil }
    let since = Date(timeIntervalSince1970: t)
    if Date().timeIntervalSince(since) > cfg.rebuildMinutes * 60 { var k = j; k["phase"] = "done"; k["doneWhy"] = "time"; saveAscendState(k); log("rebuild: \(Int(cfg.rebuildMinutes)) minutes since the ascension, back to normal buying"); return nil }
    return since
}

/// One auto-ascend check, if due: read the Ascension tab's CpS bonus; at or above ascendAtPercent,
/// snapshot the progress, press Ascend and Yes, and start the rebuild. Nil when it didn't run.
func ascendRound(_ win: Win, _ cfg: Config, force: Bool = false, dryRun: Bool = false) -> String? {
    guard ANDROID != nil, cfg.autoAscend || force, force || Date() >= nextAscendCheck else { return nil }
    nextAscendCheck = Date().addingTimeInterval(cfg.ascendCheckMinutes * 60)
    if rebuildSince(cfg) != nil && !force { return nil }      // (not again during a rebuild)
    tapQueue.sync {}
    guard let im0 = capture(win) else { return "ascend: capture failed" }
    let g0 = findGeo(im0)
    if panelOpen(im0, g0, cfg) || ascensionPanelOpen(im0) || shopPanelClose(im0, g0) != nil { return "ascend: a menu covers the screen, skipped" }
    func openTab() -> Img? {
        guard let im = capture(win) else { return nil }
        minionPanelOpenedAt = Date()
        press(win, findGeo(im), imgW: im.w, MINION_PANEL_ICON)
        var opened = false
        for _ in 0..<4 { usleep(600_000); if let hi = fullShot(win), ascensionPanelOpen(hi) { opened = true; break } }
        guard opened, let hi = fullShot(win) else { return nil }
        if !ascensionTabRead(hi).showing { press(win, findGeo(hi), imgW: hi.w, ASC_TAB); usleep(800_000) }
        return fullShot(win)
    }
    func close() {
        for _ in 0..<3 {
            guard let hi = fullShot(win), ascensionPanelOpen(hi) else { return }
            press(win, findGeo(hi), imgW: hi.w, MINION_CLOSE); usleep(800_000)
        }
    }
    guard let hi = openTab() else { close(); return "ascend: the panel didn't open" }
    let r = ascensionTabRead(hi)
    guard r.showing, let cps = r.cps else { snapEvent(hi, "ascend-tab-unread"); close(); return "ascend: the Ascension tab wasn't read (screenshot saved)" }
    guard cps >= cfg.ascendAtPercent else { close(); return String(format: "ascend: CpS bonus +%.1f%% (ascending at %.0f%%), looking again in %.0f min", cps, cfg.ascendAtPercent, cfg.ascendCheckMinutes) }
    // "this point" first (the shop's equipment levels and the HUD), then the ascension
    close()
    log(String(format: "ascend: CpS bonus +%.1f%% ≥ %.0f%%: snapshot of the progress, then ascending", cps, cfg.ascendAtPercent))
    let snap = progressSnapshot(win, cfg, why: "before-ascend")
    if let s = snap { log("ascend: progress saved to \(s.path): " + s.items.map { "\($0.name) \($0.level)" }.joined(separator: ", ")) }
    guard let hi2 = openTab() else { close(); return "ascend: the panel didn't open again" }
    let r2 = ascensionTabRead(hi2)
    guard r2.showing, let cps2 = r2.cps, cps2 >= cfg.ascendAtPercent else { close(); return "ascend: the Ascension tab read differently the second time, not ascending" }
    // the plain Ascend card, found by its title (since 12-05 an Ultra Ascend card stands right of it: the plain
    // one is "Recommended", the Ultra one resets more); the text under the press must be it alone
    guard let title = readTextBoxes(hi2, x0: 0.0, x1: 0.5, y0: 0.58, y1: 0.68, fast: false).first(where: { $0.text.lowercased().trimmingCharacters(in: .whitespaces) == "ascend" }) else {
        snapEvent(hi2, "ascend-card-unread"); close(); return "ascend: no card titled \"Ascend\" found, not pressing" }
    let cardX = (title.left + title.right) / 2
    let card = readText(hi2, x0: max(0, cardX - 0.05), x1: cardX + 0.05, y0: 0.58, y1: 0.86).map(\.text).joined(separator: " ").lowercased()
    guard card.contains("ascend"), !card.contains("ultra"), !card.contains("stone") else { snapEvent(hi2, "ascend-card-unread"); close(); return "ascend: the card under the Ascend press reads \"\(card)\", not pressing" }
    snapEvent(hi2, "ascend-before")
    if dryRun { close(); return String(format: "ascend (dry run): would ascend at +%.1f%%", cps2) }
    press(win, findGeo(hi2), imgW: hi2.w, (cardX, 0.72)); usleep(1_000_000)
    guard let dlg = fullShot(win), let yes = ascendConfirmYes(dlg) else {
        if let d = fullShot(win) { snapEvent(d, "ascend-confirm-unread") }
        // (anything else on screen: the dialog's red Close, then the panel's X)
        if let d = fullShot(win), readText(d, x0: 0.33, x1: 0.67, y0: 0.10, y1: 0.70).map(\.text).joined().lowercased().contains("are you sure") { press(win, findGeo(d), imgW: d.w, (0.564, 0.761)); usleep(600_000) }
        close(); return "ascend: no \"Are you sure?\" dialog with a Yes after pressing Ascend (screenshot saved), not ascending"
    }
    snapEvent(dlg, "ascend-confirm")
    press(win, findGeo(dlg), imgW: dlg.w, yes); usleep(2_500_000)
    if let after = fullShot(win) { snapEvent(after, "ascend-after"); if ascensionPanelOpen(after) { close() } }
    let bottom = snap?.items.last?.name ?? ""
    saveAscendState(["phase": "rebuild", "at": Date().timeIntervalSince1970, "cps": cps2, "snapshot": snap?.path ?? "", "bottomItem": bottom])
    lastShop = .distantPast
    return String(format: "ascend: ASCENDED at +%.1f%% CpS bonus; rebuilding (equipment in steps of 50, upgrades) until \"%@\" is back or %.0f min", cps2, bottom, cfg.rebuildMinutes)
}

/// Is this equipment row the Cape? (the user, 12-03: "focus the cape, buy the cape and everything else follows")
func isCape(_ name: String) -> Bool { name.split(separator: " ").contains { editDistance(String($0), "cape") <= 1 } }

/// One pass down the Equipment list (the multiplier already on 50: each press buys up to the next multiple
/// of 50), from the top, page by page: press the lowest-level green item other than the Cape, keeping every
/// item at or below `cap` (the Cape's level), at most `maxPresses` presses. Returns what it bought.
func evenFiftyPass(_ win: Win, _ cfg: Config, cap: Int?, maxPresses: Int) -> [String] {
    guard let im0 = fullShot(win) else { return [] }
    shopListToTop(win, cfg, im0)
    var bought: [String] = [], seen: [String] = []
    for _ in 0..<12 {
        guard let im = fullShot(win) else { break }
        let g = findGeo(im)
        var rows = equipmentRows(im, g, cfg)
        let fresh = rows.filter { r in !seen.contains { editDistance($0, r.name) <= 2 } }
        if fresh.isEmpty && !seen.isEmpty { break }
        seen += fresh.map(\.name)
        var presses = 0
        while bought.count < maxPresses && presses < 6,
              let pick = rows.filter({ r in r.colour == .green && !isCape(r.name) && (cap.map { r.level < $0 } ?? true) }).min(by: { $0.level < $1.level }) {
            press(win, g, imgW: im.w, (cfg.shopBuyX, pick.y)); bought.append("\(pick.name) \(pick.level)→"); presses += 1
            usleep(450_000)
            guard let im2 = fullShot(win) else { break }
            rows = equipmentRows(im2, findGeo(im2), cfg)
            if let i = bought.indices.last, let now = rows.first(where: { editDistance($0.name, pick.name) <= 2 }) { bought[i] += "\(now.level)" }
        }
        shopListPageDown(win, cfg, im)
    }
    return bought
}
/// The Cape first: the list scrolled to its end, the Cape's button pressed while it's green (each press
/// up to the next multiple of 50 with the multiplier on 50, as many as the coins allow with it on Max).
/// Returns the Cape's level (nil: no Cape in the list yet), the presses, and the bottom row.
func capeFirst(_ win: Win, _ cfg: Config, maxPresses: Int) -> (level: Int?, presses: Int, bottom: (name: String, level: Int)?) {
    guard let im0 = fullShot(win) else { return (nil, 0, nil) }
    if ANDROID != nil { shopListFling(win, cfg, end: true) } else {
        for _ in 0..<6 { swipe(win, findGeo(im0), imgW: im0.w, from: (0.80, cfg.shopListY1 - 0.05), to: (0.80, cfg.shopListY0 + 0.02)); usleep(120_000) }
        usleep(700_000)
    }
    var level: Int? = nil, presses = 0, bottom: (name: String, level: Int)? = nil
    for _ in 0...maxPresses {
        guard let im = fullShot(win) else { break }
        let rows = equipmentRows(im, findGeo(im), cfg)
        if let l = rows.last { bottom = (l.name, l.level) }
        guard let c = rows.first(where: { isCape($0.name) }) else { break }
        level = c.level
        guard c.colour == .green, presses < maxPresses else { break }
        press(win, findGeo(im), imgW: im.w, (cfg.shopBuyX, c.y)); presses += 1; usleep(500_000)
    }
    return (level, presses, bottom)
}

/// The rebuild's equipment buying (the shop open on Equipment), the user's order (12-03): the Cape first,
/// then every other item evenly in steps of 50 (the lowest-level green one first), none above the Cape's
/// level once there is a Cape; before the Cape unlocks, all of them evenly. Ends with the multiplier on Max.
func rebuildEquipment(_ win: Win, _ cfg: Config) -> (report: String, bottom: (name: String, level: Int)?) {
    guard let im0 = fullShot(win) else { return ("equipment: capture failed", nil) }
    press(win, findGeo(im0), imgW: im0.w, MULT_50); usleep(500_000)
    let cape = capeFirst(win, cfg, maxPresses: 10)
    let rest = evenFiftyPass(win, cfg, cap: cape.level, maxPresses: cfg.shopMaxBuys * 2)
    if let im = fullShot(win) { press(win, findGeo(im), imgW: im.w, MULT_MAX); usleep(300_000) }   // (normal rounds expect Max)
    let capeText = cape.level.map { "cape Lv. \($0)" + (cape.presses > 0 ? " (\(cape.presses) buys)" : " (not affordable)") } ?? "no cape yet"
    return ("equipment (rebuild: cape first, the rest in steps of 50): \(capeText); " + (rest.isEmpty ? "others: nothing affordable" : "others: " + rest.joined(separator: ", ")), cape.bottom)
}

// ══════════════════════════ minions ══════════════════════════
// Minion missions (the Ascension panel's third tab; the user's wish, 11-25): when the shortest
// mission is due, open the panel (the blue icon top left), make sure the Minions tab shows, press
// every mission button that reads claim / send / collect, read the timers to know when to look
// again, and close the panel with its X. The panel's FIRST tab holds Ascend: it is never pressed
// (nothing is pressed left of x 0.15 in the tab bar), and nothing whose text says "ascend" is.
// Positions: fractions of the emulator display (1720x820), from screenshots of the panel.
let MINION_PANEL_ICON = (0.0715, 0.095), MINION_TAB = (0.249, 0.924), MINION_CLOSE = (0.442, 0.924)
let MINION_BUTTON_X = (0.335, 0.470), MINION_LIST_Y = (0.29, 0.87)
var nextMinions = Date().addingTimeInterval(120)
var minionPanelOpenedAt = Date.distantPast   // when a minions round last pressed the panel's icon
var ascensionSince: Date?                    // the Ascension panel on screen since (the run loop)
var minionUnknownText = Set<String>()
var minionTabMisses = 0

/// The Ascension panel is open, on ANY tab (its own Ascension tab is brown, not grey: panelOpen missed it,
/// the minions round called it "didn't open" and left it up with Ascend on screen, 00:38): the red close X
/// at the right end of its tab bar, and the dark-red tab bar beside it. Returns the red and bar shares.
func ascensionPanelShares(_ im: Img) -> (red: Double, bar: Double) {
    func share(_ x0: Double, _ x1: Double, _ y0: Double, _ y1: Double, _ ok: (Int, Int, Int) -> Bool) -> Double {
        var n = 0, k = 0
        for y in stride(from: Int(Double(im.h) * y0), to: Int(Double(im.h) * y1), by: 3) {
            for x in stride(from: Int(Double(im.w) * x0), to: Int(Double(im.w) * x1), by: 3) {
                let o = (y * im.w + x) * 4; n += 1
                if ok(Int(im.px[o]), Int(im.px[o + 1]), Int(im.px[o + 2])) { k += 1 }
            }
        }
        return n > 0 ? Double(k) / Double(n) : 0
    }
    // (the X's white cross is in the middle: the button's left and right thirds)
    let red = (share(0.400, 0.418, 0.885, 0.960) { r, g, b in r > 140 && g < 50 && b < 50 } +
               share(0.466, 0.484, 0.885, 0.960) { r, g, b in r > 140 && g < 50 && b < 50 }) / 2
    // the tab bar between the minion and Ascension icons: dark red-brown
    let bar = share(0.12, 0.20, 0.880, 0.960) { r, g, b in r > 90 && r < 200 && g < 80 && b < 70 && r > g + 40 }
    return (red, bar)
}
func ascensionPanelOpen(_ im: Img) -> Bool { let s = ascensionPanelShares(im); return s.red > 0.6 && s.bar > 0.5 }

/// The floating "50 earned / Ascend to claim them" a claim puts over the list for a second or two
/// (19:09: read into the buttons, "Ascend, ti", and the round stopped there).
func minionOverlayLine(_ t: String) -> Bool {
    let l = t.lowercased()
    return l.contains("earned") || l.contains("claim them") || l.contains("to claim") || minionAscendWord(l)
}
/// A word that reads like "ascend", misread or not ("Ascand", "ASSend" seen on the floating text, 22:14).
/// ("send" alone is not one: it's three letters off.)
func minionAscendWord(_ l: String) -> Bool {
    l.split(whereSeparator: { !$0.isLetter }).contains { w in
        let w = w.lowercased()
        return w.hasPrefix("asc") || (w.count >= 5 && editDistance(w, "ascend") <= 2)
    }
}
func minionOverlay(_ im: Img) -> Bool {
    readText(im, x0: 0.30, x1: 0.70, y0: 0.25, y1: MINION_LIST_Y.1).contains { minionOverlayLine($0.text) }
}
/// The Minions tab is showing: its rows' "Reward" bars and "Lv." / mission buttons are read.
func minionsTabShowing(_ im: Img) -> Bool {
    let t = readText(im, x0: 0.02, x1: 0.48, y0: MINION_LIST_Y.0, y1: MINION_LIST_Y.1).filter { !minionOverlayLine($0.text) }.map(\.text).joined(separator: " ").lowercased()
    return t.contains("reward") && (t.contains("lv") || t.contains("mission")) && !t.contains("ascend")
}
/// The mission buttons' text, one entry per button (its lines grouped by height), top to bottom.
func minionButtons(_ im: Img) -> [(text: String, y: Double)] {
    let lines = readText(im, x0: MINION_BUTTON_X.0, x1: MINION_BUTTON_X.1, y0: MINION_LIST_Y.0, y1: MINION_LIST_Y.1).sorted { $0.y < $1.y }
    var out: [(text: String, y: Double)] = []
    for l in lines {
        if let last = out.last, l.y - last.y < 0.07 {
            out[out.count - 1].text += " " + l.text
            out[out.count - 1].y = (out[out.count - 1].y + l.y) / 2
        } else { out.append((l.text, l.y)) }
    }
    return out
}
/// A button to press: it says claim / send / collect (and not "mission" or "ascend").
func minionPressable(_ text: String) -> Bool {
    let t = text.lowercased()
    // ("On a Mission..." runs; "Send on Mission (-10)" is the one to press after a claim)
    // (and never anything that reads "sell": a misread of the floating text came back as "SELL Send on
    // Mission", 13:53; that press was Send, but a Sell button must never be pressed on a misread)
    if t.contains("on a mission") || t.contains("sell") || minionAscendWord(t) { return false }
    return ["claim", "send", "collect", "start", "go!", "ready", "complete", "finish"].contains { t.contains($0) }
}
/// The rows' remaining times ("2h 36m", "22h 36m", "38m 10s"), in seconds.
func minionTimers(_ im: Img) -> [Double] {
    // (one row's time can come back as two pieces, "22h" and "36m": join the pieces at one height)
    var rows: [(text: String, y: Double)] = []
    for l in readText(im, x0: 0.18, x1: 0.33, y0: MINION_LIST_Y.0, y1: MINION_LIST_Y.1).sorted(by: { $0.y < $1.y }) {
        if let last = rows.last, abs(l.y - last.y) < 0.03 { rows[rows.count - 1].text += " " + l.text } else { rows.append(l) }
    }
    return rows.compactMap { l in
        let t = l.text.lowercased().replacingOccurrences(of: " ", with: "")
        var secs = 0.0, found = false
        for (unit, k) in [("d", 86400.0), ("h", 3600.0), ("m", 60.0), ("s", 1.0)] {
            if let r = t.range(of: "[0-9]+\(unit)", options: .regularExpression) {
                secs += (Double(t[r].dropLast()) ?? 0) * k; found = true
            }
        }
        return found ? secs : nil
    }
}

/// One minions round, if one is due. Returns a short report, or nil if it didn't run.
func minionRound(_ win: Win, _ cfg: Config, force: Bool = false) -> String? {
    guard ANDROID != nil, cfg.sendMinions, force || Date() >= nextMinions else { return nil }
    nextMinions = Date().addingTimeInterval(15 * 60)     // (if the round below fails: try again later)
    tapQueue.sync {}
    guard let im0 = capture(win) else { return "minions: capture failed" }
    var g = findGeo(im0)
    if panelOpen(im0, g, cfg) || ascensionPanelOpen(im0) { return "minions: a menu covers the screen, skipped" }
    minionPanelOpenedAt = Date()
    press(win, g, imgW: im0.w, MINION_PANEL_ICON)
    // (the panel on any tab: by its red X and tab bar; it opens on the tab it was left on, and its
    // Ascension tab isn't grey: "didn't open" left it up with Ascend showing, 00:38)
    var opened = false
    for _ in 0..<4 {
        usleep(600_000)
        if let hi = fullShot(win), ascensionPanelOpen(hi) { opened = true; break }
    }
    func close() {
        for _ in 0..<3 {
            guard let hi = fullShot(win), ascensionPanelOpen(hi) else { return }
            g = findGeo(hi); press(win, g, imgW: hi.w, MINION_CLOSE); usleep(800_000)
        }
        if let hi = fullShot(win), ascensionPanelOpen(hi) { snapEvent(hi, "minions-not-closed"); log("minions: the panel didn't close") }
    }
    guard opened else { if let hi = fullShot(win) { snapEvent(hi, "minions-not-open") }; close(); return "minions: the panel didn't open" }
    guard let hi0 = fullShot(win) else { close(); return "minions: capture failed" }
    if !minionsTabShowing(hi0) {
        press(win, findGeo(hi0), imgW: hi0.w, MINION_TAB); usleep(800_000)
        guard let hi1 = fullShot(win), minionsTabShowing(hi1) else {
            if let hi = fullShot(win) { snapEvent(hi, "minions-tab-unread") }
            close()
            // (twice in a row: the tab isn't there; the user's reset left the panel with two tabs and no
            // Minions, 11-30. Don't open the Ascension panel, Ascend button and all, every 15 minutes)
            minionTabMisses += 1
            if minionTabMisses >= 2 { nextMinions = Date().addingTimeInterval(6 * 3600); return "minions: the Minions tab didn't show twice in a row (no minions since the reset?): looking again in 6 hours" }
            return "minions: the Minions tab didn't show (screenshot saved), closed the panel"
        }
    }
    minionTabMisses = 0
    var pressed: [String] = [], timers: [Double] = []
    for page in 0..<2 {
        if let hi = fullShot(win) {   // page 0: the top of the list (it keeps its scroll); page 1: the rows below (5 minions: two pages)
            if page == 0 { swipe(win, findGeo(hi), imgW: hi.w, from: (0.25, 0.36), to: (0.25, 0.80), ms: 400) }
            else { swipe(win, findGeo(hi), imgW: hi.w, from: (0.25, 0.80), to: (0.25, 0.36), ms: 600) }
            usleep(900_000)
        }
        var presses = 0, popups = 0
        while presses < 12 {
            guard var hi = fullShot(win) else { break }
            // wait out the floating "earned / Ascend to claim them" text (up to ~5 s)
            for _ in 0..<8 where minionOverlay(hi) { usleep(600_000); if let h = fullShot(win) { hi = h } }
            if minionOverlay(hi) { snapEvent(hi, "minions-overlay"); close(); return "minions: pressed \(pressed.joined(separator: ", ")); the floating text didn't go, closed the panel" }
            // a popup over the panel (an achievement, 19:09: "Minion Captain"): its Close, then read again
            if popups < 3, let c = popupClose(hi, findGeo(hi), cfg) {
                popups += 1; log("minions: closing a popup over the panel"); press(win, findGeo(hi), imgW: hi.w, c); usleep(900_000); continue
            }
            guard minionsTabShowing(hi) else {   // (something else over the list? see it first)
                snapEvent(hi, "minions-after-press"); log("minions: the list isn't readable after a press (screenshot saved)")
                close(); return "minions: pressed \(pressed.joined(separator: ", ")); then the list wasn't readable, closed the panel"
            }
            let buttons = minionButtons(hi)
            for b in buttons where !minionPressable(b.text) && !b.text.lowercased().contains("on a mission") && !minionOverlayLine(b.text) {
                if minionUnknownText.insert(b.text).inserted { snapEvent(hi, "minions-unknown-button"); log("minions: a button reads \"\(b.text)\" (not pressed; screenshot saved)") }
            }
            guard let b = buttons.first(where: { minionPressable($0.text) }) else {
                timers += minionTimers(hi); break
            }
            press(win, findGeo(hi), imgW: hi.w, ((MINION_BUTTON_X.0 + MINION_BUTTON_X.1) / 2, b.y))
            pressed.append(b.text); presses += 1
            usleep(1_200_000)
        }
    }
    close()
    // look again when the shortest mission is due (a minute after), between 5 and 60 minutes away
    let soonest = timers.min()
    nextMinions = Date().addingTimeInterval(min(3600, max(300, (soonest ?? 900) + 60)))
    let f = DateFormatter(); f.dateFormat = "HH:mm"
    return "minions: " + (pressed.isEmpty ? "nothing to claim or send" : "pressed \(pressed.joined(separator: "; "))") +
        (soonest.map { String(format: "; next due in %.0f min", $0 / 60) } ?? "; no timers read") + "; looking again at \(f.string(from: nextMinions))"
}

// ══════════════════════════ quests ══════════════════════════
// Quest rewards (the user's wish, 11-27): the shop's third tab (yellow quest icon) lists Event, Daily
// and Main quests; a finished one has a green "Claim Reward" button at the row's right end, and the
// row goes away once claimed. Every 30 minutes: open the shop, that tab, scroll to the top, press each
// green Claim Reward, scrolling down to the end, close. Only Claim Reward is pressed: never the
// Daily Quests header's green "+2", never the gem shop or the "more" (⋮) tab.
let QUEST_TAB = (0.781, 0.931), QUEST_BUTTON_X = (0.895, 0.975), QUEST_LIST_Y = (0.16, 0.87)
var nextQuests = Date().addingTimeInterval(240)

/// The text of the quest list's button column, lines within 0.05 joined (Claim / Reward are two lines).
func questButtons(_ im: Img) -> [(text: String, y: Double)] {
    let lines = readText(im, x0: QUEST_BUTTON_X.0, x1: QUEST_BUTTON_X.1, y0: QUEST_LIST_Y.0, y1: QUEST_LIST_Y.1).sorted { $0.y < $1.y }
    var out: [(text: String, y: Double)] = []
    for l in lines {
        if let last = out.last, l.y - last.y < 0.05 {
            out[out.count - 1].text += " " + l.text
            out[out.count - 1].y = (out[out.count - 1].y + l.y) / 2
        } else { out.append((l.text, l.y)) }
    }
    return out
}
/// Green under a button (the Claim Reward button is ~(16,170,40)): most of a small box around it.
func questButtonGreen(_ im: Img, _ y: Double) -> Bool {
    var n = 0, k = 0
    for dy in stride(from: -0.04, through: 0.04, by: 0.01) {
        for x in [0.905, 0.915, 0.955, 0.965] {
            let px = Int(Double(im.w) * x), py = Int(Double(im.h) * (y + dy))
            guard py >= 0 && py < im.h else { continue }
            let o = (py * im.w + px) * 4, r = Int(im.px[o]), gg = Int(im.px[o + 1]), b = Int(im.px[o + 2])
            n += 1; if gg > 120 && gg > r + 50 && gg > b + 50 { k += 1 }
        }
    }
    return n > 0 && Double(k) / Double(n) > 0.5
}
func questClaimable(_ b: (text: String, y: Double), _ im: Img) -> Bool {
    let t = b.text.lowercased()
    return t.contains("claim") && !t.contains("sell") && !minionAscendWord(t) && questButtonGreen(im, b.y)
}
/// The quests tab is showing: the panel's headers ("Main Quests", "Daily Quests", "Event Quests").
func questsTabShowing(_ im: Img) -> Bool {
    let t = readText(im, x0: 0.63, x1: 0.99, y0: 0.15, y1: 0.87).map { $0.text.lowercased() }.joined(separator: " ")
    return t.contains("quests") || (t.contains("locked") && t.contains("kill"))
}
// ══════════════════════════ quest mode ══════════════════════════
// The panel's "Quest mode" (the user's wish, 12-03): finish quests across maps on its own. Each quest round
// (every 15 minutes) also reads the open "Kill N <monster>" quests and their progress; a monster's maps come
// from the Enemies wiki (an evolution lives where its base monster does). While any map-bound quest moved
// since the last read, the bot stays (portal auto off); once none did (nothing left here for the open
// quests, or an evolution that isn't bought), portal.json is set to take the maps the open quests need
// and jump the rest. Bonus Stage monsters, crits, coins and gems count on any map and don't steer.
let QUEST_MAPS = ["Hills", "Modern City", "Jungle", "Frozen Fields", "Haunted Castle", "Mystic Valley", "Factory", "Hot Desert", "Funky Space"]
/// A quest's monster (letters only, lower case) → its maps; checked in order, so "goblin" (Bonus Stage) and
/// the evolutions' base names match before shorter words. ([] = any map / Bonus Stage: doesn't steer.)
let QUEST_MONSTERS: [(String, [String])] = [
    ("goblin", []), ("hornet", ["Hills", "Jungle"]), ("wasp", ["Hills", "Jungle"]),
    ("worm", ["Hills", "Modern City", "Haunted Castle"]), ("jelly", ["Frozen Fields", "Modern City", "Factory"]),
    ("mushroom", ["Jungle", "Mystic Valley"]), ("carniplant", ["Jungle"]), ("yeti", ["Frozen Fields"]),
    ("wraith", ["Frozen Fields"]), ("demon", ["Haunted Castle"]), ("tree", ["Mystic Valley"]),
    ("wildfire", ["Mystic Valley"]), ("barrel", ["Factory"]), ("gas", ["Factory"]), ("cobra", ["Hot Desert"]),
    ("scorpion", ["Hot Desert"]), ("vulture", ["Hot Desert"]), ("funkloud", ["Funky Space"]), ("note", ["Funky Space"]),
    ("bat", ["Modern City", "Haunted Castle"]),
]
func questMonsterMaps(_ name: String) -> [String]? {
    let k = mapKey(name)
    return QUEST_MONSTERS.first { k.contains($0.0) }?.1
}
struct OpenQuest { var monster: String; var target: Int; var done: Int?; var maps: [String]
    /// the same quest on every page and read: its table word (OCR misreads "Venus" as "Yenus") and target
    var key: String { let k = mapKey(monster); return (QUEST_MONSTERS.first { k.contains($0.0) }?.0 ?? k) + "\(target)" } }
/// The quest list's "Kill N <monster>." lines and their "done/N" progress, from one page of the list
/// (the text column, read top to bottom: a quest's kill line, then its progress under the bar).
func questKills(_ im: Img) -> [OpenQuest] {
    let lines = readText(im, x0: 0.70, x1: 0.895, y0: QUEST_LIST_Y.0, y1: QUEST_LIST_Y.1).sorted { $0.y < $1.y }
    func num(_ s: Substring) -> Int? { Int(s.filter { $0.isNumber }) }
    var out: [OpenQuest] = [], cur: (text: String, y: Double)? = nil
    func finish(_ done: Int?, _ total: Int?) {
        guard let c = cur else { return }
        cur = nil
        let t = c.text.replacingOccurrences(of: "with arrows", with: "")
        guard let m = t.range(of: #"[Kk]ill\s+([0-9][0-9,.]*)\s+(.+)"#, options: .regularExpression) else { return }
        let rest = t[m].dropFirst(4).trimmingCharacters(in: .whitespaces)
        let parts = rest.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, let n = num(parts[0]), n > 0 else { return }
        let monster = String(parts[1]).replacingOccurrences(of: ".", with: "").trimmingCharacters(in: .whitespaces)
        guard let maps = questMonsterMaps(monster) else { out.append(OpenQuest(monster: monster, target: n, done: nil, maps: [])); return }
        out.append(OpenQuest(monster: monster, target: n, done: total == n ? done : nil, maps: maps))
    }
    for l in lines {
        let t = l.text.trimmingCharacters(in: .whitespaces)
        if let r = t.range(of: #"^[0-9][0-9,]*\s*/\s*[0-9][0-9,]*$"#, options: .regularExpression) {
            let p = t[r].split(separator: "/"); finish(num(p[0]), num(p[1])); continue
        }
        if t.lowercased().hasPrefix("kill ") { finish(nil, nil); cur = (t, l.y); continue }
        if var c = cur, l.y - c.y < 0.09, !t.lowercased().contains("locked"), !t.lowercased().contains("claim") { c.text += " " + t; c.y = l.y; cur = c }
    }
    finish(nil, nil)
    return out
}
var questLastRead: [String: Int] = [:]      // monster → done, at the last read (map-bound quests only)
var questLastAt: Date? = nil
var questLastCount = 0                       // map-bound quests at the last good read
// questHold (isb.json, the user's wish 12-03): while an open quest names a held monster the bot stays on
// this map whatever the counts say, and portalStep never presses the portal. It is on from the start (before
// the first read) and lets go only after two reads in a row with no held quest open (a misread line
// mustn't free it).
var questHoldWords: [String] = []
var questHoldActive = false
var questHoldClearReads = 0
/// Quest mode's decision from this round's open quests: stay while a map-bound quest moved, else steer the
/// portal to the maps the open quests need. Writes portal.json; returns the log line.
func questSteer(_ quests: [OpenQuest], claimed: Int = 0, write: Bool = true) -> String {
    let bound = quests.filter { !$0.maps.isEmpty }
    // a short read (the list half read: 2 quests at 10:05 and none at 10:28 on 12-03, rounds right after a
    // Chest Hunt) changes nothing: the portal setting stays and the round runs again in 2 minutes
    if questLastAt != nil && claimed == 0 && bound.count * 2 < questLastCount {
        nextQuests = Date().addingTimeInterval(120)
        return "quest mode: read only \(bound.count) of the \(questLastCount) quests seen last time; portal setting kept, reading again in 2 minutes"
    }
    questLastCount = bound.count
    var need: [String: Int] = [:]
    for q in bound { for m in q.maps { need[m, default: 0] += 1 } }
    let good = QUEST_MAPS.filter { need[$0] != nil }.sorted { need[$0]! > need[$1]! }
    let bad = QUEST_MAPS.filter { need[$0] == nil }
    var now: [String: Int] = [:]
    for q in bound { if let d = q.done { now[q.key] = d } }
    // moved: a map-bound quest's count went up; a first read (no baseline) counts as moving, so the bot stays
    // and looks again next round. A quest gone since the last read (finished and claimed) doesn't keep the
    // bot here: if this map's other quests still count, their numbers went up too
    let gone = questLastRead.keys.filter { k in now[k] == nil && !bound.contains { $0.key == k } }
    let up = now.filter { k, v in (questLastRead[k] ?? v) < v }.map { $0.key }
    let first = questLastAt == nil
    let moved = first || !up.isEmpty
    questLastRead = now; questLastAt = Date()
    var held: [String] = []
    if !questHoldWords.isEmpty {
        held = bound.filter { q in questHoldWords.contains { mapKey(q.monster).contains($0) } }.map { $0.monster }
        if !held.isEmpty { questHoldActive = true; questHoldClearReads = 0 }
        else if questHoldActive { questHoldClearReads += 1; if questHoldClearReads >= 2 { questHoldActive = false } }
    } else { questHoldActive = false }
    let stay = (moved && !bound.isEmpty) || questHoldActive
    let j: [String: Any] = ["auto": !stay && !good.isEmpty, "good": good, "bad": bad, "unknown": "skip", "other": "skip", "by": "quest mode"]
    if write, let d = try? JSONSerialization.data(withJSONObject: j, options: [.sortedKeys]) { try? d.write(to: URL(fileURLWithPath: "\(ROOT)/portal.json")) }
    let list = bound.map { "\($0.monster) \($0.done.map(String.init) ?? "?")/\($0.target)" }.joined(separator: ", ")
    if bound.isEmpty { return "quest mode: no map-bound quest open; portals left to jump" }
    if questHoldActive { return "quest mode: HOLDING (questHold: " + (held.isEmpty ? "none read this time, \(questHoldClearReads) of 2 clear reads" : held.joined(separator: ", ")) + "); portal off; open: \(list)" }
    if stay { return "quest mode: staying (" + (first ? "first read" : "moved: " + up.joined(separator: ", ")) + "); open: \(list)" }
    return "quest mode: nothing moved here since the last read" + (gone.isEmpty ? "" : " (finished: " + gone.joined(separator: ", ") + ")") + ": taking portals to \(good.joined(separator: ", ")); open: \(list)"
}

func questRound(_ win: Win, _ cfg: Config, force: Bool = false) -> String? {
    guard ANDROID != nil, cfg.claimQuests || cfg.questMode, force || Date() >= nextQuests else { return nil }
    if questHoldWords != cfg.questHold { questHoldWords = cfg.questHold; questHoldActive = !cfg.questHold.isEmpty; questHoldClearReads = 0 }
    nextQuests = Date().addingTimeInterval((cfg.questMode ? 15 : 30) * 60)
    tapQueue.sync {}
    guard let im0 = capture(win) else { return "quests: capture failed" }
    let g = findGeo(im0)
    if panelOpen(im0, g, cfg) || ascensionPanelOpen(im0) { return "quests: a menu covers the screen, skipped" }
    func close() {
        for _ in 0..<3 {
            guard let s = fullShot(win), let c = shopPanelClose(s, findGeo(s)) else { return }
            press(win, g, imgW: s.w, c); usleep(500_000)
        }
    }
    if shopPanelClose(im0, g) == nil {
        press(win, g, imgW: im0.w, cfg.bagButton)
        var opened = false
        for _ in 0..<4 {
            usleep(600_000)
            if let hi = fullShot(win), shopPanelClose(hi, findGeo(hi)) != nil { opened = true; break }
        }
        guard opened else {
            if let hi = fullShot(win) { snapEvent(hi, "quests-shop-not-open") }
            return "quests: the shop didn't open"
        }
    }
    press(win, g, imgW: im0.w, QUEST_TAB); usleep(800_000)
    guard let t0 = fullShot(win), shopPanelClose(t0, findGeo(t0)) != nil, questsTabShowing(t0) else {
        if let hi = fullShot(win) { snapEvent(hi, "quests-tab-unread") }
        close(); return "quests: the quests tab didn't show (screenshot saved), closed the shop"
    }
    for _ in 0..<4 { swipe(win, g, imgW: im0.w, from: (0.80, 0.30), to: (0.80, 0.80), ms: 200); usleep(100_000) }
    usleep(700_000)
    var claimed = 0, lastPage = "", kills: [OpenQuest] = []
    pages: for _ in 0..<12 {
        for _ in 0..<8 {
            guard let im = fullShot(win) else { break pages }
            guard shopPanelClose(im, findGeo(im)) != nil else { break pages }
            if let c = popupClose(im, findGeo(im), cfg) { press(win, g, imgW: im.w, c); usleep(700_000); continue }
            guard let b = questButtons(im).first(where: { questClaimable($0, im) }) else { break }
            press(win, g, imgW: im.w, (0.933, b.y)); claimed += 1
            usleep(1_200_000)
        }
        guard let im = fullShot(win) else { break }
        if cfg.questMode { for q in questKills(im) { if let i = kills.firstIndex(where: { $0.key == q.key }) { if kills[i].done == nil { kills[i].done = q.done } } else { kills.append(q) } } }
        let page = questButtons(im).map { $0.text }.joined(separator: "|") + readText(im, x0: 0.70, x1: 0.89, y0: 0.16, y1: 0.87).map { $0.text }.joined()
        if page == lastPage { break }           // the list's end: a scroll changed nothing
        lastPage = page
        swipe(win, g, imgW: im0.w, from: (0.80, 0.75), to: (0.80, 0.40), ms: 500); usleep(900_000)
    }
    close()
    let claimLine = claimed > 0 ? "quests: pressed Claim Reward \(claimed)×" : "quests: nothing to claim"
    // (a claim this round ends a quest: the next round's read is the one that decides about this map)
    if cfg.questMode { return claimLine + "; " + questSteer(kills, claimed: claimed) }
    return claimLine
}

// ══════════════════════════ commands ══════════════════════════
func writeStatus(_ state0: String, _ b: Brain) {
    let state = TOUCH || AXIsProcessTrusted() ? state0 : "no accessibility permission"
    let s = String(format: "{\"pid\":%d,\"ts\":%.0f,\"state\":\"%@\",\"ipad\":%@,\"android\":%@,\"tapsPerSec\":%.2f,\"speed\":%.0f,\"tapDelayMs\":%.0f,\"jumps\":%d,\"taps\":%d,\"sprints\":%d,\"presses\":%d,\"burstN\":%d,\"burstSec\":%.2f}",
                   getpid(), Date().timeIntervalSince1970, state, IPAD ? "true" : "false", ANDROID != nil ? "true" : "false", androidTapRate, b.speed, b.extraLead * 1000, b.jumps, b.spams, b.sprints, totalPresses, burstN, lastBurstSec)
    try? s.write(toFile: STATUSFILE, atomically: true, encoding: .utf8)
}

var activeBrain: Brain?
var roomDir = 1                 // which way to walk in the rooms
var noButtonFrames = 0
var lastBonusT = Date.distantPast   // no room-walking right after a Bonus Stage (its end screens have no sprint button)
var roomWalls = 0               // walls hit in this room (after the first, it steps slowly looking for a door)
var lastSig = 0, lastChange = Date(), frozenSince: Date?
// Cheap fingerprint of the picture: a coarse grid of pixels.
func frameSignature(_ im: Img) -> Int {
    var h = Hasher()
    for y in stride(from: im.h / 8, to: im.h * 7 / 8, by: 23) {
        for x in stride(from: im.w / 8, to: im.w * 7 / 8, by: 29) { let o = (y * im.w + x) * 4; h.combine(im.px[o]); h.combine(im.px[o + 1]) }
    }
    return h.finalize()
}
func stamp(_ d: Date) -> String { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f.string(from: d) }

/// How long one press of a burst really takes on the iPad (WDA plays them slower when the iPad is
/// hot: ~50 ms asked can come out ~280 ms), learned from each burst's round trip.
var sprintNext = false        // spam-only on the iPad: the next burst starts with a sprint press (only when it's charged: each press costs time)
var burstN = 16                // presses in the next burst, steered so each WDA call lasts about spamBurstSec + its overhead
var lastBurstN = 0
var lastBurstSec = 0.0
var totalPresses = 0
var burstTargetSec = 1.1       // set from the config (spamBurstSec + ~0.25 s WDA overhead)
func noteBurstTime(_ sec: Double, presses: Int, withSprint: Bool = false) {
    guard presses > 0 else { return }
    totalPresses += presses; lastBurstSec = sec
    // the call's own length is what matters (it sets the takeoff rhythm): scale toward the target,
    // at most x1.5 / x0.67 per burst so one odd call can't swing it
    let f = min(1.5, max(0.67, burstTargetSec / max(sec, 0.05)))
    burstN = max(1, min(80, Int((Double(burstN) * f).rounded())))
    // WDA's two modes (filmed 2026-11-22): fast, a press in a gesture plays on time (one tap 0.34 s);
    // slow, each press costs ~0.25-0.4 s up front and the presses then arrive bunched, so the game
    // sees ONE tap per gesture (one tap 0.57 s). Tell them apart by the call's length.
    // (fast: ~0.34 s + the presses' own span; slow adds ~0.3 s per press: cut halfway)
    // a burst that starts on the sprint button takes ~1.7 s even on a fast link (the next plain press
    // measures 0.34 s): it says nothing about the link
    if withSprint { return }
    let span = Double(presses - 1) * burstGapSec
    let slow = presses == 1 ? sec > 0.46 : sec > 0.39 + span + 0.1 * Double(presses)   // (4 presses: ~1.43 s calls are slow mode on film: one jump + one volley per 1.45 s, stream down to ~16 fps)
    if slow != burstSlow {
        burstSlow = slow; burstSlowSince = Date()
        log(String(format: "touch link: %@ (%d presses took %.2f s)", slow ? "SLOW: one press per call" : "fast: full bursts", presses, sec))
        if !slow, let r = lastWdaKick, Date().timeIntervalSince(r) < 120 { log(String(format: "touch link fast %.0f s after the WebDriverAgent restart", Date().timeIntervalSince(r))) }
    }
    // a slow spell: restart WebDriverAgent after 20 s (fast mode usually back 6-9 s later); retry every 45 s while it stays slow
    if burstSlow, Date().timeIntervalSince(burstSlowSince) > 20, Date().timeIntervalSince(lastWdaKick ?? .distantPast) > 45 {   // (a restart doesn't always take: try again soon)
        lastWdaKick = Date()
        log("touch link slow for 20 s: restarting WebDriverAgent")
        let p = Process(); p.executableURL = URL(fileURLWithPath: "\(ROOT)/isbctl"); p.arguments = ["wda", "restart"]
        try? p.run()
    }
}
var burstSlow = false
// Android: spam taps per second sent, over the last 10 s (for the status line and the log)
var androidTapTimes: [Date] = []
var androidTapRate = 0.0
var lastRateLog = Date()
func noteAndroidTap() {
    let now = Date()
    androidTapTimes.append(now)
    androidTapTimes.removeAll { now.timeIntervalSince($0) > 10 }
    androidTapRate = Double(androidTapTimes.count) / 10
    if now.timeIntervalSince(lastRateLog) > 60 { lastRateLog = now; log(String(format: "android: %.1f spam taps/s (last 10 s)", androidTapRate)) }
}
var burstJitterPx = 0          // spamJitterPx: move each press in a burst this far left/right (WDA points)
var burstGapSec = 0.2         // spamGapMs, for the slow/fast cut
var burstSlowSince = Date()
var lastWdaKick: Date? = nil
/// A burst of short taps. On the iPad one gesture carries them all (the iPad times the gaps, so a
/// burst costs one ~0.65 s round trip); on the Mac, one quick tap.
/// Android spam runs on a timer of its own, not once per captured frame: the capture's 15 frames/s
/// capped the spam at ~7 taps/s (17:35). The run loop only says "keep spamming" (spamUntil, renewed
/// every frame the brain wants spam) or stops it (anything else: a hold, a box, a menu).
var spamUntil = Date.distantPast
var spamPoint = (0.42, 0.30), spamHold = 40.0, spamGap = 75.0
var spamThreadStarted = false
func startSpamThread() {
    guard !spamThreadStarted else { return }
    spamThreadStarted = true
    Thread.detachNewThread {
        while true {
            if Date() < spamUntil {
                androidTouch.tap(spamPoint, holdMs: spamHold); noteAndroidTap()
                usleep(UInt32(max(5, spamGap - spamHold) * 1000))
            } else { usleep(5_000) }
        }
    }
}
func spamTaps(_ w: Win, _ cfg: Config, _ g: Geo, imgW: Int, sprintFirst: Bool = false) {
    if ANDROID != nil {
        // each tap must be down for one of the game's frames and up for the next (30 frames/s: a tap
        // every ~75 ms at most), so spamHoldMs/spamGapMs are sized to the emulator's frame rate
        spamPoint = playTapOverride ?? (cfg.tapX, cfg.tapY); spamHold = cfg.spamHoldMs; spamGap = max(cfg.spamGapMs, cfg.spamHoldMs + 30)
        startSpamThread()
        spamUntil = Date().addingTimeInterval(0.15)
        return
    }
    if IPAD && cfg.spamTaps > 1 {
        // presses in one gesture fire the bow in the air but never start a new jump, so a burst
        // lasts about one airtime and the next gesture's first press is the next takeoff
        burstTargetSec = cfg.spamBurstSec + 0.25
        burstGapSec = cfg.spamGapMs / 1000
        burstJitterPx = cfg.spamJitterPx
        // fast link: spamTaps presses spamGapMs apart, about one airtime (the first takes off, the
        // rest fire the bow in the air; presses after landing do nothing, the next gesture takes off);
        // slow link: one press per call, since a gesture's presses arrive bunched as one tap
        let n = burstSlow ? 1 : (cfg.spamBurstSec > 0 ? max(cfg.spamMinPresses, min(cfg.spamTaps, burstN)) : cfg.spamTaps)
        if abs(n - lastBurstN) * 4 > max(lastBurstN, 1) { log(String(format: "burst: %d presses (last call %.2f s)", n, lastBurstSec)); lastBurstN = n }
        let presses = (0..<n).map { (Double($0) * cfg.spamGapMs, cfg.spamHoldMs) }
        tap(w, cfg, g, imgW: imgW, sequence: presses, sequenceFirst: sprintFirst ? (cfg.sprintX, cfg.sprintY) : nil)
    } else if IPAD {
        // one press per call (the iPad merges several presses in one gesture into one touch);
        // the next goes as soon as this call returns
        tap(w, cfg, g, imgW: imgW, sequence: [(0, cfg.spamHoldMs)])
    } else {
        tap(w, cfg, g, imgW: imgW, holdMs: cfg.spamHoldMs)
    }
}

func run() {
    var cfg = Config(path: CONFIG)
    questHoldWords = cfg.questHold; questHoldActive = !cfg.questHold.isEmpty
    var cfgTime = (try? FileManager.default.attributesOfItem(atPath: CONFIG)[.modificationDate] as? Date) ?? nil
    keepAwakeWhileRunning()
    let bonusPlayer = BonusPlayer(cfg)
    var mapReplay: MapReplay? = nil
    let timeline = StageTimeline(path: "\(ROOT)/maps/bonus.timeline.json")
    // One timeline per kind of Bonus Stage: maps/ holds the user's run with pink orbs (12-03), maps/plain/ the one
    // without (11-24). Both follow a stage's first section until pickStage tells which it is.
    let stageTimelines: [(name: String, tl: StageTimeline)] = [("pink orbs", timeline), ("no pink orbs", StageTimeline(path: "\(ROOT)/maps/plain/bonus.timeline.json"))].compactMap { e in e.1.map { (e.0, $0) } }
    var stagePick: Int? = nil
    var popupSince: Date? = nil, popupYours = false, userPanelAt = Date.distantPast
    var rewardSig: [UInt8] = [], rewardMovedAt = Date.distantPast, rewardCaveAt = Date.distantPast, rewardRestUntil = Date.distantPast, rewardHops = 0, rewardLastAt = Date.distantPast
    var rewardBoxSeen = Date.distantPast, rewardBoxSince = Date.distantPast, rewardJumpAt = Date.distantPast, rewardJumps = 0
    func resetStages() { stagePick = nil; for e in stageTimelines { e.tl.reset().forEach { log((stageTimelines.count > 1 ? "[\(e.name)] " : "") + $0) } } }
    // the old map player is only a fallback for sections without a track of the user's run: with tracks
    // for all of them it isn't built (its planning hung the bot at a stage start for 50 min at 212% CPU,
    // 06:56, after a stage film was merged into the map)
    let mapNeeded = timeline.map { $0.tracks.count < $0.sections.count } ?? true
    if ANDROID != nil && mapNeeded { DispatchQueue.global(qos: .utility).async { _ = MapReplay(prefix: "\(ROOT)/maps/bonus", cfg: cfg) } }   // plan ahead of the first stage
    var lastBonusWhy = "", bonusFrames = 0, lastTabTap = Date.distantPast, lastWatchSnap = Date.distantPast, lastSilverSnap = Date.distantPast, lastGiantBar = Date.distantPast, lastBlackLog = Date.distantPast, lastSilverFilm = Date.distantPast, counterSeenAt = Date.distantPast, inStage = false, runBackSince: Date? = nil, stageFilming = false, titleTapAt = Date.distantPast, popupTries = 0, bonusSliderAt = Date.distantPast, handoff = 0, handoffSeen = Date.distantPast, handoffSliderFrames = 0, handoffStageAt = Date.distantPast, handoffRan = false, handoffStart = Date.distantPast
    let brain = Brain(cfg)
    brain.loadDelays()
    activeBrain = brain
    // keep the learned scenery when the app or isbctl stops the bot
    signal(SIGINT) { _ in activeBrain?.pal.save(); exit(0) }
    signal(SIGTERM) { _ in activeBrain?.pal.save(); exit(0) }
    log("isb running (root \(ROOT))" + (IPAD ? " on the iPad via \(WDA!)" : "") + (ANDROID.map { " on Android \($0) via \(ADB)" } ?? ""))
    // Permissions (Mac only: the iPad needs neither): ask macOS once each, then wait quietly.
    if !IPAD && !CGPreflightScreenCaptureAccess() {
        log("NO SCREEN RECORDING PERMISSION: allow Idle Slayer Bot under System Settings → Privacy & Security → Screen Recording")
        _ = CGRequestScreenCaptureAccess()
    }
    if !TOUCH && !AXIsProcessTrusted() {
        log("NO ACCESSIBILITY PERMISSION: allow Idle Slayer Bot under System Settings → Privacy & Security → Accessibility")
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
    }
    while !IPAD && (!CGPreflightScreenCaptureAccess() || (!TOUCH && !AXIsProcessTrusted())) {
        try? String(format: "{\"pid\":%d,\"ts\":%.0f,\"state\":\"%@\",\"speed\":0}", getpid(), Date().timeIntervalSince1970,
                    CGPreflightScreenCaptureAccess() ? "no accessibility permission" : "no screen recording permission")
            .write(toFile: STATUSFILE, atomically: true, encoding: .utf8)
        sleep(3)
    }
    var state = ""
    var lastStatus = Date.distantPast
    var win: Win?
    var winAt = Date.distantPast
    let t0 = Date()
    func setState(_ s: String) { if s != state { state = s; log("state: \(s)") } }
    while true {
        if Date().timeIntervalSince(lastStatus) > 2 {
            writeStatus(state, brain); lastStatus = Date()
            let m = (try? FileManager.default.attributesOfItem(atPath: CONFIG)[.modificationDate] as? Date) ?? nil
            if m != cfgTime { cfgTime = m; cfg = Config(path: CONFIG); brain.cfg = cfg; log("config reloaded") }
        }
        playTapOverride = nil; userLeftPanel = false; userShop = false
        if FileManager.default.fileExists(atPath: PAUSEFILE) {
            setState("paused"); brain.pal.save(); lastShop = Date(); usleep(500_000); continue
        }
        if win == nil || Date().timeIntervalSince(winAt) > 1 { win = findWindow(); winAt = Date() }
        guard let w = win else {
            setState(IPAD ? "iPad not reachable (WebDriverAgent stopped?)" : ANDROID != nil ? "emulator not reachable (no adb device or no emulator window)" : "no iPhone Mirroring window")
            usleep(1_000_000); continue
        }
        if w.rect.width < w.rect.height { setState("window is portrait: rotate the game to landscape"); usleep(1_000_000); continue }
        guard let im = capture(w) else { setState("capture failed"); usleep(300_000); continue }
        // (the spam timer stops with each new frame until the brain asks for it again: popups, the shop,
        // a stage, the rooms all go round the brain and must never get spam taps. After the capture,
        // not before: before, it stood still through every wait for a frame)
        if ANDROID != nil { spamUntil = .distantPast }
        let leftBar = ANDROID != nil && leftPanelBar(im, findGeo(im))   // the top-left blue icon's panel, any tab
        // `touch SNAP` in the bot's folder: save the frame it is looking at to snap.png (a second
        // process capturing the same window can hang ScreenCaptureKit, so this is how to look)
        if FileManager.default.fileExists(atPath: "\(ROOT)/SNAP") { try? FileManager.default.removeItem(atPath: "\(ROOT)/SNAP"); savePNG(im, "\(ROOT)/snap.png") }
        let t = Date().timeIntervalSince(t0)
        // Frozen picture: the run always animates, so a picture that hasn't changed for a
        // second means the mirror or stream has stalled. Don't tap into it.
        let sig = frameSignature(im)
        if sig != lastSig { lastSig = sig; lastChange = Date() }
        if Date().timeIntervalSince(lastChange) > 1.0 {
            if frozenSince == nil { frozenSince = lastChange; log("PICTURE FROZEN since \(stamp(lastChange)); not tapping") }
            setState(IPAD ? "iPad picture frozen" : ANDROID != nil ? "emulator picture frozen" : "iPhone Mirroring frozen")
            usleep(200_000); continue
        } else if let f = frozenSince {
            log(String(format: "picture moving again after %.1f s frozen", Date().timeIntervalSince(f)))
            frozenSince = nil
        }
        if ANDROID != nil && !androidGameInFront() {
            setState("waiting: Idle Slayer isn't the front app on the emulator (\(androidFront ?? "checking"))")
            usleep(500_000); continue
        }
        let geo = findGeo(im)
        // A Bonus Stage only starts from a purple box, which the bot leaves alone. If one starts
        // anyway: swipe its start slider (the game waits on it) and hop through it.
        // Hand-off (bonusHandoff): the user plays the Bonus Stage so its run can be learned. At the start
        // screen (seen on 3 frames running): stop tapping, post a notification and record from there; the
        // user swipes the slider and plays. No Home: leaving the app at the start screen (12:26 12-03) lost
        // the stage's start for the recording. Hand-off ends once the normal run (its sprint button) has been
        // back 3 s, or 45 s after the stage's last sign (slider, orb counter, a popup) once a section ran.
        if ANDROID != nil && cfg.bonusHandoff {
            let slider = bonusStartSlider(im, geo)
            handoffSliderFrames = slider != nil ? handoffSliderFrames + 1 : 0
            switch handoff {
            case 0 where handoffSliderFrames < 3 && slider != nil:
                usleep(50_000); continue                              // not tapping while it's confirmed
            case 0 where slider != nil:
                log("Bonus Stage start screen: HANDING IT TO YOU (not tapping; swipe the slider and play it; recording now)")
                snapEvent(im, "bonus-slider")
                // the user may be away from the screen: a macOS notification with a sound (12-03)
                let n = Process(); n.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                n.arguments = ["-e", "display notification \"Bonus Stage ready: swipe to start in the emulator and play it. Recording now.\" with title \"Idle Slayer Bot\" sound name \"Glass\""]
                try? n.run()
                handoff = 1; handoffRan = false; handoffStart = Date(); handoffStageAt = Date(); continue
            case 1:
                userRecorder.start(); handoff = 2; handoffSeen = Date()
                log("Bonus Stage: you're playing; recording the screen and your touches to \(userRecorder.base)*")
                setState("Bonus Stage: you're playing (recording)"); continue
            case 2:
                if slider != nil || !sprintButtonVisible(im, geo, cfg) { handoffSeen = Date() }
                let counter = sectionCounter(im, geo)
                if counter { handoffRan = true }
                if slider != nil || counter || popupClose(im, geo, cfg) != nil { handoffStageAt = Date() }
                let gone = (handoffRan && Date().timeIntervalSince(handoffStageAt) > 45) || (!handoffRan && Date().timeIntervalSince(handoffStart) > 900)
                if Date().timeIntervalSince(handoffSeen) > 3 || gone {
                    userRecorder.stop(); handoff = 0
                    // one stage only (the user, 12-03): hand-off goes off again in isb.json
                    if let d = try? Data(contentsOf: URL(fileURLWithPath: CONFIG)), var j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] {
                        j["bonusHandoff"] = false
                        if let o = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) { try? o.write(to: URL(fileURLWithPath: CONFIG)) }
                    }
                    cfg.bonusHandoff = false
                    log("Bonus Stage: your run is over; recordings saved to \(userRecorder.base)*; hand-off is off again; the bot plays again")
                } else { setState("Bonus Stage: you're playing (recording)"); usleep(100_000); continue }
            default: break
            }
        }
        if TOUCH, let sw = bonusStartSlider(im, geo) {
            log("Bonus Stage start screen (a purple box got hit): swiping to start"); setState("Bonus Stage: starting")
            bonusSliderAt = Date(); inStage = true; runBackSince = nil; resetStages()
            snapEvent(im, "bonus-slider")
            // retries: release any console finger first, and vary the gesture (adb swipe 500 ms,
            // adb swipe 1000 ms, a console drag); count them so a stuck slider shows in the log
            if Date().timeIntervalSince(sliderLastAt) > 10 { sliderTries = 0 }
            sliderTries += 1; sliderLastAt = Date()
            if ANDROID != nil {
                _ = androidTouch.up()
                switch sliderTries % 3 {
                case 1: swipe(w, geo, imgW: im.w, from: sw.from, to: sw.to, ms: 500)
                case 2: swipe(w, geo, imgW: im.w, from: sw.from, to: (min(0.95, sw.to.0 + 0.03), sw.to.1), ms: 1000)
                default: androidTouch.drag([sw.from, sw.to], ms: 600, holdMs: 120)
                }
                if sliderTries % 10 == 0 { log("Bonus Stage start slider: \(sliderTries) swipes and still showing") }
            } else { swipe(w, geo, imgW: im.w, from: sw.from, to: sw.to, ms: 500) }
            usleep(2_000_000); continue
        }
        // (on Android also the sprint button gone: the stage hides it; a map's blue sky read as a stage, 13:40)
        // the stage is over (no stage frame for 12 s and the run's sprint button back): stop its film and learn from it
        if stageFilming && Date().timeIntervalSince(lastBonusT) > 12 && sprintButtonVisible(im, geo, cfg) {
            stageFilming = false
            if mapNeeded { stageRecorder.stopAndLearn(); log("Bonus Stage: over; its film goes into the map") } else { stageRecorder.stop(); log("Bonus Stage: over; its film is in shots/") }
        }
        // On Android the slider swipe commits it: from the swipe until the run's sprint button has been
        // back for 5 s (6 minutes at most), it's the stage, whatever a frame looks like. The look alone
        // (sky colours, sprint button gone) failed for whole stretches of a stage, and the bot fell back
        // to spam and shop rounds mid-stage (16:12, the user's call). The look still starts one for a
        // bot that joins mid-stage.
        let sprintSeen = sprintButtonVisible(im, geo, cfg)
        if ANDROID != nil && inStage {
            if sprintSeen { if runBackSince == nil { runBackSince = Date() } } else { runBackSince = nil }
            // (also when no section counter has shown for 45 s once a section has run. The sprint-button
            // test alone kept it in stage mode 6 minutes after a section timed out, 17:50-17:56. 20 s was
            // too short: section 2's rewards and countdown ran 33 s at 14:33 on 12-03, stage mode went
            // off at the rewards, and section 3 was played with section 1's presses as a new stage)
            if sectionCounter(im, geo) { counterSeenAt = Date() }
            let quiet = counterSeenAt > bonusSliderAt && Date().timeIntervalSince(counterSeenAt) > 45
            if (Date().timeIntervalSince(bonusSliderAt) > 20 && (runBackSince.map { Date().timeIntervalSince($0) > 5 } ?? false))
                || quiet || Date().timeIntervalSince(bonusSliderAt) > 240 { inStage = false; log("Bonus Stage: over (stage mode off)"); resetStages() }
        }
        // (nor with the shop's bag button or the top-left menu icons up, which no stage has: in Mystic Valley, pink sky, Rage hides the sprint button,
        // and the bot played a Bonus Stage's rewards for 10 s, boxes ignored, 14:51 12-07)
        // (a popup during a stage, e.g. "Second Wind" when a section's time runs out, goes to the popup
        // code below instead of being played through)
        let bonusNow = TOUCH && (inStage || (isBonusStage(im, geo, cfg) && (ANDROID == nil || (!sprintSeen && !bagVisible(im, geo, cfg) && !runIcons(im, geo) && !userPanelOpen)) && !leftBar)) && popupClose(im, geo, cfg) == nil
        bonusFrames = bonusNow ? bonusFrames + 1 : 0
        wantFps = bonusFrames >= 5 || Date().timeIntervalSince(lastBonusT) < 3 || Date().timeIntervalSince(bonusSliderAt) < 15 ? 30 : 15
        if bonusNow && ANDROID != nil && bonusFrames < 5 && Date().timeIntervalSince(lastBonusT) > 2 { usleep(10_000); continue }   // (a frame or two of pink sky without the sprint button isn't one)
        if bonusNow {
            if ANDROID != nil {
                // a new stage (or the first frame of one we didn't see start): film it, start fresh
                if Date().timeIntervalSince(lastBonusT) > 10 {
                    bonusPlayer.reset()
                    mapReplay = mapNeeded ? MapReplay(prefix: "\(ROOT)/maps/bonus", cfg: cfg) : nil
                    log(mapReplay == nil ? (mapNeeded ? "Bonus Stage: no map yet (maps/bonus.json)" : "Bonus Stage: playing it from the user's runs") : "Bonus Stage: playing from the map, \(mapReplay!.plan.count) presses planned")
                    // (film only a real one: its start slider was swiped just now; the Chest Hunt's intro also looks pink)
                    let real = Date().timeIntervalSince(bonusSliderAt) < 20
                    log("Bonus Stage: playing it" + (real ? " (filming to shots/)" : "")); if real && !stageFilming { stageRecorder.start(name: "bonus"); stageFilming = true }
                }
                noButtonFrames = 0; lastBonusT = Date()
                // the timeline first: a section with recorded presses plays them by the clock
                let rewards = inStage && counterSeenAt > bonusSliderAt && Date().timeIntervalSince(counterSeenAt) > 1
                var stageActive = false
                let picking = stagePick == nil && stageTimelines.count > 1
                for (k, e) in stageTimelines.enumerated() where stagePick == nil || stagePick == k {
                    let gg = geo, iw = im.w, tl = e.tl
                    for m in tl.step(im, geo, at: .now(), cfg: cfg, press: { h in if !picking { tap(w, cfg, gg, imgW: iw, holdMs: h) } }) { log((stageTimelines.count > 1 ? "[\(e.name)] " : "") + m) }
                    if tl.active {
                        if !stageActive && !rewards { setState("Bonus Stage: playing section \(tl.index) from the timeline") }; stageActive = true
                    }
                }
                if stagePick == nil {
                    let p = pickStage(stageTimelines.map(\.tl))
                    if p.done { stagePick = p.pick; log("Bonus Stage: \(p.pick.map { "it's the kind with " + stageTimelines[$0].name } ?? "like none of the user's runs") (\(p.why) off)") }
                }
                // (a section's timeline stays active until the next one starts: without its counter for 1 s it's the
                // rewards, where the bot stood idle through the goblins and the box, 10:01 12-07)
                if stageActive && !rewards { continue }
                // Between sections (a section has run, its orb counter gone 0.5 s: the "Section Completed"
                // rewards, coins and enemies streaming in, then the countdown) bow spam for the souls (the
                // user, 12-03: "during the rewards of bonus, id like to still bow spam (it gives more souls)")
                if rewards {
                    // the box among the rewards (the user, 12-07) parks over the slayer for ~3.5 s: let the last hop
                    // land (0.5 s), then a max jump, again while it's still there, 3 at most
                    let overhead = findBoxes(im, geo, x0: geo.px(0.02), y0: geo.py(0.15), y1: geo.py(0.56)).contains { b in
                        let c = Double(b.x0 + b.x1) / 2; return b.kind == .box && c > Double(geo.px(0.05)) && c < Double(geo.px(0.12)) }
                    let nowD = Date()
                    if overhead { if nowD.timeIntervalSince(rewardBoxSeen) > 1.5 { rewardBoxSince = nowD; rewardJumps = 0; rewardJumpAt = .distantPast; log("Bonus Stage: rewards: a box over the slayer"); snapEvent(im, "reward-box") }; rewardBoxSeen = nowD }
                    if nowD.timeIntervalSince(rewardBoxSeen) < 0.4 && rewardJumps < 3 {
                        setState("Bonus Stage: rewards, hitting the box")
                        if overhead && nowD.timeIntervalSince(rewardBoxSince) > 0.5 && nowD.timeIntervalSince(rewardJumpAt) > 1.3 {
                            rewardJumpAt = nowD; rewardJumps += 1
                            log("Bonus Stage: rewards: max jump \(rewardJumps) at the box"); tap(w, cfg, geo, imgW: im.w, holdMs: 300)
                        }
                        continue
                    }
                    // is it moving? (the scenery right of the slayer against the last time it changed)
                    let rs = trackSig(im, geo)
                    if nowD.timeIntervalSince(rewardLastAt) > 1 { rewardSig = []; rewardHops = 0; rewardRestUntil = .distantPast; rewardCaveAt = .distantPast }
                    rewardLastAt = nowD
                    let moved = rewardSig.isEmpty || Double(zip(rs, rewardSig).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(rs.count) > 2.5
                    if moved { rewardSig = rs; rewardMovedAt = nowD }
                    let still = nowD.timeIntervalSince(rewardMovedAt)
                    // still in section 2's tunnel (the orbs were done before its end): no bow spam, which hopped it
                    // into the hanging rock for good (12:20 12-07). It falls and runs on by itself; one jump where a
                    // step stops it.
                    if caveShare(im, geo) > 0.05 { rewardCaveAt = nowD }
                    if nowD.timeIntervalSince(rewardCaveAt) < 0.5 {
                        setState("Bonus Stage: rewards, running out of the tunnel first")
                        if still > 0.5 && nowD.timeIntervalSince(rewardJumpAt) > 1.2 {
                            let h = [100.0, 160, 80, 260][rewardHops % 4]; rewardHops += 1; rewardJumpAt = nowD
                            log(String(format: "Bonus Stage: rewards: stopped in the tunnel: a %.0f ms jump", h)); tap(w, cfg, geo, imgW: im.w, holdMs: h)
                        }
                        continue
                    }
                    // (stopped anywhere else: let it fall and run for a moment, then spam on)
                    if nowD < rewardRestUntil { continue }
                    if still > 1.5 {
                        log("Bonus Stage: rewards: not moving: no taps for 1.2 s"); rewardRestUntil = nowD.addingTimeInterval(1.2); rewardMovedAt = nowD.addingTimeInterval(1.2)
                        continue
                    }
                    setState("Bonus Stage: rewards, bow spam")
                    if lastBonusWhy != "rewards" { log("Bonus Stage: section over, rewards: bow spam until the next section"); lastBonusWhy = "rewards" }
                    if Date() >= tapBusyUntil { spamTaps(w, cfg, geo, imgW: im.w) }
                    continue
                }
                if let mr = mapReplay, let r = mr.step(im, t: Date().timeIntervalSince(t0)) {
                    let w0 = r.why.components(separatedBy: " at").first ?? r.why
                    if r.hold != nil || w0 != lastBonusWhy { log(r.why); lastBonusWhy = w0 }
                    setState("Bonus Stage: playing it from the map")
                    if let h = r.hold { let gg = geo, iw = im.w
                        if r.delay > 0.005 { DispatchQueue.global().asyncAfter(deadline: .now() + r.delay) { tap(w, cfg, gg, imgW: iw, holdMs: h) } }
                        else { tap(w, cfg, geo, imgW: im.w, holdMs: h) } }
                    continue
                } else if mapReplay != nil { log("Bonus Stage: past the map's end, the reactive player takes over"); mapReplay = nil }
                let d = bonusPlayer.step(im, geo, t: Date().timeIntervalSince(t0))
                let w0 = d.why.components(separatedBy: " (").first ?? d.why
                if d.hold != nil || w0 != lastBonusWhy { log(d.why); lastBonusWhy = w0 }
                setState("Bonus Stage: playing it")
                if let h = d.hold { tap(w, cfg, geo, imgW: im.w, holdMs: h) }
                continue
            }
            noButtonFrames = 0; lastBonusT = Date()
            setState("Bonus Stage: hopping through it")
            if Date() >= tapBusyUntil { spamTaps(w, cfg, geo, imgW: im.w) }
            continue
        }
        // the Ascension panel (any tab: one has the Ascend button): never tap anything else while it's up.
        // Closed with its X only when the bot left it open; the user's stays (the user, 12-07).
        if ANDROID != nil && (ascensionPanelOpen(im) || leftBar) {
            if ascensionSince == nil { ascensionSince = Date() }
            let mine = Date().timeIntervalSince(minionPanelOpenedAt) < 120
            if mine {
                log("Ascension panel open (left by a minions round): closing it with its X"); snapEvent(im, "ascension-panel-open")
                press(w, geo, imgW: im.w, MINION_CLOSE); ascensionSince = nil; usleep(900_000); continue
            }
            userLeftPanel = true          // the user's: play on beside it (below)
        } else { ascensionSince = nil; minionPanelOpenedAt = .distantPast }   // (seen closed: the next one open is the user's)
        // the shop open outside a shop round. Never tap anywhere else while it's open: its "more" tab
        // has paid buttons and outside links. The bot's (it showed up within 3 s of a bot touch on the
        // bag button or the shop's bar: a stray tap, or a round cut short) is closed; the user's is
        // left open, like the top-left menu (the user asked, 12-01: it was closed at once, even on
        // unpausing with it open)
        if TOUCH, let c = shopPanelClose(im, geo) {
            if shopOpenMine == nil {
                shopOpenMine = Date().timeIntervalSince(lastShopAreaTouch) < 3
                log(shopOpenMine! ? "shop panel open after a bot tap: closing it" : "shop panel open (yours): leaving it open")
                if shopOpenMine! { snapEvent(im, "shop-open-stray") }
            }
            if shopOpenMine! { press(w, geo, imgW: im.w, c); usleep(800_000); continue }
            userShop = true; userShopSeenAt = Date()
        } else if shopOpenMine == false && Date().timeIntervalSince(userShopSeenAt) < 3 {
            // the user's shop held open through frames that miss it: its tab icons pulse when something is
            // affordable and the brown-bar test missed every other frame, so the bot played full-screen
            // (spam taps over the open shop, on Max) twice a second (15:19-15:21, 12-06). Gone 3 s: closed.
            userShop = true
        } else { shopOpenMine = nil }
        // the user's menu or shop open: play on, every tap in the game strip left free beside them (none
        // when there's no room); no popup closing, top-bonus taps or shop/minion/quest rounds meanwhile
        if TOUCH && !userLeftPanel && panelOpen(im, geo, cfg) { userLeftPanel = true }
        if userLeftPanel || userShop {
            userPanelAt = Date()
            let what = userLeftPanel && userShop ? "a menu and the shop" : userShop ? "the shop" : "a menu"
            guard let p = freePlayTap(im, geo, cfg, left: userLeftPanel, right: userShop), popupClose(im, geo, cfg) == nil else {
                setState("\(what) open (yours): no room to tap, waiting"); usleep(500_000); continue
            }
            playTapOverride = p
            if what != lastUserPanel { log(String(format: "%@ open (yours): playing on, tapping at (%.2f, %.2f)", what, p.0, p.1)) }
            lastUserPanel = what
        } else if !lastUserPanel.isEmpty { log("\(lastUserPanel) closed"); lastUserPanel = "" }
        // the title screen (after the emulator starts the game): its orange sky. Only "Press Start" is
        // tapped there, in the middle, never the rooms' walking taps (they hit it at 13:30)
        if TOUCH && titleScreen(im, geo) {
            setState("title screen: pressing Start")
            if Date().timeIntervalSince(titleTapAt) > 4 { log("title screen: pressing Start"); titleTapAt = Date(); tap(w, cfg, geo, imgW: im.w, holdMs: 60, at: (0.5, 0.52)); tapQueue.sync {} }
            usleep(300_000); continue
        }
        // the rooms: walk through them, door by door
        // (only after the button has been gone ~half a second: a flicker mid-run mustn't start walking)
        // (a black picture is the emulator window, not the game: shrunk small it captures black, and the bot
        // walked "rooms" on it for minutes, 10:28)
        // (a popup dims the game behind it, nearly black: the "Charon" card read as a black window and sat
        // unclosed for 2 minutes, 17:20; a popup with a Close button is the game, closed below)
        if ANDROID != nil && mostlyBlack(im) && popupClose(im, geo, cfg) == nil {
            setState("the emulator window shows black: make it bigger or bring it on screen")
            if Date().timeIntervalSince(lastBlackLog) > 60 { lastBlackLog = Date(); log("capture is black: the emulator window may be too small or hidden"); snapEvent(im, "black") }
            usleep(500_000); continue
        }
        let noButton = TOUCH && !leftBar && !userPanelOpen && !sprintButtonVisible(im, geo, cfg) && !(ANDROID != nil && bagVisible(im, geo, cfg)) && !panelOpen(im, geo, cfg) && popupClose(im, geo, cfg) == nil && !chestBoard(im, geo)
        noButtonFrames = noButton && !inStage && Date().timeIntervalSince(lastBonusT) > 30 ? noButtonFrames + 1 : 0
        if noButtonFrames >= 15 {
            setState("in the rooms: walking to the next door"); snapEvent(im, "rooms")
            if let b = exclaimBubble(im, geo) {
                log(String(format: "rooms: door (!) at %.2f, going through", b.0))
                tap(w, cfg, geo, imgW: im.w, holdMs: 80, at: b); tapQueue.sync {}
                roomWalls = 0; roomDir = 1                 // a new room: stride right again
                usleep(1_500_000); continue
            }
            // long strides until the first wall; after that short steps with a pause, since the
            // bubble only shows once the slayer stands still at a door
            let stride = roomWalls == 0 ? 500.0 : 150.0
            tap(w, cfg, geo, imgW: im.w, holdMs: stride, at: (roomDir > 0 ? 0.85 : 0.15, 0.5)); tapQueue.sync {}
            usleep(roomWalls == 0 ? 100_000 : 450_000)
            if let after = capture(w), bandDiff(im, after, geo) < 3 {
                roomDir = -roomDir; roomWalls += 1
                log("rooms: wall, turning \(roomDir > 0 ? "right" : "left") (short steps now)")
            }
            continue
        }
        // the Chest Hunt (a key was grabbed): open chests one by one until a Mimic ends it
        if TOUCH && chestBoard(im, geo) && popupClose(im, geo, cfg) == nil {
            if Date().timeIntervalSince(chestLastSeen) > 5 {
                chestIdx = 0; chestPending = nil; chestRetaps = 0; chestFound = []; chestSaverCell = nil; chestStable = false; chestRead = []; chestReadSince = Date()
                log("Chest Hunt: opening chests")
                // (the first 12 s on film: since the user's purchase the board first shows "Locating
                // Saver..." and then marks a chest, 17:41; shots/chest-<time>.mp4, to learn the marking)
                if ANDROID != nil {
                    let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
                    let out = "\(ROOT)/shots/chest-\(f.string(from: Date())).mp4", a = "'\(ADB)' -s \(ANDROID!)"
                    let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
                    p.arguments = ["-c", "\(a) shell screenrecord --time-limit 12 /sdcard/isb-chest.mp4; sleep 1; \(a) pull /sdcard/isb-chest.mp4 '\(out)'; \(a) shell rm -f /sdcard/isb-chest.mp4"]
                    p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run()
                }
            }
            chestLastSeen = Date()
            setState("Chest Hunt: opening chests")
            // The board slides in: read too early it gave 21 chests, or 36 with ghost copies and every one
            // too low (11:07). Tap only once two readings in a row agree (same count, same top-left chest),
            // or after 3 s with the last reading (the iPad's fixed cells if none).
            if !chestStable {
                let f = findChests(im, geo)
                let same = !f.isEmpty && f.count == chestRead.count && abs(f[0].0 - chestRead[0].0) < 0.004 && abs(f[0].1 - chestRead[0].1) < 0.004
                chestRead = f
                if same || Date().timeIntervalSince(chestReadSince) > 3 {
                    chestStable = true; chestFound = f; chestNextTap = Date(); chestSaverDone = false; chestStableAt = Date()
                    log("Chest Hunt: \(f.isEmpty ? "board not read, the iPad's cells" : "\(f.count) chests on the board")")
                    snapEvent(im, "chest-hunt")
                }
                usleep(100_000); continue
            }
            // the Saver: wait for its yellow bracket (up to 6 s), then open two other chests first and the
            // Saver third (the user, 12-07: two safe clicks before it now; chestsBeforeSaver), then the rest as usual
            if !chestSaverDone && !chestFound.isEmpty {
                // (the board can still be settling when first read: 11:35 read every row ~25 px low, missed the
                // Saver's bracket, and the opened-chest check looked beside the chests. Read it again meanwhile.)
                let again = findChests(im, geo)
                if again.count == chestFound.count, abs(again[0].1 - chestFound[0].1) > 0.008 || abs(again[0].0 - chestFound[0].0) > 0.008 {
                    log(String(format: "Chest Hunt: the board moved (top-left chest now at %.3f, %.3f): reading it again", again[0].0, again[0].1))
                    chestFound = again
                }
                if let si = saverChest(im, geo, chestFound) {
                    let saver = chestFound[si], rest = chestFound.enumerated().filter { $0.offset != si }.map { $0.element }
                    let first = max(0, min(cfg.chestsBeforeSaver, rest.count))
                    chestFound = Array(rest.prefix(first)) + [saver] + Array(rest.dropFirst(first))
                    chestSaverDone = true; chestIdx = 0; chestNoSaverRun = 0; chestSaverCell = saver
                    log(String(format: "Chest Hunt: the Saver is the chest at (%.2f, %.2f): %d other chests first, then it", saver.0, saver.1, first))
                    snapEvent(im, "chest-saver")
                } else if Date().timeIntervalSince(chestStableAt) > (chestNoSaverRun > 0 ? 1.5 : 5) {
                    chestSaverDone = true; chestNoSaverRun += 1; log("Chest Hunt: no Saver marked, opening as usual")
                } else { usleep(100_000); continue }
            }
            // one chest at a time: move on only once the tapped chest has stayed changed for five frames
            // (opened, or its prize showing); tap it again if nothing happened within 1.5 s
            if var p = chestPending {
                let ch = chestChange(p.before, im, geo, p.cell); chestMaxChange = max(chestMaxChange, ch)
                // (the Saver's bracket keeps its orange reading near the cutoff, 0.21-0.23, so it counts as
                // opened only by a real change)
                let isSaver = chestSaverCell.map { $0 == p.cell } ?? false
                if ch > 30 || (!chestFound.isEmpty && !isSaver && chestClosedShare(im, geo, p.cell) < 0.2) { p.changed += 1 } else { p.changed = 0 }
                chestPending = p
                // (changed for ~0.8 s, not 2 frames: the last prize flies off across the chest beside it, which read as
                // opened while its tap, sent mid-flight, was ignored: every other chest stayed shut and the Saver
                // opened before the second safe click, 09:59 12-07)
                if p.changed >= 5 {
                    chestPending = nil; chestRetaps = 0; chestIdx += 1; chestNextTap = Date().addingTimeInterval(0.4)
                } else if Date().timeIntervalSince(p.at) > 3 && p.changed == 0 {
                    // (compared with the frame before the first tap: a chest that opens slowly must not
                    // become its own "before" and get tapped forever, 21:09)
                    if chestRetaps >= 2 {
                        log("Chest Hunt: the chest at \(String(format: "(%.2f, %.2f)", p.cell.0, p.cell.1)) still looks shut, moving on" + String(format: " (most change %.0f)", chestMaxChange))
                        snapEvent(p.before, "chest-shut-before"); snapEvent(im, "chest-shut-after")
                        chestPending = nil; chestRetaps = 0; chestIdx += 1; chestNextTap = Date()
                    } else {
                        log("Chest Hunt: the chest at \(String(format: "(%.2f, %.2f)", p.cell.0, p.cell.1)) didn't open, tapping it again" + String(format: " (most change %.0f)", chestMaxChange))
                        chestRetaps += 1
                        tap(w, cfg, geo, imgW: im.w, holdMs: 40, at: p.cell); chestPending!.at = Date()
                    }
                }
            }
            if chestPending == nil && Date() > chestNextTap {
                let cells = chestFound.isEmpty ? chestCells : chestFound
                // (skip chests already open, never the Saver: with its bracket it reads 0.21-0.23, just over
                // the cutoff, and once a chest opened it dipped under and was skipped every hunt, the second
                // tap going to the chest beside the first; the user, 12-01: "not getting the saver chest")
                var skips = 0
                func isSaver(_ c: (Double, Double)) -> Bool { chestSaverCell.map { $0 == c } ?? false }
                while !chestFound.isEmpty && skips < cells.count && !isSaver(cells[chestIdx % cells.count]) && chestClosedShare(im, geo, cells[chestIdx % cells.count]) < 0.2 { chestIdx += 1; skips += 1 }
                let c = cells[chestIdx % cells.count]
                tap(w, cfg, geo, imgW: im.w, holdMs: 40, at: c)
                chestPending = (c, im, Date(), 0); chestRetaps = 0; chestMaxChange = 0; chestNextTap = Date().addingTimeInterval(0.9)
            }
            usleep(100_000); continue
        }
        if !userPanelOpen, let c = popupClose(im, geo, cfg) {
            // a popup out of the user's own menu ("Prestige ...: are you sure?") is the user's: hands off (2 minutes at
            // most); any other has to hold still 0.6 s first (a menu sliding in looked like one for a frame, 10:15 12-07)
            if popupSince == nil { popupSince = Date(); popupYours = Date().timeIntervalSince(userPanelAt) < 3 }
            if popupYours && Date().timeIntervalSince(popupSince!) < 120 { setState("a popup in your menu: waiting"); usleep(200_000); continue }
            if Date().timeIntervalSince(popupSince!) < 0.6 { usleep(60_000); continue }
            log("popup over the game: closing it"); snapEvent(im, "popup"); setState("closing a popup")
            popupTries += 1
            if ANDROID != nil {
                // (through adb: the console's touches were ignored here once for 107 s, 13:36)
                androidMenuTap(c)
                if popupTries > 3 { log("popup still there after \(popupTries - 1) taps") }
            } else { tap(w, cfg, geo, imgW: im.w, holdMs: 60, at: c); tapQueue.sync {} }
            usleep(800_000); continue
        }
        popupTries = 0; popupSince = nil; popupYours = false
        // (a frame of normal play every 45 s, to spot the new bonuses that show up at the top of the
        // screen since the user's no-ads purchase, 17:40; shots/events/*-watch.png)
        if ANDROID != nil && Date().timeIntervalSince(lastWatchSnap) > 45 { snapEvent(im, "watch"); lastWatchSnap = Date() }
        // (silver boxes are found with the other boxes now, by their outline: findBoxes)
        // the top bonus tab: one tap claims it
        if ANDROID != nil && !userPanelOpen && topBonusTab(im, geo) && Date().timeIntervalSince(lastTabTap) > 5 {
            log("top bonus: claiming it"); snapEvent(im, "top-bonus"); lastTabTap = Date()
        // (the tab gives Silver Random Boxes, which spawn over the next minutes and the orange finder
        // doesn't see: 3 minutes on film to learn their look, shots/silver-<time>.mp4; the user, 11-25)
        if Date().timeIntervalSince(lastSilverFilm) > 600 {
            lastSilverFilm = Date()
            let f = DateFormatter(); f.dateFormat = "MMdd-HHmmss"
            let out = "\(ROOT)/shots/silver-\(f.string(from: Date())).mp4", a = "'\(ADB)' -s \(ANDROID!)"
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", "\(a) shell screenrecord --size 860x410 --bit-rate 2000000 --time-limit 180 /sdcard/isb-silver.mp4; sleep 1; \(a) pull /sdcard/isb-silver.mp4 '\(out)'; \(a) shell rm -f /sdcard/isb-silver.mp4"]
            p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice; try? p.run()
            log("top bonus: filming the next 3 minutes for silver boxes (\((out as NSString).lastPathComponent))")
        }
            androidMenuTap((0.5, 0.018)); continue
        }
        if !TOUCH && panelOpen(im, geo, cfg) { setState("a menu is open: not tapping"); usleep(500_000); continue }
        if ANDROID != nil, portalStep(im, canStart: !userPanelOpen && !leftBar && !inStage && sprintSeen && Date().timeIntervalSince(lastBonusT) > 15 && Date() >= tapBusyUntil && !chestBoard(im, geo), log: log) {
            setState("portal"); continue
        }
        let front = mirroringInFront()
        brain.useLink(ipad: IPAD, front: front)
        let d = brain.step(im, t: t, tapFree: Date() >= tapBusyUntil)
        if ANDROID != nil && !d.spam { spamUntil = .distantPast }   // (a hold, a jump, a box: the spam stops now)
        if !front && !cfg.borrowFocus { setState("waiting: click the iPhone Mirroring window to hand it to the bot"); continue }
        setState(userPanelOpen ? "playing beside \(lastUserPanel) (yours)" : front ? "playing" : "playing (borrowing focus per tap)")
        if !d.why.isEmpty && d.why != lastWhy { log(d.why) }
        lastWhy = d.why
        // the store, when due: instead of this frame's taps (spam mode taps on nearly every free
        // frame, so "between taps" never came), never with a purple box about or mid-jump
        // a normal run: the sprint button, or (Android) the shop's bag button: after an ascension Sprint is unbought and
        // the button is gone, and the shop rounds that rebuild waited for it (10:37-10:45, 12-05)
        let inRun = sprintButtonVisible(im, geo, cfg) || (ANDROID != nil && bagVisible(im, geo, cfg))
        // (nor with a box in sight or one jumped at in the last 2 s: its menus cover the slayer for 6-10 s, the user 12-07)
        if ANDROID != nil, !userPanelOpen, findBoxes(im, geo, x0: geo.px(0.05), y0: geo.py(0.06), y1: geo.py(cfg.floorY - 0.09)).contains(where: { $0.kind == .box }) { lastBoxInSight = Date() }
        let freeForRound = (d.spam || !d.jump) && !d.sprint && !d.purple && Date() >= tapBusyUntil && (ANDROID == nil || Date().timeIntervalSince(lastBoxInSight) > 2)
        if freeForRound, !userPanelOpen, !TOUCH || inRun, let r = shopRound(w, cfg) { log(r); continue }
        // Rage: the button when charged, in a normal run with no menu up; for now only for a souls multiplier or a mega horde
        if ANDROID != nil && cfg.rageMode && !userPanelOpen && Date().timeIntervalSince(lastRageTap) > 20 && rageReady(im, geo) && inRun && !panelOpen(im, geo, cfg) && !ascensionPanelOpen(im) {
            if cfg.rageOnlyOnBonus { rageWatch.look(im) }
            if let why = cfg.rageOnlyOnBonus ? rageWatch.why(cfg) : "it was charged" {
                lastRageTap = Date(); press(w, geo, imgW: im.w, RAGE_BUTTON); log("rage: pressed the Rage button (\(why))"); snapEvent(im, "rage")
            }
        }
        if freeForRound, !userPanelOpen, inRun, let r = ascendRound(w, cfg) { log(r); continue }
        if freeForRound, !userPanelOpen, inRun, let r = minionRound(w, cfg) { log(r); continue }
        if freeForRound, !userPanelOpen, inRun, let r = questRound(w, cfg) { log(r); continue }   // (only in a normal run: not in a Bonus Stage or the rooms)
        if d.sprint && !userLeftPanel { tap(w, cfg, d.geo, imgW: im.w, holdMs: 40, at: (cfg.sprintX, cfg.sprintY)) }
        if let h = d.holdMs { tap(w, cfg, d.geo, imgW: im.w, holdMs: h) }
        else if d.spam { spamTaps(w, cfg, d.geo, imgW: im.w, sprintFirst: cfg.spamOnly && cfg.sprint && IPAD && cfg.spamTaps > 1 && sprintNext); sprintNext = false }
    }
}
var lastWhy = "", lastBoxInSight = Date.distantPast

// Portals (Android): the purple square under the soul count (top right) is the portal button; once its
// cooldown is over it shows a swirl and no timer. A tap spawns a vortex on the track (~0.4 s later, at the
// right edge) with its destination map written above it; running into it moves to that map, jumping over
// it keeps the current one. The destination is random, so `portal.json` in the bot's folder says which are
// worth it: {"auto": true, "good": ["Frozen Fields", ...], "unknown": "skip"}. Filmed 12-02 02:00: the vortex
// comes in at ~800 px/s (0.465 of the width per second), ~110 px wide and ~0.29 of the height tall; the
// full jump keeps the feet above that for ~0.42 s, centred ~0.58 s after the press.
/// portal.json: {auto, good: [maps to run into], bad: [maps to jump], unknown: "take"/"skip" (label
/// unreadable), other: "take"/"skip" (a readable name on neither list: a map not seen before)}
struct PortalCfg { var auto = false; var good: [String] = []; var bad: [String] = []; var unknownTake = false; var otherTake = false }
func portalCfg() -> PortalCfg {
    var c = PortalCfg()
    guard let d = FileManager.default.contents(atPath: "\(ROOT)/portal.json"),
          let j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return c }
    c.auto = j["auto"] as? Bool ?? false; c.good = j["good"] as? [String] ?? []; c.unknownTake = (j["unknown"] as? String) == "take"
    c.bad = j["bad"] as? [String] ?? []; c.otherTake = (j["other"] as? String) == "take"
    return c
}
/// The portal button is charged: its square holds the purple swirl and no white timer digits.
func portalReadyShares(_ im: Img) -> (white: Double, purple: Double, dark: Double) {
    var white = 0, purple = 0, dark = 0, n = 0, nd = 0
    for y in stride(from: Int(Double(im.h) * 0.122), to: Int(Double(im.h) * 0.19), by: 2) {
        for x in stride(from: Int(Double(im.w) * 0.912), to: Int(Double(im.w) * 0.945), by: 2) {
            let (r, g, b) = im.rgb(x, y); n += 1
            if r > 200 && g > 200 && b > 200 { white += 1 }
            if b > 100 && r > 60 && g < 70 { purple += 1 }
            let fx = Double(x) / Double(im.w), fy = Double(y) / Double(im.h)
            if fx > 0.918 && fx < 0.94 && fy > 0.13 && fy < 0.18 { nd += 1; if r + g + b < 200 { dark += 1 } }
        }
    }
    guard n > 0, nd > 0 else { return (1, 0, 0) }
    return (Double(white) / Double(n), Double(purple) / Double(n), Double(dark) / Double(nd))
}
/// The portal button is charged: its purple frame and swirl, no white timer text, and its dark inside
/// (a Chest Hunt's opening banner hides the HUD and scatters magenta sparks over that corner on a light
/// sky: read as charged three times, 12-03 02:21/02:34/02:44, and "Chest Hunt!" read as the map)
func portalReady(_ im: Img) -> Bool {
    let s = portalReadyShares(im)
    return s.white < 0.01 && s.purple > 0.09 && s.dark > 0.3
}
/// A portal label: a map name, not a banner ("Chest Hunt!", "Bonus Stage", "Now entering ...").
func portalNameOK(_ t: String) -> Bool {
    let k = mapKey(t)
    return k.count >= 4 && !["entering", "chest", "hunt", "bonus", "stage"].contains { k.contains($0) }
}
/// The vortex on the track: its left and right edges (fractions of the width), from its teal columns
/// (red low, green ≈ blue; the Frozen Fields snow is bluer than green and redder, so it isn't read).
func portalVortex(_ im: Img) -> (Double, Double)? {
    let step = max(1, im.w / 430), y0 = Int(Double(im.h) * 0.463), y1 = Int(Double(im.h) * 0.707), ys = max(1, im.h / 205)
    var runs: [(Int, Int)] = [], start = -1, last = -100
    for x in stride(from: 0, to: im.w, by: step) {
        var n = 0
        for y in stride(from: y0, to: y1, by: ys) { let (r, g, b) = im.rgb(x, y); if r < 105 && g > 150 && abs(g - b) < 18 { n += 1 } }
        if n >= 4 {
            if x - last > step * 3 { if start >= 0 { runs.append((start, last)) }; start = x }
            last = x
        }
    }
    if start >= 0 { runs.append((start, last)) }
    guard let best = runs.max(by: { $0.1 - $0.0 < $1.1 - $1.0 }), Double(best.1 - best.0) / Double(im.w) >= 0.02 else { return nil }
    return (Double(best.0) / Double(im.w), Double(best.1) / Double(im.w))
}
func mapKey(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter }) }
var portalPhase = 0                       // 0 idle, 1 reading the label, 2 entering (no taps), 3 jumping over, 4 after the jump
var portalTapAt = Date.distantPast, portalLabel = "", portalReadTries = 0, portalLast: (x: Double, t: Date)? = nil, portalV = 0.465
var portalPhaseAt = Date.distantPast, portalLastTry = Date.distantPast, portalVortexGoneAt: Date? = nil

/// One frame of portal handling. True: the frame is the portal's (no other taps this frame).
func portalStep(_ im: Img, canStart: Bool, log: (String) -> Void) -> Bool {
    let now = Date()
    // where the vortex is: the map name above it (centred on it, ~0.03 right of its left edge; read on any
    // background), else its teal columns (missed on the Frozen Fields snow, 03:23)
    var v: (Double, Double)? = nil
    var bandText = ""
    if portalPhase > 0 {
        let boxes = readTextBoxes(im, x0: 0, x1: 1, y0: 0.24, y1: 0.47)
        bandText = boxes.map { $0.text }.joined(separator: " ")
        let names = boxes.filter { b in let k = mapKey(b.text); return portalNameOK(b.text) && Double(k.count) >= 0.7 * Double(b.text.filter { !$0.isWhitespace }.count) && b.right < 0.99 && b.right - b.left > 0.04 }
        if !bandText.lowercased().contains("entering"), let b = names.max(by: { $0.right - $0.left < $1.right - $1.left }) {
            let c = (b.left + b.right) / 2; v = (c - 0.03, c + 0.03)
            if portalPhase == 1 && mapKey(b.text).count > mapKey(portalLabel).count { portalLabel = b.text }
        }
    }
    if v == nil { v = portalVortex(im) }
    if let p = v, let l = portalLast, now.timeIntervalSince(l.t) > 0.03, now.timeIntervalSince(l.t) < 0.4 {
        let s = (l.x - p.0) / now.timeIntervalSince(l.t)
        if s > 0.3 && s < 0.7 { portalV = portalV * 0.5 + s * 0.5 }
    }
    if let p = v { portalLast = (p.0, now) }
    switch portalPhase {
    case 0:
        let c = portalCfg()
        guard c.auto, !questHoldActive, canStart, now.timeIntervalSince(portalLastTry) > 120, portalReady(im) else { return false }
        portalLastTry = now; portalTapAt = now; portalLabel = ""; portalReadTries = 0; portalLast = nil; portalV = 0.465; portalVortexGoneAt = nil
        snapEvent(im, "portal-ready")
        androidTouch.tap((0.9285, 0.156), holdMs: 40)
        log("portal: button charged, tapped it; reading where it goes (good: \(c.good.joined(separator: ", ")))")
        portalPhase = 1; portalPhaseAt = now
        return true
    case 1:
        let c = portalCfg()
        let age = now.timeIntervalSince(portalTapAt)
        if v == nil && age > 3.5 { log("portal: no vortex showed after the tap; back to play (band text: \(bandText))"); snapEvent(im, "portal-none"); portalPhase = 0; return false }
        let band = mapKey(bandText)
        if band.contains("chesthunt") || band.contains("bonusstage") { log("portal: a banner (\(bandText)), not a portal: back to play"); snapEvent(im, "portal-banner"); portalPhase = 0; return false }
        guard let p = v else { return true }
        var sure = ""
        if p.0 < 0.85 && portalReadTries < 3 {
            portalReadTries += 1
            let lines = readText(im, x0: max(0, p.0 - 0.2), x1: min(1, p.0 + 0.26), y0: 0.24, y1: 0.47)
            if let t = lines.map({ $0.text }).filter(portalNameOK).max(by: { $0.count < $1.count }) { sure = t; portalLabel = t }
        }
        let decided = !sure.isEmpty || portalReadTries >= 3 || p.0 < 0.55
        guard decided else { return true }
        let key = mapKey(portalLabel)
        func listed(_ l: [String]) -> Bool { !key.isEmpty && l.contains { g in let gk = mapKey(g); return key.contains(gk) || gk.contains(key) || editDistance(key, gk) <= 2 } }
        let good = listed(c.good), bad = listed(c.bad)
        let take = key.isEmpty ? c.unknownTake : good ? true : bad ? false : c.otherTake
        snapEvent(im, "portal-label")
        log("portal: it goes to \(portalLabel.isEmpty ? "(label unreadable)" : "\"\(portalLabel)\"") → " + (!key.isEmpty && !good && !bad ? "a map on neither list: " : "") + (take ? "TAKING it (no jumps until in)" : "SKIPPING it (jumping over)") + String(format: " [vortex at %.2f, %.2f/s]", p.0, portalV))
        portalPhase = take ? 2 : 3; portalPhaseAt = now
        return true
    case 2:
        if v == nil || bandText.lowercased().contains("entering") { if portalVortexGoneAt == nil { portalVortexGoneAt = now } } else { portalVortexGoneAt = nil }
        if let g = portalVortexGoneAt, now.timeIntervalSince(g) > 1.5 || now.timeIntervalSince(portalPhaseAt) > 7 {
            let txt = readText(im, x0: 0.3, x1: 1, y0: 0.2, y1: 0.55).map { $0.text }.joined(separator: " ")
            log("portal: entered \(portalLabel)" + (txt.lowercased().contains("entering") ? " (\"\(txt)\")" : "") + "; playing on")
            snapEvent(im, "portal-entered"); portalPhase = 0
            return false
        }
        if now.timeIntervalSince(portalPhaseAt) > 8 { log("portal: 8 s and still a vortex in view; playing on"); portalPhase = 0; return false }
        return true
    case 3:
        guard let p = v else {
            if now.timeIntervalSince(portalPhaseAt) > 3 { log("portal: lost the vortex before the jump; playing on"); portalPhase = 0; return false }
            return true
        }
        // press so the jump's high part (feet above the vortex, ~0.37-0.79 s after the press) is centred on the
        // vortex crossing the slayer (its left edge from ~0.14 to ~0.02 of the width); ~0.08 s for the frame's age
        let target = 0.081, lead = 0.58 + 0.08
        let dt = (p.0 - target) / portalV - lead
        if dt > 0.07 { return true }
        if dt > 0 { usleep(UInt32(dt * 1_000_000)) }
        androidTouch.tap((0.5, 0.45), holdMs: 220)
        log(String(format: "portal: jumped (vortex at %.3f, %.2f/s, %.2f s early)", p.0, portalV, max(0, dt)))
        portalPhase = 4; portalPhaseAt = Date()
        return true
    case 4:
        if now.timeIntervalSince(portalPhaseAt) < 2.2 { return true }
        let txt = readText(im, x0: 0.3, x1: 1, y0: 0.2, y1: 0.55).map { $0.text }.joined(separator: " ")
        if txt.lowercased().contains("entering") { log("portal: the jump MISSED: \"\(txt)\""); snapEvent(im, "portal-missed") }
        else { log("portal: cleared it; still on this map"); snapEvent(im, "portal-cleared") }
        portalPhase = 0
        return false
    default: portalPhase = 0; return false
    }
}
var sliderTries = 0, sliderLastAt = Date.distantPast

func replay(_ dir: String, _ outDir: String?) {
    DRY = true
    let cfg = Config(path: CONFIG)
    let brain = Brain(cfg)
    if ProcessInfo.processInfo.environment["ISB_KEEP_PALETTE"] == nil { brain.pal.reset() }   // start clean
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".png") || $0.hasSuffix(".jpg") }.sorted()
    if let o = outDir { try? FileManager.default.createDirectory(atPath: o, withIntermediateDirectories: true) }
    // frame times: names like j01234.png are milliseconds; otherwise assume 0.148 s apart.
    // The touch line is taken as WebDriverAgent would take it (a burst or jump ~0.65 s past its holds).
    var busyUntil = -1.0
    var counts: [String: Int] = [:]
    for (k, f) in files.enumerated() {
        guard let im = loadPNG("\(dir)/\(f)") else { continue }
        if panelOpen(im, findGeo(im), cfg) { print("\(f) menu open"); continue }
        let digits = f.filter(\.isNumber)
        let t = f.hasPrefix("j") ? (Double(digits) ?? 0) / 1000 : Double(k) * 0.148
        let d = brain.step(im, t: t, tapFree: !IPAD || t >= busyUntil)
        if d.spam { busyUntil = t + Double(max(1, cfg.spamTaps) - 1) * cfg.spamGapMs / 1000 + cfg.spamHoldMs / 1000 + 0.65 }
        if let h = d.holdMs { busyUntil = t + h / 1000 + 0.65 }
        if d.sprint { busyUntil = max(busyUntil, t + 0.7) }
        let what = d.spam ? "SPAM" : d.holdMs != nil ? "JUMP" : d.sprint ? "SPRINT" : d.purple ? "PURPLE" : "-"
        counts[what, default: 0] += 1
        let air = d.scan.air.map { "\($0.kind.rawValue)@\($0.x0)-\($0.x1),y\($0.y0)-\($0.y1)" }.joined(separator: " ")
        let gnd = d.scan.ground.map { "mob@\($0.x0)-\($0.x1)" }.joined(separator: " ")
        print("\(f) v=\(Int(brain.speed)) \(what) \(d.why) | air: \(air) | ground: \(gnd)")
        if let o = outDir { savePNG(annotate(im, d, cfg, speed: brain.speed), "\(o)/\(f)") }
    }
    print("frames: \(files.count); " + counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
}

// Jump once per hold length and record the slayer's feet height over time.
// Writes jumps.json: one curve per hold, used to pick how long to hold each tap.
let JUMPSFILE = "\(ROOT)/jumps.json"
/// The slayer is on the floor when its feet reading is within this share of the height of the floor.
/// (Android: the lowest warm pixel of the running slayer in its armour reads 32-41 px over the floor
/// of 820, so 4 % read most running frames as "in the air", and a charged sprint waited its whole
/// 1.5 s for a landing, holding every jump: 11-30. In-jump readings start at 53 px.)
let ONFLOOR = ANDROID != nil ? 0.062 : 0.04
func feetY(_ im: Img, _ g: Geo, _ cfg: Config) -> Int {
    // lowest warm (skin / hair / boots) pixel in the slayer's columns
    let x0 = g.px(cfg.playerX0), x1 = g.px(cfg.playerX1)
    for y in stride(from: g.py(cfg.floorY), to: g.py(0.02), by: -1) {
        var n = 0, coin = false
        for x in max(0, x0 - 12)..<(x1 + 12) {
            let (r, gg, b) = im.rgb(x, y)
            if isCoin(r, gg, b) { coin = true; break }     // coin edges are warm too: skip rows with a coin
            if x >= x0 && x < x1 && r - gg > 20 && r - b > 30 && r > 60 && r < 200 { n += 1 }
        }
        if !coin && n >= 3 { return y }
    }
    return -1
}
func calibrate(_ holds: [Double]) {
    var cfg = Config(path: CONFIG)
    if let st = ProcessInfo.processInfo.environment["ISB_SETTLE_MS"], let v = Double(st) { cfg.focusSettleMs = v }
    guard let w = findWindow() else { print(IPAD ? "iPad not reachable" : "no iPhone Mirroring window"); return }
    if !IPAD && ProcessInfo.processInfo.environment["ISB_SETTLE_MS"] == nil {   // else: test tapping from another app
        let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/open"); p.arguments = ["-a", "iPhone Mirroring"]
        try? p.run(); p.waitUntilExit(); usleep(500_000)
    }
    var curves: [[String: Any]] = []
    func coinsNearSlayer(_ im: Img, _ g: Geo) -> Bool {
        var y = g.py(cfg.floorY - 0.6)
        while y < g.py(cfg.floorY) {
            var x = g.px(cfg.playerX0 - 0.01)
            while x < g.px(cfg.playerX1 + 0.01) { let (r, gg, b) = im.rgb(x, y); if isCoin(r, gg, b) { return true }; x += 3 }
            y += 3
        }
        return false
    }
    for hold in holds {
      for attempt in 1...6 {
        var rows: [(Double, Double)] = []
        var t0: Date?
        var spoiled = false
        var lastFeet = 0
        let start = Date()
        while Date().timeIntervalSince(start) < 3.0 {
            guard let im = capture(w) else { continue }
            let g = findGeo(im)
            if t0 == nil {
                if panelOpen(im, g, cfg) { print("a menu is open: close it first"); return }
                // wait until the slayer is on the floor, with no coins about to pass, before tapping
                let f = feetY(im, g, cfg)
                lastFeet = f < 0 ? -1 : g.py(cfg.floorY) - f
                if f < 0 || g.py(cfg.floorY) - f > 12 || coinsNearSlayer(im, g) { continue }
                t0 = Date(); tap(w, cfg, g, imgW: im.w, holdMs: hold)
            }
            if coinsNearSlayer(im, g) { spoiled = true }
            let t = Date().timeIntervalSince(t0!)
            let f = feetY(im, g, cfg)
            rows.append((t, f < 0 ? -1 : max(0, Double(g.py(cfg.floorY) - f - 5) / Double(g.h))))
            if t > 0.4 && rows.last!.1 == 0 && rows.count > 3 { break }    // landed
        }
        if t0 == nil { print("hold \(Int(hold)) ms: the slayer never stood clear on the floor (feet \(lastFeet)), retrying (\(attempt))"); continue }
        if spoiled && false { print("hold \(Int(hold)) ms: coins crossed the slayer, retrying (\(attempt))"); usleep(400_000); continue }
        let pts = rows.filter { $0.1 >= 0 }
        let peak = pts.max { $0.1 < $1.1 } ?? (0, 0)
        let land = pts.first { $0.0 > peak.0 && $0.1 == 0 }?.0 ?? (pts.last?.0 ?? 0)
        print(String(format: "hold %4.0f ms: peak %.3f at %.2fs, lands %.2fs", hold, peak.1, peak.0, land))
        curves.append(["holdMs": hold, "points": pts.filter { $0.0 <= land + 0.01 }.map { [($0.0 * 1000).rounded() / 1000, ($0.1 * 1000).rounded() / 1000] }])
        usleep(600_000)
        break
      }
    }
    if let d = try? JSONSerialization.data(withJSONObject: ["curves": curves], options: [.prettyPrinted]) {
        try? d.write(to: URL(fileURLWithPath: JUMPSFILE)); print("saved \(JUMPSFILE)")
    }
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "run": run()
case "pause": FileManager.default.createFile(atPath: PAUSEFILE, contents: nil); print("paused")
case "resume": try? FileManager.default.removeItem(atPath: PAUSEFILE); print("resumed")
case "replay" where args.count > 2: replay(args[2], args.count > 3 ? args[3] : nil)
case "calibrate": calibrate(args.count > 2 ? args[2...].compactMap { Double($0) } : [30, 120, 250, 400, 600])
case "shop":   // isb shop [equipment|upgrade]  — run one store round now
    if let w = findWindow() {
        var c = Config(path: CONFIG)
        if args.count > 2 { c.buy = args[2] } else if c.buy == "off" { c.buy = "equipment" }
        print(shopRound(w, c, force: true) ?? "didn't run")
    }
case "quests":   // isb quests  — run one quests round now
    if let w = findWindow() { print(questRound(w, Config(path: CONFIG), force: true) ?? "didn't run") }
case "questread" where args.count > 2:   // isb questread <png…>  — the quests tab: showing? buttons
    for f in args[2...] {
        guard let im = loadPNG(f) else { print("\(f): unreadable"); continue }
        print("\((f as NSString).lastPathComponent): tab \(questsTabShowing(im)); buttons \(questButtons(im).map { "\($0.text)@\(String(format: "%.3f", $0.y))\(questClaimable($0, im) ? " CLAIM" : "")" })")
    }
case "ascendcheck":   // isb ascendcheck  — read the Ascension tab and snapshot the progress, never ascending (a dry run)
    if let w = findWindow() { var c = Config(path: CONFIG); c.ascendAtPercent = 0; print(ascendRound(w, c, force: true, dryRun: true) ?? "didn't run") }
case "runicons" where args.count > 2:   // isb runicons <png…>  — the run's top-left icons seen?
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im), s = runIconShares(im, g); print((f as NSString).lastPathComponent, runIcons(im, g) ? "RUN" : "-", String(format: "blue %.2f orange %.2f", s.blue, s.orange)) } }
case "bag" where args.count > 2:   // isb bag <png…>  — the shop's bag button seen? (a run, not the rooms)
    for f in args[2...] { if let im = loadPNG(f) { let c = Config(path: CONFIG), g = findGeo(im), sh = bagShares(im, g, c); print((f as NSString).lastPathComponent, bagVisible(im, g, c) ? "BAG" : "-", String(format: "grey %.2f tan %.2f", sh.grey, sh.tan)) } }
case "ragecues" where args.count > 2:   // isb ragecues <png…>  — the souls multiplier's seconds and the mega horde banner
    for f in args[2...] { if let im = loadPNG(f) { let c = rageCues(im); print((f as NSString).lastPathComponent, c.souls.map { "souls \($0)" } ?? "-", c.horde ? "MEGA HORDE" : "-", c.text) } }
case "rage" where args.count > 2:   // isb rage <png…>  — the Rage button's look and whether it reads as charged
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im), sh = rageShares(im, g); print((f as NSString).lastPathComponent, rageReady(im, g) ? "READY" : "-", String(format: "red %.2f fire %.2f", sh.red, sh.fire)) } }
case "ascendnow":   // isb ascendnow  — snapshot the progress and ascend NOW, whatever the CpS bonus (only when the user asks for it)
    if let w = findWindow() { var c = Config(path: CONFIG); c.ascendAtPercent = 0; print(ascendRound(w, c, force: true) ?? "didn't run") }
case "ascread" where args.count > 2:   // isb ascread <png…>  — the Ascension tab's reading and the confirm dialog's Yes on these
    for f in args[2...] { if let im = loadPNG(f) { let r = ascensionTabRead(im); print((f as NSString).lastPathComponent, "tab", r.showing, "cps", r.cps.map { String($0) } ?? "-", "yes", ascendConfirmYes(im).map { String(format: "(%.3f, %.3f)", $0.0, $0.1) } ?? "-", "titles", readTextBoxes(im, x0: 0.0, x1: 0.5, y0: 0.58, y1: 0.68, fast: false).map { String(format: "%@ %.3f-%.3f", $0.text, $0.left, $0.right) }.joined(separator: "; ")) } }
case "equiprows" where args.count > 2:   // isb equiprows <png…>  — the Equipment list's rows read on these
    for f in args[2...] { if let im = loadPNG(f) { let c = Config(path: CONFIG); print((f as NSString).lastPathComponent, equipmentRows(im, findGeo(im), c).map { "\($0.name) \($0.level) \($0.colour.rawValue) @\(String(format: "%.2f", $0.y))" }.joined(separator: " | ")) } }
case "minions":   // isb minions  — run one minions round now
    if let w = findWindow() { print(minionRound(w, Config(path: CONFIG), force: true) ?? "didn't run") }
case "ascpanel" where args.count > 2:   // isb ascpanel <png…>  — is the Ascension panel open (any tab)?
    for f in args[2...] { if let im = loadPNG(f) { let sh = ascensionPanelShares(im); print((f as NSString).lastPathComponent, ascensionPanelOpen(im) ? "OPEN" : "-", String(format: "red %.2f bar %.2f", sh.red, sh.bar)) } }
case "minionread" where args.count > 2:   // isb minionread <png…>  — the Minions tab: showing? buttons, timers
    for f in args[2...] {
        guard let im = loadPNG(f) else { print("\(f): unreadable"); continue }
        print("\(f): tab \(minionsTabShowing(im)); buttons \(minionButtons(im).map { "\($0.text)@\(String(format: "%.3f", $0.y))\(minionPressable($0.text) ? " PRESS" : "")" }); timers \(minionTimers(im).map { Int($0 / 60) }) min")
    }
case "bottomname" where args.count > 2:   // isb bottomname <png…>  — the equipment list's bottom row text
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, bottomEquipmentText(im)) } }
case "shopbutton" where args.count > 2:   // isb shopbutton <frames…>  — the bottom shop item's button on these
    let cfg = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im)
        print((f as NSString).lastPathComponent, bottomShopButton(im, g, cfg).map { String(format: "%@ button at y %.3f", $0.colour.rawValue, $0.y) } ?? "no button") } }
case "tap" where args.count > 3:   // isb tap <fx> <fy> [holdMs]  (fractions of the game screen)
    if let w = findWindow(), let im = capture(w) {
        if !IPAD {
            let pr = Process(); pr.executableURL = URL(fileURLWithPath: "/usr/bin/open"); pr.arguments = ["-a", "iPhone Mirroring"]
            try? pr.run(); pr.waitUntilExit(); usleep(300_000)
        }
        tap(w, Config(path: CONFIG), findGeo(im), imgW: im.w, holdMs: args.count > 4 ? Double(args[4]) : 60,
            at: (Double(args[2])!, Double(args[3])!))
        usleep(300_000); tapQueue.sync {}
    }
case "purplescan" where args.count > 2:   // isb purplescan <dirs…>  — frames where it would hold off for a purple box
    let cfg = Config(path: CONFIG)
    for dir in args[2...] {
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }.sorted()
        var n = 0
        for f in files {
            guard let im = loadPNG("\(dir)/\(f)") else { continue }
            let g = findGeo(im)
            if let x = purpleBoxNear(im, g, cfg, lookTo: cfg.lookX1) { n += 1; print("\(dir)/\(f) purple box at x \(x)") }
        }
        print("\(dir): \(n) of \(files.count) frames")
    }
case "roomcheck" where args.count > 2:   // isb roomcheck <frames…>  — rooms? bubble?
    let cfg = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im)
        print((f as NSString).lastPathComponent, sprintButtonVisible(im, g, cfg) ? "run" : "ROOMS", exclaimBubble(im, g).map { String(format: "bubble at %.2f,%.2f", $0.0, $0.1) } ?? "",
              bonusStartSlider(im, g).map { String(format: "BONUS START swipe %.2f,%.2f -> %.2f,%.2f", $0.from.0, $0.from.1, $0.to.0, $0.to.1) } ?? "", isBonusStage(im, g, cfg) ? "BONUS STAGE" : "") } }
case "shopread" where args.count > 2:   // isb shopread <frames…>  — the shop list's buttons, their text, buy or skip
    let cfg = Config(path: CONFIG)
    let skip = cfg.upgradeSkip.map { $0.lowercased().replacingOccurrences(of: " ", with: "") }
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im)
        let lines = readText(im, x0: 0.715, x1: 0.895, y0: cfg.shopListY0, y1: cfg.shopListY1)
        print((f as NSString).lastPathComponent, "\(lines.count) text lines")
        for bt in shopButtons(im, g, cfg) {
            let text = lines.filter { $0.y >= bt.top - 0.01 && $0.y <= bt.bottom + 0.01 }.map(\.text).joined(separator: " ")
            let sq = text.lowercased().replacingOccurrences(of: " ", with: "")
            let verdict = bt.colour != .green ? "-" : text.count < 6 ? "SKIP (unreadable)" : skip.contains(where: { sq.contains($0) }) ? "SKIP (skip list)" : "BUY"
            print(String(format: "  y %.3f %@  %@  | %@", bt.y, bt.colour.rawValue, verdict, text))
        } } }
case "saver" where args.count > 2:   // isb saver <png…>  — which chest the game marked as the Saver
    for f in args[2...] { if let im = loadPNG(f) {
        let g = findGeo(im)
        var cells = findChests(im, g)
        if cells.isEmpty { cells = (0..<12).map { (Double(246 + 112 * $0) / 1720, 313.0 / 820) } + (0..<12).map { (Double(246 + 112 * $0) / 1720, 425.0 / 820) } + (0..<6).map { (Double(582 + 112 * $0) / 1720, 537.0 / 820) } }
        if let i = saverChest(im, g, cells) { print(String(format: "%@: Saver at (%.3f, %.3f), chest %d of %d", (f as NSString).lastPathComponent, cells[i].0, cells[i].1, i + 1, cells.count)) }
        else { print("\((f as NSString).lastPathComponent): no Saver marked") }
    } }
case "chestchange" where args.count > 3:   // isb chestchange <before.png> <after.png…>  — each chest's change score
    if let a = loadPNG(args[2]) {
        let g = findGeo(a); var cells = findChests(a, g)
        if cells.isEmpty { cells = (0..<12).map { (Double(246 + 112 * $0) / 1720, 313.0 / 820) } + (0..<12).map { (Double(246 + 112 * $0) / 1720, 425.0 / 820) } + (0..<6).map { (Double(582 + 112 * $0) / 1720, 537.0 / 820) } }
        for f in args[3...] { if let b = loadPNG(f) {
            print((f as NSString).lastPathComponent, cells.map { String(format: "%.0f", chestChange(a, b, g, $0)) }.joined(separator: " "))
        } }
    }
case "readtext" where args.count > 2:   // isb readtext <png…>  — all text Vision reads on each frame (with its height)
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, readText(im, x0: 0, x1: 1, y0: 0, y1: 1).map { String(format: "%@@%.2f", $0.text, $0.y) }.joined(separator: " | ")) } }
case "questmode" where args.count > 2:   // isb questmode <png…>  — quest mode's read of quest-list pages, and its decision (portal.json not written)
    // reads separated by "--" run one after another (the decision compares each read with the one before)
    var all: [OpenQuest] = []
    for f in args[2...] + ["--"] {
        if f == "--" { print(questSteer(all, write: false)); all = []; continue }
        if let im = loadPNG(f) { let k = questKills(im)
            print((f as NSString).lastPathComponent, k.map { "\($0.monster) \($0.done.map(String.init) ?? "?")/\($0.target) \($0.maps)" }.joined(separator: " | "))
            for q in k { if let i = all.firstIndex(where: { $0.key == q.key }) { if all[i].done == nil { all[i].done = q.done } } else { all.append(q) } } } }
case "portalcheck" where args.count > 2:   // isb portalcheck <png…>  — portal button charged?, the vortex's edges, the label above it
    for f in args[2...] { if let im = loadPNG(f) { let v = portalVortex(im)
        let rs = portalReadyShares(im); print((f as NSString).lastPathComponent, "ready \(portalReady(im))", String(format: "white %.3f purple %.2f dark %.2f", rs.white, rs.purple, rs.dark), "vortex", v.map { String(format: "%.3f-%.3f", $0.0, $0.1) } ?? "-",
              "label", v.map { p in readText(im, x0: max(0, p.0 - 0.2), x1: 1, y0: 0.24, y1: 0.47).map { $0.text }.joined(separator: " | ") } ?? "",
              "fast", readTextBoxes(im, x0: 0, x1: 1, y0: 0.24, y1: 0.47).map { String(format: "%@ %.3f-%.3f", $0.text, $0.left, $0.right) }.joined(separator: " | ")) } }
case "panels" where args.count > 2:   // isb panels <png…>  — the panels' edges and where play taps would go
    let c = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im)
        let sh = shopPanelClose(im, g) != nil, asc = ascensionPanelOpen(im) || leftPanelBar(im, g), po = panelOpen(im, g, c)
        print((f as NSString).lastPathComponent, "shop \(sh) ascension \(asc) menu \(po) left-panel-right", leftPanelRight(im, g, below: min(0.66, rightPanelEdge(im, g, c) ?? 1)).map { String(format: "%.2f", $0) } ?? "-", "right-panel-edge", rightPanelEdge(im, g, c).map { String(format: "%.2f", $0) } ?? "-",
              "tap", freePlayTap(im, g, c, left: asc || po, right: sh).map { String(format: "(%.2f, %.2f)", $0.0, $0.1) } ?? "none") } }
case "chestclosed" where args.count > 2:   // isb chestclosed <board.png> [frames…]  — each chest's closed share (cells read on the first)
    if let a = loadPNG(args[2]) { let g = findGeo(a); let cells = findChests(a, g)
        for f in args[2...] { if let b = loadPNG(f) { print((f as NSString).lastPathComponent, cells.map { String(format: "%.2f", chestClosedShare(b, g, $0)) }.joined(separator: " ")) } } }
case "chests" where args.count > 2:   // isb chests <png>  — the chests found on a Chest Hunt board
    if let im = loadPNG(args[2]) { let c = findChests(im, findGeo(im)); print("\(c.count) chests:", c.map { String(format: "(%.3f,%.3f)", $0.0, $0.1) }.joined(separator: " ")) }
case "bonusmap" where args.count > 4:   // ffmpeg -i stage.mp4 -vf fps=30 -f rawvideo -pix_fmt rgba - | isb bonusmap <w> <h> <out prefix> [fps]
    // A Bonus Stage film as a level map: the scroll from frame to frame (ground-profile matching),
    // the ground's top per world column, the orbs, and a stitched picture (a quarter size).
    let W = Int(args[2])!, H = Int(args[3])!, outp = args[4], fps = args.count > 5 ? Double(args[5])! : 30
    let bp = BonusPlayer(Config(path: CONFIG)), cw = BonusPlayer.colW
    let g = Geo(x: 0, y: 0, w: W, h: H)
    let inp = FileHandle.standardInput
    var X = 0, prevGr: [Int]? = nil, n = 0, prevIm: Img? = nil
    var frames: [String] = []
    var ground: [Int: Int] = [:], orbs: [Int: Int] = [:]
    // the level as a grid of 4x4 px cells, one string per world column, top row first:
    // '#' solid (rock, grass, stone, wood), '~' water, 'o' orb, 'x' slime (purple), '.' open
    var grid: [Int: String] = [:]
    func cell(_ c: (Int, Int, Int)) -> Character {
        if isOrb(c) { return "o" }
        if c.0 > 150 && c.2 > 150 && c.1 < 110 { return "x" }
        if c.2 >= 140 && c.2 > c.0 + 50 && c.1 > c.0 + 20 && c.0 < 120 && c.2 > c.1 + 25 { return "~" }
        return bonusSolid(c) ? "#" : "."
    }
    let sx = 4                                     // picture scale
    var pic: [UInt8] = [], picW = 0
    let ph = H / sx
    let probe = Int(0.62 * Double(W))              // read the ground where the view is clear
    while true {
        let d = inp.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let im = Img(px: [UInt8](d), w: W, h: H)
        let gr = bp.groundMap(im, g)
        var shift = 0
        if let p = prevIm, let s = bandShift(p, im) { shift = s }
        X += shift; prevGr = gr; prevIm = im
        frames.append(String(format: "[%.4f,%d,%d]", Double(n) / fps, X, shift))
        // ground at the probe columns, first time each world column passes the probe
        for c in stride(from: probe - 4 * cw, to: min(W, probe + max(shift, cw) + 4 * cw), by: cw) {
            let wc = (X + c) / cw
            if ground[wc] == nil { ground[wc] = gr[c / cw]
                // (the top 12% is the HUD, orb counter and timer text read as stone, and out of reach anyway)
                var col = ""; var yy = 0; while yy < H { col.append(yy < H * 12 / 100 ? "." : cell(im.rgb(c + 1, yy + 2))); yy += cw }
                grid[wc] = col }
        }
        // orbs: cyan blobs, keyed by world x rounded to 16 px
        var y = Int(0.15 * Double(H))
        while y < Int(0.95 * Double(H)) {
            var x = 0
            while x < W {
                if isOrb(im.rgb(x, y)) { let k = (X + x) / 16; if orbs[k] == nil { orbs[k] = y } ; x += 24 } else { x += 6 }
            }
            y += 6
        }
        // the picture: new world columns from the right edge
        let newFrom = picW * sx - X
        if newFrom < W {
            var x = max(0, newFrom)
            while x < W {
                for yy in 0..<ph { let (r, gg, b) = im.rgb(x, yy * sx); pic += [UInt8(r), UInt8(gg), UInt8(b), 255] }
                picW += 1; x += sx
            }
        }
        n += 1
    }
    // the picture was appended column by column: transpose to rows
    var img = [UInt8](repeating: 0, count: picW * ph * 4)
    for c in 0..<picW { for r in 0..<ph { for k in 0..<4 { img[(r * picW + c) * 4 + k] = pic[(c * ph + r) * 4 + k] } } }
    savePNG(Img(px: img, w: picW, h: ph), outp + ".png")
    let gs = ground.keys.sorted().map { "[\($0 * cw),\(ground[$0]!)]" }.joined(separator: ",")
    let os = orbs.keys.sorted().map { "[\($0 * 16),\(orbs[$0]!)]" }.joined(separator: ",")
    let g0 = grid.keys.min() ?? 0, g1 = grid.keys.max() ?? 0
    let gl = (g0...max(g0, g1)).map { "\"" + (grid[$0] ?? String(repeating: "?", count: H / cw)) + "\"" }.joined(separator: ",")
    try? "{\"w\":\(W),\"h\":\(H),\"fps\":\(fps),\"cell\":\(cw),\"gridX0\":\(g0 * cw),\"frames\":[\(frames.joined(separator: ","))],\"ground\":[\(gs)],\"orbs\":[\(os)],\"grid\":[\(gl)]}".write(toFile: outp + ".json", atomically: true, encoding: .utf8)
    print("\(n) frames, scrolled \(X) px, picture \(picW)x\(ph), \(ground.count) ground columns, \(orbs.count) orb spots")
case "bonusplan" where args.count > 4:   // isb bonusplan <map.json> <x0> <x1> [speed px/s] [out prefix]  — plan a stretch's jumps
    guard let d = FileManager.default.contents(atPath: args[2]),
          let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
          let gridS = m["grid"] as? [String], let gx0 = m["gridX0"] as? Int else { print("bad map"); break }
    let x0 = Int(args[3])!, x1 = Int(args[4])!
    var speed = args.count > 5 ? Double(args[5])! : 0
    if speed == 0, let fr = m["frames"] as? [[Double]], let fps = m["fps"] as? Double {
        let sh = fr.filter { $0[1] >= Double(x0) && $0[1] <= Double(x1) && $0[2] > 0 }.map { $0[2] }.sorted()
        speed = (sh.isEmpty ? 22 : sh[sh.count / 2]) * fps
    }
    let plan = BonusPlan(grid: gridS.map { Array($0.utf8) }, x0: gx0, cfg: Config(path: CONFIG))
    let r = plan.solve(from: x0, to: x1, speed: speed)
    print(String(format: "speed %.0f px/s; %d jumps, %d orb cells, reached x %d%@", speed, r.presses.count, r.orbs, r.endX, r.dead ? " (no safe way found past it)" : ""))
    for p in r.presses { print(String(format: "  press at x %d hold %.0f ms", p.x, p.hold)) }
    if args.count > 6 { plan.render(r, from: x0, to: x1, out: args[6]) }
case "sections" where args.count > 3:   // ffmpeg … -f rawvideo -pix_fmt rgba - | isb sections <w> <h> [fps]  — when each section's counter appears
    let W = Int(args[2])!, H = Int(args[3])!, fps = args.count > 4 ? Double(args[4])! : 30
    var n = 0, on = false, offFrames = 0
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let im = Img(px: [UInt8](d), w: W, h: H)
        let c = sectionCounter(im, Geo(x: 0, y: 0, w: W, h: H))
        if c && !on && offFrames >= 15 { print(String(format: "section starts %.3f", Double(n) / fps)) }
        if c { on = true; offFrames = 0 } else { offFrames += 1; if offFrames >= 15 { on = false } }
        n += 1
    }
case "trackbuild" where args.count > 6:   // ffmpeg … -vf fps=30 -f rawvideo -pix_fmt rgba - | isb trackbuild <w> <h> <start s> <end s> <out.bin>
    let W = Int(args[2])!, H = Int(args[3])!, t0 = Double(args[4])!, t1 = Double(args[5])!
    var n = 0, out = Data(), strips = Data()
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let t = Double(n) / TRACK_FPS; n += 1
        if t + 0.001 < t0 { continue }; if t > t1 { break }
        let im = Img(px: [UInt8](d), w: W, h: H), g = Geo(x: 0, y: 0, w: W, h: H)
        out.append(contentsOf: trackSig(im, g)); strips.append(contentsOf: stripSig(im, g))
    }
    try? out.write(to: URL(fileURLWithPath: args[6]))
    let sp = (args[6] as NSString).deletingLastPathComponent + "/" + ((args[6] as NSString).lastPathComponent.replacingOccurrences(of: "track", with: "strip"))
    try? strips.write(to: URL(fileURLWithPath: sp)); print("\(out.count / StageTrack.size) frames")
case "trackmatch" where args.count > 5:   // ffmpeg … -vf fps=30 … | isb trackmatch <w> <h> <track.bin> <start s>  — where the film is on the track
    let W = Int(args[2])!, H = Int(args[3])!, t0 = Double(args[5])!
    guard let tr = StageTrack(path: args[4]) else { print("no track"); break }
    var n = 0, fol: TrackFollower? = nil
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let t = Double(n) / TRACK_FPS; n += 1
        if t + 0.001 < t0 { continue }
        if fol == nil { fol = TrackFollower(tr); fol!.start(t - t0) }
        let r = fol!.update(trackSig(Img(px: [UInt8](d), w: W, h: H), Geo(x: 0, y: 0, w: W, h: H)), t - t0)
        if r.back || n % 6 == 0 { print(String(format: "t %6.2f  track %6.2f  lag %+5.2f  err %5.1f%@", t - t0, Double(r.pos) / TRACK_FPS, Double(r.pos) / TRACK_FPS - (t - t0), r.err, r.back ? "  RESPAWN" : "")) }
    }
case "learnsim" where args.count > 4:   // isb learnsim <timeline.json> <section> c|m<orbs>…  — feed section results to the learner (writes that folder's bonus.learn.json)
    guard let tl = StageTimeline(path: args[2]) else { print("no timeline"); break }
    let sec = args[3]
    for r in args[4...] {
        let failed = r.hasPrefix("m")
        tl.pending = (sec, tl.settings(sec), failed ? 40 : 22, 3, [1, 3], failed ? Int(r.dropFirst()) : 0, failed ? 1 : nil, tl.lead(sec))
        print("[\(r)] played \(tl.settings(sec).filter { $0.value != 0 })")
        tl.commit(failed: failed).forEach { print("   " + $0) }
    }
case "stagesim" where args.count > 4:   // ffmpeg … -vf fps=30 … | isb stagesim <w> <h> <timeline.json…>  — the stage player on a film (learns into those folders)
    let W = Int(args[2])!, H = Int(args[3])!
    let tls = args[4...].compactMap { StageTimeline(path: $0) }
    guard !tls.isEmpty else { print("no timeline"); break }
    let base = Date(); var n = 0, ft = 0.0, pick: Int? = nil
    for tl in tls { tl.clock = { base.addingTimeInterval(ft) } }
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        ft = Double(n) / TRACK_FPS; n += 1
        let t = ft, im = Img(px: [UInt8](d), w: W, h: H)
        for (k, tl) in tls.enumerated() where pick == nil || pick == k {
            for m in tl.step(im, Geo(x: 0, y: 0, w: W, h: H), at: .now(), cfg: Config(path: CONFIG), press: { h in print(String(format: "  [%d] press %.0f ms (film %.2f)", k, h, t)) }) { print(String(format: "%7.2f [%d] ", t, k) + m) }
            if tl.active, let f = tl.follower, n % 15 == 0 { print(String(format: "%7.2f [%d] place %.2f, err %.1f, path %.1f", t, k, Double(f.pos) / TRACK_FPS, f.lastErr, tl.offPath.last?.d ?? -1)) }
        }
        if pick == nil { let p = pickStage(tls); if p.done { pick = p.pick; print(String(format: "%7.2f PICK %@ (%@)", t, p.pick.map(String.init) ?? "none", p.why)) } }
    }
    for tl in tls { for m in tl.reset() { print(m) } }
case "plume" where args.count > 5:   // ffmpeg … -vf fps=30 … | isb plume <w> <h> <track.bin> <start s> [from place] [to place]  — the slayer's height by place
    let W = Int(args[2])!, H = Int(args[3])!, t0 = Double(args[5])!, p0 = args.count > 6 ? Double(args[6])! : 0, p1 = args.count > 7 ? Double(args[7])! : 99
    guard let tr = StageTrack(path: args[4]) else { print("no track"); break }
    var n = 0, fol: TrackFollower? = nil, series: [(Double, Int)] = []
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let t = Double(n) / TRACK_FPS; n += 1
        if t + 0.001 < t0 { continue }
        let im = Img(px: [UInt8](d), w: W, h: H), g = Geo(x: 0, y: 0, w: W, h: H)
        if fol == nil { fol = TrackFollower(tr); fol!.start(t - t0) }
        let r = fol!.update(trackSig(im, g), t - t0), pl = Double(r.pos) / TRACK_FPS
        if pl >= p0 && pl <= p1 {
            let y = plumeY(im, g)
            if let y = y, r.err < 8 { series.append((pl, y)) }
            if ProcessInfo.processInfo.environment["ISB_TAKEOFFS"] == nil { print(String(format: "t %6.2f place %6.2f y %@", t - t0, pl, y.map { String($0) } ?? "-")) }
        }
    }
    if ProcessInfo.processInfo.environment["ISB_TAKEOFFS"] != nil { print("[" + takeoffs(series).map { String(format: "%.2f", $0) }.joined(separator: ",") + "]") }
case "black" where args.count > 2:   // isb black <png…>  — would it call the capture black?
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, mostlyBlack(im)) } }
case "toolbar" where args.count > 2:   // isb toolbar <png…>  — where the emulator toolbar starts in a capture
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, im.w, toolbarLeft(im, top: 0).map(String.init) ?? "none") } }
case "orbtext" where args.count > 2:   // isb orbtext <png…>  — the counter area's raw text
    for f in args[2...] { if let im = loadPNG(f) { print(readText(im, x0: 0.42, x1: 0.58, y0: 0.02, y1: 0.12).map(\.text), readOrbs(im).map { "\($0.got)/\($0.of)" } ?? "nil") } }
case "orbs" where args.count > 4:   // ffmpeg … -vf fps=30 … | isb orbs <w> <h> <track.bin> <start s>  — the orb count by place on the track
    let W = Int(args[2])!, H = Int(args[3])!, t0 = Double(args[5])!
    guard let tr = StageTrack(path: args[4]) else { print("no track"); break }
    var n = 0, fol: TrackFollower? = nil, last = -1
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let t = Double(n) / TRACK_FPS; n += 1
        if t + 0.001 < t0 { continue }
        let im = Img(px: [UInt8](d), w: W, h: H)
        if fol == nil { fol = TrackFollower(tr); fol!.start(t - t0) }
        let r = fol!.update(trackSig(im, Geo(x: 0, y: 0, w: W, h: H)), t - t0)
        if n % 10 == 0, let o = readOrbs(im), o.got != last { last = o.got; print(String(format: "t %6.2f  place %6.2f  orbs %d/%d", t - t0, Double(r.pos) / TRACK_FPS, o.got, o.of)) }
    }
case "locatetest" where args.count > 3:   // isb locatetest <map prefix> <png…>  — where on the whole map each frame belongs (grid and colours)
    guard let mr = MapReplay(prefix: args[2], cfg: Config(path: CONFIG)) else { print("no map"); break }
    for f in args[3...] { if let im = loadPNG(f) {
        let g = mr.locateGrid(im, lo: 0, hi: mr.mapEnd - im.w, step: 4)
        let c = mr.locate(im, lo: 0, hi: mr.pic.w, step: 1)
        print(String(format: "%@: grid X %d (slayer %d, %.0f%% off) · colour X %d (slayer %d, err %.0f)", (f as NSString).lastPathComponent, g.x, g.x + 172, g.err * 100, c.col * 4, c.col * 4 + 172, c.err))
    } }
case "replaytest" where args.count > 4:   // ffmpeg … -f rawvideo -pix_fmt rgba - | isb replaytest <w> <h> <map prefix> [fps]  — localization and presses on a film
    let W = Int(args[2])!, H = Int(args[3])!, fps = args.count > 5 ? Double(args[5])! : 30
    guard let mr = MapReplay(prefix: args[4], cfg: Config(path: CONFIG)) else { print("no map"); break }
    if let k = ProcessInfo.processInfo.environment["ISB_REPLAY_KNOWN"].flatMap(Double.init) { mr.known = k; mr.anchored = true }   // (a film that starts mid-stage)
    var n = 0
    while true {
        let d = FileHandle.standardInput.readData(ofLength: W * H * 4)
        if d.count < W * H * 4 { break }
        let im = Img(px: [UInt8](d), w: W, h: H)
        let t = Double(n) / fps
        let r = mr.step(im, t: t)
        if n % 15 == 0 || r?.hold != nil { print(String(format: "t %6.2f  X %@  %@", t, mr.X.map { String(Int($0)) } ?? "-", r?.why ?? "past the map")) }
        n += 1
    }
case "bonusmerge" where args.count > 3:   // isb bonusmerge <master prefix> <new prefix>  — add a stage film's map to the master map
    print(mergeBonusMaps(master: args[2], new: args[3]))
    if let d = lastMergeOffset { print("offset \(d)") }
case "bonusframe" where args.count > 3:   // isb bonusframe <png> <speed px/s>  — ground segments and every hold's simulated outcome
    let bp = BonusPlayer(Config(path: CONFIG)); bp.speed = Double(args[3]) ?? 550
    if let im = loadPNG(args[2]) {
        let g = findGeo(im), gr = bp.groundMap(im, g), cw = BonusPlayer.colW
        var segs: [String] = [], i = 0
        while i < gr.count { var j = i; while j < gr.count && (gr[j] < 0) == (gr[i] < 0) && (gr[i] < 0 || abs(gr[j] - gr[i]) < 14) { j += 1 }
            segs.append(gr[i] < 0 ? "pit \(i * cw)-\(j * cw)" : "ground \(i * cw)-\(j * cw) @\(gr[i])"); i = j }
        print(segs.joined(separator: " | "))
        let fc = g.px(bp.front) / cw
        let near = (fc + 1...min(gr.count - 1, fc + 5)).compactMap { gr[$0] >= 0 ? gr[$0] : nil }
        let g0 = near.sorted().dropFirst(near.count / 2).first ?? -1
        print("front x \(g.px(bp.front)), ground under \(g0)")
        for lead in [0.0, 0.05, 0.1, 0.15] { for j in bp.cfg.jumps {
            print(String(format: "  lead %.2f hold %4.0f: ", lead, j.holdMs) + (bp.simulate(j, gr: gr, g0: g0, g: g, lead: lead).map { "lands col x \($0.col * cw), margin \($0.margin)" } ?? "FAILS")) } }
    }
case "bonusplay" where args.count > 2:   // isb bonusplay <dir>  — the Android Bonus Stage player's decisions on recorded frames (j<ms> names)
    let bp = BonusPlayer(Config(path: CONFIG))
    let files = ((try? FileManager.default.contentsOfDirectory(atPath: args[2])) ?? []).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }.sorted()
    var last = ""
    var vFeet = -1.0, vVy = 0.0, vJump: (j: Jump, t0: Double, g0: Double)? = nil, falls = 0, walls = 0, lastT = 0.0, dt = 0.0
    for (k, f) in files.enumerated() {
        guard let im = loadPNG("\(args[2])/\(f)") else { continue }
        let t = f.hasPrefix("j") ? (Double(f.filter(\.isNumber)) ?? 0) / 1000 : Double(k) / 10
        dt = t - lastT; lastT = t
        let g = findGeo(im)
        let d = bp.step(im, g, t: t)
        let w = d.why.components(separatedBy: " (").first ?? d.why
        if d.hold != nil || w != last { print(String(format: "%7.2f %@ %@", t, f, d.why)); last = w }
        // a virtual slayer acting on these decisions over the recorded ground (the recording's own
        // slayer moved differently; its falls reset the stage, so results after one are rough)
        if let h = d.hold, vJump == nil, let j = bp.cfg.jumps.first(where: { $0.holdMs == h }) { vJump = (j, t, vFeet) }
        let gr = bp.prev?.gr ?? []
        guard !gr.isEmpty, bp.speed > 100 else { vFeet = -1; continue }
        let cb = g.px(bp.front - bp.bodyW) / BonusPlayer.colW, cf = g.px(bp.front) / BonusPlayer.colW
        let under = (cb...cf).compactMap { gr[$0] >= 0 ? gr[$0] : nil }
        if vFeet < 0 { vFeet = Double(under.min() ?? g.py(0.64)); continue }
        let prevFeet = vFeet
        if let vj = vJump {
            let dtj = t - vj.t0
            if dtj < vj.j.air { vFeet = vj.g0 - vj.j.height(at: dtj) * Double(g.h); vVy = 0 }
            else { vVy += 5.5 * Double(g.h) * dt; vFeet += vVy * dt }
            if let top = under.min(), dtj > 0.2, vFeet >= Double(top) - 2, prevFeet <= Double(top) + 4 { vFeet = Double(top); vJump = nil; vVy = 0 }
            else if let top = under.min(), Double(top) < vFeet - 12, prevFeet < vFeet || dtj < 0.2 { }
        } else if let top = under.min() {
            if Double(top) < vFeet - Double(BonusPlayer.wall) { walls += 1; print(String(format: "%7.2f   VIRTUAL: ran into a wall (%d px up)", t, Int(vFeet) - top)) }
            vFeet = Double(top); vVy = 0
        } else { vVy += 5.5 * Double(g.h) * dt; vFeet += vVy * dt }
        if vFeet > Double(g.h) { falls += 1; print(String(format: "%7.2f   VIRTUAL: fell into a pit", t)); vFeet = -1; vJump = nil; vVy = 0 }
        dt = 0; _ = dt
    }
    print("virtual slayer: \(falls) falls, \(walls) walls")
case "greyscan" where args.count > 2:   // isb greyscan <png…>  — grey/silver solid squares above the ground (silver box candidates)
    for f in args[2...] { if let im = loadPNG(f) {
        let cell = 4, y0 = Int(0.12 * Double(im.h)), y1 = Int(0.68 * Double(im.h)), x0 = Int(0.12 * Double(im.w)), nx = (im.w - x0) / cell, ny = (y1 - y0) / cell
        var k = [Bool](repeating: false, count: nx * ny)
        for j in 0..<ny { for i in 0..<nx { let (r, gg, b) = im.rgb(x0 + i * cell, y0 + j * cell); k[j * nx + i] = max(r, gg, b) - min(r, gg, b) < 28 && r > 110 && r < 235 } }
        var seen = [Bool](repeating: false, count: nx * ny), found: [String] = []
        for st in 0..<(nx * ny) where k[st] && !seen[st] {
            var stack = [st], n = 0, i0 = Int.max, i1 = 0, j0 = Int.max, j1 = 0; seen[st] = true
            while let c = stack.popLast() { n += 1; let i = c % nx, j = c / nx; i0 = min(i0, i); i1 = max(i1, i); j0 = min(j0, j); j1 = max(j1, j)
                for dj in -1...1 { for di in -1...1 { let ii = i + di, jj = j + dj; guard ii >= 0, jj >= 0, ii < nx, jj < ny else { continue }; let q = jj * nx + ii; if k[q] && !seen[q] { seen[q] = true; stack.append(q) } } } }
            let w = (i1 - i0 + 1) * cell, h = (j1 - j0 + 1) * cell
            if w >= 30 && h >= 30 && w <= 90 && h <= 90 && Double(n) / Double((i1 - i0 + 1) * (j1 - j0 + 1)) > 0.35 { found.append("\(x0 + i0 * cell),\(y0 + j0 * cell) \(w)x\(h) fill \(n * 100 / ((i1 - i0 + 1) * (j1 - j0 + 1)))%") }
        }
        if !found.isEmpty { print((f as NSString).lastPathComponent, found.joined(separator: " | ")) }
    } }
case "silverscan" where args.count > 2:   // isb silverscan <png…>  — the live collector's silver box candidates
    for f in args[2...] { if let im = loadPNG(f) { let r = greySquares(im, findGeo(im)); print((f as NSString).lastPathComponent, r.isEmpty ? "-" : r.map { "\($0.x),\($0.y) \($0.w)x\($0.h) \($0.fill)%" }.joined(separator: " | ")) } }
case "boxes" where args.count > 2:   // isb boxes <frames…>  — boxes found as solid squares (Android's finder)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im); let b = findBoxes(im, g, x0: 0, y0: g.py(0.08), y1: g.py(0.62)); if !b.isEmpty { print((f as NSString).lastPathComponent, b.map { "\($0.kind.rawValue)@\($0.x0)-\($0.x1),y\($0.y0)-\($0.y1) n\($0.hits)" }.joined(separator: " ")) } } }
case "chestchange" where args.count > 3:   // isb chestchange <before.png> <frames…>  — each chest's change from the first frame (findChests on it)
    if let a = loadPNG(args[2]) { let g = findGeo(a); let cells = findChests(a, g)
        print("cells", cells.prefix(4).map { String(format: "(%.3f,%.3f)", $0.0, $0.1) }.joined(separator: " "), "of", cells.count)
        for f in args[3...] { if let b = loadPNG(f) { print((f as NSString).lastPathComponent, cells.prefix(4).map { String(format: "%.0f", chestChange(a, b, g, $0)) }.joined(separator: " ")) } } }
case "slider" where args.count > 2:   // isb slider <frames…>  — the Bonus Stage start slider's swipe (from → to)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im); print((f as NSString).lastPathComponent, bonusStartSlider(im, g).map { String(format: "from (%.3f, %.3f) to (%.3f, %.3f)", $0.from.0, $0.from.1, $0.to.0, $0.to.1) } ?? "-") } }
case "feet" where args.count > 2:   // isb feet <frames…>  — the slayer's feet reading (onFloor: within 4 % of the floor)
    let cfg = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im); let fy = feetY(im, g, cfg), fl = g.py(cfg.floorY); print((f as NSString).lastPathComponent, "feet", fy, "floor", fl, fy < 0 || Double(fl - fy) / Double(g.h) < ONFLOOR ? "ON FLOOR" : "air") } }
case "giantbar" where args.count > 2:   // isb giantbar <frames…>  — a giant's health bar on screen?
    let cfg = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im); print((f as NSString).lastPathComponent, giantHealthBar(im, g, cfg, lookTo: cfg.lookX1).map { "GIANT bar x \($0.x0)-\($0.x1) y \($0.y)" } ?? "-") } }
case "chestboard" where args.count > 2:   // isb chestboard <frames…>  — the Chest Hunt board?
    for f in args[2...] { if let im = loadPNG(f) { let g = findGeo(im); print((f as NSString).lastPathComponent, chestBoard(im, g) ? "CHEST BOARD" : "-", popupClose(im, g, Config(path: CONFIG)) != nil ? "(has Close)" : "") } }
case "shoplist" where args.count > 2:   // isb shoplist <frames…>  — a shop list tab (safe to buy on)?
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, shopListShowing(im, findGeo(im)) ? "LIST TAB" : "-") } }
case "shoppanel" where args.count > 2:   // isb shoppanel <frames…>  — is the shop panel open over the game?
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, shopPanelClose(im, findGeo(im)).map { "SHOP PANEL, close at \($0)" } ?? "-") } }
case "popup" where args.count > 2:   // isb popup <frames…>  — would it close a popup on these?
    let cfg = Config(path: CONFIG)
    for f in args[2...] { if let im = loadPNG(f) { print((f as NSString).lastPathComponent, popupClose(im, findGeo(im), cfg).map { "close at \($0)" } ?? "no popup") } }
case "record" where args.count > 2:   // isb record <dir> [seconds]  — save frames as j<ms>.png for replay
    let secs = args.count > 3 ? Double(args[3]) ?? 10 : 10
    try? FileManager.default.createDirectory(atPath: args[2], withIntermediateDirectories: true)
    if IPAD {
        // stream only (no WDA session), so it can record while the bot plays; raw JPEGs,
        // named by milliseconds since start, with the start time in start.txt to match the log
        guard ipadStream.start() else { print("no stream"); break }
        let t0 = Date(); var n = 0
        try? String(format: "%.3f %@", t0.timeIntervalSince1970, stamp(t0)).write(toFile: "\(args[2])/start.txt", atomically: true, encoding: .utf8)
        while Date().timeIntervalSince(t0) < secs {
            guard let jpg = ipadStream.nextJPEG() else { continue }
            try? jpg.write(to: URL(fileURLWithPath: String(format: "%@/j%06d.jpg", args[2], Int(Date().timeIntervalSince(t0) * 1000)))); n += 1
        }
        print("saved \(n) frames to \(args[2])"); break
    }
    guard let w = findWindow() else { print("no game"); break }
    let t0 = Date(); var n = 0
    while Date().timeIntervalSince(t0) < secs {
        guard let im = capture(w) else { continue }
        savePNG(im, String(format: "%@/j%06d.png", args[2], Int(Date().timeIntervalSince(t0) * 1000))); n += 1
    }
    print("saved \(n) frames to \(args[2])")
case "androidtaps":   // isb androidtaps [n] [gapMs] [holdMs] [fx] [fy]  — n raw taps, timed (film the emulator meanwhile)
    let n = args.count > 2 ? Int(args[2]) ?? 20 : 20, gap = args.count > 3 ? Double(args[3]) ?? 200 : 200
    let hold = args.count > 4 ? Double(args[4]) ?? 30 : 30
    let f = (args.count > 5 ? Double(args[5]) ?? 0.42 : 0.42, args.count > 6 ? Double(args[6]) ?? 0.30 : 0.30)
    guard ANDROID != nil, androidTouch.ready() else { print("set ISB_ANDROID=<adb serial> and start the emulator"); break }
    let t0 = Date(); var worst = 0.0
    for k in 0..<n {
        let due = Double(k) * gap / 1000
        let wait = due - Date().timeIntervalSince(t0); if wait > 0 { usleep(UInt32(wait * 1e6)) }
        let a = Date(); androidTouch.tap(f, holdMs: hold); worst = max(worst, (Date().timeIntervalSince(a) * 1000) - hold)
        print(String(format: "tap %d at %.3f s", k + 1, a.timeIntervalSince(t0)))
    }
    let el = Date().timeIntervalSince(t0)
    print(String(format: "%d taps in %.2f s = %.2f taps/s sent; worst send overhead %.1f ms", n, el, Double(n) / el, worst))
case "capbench":   // isb capbench [seconds]  — frames per second the capture alone delivers
    let secs = args.count > 2 ? Double(args[2]) ?? 5 : 5
    guard let w = findWindow() else { print("no game window"); break }
    _ = capture(w)
    let t0 = Date(); var n = 0
    while Date().timeIntervalSince(t0) < secs { if capture(w) != nil { n += 1 } }
    print(String(format: "%d frames in %.1f s = %.1f fps", n, secs, Double(n) / secs))
case "snap" where args.count > 2:
    if let w = findWindow(), let im = capture(w) { savePNG(im, args[2]); print("saved \(args[2]) \(im.w)x\(im.h)") }
    else { print("capture failed") }
default:
    print("usage: isb run | pause | resume | calibrate [holdMs…] | replay <dir> [outdir] | snap <file>")
}

