import Cocoa

// Floating panel for the Idle Slayer bot. The bot (isb) ships inside this app and
// runs as its child, so macOS grants Screen Recording and Accessibility to
// "Idle Slayer Bot" once, and closing the panel stops the bot.

let HOME = FileManager.default.homeDirectoryForCurrentUser.path
let BASE = ProcessInfo.processInfo.environment["ISB_ROOT"] ?? "\(HOME)/Documents/GitHub/GameBots/idle-slayer"

// Where the bot plays: the iPad (WebDriverAgent over USB) when one is plugged in, else the Android
// emulator (AVD "slayer", see STATUS.md), whose bot keeps its own files in slayer/android/.
enum Device: String { case ipad = "iPad", android = "Android" }
var device = Device.ipad
var ROOT: String { device == .android ? "\(BASE)/android" : BASE }
var STATUS: String { "\(ROOT)/status.json" }
var PAUSEFILE: String { "\(ROOT)/PAUSED" }
var LOGFILE: String { "\(ROOT)/isb.log" }
var CONFIG: String { "\(ROOT)/isb.json" }
let DEAD_AFTER: Double = 10   // the bot writes its status every 2 s

let SDK = ProcessInfo.processInfo.environment["ANDROID_SDK_ROOT"] ?? "/opt/homebrew/share/android-commandlinetools"
let EMULATOR = "emulator-5554"

func sh(_ cmd: String) -> String {
    let p = Process(), pipe = Pipe()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["-c", cmd]
    p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return "" }
    let d = pipe.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: d, encoding: .utf8) ?? ""
}
/// An iPad on USB (the IOUSB plane names it "iPad").
func iPadPlugged() -> Bool { sh("ioreg -p IOUSB -w0 | grep -c iPad").trimmingCharacters(in: .whitespacesAndNewlines) != "0" }
/// The emulator booted and answering adb.
func emulatorUp() -> Bool { sh("'\(SDK)/platform-tools/adb' devices").contains("\(EMULATOR)\tdevice") }
var emulatorStarting = false
// polled off the main thread every 2 s, so the 1 s panel refresh never waits on adb or ioreg
var emuSeen = false, ipadSeen = false
func pollDevices() { DispatchQueue.global().async { let e = emulatorUp(), i = iPadPlugged(); DispatchQueue.main.async { emuSeen = e; ipadSeen = i } } }
/// Start the emulator (if it isn't running), wait for it to boot, then open Idle Slayer on it.
func openEmulator(then done: @escaping () -> Void) {
    guard !emulatorStarting else { return }
    emulatorStarting = true
    DispatchQueue.global().async {
        _ = sh("""
            export ANDROID_SDK_ROOT='\(SDK)'
            '\(BASE)/android.sh' emulator
            '\(SDK)/platform-tools/adb' -s \(EMULATOR) shell monkey -p com.pabloleban.IdleSlayer -c android.intent.category.LAUNCHER 1
            """)
        DispatchQueue.main.async { emulatorStarting = false; done() }
    }
}
func stopEmulator() {
    DispatchQueue.global().async { _ = sh("'\(SDK)/platform-tools/adb' -s \(EMULATOR) emu kill") }
}
/// Which device to use: the iPad if it's plugged in, else Android (the panel's device menu is gone: the user,
/// 12-03, "it detects"). (ISB_DEVICE=ipad|android forces it.)
func pickDevice() -> Device {
    if let f = ProcessInfo.processInfo.environment["ISB_DEVICE"]?.lowercased() { return f == "android" ? .android : .ipad }
    return iPadPlugged() ? .ipad : .android
}

func enginePath() -> String {
    let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/isb").path
    return FileManager.default.isExecutableFile(atPath: embedded) ? embedded : "\(ROOT)/isb"
}

struct Status {
    var state = "", speed = 0, tapDelayMs = 0
    var pid: Int32 = 0
    var age: Double = .infinity
    var alive: Bool { pid > 0 && age <= DEAD_AFTER && (kill(pid, 0) == 0 || errno == EPERM) }
}

