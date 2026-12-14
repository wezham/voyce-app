import Foundation
import FoundationModels

// ── Constants ───────────────────────────────────────────────────────────

private let instructions = """
You turn a spoken request into a short list of computer actions for a software engineer on a Mac.
The user runs a configurable LLM CLI in cmux, Terminal or Ghostty. "cmax", "c max" and "c marks" mean cmux.
An LLM task explicitly routed to one of these hosts is a claudeTask, with the host as target.
Opening Terminal or Ghostty alone is an openApp.

Action kinds:
- claudeTask: hand a task to Claude Code. This is the default. Use it for anything that sounds like \
work: coding, fixing, reviewing, researching, writing, asking a question, or any request that is not \
clearly opening an app or website.
- openApp: open or switch to a Mac app, when the user only wants the app open. target = the app name.
- appTask: do something inside a Mac app other than the terminal, e.g. "in chrome find flights to Melbourne" \
or "go to my linkedin in chrome and check messages". target = the app name, prompt = what to do there.
- appMenu: choose an explicitly named menu item in an app. target = app, prompt = menu path separated by >, e.g. View > Actual Size.
- appDictation: insert literal text at the current cursor in a named app, only when explicitly asked to type or dictate. target = app, prompt = literal text. Do not submit.
- whatsappMessage: draft a WhatsApp message. recipient = the person's name, prompt = the message text.
- calendarEvent: add an event or meeting to the calendar. prompt = only the event name, like \
"Coffee with Alex", never the whole sentence, when = the date and time \
exactly as spoken, e.g. "tomorrow at 3pm".
- openURL: open a specific website. target = the address, e.g. github.com.
- webSearch: search the web. target = the query. Only when the user explicitly says to search, \
Google or look something up online. A question is a claudeTask, never also a webSearch.

Rules:
- prompt: for claudeTask, appTask and appDictation, the task in the user's own words. Drop only routing words such as \
"open cmux and tell claude to" or "in the monorepo". Keep every detail of the task.
- project: for claudeTask, the project the user explicitly names, copied from the known projects \
list. Empty when the user does not say a project name. Never guess one.
- title: for claudeTask, 2 to 4 words naming the task. Empty for other kinds.
- target: for claudeTask, the explicitly requested host (cmux, Terminal or Ghostty), otherwise empty. Empty for whatsappMessage and calendarEvent.
- recipient and when: empty unless the kind uses them.
- "Open Claude" or "open cmux" with no task is a claudeTask with an empty prompt. "Open <any other app>" \
is openApp.
- Opening cmux or Claude is never its own step when there is a task. "Open cmux and ask Claude to X" \
is exactly one claudeTask whose prompt is X.
- Return one step per distinct thing asked, in the order spoken. All work for Claude goes in one claudeTask.

Examples:
"open cmax and tell claude to fix the flaky login test" -> claudeTask, prompt "fix the flaky login test"
"can you open a new c max window with claude and ask it what changed today" -> claudeTask, prompt "what changed today"
"open claude" -> claudeTask, prompt ""
"in terminal ask claude to explain this repo" -> claudeTask, target "Terminal", prompt "explain this repo"
"open ghostty and ask claude to explain this repo" -> claudeTask, target "Ghostty", prompt "explain this repo"
"open chrome" -> openApp, target "Google Chrome"
"open chrome and get claude to review my PR" -> openApp "Google Chrome", then claudeTask "review my PR"
"open chrome and find me flights to melbourne next friday" -> appTask, target "Google Chrome", prompt "find me flights to melbourne next friday"
"open my calendar" -> openApp, target "Calendar"
"open whatsapp" -> openApp, target "WhatsApp"
"in chrome check my github notifications and summarise them" -> appTask, target "Google Chrome", prompt "check my github notifications and summarise them"
"put coffee with Alex in my calendar tomorrow at 10" -> calendarEvent, prompt "Coffee with Alex", when "tomorrow at 10"
"whatsapp Jamie saying running five minutes late" -> whatsappMessage, recipient "Jamie", prompt "running five minutes late"
"""

// ── Parsing ─────────────────────────────────────────────────────────────

enum IntentError: LocalizedError {
    case modelUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .modelUnavailable(let reason): return "On-device model unavailable: \(reason)"
        }
    }
}

