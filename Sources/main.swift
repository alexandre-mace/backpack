// Backpack : garde le Mac éveillé capot fermé dans le sac à dos, le temps qu'un agent IA
// travaille, depuis la barre des menus.
//
// macOS endort un portable dont on ferme le capot, quoi que disent les assertions de
// `caffeinate` ou d'Amphetamine. Le seul levier est `pmset -a disablesleep 1`, qui coupe
// toute mise en veille et demande root : une règle sudoers (install-sudoers.sh) autorise
// cette commande seule, sans mot de passe.
//
// Garde-fous, parce qu'un Mac qui ne dort plus chauffe dans un sac :
// - durée maximale choisie à l'activation ;
// - veille rétablie sous un seuil de batterie, ou si le Mac chauffe ;
// - veille rétablie à la fermeture de l'app, et au lancement si un plantage l'a laissée coupée.
//
// Pendant la session, le profil batterie passe en mode économie d'énergie (`pmset -b
// powermode 1`) : sur une M5 Max, la puce est alors plafonnée vers 13 W au lieu de 40 à 65 W
// sous forte charge, donc chauffe bien moins dans le sac. Le mode d'avant est gardé dans les
// préférences, pour être remis même après un plantage.
import AppKit
import IOKit.ps
import ServiceManagement
import UserNotifications

let pmsetPath = "/usr/bin/pmset"
let batteryFloorPercent = 20
let checkInterval: TimeInterval = 30
let lowPowerMode = 1
let savedPowerModeKey = "savedBatteryPowerMode"

