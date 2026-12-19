// Backpack : garde le Mac éveillé capot fermé dans le sac à dos, le temps qu'un agent IA
// travaille, depuis la barre des menus.
//
// macOS endort un portable dont on ferme le capot, quoi que disent les assertions de
// `caffeinate` ou d'Amphetamine. Le seul levier est `pmset -a disablesleep 1`, qui coupe
// toute mise en veille et demande root : une règle sudoers (install-sudoers.sh) autorise
// cette commande seule, sans mot de passe.
//
// Le mode sac à dos est un interrupteur, sans durée. Garde-fous, parce qu'un Mac qui ne dort
// plus chauffe dans un sac :
// - veille rétablie sous un seuil de batterie, ou si le Mac chauffe ;
// - veille rétablie à la fermeture de l'app, et au lancement si un plantage l'a laissée coupée.
//
// Pendant la session, le profil batterie passe en mode économie d'énergie (`pmset -b
// powermode 1`) : sur une M5 Max, la puce est alors plafonnée vers 13 W au lieu de 40 à 65 W
// sous forte charge, donc chauffe bien moins dans le sac. Le mode d'avant est gardé dans les
// préférences, pour être remis même après un plantage.
//
// Capot fermé, l'écran ne s'éteint pas forcément tout seul quand la veille est coupée : au
// test, le journal de `pmset` n'a noté aucune extinction. Backpack l'éteint donc lui-même
// (`pmset displaysleepnow`, sans root) dès que le capot se ferme, et le revérifie à chaque
// contrôle. Il verrouille aussi la session à la fermeture, sans dépendre du réglage « exiger le
// mot de passe » de macOS.
import AppKit
import IOKit
import IOKit.ps
import ServiceManagement
import UserNotifications

