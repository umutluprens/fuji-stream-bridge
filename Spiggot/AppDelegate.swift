//
//  AppDelegate.swift
//  Spiggot
//
//  Main application delegate with menu bar UI
//

import Cocoa
import ServiceManagement

@main
class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    
    private var statusItem: NSStatusItem!
    private var cameraCapture: CameraCapture?
    private var settingsWindowController: SettingsWindowController?
    private var frameCountMenuItem: NSMenuItem!
    private var statusMenuItem: NSMenuItem!
    private var startStopMenuItem: NSMenuItem!
    private var autofocusMenuItem: NSMenuItem!
    private var autofocusHoldMenuItem: NSMenuItem!
    private var autofocusHoldPresetItems: [NSMenuItem] = []
    private var startAtLoginMenuItem: NSMenuItem!
    private var syphonOutputMenuItem: NSMenuItem!
    private var obsOutputMenuItem: NSMenuItem!
    private var autoStartOnSyphonClientMenuItem: NSMenuItem!
    private var autoStopWhenNoSyphonClientsMenuItem: NSMenuItem!
    private var pendingAutoStopWorkItem: DispatchWorkItem?
    private var aboutWindow: NSWindow?
    private var licensesTextView: NSTextView?
    private var languageMenuItem: NSMenuItem!
    private var helpMenuItem: NSMenuItem!
    private var aboutMenuItem: NSMenuItem!
    private var quitMenuItem: NSMenuItem!
    private var currentRawStatus = "Idle"
    private var currentFrameCount = 0
    private let isSmokeTest = ProcessInfo.processInfo.arguments.contains("--smoke-test")

    private enum AppLanguage: String {
        case tr
        case en
    }

    private enum DefaultsKeys {
        static let autoStartOnSyphonClient = "AutoStartOnSyphonClient"
        static let autoStopWhenNoSyphonClients = "AutoStopWhenNoSyphonClients"
        static let appLanguage = "AppLanguage"
    }

    private var appLanguage: AppLanguage {
        get {
            if let stored = UserDefaults.standard.string(forKey: DefaultsKeys.appLanguage),
               let language = AppLanguage(rawValue: stored) {
                return language
            }
            return Locale.preferredLanguages.first?.lowercased().hasPrefix("tr") == true ? .tr : .en
        }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: DefaultsKeys.appLanguage) }
    }

    private enum SyphonAutoStopTiming {
        static let graceSeconds: TimeInterval = 3.0
    }

    private var autoStartOnSyphonClientEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: DefaultsKeys.autoStartOnSyphonClient) }
        set { UserDefaults.standard.set(newValue, forKey: DefaultsKeys.autoStartOnSyphonClient) }
    }

    private var autoStopWhenNoSyphonClientsEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: DefaultsKeys.autoStopWhenNoSyphonClients) }
        set { UserDefaults.standard.set(newValue, forKey: DefaultsKeys.autoStopWhenNoSyphonClients) }
    }
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        installMinimalMainMenu()

        // Create status bar item
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        
        if let button = statusItem.button {
            if let image = NSImage(named: "MenuBarIcon") {
                button.image = image
            } else {
                button.image = NSImage(systemSymbolName: "camera", accessibilityDescription: "Camera")
            }

            button.image?.isTemplate = true
        }
        
        let menu = NSMenu()

        statusMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)

        frameCountMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        frameCountMenuItem.isEnabled = false
        menu.addItem(frameCountMenuItem)

        menu.addItem(NSMenuItem.separator())

        startStopMenuItem = NSMenuItem(title: "", action: #selector(toggleCapture), keyEquivalent: "s")
        startStopMenuItem.target = self
        menu.addItem(startStopMenuItem)

        syphonOutputMenuItem = NSMenuItem(
            title: "",
            action: #selector(toggleSyphonOutput),
            keyEquivalent: ""
        )
        syphonOutputMenuItem.target = self
        menu.addItem(syphonOutputMenuItem)

        obsOutputMenuItem = NSMenuItem(
            title: "",
            action: #selector(toggleOBSOutput),
            keyEquivalent: ""
        )
        obsOutputMenuItem.target = self
        menu.addItem(obsOutputMenuItem)

        autofocusMenuItem = NSMenuItem(title: "", action: #selector(refocusAutofocus), keyEquivalent: "f")
        autofocusMenuItem.keyEquivalentModifierMask = [.command, .shift]
        autofocusMenuItem.target = self
        menu.addItem(autofocusMenuItem)

        menu.addItem(NSMenuItem.separator())

        languageMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        languageMenuItem.submenu = makeLanguageMenu()
        menu.addItem(languageMenuItem)

        helpMenuItem = NSMenuItem(title: "", action: #selector(showConnectionHelp), keyEquivalent: "?")
        helpMenuItem.target = self
        menu.addItem(helpMenuItem)

        aboutMenuItem = NSMenuItem(title: "", action: #selector(showAbout(_:)), keyEquivalent: "")
        aboutMenuItem.target = self
        menu.addItem(aboutMenuItem)

        menu.addItem(NSMenuItem.separator())

        quitMenuItem = NSMenuItem(title: "", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitMenuItem)

        statusItem.menu = menu

        // Initialize camera capture
        cameraCapture = CameraCapture()

        if cameraCapture == nil {
            currentRawStatus = "Metal init failed"
        }

        syphonOutputMenuItem.state = (cameraCapture?.syphonOutputEnabled ?? true) ? .on : .off
        obsOutputMenuItem.state = (cameraCapture?.obsOutputEnabled ?? false) ? .on : .off

        cameraCapture?.onStatusUpdate = { [weak self] status in
            DispatchQueue.main.async {
                self?.currentRawStatus = status
                self?.refreshLocalizedUI()
                if status.hasPrefix("OBS Virtual Camera unavailable") {
                    self?.obsOutputMenuItem.state = (self?.cameraCapture?.obsOutputEnabled ?? false) ? .on : .off
                }
            }
        }
        
        cameraCapture?.onFrameCount = { [weak self] count in
            DispatchQueue.main.async {
                self?.currentFrameCount = count
                self?.refreshLocalizedUI()
                if self?.isSmokeTest == true, count >= 10 {
                    NSLog("[FujiStreamBridgeSmokeTest] PASS frames=%d", count)
                    NSApp.terminate(nil)
                }
            }
        }

        cameraCapture?.onSyphonHasClientsChanged = { [weak self] hasClients in
            self?.handleSyphonClientsChanged(hasClients: hasClients)
        }

        refreshLocalizedUI()

        if isSmokeTest {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                let started = self?.startCaptureIfNeeded(source: "smoke-test") ?? false
                NSLog("[FujiStreamBridgeSmokeTest] start=%@", started ? "true" : "false")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 20.0) { [weak self] in
                NSLog(
                    "[FujiStreamBridgeSmokeTest] TIMEOUT frames=%d status=%@",
                    self?.currentFrameCount ?? 0,
                    self?.currentRawStatus ?? "unknown"
                )
                NSApp.terminate(nil)
            }
        }
    }

    private func text(_ tr: String, _ en: String) -> String {
        appLanguage == .tr ? tr : en
    }

    private func makeLanguageMenu() -> NSMenu {
        let menu = NSMenu()
        let turkish = NSMenuItem(title: "Türkçe", action: #selector(changeLanguage(_:)), keyEquivalent: "")
        turkish.target = self
        turkish.representedObject = AppLanguage.tr.rawValue
        menu.addItem(turkish)

        let english = NSMenuItem(title: "English", action: #selector(changeLanguage(_:)), keyEquivalent: "")
        english.target = self
        english.representedObject = AppLanguage.en.rawValue
        menu.addItem(english)
        return menu
    }

    @objc private func changeLanguage(_ sender: NSMenuItem) {
        guard let rawValue = sender.representedObject as? String,
              let language = AppLanguage(rawValue: rawValue) else { return }
        appLanguage = language
        aboutWindow?.close()
        aboutWindow = nil
        installMinimalMainMenu()
        refreshLocalizedUI()
    }

    private func refreshLocalizedUI() {
        guard statusMenuItem != nil else { return }

        statusMenuItem.title = "\(text("Durum", "Status")): \(localizedStatus(currentRawStatus))"
        frameCountMenuItem.title = "\(text("Kare", "Frames")): \(currentFrameCount)"
        startStopMenuItem.title = cameraCapture?.isRunning == true
            ? text("Kamerayı Durdur", "Stop Camera")
            : text("Kamerayı Başlat", "Start Camera")
        syphonOutputMenuItem.title = text("Yayın Çıkışı (OBS / Syphon)", "Streaming Output (OBS / Syphon)")
        obsOutputMenuItem.title = text("Webcam Çıkışı (OBS Virtual Camera)", "Webcam Output (OBS Virtual Camera)")
        autofocusMenuItem.title = text("Yeniden Odakla", "Refocus")
        languageMenuItem.title = text("Dil", "Language")
        helpMenuItem.title = text("Bağlantı Yardımı…", "Connection Help…")
        aboutMenuItem.title = text("Fuji Stream Bridge Hakkında…", "About Fuji Stream Bridge…")
        quitMenuItem.title = text("Çıkış", "Quit")

        for item in languageMenuItem.submenu?.items ?? [] {
            let selected = (item.representedObject as? String) == appLanguage.rawValue
            item.state = selected ? .on : .off
        }
    }

    private func localizedStatus(_ raw: String) -> String {
        guard appLanguage == .tr else { return raw }

        let exact: [String: String] = [
            "Idle": "Hazır",
            "Running": "Çalışıyor",
            "Stopped": "Durduruldu",
            "Camera initialized": "Kamera hazır",
            "No cameras detected": "Kamera bulunamadı",
            "Refocusing…": "Yeniden odaklanıyor…",
            "Autofocus triggered": "Otomatik odaklama çalıştırıldı",
            "Syphon server could not be created": "OBS yayın çıkışı oluşturulamadı",
            "Failed to create gphoto2 context": "USB kamera bağlantısı başlatılamadı",
            "Metal init failed": "Görüntü motoru başlatılamadı",
        ]
        if let translated = exact[raw] { return translated }

        if raw.hasPrefix("Camera busy (USB claimed). Retrying") {
            return raw.replacingOccurrences(of: "Camera busy (USB claimed). Retrying", with: "Kamera meşgul; bağlantı yeniden deneniyor")
        }
        if raw.hasPrefix("OBS Virtual Camera unavailable") {
            return "OBS sanal kamerası kullanılamıyor. OBS Studio’yu bir kez açıp Sanal Kamera’yı etkinleştirin."
        }
        if raw.hasPrefix("Failed to initialize camera") {
            return "Kamera başlatılamadı. Eski Fujifilm Webcam uygulamasını kapatın ve USB kablosunu yeniden takın."
        }
        if raw.hasPrefix("Multiple cameras detected") || raw.hasPrefix("Selected camera not found") {
            return "Bağlı kamera otomatik olarak seçilemedi."
        }
        return raw
    }

    @objc private func showConnectionHelp() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = text("USB‑C Bağlantısı", "USB‑C Connection")
        alert.informativeText = text(
            "1. X‑S10’u fotoğraf/STILL moduna ve Drive S (Tek Kare) ayarına alın; video/Movie modu seçili olmasın.\n2. USB TETHER SHOOTING AUTO ve AF‑S seçili olsun.\n3. Veri aktarabilen bir USB‑C kabloyla bağlayın.\n4. Eski FUJIFILM X Webcam uygulamasını kapatın veya kaldırın.\n5. Kamerayı açın ve ‘Kamerayı Başlat’a basın.\n6. OBS’de Syphon Client kaynağından ‘Fuji Stream Bridge’i seçin.\n7. Doğrudan webcam için OBS’de Virtual Camera’yı ilk kurulumda bir kez başlatıp durdurun; sonra OBS’yi kapatıp buradaki Webcam Çıkışı’nı açın.",
            "1. Set the X‑S10 to still-photo/STILL mode and Drive S (Single Frame); do not select Movie mode.\n2. Select USB TETHER SHOOTING AUTO and AF‑S.\n3. Connect with a USB‑C cable that supports data.\n4. Quit or remove the old FUJIFILM X Webcam app.\n5. Turn on the camera and choose ‘Start Camera’.\n6. In OBS, select ‘Fuji Stream Bridge’ as a Syphon Client source.\n7. For direct webcam use, start and stop OBS Virtual Camera once during setup; then quit OBS and enable Webcam Output here."
        )
        alert.addButton(withTitle: text("Tamam", "OK"))
        alert.runModal()
    }

    private func installMinimalMainMenu() {
        // Status-item apps can still trigger AppKit warnings if the app menu exists
        // but isn't actually attached to the main menu. Provide a tiny, valid main
        // menu to keep the menu system internally consistent.
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Fuji Stream Bridge"

        let mainMenu = NSMenu(title: "Main Menu")
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: appName)
        appMenuItem.submenu = appMenu

        let aboutItem = NSMenuItem(title: text("\(appName) Hakkında…", "About \(appName)…"), action: #selector(showAbout(_:)), keyEquivalent: "")
        aboutItem.target = self
        appMenu.addItem(aboutItem)
        appMenu.addItem(.separator())
        appMenu.addItem(NSMenuItem(title: text("\(appName) Uygulamasından Çık", "Quit \(appName)"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        NSApp.mainMenu = mainMenu
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshLocalizedUI()
    }

    private func updateStartAtLoginMenuUI() {
        guard startAtLoginMenuItem != nil else { return }

        if #available(macOS 13.0, *) {
            let status = SMAppService.mainApp.status
            startAtLoginMenuItem.isEnabled = true

            switch status {
            case .enabled:
                startAtLoginMenuItem.state = .on
                startAtLoginMenuItem.toolTip = ""
            case .requiresApproval:
                startAtLoginMenuItem.state = .mixed
                startAtLoginMenuItem.toolTip = "Requires approval in System Settings → Login Items"
            case .notRegistered:
                startAtLoginMenuItem.state = .off
                startAtLoginMenuItem.toolTip = ""
            case .notFound:
                startAtLoginMenuItem.state = .off
                startAtLoginMenuItem.toolTip = "Unable to locate app for login item registration"
            @unknown default:
                startAtLoginMenuItem.state = .off
                startAtLoginMenuItem.toolTip = ""
            }
        } else {
            startAtLoginMenuItem.state = .off
            startAtLoginMenuItem.isEnabled = true
            startAtLoginMenuItem.toolTip = "Start at Login requires macOS 13+"
        }
    }

    @objc private func toggleStartAtLogin() {
        guard #available(macOS 13.0, *) else {
            statusMenuItem.title = "Status: Start at Login requires macOS 13+"
            NSSound.beep()
            return
        }

        do {
            let service = SMAppService.mainApp
            switch service.status {
            case .enabled:
                try service.unregister()
            case .notRegistered, .requiresApproval, .notFound:
                try service.register()
            @unknown default:
                try service.register()
            }
        } catch {
            statusMenuItem.title = "Status: Failed to update Start at Login"
        }

        updateStartAtLoginMenuUI()

        if SMAppService.mainApp.status == .requiresApproval {
            statusMenuItem.title = "Status: Approve Start at Login in Settings"
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    private func makeAutofocusHoldMenu() -> NSMenu {
        let submenu = NSMenu()

        func addPreset(_ seconds: Int) {
            let title = "\(seconds)s"
            let item = NSMenuItem(title: title, action: #selector(setAutofocusHoldPreset(_:)), keyEquivalent: "")
            item.target = self
            item.tag = seconds
            submenu.addItem(item)
            autofocusHoldPresetItems.append(item)
        }

        [3, 5, 10, 15, 20].forEach(addPreset)

        submenu.addItem(.separator())

        let custom = NSMenuItem(title: "Custom…", action: #selector(setAutofocusHoldCustom(_:)), keyEquivalent: "")
        custom.target = self
        submenu.addItem(custom)

        return submenu
    }

    private func updateAutofocusHoldMenuUI() {
        guard let capture = cameraCapture else { return }

        let seconds = capture.autofocusHoldSeconds
        let rounded = Int(seconds.rounded())
        autofocusHoldMenuItem.title = "Autofocus Hold (\(rounded)s)"

        // Mark the nearest matching preset if we're effectively on it.
        let tolerance: TimeInterval = 0.05
        for item in autofocusHoldPresetItems {
            let preset = TimeInterval(item.tag)
            item.state = abs(seconds - preset) <= tolerance ? .on : .off
        }
    }

    @objc private func setAutofocusHoldPreset(_ sender: NSMenuItem) {
        guard let capture = cameraCapture else { return }
        capture.autofocusHoldSeconds = TimeInterval(sender.tag)
        updateAutofocusHoldMenuUI()
    }

    @objc private func setAutofocusHoldCustom(_ sender: NSMenuItem) {
        guard let capture = cameraCapture else { return }

        let alert = NSAlert()
        alert.messageText = "Autofocus Hold Duration"
        alert.informativeText = "Enter the number of seconds to keep autofocus engaged before releasing."
        alert.alertStyle = .informational

        let field = NSTextField(string: String(format: "%.1f", capture.autofocusHoldSeconds))
        field.placeholderString = "Seconds"
        field.alignment = .right
        field.frame = NSRect(x: 0, y: 0, width: 120, height: 24)
        alert.accessoryView = field

        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }

        let raw = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Double(raw) {
            capture.autofocusHoldSeconds = value
            updateAutofocusHoldMenuUI()
        } else {
            capture.onStatusUpdate?("Invalid autofocus hold duration")
        }
    }

    @objc func refocusAutofocus() {
        guard let capture = cameraCapture else { return }

        capture.onStatusUpdate?("Refocusing…")

        DispatchQueue.global(qos: .userInitiated).async {
            let result = capture.triggerAutofocus()
            switch result {
            case .success:
                capture.onStatusUpdate?("Autofocus triggered")
            case .failure(let error):
                capture.onStatusUpdate?(error.localizedDescription)
            }
        }
    }

    @objc func showAbout(_ sender: Any?) {
        if aboutWindow == nil {
            aboutWindow = makeAboutWindow()
        }

        aboutWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func makeAboutWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 520),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = text("Fuji Stream Bridge Hakkında", "About Fuji Stream Bridge")
        window.isReleasedWhenClosed = false
        window.center()

        let contentView = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 520))
        window.contentView = contentView

        let tabView = NSTabView(frame: contentView.bounds.insetBy(dx: 16, dy: 16))
        tabView.autoresizingMask = [.width, .height]

        // About tab
        let aboutTab = NSTabViewItem(identifier: "about")
        aboutTab.label = text("Hakkında", "About")
        aboutTab.view = makeAboutTabView()

        // Licenses tab
        let licensesTab = NSTabViewItem(identifier: "licenses")
        licensesTab.label = text("Lisanslar", "Licenses")
        licensesTab.view = makeLicensesTabView()

        tabView.addTabViewItem(aboutTab)
        tabView.addTabViewItem(licensesTab)

        contentView.addSubview(tabView)

        return window
    }

    private func makeAboutTabView() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        view.autoresizingMask = [.width, .height]

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.image = NSApp.applicationIconImage
        iconView.imageScaling = .scaleProportionallyUpOrDown

        let nameField = NSTextField(labelWithString: Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Fuji Stream Bridge")
        nameField.translatesAutoresizingMaskIntoConstraints = false
        nameField.font = NSFont.systemFont(ofSize: 20, weight: .semibold)

        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        let buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        let versionString: String
        if let shortVersion, let buildVersion {
            versionString = "\(text("Sürüm", "Version")) \(shortVersion) (\(buildVersion))"
        } else if let shortVersion {
            versionString = "\(text("Sürüm", "Version")) \(shortVersion)"
        } else {
            versionString = ""
        }

        let versionField = NSTextField(labelWithString: versionString)
        versionField.translatesAutoresizingMaskIntoConstraints = false
        versionField.textColor = .secondaryLabelColor

        let copyrightField = NSTextField(labelWithString: "Fuji Stream Bridge • Spiggot temel alınmıştır (BSD-2-Clause)")
        copyrightField.translatesAutoresizingMaskIntoConstraints = false
        copyrightField.textColor = .secondaryLabelColor

        let hintField = NSTextField(wrappingLabelWithString: text(
            "Açık kaynak lisansları ve bildirimleri Lisanslar sekmesinde bulabilirsiniz.",
            "Open-source licenses and notices are available in the Licenses tab."
        ))
        hintField.translatesAutoresizingMaskIntoConstraints = false
        hintField.textColor = .secondaryLabelColor

        view.addSubview(iconView)
        view.addSubview(nameField)
        view.addSubview(versionField)
        view.addSubview(copyrightField)
        view.addSubview(hintField)

        NSLayoutConstraint.activate([
            iconView.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
            iconView.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 96),
            iconView.heightAnchor.constraint(equalToConstant: 96),

            nameField.topAnchor.constraint(equalTo: iconView.bottomAnchor, constant: 16),
            nameField.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            versionField.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 6),
            versionField.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            copyrightField.topAnchor.constraint(equalTo: versionField.bottomAnchor, constant: 6),
            copyrightField.centerXAnchor.constraint(equalTo: view.centerXAnchor),

            hintField.topAnchor.constraint(equalTo: copyrightField.bottomAnchor, constant: 18),
            hintField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 24),
            hintField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -24),
        ])

        return view
    }

    private func makeLicensesTabView() -> NSView {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 10, height: 10))
        view.autoresizingMask = [.width, .height]

        // Use the system helper to create a correctly-configured scroll + text view
        // so we don't end up with a zero-sized document view.
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.width, .height]

        guard let textView = scrollView.documentView as? NSTextView else {
            return view
        }

        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = true
        textView.backgroundColor = .textBackgroundColor
        textView.textColor = .labelColor
        textView.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        textView.textContainerInset = NSSize(width: 8, height: 8)
        textView.textContainer?.widthTracksTextView = true
        textView.string = loadLicensesText()

        licensesTextView = textView
        view.addSubview(scrollView)
        return view
    }

    private func loadLicensesText() -> String {
        var parts: [String] = []

        if let url = Bundle.main.url(forResource: "Licenses", withExtension: "txt") {
            do {
                parts.append(try String(contentsOf: url, encoding: .utf8))
            } catch {
                parts.append("Failed to load Licenses.txt from the app bundle: \(error)")
            }
        } else {
            parts.append("Licenses.txt is missing from the app bundle.\n\nThis build may be misconfigured.")
        }

        if let url = Bundle.main.url(forResource: "LGPL-2.1", withExtension: "txt") {
            do {
                parts.append("\n\n===========================\nGNU LGPL v2.1 (full text)\n===========================\n")
                parts.append(try String(contentsOf: url, encoding: .utf8))
            } catch {
                parts.append("\n\nFailed to load LGPL-2.1.txt from the app bundle: \(error)")
            }
        }

        if let url = Bundle.main.url(forResource: "GPL-3", withExtension: "txt") {
            do {
                parts.append("\n\n===========================\nGNU GPL v3 (full text)\n===========================\n")
                parts.append(try String(contentsOf: url, encoding: .utf8))
            } catch {
                parts.append("\n\nFailed to load GPL-3.txt from the app bundle: \(error)")
            }
        }

        return parts.joined(separator: "\n")
    }

    @objc func openSettings() {
        guard let capture = cameraCapture else { return }

        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController(cameraCapture: capture)
        }

        settingsWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    @objc func toggleCapture() {
        guard let capture = cameraCapture else { return }
        
        if capture.isRunning {
            stopCaptureNow(source: "manual")
        } else {
            _ = startCaptureIfNeeded(source: "manual")
        }

        // Keep the menu bar icon consistent (SVG-derived template image).
        if let button = statusItem.button {
            button.image = NSImage(named: "MenuBarIcon") ?? button.image
            button.image?.isTemplate = true
        }
    }

    private func startCaptureIfNeeded(source: String) -> Bool {
        guard let capture = cameraCapture else { return false }
        guard !capture.isRunning else { return false }

        if capture.start() {
            currentRawStatus = "Running"
            refreshLocalizedUI()

            if let button = statusItem.button {
                button.image = NSImage(named: "MenuBarIcon") ?? button.image
                button.image?.isTemplate = true
            }

            pendingAutoStopWorkItem?.cancel()
            pendingAutoStopWorkItem = nil

            return true
        }

        // If start failed, keep UI in a sensible state.
        currentRawStatus = "Idle"
        refreshLocalizedUI()
        return false
    }

    private func stopCaptureNow(source: String) {
        guard let capture = cameraCapture else { return }
        guard capture.isRunning else { return }

        capture.stop()
        currentRawStatus = "Stopped"
        refreshLocalizedUI()

        pendingAutoStopWorkItem?.cancel()
        pendingAutoStopWorkItem = nil
    }

    private func scheduleAutoStopIfNeeded() {
        guard autoStopWhenNoSyphonClientsEnabled else { return }
        guard let capture = cameraCapture, capture.isRunning else { return }
        guard pendingAutoStopWorkItem == nil else { return }

        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            // Only stop if we still have no clients.
            guard (self.cameraCapture?.isRunning ?? false) else { return }
            guard let hasClients = self.cameraCapture?.syphonHasClientsForUI(), hasClients == false else { return }
            self.stopCaptureNow(source: "auto")
        }

        pendingAutoStopWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + SyphonAutoStopTiming.graceSeconds, execute: work)
    }

    private func handleSyphonClientsChanged(hasClients: Bool) {
        if hasClients {
            pendingAutoStopWorkItem?.cancel()
            pendingAutoStopWorkItem = nil

            guard autoStartOnSyphonClientEnabled else { return }
            _ = startCaptureIfNeeded(source: "syphon")
        } else {
            scheduleAutoStopIfNeeded()
        }
    }

    @objc private func toggleSyphonOutput() {
        guard let cameraCapture else { return }
        let newValue = !cameraCapture.syphonOutputEnabled
        cameraCapture.syphonOutputEnabled = newValue
        syphonOutputMenuItem.state = newValue ? .on : .off
    }

    @objc private func toggleOBSOutput() {
        guard let cameraCapture else { return }
        let newValue = !cameraCapture.obsOutputEnabled
        let result = cameraCapture.setOBSOutputEnabled(newValue)
        obsOutputMenuItem.state = cameraCapture.obsOutputEnabled ? .on : .off

        if case .failure(let error) = result {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = text("OBS Sanal Kamerası Kullanılamıyor", "OBS Virtual Camera Unavailable")
            alert.informativeText = text(
                "Webcam çıkışı için ücretsiz OBS Studio’yu yükleyin, bir kez açın ve Virtual Camera özelliğini etkinleştirin.",
                "For webcam output, install free OBS Studio, run it once, and enable Virtual Camera."
            ) + "\n\n" + error.description
            alert.addButton(withTitle: text("Tamam", "OK"))
            alert.runModal()
        }
    }

    @objc private func toggleAutoStartOnSyphonClient() {
        autoStartOnSyphonClientEnabled.toggle()
        autoStartOnSyphonClientMenuItem.state = autoStartOnSyphonClientEnabled ? .on : .off

        // If enabled while a client is already connected, start immediately.
        if autoStartOnSyphonClientEnabled,
           let hasClients = cameraCapture?.syphonHasClientsForUI(),
           hasClients {
            _ = startCaptureIfNeeded(source: "syphon")
        }
    }

    @objc private func toggleAutoStopWhenNoSyphonClients() {
        autoStopWhenNoSyphonClientsEnabled.toggle()
        autoStopWhenNoSyphonClientsMenuItem.state = autoStopWhenNoSyphonClientsEnabled ? .on : .off

        if autoStopWhenNoSyphonClientsEnabled,
           let hasClients = cameraCapture?.syphonHasClientsForUI(),
           hasClients == false {
            scheduleAutoStopIfNeeded()
        } else if !autoStopWhenNoSyphonClientsEnabled {
            pendingAutoStopWorkItem?.cancel()
            pendingAutoStopWorkItem = nil
        }
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        cameraCapture?.stop()
    }
    
    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }
}
