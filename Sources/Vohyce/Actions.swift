import AVFoundation
import FoundationModels
import AppKit
import ApplicationServices
import Contacts
import EventKit
import Foundation

// ── Types ───────────────────────────────────────────────────────────────

enum StepKind: String, CaseIterable {
    case localContext
    case cmuxSummary
    case claudeTask
    case openApp
    case openURL
    case webSearch
    /// Do something inside an app. Claude drives it with computer use (or Claude in Chrome).
    case appTask
    case appMenu
    case appDictation
    /// Draft a WhatsApp message. Never sends: the user presses send.
    case whatsappMessage
    case calendarEvent
}

struct Step: Equatable {
    var kind: StepKind
    var query: LocalQuery?
    var confirm = false
    /// App name, URL, search query, or terminal host for claudeTask.
    var target: String = ""
    /// Task for Claude. Unused otherwise.
    var prompt: String = ""
    var assistant: String = ""
    /// Spoken project name; resolved against the project index.
    var project: String = ""
    /// Short workspace title for cmux.
    var title: String = ""
    /// Person to message, for whatsappMessage.
    var recipient: String = ""
    /// Spoken date and time, for calendarEvent ("tomorrow at 3pm").
    var when: String = ""
    /// Everything the user said, passed to Claude so nothing the small model dropped is lost.
    var transcript: String = ""
}

struct AISurface: Codable {
    var command: String? = nil
    var app: String? = nil
}

struct Config: Codable {
    var hotkey: String = "ctrl+option+space"
    var spokenNotifications: [String] = []
    var locale: String = "en_AU"
    var defaultProject: String = "~"
    var projectRoots: [String] = ["~/Developer", "~/github"]
    var projectAliases: [String: String] = [:]
    var claudeCommand: String = "claude"
    var aiSurfaces: [String: AISurface] = [
        "Codex": AISurface(command: "codex"),
        "Claude": AISurface(command: "claude"),
        "Cursor": AISurface(command: "agent chat"),
        "ChatGPT": AISurface(app: "ChatGPT"),
    ]
    var cmuxBinary: String = "/Applications/cmux.app/Contents/Resources/bin/cmux"
    var terminalHost: String = "auto"
    /// Arguments passed to the LLM CLI for app tasks, keyed by app name or "*".
    var appTaskArguments: [String: [String]] = [:]
    var browser: String = "Google Chrome"
    /// The only apps Vohyce may open or act in. ["*"] allows every app.
    var allowedApps: [String] = ["cmux", "Terminal", "Ghostty", "Google Chrome", "Calendar", "WhatsApp"]
    var appAliases: [String: String] = defaultAppAliases
    /// Words the speech model should expect (product names, repo names).
    var vocabulary: [String] = ["cmux", "Ghostty", "Claude Code", "Codex", "Cursor", "ChatGPT", "WhatsApp"]
    /// Seconds the HUD stays up after running a command.
    var dismissDelay: Double = 1.6

    init() {}

    init(from decoder: Decoder) throws {
        // Every key is optional so a partial config file keeps the defaults for the rest.
        let d = Config()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        hotkey = try c.decodeIfPresent(String.self, forKey: .hotkey) ?? d.hotkey
        spokenNotifications = try c.decodeIfPresent([String].self, forKey: .spokenNotifications) ?? []
        locale = try c.decodeIfPresent(String.self, forKey: .locale) ?? d.locale
        defaultProject = try c.decodeIfPresent(String.self, forKey: .defaultProject) ?? d.defaultProject
        projectRoots = try c.decodeIfPresent([String].self, forKey: .projectRoots) ?? d.projectRoots
        projectAliases = try c.decodeIfPresent([String: String].self, forKey: .projectAliases) ?? d.projectAliases
        claudeCommand = try c.decodeIfPresent(String.self, forKey: .claudeCommand) ?? d.claudeCommand
        let surfaces = try c.decodeIfPresent([String: AISurface].self, forKey: .aiSurfaces) ?? [:]
        for (name, surface) in surfaces {
            aiSurfaces = aiSurfaces.filter { normalize($0.key) != normalize(name) }
            aiSurfaces[name] = surface
        }
        cmuxBinary = try c.decodeIfPresent(String.self, forKey: .cmuxBinary) ?? d.cmuxBinary
        terminalHost = try c.decodeIfPresent(String.self, forKey: .terminalHost) ?? d.terminalHost
        appTaskArguments = try c.decodeIfPresent([String: [String]].self, forKey: .appTaskArguments) ?? d.appTaskArguments
        browser = try c.decodeIfPresent(String.self, forKey: .browser) ?? d.browser
        allowedApps = try c.decodeIfPresent([String].self, forKey: .allowedApps) ?? d.allowedApps
        // Upgrade the old default list while respecting custom app lists.
        let oldDefaults: Set<String> = ["cmux", "googlechrome", "calendar", "whatsapp"]
        if !c.contains(.terminalHost), Set(allowedApps.map(normalize)) == oldDefaults {
            allowedApps.append(contentsOf: ["Terminal", "Ghostty"])
        }
        // Merged so new built-in aliases reach existing config files; the user's entries win.
        let userAliases = try c.decodeIfPresent([String: String].self, forKey: .appAliases) ?? [:]
        var aliases = userAliases
        if !c.contains(.terminalHost), aliases["terminal"] == "cmux" { aliases.removeValue(forKey: "terminal") }
        appAliases = d.appAliases.merging(aliases) { _, user in user }
        vocabulary = try c.decodeIfPresent([String].self, forKey: .vocabulary) ?? d.vocabulary
        dismissDelay = try c.decodeIfPresent(Double.self, forKey: .dismissDelay) ?? d.dismissDelay
    }
}