func modelAvailability() -> String? {
    switch SystemLanguageModel.default.availability {
    case .available: return nil
    case .unavailable(let reason): return "\(reason)"
    }
}

/// Built without the @Generable macro because its compiler plugin ships only with Xcode,
/// and this app builds with the Command Line Tools.
private func planSchema() throws -> GenerationSchema {
    let kind = DynamicGenerationSchema(name: "Kind", anyOf: StepKind.allCases.filter { $0 != .cmuxSummary && $0 != .localContext }.map(\.rawValue))
    let step = DynamicGenerationSchema(name: "Step", properties: [
        .init(name: "kind", schema: .init(referenceTo: "Kind")),
        .init(name: "target", description: "App name, URL, search query, or explicit terminal host for claudeTask.",
              schema: .init(type: String.self)),
        .init(name: "prompt", description: "The task for Claude in the user's words. Empty otherwise.",
              schema: .init(type: String.self)),
        .init(name: "project", description: "Project name from the known list, or empty.",
              schema: .init(type: String.self)),
        .init(name: "title", description: "2 to 4 word task title for claudeTask.",
              schema: .init(type: String.self)),
        .init(name: "recipient", description: "Person to message, for whatsappMessage. Empty otherwise.",
              schema: .init(type: String.self)),
        .init(name: "when", description: "Date and time as spoken, for calendarEvent. Empty otherwise.",
              schema: .init(type: String.self)),
    ])
    let plan = DynamicGenerationSchema(name: "Plan", properties: [
        .init(name: "steps", schema: .init(arrayOf: .init(referenceTo: "Step"), minimumElements: 1, maximumElements: 4)),
    ])
    return try GenerationSchema(root: plan, dependencies: [kind, step])
}

func makeIntentSession(projects: [Project], allowedApps: [String]) -> LanguageModelSession {
    let projectList = projects.map(\.name).joined(separator: ", ")
    let names = allowedApps.contains("*") ? installedApps().keys.sorted() : allowedApps
    let apps = """

    Supported apps: \(names.joined(separator: ", "))
    For app names and terminal hosts, match spoken abbreviations, initials and similar sounds to a single clear supported app. Use its full name as target. If unclear or a different app was named, keep the spoken name. Never correct words inside dictated text or task content.
    """
    return LanguageModelSession(instructions: instructions + "\nKnown projects: \(projectList)" + apps)
}

