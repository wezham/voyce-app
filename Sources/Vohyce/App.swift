import AppKit
import ApplicationServices
import FoundationModels
import ServiceManagement
import SwiftUI

// ── Types ───────────────────────────────────────────────────────────────

enum Phase: Equatable {
    case idle
    case listening
    case editing
    case thinking
    case done
    case failed(String)
}

@MainActor
final class HUDModel: ObservableObject {
    @Published var phase: Phase = .idle
    @Published var text = ""
    @Published var plan: [String] = []
    /// Last value written by the transcriber, so a user edit can be told apart from a speech update.
    var lastSpoken = ""
}

// ── Constants ───────────────────────────────────────────────────────────

/// A held hotkey shorter than this is a tap (toggle mode); longer is push-to-talk.
private let holdThreshold: TimeInterval = 0.45

// ── Entry point ─────────────────────────────────────────────────────────

@main
struct VohyceMain {
    static func main() async {
        let args = CommandLine.arguments
        if args.count == 2, args[1] == "--cmux-hook" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            // Passing the original policy through preserves the other cmux effects and hooks.
            FileHandle.standardOutput.write(data)
            if let notice = AppNotice.cmux(data) {
                do { try NoticeSocket.send(notice) }
                catch { vohyceLog("cmux hook: notification delivery failed") }
            } else { vohyceLog("cmux hook: unrecognized notification payload") }
            return
        }
        if args.count == 3, args[1] == "--notify" {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            do { try NoticeSocket.send(AppNotice(app: args[2], title: args[2], body: String(decoding: data, as: UTF8.self))) }
            catch { print(error.localizedDescription); exit(1) }
            return
        }
        if args == [args[0], "--speak-reply"] {
            let reply = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            print(reply)
            do {
                let recap = try await NoticeTriage.summary(reply, fallback: "The reply is ready in your terminal.")
                try await speakReply(recap)
            }
            catch { print(error.localizedDescription); exit(1) }
            exit(0)
        }
        if args.count >= 3, args[1] == "--dry-run" || args[1] == "--run" {
            let succeeded = await runFromCommandLine(text: args[2...].joined(separator: " "), execute: args[1] == "--run")
            exit(succeeded ? 0 : 1)
        }
        if args.count >= 3, args[1] == "--check-hotkey" {
            checkHotkeyFromCommandLine(args[2])
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }

    /// `Vohyce --check-hotkey cmd+space` prints what the Settings window would warn about.
    @MainActor private static func checkHotkeyFromCommandLine(_ text: String) {
        guard let combo = HotKeyCombo(config: text) else {
            print("can't parse \(text)")
            return
        }
        let semaphore = DispatchSemaphore(value: 0)
        var menus: [HotKeyConflict] = []
        Task.detached { menus = await appMenuConflicts(combo); semaphore.signal() }
        semaphore.wait()
        let found = systemConflicts(combo) + menus
        print("\(combo.display) (\(combo.configString))\(combo.firesWhileTyping ? " fires while typing" : "")")
        print(found.isEmpty ? "no conflicts found" : found.map { "- \($0.message)" }.joined(separator: "\n"))
        if !AXIsProcessTrusted() { print("(app menu shortcuts not checked: no Accessibility permission)") }
    }

    /// Lets the intent parser be checked without a mic: `Vohyce --dry-run "open chrome"`.
    private static func runFromCommandLine(text: String, execute: Bool) async -> Bool {
        let config = loadConfig()
        let projects = discoverProjects(config)
        let started = Date()
        let steps: [Step]
        do { steps = try await parseIntent(text, projects: projects, config: config) } catch {
            print("model error: \(error.localizedDescription), falling back")
            steps = [fallbackStep(text)]
        }
        print(String(format: "parsed in %.2fs", Date().timeIntervalSince(started)))
        var succeeded = true
        for step in steps {
            print("- \(step.kind.rawValue): \(describe(step, config: config, projects: projects))")
            do {
                try checkAllowed(step, config: config)
            } catch {
                print("  blocked: \(error.localizedDescription)")
                if execute { succeeded = false }
                continue
            }
            if execute {
                do {
                    try await run(step, config: config, projects: projects, commandLine: true)
                } catch {
                    print("  failed: \(error.localizedDescription)")
                    succeeded = false
                }
            }
        }
        return succeeded
    }
}