enum Power {
    /// Lit l'état réel dans `pmset -g` : la source de vérité, même si un autre outil l'a changé.
    static func isSleepDisabled() -> Bool {
        let output = run(pmsetPath, ["-g"]).output
        return output.split(separator: "\n").contains { line in
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    /// Passe par `sudo -n` : échoue tout de suite, sans demander de mot de passe, si la règle manque.
    @discardableResult
    static func setSleepDisabled(_ disabled: Bool) -> Bool {
        run("/usr/bin/sudo", ["-n", pmsetPath, "-a", "disablesleep", disabled ? "1" : "0"]).status == 0
    }

    /// Mode du profil batterie dans `pmset -g custom` : 0 automatique, 1 économie, 2 haute puissance.
    static func batteryPowerMode() -> Int? {
        var inBattery = false
        for line in run(pmsetPath, ["-g", "custom"]).output.split(separator: "\n") {
            if !line.hasPrefix(" ") { inBattery = line.hasPrefix("Battery Power") ; continue }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if inBattery, parts.count >= 2, parts[0] == "powermode" { return Int(parts[1]) }
        }
        return nil
    }

    @discardableResult
    static func setBatteryPowerMode(_ mode: Int) -> Bool {
        run("/usr/bin/sudo", ["-n", pmsetPath, "-b", "powermode", String(mode)]).status == 0
    }

    /// Pourcentage de batterie, et si le Mac tourne dessus. nil sur un Mac sans batterie.
    static func battery() -> (percent: Int, onBattery: Bool)? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for source in sources {
            guard let desc = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  desc[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let max = desc[kIOPSMaxCapacityKey] as? Int, max > 0
            else { continue }
            let onBattery = desc[kIOPSPowerSourceStateKey] as? String == kIOPSBatteryPowerValue
            return (current * 100 / max, onBattery)
        }
        return nil
    }

    private static func run(_ path: String, _ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do { try process.run() } catch { return (-1, "") }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var timer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    /// nil : sans limite. Ne vaut que tant que la veille est coupée.
    private var deadline: Date?
    private var active = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Au lancement, rien n'est voulu : une veille restée coupée vient d'un plantage ou d'un
        // redémarrage pendant une session, on la rétablit.
        if Power.isSleepDisabled() { Power.setSleepDisabled(false) }
        restorePowerMode()
        active = Power.isSleepDisabled()

        menu.delegate = self
        statusItem.menu = menu
        statusItem.button?.toolTip = "Backpack"
        handleTermination()
        timer = Timer.scheduledTimer(withTimeInterval: checkInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        refreshIcon()
    }

    func applicationWillTerminate(_ notification: Notification) {
        if active { Power.setSleepDisabled(false) }
        restorePowerMode()
    }

    /// Un `kill` ou une fermeture de session ne passent pas forcément par applicationWillTerminate.
    private func handleTermination() {
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                if self?.active == true { Power.setSleepDisabled(false) }
                self?.restorePowerMode()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    // MARK: - Activation

    private func activate(for duration: TimeInterval?) {
        guard Power.setSleepDisabled(true), Power.isSleepDisabled() else {
            showMissingRuleAlert()
            return
        }
        active = true
        deadline = duration.map { Date().addingTimeInterval($0) }
        enterLowPowerMode()
        requestNotificationPermission()
        refreshIcon()
    }

    private func deactivate(reason: String? = nil) {
        Power.setSleepDisabled(false)
        active = Power.isSleepDisabled()
        deadline = nil
        restorePowerMode()
        refreshIcon()
        if let reason { notify(reason) }
    }

    private func tick() {
        let real = Power.isSleepDisabled()
        if real != active {
            // Changé hors de l'app (pmset à la main, Amphetamine) : on suit l'état réel.
            active = real
            if !real {
                deadline = nil
                restorePowerMode()
            }
            refreshIcon()
        }
        guard active else { return }

        if let deadline, Date() >= deadline {
            deactivate(reason: "Durée écoulée : la veille fonctionne de nouveau.")
        } else if let battery = Power.battery(), battery.onBattery, battery.percent <= batteryFloorPercent {
            deactivate(reason: "Batterie à \(battery.percent) % : la veille fonctionne de nouveau.")
        } else if ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue {
            deactivate(reason: "Le Mac chauffe : la veille fonctionne de nouveau.")
        }
    }

    // MARK: - Économie d'énergie

    private var savedPowerMode: Int? {
        get { UserDefaults.standard.object(forKey: savedPowerModeKey) as? Int }
        set { UserDefaults.standard.set(newValue, forKey: savedPowerModeKey) }
    }

    /// Sans la règle sudoers pour powermode, la session continue sans économie d'énergie.
    private func enterLowPowerMode() {
        guard savedPowerMode == nil, let current = Power.batteryPowerMode(), current != lowPowerMode,
              Power.setBatteryPowerMode(lowPowerMode)
        else { return }
        savedPowerMode = current
    }

    private func restorePowerMode() {
        guard let saved = savedPowerMode, Power.setBatteryPowerMode(saved) else { return }
        savedPowerMode = nil
    }

    // MARK: - Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let status = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        if active {
            if savedPowerMode != nil {
                let lowPower = NSMenuItem(title: "Économie d'énergie sur batterie", action: nil, keyEquivalent: "")
                lowPower.isEnabled = false
                menu.addItem(lowPower)
            }
            menu.addItem(item("Rétablir la veille", #selector(stopClicked)))
        } else {
            let durations: [(String, TimeInterval?)] = [
                ("1 heure", 3600), ("2 heures", 7200), ("4 heures", 14400), ("8 heures", 28800), ("Sans limite", nil),
            ]
            let header = NSMenuItem(title: "Mode sac à dos", action: nil, keyEquivalent: "")
            header.isEnabled = false
            menu.addItem(header)
            for (title, duration) in durations {
                let entry = item(title, #selector(durationClicked(_:)))
                entry.representedObject = duration
                entry.indentationLevel = 1
                menu.addItem(entry)
            }
        }

        menu.addItem(.separator())
        let guardInfo = NSMenuItem(
            title: "Veille rétablie sous \(batteryFloorPercent) % de batterie ou si le Mac chauffe",
            action: nil, keyEquivalent: "")
        guardInfo.isEnabled = false
        menu.addItem(guardInfo)
        let login = item("Ouvrir à la connexion", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quitter Backpack", #selector(quitClicked)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    private func statusText() -> String {
        guard active else { return "Veille normale" }
        guard let deadline else { return "Mode sac à dos, sans limite" }
        let minutes = max(0, Int(deadline.timeIntervalSinceNow / 60))
        let remaining = minutes >= 60 ? "\(minutes / 60) h \(String(format: "%02d", minutes % 60))" : "\(minutes) min"
        return "Mode sac à dos, encore \(remaining)"
    }

    @objc private func durationClicked(_ sender: NSMenuItem) {
        activate(for: sender.representedObject as? TimeInterval)
    }

    @objc private func stopClicked() { deactivate() }

    @objc private func quitClicked() { NSApp.terminate(nil) }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Impossible de changer l'ouverture à la connexion"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private func refreshIcon() {
        let symbol = active ? "backpack.fill" : "moon.zzz"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: active ? "Mode sac à dos" : "Veille normale")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    // MARK: - Messages

    private func showMissingRuleAlert() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Backpack ne peut pas couper la veille"
        alert.informativeText = """
            La règle qui autorise « pmset disablesleep » sans mot de passe n'est pas installée. \
            Lance une fois install-sudoers.sh, dans le dossier du projet.
            """
        alert.runModal()
    }

    private func requestNotificationPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in }
    }

    private func notify(_ text: String) {
        let content = UNMutableNotificationContent()
        content.title = "Backpack"
        content.body = text
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