struct Project {
    let name: String
    let path: String
}

// ── Constants ───────────────────────────────────────────────────────────

let configURL = (ProcessInfo.processInfo.environment["VOHYCE_CONFIG_PATH"]
    ?? ProcessInfo.processInfo.environment["CUE_CONFIG_PATH"]).map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/cue/config.json")

let defaultAppAliases: [String: String] = [
    "cmax": "cmux", "c max": "cmux", "see mux": "cmux", "c marks": "cmux", "ghosty": "Ghostty",
    "chrome": "Google Chrome", "browser": "Google Chrome", "vs code": "Visual Studio Code", "code": "Visual Studio Code",
    "calendar": "Calendar", "my calendar": "Calendar", "whatsapp": "WhatsApp", "whats app": "WhatsApp",
]

private let defaultEventMinutes = 30

private let appSearchDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                             "~/Applications"]

// ── Config ──────────────────────────────────────────────────────────────

func expandTilde(_ path: String) -> String { (path as NSString).expandingTildeInPath }

func loadConfig() -> Config {
    if let data = try? Data(contentsOf: configURL) {
        do {
            let config = try JSONDecoder().decode(Config.self, from: data)
            writeConfigIfChanged(config, current: data)
            return config
        } catch {
            vohyceLog("config parse failed, using defaults: \(error)")
            return Config()
        }
    }
    let config = Config()
    writeDefaultConfig(config)
    return config
}

/// Rewrites the file when new settings were added in an update, so they show up for editing.
private func writeConfigIfChanged(_ config: Config, current: Data) {
    guard let old = try? JSONSerialization.jsonObject(with: current) as? [String: Any],
          let new = try? JSONSerialization.jsonObject(with: encodeConfig(config)) as? [String: Any],
          Set(old.keys) != Set(new.keys) else { return }
    writeDefaultConfig(config)
}

private func encodeConfig(_ config: Config) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(config)
}

func saveConfig(_ config: Config) { writeDefaultConfig(config) }

private func writeDefaultConfig(_ config: Config) {
    guard let data = try? encodeConfig(config) else { return }
    try? FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
    try? data.write(to: configURL)
}

// ── Resolution ──────────────────────────────────────────────────────────

func normalize(_ s: String) -> String {
    s.lowercased().filter { $0.isLetter || $0.isNumber }
}

func discoverProjects(_ config: Config) -> [Project] {
    var projects = config.projectAliases.map { Project(name: $0.key, path: expandTilde($0.value)) }
    let fm = FileManager.default
    for root in config.projectRoots.map(expandTilde) {
        guard let names = try? fm.contentsOfDirectory(atPath: root) else { continue }
        for name in names.sorted() where !name.hasPrefix(".") && !name.hasPrefix("_") {
            var isDir: ObjCBool = false
            let path = (root as NSString).appendingPathComponent(name)
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                projects.append(Project(name: name, path: path))
            }
        }
    }
    return projects
}

/// Spoken names come back fuzzy ("mono repo", "the sample tools"), so match loosely and fall back to the default.
func resolveProject(_ spoken: String, projects: [Project], config: Config) -> String {
    let key = normalize(spoken)
    let fallback = expandTilde(config.defaultProject)
    guard !key.isEmpty else { return fallback }
    if let exact = projects.first(where: { normalize($0.name) == key }) { return exact.path }
    if let partial = projects.first(where: { normalize($0.name).contains(key) || key.contains(normalize($0.name)) }) {
        return partial.path
    }
    return bestMatch(key, among: projects, name: { normalize($0.name) })?.path ?? fallback
}

func installedApps() -> [String: String] {
    var apps: [String: String] = ["Finder": "/System/Library/CoreServices/Finder.app"]
    for dir in appSearchDirs.map(expandTilde) {
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? [] where name.hasSuffix(".app") {
            apps[String(name.dropLast(4))] = (dir as NSString).appendingPathComponent(name)
        }
    }
    return apps
}

func resolveApp(_ spoken: String, config: Config, apps: [String: String] = installedApps()) -> String? {
    let key = normalize(spoken)
    guard !key.isEmpty else { return nil }
    let aliased = config.appAliases.first { normalize($0.key) == key }?.value ?? spoken
    let aliasKey = normalize(aliased)
    let names = Array(apps.keys)
    if let exact = names.first(where: { normalize($0) == aliasKey }) { return apps[exact] }
    if ["cmux", "terminal", "ghostty"].contains(aliasKey) { return nil }
    if let prefix = names.filter({ normalize($0).hasPrefix(aliasKey) }).min(by: { $0.count < $1.count }) {
        return apps[prefix]
    }
    if let contains = names.filter({ normalize($0).contains(aliasKey) }).min(by: { $0.count < $1.count }) {
        return apps[contains]
    }
    return bestMatch(aliasKey, among: names, name: normalize).flatMap { apps[$0] }
}

private func bestMatch<T>(_ key: String, among items: [T], name: (T) -> String) -> T? {
    let scored = items.map { ($0, levenshtein(key, name($0))) }.min { $0.1 < $1.1 }
    guard let (item, distance) = scored, distance <= max(2, key.count / 4) else { return nil }
    return item
}