func readStatus() -> Status {
    var s = Status()
    guard let d = FileManager.default.contents(atPath: STATUS),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return s }
    s.state = j["state"] as? String ?? ""
    s.speed = j["speed"] as? Int ?? Int(j["speed"] as? Double ?? 0)
    s.tapDelayMs = j["tapDelayMs"] as? Int ?? Int(j["tapDelayMs"] as? Double ?? 0)
    s.pid = Int32(j["pid"] as? Int ?? 0)
    if let t = j["ts"] as? Double { s.age = Date().timeIntervalSince1970 - t }
    return s
}

var isPaused: Bool { FileManager.default.fileExists(atPath: PAUSEFILE) }
func setPaused(_ p: Bool) {
    if p { FileManager.default.createFile(atPath: PAUSEFILE, contents: Data()) }
    else { try? FileManager.default.removeItem(atPath: PAUSEFILE) }
}

// Settings live in isb.json, which the bot reloads when it changes.
func readConfig() -> [String: Any] {
    guard let d = FileManager.default.contents(atPath: CONFIG),
          let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [:] }
    return j
}
func setConfig(_ key: String, _ value: Any) {
    var j = readConfig()
    j[key] = value
    if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: CONFIG))
    }
}
func configBool(_ key: String, default def: Bool) -> Bool { readConfig()[key] as? Bool ?? def }
func removeConfig(_ key: String) {
    var j = readConfig(); j.removeValue(forKey: key)
    if let d = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) {
        try? d.write(to: URL(fileURLWithPath: CONFIG))
    }
}
var onIPad: Bool { device == .ipad && readConfig()["wda"] != nil }

// WebDriverAgent (the iPad's remote control): isbctl starts it in the background if it isn't up.
func startWDA() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.arguments = ["\(ROOT)/isbctl", "wda", "start"]
    try? p.run()
}
// The watchdog (keeps WebDriverAgent, this app and the game going) and the taps/s logger, unless
// they already run. Started from here so they share this app's access to the project folder:
// the login agent (autostart.sh install) only opens the app. ([.] keeps pgrep off this shell.)
func startHelpers() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/zsh")
    p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
    p.arguments = ["-c", """
        export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
        pgrep -f '[.]/watchdog[.]sh' >/dev/null || nohup /usr/bin/caffeinate -is ./watchdog.sh >/dev/null 2>&1 &
        pgrep -f '[.]/tpslog[.]sh' >/dev/null || nohup ./tpslog.sh >/dev/null 2>&1 &
        """]
    try? p.run()
}

func focusMirroring() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-a", "iPhone Mirroring"]
    try? p.run()
}

// ───────────────────────── bot lifecycle ─────────────────────────
final class Engine {
    private var proc: Process?
    var running: Bool { proc?.isRunning ?? false }

    func start() {
        guard !running else { return }
        if !FileManager.default.fileExists(atPath: LOGFILE) {
            FileManager.default.createFile(atPath: LOGFILE, contents: Data())
        }
        guard let fh = FileHandle(forWritingAtPath: LOGFILE) else { return }
        fh.seekToEndOfFile()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: enginePath())
        p.arguments = ["run"]
        p.currentDirectoryURL = URL(fileURLWithPath: ROOT)
        var env = ProcessInfo.processInfo.environment
        env["ISB_ROOT"] = ROOT
        if device == .android { env["ISB_ANDROID"] = EMULATOR; env["ANDROID_SDK_ROOT"] = SDK }
        else { env.removeValue(forKey: "ISB_ANDROID") }
        p.environment = env
        p.standardOutput = fh
        p.standardError = fh
        do { try p.run(); proc = p } catch { proc = nil }
    }
    func stop() { proc?.terminate(); proc = nil }
    func restart() { stop(); usleep(400_000); start() }
}
let engine = Engine()

/// Stop the bot, point it at the other device's files and start it there. The iPad keeps using
/// WebDriverAgent (isb.json's "wda"), as before.
func switchDevice(to d: Device) {
    engine.stop()
    device = d
    // the watchdog keeps the iPad going: tell it to stand down while the bot is on Android
    let flag = "\(BASE)/ANDROID_MODE"
    if d == .android { FileManager.default.createFile(atPath: flag, contents: Data()) }
    else { try? FileManager.default.removeItem(atPath: flag) }
    if d == .ipad {
        if readConfig()["wda"] == nil { setConfig("wda", "http://127.0.0.1:8100") }
        startWDA(); startHelpers()
        engine.start()
    } else if emulatorUp() {
        engine.start()
    }
}

