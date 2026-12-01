import AVFoundation
import Foundation
import Speech

/// Push-to-talk speech capture. Uses on-device recognition when the Mac supports it,
/// so audio does not leave the machine for transcription.
///
/// Pauses don't lose words: when the recognizer ends a segment or starts over after a
/// silence, what was heard so far is kept and a fresh segment carries on.
@MainActor
final class SpeechListener {
    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var task: SFSpeechRecognitionTask?
    private let sink = RequestSink()
    private var finalContinuation: CheckedContinuation<String, Never>?
    private var tapInstalled = false
    private var listening = false
    private var generation = 0

    private(set) var transcript = ""
    /// Words from finished segments; the current segment's words follow them.
    private var committed = ""
    private var lastPartial = ""

    var onPartial: ((String) -> Void)?
    /// Microphone loudness, 0...1, about 40 times a second while listening.
    var onLevel: ((Float) -> Void)?

    static var authorized: Bool {
        SFSpeechRecognizer.authorizationStatus() == .authorized
            && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    }

    static func requestPermissions() async -> Bool {
        let speechOK: Bool = await withCheckedContinuation { c in
            SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0 == .authorized) }
        }
        let micOK = await AVCaptureDevice.requestAccess(for: .audio)
        return speechOK && micOK
    }

    func start() throws {
        transcript = ""
        committed = ""
        lastPartial = ""
        guard let recognizer, recognizer.isAvailable else {
            throw HandsError.message("Speech recognition isn't available right now.")
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        if tapInstalled { input.removeTap(onBus: 0) }
        let sink = self.sink
        let report: (Float) -> Void = { [weak self] level in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.onLevel?(level) } }
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            sink.append(buffer)
            report(SpeechListener.level(of: buffer))
        }
        tapInstalled = true
        engine.prepare()
        try engine.start()
        listening = true
        beginSegment()
    }

    /// Starts a recognition segment fed by the same microphone tap.
    private func beginSegment() {
        guard let recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        sink.request = req
        generation += 1
        let gen = generation
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failed = error != nil
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                if let text, !text.isEmpty { self.receive(text) }
                if isFinal || failed { self.segmentEnded() }
            }
        }
    }

    private func segmentEnded() {
        commitPartial()
        if listening {
            beginSegment()      // The user paused; keep listening for more.
        } else {
            finish()
        }
    }

    private func commitPartial() {
        guard !lastPartial.isEmpty else { return }
        committed = committed.isEmpty ? lastPartial : committed + " " + lastPartial
        lastPartial = ""
        transcript = committed
    }

    private func receive(_ text: String) {
        if SpeechListener.isRestart(previous: lastPartial, next: text) { commitPartial() }
        lastPartial = text
        transcript = committed.isEmpty ? text : committed + " " + text
        onPartial?(transcript)
    }

    /// True when the recognizer dropped what it had and began a new sentence,
    /// rather than revising the current one.
    static func isRestart(previous: String, next: String) -> Bool {
        guard !previous.isEmpty, next.count < previous.count / 2 + 2 else { return false }
        let words = { (s: String) in s.lowercased().split(separator: " ").prefix(2).map { $0.trimmingCharacters(in: .punctuationCharacters) } }
        return words(previous) != words(next)
    }

    /// Loudness of a buffer on a perceptual 0...1 scale (about -55 dB to -10 dB).
    nonisolated static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var sum: Float = 0
        for i in 0..<Int(buffer.frameLength) { sum += data[i] * data[i] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        let db = 20 * log10(max(rms, 1e-6))
        return min(1, max(0, (db + 55) / 45))
    }

    /// Stops listening and returns the full transcript (waits briefly for the last words to settle).
    func stop() async -> String {
        listening = false
        stopAudio()
        sink.request?.endAudio()
        if task == nil { return transcript }
        return await withCheckedContinuation { c in
            finalContinuation = c
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.commitPartial()
                self?.finish()
            }
        }
    }

    func cancel() {
        listening = false
        stopAudio()
        task?.cancel()
        finish()
    }

    private func stopAudio() {
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
    }

    private func finish() {
        generation += 1
        task = nil
        sink.request = nil
        if let c = finalContinuation {
            finalContinuation = nil
            c.resume(returning: transcript)
        }
    }
}

/// Hands microphone buffers from the audio thread to whichever recognition segment is current.
private final class RequestSink: @unchecked Sendable {
    private let lock = NSLock()
    private var _request: SFSpeechAudioBufferRecognitionRequest?
    var request: SFSpeechAudioBufferRecognitionRequest? {
        get { lock.withLock { _request } }
        set { lock.withLock { _request = newValue } }
    }
    func append(_ buffer: AVAudioPCMBuffer) { request?.append(buffer) }
}