private func levenshtein(_ a: String, _ b: String) -> Int {
    let a = Array(a), b = Array(b)
    if a.isEmpty { return b.count }
    if b.isEmpty { return a.count }
    var prev = Array(0...b.count)
    for i in 1...a.count {
        var cur = [i] + Array(repeating: 0, count: b.count)
        for j in 1...b.count {
            cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
        }
        prev = cur
    }
    return prev[b.count]
}

// ── Execution ───────────────────────────────────────────────────────────

func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

/// Human-readable line for the HUD and the dry-run output.
func describe(_ step: Step, config: Config, projects: [Project]) -> String {
    let label = step.wantsVoice ? "Speak reply | " : ""
    return label + actionDescription(step, config: config, projects: projects)
}

private func actionDescription(_ step: Step, config: Config, projects: [Project]) -> String {
    switch step.kind {
    case .localContext: return (step.query?.rawValue ?? "Local context") + ([.subscribe, .unsubscribe].contains(step.query) ? " for " + step.target : "") + (step.project.isEmpty ? "" : " for " + step.project)
    case .cmuxSummary: return "Summarize cmux for \(step.project)"
    case .claudeTask:
        let dir = (resolveProject(step.project, projects: projects, config: config) as NSString).lastPathComponent
        let name = step.assistant.isEmpty ? "LLM" : step.assistant
        return "\(name) via \(terminalHost(for: step, config: config)) in \(dir): \(step.prompt)"
    case .openApp:
        let app = resolveApp(step.target, config: config).map { ($0 as NSString).lastPathComponent } ?? "\(step.target)?"
        return "Open \(app.replacingOccurrences(of: ".app", with: ""))"
    case .openURL: return "Open \(normalizedURL(step.target)?.absoluteString ?? step.target)"
    case .webSearch: return "Search: \(step.target)"
    case .appMenu: return "Choose \(step.prompt) in \(appDisplayName(step.target, config: config))"
    case .appDictation: return "Type in \(appDisplayName(step.target, config: config)): \(step.prompt)"
    case .appTask: return "LLM task in \(appDisplayName(step.target, config: config)): \(step.prompt)"
    case .whatsappMessage:
        let to = step.recipient.isEmpty ? "pick a chat" : step.recipient
        return "WhatsApp draft to \(to): \(step.prompt)"
    case .calendarEvent:
        let date = eventDate(step).map { $0.start.formatted(date: .abbreviated, time: .shortened) } ?? "\(step.when)?"
        return "Calendar: \(step.prompt), \(date)"
    }
}

private func appDisplayName(_ spoken: String, config: Config) -> String {
    resolveApp(spoken, config: config).map { ($0 as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "") }
        ?? spoken
}

enum ActionError: LocalizedError {
    case summary(String)
    case appNotFound(String)
    case badURL(String)
    case launchFailed(String, String)
    case unsupportedHost(String)
    case cmuxPermission
    case accessibilityDenied
    case noEditableField(String)
    case menuUnavailable(String, String)
    case notAllowed(String)
    case noDate(String)
    case calendarDenied

    var errorDescription: String? {
        switch self {
        case .appNotFound(let name): return "No app called \"\(name)\""
        case .badURL(let url): return "Not a URL: \(url)"
        case .summary(let message): return message
        case .launchFailed(let app, let output): return "\(app) couldn’t launch. \(output)"
        case .cmuxPermission: return "cmux blocked Vohyce. In cmux Settings > Automation, choose Automation mode, then restart cmux. You can also ask to use Terminal."
        case .unsupportedHost(let host): return "Unsupported terminal host: \(host). Choose cmux, Terminal or Ghostty."
        case .accessibilityDenied: return "Allow Vohyce under Accessibility or Device Control and Data Access in Privacy & Security."
        case .menuUnavailable(let app, let item): return "Couldn’t choose \(item) in \(app). Check the menu path and whether the item is enabled."
        case .noEditableField(let app): return "Select an editable field in \(app) and try again."
        case .notAllowed(let app): return "\(app) isn't in allowedApps (menu > Edit config)"
        case .noDate(let when): return "Couldn't read a date from \"\(when)\""
        case .calendarDenied: return "Calendar access denied. Allow Vohyce in System Settings > Privacy > Calendars."
        }
    }
}

// ── Allow list ──────────────────────────────────────────────────────────

func terminalHost(for step: Step, config: Config) -> String {
    if step.kind == .claudeTask, !step.target.isEmpty { return step.target }
    guard normalize(config.terminalHost) == "auto" else { return config.terminalHost }
    let apps = installedApps()
    return ["cmux", "Terminal", "Ghostty"].first { host in
        apps[host] != nil
            && (host != "cmux" || FileManager.default.isExecutableFile(atPath: expandTilde(config.cmuxBinary)))
            && (config.allowedApps.contains("*") || config.allowedApps.contains {
                resolveApp($0, config: config, apps: apps) == apps[host]
            })
    } ?? "Terminal"
}
func appsTouched(by step: Step, config: Config) -> [String] {
    switch step.kind {
    case .localContext:
        // Codex session monitoring has its own explicit subscription and needs no GUI app.
        if [.subscribe, .unsubscribe].contains(step.query), normalize(step.target) == "codex" { return [] }
        return step.target.isEmpty ? [] : [step.target]
    case .cmuxSummary: return ["cmux"]
    case .claudeTask: return [terminalHost(for: step, config: config)]
    case .openApp, .appDictation, .appMenu: return [step.target]
    case .openURL, .webSearch: return [config.browser]
    case .appTask: return [terminalHost(for: step, config: config), step.target]
    case .whatsappMessage: return ["WhatsApp"]
    case .calendarEvent: return ["Calendar"]
    }
}

