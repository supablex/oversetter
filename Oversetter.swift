import Carbon.HIToolbox
import Cocoa
import Security
import ServiceManagement

// MARK: - Model

enum Language: String {
    case norwegian = "NB"
    case turkish = "TR"

    var name: String { self == .norwegian ? "Norveççe" : "Türkçe" }
    var flag: String { self == .norwegian ? "🇳🇴" : "🇹🇷" }
    var other: Language { self == .norwegian ? .turkish : .norwegian }
}

enum Preferences {
    private static let defaults = UserDefaults.standard

    static var sourceLanguage: Language {
        get { Language(rawValue: defaults.string(forKey: "sourceLanguage") ?? "") ?? .norwegian }
        set { defaults.set(newValue.rawValue, forKey: "sourceLanguage") }
    }

    static var alwaysOnTop: Bool {
        get { defaults.object(forKey: "alwaysOnTop") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "alwaysOnTop") }
    }

    static var autoDetect: Bool {
        get { defaults.object(forKey: "autoDetect") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "autoDetect") }
    }
}

let characterLimit = 5_000

func formatNumber(_ value: Int) -> String {
    let formatter = NumberFormatter()
    formatter.numberStyle = .decimal
    formatter.locale = Locale(identifier: "tr_TR")
    return formatter.string(from: NSNumber(value: value)) ?? "\(value)"
}

// MARK: - Keychain

@MainActor
enum Keychain {
    private static let baseQuery: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "com.gurayyilmaz.oversetter",
        kSecAttrAccount as String: "deepl-api-key",
    ]
    /// Cached so the Keychain (and any access prompt) is hit once per launch instead of per translation.
    private static var cachedKey: String??

    static func read() -> String? {
        if let cachedKey { return cachedKey }
        let key = load()
        cachedKey = .some(key)
        return key
    }

    private static func load() -> String? {
        var query = baseQuery
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return key?.isEmpty == false ? key : nil
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        let saved = store(trimmed)
        if saved { cachedKey = .some(trimmed.isEmpty ? nil : trimmed) }
        return saved
    }

    private static func store(_ trimmed: String) -> Bool {
        guard !trimmed.isEmpty else {
            let status = SecItemDelete(baseQuery as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(trimmed.utf8)
        let status = SecItemUpdate(baseQuery as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = baseQuery
            add[kSecValueData as String] = data
            return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
        }
        return status == errSecSuccess
    }
}

// MARK: - DeepL

enum DeepLError: LocalizedError {
    case invalidKey, quotaExceeded, rateLimited, textTooLong, invalidResponse
    case server(Int)

    var errorDescription: String? {
        switch self {
        case .invalidKey: "API anahtarı geçersiz"
        case .quotaExceeded: "DeepL karakter kotası doldu"
        case .rateLimited: "Çok fazla istek, biraz bekleyin"
        case .textTooLong: "Metin çok uzun"
        case .invalidResponse: "DeepL yanıtı okunamadı"
        case .server(let code): "DeepL hatası (\(code))"
        }
    }
}

struct DeepLClient {
    let apiKey: String

    var isFreePlan: Bool { apiKey.hasSuffix(":fx") }

    private var baseURL: URL {
        URL(string: isFreePlan ? "https://api-free.deepl.com/v2/" : "https://api.deepl.com/v2/")!
    }

    struct Translation { let text: String; let detectedLanguage: String }

    func translate(_ text: String, from source: Language?, to target: Language) async throws -> Translation {
        var body: [String: Any] = ["text": [text], "target_lang": target.rawValue]
        if let source { body["source_lang"] = source.rawValue }
        let data = try await send("translate", body: body)
        struct Response: Decodable {
            struct Item: Decodable { let text: String; let detected_source_language: String? }
            let translations: [Item]
        }
        guard let item = try? JSONDecoder().decode(Response.self, from: data).translations.first else {
            throw DeepLError.invalidResponse
        }
        return Translation(text: item.text, detectedLanguage: item.detected_source_language ?? "")
    }

    func usage() async throws -> (used: Int, limit: Int) {
        let data = try await send("usage", body: nil)
        struct Usage: Decodable { let character_count: Int; let character_limit: Int }
        guard let usage = try? JSONDecoder().decode(Usage.self, from: data) else { throw DeepLError.invalidResponse }
        return (usage.character_count, usage.character_limit)
    }

    private func send(_ path: String, body: [String: Any]?) async throws -> Data {
        var request = URLRequest(url: baseURL.appendingPathComponent(path))
        request.timeoutInterval = 20
        request.setValue("DeepL-Auth-Key \(apiKey)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw DeepLError.invalidResponse }
        switch http.statusCode {
        case 200..<300: return data
        case 401, 403: throw DeepLError.invalidKey
        case 413: throw DeepLError.textTooLong
        case 429: throw DeepLError.rateLimited
        case 456: throw DeepLError.quotaExceeded
        default: throw DeepLError.server(http.statusCode)
        }
    }
}

// MARK: - Global hot key

final class GlobalHotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let action: () -> Void

    init?(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            Unmanaged<GlobalHotKey>.fromOpaque(userData).takeUnretainedValue().action()
            return noErr
        }
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        guard InstallEventHandler(GetApplicationEventTarget(), callback, 1, &spec, selfPointer, &handlerRef) == noErr else { return nil }
        let id = EventHotKeyID(signature: OSType(0x4F56_5354), id: 1)
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &hotKeyRef) == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

// MARK: - Views

final class TranslatorPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

final class PlaceholderTextView: NSTextView {
    var placeholder = "" { didSet { needsDisplay = true } }

    override var string: String { didSet { needsDisplay = true } }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let padding = textContainer?.lineFragmentPadding ?? 0
        let rect = bounds.insetBy(dx: textContainerInset.width + padding, dy: textContainerInset.height)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor,
        ]
        (placeholder as NSString).draw(in: rect, withAttributes: attributes)
    }
}

