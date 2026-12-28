import AppKit
import ServiceManagement
import IOKit

/// Reads the lid (clamshell) state from IOPMrootDomain. No special permissions needed.
func lidIsClosed() -> Bool {
    let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
    guard root != 0 else { return false }
    defer { IOObjectRelease(root) }
    let prop = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
    return (prop?.takeRetainedValue() as? Bool) ?? false
}

/// Dimming leaves display sleep and lock policies alone.
enum Brightness {
    typealias Getter = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    typealias Setter = @convention(c) (CGDirectDisplayID, Float) -> Int32
    static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    static let getter = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: Getter.self) }
    static let setter = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: Setter.self) }

    static var builtIn: CGDirectDisplayID? {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(16, &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
    static func get() -> Float? {
        guard let id = builtIn, let g = getter else { return nil }
        var v: Float = 0
        return g(id, &v) == 0 ? v : nil
    }
    static func set(_ v: Float) -> Bool {
        guard let id = builtIn, let s = setter else { return false }
        return s(id, v) == 0
    }
}

func appleScriptString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func adminSource(script: String, prompt: String) -> String {
    "do shell script \(appleScriptString(script)) with prompt \(appleScriptString(prompt)) with administrator privileges"
}

func runAsAdmin(script: String, prompt: String) -> Bool {
    let source = adminSource(script: script, prompt: prompt)
    var err: NSDictionary?
    return NSAppleScript(source: source)?.executeAndReturnError(&err) != nil && err == nil
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let defaults = UserDefaults.standard

    var neverSleep: Bool {
        get { defaults.object(forKey: "neverSleep") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "neverSleep") }
    }

    var dimWhenClosed: Bool {
        get { defaults.object(forKey: "dimWhenClosed") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "dimWhenClosed") }
    }
    /// Brightness to restore on lid open; persisted so a crash while closed can recover.
    var savedBrightness: Float? {
        get { defaults.object(forKey: "savedBrightness") as? Float }
        set { defaults.set(newValue, forKey: "savedBrightness") }
    }
    var needsRepair = false
    var managingSleep = false
    var activity = Activity.read()
    var activeNames: [String] = []
    var limitMessage: String?
    var sleeping = false

    var sleepDisabled: Bool? { Power.sleepDisabled }

    func applicationDidFinishLaunching(_ note: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu

        let ws = NSWorkspace.shared.notificationCenter
        ws.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(settingsChanged), name: Power.settingsChanged, object: nil
        )

        // Keep checking cutoffs even while the menu is tracking the mouse.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            guard let self, !self.sleeping else { return }
            self.monitor()
            self.checkLid()
        }
        RunLoop.main.add(timer, forMode: .common)

        if Power.installed() {
            updateSleep(.launch)
        } else {
            firstRunSetup()
        }
        refreshIcon()
    }

    // MARK: Setup

    func firstRunSetup() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Keep your Mac awake, even with the lid closed"
        alert.informativeText = """
        This changes sleep for the whole Mac, even on battery. Keep it ventilated and use Sleep Now before putting it in a bag. Dimming the screen does not lock it.

        An administrator must allow your account to turn sleep on and off without further prompts. The app will open at login. Choose Uninstall to remove this permission.
        """
        alert.addButton(withTitle: "Turn On")
        alert.addButton(withTitle: "Not Now")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let script = Power.install + (Power.legacyInstalled() ? "\n" + Power.removeLegacy : "")
        guard runAsAdmin(script: script, prompt: "Allow Agent No Sleep to manage sleep on this Mac.") else {
            showError("Setup did not finish. Choose Set Up to try again.")
            return
        }
        guard updateSleep(.enable) else { return }
        if SMAppService.mainApp.status == .notRegistered { toggleLogin() }
        refreshIcon()
    }

    // MARK: Actions

    // Notifications are hints only. Never execute a command from a notification.
    @objc func settingsChanged() {
        defaults.synchronize()
        let awake = sleepDisabled == true
        activity = Activity.read()
        managingSleep = Power.installed() && awake && (neverSleep || activity.automatic)
        if !activity.automatic { activeNames = [] }
        if awake { limitMessage = nil }
        if awake == neverSleep { needsRepair = false }
        item.button?.image = MenuIcon.make(awake: awake)
        checkLid()
    }

    func monitor() {
        // CLI notifications can be dropped. Check configured limits even if the
        // menu has not yet observed the CLI acquiring the hold.
        if (activity.automatic || activity.hasLimits) && Power.installed() {
            updateSleep(.tick)
        }
    }

    enum SleepAction { case enable, toggle, automatic, options, tick, launch, applyPreference, allowSleep }

    @discardableResult
    func updateSleep(_ action: SleepAction, edit: (inout Activity) -> Void = { _ in }) -> Bool {
        // A hook can only register work. Power changes originate here on the main thread.
        let t3 = (activity.automatic || action == .automatic) && T3.active()
        var changed = false
        var errorMessage: String?
        do {
            try Power.withSettingsLock {
                defaults.synchronize()
                var next = Activity.read()
                let previous = next
                var manual = neverSleep
                switch action {
                case .enable, .toggle:
                    let awake = sleepDisabled ?? managingSleep
                    manual = action == .enable || next.automatic || !awake
                    next.reset(continuingHold: manual && awake)
                    limitMessage = nil
                case .automatic:
                    let enable = !next.automatic
                    next.reset(continuingHold: enable && t3 && managingSleep)
                    next.automatic = enable
                    manual = false
                    limitMessage = nil
                case .options:
                    edit(&next)
                case .launch:
                    // Hook producers may have exited while we were absent. Never replay stale work.
                    next.jobs.removeAll()
                    next.releaseAt = nil
                    if next.automatic && !t3 { next.began = nil }
                case .allowSleep:
                    // The CLI may have acquired its hold just before Quit.
                    guard managingSleep || needsRepair || next.automatic || next.began != nil else { return }
                    next.reset()
                case .tick:
                    if !next.automatic && !managingSleep && !needsRepair {
                        // Adopt an existing CLI hold, never turn one on from a stale preference.
                        guard manual, next.began != nil, sleepDisabled == true else { return }
                        managingSleep = true
                        changed = true
                    }
                case .applyPreference: break
                }

                let on: Bool
                var cutoff = false
                if action == .allowSleep {
                    on = false
                } else {
                    let decision = next.decide(manual: manual, t3: t3, now: Date(),
                                               onAC: !next.pluggedInOnly || Activity.onAC,
                                               hot: next.thermalProtection && Activity.hot)
                    on = decision == .hold
                    if case let .cutoff(reason) = decision {
                        cutoff = true
                        manual = false
                        limitMessage = reason
                    }
                }
                activeNames = Array(Set(next.jobs.values)).sorted()
                if t3 && next.automatic { activeNames.append("T3 Code") }

                // Avoid spawning pmset every second. The CLI uses the same lock and
                // changes the preference together with the actual power setting.
                if action != .tick || on != managingSleep || needsRepair {
                    let result: Power.Change = sleepDisabled == on ? .verified : Power.setSleepDisabled(on)
                    needsRepair = result != .verified
                    if result != .failed { managingSleep = on }
                    if needsRepair {
                        errorMessage = "Could not confirm the sleep change. Check the power setting and repair access using Set Up."
                        // Persist a cutoff even if release failed. The next tick must
                        // retry releasing, never re-enable a hold after cooling down.
                        if !cutoff { return }
                    }
                    changed = true
                }
                let changedManual = manual != neverSleep
                if changedManual { neverSleep = manual }
                activity = next
                if (previous != next && !next.save()) || (changedManual && !defaults.synchronize()) {
                    needsRepair = true
                    errorMessage = "Could not save sleep settings. Check the power setting."
                }
            }
        } catch {
            if action != .tick { showError("Could not lock Agent No Sleep settings. Try again in a moment.") }
            return false
        }
        if changed || errorMessage != nil { refreshIcon() }
        if let errorMessage, action != .tick { showError(errorMessage) }
        return !needsRepair
    }

    func applyMode() {
        guard Power.installed(), !needsRepair else { return }
        updateSleep(.applyPreference)
    }

    @objc func sleepNow() {
        do {
            let result = try Power.withSettingsLock { () -> Power.SleepRequest in
                let configured = Power.installed() || Power.legacyInstalled()
                guard let awake = configured ? sleepDisabled : false else { return .denied }
                return Power.sleepNow(wasDisabled: awake) { disabled in
                    Power.requestSleep(wasDisabled: disabled, sleep: {
                        self.restoreBrightness()
                        return run("/usr/bin/pmset", ["sleepnow"]).status == 0
                    }, notify: {})
                }
            }
            sleeping = result == .requested
            settingsChanged()
            if result == .restoreFailed || result == .denied {
                needsRepair = true
                showError("Could not confirm the sleep settings. Check the power setting and repair access using Set Up.")
            } else if result == .rejected {
                showError("macOS could not put this Mac to sleep.")
            }
        } catch {
            showError("Could not lock Agent No Sleep settings. Try again in a moment.")
        }
    }

    @objc func didWake() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.sleeping = false
            self.applyMode()
            self.refreshIcon()
        }
    }

    func restoreBrightness() {
        if let saved = savedBrightness, Brightness.set(saved) { savedBrightness = nil }
    }

    func checkLid() {
        guard managingSleep, dimWhenClosed, lidIsClosed() else {
            restoreBrightness()
            return
        }
        if savedBrightness == nil, let current = Brightness.get(), current > 0 {
            savedBrightness = current
            if !Brightness.set(0) { savedBrightness = nil }
        }
    }

    @objc func toggleDim() {
        dimWhenClosed.toggle()
        checkLid()
    }

    @objc func toggleNeverSleep() {
        updateSleep(.toggle)
        checkLid()
    }

    @objc func toggleLogin() {
        let svc = SMAppService.mainApp
        do {
            if svc.status == .enabled { try svc.unregister() }
            else if svc.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
            else { try svc.register() }
        } catch {
            showError("Could not update Open at Login. Check Login Items in System Settings.")
        }
    }

    @objc func setUp() { firstRunSetup() }

    @objc func uninstall() {
        let script = Power.uninstall + (Power.legacyInstalled() ? "\n" + Power.removeLegacy : "")
        guard runAsAdmin(script: script, prompt: "Restore normal sleep and remove Agent No Sleep permissions.") else {
            showError("Uninstall did not finish. Check the sleep setting before closing the lid.")
            return
        }
        managingSleep = false
        if SMAppService.mainApp.status != .notRegistered {
            do { try SMAppService.mainApp.unregister() }
            catch { showError("Remove Agent No Sleep from Login Items in System Settings.") }
        }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        restoreBrightness()
        if (Power.installed() || managingSleep || activity.automatic) && !updateSleep(.allowSleep) { return .terminateCancel }
        return .terminateNow
    }

    // MARK: UI

    func refreshIcon() {
        let awake = sleepDisabled == true
        item.button?.image = MenuIcon.make(awake: awake)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        let installed = Power.installed()
        configure(menu, installed: installed, awake: sleepDisabled,
                  dim: dimWhenClosed, loginEnabled: SMAppService.mainApp.status == .enabled)
    }

    func configure(_ menu: NSMenu, installed: Bool, awake: Bool?, dim: Bool, loginEnabled: Bool) {
        menu.removeAllItems()

        let automaticTitle = activity.releaseAt == nil ? "Awake while agents work" : "Awake during grace period"
        let title = awake.map { value in
            if activity.automatic { return value ? automaticTitle : "Waiting for agent activity" }
            return value ? "Never sleeping, even with the lid closed" : "Your Mac sleeps normally"
        }
        let status = NSMenuItem(title: title ?? "Sleep status unavailable",
                                action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        menu.addItem(withTitle: "Sleep Now", action: #selector(sleepNow), keyEquivalent: "")

        if installed && !needsRepair {
            let never = menu.addItem(withTitle: "Never Sleep", action: #selector(toggleNeverSleep), keyEquivalent: "")
            never.state = awake == nil ? .mixed : (awake == true && !activity.automatic ? .on : .off)
            addOptions(menu)
            let dimItem = menu.addItem(withTitle: "Dim Screen When Lid Closes", action: #selector(toggleDim), keyEquivalent: "")
            dimItem.state = dim ? .on : .off
        } else {
            menu.addItem(withTitle: "Set Up…", action: #selector(setUp), keyEquivalent: "")
        }

        let login = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = loginEnabled ? .on : .off

        menu.addItem(.separator())
        if installed || Power.legacyInstalled() {
            menu.addItem(withTitle: "Uninstall…", action: #selector(uninstall), keyEquivalent: "")
        }
        menu.addItem(withTitle: "Quit Agent No Sleep", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        for i in menu.items where i.action != nil && i.action != #selector(NSApplication.terminate(_:)) { i.target = self }
        item.button?.image = MenuIcon.make(awake: awake == true)
    }

    func showError(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Agent No Sleep"
        a.informativeText = text
        a.runModal()
    }
}

#if POWER_TESTS
try PowerTests.main()
#elseif MENU_CAPTURE
Capture.main()
#else
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
#endif