/// Compares resolved bundle paths, so "chrome", "Google Chrome" and "google chrome" are the same app.
func checkAllowed(_ step: Step, config: Config) throws {
    guard !config.allowedApps.contains("*") else { return }
    let apps = installedApps()
    let allowed = Set(config.allowedApps.compactMap { resolveApp($0, config: config, apps: apps) })
    for spoken in appsTouched(by: step, config: config) {
        guard let path = resolveApp(spoken, config: config, apps: apps) else { throw ActionError.appNotFound(spoken) }
        if !allowed.contains(path) {
            throw ActionError.notAllowed((path as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: ""))
        }
    }
}

// ── Running steps ───────────────────────────────────────────────────────

func run(_ step: Step, config: Config, projects: [Project], commandLine: Bool = false) async throws {
    try checkAllowed(step, config: config)
    switch step.kind {
    case .localContext:
        guard let query = step.query else { throw ActionError.summary("Missing local question.") }
        let answer: String
        if query == .subscribe || query == .unsubscribe {
            guard !commandLine else { throw ActionError.summary("Use the menu bar app for continuous monitoring.") }
            answer = try await NotificationReader.shared.change(query, target: step.target)
        } else if query.watches || query == .cancel || query == .watches {
            if query.watches && !commandLine, await NotificationReader.shared.watch(query, project: step.project) { return }
            let watches = try await ContextWatches.shared.control(query, project: step.project, config: config, wait: commandLine)
            if !commandLine && (query == .cancel || query == .watches) {
                let apps = try await NotificationReader.shared.change(query, target: "")
                answer = query == .watches && !apps.isEmpty ? "Notifications from " + apps + ". " + watches : watches
            } else { answer = watches }
        } else {
            answer = try await LocalContext.read(query, config: config)
        }
        if commandLine { print(answer) }
        if !query.watches { try await speakReply(String(answer.prefix(1200))) }
        return
    case .cmuxSummary:
        let reader = CmuxReader(config: config)
        let screen = try reader.screen(reader.match(step.project))
        guard !screen.isEmpty else { throw ActionError.summary("The cmux terminal is empty.") }
        let answer = try await LocalContext.recap(screen, question: "What did the coding agent actually do?")
        if commandLine { print(answer) }
        try await speakReply(answer)
    case .claudeTask:
        try await startLLM(step, config: config, projects: projects)
    case .openApp:
        guard let path = resolveApp(step.target, config: config) else { throw ActionError.appNotFound(step.target) }
        _ = try await openApp(path)
    case .openURL:
        guard let url = normalizedURL(step.target) else { throw ActionError.badURL(step.target) }
        try await openInBrowser(url, config: config)
    case .webSearch:
        var comps = URLComponents(string: "https://www.google.com/search")!
        comps.queryItems = [URLQueryItem(name: "q", value: step.target)]
        try await openInBrowser(comps.url!, config: config)
    case .appTask:
        try await startAppTask(step, config: config, projects: projects)
    case .appMenu:
        try await chooseAppMenuItem(step, config: config)
    case .appDictation:
        try await dictateInApp(step, config: config)
    case .whatsappMessage:
        try await draftWhatsApp(step, config: config)
    case .calendarEvent:
        try await addCalendarEvent(step, config: config)
    }
    if step.confirm && ![.claudeTask, .appTask, .cmuxSummary].contains(step.kind) {
        try await speakReply("Done.")
    }
}

private func openApp(_ path: String, items: [URL] = [], activates: Bool = true) async throws -> NSRunningApplication {
    let url = URL(fileURLWithPath: path)
    let options = NSWorkspace.OpenConfiguration()
    options.activates = activates
    do {
        if items.isEmpty {
            return try await NSWorkspace.shared.openApplication(at: url, configuration: options)
        }
        return try await NSWorkspace.shared.open(items, withApplicationAt: url, configuration: options)
    } catch {
        throw ActionError.launchFailed(url.deletingPathExtension().lastPathComponent, error.localizedDescription)
    }
}

private func accessibilityApp(_ step: Step, config: Config) async throws -> AXUIElement {
    guard let path = resolveApp(step.target, config: config) else { throw ActionError.appNotFound(step.target) }
    let running = try await openApp(path)
    guard AXIsProcessTrusted() else { throw ActionError.accessibilityDenied }
    let app = AXUIElementCreateApplication(running.processIdentifier)
    AXUIElementSetMessagingTimeout(app, 0.5)
    return app
}

private func chooseAppMenuItem(_ step: Step, config: Config) async throws {
    let app = try await accessibilityApp(step, config: config)
    let path = step.prompt.split(separator: ">").map { normalize(String($0)) }
    for _ in 0..<20 {
        if let bar: AXUIElement = axValue(app, kAXMenuBarAttribute) {
            var item: AXUIElement? = bar
            for title in path {
                guard let parent = item else { break }
                let children: [AXUIElement] = axValue(parent, kAXChildrenAttribute) ?? []
                let entries = children.flatMap { child -> [AXUIElement] in
                    let role: String? = axValue(child, kAXRoleAttribute)
                    return role == kAXMenuRole ? axValue(child, kAXChildrenAttribute) ?? [] : [child]
                }
                item = entries.first {
                    let label: String = axValue($0, kAXTitleAttribute) ?? ""
                    return normalize(label) == title
                }
            }
            if !path.isEmpty, let item,
               AXUIElementPerformAction(item, kAXPressAction as CFString) == .success { return }
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw ActionError.menuUnavailable(step.target, step.prompt)
}

private func dictateInApp(_ step: Step, config: Config) async throws {
    let app = try await accessibilityApp(step, config: config)
    // A newly launched app may need time to restore its window and focus its editor.
    for _ in 0..<20 {
        if let element: AXUIElement = axValue(app, kAXFocusedUIElementAttribute) {
            var writable: DarwinBoolean = false
            if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &writable) == .success,
               writable.boolValue {
                let result = AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, step.prompt as CFString)
                if result == .success { return }
                throw ActionError.launchFailed(step.target, "Couldn’t insert text (Accessibility error \(result.rawValue)).")
            }
        }
        try await Task.sleep(for: .milliseconds(100))
    }
    throw ActionError.noEditableField(step.target)
}

