import AppKit
import EventKit

@main
struct ContextChecks {
    static func require(_ condition: Bool, _ name: String) {
        guard condition else { print("FAIL \(name)"); exit(1) }
        print("PASS \(name)")
    }

    @MainActor
    static func main() async throws {
        let config = loadConfig()
        require(codexReplyMode(in: FileManager.default.currentDirectoryPath) == "exec", "Codex project checks")
        require(codexReplyMode(in: configURL.deletingLastPathComponent().path) == "exec --skip-git-repo-check --sandbox read-only", "Codex non-project reply")
        let cases: [(String, LocalQuery)] = [
            ("What apps are running?", .running), ("What app am I using?", .active),
            ("What is my active window?", .window), ("Read my selected text", .selection),
            ("Which tabs are open in Chrome?", .tabs), ("What page am I on in Chrome?", .page),
            ("Is Terminal busy?", .terminal), ("Summarize Terminal output", .output),
            ("What folder am I in in Finder?", .folder), ("What files are selected in Finder?", .files),
            ("When is my next meeting?", .next), ("What’s on my calendar today?", .today),
            ("What meetings do I have tomorrow?", .tomorrow), ("What are my agents working on?", .agents),
            ("Which agents are waiting for me?", .pending), ("List cmux notifications", .alerts),
            ("Let me know when the agent finishes.", .finished),
            ("Let me know if any of my agents need approval.", .approval),
            ("Tell me if this build fails.", .failed), ("Stop monitoring", .cancel),
            ("What are you watching?", .watches)
        ]
        for (phrase, query) in cases {
            let plan = try await parseIntent(phrase, projects: [], config: config)
            require(plan.count == 1 && plan[0].query == query && plan[0].target == query.app, phrase)
        }
        for phrase in ["open chrome", "ask codex what apps are running", "type in Notes: stop monitoring",
                       "put a meeting on my calendar", "when the agent finishes"] {
            require(LocalQuery.parse(phrase) == nil, "no interception: " + phrase)
        }
        let denied = Step(kind: .localContext, query: .files, target: "Finder")
        require((try? checkAllowed(denied, config: config)) == nil, "Finder blocked by default")
        var allowed = config
        allowed.allowedApps.append("Finder")
        try checkAllowed(denied, config: allowed)
        for query: LocalQuery in [.tabs, .page, .files, .folder, .terminal, .output] {
            let script = NSAppleScript(source: LocalContext.script(query))!
            var error: NSDictionary?
            let valid = script.compileAndReturnError(&error)
            require(valid, "AppleScript \(query) \(error?.description ?? "")")
        }
        let store = EKEventStore()
        let now = Date()
        func event(_ title: String, _ offset: Double) -> EKEvent {
            let e = EKEvent(eventStore: store)
            e.title = title
            e.startDate = now.addingTimeInterval(offset)
            e.endDate = e.startDate.addingTimeInterval(60)
            return e
        }
        let events = [event("Past", -100), event("Later", 600), event("Next", 200)]
        let answer = LocalContext.describeEvents(events, query: .next, now: now)
        require(answer.hasPrefix("Next,") && !answer.contains("Later"), "EventKit next event")
        require(LocalContext.interval(.today, now: now).1 == LocalContext.interval(.tomorrow, now: now).0, "calendar boundaries")
        let reader = CmuxReader(config: config)
        let workspace = try reader.match("paper kite")
        require(try reader.screen(workspace).contains("twelve"), "cmux history")
        let pending = try await reader.answer(.pending)
        require(pending.contains("Paper Kite") && !pending.contains("Other"), "approval filtering")
        for (query, message) in [(LocalQuery.approval, "Approval required"), (.failed, "Build failed"), (.finished, "Agent finished")] {
            var polls = 0
            try await ContextWatches.poll(query, workspace: "a", seen: ["old"], interval: .milliseconds(2)) {
                polls += 1
                require(polls <= 2, "poll bounded")
                var batch = [CmuxNotice(id: "old", workspace: "a", text: message, unread: true),
                             CmuxNotice(id: "wrong", workspace: "b", text: message, unread: true),
                             CmuxNotice(id: "idle", workspace: "a", text: "Idle", unread: true)]
                if polls == 2 { batch.append(CmuxNotice(id: "new", workspace: "a", text: message, unread: true)) }
                return batch
            }
            require(polls == 2, query.rawValue)
        }
        let watches = ContextWatches()
        func issue(_ query: LocalQuery) async throws -> String {
            try await watches.control(query, project: "paper kite", config: config, wait: false)
        }
        _ = try await issue(.finished)
        require(try await issue(.watches).contains("paper kite"), "registered")
        require(try await issue(.finished).contains("Already"), "deduplicated")
        _ = try await issue(.cancel)
        require(try await issue(.watches).contains("No active"), "cancelled")
        let subscribe = LocalQuery.parse("Monitor C Marks notifications")
        require(subscribe?.target == "cmux" && subscribe?.query == .subscribe, "spoken cmux subscription")
        require(LocalQuery.parse("Stop reading notifications from Chrome")?.query == .unsubscribe, "unsubscribe")
        let first = AppNotice(app: "cmux", title: "Paper Kite", body: "Tests passed")
        let second = AppNotice(app: "cmux", title: "Ocean", body: "Build failed")
        let finished = AppNotice(app: "cmux", title: "Paper Kite", body: "Done", category: "turn-complete")
        var pendingTurn = finished
        pendingTurn.pending = true
        require(NoticeTriage.priority(finished) == 1 && NoticeTriage.priority(pendingTurn) == 2, "protect completed turns only")
        if CommandLine.arguments.contains("--model") {
            let minimal = try await NoticeTriage.compose([finished], config: config)
            require(minimal != nil, "completion without screen access is audible")
            let progress = AppNotice(app: "cmux", title: "Atlas", body: "Running tests, 30 percent complete")
            let approval = AppNotice(app: "cmux", title: "Atlas", body: "Approval required to deploy", category: "needs-permission")
            let quiet = try await NoticeTriage.compose([progress], config: config)
            require(quiet == nil, "routine progress suppressed: " + (quiet ?? "silent"))
            let routine = AppNotice(app: "cmux", title: "Atlas", body: "Indexing files in the background. Still working.")
            require(try await NoticeTriage.compose([routine], config: config) == nil, "model suppresses routine activity")
            let mixed = try await NoticeTriage.compose([first, second, approval], config: config) ?? ""
            print("Mixed briefing:", mixed)
            require(["paper kite", "ocean", "atlas"].allSatisfy { mixed.lowercased().contains($0) }, "mixed outcomes")
            let done = AppNotice(app: "cmux", title: "Paper Kite", body: "Done", workspace: "00000000-0000-0000-0000-000000000001",
                                 category: "turn-complete", surface: "00000000-0000-0000-0000-000000000002")
            var scoped = done
            scoped.surface = nil
            require(NoticeTriage.context(scoped, config: config)?.contains("checkout") == true, "single terminal fallback")
            scoped.workspace = "00000000-0000-0000-0000-000000000003"
            require(NoticeTriage.context(scoped, config: config) == nil, "ambiguous terminal skipped")
            let recap = try await NoticeTriage.compose([done], config: config) ?? ""
            print("Completion briefing:", recap)
            require(recap.lowercased().contains("checkout"), "scoped terminal evidence")
        }
        let frame = #"{"name":"agent.hook.Stop","source":"codex","workspace_id":"00000000-0000-0000-0000-000000000001","surface_id":"00000000-0000-0000-0000-000000000002","payload":{"phase":"completed","cwd":"/tmp/paper-kite"}}"#
        require(AppNotice.codexStop(frame.replacingOccurrences(of: "completed", with: "received")) == nil, "ignore preliminary Stop")
        guard let stop = AppNotice.codexStop(frame) else { fatalError("Stop event parsing failed") }
        require(NoticeTriage.context(stop, config: config)?.contains("checkout") == true, "Codex Stop retrieves exact surface")
        let root = configURL.deletingLastPathComponent().appendingPathComponent("sessions")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let log = root.appendingPathComponent("rollout-check.jsonl")
        let header = #"{"type":"session_meta","payload":{"cwd":"/tmp/paper-kite"}}"#
        func record(_ id: String, at date: Date) -> String {
            let stamp = date.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            return #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"task_complete","turn_id":"\#(id)","last_agent_message":"All twelve tests passed."}}"#
        }
        let start = Date().addingTimeInterval(-2)
        let monitor = CodexCompletions(root: root, since: start)
        let history = header + "\n" + record("old", at: start.addingTimeInterval(-10)) + "\n"
        try Data(history.utf8).write(to: log)
        require(await monitor.poll().isEmpty, "ignore earlier Codex history")
        let fresh = record("new", at: Date())
        try Data((history + fresh).utf8).write(to: log)
        require(await monitor.poll().isEmpty, "wait for complete JSON line")
        try Data((history + fresh + "\n" + fresh + "\n").utf8).write(to: log)
        let turns = await monitor.poll()
        require(turns.count == 1 && turns[0].project == "paper-kite" && turns[0].body.contains("twelve"), "one Codex result per turn")
        require(await monitor.poll().isEmpty, "no Codex replay")
        for order in [[stop, turns[0]], [turns[0], stop]] {
            var merged = NoticeBatches()
            for event in order { merged.add(event, now: 1) }
            merged.advance(6)
            require(merged.next() == turns, "one briefing across cmux and Codex")
        }
        if CommandLine.arguments.contains("--model") {
            let reply = try await NoticeTriage.compose(turns, config: config)
            require(reply != nil, "local Codex completion audible")
        }
        let original = """
        I checked the implementation in three files and compared it to the prior release. I ran all the tests,
        looked at the logs, and then went back through the settings and verified the deployment status.
        Here is the final result of that work after reviewing everything.
        - The calendar sync bug is fixed.
        - All twelve tests passed.
        """
        require(!NoticeTriage.validSummary(original, original: original), "reject copied answers")
        require(!NoticeTriage.validSummary("It worked. Tests passed.", original: original), "reject multiple sentences")
        require(!NoticeTriage.validSummary(String(repeating: "word ", count: 21), original: original), "reject overlong speech")
        if CommandLine.arguments.contains("--model") {
            var turn = turns[0]
            turn.body = original
            let spoken = try await NoticeTriage.compose([turn], config: config) ?? ""
            print("Spoken recap:", spoken)
            require(NoticeTriage.validSummary(spoken, original: original) && spoken.lowercased().contains("calendar"), "summarize late outcome")
        }
        var native = stop
        native.fromStop = false
        native.pending = true
        for order in [[stop, native], [native, stop]] {
            var merged = NoticeBatches()
            for event in order { merged.add(event, now: 1) }
            merged.advance(6)
            require(merged.next() == [native], "deduplicate Stop and native event, preserve pending")
        }
        var batches = NoticeBatches()
        batches.add(first, now: 100)
        batches.add(first, now: 102)
        batches.add(second, now: 104.99)
        require(batches.next() == nil, "wait full five seconds")
        batches.add(second, now: 105)
        require(batches.next() == [first, second], "deduplicated fixed batch")
        batches.advance(110)
        require(batches.next() == [second], "next window")
        let readerService = NotificationReader()
        readerService.hook.file = configURL.deletingLastPathComponent().appendingPathComponent("cmux.json")
        try Data("{\n // preserve this comment\n \"schemaVersion\":1,\n}".utf8).write(to: readerService.hook.file)
        try readerService.hook.install()
        try readerService.hook.install()
        require(readerService.hook.connected && (try? String(contentsOf: readerService.hook.file, encoding: .utf8))?.contains("preserve this comment") == true, "idempotent hook install")
        try readerService.start(config: config)
        _ = try readerService.change(.subscribe, target: "cmux")
        var announcements: [String] = []
        readerService.compose = { events, _ in NoticeBatches.describe(events) }
        readerService.announce = { announcements.append($0) }
        let binary = URL(fileURLWithPath: ".build/debug/Vohyce").standardizedFileURL
        func hook(_ notice: AppNotice) throws {
            let process = Process(), input = Pipe(), output = Pipe()
            process.executableURL = binary
            process.arguments = ["--cmux-hook"]
            process.standardInput = input
            process.standardOutput = output
            let data = try JSONSerialization.data(withJSONObject: [
                "notification": ["title": notice.title, "body": notice.body],
                "effects": ["desktop": true], "version": 1
            ])
            try process.run()
            input.fileHandleForWriting.write(data)
            input.fileHandleForWriting.closeFile()
            let reply = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            require(reply == data && process.terminationStatus == 0, "cmux policy preserved")
        }
        try hook(first)
        try hook(first)
        try NoticeSocket.send(AppNotice(app: "Calendar", title: "Private", body: "Do not announce"))
        try await Task.sleep(for: .seconds(1))
        try hook(second)
        try await Task.sleep(for: .seconds(5))
        require(announcements == [NoticeBatches.describe([first, second])], "one announcement across processes, unselected app ignored: \(announcements)")
        _ = try readerService.change(.unsubscribe, target: "cmux")
        require(loadConfig().spokenNotifications.isEmpty, "subscription removed")
        if CommandLine.arguments.contains("--speech") { try await speakReply(announcements[0]) }
    }
}