// ── App ─────────────────────────────────────────────────────────────────

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var config = loadConfig()
    private var projects: [Project] = []
    private let model = HUDModel()
    private let listener = Listener()
    private var panel: HUDPanel!
    private var statusItem: NSStatusItem!
    private let settingsWindow = SettingsWindowController()
    private lazy var settings = makeSettingsModel()
    private var pressedAt: Date?
    private var dismissTask: Task<Void, Never>?
    private var intentSession: LanguageModelSession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        projects = discoverProjects(config)
        panel = HUDPanel(model: model, onSubmit: { [weak self] in self?.submitTyped() },
                         onCancel: { [weak self] in self?.cancel() })
        listener.onText = { [weak self] text in self?.speechUpdated(text) }
        NotificationReader.shared.busy = { [weak self] in self?.model.phase != .idle }
        do { try NotificationReader.shared.start(config: config) }
        catch { vohyceLog("Notification listener unavailable: \(error.localizedDescription)") }
        buildStatusItem()
        registerHotKey()
        if let reason = modelAvailability() {
            vohyceLog("Foundation Models unavailable (\(reason)); every request goes to Claude verbatim")
        }
    }

    func applicationWillTerminate(_ notification: Notification) { NotificationReader.shared.stopStream() }

    // MARK: Hotkey

    private func registerHotKey() {
        HotKeyBridge.shared.handler = { [weak self] pressed in
            Task { @MainActor in pressed ? self?.hotKeyDown() : self?.hotKeyUp() }
        }
        HotKeyBridge.shared.chordHandler = { [weak self] in
            Task { @MainActor in self?.soloModifierWasChord() }
        }
        guard let combo = HotKeyCombo(config: config.hotkey) else {
            vohyceLog("can't parse hotkey \(config.hotkey)")
            return
        }
        if !HotKeyBridge.shared.register(combo) { vohyceLog("RegisterEventHotKey failed for \(config.hotkey)") }
    }

    private func makeSettingsModel() -> SettingsModel {
        let model = SettingsModel(combo: HotKeyCombo(config: config.hotkey) ?? HotKeyCombo(config: Config().hotkey)!)
        model.apply = { [weak self] combo in
            guard let self, HotKeyBridge.shared.register(combo) else { return false }
            self.config.spokenNotifications = loadConfig().spokenNotifications
            self.config.hotkey = combo.configString
            saveConfig(self.config)
            self.rebuildMenu()
            return true
        }
        // While recording, Vohyce's own hotkey must not swallow the keys being pressed.
        model.pause = { HotKeyBridge.shared.unregister() }
        model.resume = { [weak self] in self?.registerHotKey() }
        return model
    }

    private func hotKeyDown() {
        if settings.hotKeyFired() { return }
        switch model.phase {
        case .listening: finishListening()
        case .editing: submitTyped()
        case .thinking: break
        default:
            pressedAt = Date()
            startListening()
        }
    }

    /// The solo modifier hotkey was really the start of a shortcut like ⌃C, so undo the listen it started.
    private func soloModifierWasChord() {
        guard model.phase == .listening, pressedAt != nil else { return }
        pressedAt = nil
        cancel()
    }

    private func hotKeyUp() {
        guard let pressedAt, model.phase == .listening else { return }
        self.pressedAt = nil
        if Date().timeIntervalSince(pressedAt) >= holdThreshold { finishListening() }
    }

    // MARK: Flow

    private func startListening() {
        dismissTask?.cancel()
        model.text = ""
        model.lastSpoken = ""
        model.plan = []
        model.phase = .listening
        panel.present(focusText: false)
        prewarmIntentModel()
        Task {
            do {
                try await listener.start(localeID: config.locale, vocabulary: config.vocabulary + projects.map(\.name))
            } catch is CancellationError {
                return
            } catch {
                guard model.phase == .listening else { return }
                fail(error.localizedDescription)
            }
        }
    }

    private func prewarmIntentModel() {
        guard modelAvailability() == nil else { return }
        let session = makeIntentSession(projects: projects, allowedApps: config.allowedApps)
        session.prewarm()
        intentSession = session
    }

    private func speechUpdated(_ text: String) {
        guard model.phase == .listening else { return }
        model.lastSpoken = text
        model.text = text
    }

    /// Typing into the box while listening means the user wants to correct the transcript before it runs.
    func userEditedText() {
        guard model.phase == .listening, model.text != model.lastSpoken else { return }
        listener.cancel()
        model.phase = .editing
    }

    private func finishListening() {
        model.phase = .thinking
        Task {
            let spoken = await listener.stop()
            guard model.phase == .thinking else { return }
            let text = spoken.isEmpty ? model.text : spoken
            model.text = text
            await execute(text)
        }
    }

    private func showTypingBox() {
        dismissTask?.cancel()
        listener.cancel()
        model.text = ""
        model.plan = []
        model.phase = .editing
        panel.present(focusText: true)
        prewarmIntentModel()
    }

    private func submitTyped() {
        if model.phase == .listening { listener.cancel() }
        guard model.phase == .editing || model.phase == .listening else { return }
        model.phase = .thinking
        Task { await execute(model.text) }
    }

    private func execute(_ raw: String) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            fail("Didn't catch anything")
            return
        }
        let steps: [Step]
        let session = intentSession
        intentSession = nil
        do { steps = try await parseIntent(text, projects: projects, config: config, session: session) } catch {
            vohyceLog("intent parse failed: \(error)")
            steps = [fallbackStep(text)]
        }
        model.plan = steps.map { describe($0, config: config, projects: projects) }
        for step in steps {
            do { try await run(step, config: config, projects: projects) } catch {
                fail(error.localizedDescription)
                return
            }
        }
        model.phase = .done
        dismiss(after: config.dismissDelay)
    }

    private func fail(_ message: String) {
        listener.cancel()
        model.phase = .failed(message)
        dismiss(after: 4)
    }

    private func cancel() {
        listener.cancel()
        model.phase = .idle
        dismiss(after: 0)
    }

    private func dismiss(after seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task {
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            panel.orderOut(nil)
            model.phase = .idle
        }
    }

    // MARK: Menu bar

    private func buildStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Vohyce")
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.addItem(item("Listen  \(hotkeyLabel())", #selector(menuListen)))
        menu.addItem(item("Type a command…", #selector(menuType)))
        menu.addItem(.separator())
        let model = modelAvailability().map { "Intent model: off (\($0))" } ?? "Intent model: on-device"
        let info = NSMenuItem(title: model, action: nil, keyEquivalent: "")
        info.isEnabled = false
        menu.addItem(info)
        menu.addItem(item("About Vohyce", #selector(menuAbout)))
        menu.addItem(item("Settings…", #selector(menuSettings)))
        menu.addItem(item("Connect cmux notifications…", #selector(connectCmux)))
        menu.addItem(item("Edit config…", #selector(menuEditConfig)))
        menu.addItem(item("Reload config", #selector(menuReload)))
        let login = item("Open at login", #selector(menuToggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        menu.addItem(item("Quit Vohyce", #selector(menuQuit)))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    private func hotkeyLabel() -> String {
        HotKeyCombo(config: config.hotkey)?.display ?? config.hotkey
    }

    @objc private func menuListen() { startListening() }
    @objc private func menuType() { showTypingBox() }
    @objc private func menuSettings() {
        settings.combo = HotKeyCombo(config: config.hotkey) ?? settings.combo
        settingsWindow.show(model: settings)
    }

    @objc private func connectCmux() {
        let alert = NSAlert()
        alert.messageText = "Connect cmux notifications?"
        alert.informativeText = "Add a hook in ~/.config/cmux/cmux.json and announce new cmux notifications in five-second groups. Say stop monitoring to silence them."
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try checkAllowed(Step(kind: .openApp, target: "cmux"), config: config)
            try NotificationReader.shared.hook.install()
            _ = try NotificationReader.shared.change(.subscribe, target: "cmux")
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func menuEditConfig() { NSWorkspace.shared.open(configURL) }
    @objc private func menuAbout() {
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel()
    }

    @objc private func menuQuit() { NSApp.terminate(nil) }

    @objc private func menuReload() {
        config = loadConfig()
        try? NotificationReader.shared.start(config: config)
        projects = discoverProjects(config)
        registerHotKey()
        rebuildMenu()
    }

    @objc private func menuToggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            vohyceLog("login item toggle failed: \(error)")
        }
        rebuildMenu()
    }
}

// ── HUD ─────────────────────────────────────────────────────────────────

final class HUDPanel: NSPanel {
    private let onCancel: () -> Void

    @MainActor
    init(model: HUDModel, onSubmit: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 160),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        isMovableByWindowBackground = true
        let host = NSHostingView(rootView: HUDView(model: model, onSubmit: onSubmit, onEdit: {
            (NSApp.delegate as? AppDelegate)?.userEditedText()
        }))
        host.sizingOptions = [.preferredContentSize]
        contentView = host
    }

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { onCancel() }

    /// Shows the panel near the top of whichever screen has the mouse, without activating Vohyce,
    /// so the app the user was in stays frontmost.
    @MainActor
    func present(focusText: Bool) {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            let size = contentView?.fittingSize ?? NSSize(width: 560, height: 160)
            setFrameOrigin(NSPoint(x: frame.midX - size.width / 2, y: frame.maxY - size.height - frame.height * 0.18))
        }
        makeKeyAndOrderFront(nil)
        if focusText { NotificationCenter.default.post(name: .cueFocusText, object: nil) }
    }
}

extension Notification.Name {
    static let cueFocusText = Notification.Name("cueFocusText")
}

struct HUDView: View {
    @ObservedObject var model: HUDModel
    let onSubmit: () -> Void
    let onEdit: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                statusIcon
                Text(statusText).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(hint).font(.system(size: 11)).foregroundStyle(.tertiary)
            }
            TextField(placeholder, text: $model.text, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 17))
                .lineLimit(1...6)
                .focused($focused)
                .onSubmit(onSubmit)
                .onChange(of: model.text) { _, _ in onEdit() }
            if !model.plan.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(model.plan.enumerated()), id: \.offset) { _, line in
                        Label(line, systemImage: "arrow.turn.down.right")
                            .font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 560, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.08)))
        .onReceive(NotificationCenter.default.publisher(for: .cueFocusText)) { _ in focused = true }
    }

    private var placeholder: String {
        model.phase == .listening ? "Listening…" : "Tell Claude what to do, or open an app"
    }

    @ViewBuilder private var statusIcon: some View {
        switch model.phase {
        case .listening: Image(systemName: "mic.fill").foregroundStyle(.red).symbolEffect(.pulse)
        case .thinking: ProgressView().controlSize(.small)
        case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        default: Image(systemName: "keyboard").foregroundStyle(.secondary)
        }
    }

    private var statusText: String {
        switch model.phase {
        case .idle, .editing: return "Type"
        case .listening: return "Listening"
        case .thinking: return "Working out what you meant"
        case .done: return "Sent"
        case .failed(let message): return message
        }
    }

    private var hint: String {
        switch model.phase {
        case .listening: return "hotkey or release to send · type to edit · esc"
        case .editing, .idle: return "⏎ send · esc"
        default: return ""
        }
    }
}