private func startAppTask(_ step: Step, config: Config, projects: [Project]) async throws {
    guard let path = resolveApp(step.target, config: config) else { throw ActionError.appNotFound(step.target) }
    let app = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    let arguments = config.appTaskArguments.first { normalize($0.key) == normalize(app) }?.value
        ?? config.appTaskArguments["*"]
        ?? (app == "Google Chrome" && config.claudeCommand == "claude" ? ["--chrome"] : [])
    let tools = app == "Google Chrome" && arguments.contains("--chrome")
        ? "Use Claude in Chrome."
        : "Use your configured app interaction tools. If unavailable, explain which connection or permission is missing."
    _ = try await openApp(path)
    var task = step
    task.kind = .claudeTask
    task.target = ""
    task.prompt = "In the \(app) app on this Mac: \(step.prompt). \(tools) Only interact with \(app). "
        + "Before sending, posting, buying or deleting anything, stop and ask me."
    task.title = step.title.isEmpty ? app : step.title
    try await startLLM(task, config: config, projects: projects, arguments: arguments)
}

private func draftWhatsApp(_ step: Step, config: Config) async throws {
    guard let path = resolveApp("WhatsApp", config: config) else { throw ActionError.appNotFound("WhatsApp") }
    var comps = URLComponents(string: "whatsapp://send")!
    var query = [URLQueryItem(name: "text", value: step.prompt)]
    if let phone = await phoneNumber(for: step.recipient) { query.insert(URLQueryItem(name: "phone", value: phone), at: 0) }
    comps.queryItems = query
    // Without a phone number WhatsApp opens its chat picker with the text filled in.
    _ = try await openApp(path, items: [comps.url!])
}

private func phoneNumber(for name: String) async -> String? {
    guard !name.isEmpty else { return nil }
    let store = CNContactStore()
    guard (try? await store.requestAccess(for: .contacts)) == true else { return nil }
    let keys = [CNContactPhoneNumbersKey, CNContactGivenNameKey, CNContactFamilyNameKey] as [CNKeyDescriptor]
    let contacts = (try? store.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: name), keysToFetch: keys)) ?? []
    let numbers = contacts.first?.phoneNumbers ?? []
    let mobile = numbers.first { $0.label == CNLabelPhoneNumberMobile || $0.label == CNLabelPhoneNumberiPhone } ?? numbers.first
    guard let raw = mobile?.value.stringValue else { return nil }
    return raw.filter { $0.isNumber || $0 == "+" }
}

struct EventDate {
    let start: Date
    let end: Date
}

/// NSDataDetector reads "tomorrow at 3pm" and "Friday 10 to 11" in the user's locale and time zone,
/// which the on-device model can't do reliably.
func eventDate(_ step: Step) -> EventDate? {
    let phrase = step.when.isEmpty ? step.prompt : step.when
    guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
          let match = detector.firstMatch(in: phrase, range: NSRange(phrase.startIndex..., in: phrase)),
          let start = match.date else { return nil }
    let duration = match.duration > 0 ? match.duration : TimeInterval(defaultEventMinutes * 60)
    return EventDate(start: start, end: start.addingTimeInterval(duration))
}

private func addCalendarEvent(_ step: Step, config: Config) async throws {
    guard let date = eventDate(step) else { throw ActionError.noDate(step.when) }
    let store = EKEventStore()
    guard try await store.requestWriteOnlyAccessToEvents() else { throw ActionError.calendarDenied }
    let event = EKEvent(eventStore: store)
    event.title = step.prompt.isEmpty ? "Event" : step.prompt
    event.startDate = date.start
    event.endDate = date.end
    event.calendar = store.defaultCalendarForNewEvents
    try store.save(event, span: .thisEvent)
    if let calendar = resolveApp("Calendar", config: config) { _ = try await openApp(calendar) }
}

/// Keep the original voice note so task details survive intent parsing.
private func withTranscript(_ step: Step) -> String {
    let said = step.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !step.prompt.isEmpty, !said.isEmpty, normalize(said) != normalize(step.prompt) else { return step.prompt }
    return "\(step.prompt) [Original voice note: \(said). Use the host already open for this session.]"
}

func codexReplyMode(in directory: String) -> String {
    // General questions can start in a non-project folder such as home.
    let result = runProcess("/usr/bin/git", ["-C", directory, "rev-parse", "--is-inside-work-tree"])
    if result.0 == 0 && result.1 == "true" { return "exec" }
    return "exec --skip-git-repo-check --sandbox read-only"
}