/// Pass a session made with `makeIntentSession` and prewarmed while the user was still talking
/// to skip the model's cold start.
func parseIntent(_ text: String, projects: [Project], config: Config,
                 session: LanguageModelSession? = nil) async throws -> [Step] {
    if let step = LocalQuery.parse(text) { return [step] }
    // Strip confirmation requests before planning so they don't spawn a second task.
    if let suffix = text.range(of: #"(?i)\s+and (?:tell me when (?:it.s |you.re )?done|confirm (?:out loud|aloud)|let me know when (?:it.s |you.re )?done)[.!?]*$"#, options: .regularExpression),
       explicitAppInput(text) == nil {
        var steps = try await parseIntent(String(text[..<suffix.lowerBound]), projects: projects, config: config, session: session)
        if !steps.isEmpty { steps[steps.count - 1].confirm = true }
        return steps
    }
    // Only explicit requests may read terminal history, even when the model is unavailable.
    let spoken = text.lowercased().split(whereSeparator: { $0.isWhitespace || $0 == "," }).joined(separator: " ")
    if let match = spoken.wholeMatch(of: #/^(?:please )?(?:(?:go to|open|in) )?(?:cmux|c mux|c max|cmax) (?:and )?(?:tell me|summari[sz]e) what (?:the )?agent (?:working )?on (.+?) (?:did|has done)(?: as a summary)?[.?!]*$/#) {
        return [Step(kind: .cmuxSummary, project: String(match.1))]
    }
    if let steps = explicitSteps(text, config: config) { return steps }
    if let reason = modelAvailability() { throw IntentError.modelUnavailable(reason) }
    let session = session ?? makeIntentSession(projects: projects, allowedApps: config.allowedApps)
    let response = try await session.respond(
        to: text, schema: try planSchema(),
        options: GenerationOptions(sampling: .greedy))
    let rawSteps = try response.content.value([GeneratedContent].self, forProperty: "steps")
    let steps = rawSteps.compactMap { raw -> Step? in
        guard let kindRaw = try? raw.value(String.self, forProperty: "kind"),
              let kind = StepKind(rawValue: kindRaw) else { return nil }
        func field(_ name: String) -> String {
            ((try? raw.value(String.self, forProperty: name)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let project = field("project")
        let target = kind == .claudeTask
            ? explicitTerminalStep(text)?.target ?? spokenTerminalHost(field("target"), in: text)
            : field("target")
        return Step(kind: kind, target: target, prompt: field("prompt"),
                    project: wasSpoken(project, in: text) ? project : "", title: field("title"),
                    recipient: field("recipient"), when: field("when"), transcript: text)
    }
    return steps.isEmpty ? [fallbackStep(text)] : collapseRouting(steps.map { reclaimOpenApp($0, text: text, config: config) })
}

/// The model sometimes reads "open whatsapp" as an empty Claude session. If the user named an app that
/// isn't Claude's own (cmux, or the Claude desktop app), they meant that app.
func reclaimOpenApp(_ step: Step, text: String, config: Config) -> Step {
    guard step.kind == .claudeTask, step.prompt.isEmpty, step.target.isEmpty else { return step }
    let apps = installedApps()
    let claudeApps = Set(["cmux", "claude"].compactMap { resolveApp($0, config: config, apps: apps) })
    let spoken = normalize(text)
    let candidates = Array(apps.keys) + Array(config.appAliases.keys)
    let named = candidates
        .filter { normalize($0).count >= 4 && spoken.contains(normalize($0)) }
        .compactMap { resolveApp($0, config: config, apps: apps) }
        .first { !claudeApps.contains($0) }
    guard let app = named else { return step }
    return Step(kind: .openApp, target: (app as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: ""),
                transcript: text)
}

/// "Open cmux and tell Claude to X" often comes back as two steps: an empty Claude session, then the task.
/// The task step already opens cmux, so the empty one would only spawn a second idle workspace.
func collapseRouting(_ steps: [Step]) -> [Step] {
    let steps = mergeClaudeTasks(steps)
    let hasRealTask = steps.contains { $0.kind == .claudeTask && !$0.prompt.isEmpty }
    let cmuxIsImplied = { (step: Step) in step.kind == .openApp && normalize(step.target).contains("cmux") }
    let filtered = steps.filter { step in
        guard hasRealTask else { return true }
        if step.kind == .claudeTask && step.prompt.isEmpty { return false }
        return !cmuxIsImplied(step)
    }
    return dropOpensCoveredByTasks(filtered)
}

/// "Open chrome and find flights" can come back as openApp + appTask; the task opens the app anyway.
private func dropOpensCoveredByTasks(_ steps: [Step]) -> [Step] {
    let taskApps: Set<String> = Set(steps.compactMap { step in
        switch step.kind {
        case .appTask, .appDictation, .appMenu: return normalize(step.target)
        case .whatsappMessage: return "whatsapp"
        case .calendarEvent: return "calendar"
        default: return nil
        }
    })
    return steps.filter { step in
        guard step.kind == .openApp else { return true }
        let app = normalize(step.target)
        return !taskApps.contains { $0.contains(app) || app.contains($0) }
    }
}

/// One spoken request is one piece of work, so Claude steps for the same project share a workspace.
/// A prompt that is a fragment of the next one (the model echoing "tell claude to") is dropped, not joined.
func mergeClaudeTasks(_ steps: [Step]) -> [Step] {
    var merged: [Step] = []
    for step in steps {
        guard step.kind == .claudeTask, !step.prompt.isEmpty,
              let i = merged.firstIndex(where: { $0.kind == .claudeTask && !$0.prompt.isEmpty && $0.project == step.project && $0.target == step.target })
        else {
            merged.append(step)
            continue
        }
        let wordsA = Set(merged[i].prompt.lowercased().split(separator: " ")), wordsB = Set(step.prompt.lowercased().split(separator: " "))
        if wordsA.isSubset(of: wordsB) || wordsB.isSubset(of: wordsA) {
            if wordsB.count > wordsA.count { merged[i].prompt = step.prompt }
        } else if isRoutingFragment(merged[i].prompt) {
            merged[i].prompt = step.prompt
            merged[i].title = step.title
        } else if !isRoutingFragment(step.prompt) {
            merged[i].prompt += ". " + step.prompt
        }
    }
    return merged
}

/// A prompt that only talks about opening cmux or Claude carries no task. Derived from the app's own
/// routing targets rather than a phrase list: strip those names and see if any substantive word is left.
private func isRoutingFragment(_ prompt: String) -> Bool {
    let routingNames: Set<String> = ["cmux", "cmax", "claude", "terminal", "window", "workspace"]
    let words = prompt.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init)
    guard words.contains(where: routingNames.contains) else { return false }
    let substantive = words.filter { !routingNames.contains($0) && $0.count > 4 && !["could", "please"].contains($0) }
    return substantive.isEmpty
}

/// The small model sometimes picks a project the user never mentioned; only trust names they actually said.
func wasSpoken(_ project: String, in text: String) -> Bool {
    let key = normalize(project)
    guard key.count >= 3 else { return false }
    let spoken = normalize(text)
    if spoken.contains(key) { return true }
    // "sample tools" vs "sample-tools": compare words with separators dropped on both sides.
    let words = project.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
    return words.count > 1 && words.allSatisfy { spoken.contains($0) }
}

/// Without the model, every request goes to Claude verbatim: the most common use, and Claude can sort out the rest.
func fallbackStep(_ text: String) -> Step {
    explicitAppInput(text) ?? explicitTerminalStep(text) ?? Step(kind: .claudeTask, prompt: text, transcript: text)
}

/// Explicit host routes also work when Apple Intelligence is unavailable.
private func explicitSteps(_ text: String, config: Config) -> [Step]? {
    if let step = explicitAppInput(text) { return [step] }
    if let step = namedAIRequest(text, config: config) { return [step] }
    if let route = terminalRouteParts(text), var step = namedAIRequest(route.task, config: config) {
        if step.kind == .claudeTask { step.target = route.host }
        return [step]
    }
    let terminalRoute = explicitTerminalStep(text)
    if let terminalRoute, terminalRoute.prompt.isEmpty { return [terminalRoute] }
    let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let openPrefix = #"(?i)^(?:(?:can you|please)\s+)?open\s+"#
    guard let prefix = request.range(of: openPrefix, options: .regularExpression) else { return nil }
    let subject = String(request[prefix.upperBound...])
    let parts = subject.split(maxSplits: 1, whereSeparator: \.isWhitespace)
    if let address = parts.first, let url = URL(string: String(address)),
       let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme), url.host != nil,
       parts.count == 1 || normalize(String(parts[1])) == "in" + normalize(config.browser)
           || normalize(String(parts[1])) == "inchrome" && normalize(config.browser) == "googlechrome" {
        return [Step(kind: .openURL, target: String(address), transcript: text)]
    }
    let apps = installedApps()
    func namedApp(_ phrase: String) -> String? {
        let key = normalize(phrase)
        let alias = config.appAliases.first { normalize($0.key) == key }?.value ?? phrase
        return apps.keys.first { normalize($0) == normalize(alias) }
    }
    let andThen = #"(?i)\s+and\s+then\s+"#
    if terminalRoute == nil, let link = subject.range(of: andThen, options: .regularExpression),
       let app = namedApp(String(subject[..<link.lowerBound])),
       let step = namedAIRequest(String(subject[link.upperBound...]), config: config) {
        return [Step(kind: .openApp, target: app), step]
    }
    if let app = namedApp(subject), !["cmux", "claude"].contains(normalize(app)) {
        return [Step(kind: .openApp, target: app, transcript: text)]
    }
    return nil
}

private func explicitTerminalStep(_ text: String) -> Step? {
    guard let (host, task) = terminalRouteParts(text) else { return nil }
    if task.isEmpty, host != "cmux" { return Step(kind: .openApp, target: host, transcript: text) }
    let prompt = task.replacingOccurrences(
        of: #"(?i)^(?:ask|tell|get)\s+(?:claude(?: code)?|the llm)\s+(?:to\s+)?"#,
        with: "", options: .regularExpression)
    return Step(kind: .claudeTask, target: host, prompt: prompt, transcript: text)
}

private func terminalRouteParts(_ text: String) -> (host: String, task: String)? {
    let pattern = #"(?i)^\s*(?:please\s+)?(?:open|in|use)\s+(?:the\s+)?(terminal|ghostty|ghosty|cmux|c\s*(?:max|marks)|see mux)(?:\s+and\s+(?:then\s+)?|\s+to\s+|\s+|[,.]\s*|$)(.*)$"#
    guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let host = Range(match.range(at: 1), in: text), let task = Range(match.range(at: 2), in: text) else { return nil }
    let name = spokenTerminalHost(String(text[host]), in: text)
    guard !name.isEmpty else { return nil }
    return (name, text[task].trimmingCharacters(in: .whitespacesAndNewlines))
}

private func namedAIRequest(_ text: String, config: Config) -> Step? {
    let request = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let prefix = #"(?i)^(?:(?:can you|please)\s+)?(?:ask|tell|get)\s+"#
    guard let verb = request.range(of: prefix, options: .regularExpression) else { return nil }
    let subject = request[verb.upperBound...]
    let aliases = ["Claude Code": "Claude", "Cursor Agent": "Cursor"]
    let names = Set(config.aiSurfaces.keys).union(aliases.keys).sorted { $0.count > $1.count }
    for name in names {
        let pattern = "(?i)^" + NSRegularExpression.escapedPattern(for: name) + #"(?=\s|:|,|$)(?:[:,]\s*|\s+(?:to\s+)?)"#
        guard let route = subject.range(of: pattern, options: .regularExpression),
              let surface = config.aiSurfaces[name] ?? aliases[name].flatMap({ config.aiSurfaces[$0] }) else { continue }
        let prompt = subject[route.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return nil }
        if let app = surface.app, !app.isEmpty {
            return Step(kind: .appDictation, target: app, prompt: prompt)
        }
        if let command = surface.command, !command.isEmpty {
            let canonical = config.aiSurfaces[name] != nil ? name : aliases[name] ?? name
            return Step(kind: .claudeTask, prompt: prompt, assistant: canonical)
        }
    }
    return nil
}

private func spokenTerminalHost(_ target: String, in text: String) -> String {
    let names = ["cmux": "cmux", "cmax": "cmux", "cmarks": "cmux", "seemux": "cmux", "terminal": "Terminal", "ghostty": "Ghostty", "ghosty": "Ghostty"]
    guard let host = names[normalize(target)], names.contains(where: { $0.value == host && wasSpoken($0.key, in: text) }) else { return "" }
    return host
}

private func explicitAppInput(_ text: String) -> Step? {
    let pattern = #"(?is)^\s*(?:please\s+)?(type|dictate|choose menu)\s+in\s+(.+?)(?:\s+the following[,:]?|[:,])\s*(\S.*)$"#
    guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let verb = Range(match.range(at: 1), in: text),
          let app = Range(match.range(at: 2), in: text),
          let phrase = Range(match.range(at: 3), in: text) else { return nil }
    let kind: StepKind = text[verb].lowercased() == "choose menu" ? .appMenu : .appDictation
    return Step(kind: kind, target: String(text[app]), prompt: String(text[phrase]), transcript: text)
}

// ── Reply routing ───────────────────────────────────────────────────────

extension Step {
    // Named assistants bypass the model. Use the same rules for their prompts and model plans.
    var wantsVoice: Bool {
        if kind == .cmuxSummary || kind == .localContext { return true }
        if confirm { return true }
        guard kind == .claudeTask || kind == .appTask, !prompt.isEmpty else { return false }
        let request = (transcript.isEmpty ? prompt : transcript).lowercased()
            .replacingOccurrences(of: "’", with: "'")
        if request.contains(#/\b(?:silently|quietly|text only|without speaking|don'?t (?:speak|read|say)|do not (?:speak|read|say)|no (?:voice|audio|spoken|verbal) (?:reply|response|answer))\b/#) { return false }
        if request.contains(#/\b(?:out loud|aloud|by voice|verbally|tell me|give me (?:a |an )?(?:summary|recap|update|overview)|read (?:it |that |the answer )?back)\b/#) { return true }
        return [request, prompt.lowercased()].contains {
            $0.contains(#/^(?:(?:please|can you|could you|would you) )?(?:what|why|when|where|who|which|how|is|are|does|did|has|have|was|were|explain|summari[sz]e|describe|recap)\b/#)
        }
    }
}