func makeTextArea(editable: Bool, placeholder: String) -> (container: NSView, textView: PlaceholderTextView) {
    let scroll = NSScrollView()
    scroll.hasVerticalScroller = true
    scroll.autohidesScrollers = true
    scroll.drawsBackground = false
    scroll.borderType = .noBorder

    let textView = PlaceholderTextView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
    textView.minSize = .zero
    textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
    textView.isVerticallyResizable = true
    textView.isHorizontallyResizable = false
    textView.autoresizingMask = [.width]
    textView.textContainer?.widthTracksTextView = true
    textView.textContainer?.containerSize = NSSize(width: 200, height: CGFloat.greatestFiniteMagnitude)
    textView.isEditable = editable
    textView.isSelectable = true
    textView.isRichText = false
    textView.importsGraphics = false
    textView.allowsUndo = editable
    textView.font = .systemFont(ofSize: 17)
    textView.textColor = .labelColor
    textView.drawsBackground = false
    textView.textContainerInset = NSSize(width: 8, height: 10)
    textView.isAutomaticQuoteSubstitutionEnabled = false
    textView.isAutomaticDashSubstitutionEnabled = false
    textView.isAutomaticTextReplacementEnabled = false
    textView.placeholder = placeholder
    textView.setAccessibilityPlaceholderValue(placeholder)
    scroll.documentView = textView

    let box = NSBox()
    box.boxType = .custom
    box.cornerRadius = 10
    box.borderWidth = 1
    box.borderColor = .separatorColor
    box.fillColor = .textBackgroundColor
    box.contentViewMargins = .zero
    box.contentView = scroll
    return (box, textView)
}

func symbolButton(_ symbol: String, label: String, target: AnyObject, action: Selector) -> NSButton {
    let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
    let button = NSButton(image: image, target: target, action: action)
    button.bezelStyle = .regularSquare
    button.isBordered = false
    button.imagePosition = .imageOnly
    button.contentTintColor = .secondaryLabelColor
    button.toolTip = label
    button.setAccessibilityLabel(label)
    return button
}

// MARK: - Settings

@MainActor
final class SettingsWindowController: NSWindowController {
    private let keyField = NSSecureTextField()
    private let infoLabel = NSTextField(labelWithString: "")
    private let loginCheckbox = NSButton(checkboxWithTitle: "Oturum açıldığında başlat", target: nil, action: nil)
    private let onTopCheckbox = NSButton(checkboxWithTitle: "Çeviri penceresini her zaman üstte tut", target: nil, action: nil)
    private let autoDetectCheckbox = NSButton(checkboxWithTitle: "Yazılan dili algıla ve yönü otomatik değiştir", target: nil, action: nil)
    private var verifyTask: Task<Void, Never>?

    var onKeySaved: (() -> Void)?
    var onAlwaysOnTopChanged: ((Bool) -> Void)?