private func startLLM(_ step: Step, config: Config, projects: [Project], arguments: [String] = []) async throws {
    let host = terminalHost(for: step, config: config)
    let cwd = resolveProject(step.project, projects: projects, config: config)
    let projectExists = FileManager.default.fileExists(atPath: cwd)
    let directory = projectExists ? cwd : FileManager.default.homeDirectoryForCurrentUser.path
    // cmux sends the command through an interactive terminal.
    let prompt = withTranscript(step).components(separatedBy: .newlines).joined(separator: " ")
    let invocation = [config.aiSurfaces[step.assistant]?.command ?? config.claudeCommand] + arguments.map(shellQuote) + (prompt.isEmpty ? [] : [shellQuote(prompt)])
    var command = invocation.joined(separator: " ")
    if step.wantsVoice {
        let cli = invocation[0]
        let mode: String
        switch (cli as NSString).lastPathComponent {
        case "codex":
            mode = codexReplyMode(in: directory)
        case "claude", "agent", "agent chat": mode = "-p"
        default: throw ActionError.summary("Voice replies need Claude, Codex or agent.")
        }
        guard let executable = Bundle.main.executableURL else { throw ActionError.summary("Couldn’t find Vohyce.") }
        let question = prompt + " Give a brief plain text final answer for speech. Omit secrets."
        let call = ([cli, mode] + arguments.map(shellQuote) + [shellQuote(question)]).joined(separator: " ")
        // Only successful stdout reaches speech. Keep diagnostics in the terminal.
        let script = "reply=$(\(call)) && printf '%s\\n' \"$reply\" | \(shellQuote(executable.path)) --speak-reply"
        command = "/bin/zsh -c " + shellQuote(script)
    }
    switch normalize(host) {
    case "cmux":
        guard let path = resolveApp("cmux", config: config) else { throw ActionError.appNotFound(host) }
        _ = try await openApp(path, activates: false)
        let binary = expandTilde(config.cmuxBinary)
        var ping = runProcess(binary, ["ping"])
        for _ in 0..<20 {
            guard ping.0 != 0, !cmuxAccessDenied(ping.1) else { break }
            try await Task.sleep(for: .milliseconds(200))
            ping = runProcess(binary, ["ping"])
        }
        if ping.0 != 0 {
            if step.target.isEmpty, normalize(config.terminalHost) == "auto" {
                var fallback = step
                fallback.target = "Terminal"
                if (try? checkAllowed(fallback, config: config)) != nil {
                    vohyceLog("cmux unavailable before submission, using Terminal")
                    try await startLLM(fallback, config: config, projects: projects, arguments: arguments)
                    return
                }
            }
            if cmuxAccessDenied(ping.1) { throw ActionError.cmuxPermission }
            throw ActionError.launchFailed(host, ping.1)
        }
        if !wantsNewSession(step), let open = cmuxWorkspace(in: directory, binary: binary) {
            let (status, output) = runProcess(binary, ["new-surface", "--type", "terminal", "--window", open.window,
                "--workspace", open.workspace, "--working-directory", directory, "--command", command, "--focus", "true"])
            if status == 0 {
                runProcess(binary, ["select-workspace", "--window", open.window, "--workspace", open.workspace])
                vohyceLog("cmux: new tab in the workspace already open at \(directory)")
                _ = try? await openApp(path)
                return
            }
            if cmuxAccessDenied(output) { throw ActionError.cmuxPermission }
            vohyceLog("cmux: couldn't add a tab to \(open.workspace), creating a workspace. \(output)")
        }
        let title = step.title.isEmpty ? String(step.prompt.prefix(40)) : step.title
        let args = ["workspace", "create", "--name", title, "--cwd", directory, "--command", command, "--focus", "true"]
        let (status, output) = runProcess(binary, args)
        if status != 0 {
            if cmuxAccessDenied(output) { throw ActionError.cmuxPermission }
            throw ActionError.launchFailed(host, output)
        }
        // The workspace already exists once the CLI acknowledges creation.
        _ = try? await openApp(path)
    case "terminal":
        guard let path = resolveApp("Terminal", config: config) else { throw ActionError.appNotFound(host) }
        if !wantsNewSession(step), runInIdleTerminalTab(appPath: path, directory: directory, command: command) { return }
        // Open a private, single-use script so Terminal needs no Apple Events permission.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Vohyce-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let script = folder.appendingPathComponent("Vohyce.command")
        let body = "#!/bin/zsh\n/bin/rm -f -- \(shellQuote(script.path))\n/bin/rmdir -- \(shellQuote(folder.path))\ncd -- \(shellQuote(directory)) || exit 1\nexec /bin/zsh -lic \(shellQuote(command))\n"
        do {
            try Data(body.utf8).write(to: script, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            _ = try await openApp(path, items: [script])
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    case "ghostty":
        guard let path = resolveApp("Ghostty", config: config) else { throw ActionError.appNotFound(host) }
        if !wantsNewSession(step), openGhosttyTab(appPath: path, directory: directory, command: command) { return }
        let options = NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance = true
        options.arguments = ["--working-directory=\(directory)", "-e", "/bin/zsh", "-lic", command]
        do {
            _ = try await NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: options)
        } catch {
            throw ActionError.launchFailed(host, error.localizedDescription)
        }
    default:
        throw ActionError.unsupportedHost(host)
    }
}

// ── Reusing open terminals ──────────────────────────────────────────────

/// Saying "new window" or "new workspace" skips the search for an open one.
private func wantsNewSession(_ step: Step) -> Bool {
    let said = step.transcript.isEmpty ? step.prompt : step.transcript
    return said.range(of: #"\bnew\b.*\b(window|workspace)s?\b"#, options: [.regularExpression, .caseInsensitive]) != nil
}

private func samePath(_ a: String, _ b: String) -> Bool {
    guard !a.isEmpty, !b.isEmpty else { return false }
    func canonical(_ p: String) -> String { URL(fileURLWithPath: expandTilde(p)).standardizedFileURL.resolvingSymlinksInPath().path }
    return canonical(a) == canonical(b)
}

private func isRunning(_ appPath: String) -> Bool {
    let url = URL(fileURLWithPath: appPath).standardizedFileURL
    return NSWorkspace.shared.runningApplications.contains { $0.bundleURL?.standardizedFileURL == url }
}

/// CLIs can print notices before their JSON, so parse from the first bracket.
func jsonObject(_ output: String) -> Any? {
    guard let start = output.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return nil }
    return try? JSONSerialization.jsonObject(with: Data(output[start...].utf8))
}

/// Arguments go through `on run argv` so paths and prompts never need AppleScript quoting.
private func runAppleScript(_ source: String, _ arguments: [String] = []) -> (ok: Bool, output: String) {
    let (status, output) = runProcess("/usr/bin/osascript", ["-e", source] + arguments)
    if status != 0 { vohyceLog("AppleScript failed: \(output)") }
    return (status == 0, output)
}

private struct CmuxWorkspace {
    let window: String
    let workspace: String
}

/// The workspace already open in `directory`, preferring the key window and the selected workspace.
private func cmuxWorkspace(in directory: String, binary: String) -> CmuxWorkspace? {
    let (status, output) = runProcess(binary, ["--json", "list-windows"])
    guard status == 0, let windows = jsonObject(output) as? [[String: Any]] else { return nil }
    let ordered = windows.filter { $0["key"] as? Bool == true } + windows.filter { $0["key"] as? Bool != true }
    for window in ordered {
        guard let windowID = window["id"] as? String else { continue }
        let (listed, list) = runProcess(binary, ["--json", "workspace", "list", "--window", windowID])
        guard listed == 0, let workspaces = (jsonObject(list) as? [String: Any])?["workspaces"] as? [[String: Any]] else { continue }
        let matches = workspaces.filter { samePath($0["current_directory"] as? String ?? "", directory) }
        if let best = matches.first(where: { $0["selected"] as? Bool == true }) ?? matches.first,
           let id = best["id"] as? String {
            return CmuxWorkspace(window: windowID, workspace: id)
        }
    }
    return nil
}

/// Runs the command in a Terminal tab that sits at a shell prompt, preferring one already in `directory`.
/// Terminal can only open a tab through System Events keystrokes, so with no idle tab it gets a new window.
private func runInIdleTerminalTab(appPath: String, directory: String, command: String) -> Bool {
    guard isRunning(appPath) else { return false }
    let listing = runAppleScript("""
        tell application "Terminal"
            set rows to {}
            repeat with w in windows
                -- Settings and other panels are windows too, without tabs or an id.
                try
                    repeat with i from 1 to count of tabs of w
                        set t to tab i of w
                        if not busy of t then set end of rows to ((id of w) as text) & "," & i & "," & (tty of t)
                    end repeat
                end try
            end repeat
            set AppleScript's text item delimiters to linefeed
            return rows as text
        end tell
        """)
    guard listing.ok else { return false }
    // Windows come front to back, so the first idle tab is the frontmost one.
    let idle = listing.output.split(separator: "\n").compactMap { row -> (window: String, tab: String, cwd: String)? in
        let parts = row.split(separator: ",").map(String.init)
        guard parts.count == 3, let cwd = shellDirectory(onTTY: parts[2]) else { return nil }
        return (parts[0], parts[1], cwd)
    }
    guard let target = idle.first(where: { samePath($0.cwd, directory) }) ?? idle.first else { return false }
    let ran = runAppleScript("""
        on run argv
            tell application "Terminal"
                set w to window id ((item 1 of argv) as integer)
                set t to tab ((item 2 of argv) as integer) of w
                do script (item 3 of argv) in t
                set selected of t to true
                set index of w to 1
                activate
            end tell
        end run
        """, [target.window, target.tab, "cd -- \(shellQuote(directory)) && \(command)"])
    if ran.ok { vohyceLog("Terminal: reused the idle tab at \(target.cwd)") }
    return ran.ok
}

/// The working directory of the foreground shell on a tty. Nil when the tab's process has exited.
private func shellDirectory(onTTY tty: String) -> String? {
    let (status, output) = runProcess("/bin/ps", ["-t", (tty as NSString).lastPathComponent, "-o", "pid=,stat="])
    guard status == 0 else { return nil }
    let foreground = output.split(separator: "\n").compactMap { line -> String? in
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        return fields.count == 2 && fields[1].contains("+") ? String(fields[0]) : nil
    }
    guard let pid = foreground.first else { return nil }
    let (found, lsof) = runProcess("/usr/sbin/lsof", ["-a", "-p", pid, "-d", "cwd", "-Fn"])
    guard found == 0 else { return nil }
    return lsof.split(separator: "\n").first { $0.hasPrefix("n") }.map { String($0.dropFirst()) }
}

/// Opens a tab in the Ghostty window that already has a terminal in `directory`, else in the front window.
/// Needs Ghostty 1.3 or later for its AppleScript dictionary.
private func openGhosttyTab(appPath: String, directory: String, command: String) -> Bool {
    guard isRunning(appPath) else { return false }
    let listing = runAppleScript("""
        tell application id "com.mitchellh.ghostty"
            set rows to {}
            repeat with w in windows
                try
                    repeat with t in terminals of w
                        try
                            set end of rows to (id of w) & (character id 9) & (working directory of t)
                        on error
                            set end of rows to (id of w) & (character id 9)
                        end try
                    end repeat
                end try
            end repeat
            set AppleScript's text item delimiters to linefeed
            return rows as text
        end tell
        """)
    guard listing.ok else { return false }
    let terminals = listing.output.split(separator: "\n").map {
        $0.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
    }
    guard let window = terminals.first(where: { $0.count == 2 && samePath($0[1], directory) })?.first
            ?? terminals.first?.first else { return false }
    let opened = runAppleScript("""
        on run argv
            tell application id "com.mitchellh.ghostty"
                set w to window id (item 1 of argv)
                set cfg to new surface configuration
                set initial working directory of cfg to item 2 of argv
                set initial input of cfg to (item 3 of argv) & linefeed
                set t to new tab in w with configuration cfg
                focus (focused terminal of t)
                activate
            end tell
        end run
        """, [window, directory, command])
    if opened.ok { vohyceLog("Ghostty: new tab in an open window for \(directory)") }
    return opened.ok
}

func cmuxAccessDenied(_ output: String) -> Bool {
    output.localizedCaseInsensitiveContains("access denied")
        || output.localizedCaseInsensitiveContains("broken pipe")
        || output.localizedCaseInsensitiveContains("authentication required")
}

private func openInBrowser(_ url: URL, config: Config) async throws {
    guard let browser = resolveApp(config.browser, config: config) else { throw ActionError.appNotFound(config.browser) }
    _ = try await openApp(browser, items: [url])
}

private func normalizedURL(_ raw: String) -> URL? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: " dot ", with: ".")
    s = s.replacingOccurrences(of: " ", with: "")
    guard s.contains(".") else { return nil }
    if !s.contains("://") { s = "https://" + s }
    return URL(string: s)
}