let pmsetPath = "/usr/bin/pmset"
let batteryFloorPercent = 20
let checkInterval: TimeInterval = 30
let lowPowerMode = 1
let savedPowerModeKey = "savedBatteryPowerMode"
/// kIOPMMessageClamshellStateChange, que Swift n'importe pas : iokit_family_msg(sub_iokit_powermanagement, 0x100).
let clamshellStateChangeMessage: UInt32 = 0xE003_4100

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

    /// Capot fermé, lu sur IOPMrootDomain.
    static func isLidClosed() -> Bool {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return false }
        defer { IOObjectRelease(root) }
        let value = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)
        return value?.takeRetainedValue() as? Bool ?? false
    }

    /// Verrouille la session tout de suite, comme ⌃⌘Q, par une fonction privée de login.framework.
    /// Si elle disparaît d'une version de macOS, on s'en remet au réglage de macOS.
    static func lockScreen() {
        typealias LockFunction = @convention(c) () -> Int32
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_LAZY),
              let symbol = dlsym(handle, "SACLockScreenImmediate")
        else { return }
        _ = unsafeBitCast(symbol, to: LockFunction.self)()
    }

    static func turnDisplayOff() {
        _ = run(pmsetPath, ["displaysleepnow"])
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

/// Icône de la barre des menus. Le symbole sac à dos d'Apple passe pour une batterie à cette
/// taille : ce sac-là a ses poches latérales. Actif, il reprend l'icône de l'app, sac bleu dans
/// une pastille claire, pour que l'état se lise d'un coup d'œil.
enum MenuBarIcon {
    static let appBlue = NSColor(srgbRed: 70 / 255, green: 80 / 255, blue: 200 / 255, alpha: 1)

    static func image(active: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 24, height: 18), flipped: false) { _ in
            if active {
                NSGradient(
                    starting: NSColor(srgbRed: 250 / 255, green: 250 / 255, blue: 252 / 255, alpha: 1),
                    ending: NSColor(srgbRed: 222 / 255, green: 226 / 255, blue: 235 / 255, alpha: 1))!
                    .draw(in: NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 24, height: 18), xRadius: 5, yRadius: 5),
                          angle: -90)
                appBlue.set()
            } else {
                NSColor.black.set()
            }
            drawBackpack(filled: active, offsetX: 3)
            return true
        }
        // Coupé, l'icône suit la barre (blanche ou noire) ; active, elle garde sa couleur.
        image.isTemplate = !active
        image.accessibilityDescription = active ? "Mode sac à dos" : "Veille normale"
        return image
    }

    /// Tracé dans un carré de 18 pt : corps, poignée, poches latérales, poche avant.
    private static func drawBackpack(filled: Bool, offsetX: CGFloat) {
        func box(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
            NSBezierPath(roundedRect: NSRect(x: x + offsetX, y: y, width: w, height: h), xRadius: r, yRadius: r)
        }
        let body = box(4, 1.5, 10, 12, 3.5)
        let pocket = box(6.2, 3.2, 5.6, 4.2, 1.2)
        if filled {
            body.append(pocket)
            body.windingRule = .evenOdd
            body.fill()
        } else {
            body.lineWidth = 1.4
            body.stroke()
            pocket.lineWidth = 1.2
            pocket.stroke()
        }
        for x: CGFloat in [1.6, 14] {
            let side = box(x, 3, 2.4, 5.5, 1)
            if filled { side.fill() } else { side.lineWidth = 1.2; side.stroke() }
        }
        let handle = NSBezierPath()
        handle.appendArc(withCenter: NSPoint(x: 9 + offsetX, y: 13.5), radius: 2.2, startAngle: 0, endAngle: 180)
        handle.lineWidth = 1.4
        handle.stroke()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let menu = NSMenu()
    private var timer: Timer?
    private var signalSources: [DispatchSourceSignal] = []
    private var active = false
    private var lidNotificationPort: IONotificationPortRef?
    private var lidNotifier: io_object_t = 0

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
        watchLid()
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

    // MARK: - Capot

    /// Prévenu par IOKit à chaque ouverture ou fermeture du capot.
    private func watchLid() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0, let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        defer { IOObjectRelease(root) }
        lidNotificationPort = port
        IONotificationPortSetDispatchQueue(port, .main)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOServiceAddInterestNotification(port, root, "IOGeneralInterest", { context, _, message, argument in
            // Bit 0 de l'argument : capot fermé.
            guard let context, message == clamshellStateChangeMessage, Int(bitPattern: argument) & 1 == 1 else { return }
            Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue().lidClosed()
        }, context, &lidNotifier)
    }

    private func lidClosed() {
        guard active else { return }
        // Laisse macOS finir sa propre réaction à la fermeture avant d'éteindre.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard self?.active == true, Power.isLidClosed() else { return }
            Power.lockScreen()
            Power.turnDisplayOff()
        }
    }

    // MARK: - Activation

    private func activate() {
        guard Power.setSleepDisabled(true), Power.isSleepDisabled() else {
            showMissingRuleAlert()
            return
        }
        active = true
        enterLowPowerMode()
        requestNotificationPermission()
        refreshIcon()
    }

    private func deactivate(reason: String? = nil) {
        Power.setSleepDisabled(false)
        active = Power.isSleepDisabled()
        restorePowerMode()
        refreshIcon()
        if let reason { notify(reason) }
    }

    private func tick() {
        let real = Power.isSleepDisabled()
        if real != active {
            // Changé hors de l'app (pmset à la main, Amphetamine) : on suit l'état réel.
            active = real
            if !real { restorePowerMode() }
            refreshIcon()
        }
        guard active else { return }

        // Un réveil de l'écran capot fermé (notification, branchement) ne doit pas durer.
        if Power.isLidClosed() { Power.turnDisplayOff() }

        if let battery = Power.battery(), battery.onBattery, battery.percent <= batteryFloorPercent {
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
        let toggle = item("Mode sac à dos", #selector(toggleClicked))
        toggle.state = active ? .on : .off
        menu.addItem(toggle)
        if active && savedPowerMode != nil {
            let lowPower = NSMenuItem(title: "Économie d'énergie sur batterie", action: nil, keyEquivalent: "")
            lowPower.isEnabled = false
            lowPower.indentationLevel = 1
            menu.addItem(lowPower)
        }

        menu.addItem(.separator())
        let login = item("Ouvrir à la connexion", #selector(toggleLoginItem))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(item("Quitter Backpack", #selector(quitClicked)))
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    @objc private func toggleClicked() {
        if active { deactivate() } else { activate() }
    }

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
        statusItem.button?.image = MenuBarIcon.image(active: active)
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