// ───────────────────────── UI ─────────────────────────
final class PanelView: NSView {
    let stateLabel = NSTextField(labelWithString: "—")
    let detailLabel = NSTextField(labelWithString: "")
    let spamBox = NSButton(checkboxWithTitle: "Bow spam", target: nil, action: nil)
    let buyBox = NSButton(checkboxWithTitle: "Auto-buy", target: nil, action: nil)
    let upgradeBox = NSButton(checkboxWithTitle: "Auto-upgrade", target: nil, action: nil)
    let questBox = NSButton(checkboxWithTitle: "Quest mode", target: nil, action: nil)
    let ascendBox = NSButton(checkboxWithTitle: "Auto-ascend", target: nil, action: nil)
    let rageBox = NSButton(checkboxWithTitle: "Rage mode", target: nil, action: nil)
    let emuBtn = NSButton()
    let playBtn = NSButton(), pauseBtn = NSButton(), restartBtn = NSButton()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        stateLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        stateLabel.lineBreakMode = .byTruncatingTail
        detailLabel.font = .systemFont(ofSize: 11)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        for v in [stateLabel, detailLabel] { addSubview(v) }

        spamBox.target = self; spamBox.action = #selector(toggleSpam)
        spamBox.toolTip = "On: spam short taps, small hops that fire the bow. Off: priority mode, jumps aimed at random boxes first, then giants, then monsters, then coins and gems"
        buyBox.target = self; buyBox.action = #selector(toggleBuy)
        buyBox.toolTip = "Every 5 minutes: open the shop and buy the newest (bottom) equipment while its button is green"
        upgradeBox.target = self; upgradeBox.action = #selector(toggleUpgrade)
        upgradeBox.toolTip = "Every 5 minutes: open the Upgrades tab and press Buy all available"
        questBox.target = self; questBox.action = #selector(toggleQuest)
        questBox.toolTip = "Finish quests across maps: every 15 minutes read the open quests and claim finished ones; stay on a map while its quest monsters still count, then take portals to maps the open quests need and jump over the rest. Off: portals are left alone"
        ascendBox.target = self; ascendBox.action = #selector(toggleAscend)
        ascendBox.toolTip = "Ascend by itself: every 10 minutes read the Ascension tab; once the Ascend card's CpS bonus reaches ascendAtPercent (isb.json, 100 by default), save the equipment levels, press Ascend and Yes, then rebuild (equipment in steps of 50, kept even, and Buy all available, every minute) until the newest item is back. Never buys Ascension Tree items"
        rageBox.target = self; rageBox.action = #selector(toggleRage)
        rageBox.toolTip = "Press the Rage button (top right) whenever it's charged (it recharges in about 10 minutes)"
        emuBtn.bezelStyle = .rounded; emuBtn.controlSize = .small; emuBtn.font = .systemFont(ofSize: 11)
        emuBtn.target = self; emuBtn.action = #selector(doEmulator)
        addSubview(emuBtn)
        for b in [spamBox, buyBox, upgradeBox, questBox, ascendBox, rageBox] { b.font = .systemFont(ofSize: 12); addSubview(b) }