@discardableResult
func runProcess(_ path: String, _ args: [String]) -> (Int32, String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = pipe
    do { try process.run() } catch { return (-1, error.localizedDescription) }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
}

// ── Logging ─────────────────────────────────────────────────────────────

private let logURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Vohyce.log")

/// Unified logging redacts an ad-hoc signed app's messages, so Vohyce also writes a plain file you can tail.
func vohyceLog(_ message: String) {
    NSLog("Vohyce: %@", message)
    let line = "\(Date().formatted(.iso8601)) \(message)\n"
    guard let data = line.data(using: .utf8) else { return }
    if let handle = try? FileHandle(forWritingTo: logURL) {
        handle.seekToEndOfFile()
        handle.write(data)
        try? handle.close()
    } else {
        try? data.write(to: logURL)
    }
}

// ── Speech playback ──

@MainActor
func speakReply(_ summary: String) async throws {
    guard !summary.isEmpty else { throw ActionError.summary("The reply is empty.") }
    let language = loadConfig().locale.replacingOccurrences(of: "_", with: "-")
    let voices = AVSpeechSynthesisVoice.speechVoices()
        .filter { $0.language == language && $0.quality != .default }
    guard let voice = voices.first(where: { $0.identifier == "com.apple.siri.natural.Catherine" })
            ?? voices.max(by: { $0.quality.rawValue < $1.quality.rawValue }) else {
        try await speakWithSwift(summary, language: language)
        return
    }
    let speech = AVSpeechSynthesizer()
    let utterance = AVSpeechUtterance(string: summary)
    utterance.voice = voice
    vohyceLog("Speech requested: \(voice.identifier)")
    speech.speak(utterance)
    // Enhanced voices can take several seconds to start on a cold launch.
    for _ in 0..<160 {
        if speech.isSpeaking { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    guard speech.isSpeaking else { throw ActionError.summary("Couldn’t start \(voice.name).") }
    vohyceLog("Speech started: \(voice.identifier)")
    while speech.isSpeaking { try await Task.sleep(for: .milliseconds(100)) }
}

// On some Macs the Swift runtime lists enhanced voices missing from the app's catalog.
// Keep the script constant and pass reply text only over stdin.
private func speakWithSwift(_ text: String, language: String) async throws {
    let script = #"""
    import AVFoundation
    let language = ProcessInfo.processInfo.environment["VOHYCE_LANGUAGE"]!
    let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language && $0.quality != .default }
    guard let voice = voices.first(where: { $0.identifier == "com.apple.siri.natural.Catherine" })
        ?? voices.max(by: { $0.quality.rawValue < $1.quality.rawValue }) else { exit(2) }
    let data = FileHandle.standardInput.readDataToEndOfFile()
    let utterance = AVSpeechUtterance(string: String(decoding: data, as: UTF8.self))
    utterance.voice = voice
    let speech = AVSpeechSynthesizer()
    speech.speak(utterance)
    let deadline = Date().addingTimeInterval(8)
    while !speech.isSpeaking && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    guard speech.isSpeaking else { exit(3) }
    print(voice.identifier)
    while speech.isSpeaking { RunLoop.main.run(until: Date().addingTimeInterval(0.1)) }
    """#
    let result = try await Task.detached {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
        process.arguments = ["-e", script]
        process.environment = ProcessInfo.processInfo.environment.merging(["VOHYCE_LANGUAGE": language]) { _, new in new }
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        input.fileHandleForWriting.write(Data(text.utf8))
        input.fileHandleForWriting.closeFile()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }.value
    guard result.0 == 0 else {
        throw ActionError.summary("Couldn’t play enhanced speech. Check voices for \(language) and Command Line Tools.")
    }
    vohyceLog("Speech played: \(result.1.trimmingCharacters(in: .whitespacesAndNewlines))")
}
