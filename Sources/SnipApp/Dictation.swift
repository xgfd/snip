import AVFoundation
import Speech

/// Thread-safe box forwarding audio buffers to `SFSpeechAudioBufferRecognitionRequest`
/// from CoreAudio's background IO thread.
private final class AudioBufferForwarder: @unchecked Sendable {
    private let request: SFSpeechAudioBufferRecognitionRequest

    init(request: SFSpeechAudioBufferRecognitionRequest) {
        self.request = request
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        request.append(buffer)
    }
}

/// Live speech-to-text for the composer. `transcript` holds the whole
/// utterance recognized so far in the current recording session.
@MainActor
public final class Dictation: ObservableObject {

    /// Configures each recognition request to stay strictly on-device so spoken
    /// audio never leaves the Mac.
    public nonisolated static func configureRecognitionRequest(
        _ request: SFSpeechAudioBufferRecognitionRequest
    ) {
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
    }

    /// Constructs an `AVAudioNodeTapBlock` outside `@MainActor` isolation so
    /// Swift 6 never injects a main-queue isolation assertion into the
    /// non-Sendable Objective-C tap callback invoked on CoreAudio's IO thread.
    public nonisolated static func makeTapBlock(
        onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void
    ) -> AVAudioNodeTapBlock {
        { buffer, _ in
            onBuffer(buffer)
        }
    }

    @Published private(set) var isRecording = false
    @Published private(set) var transcript = ""
    /// Incremented on every live recognition callback (including the final
    /// result right before `stop()`), so SwiftUI observers never miss the final
    /// words when `isRecording` flips to `false` in the same MainActor turn.
    @Published private(set) var transcriptRevision: Int = 0

    private let recognizer = SFSpeechRecognizer()
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var sessionID = UUID()
    private var pendingStartID: UUID?

    func toggle() {
        (isRecording || pendingStartID != nil) ? stop() : start()
    }

    func start() {
        guard !isRecording, pendingStartID == nil, let recognizer, recognizer.isAvailable else { return }

        let token = UUID()
        pendingStartID = token

        SFSpeechRecognizer.requestAuthorization { [weak self] speechStatus in
            guard speechStatus == .authorized else {
                Task { @MainActor in
                    guard let self, self.pendingStartID == token else { return }
                    self.pendingStartID = nil
                    Notifier.warn(
                        "Snip needs Speech Recognition permission to dictate.",
                        settingsAnchor: "Privacy_SpeechRecognition"
                    )
                }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                guard granted else {
                    Task { @MainActor in
                        guard let self, self.pendingStartID == token else { return }
                        self.pendingStartID = nil
                        Notifier.warn(
                            "Snip needs Microphone permission to dictate.",
                            settingsAnchor: "Privacy_Microphone"
                        )
                    }
                    return
                }
                Task { @MainActor in self?.beginCapture(expectedToken: token) }
            }
        }
    }

    private func beginCapture(expectedToken: UUID) {
        guard pendingStartID == expectedToken, !isRecording, let recognizer else { return }
        pendingStartID = nil

        guard recognizer.supportsOnDeviceRecognition else {
            Notifier.warn(
                "On-device Speech Recognition is unavailable. Enable Dictation in System Settings > Keyboard to download offline speech assets."
            )
            return
        }

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            Notifier.warn("No active microphone input device was found.")
            return
        }

        let req = SFSpeechAudioBufferRecognitionRequest()
        Self.configureRecognitionRequest(req)
        request = req

        let forwarder = AudioBufferForwarder(request: req)
        input.removeTap(onBus: 0)
        input.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: format,
            block: Self.makeTapBlock { buffer in
                forwarder.append(buffer)
            }
        )

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            request = nil
            Notifier.warn("Couldn't start the microphone: \(error.localizedDescription)")
            return
        }

        let currentSession = UUID()
        sessionID = currentSession
        transcript = ""
        isRecording = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let formatted = result?.bestTranscription.formattedString
            let isFinal = (result?.isFinal == true)
            let hasError = (error != nil)
            Task { @MainActor in
                guard let self, self.sessionID == currentSession else { return }
                if let formatted {
                    self.transcript = formatted
                    self.transcriptRevision &+= 1
                }
                if hasError || isFinal { self.stop() }
            }
        }
    }

    func stop() {
        pendingStartID = nil
        guard isRecording else { return }
        sessionID = UUID()
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
        isRecording = false
    }
}