        func mk(_ b: NSButton, _ t: String, _ tip: String, _ sel: Selector) {
            b.title = t; b.toolTip = tip; b.bezelStyle = .rounded
            b.font = .systemFont(ofSize: 17); b.target = self; b.action = sel
            addSubview(b)
        }
        mk(playBtn, "▶", "Play", #selector(doPlay))
        mk(pauseBtn, "❚❚", "Pause", #selector(doPause))
        mk(restartBtn, "⟳", "Restart the bot", #selector(doRestart))
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height, pad: CGFloat = 10, bh: CGFloat = 30
        var y = h - pad - 20
        stateLabel.frame = NSRect(x: pad, y: y, width: w - pad * 2, height: 20)
        y -= 18; detailLabel.frame = NSRect(x: pad, y: y, width: w - pad * 2, height: 16)
        let rowY = pad + bh + 8, half = (w - pad * 2) / 2
        ascendBox.frame = NSRect(x: pad, y: rowY + 66, width: half, height: 20)
        rageBox.frame = NSRect(x: pad + half, y: rowY + 66, width: half, height: 20)
        questBox.frame = NSRect(x: pad, y: rowY + 44, width: half, height: 20)
        spamBox.frame = NSRect(x: pad + half, y: rowY + 44, width: half, height: 20)
        buyBox.frame = NSRect(x: pad, y: rowY + 22, width: half, height: 20)
        upgradeBox.frame = NSRect(x: pad + half, y: rowY + 22, width: half, height: 20)
        emuBtn.frame = NSRect(x: pad - 2, y: rowY - 2, width: w - pad * 2 + 4, height: 22)
        let bw = max(40, (w - pad * 2 - 12) / 3)
        playBtn.frame = NSRect(x: pad, y: pad, width: bw, height: bh)
        pauseBtn.frame = NSRect(x: pad + bw + 6, y: pad, width: bw, height: bh)
        restartBtn.frame = NSRect(x: pad + (bw + 6) * 2, y: pad, width: bw, height: bh)
    }

    @objc func doPlay() {
        if device == .android && !emulatorUp() { doEmulator(); return }
        setPaused(false)
        if !engine.running { engine.start() }
        if device == .android { } else if onIPad { startWDA() } else { focusMirroring() }
        refresh()
    }
    /// Open the emulator (and the game), or close it.
    @objc func doEmulator() {
        if emulatorUp() {
            if device == .android { setPaused(true) }
            stopEmulator(); emuSeen = false
        } else {
            openEmulator { [weak self] in
                guard device == .android else { return }
                setPaused(false); engine.restart(); self?.refresh()
            }
        }
        refresh()
    }
    /// Switch to the device detection picks (the iPad when plugged in, else Android); called every few seconds, so plugging the iPad
    /// in or out moves the bot over on its own. A change must hold for two checks (a USB blip isn't one).
    private var pendingDevice: Device?
    func checkDevice(force: Bool = false) {
        DispatchQueue.global().async {
            let d = pickDevice()
            DispatchQueue.main.async {
                guard d != device else { self.pendingDevice = nil; return }
                if !force && self.pendingDevice != d { self.pendingDevice = d; return }
                self.pendingDevice = nil
                switchDevice(to: d)
                self.refresh()
            }
        }
    }
    @objc func doPause() { setPaused(true); refresh() }
    @objc func doRestart() { engine.restart(); refresh() }
    @objc func toggleSpam() { setConfig("spam", spamBox.state == .on) }
    @objc func toggleBuy() { setConfig("buyEquipment", buyBox.state == .on); removeConfig("buy"); removeConfig("buyWeapons") }
    @objc func toggleUpgrade() { setConfig("buyUpgrades", upgradeBox.state == .on); removeConfig("buy"); removeConfig("buyWeapons") }
    @objc func toggleQuest() { setConfig("questMode", questBox.state == .on) }
    @objc func toggleRage() { setConfig("rageMode", rageBox.state == .on) }
    @objc func toggleAscend() { setConfig("autoAscend", ascendBox.state == .on) }

    private func paint(_ c: NSColor, _ a: CGFloat = 0.10) { layer?.backgroundColor = c.withAlphaComponent(a).cgColor }
    private func show(_ state: String, _ color: NSColor, _ detail: String) {
        stateLabel.stringValue = state; stateLabel.textColor = color
        detailLabel.stringValue = detail; paint(color, color == .systemGreen ? 0.08 : 0.10)
    }

    func refresh() {
        let s = readStatus()
        let ipad = onIPad
        spamBox.state = configBool("spam", default: true) ? .on : .off
        let oldBuy = readConfig()["buy"] as? String ?? (configBool("buyWeapons", default: false) ? "equipment" : "off")
        buyBox.state = configBool("buyEquipment", default: oldBuy == "equipment") ? .on : .off
        upgradeBox.state = configBool("buyUpgrades", default: oldBuy == "upgrade") ? .on : .off
        questBox.state = configBool("questMode", default: false) ? .on : .off
        ascendBox.state = configBool("autoAscend", default: false) ? .on : .off
        rageBox.state = configBool("rageMode", default: false) ? .on : .off
        let android = device == .android
        let emu = emuSeen
        emuBtn.title = emulatorStarting ? "Starting…" : emu ? "Close emulator" : "Open emulator"
        emuBtn.isEnabled = !emulatorStarting
        let detail = (android ? "Android" : ipad ? "iPad" : "iPhone Mirroring") + " · speed \(s.speed) px/s · tap timing \(s.tapDelayMs > 0 ? "+" : "")\(s.tapDelayMs) ms"
        let st = s.state
        if android && emulatorStarting {
            show("starting the emulator…", .systemYellow, "about a minute; then the game opens and the bot plays")
        } else if android && !emu {
            show(ipadSeen ? "Android: emulator closed" : "no iPad plugged in", .systemYellow, "press Open emulator to play on Android")
        } else if !s.alive && !engine.running {
            show("BOT STOPPED", .systemRed, "press ⟳ to start it")
        } else if !s.alive {
            show("starting…", .systemYellow, "if this stays, allow Screen Recording for Idle Slayer Bot")
        } else if st == "no accessibility permission" {
            show("NEEDS ACCESSIBILITY", .systemRed, "allow Idle Slayer Bot in Privacy & Security → Accessibility")
        } else if st == "no screen recording permission" {
            show("NEEDS SCREEN RECORDING", .systemRed, "allow Idle Slayer Bot in Privacy & Security → Screen Recording")
        } else if st == "capture failed" && !ipad {
            show("NEEDS SCREEN RECORDING", .systemRed, "allow Idle Slayer Bot in Privacy & Security → Screen Recording")
        } else if isPaused || st == "paused" {
            show("PAUSED", .systemOrange, "press ▶ to play")
        } else if st.hasPrefix("waiting") {
            show("waiting for the game", .systemYellow, android ? "open Idle Slayer on the emulator" : "click the iPhone Mirroring window (or press ▶)")
        } else if st.hasPrefix("playing") {
            show("playing", .systemGreen, (st.contains("borrowing") ? "borrowing focus · " : "") + detail)
        } else if st.hasPrefix("window is portrait") {
            show("game is in portrait", .systemYellow, "rotate the game to landscape")
        } else if st.hasPrefix("iPad not reachable") {
            show("iPad not reachable", .systemYellow, "WebDriverAgent starting? iPad on USB, unlocked, game open")
        } else if st.hasPrefix("no iPhone Mirroring") || st == "capture failed" {
            show("no game window", .systemYellow, "open iPhone Mirroring and the game")
        } else if st == "iPad picture frozen" {
            show("picture frozen", .systemYellow, "the iPad's stream stopped moving (game paused or an ad?); not tapping")
        } else if st == "iPhone Mirroring frozen" {
            show("mirror frozen", .systemYellow, "waiting for iPhone Mirroring to recover; not tapping")
        } else if st.hasPrefix("a menu is open") {
            show("menu open", .systemYellow, "not tapping until it's closed")
        } else {
            show(st.isEmpty ? "—" : st, .systemGreen, detail)
        }
        playBtn.isEnabled = isPaused || !engine.running || st.hasPrefix("waiting")
        pauseBtn.isEnabled = !isPaused && engine.running
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var window: NSWindow!, view: PanelView!

    func applicationDidFinishLaunching(_ n: Notification) {
        let rect = NSRect(x: 0, y: 0, width: 280, height: 192)
        window = NSWindow(contentRect: rect, styleMask: [.titled, .closable, .utilityWindow],
                          backing: .buffered, defer: false)
        window.title = "Idle Slayer Bot"
        window.level = .floating
        window.isMovableByWindowBackground = true
        window.setFrameAutosaveName("ISBPanel")
        window.setContentSize(rect.size)          // (a saved frame from an older panel is another height)
        view = PanelView(frame: rect)
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        if window.frame.origin == .zero { window.center() }

        let d = pickDevice()
        if d == .ipad { device = .ipad; try? FileManager.default.removeItem(atPath: "\(BASE)/ANDROID_MODE")
            if onIPad { startWDA(); startHelpers() }
            engine.start()
        } else { switchDevice(to: .android) }   // starts the bot only if the emulator is already up
        view.refresh()
        Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in self.view.refresh() }
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in self.view.checkDevice() }
        pollDevices(); Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in pollDevices() }
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationWillTerminate(_ n: Notification) { engine.stop() }
    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
