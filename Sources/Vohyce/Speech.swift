@preconcurrency import AVFoundation
import Foundation
import Speech

// ── Types ───────────────────────────────────────────────────────────────

enum SpeechError: LocalizedError {
    case micDenied
    case localeUnsupported(String)
    case noAudioFormat

    var errorDescription: String? {
        switch self {
        case .micDenied: return "Microphone access denied. Allow Vohyce in System Settings > Privacy > Microphone."
        case .localeUnsupported(let id): return "Speech model doesn't support \(id)"
        case .noAudioFormat: return "No audio format for the speech model"
        }
    }
}

// ── Implementation ──────────────────────────────────────────────────────

/// Streams mic audio into Apple's on-device SpeechAnalyzer. Nothing leaves the Mac.
@MainActor
final class Listener {
    private let engine = AVAudioEngine()
    private var generation = UUID()
    private var tapInstalled = false
    private var analyzer: SpeechAnalyzer?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var resultsTask: Task<Void, Never>?
    private var finalized = ""
    private var volatile = ""

    /// Called on the main actor with the full transcript so far.
    var onText: (@MainActor (String) -> Void)?

    var transcript: String { (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines) }

    func start(localeID: String, vocabulary: [String]) async throws {
        cancel()
        let session = generation
        defer {
            if generation == session, !engine.isRunning { cancel() }
        }
        let permitted = await AVCaptureDevice.requestAccess(for: .audio)
        try checkSession(session)
        guard permitted else { throw SpeechError.micDenied }
        finalized = ""
        volatile = ""

        guard let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: localeID)) else {
            throw SpeechError.localeUnsupported(localeID)
        }
        try checkSession(session)
        let transcriber = SpeechTranscriber(locale: locale, transcriptionOptions: [],
                                            reportingOptions: [.volatileResults, .fastResults], attributeOptions: [])
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }

        try checkSession(session)
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer
        let context = AnalysisContext()
        context.contextualStrings[.general] = vocabulary
        try? await analyzer.setContext(context)

        try checkSession(session)
        let micFormat = engine.inputNode.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else { throw SpeechError.noAudioFormat }
        guard let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
            compatibleWith: [transcriber], considering: micFormat) else { throw SpeechError.noAudioFormat }
        try checkSession(session)
        let converter = AVAudioConverter(from: micFormat, to: targetFormat)

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        input = continuation
        try await analyzer.start(inputSequence: stream)
        try checkSession(session)

        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self, self.generation == session else { return }
                    let text = String(result.text.characters)
                    if result.isFinal {
                        self.finalized += text
                        self.volatile = ""
                    } else {
                        self.volatile = text
                    }
                    let snapshot = self.transcript
                    self.onText?(snapshot)
                }
            } catch {
                vohyceLog("transcription stream ended: \(error)")
            }
        }

        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: micFormat) { buffer, _ in
            guard let converted = Self.convert(buffer, with: converter, to: targetFormat) else { return }
            continuation.yield(AnalyzerInput(buffer: converted))
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    /// Stops the mic and waits for the model to finalise what it heard.
    func stop() async -> String {
        guard tapInstalled else {
            cancel()
            return ""
        }
        let session = generation
        let analyzer = self.analyzer
        let results = resultsTask
        stopAudio()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await results?.value
        guard generation == session else { return "" }
        resultsTask = nil
        self.analyzer = nil
        return transcript
    }

    func cancel() {
        generation = UUID()
        stopAudio()
        resultsTask?.cancel()
        resultsTask = nil
        let analyzer = self.analyzer
        self.analyzer = nil
        Task { await analyzer?.cancelAndFinishNow() }
    }

    private func checkSession(_ session: UUID) throws {
        guard generation == session else { throw CancellationError() }
    }

    private func stopAudio() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        engine.stop()
        input?.finish()
        input = nil
    }

    nonisolated private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter?,
                                to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil ? out : nil
    }
}