    init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 260), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "Oversetter Ayarları"
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: window)
        buildContent()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildContent() {
        guard let window else { return }
        keyField.placeholderString = "xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx:fx"
        keyField.translatesAutoresizingMaskIntoConstraints = false
        keyField.widthAnchor.constraint(greaterThanOrEqualToConstant: 300).isActive = true

        let link = NSButton(title: "DeepL'den ücretsiz API anahtarı alın…", target: self, action: #selector(openDeepL(_:)))
        link.bezelStyle = .inline
        link.isBordered = false
        link.contentTintColor = .linkColor
        link.font = .systemFont(ofSize: NSFont.smallSystemFontSize)

        infoLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        infoLabel.textColor = .secondaryLabelColor
        infoLabel.preferredMaxLayoutWidth = 320
        infoLabel.lineBreakMode = .byWordWrapping
        infoLabel.maximumNumberOfLines = 2

        loginCheckbox.target = self
        loginCheckbox.action = #selector(toggleLaunchAtLogin(_:))
        onTopCheckbox.target = self
        onTopCheckbox.action = #selector(toggleAlwaysOnTop(_:))
        autoDetectCheckbox.target = self
        autoDetectCheckbox.action = #selector(toggleAutoDetect(_:))

        let keyTitle = NSTextField(labelWithString: "DeepL API anahtarı:")
        let generalTitle = NSTextField(labelWithString: "Genel:")
        let grid = NSGridView(views: [
            [keyTitle, keyField],
            [NSGridCell.emptyContentView, link],
            [NSGridCell.emptyContentView, infoLabel],
            [generalTitle, loginCheckbox],
            [NSGridCell.emptyContentView, onTopCheckbox],
            [NSGridCell.emptyContentView, autoDetectCheckbox],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowAlignment = .firstBaseline
        grid.columnSpacing = 8
        grid.rowSpacing = 6
        grid.row(at: 3).topPadding = 12

        let verify = NSButton(title: "Doğrula", target: self, action: #selector(verifyKey(_:)))
        let cancel = NSButton(title: "İptal", target: self, action: #selector(cancel(_:)))
        cancel.keyEquivalent = "\u{1b}"
        let save = NSButton(title: "Kaydet", target: self, action: #selector(save(_:)))
        save.keyEquivalent = "\r"
        let buttons = NSStackView(views: [verify, NSView(), cancel, save])
        buttons.orientation = .horizontal

        let root = NSStackView(views: [grid, buttons])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 20
        root.edgeInsets = NSEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalTo: grid.widthAnchor).isActive = true

        let content = NSView()
        content.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            root.topAnchor.constraint(equalTo: content.topAnchor),
            root.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        window.contentView = content
        window.setContentSize(content.fittingSize)
    }

    func present() {
        keyField.stringValue = Keychain.read() ?? ""
        onTopCheckbox.state = Preferences.alwaysOnTop ? .on : .off
        autoDetectCheckbox.state = Preferences.autoDetect ? .on : .off
        refreshLoginState()
        showInfo(keyField.stringValue.isEmpty ? "Anahtar macOS Anahtar Zinciri'nde güvenle saklanır." : planDescription(for: keyField.stringValue))
        activateApp()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(keyField)
    }

    private func planDescription(for key: String) -> String {
        DeepLClient(apiKey: key).isFreePlan ? "DeepL API Free anahtarı" : "DeepL API Pro anahtarı"
    }

    private func showInfo(_ text: String, isError: Bool = false) {
        infoLabel.stringValue = text
        infoLabel.textColor = isError ? .systemRed : .secondaryLabelColor
    }

    private func refreshLoginState() {
        loginCheckbox.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc private func openDeepL(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://www.deepl.com/pro-api")!)
    }

    @objc private func verifyKey(_ sender: Any?) {
        let key = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { showInfo("Önce bir API anahtarı girin.", isError: true); return }
        verifyTask?.cancel()
        showInfo("Doğrulanıyor…")
        verifyTask = Task { [weak self] in
            let client = DeepLClient(apiKey: key)
            do {
                let usage = try await client.usage()
                guard let self, !Task.isCancelled else { return }
                self.showInfo("\(self.planDescription(for: key)) · \(formatNumber(usage.used)) / \(formatNumber(usage.limit)) karakter kullanıldı")
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.showInfo(error.localizedDescription, isError: true)
            }
        }
    }

    @objc private func cancel(_ sender: Any?) {
        verifyTask?.cancel()
        close()
    }

    @objc private func save(_ sender: Any?) {
        verifyTask?.cancel()
        guard Keychain.save(keyField.stringValue) else {
            showInfo("Anahtar Anahtar Zinciri'ne kaydedilemedi.", isError: true)
            return
        }
        close()
        onKeySaved?()
    }

    @objc private func toggleAlwaysOnTop(_ sender: NSButton) {
        Preferences.alwaysOnTop = sender.state == .on
        onAlwaysOnTopChanged?(Preferences.alwaysOnTop)
    }

    @objc private func toggleAutoDetect(_ sender: NSButton) {
        Preferences.autoDetect = sender.state == .on
    }

    @objc private func toggleLaunchAtLogin(_ sender: NSButton) {
        do {
            if sender.state == .on {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            showInfo("Giriş öğesi ayarlanamadı: \(error.localizedDescription)", isError: true)
        }
        if SMAppService.mainApp.status == .requiresApproval {
            showInfo("Sistem Ayarları > Genel > Giriş Öğeleri bölümünden onay verin.")
            SMAppService.openSystemSettingsLoginItems()
        }
        refreshLoginState()
    }
}

@MainActor
func activateApp() {
    if #available(macOS 14.0, *) {
        NSApp.activate()
    } else {
        NSApp.activate(ignoringOtherApps: true)
    }
}

// MARK: - App

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSTextViewDelegate, NSWindowDelegate, NSMenuItemValidation {
    private var panel: TranslatorPanel!
    private var source: PlaceholderTextView!
    private var result: PlaceholderTextView!
    private let sourceLabel = NSTextField(labelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "")
    private let countLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let spinner = NSProgressIndicator()
    private var copyButton: NSButton!
    private var clearButton: NSButton!
    private var statusItem: NSStatusItem?
    private lazy var settings: SettingsWindowController = {
        let controller = SettingsWindowController()
        controller.onKeySaved = { [weak self] in self?.scheduleTranslation(after: 0) }
        controller.onAlwaysOnTopChanged = { [weak self] _ in self?.applyWindowLevel() }
        controller.window?.delegate = self
        return controller
    }()

    private var sourceLanguage = Preferences.sourceLanguage
    private var targetLanguage: Language { sourceLanguage.other }
    private var hasTranslation = false
    private var suppressTranslation = false
    private var translationTask: Task<Void, Never>?
    private var hotKey: GlobalHotKey?
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMainMenu()
        installStatusItem()
        buildPanel()
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()

        hotKey = GlobalHotKey(keyCode: kVK_ANSI_B, modifiers: optionKey) { [weak self] in
            MainActor.assumeIsolated { self?.toggleWindow() }
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self,
                  event.keyCode == UInt16(kVK_Escape),
                  event.window === self.panel,
                  NSApp.modalWindow == nil,
                  self.panel.attachedSheet == nil,
                  !self.source.hasMarkedText()
            else { return event }
            self.hideWindow()
            return nil
        }

        showWindow()
        if hotKey == nil { setStatus("⌥B kısayolu başka bir uygulama tarafından kullanılıyor", isError: true) }
        // Defer the Keychain read so the window is on screen before any access prompt appears.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            if Keychain.read() == nil { self?.settings.present() }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // MARK: Menus

    private func installMainMenu() {
        let mainMenu = NSMenu()

        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "Oversetter Hakkında", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Ayarlar…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        appMenu.addItem(.separator())
        let servicesItem = appMenu.addItem(withTitle: "Servisler", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Servisler")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Oversetter'ı Gizle", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        appMenu.addItem(withTitle: "Diğerlerini Gizle", action: #selector(NSApplication.hideOtherApplications(_:)), keyEquivalent: "h")
            .keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Tümünü Göster", action: #selector(NSApplication.unhideAllApplications(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Oversetter'dan Çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        addSubmenu(appMenu, to: mainMenu)

        let editMenu = NSMenu(title: "Düzenle")
        editMenu.addItem(withTitle: "Geri Al", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Yinele", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Kes", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Kopyala", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Yapıştır", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Yapıştır ve Stili Eşle", action: #selector(NSTextView.pasteAsPlainText(_:)), keyEquivalent: "V")
            .keyEquivalentModifierMask = [.command, .option]
        editMenu.addItem(withTitle: "Sil", action: #selector(NSText.delete(_:)), keyEquivalent: "")
        editMenu.addItem(withTitle: "Tümünü Seç", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        addSubmenu(editMenu, to: mainMenu)

        let translateMenu = NSMenu(title: "Çeviri")
        translateMenu.addItem(withTitle: "Şimdi Çevir", action: #selector(translateNow(_:)), keyEquivalent: "\r")
        translateMenu.addItem(withTitle: "Dilleri Değiştir", action: #selector(swapLanguages(_:)), keyEquivalent: "d")
        translateMenu.addItem(.separator())
        translateMenu.addItem(withTitle: "Çeviriyi Kopyala", action: #selector(copyTranslation(_:)), keyEquivalent: "C")
        translateMenu.addItem(withTitle: "Temizle", action: #selector(clearText(_:)), keyEquivalent: "k")
        addSubmenu(translateMenu, to: mainMenu)

        let windowMenu = NSMenu(title: "Pencere")
        windowMenu.addItem(withTitle: "Kapat", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Her Zaman Üstte", action: #selector(toggleAlwaysOnTop(_:)), keyEquivalent: "")
        windowMenu.addItem(.separator())
        windowMenu.addItem(withTitle: "Çeviri Penceresi", action: #selector(showWindowAction(_:)), keyEquivalent: "")
        addSubmenu(windowMenu, to: mainMenu)
        NSApp.windowsMenu = windowMenu

        NSApp.mainMenu = mainMenu
    }

    private func addSubmenu(_ submenu: NSMenu, to menu: NSMenu) {
        let item = NSMenuItem()
        item.submenu = submenu
        menu.addItem(item)
    }

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "character.bubble", accessibilityDescription: "Oversetter")
        let menu = NSMenu()
        let show = menu.addItem(withTitle: "Çeviri Penceresini Aç", action: #selector(showWindowAction(_:)), keyEquivalent: "b")
        show.keyEquivalentModifierMask = [.option]
        menu.addItem(withTitle: "Dilleri Değiştir", action: #selector(swapLanguages(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Ayarlar…", action: #selector(showSettings(_:)), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Oversetter'dan Çık", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.items.forEach { if $0.action != #selector(NSApplication.terminate(_:)) { $0.target = self } }
        item.menu = menu
        statusItem = item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copyTranslation(_:)):
            return hasTranslation
        case #selector(clearText(_:)), #selector(translateNow(_:)):
            return !source.string.isEmpty
        case #selector(toggleAlwaysOnTop(_:)):
            menuItem.state = Preferences.alwaysOnTop ? .on : .off
            return true
        default:
            return true
        }
    }

    // MARK: Window

    private func buildPanel() {
        panel = TranslatorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 340),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false)
        panel.title = "Oversetter"
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.hidesOnDeactivate = false
        panel.isFloatingPanel = true
        panel.becomesKeyOnlyIfNeeded = false
        panel.minSize = NSSize(width: 440, height: 260)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        applyWindowLevel()

        let background = NSVisualEffectView()
        background.material = .windowBackground
        background.blendingMode = .behindWindow
        background.state = .followsWindowActiveState
        panel.contentView = background

        let swap = symbolButton("arrow.left.arrow.right", label: "Dilleri değiştir (⌘D)", target: self, action: #selector(swapLanguages(_:)))
        swap.contentTintColor = .controlAccentColor
        let gear = symbolButton("gearshape", label: "Ayarlar (⌘,)", target: self, action: #selector(showSettings(_:)))
        for label in [sourceLabel, targetLabel] {
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.lineBreakMode = .byTruncatingTail
        }
        updateLanguageLabels()

        let header = NSStackView(views: [sourceLabel, swap, targetLabel, NSView(), gear])
        header.orientation = .horizontal
        header.spacing = 10

        let sourceArea = makeTextArea(editable: true, placeholder: "Çevrilecek metni yazın veya yapıştırın")
        let resultArea = makeTextArea(editable: false, placeholder: "Çeviri burada görünecek")
        source = sourceArea.textView
        result = resultArea.textView
        source.delegate = self

        clearButton = symbolButton("xmark.circle.fill", label: "Temizle (⌘K)", target: self, action: #selector(clearText(_:)))
        copyButton = symbolButton("doc.on.doc", label: "Çeviriyi kopyala (⇧⌘C)", target: self, action: #selector(copyTranslation(_:)))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isHidden = true
        for label in [countLabel, statusLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            label.textColor = .secondaryLabelColor
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }

        let sourceFooter = NSStackView(views: [countLabel, NSView(), clearButton])
        let resultFooter = NSStackView(views: [spinner, statusLabel, NSView(), copyButton])
        for footer in [sourceFooter, resultFooter] {
            footer.spacing = 6
            footer.heightAnchor.constraint(equalToConstant: 20).isActive = true
        }
        let sourceColumn = NSStackView(views: [sourceArea.container, sourceFooter])
        let resultColumn = NSStackView(views: [resultArea.container, resultFooter])
        for column in [sourceColumn, resultColumn] {
            column.orientation = .vertical
            column.spacing = 6
            column.alignment = .leading
            column.arrangedSubviews.forEach { $0.widthAnchor.constraint(equalTo: column.widthAnchor).isActive = true }
        }

        let columns = NSStackView(views: [sourceColumn, resultColumn])
        columns.orientation = .horizontal
        columns.distribution = .fillEqually
        columns.spacing = 12

        let footer = NSTextField(labelWithString: "DeepL ile desteklenir · ⌥B ile aç/kapat")
        footer.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        footer.textColor = .tertiaryLabelColor

        let root = NSStackView(views: [header, columns, footer])
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 10
        root.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        columns.widthAnchor.constraint(equalTo: root.widthAnchor).isActive = true
        background.addSubview(root)

        let titlebarGuide = panel.contentLayoutGuide as? NSLayoutGuide
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: background.leadingAnchor, constant: 16),
            root.trailingAnchor.constraint(equalTo: background.trailingAnchor, constant: -16),
            root.topAnchor.constraint(equalTo: titlebarGuide?.topAnchor ?? background.topAnchor, constant: 2),
            root.bottomAnchor.constraint(equalTo: background.bottomAnchor, constant: -12),
            sourceArea.container.heightAnchor.constraint(greaterThanOrEqualToConstant: 140),
        ])

        resetResult()
        updateCount()
        if !panel.setFrameUsingName("OversetterPanel") { panel.center() }
        panel.setFrameAutosaveName("OversetterPanel")
    }

    private func applyWindowLevel() {
        panel?.level = Preferences.alwaysOnTop ? .floating : .normal
    }

    /// The panel is non-activating: it takes keyboard focus without activating the app, so it can appear on top of
    /// other apps' full-screen Spaces and is not subject to macOS 14+ cooperative activation refusing the request.
    private func showWindow() {
        if NSApp.isHidden { NSApp.unhideWithoutActivation() }
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(source)
    }

    private func hideWindow() {
        panel.orderOut(nil)
        // When the app was never activated, focus already returns to the previous app; hiding is only needed otherwise.
        guard NSApp.isActive else { return }
        let otherWindowsVisible = NSApp.windows.contains { $0 !== panel && $0.isVisible && $0.styleMask.contains(.titled) }
        if !otherWindowsVisible { NSApp.hide(nil) }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === panel else { return true }
        hideWindow()
        return false
    }

    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) !== panel, panel.isVisible else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.panel.makeKeyAndOrderFront(nil)
            self.panel.makeFirstResponder(self.source)
        }
    }

    private func toggleWindow() {
        if panel.isVisible && panel.isKeyWindow { hideWindow() } else { showWindow() }
    }

    @objc private func showWindowAction(_ sender: Any?) { showWindow() }

    @objc private func toggleAlwaysOnTop(_ sender: Any?) {
        Preferences.alwaysOnTop.toggle()
        applyWindowLevel()
    }

    @objc func showSettings(_ sender: Any?) { settings.present() }

    // MARK: Text

    private func updateLanguageLabels() {
        sourceLabel.stringValue = "\(sourceLanguage.flag)  \(sourceLanguage.name)"
        targetLabel.stringValue = "\(targetLanguage.flag)  \(targetLanguage.name)"
    }

    private func updateCount() {
        let count = source.string.count
        countLabel.stringValue = "\(formatNumber(count)) / \(formatNumber(characterLimit))"
        countLabel.textColor = count >= characterLimit ? .systemOrange : .secondaryLabelColor
        clearButton.isHidden = source.string.isEmpty
    }

    private func setBusy(_ busy: Bool) {
        spinner.isHidden = !busy
        busy ? spinner.startAnimation(nil) : spinner.stopAnimation(nil)
    }

    private func setStatus(_ text: String, isError: Bool = false) {
        statusLabel.stringValue = text
        statusLabel.textColor = isError ? .systemRed : .secondaryLabelColor
        statusLabel.toolTip = isError ? text : nil
    }

    private func resetResult() {
        result.string = ""
        hasTranslation = false
        copyButton.isEnabled = false
        setStatus("Hazır")
    }

    private func showResult(_ text: String) {
        result.string = text
        hasTranslation = true
        copyButton.isEnabled = true
    }

    /// Programmatic replacement; the undo stack is reset because its ranges would no longer be valid.
    private func replaceSource(with text: String, translate: Bool) {
        suppressTranslation = !translate
        let range = NSRange(location: 0, length: (source.string as NSString).length)
        source.replaceCharacters(in: range, with: text)
        source.undoManager?.removeAllActions()
        source.didChangeText()
        suppressTranslation = false
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn range: NSRange, replacementString text: String?) -> Bool {
        guard textView === source, let text else { return true }
        let current = source.string as NSString
        let newCount = source.string.count - current.substring(with: range).count + text.count
        if newCount > characterLimit && newCount > source.string.count {
            NSSound.beep()
            setStatus("En fazla \(formatNumber(characterLimit)) karakter çevrilebilir", isError: true)
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        updateCount()
        if !suppressTranslation { scheduleTranslation() }
    }

    private func scheduleTranslation(after delay: TimeInterval = 0.45) {
        translationTask?.cancel()
        setBusy(false)
        guard !source.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            resetResult()
            return
        }
        translationTask = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard !Task.isCancelled else { return }
            await self?.performTranslation()
        }
    }

    private func performTranslation() async {
        let text = source.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let key = Keychain.read() else {
            setStatus("DeepL API anahtarı gerekli", isError: true)
            settings.present()
            return
        }
        let client = DeepLClient(apiKey: key)
        setBusy(true)
        setStatus("Çevriliyor…")
        do {
            var translation = try await client.translate(text, from: Preferences.autoDetect ? nil : sourceLanguage, to: targetLanguage)
            var note = "Çevrildi"
            // DeepL reports the detected language; if the user typed in the target language, flip the direction.
            if Preferences.autoDetect, translation.detectedLanguage == targetLanguage.rawValue, text.count >= 3 {
                guard !Task.isCancelled else { return }
                setSourceLanguage(targetLanguage)
                translation = try await client.translate(text, from: sourceLanguage, to: targetLanguage)
                note = "\(sourceLanguage.name) algılandı, yön değiştirildi"
            }
            guard !Task.isCancelled else { return }
            showResult(translation.text)
            setStatus(note)
        } catch {
            guard !Task.isCancelled else { return }
            setStatus(error.localizedDescription, isError: true)
        }
        setBusy(false)
    }

    private func setSourceLanguage(_ language: Language) {
        sourceLanguage = language
        Preferences.sourceLanguage = language
        updateLanguageLabels()
    }

    @objc func translateNow(_ sender: Any?) { scheduleTranslation(after: 0) }

    @objc func swapLanguages(_ sender: Any?) {
        translationTask?.cancel()
        setBusy(false)
        setSourceLanguage(targetLanguage)
        if hasTranslation {
            replaceSource(with: result.string, translate: false)
            resetResult()
        }
        scheduleTranslation(after: 0)
        panel.makeFirstResponder(source)
    }

    @objc func clearText(_ sender: Any?) {
        source.selectAll(nil)
        if source.shouldChangeText(in: source.selectedRange(), replacementString: "") {
            source.replaceCharacters(in: source.selectedRange(), with: "")
            source.didChangeText()
        }
        panel.makeFirstResponder(source)
    }

    @objc func copyTranslation(_ sender: Any?) {
        guard hasTranslation else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(result.string, forType: .string)
        setStatus("Panoya kopyalandı")
    }

    // MARK: Services

    @objc func translateSelection(_ pasteboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString>) {
        guard let text = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            error.pointee = "Çevrilecek metin bulunamadı." as NSString
            return
        }
        replaceSource(with: String(text.prefix(characterLimit)), translate: false)
        showWindow()
        scheduleTranslation(after: 0)
    }
}

MainActor.assumeIsolated {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.setActivationPolicy(.regular)
    // NSApplication.delegate is weak; keep the delegate alive for the lifetime of the run loop.
    withExtendedLifetime(delegate) { application.run() }
}
