import Foundation
#if canImport(Speech)
import Speech
import AVFoundation
#endif

/// 100% on-device speech-to-text wrapper for voice capture & dictation.
///
/// On macOS 26 / iOS 26+, automatically prefers Apple's next-generation
/// on-device `SpeechAnalyzer` + `SpeechTranscriber` neural engine when
/// the local speech asset is installed, falling back seamlessly to
/// on-device `SFSpeechRecognizer` (`requiresOnDeviceRecognition = true`)
/// so voice audio never leaves the device.
@MainActor
final class SpeechRecognizer: ObservableObject {

    enum AvailabilityState: Equatable {
        case ready
        case awaitingPermission
        case denied(String)
        case unsupported(String)
    }

    @Published private(set) var transcript: String = ""
    @Published private(set) var isRecording: Bool = false
    @Published private(set) var availability: AvailabilityState = .awaitingPermission

    /// Refresh permission + on-device engine state. Call once before recording.
    func prepare() async {
        #if canImport(Speech)
        await refreshAvailability()
        #else
        availability = .unsupported("Speech recognition is not available on this platform.")
        #endif
    }

    /// Start streaming partial transcripts into `transcript`.
    func start() {
        #if canImport(Speech)
        startInternal()
        #endif
    }

    /// Stop the recording session and finalize the transcript.
    func stop() {
        #if canImport(Speech)
        stopInternal()
        #endif
    }

    /// Reset the transcript.
    func clear() {
        transcript = ""
        finalizedPrefix = ""
    }

    // MARK: - Speech-framework backing

    #if canImport(Speech)
    private let legacyRecognizer = SFSpeechRecognizer(locale: .current)
    private let audioEngine = AVAudioEngine()
    private var legacyRequest: SFSpeechAudioBufferRecognitionRequest?
    private var legacyTask: SFSpeechRecognitionTask?

    // Next-gen `SpeechAnalyzer` + `SpeechTranscriber` state (OS 26+).
    private var analyzerLocale: Locale?
    private var useModernAnalyzer: Bool = false
    private var modernStopTask: Task<Void, Never>?
    private var modernStreamContinuation: Any? // AsyncStream<AnalyzerInput>.Continuation
    private var modernAnalyzerRef: Any?        // SpeechAnalyzer
    private var finalizedPrefix: String = ""

    private func refreshAvailability() async {
        // Check if Apple's modern on-device SpeechTranscriber asset is installed (OS 26+).
        if #available(macOS 26, iOS 26, visionOS 26, *) {
            if SpeechTranscriber.isAvailable,
               let locale = await SpeechTranscriber.supportedLocale(equivalentTo: .current) {
                let probe = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
                let status = await AssetInventory.status(forModules: [probe])
                if status == .installed {
                    analyzerLocale = locale
                    useModernAnalyzer = true
                }
            }
        }

        if !useModernAnalyzer {
            guard let legacyRecognizer, legacyRecognizer.isAvailable else {
                availability = .unsupported("On-device speech recognition is not available.")
                return
            }
            let speechStatus = await withCheckedContinuation { (cont: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { @Sendable status in
                    cont.resume(returning: status)
                }
            }
            switch speechStatus {
            case .authorized: break
            case .denied:        availability = .denied("Speech recognition is denied. Enable it in Settings."); return
            case .restricted:    availability = .denied("Speech recognition is restricted on this device.");     return
            case .notDetermined: availability = .awaitingPermission; return
            @unknown default:    availability = .denied("Unknown speech-permission status."); return
            }
        }

        let micGranted = await requestMicrophonePermission()
        guard micGranted else {
            availability = .denied("Microphone access is denied. Enable it in Settings.")
            return
        }
        availability = .ready
    }

    private func requestMicrophonePermission() async -> Bool {
        #if os(iOS) || os(visionOS)
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            AVAudioApplication.requestRecordPermission { @Sendable granted in
                cont.resume(returning: granted)
            }
        }
        #else
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized: return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
        #endif
    }

    private func startInternal() {
        guard availability == .ready, !isRecording else { return }

        #if os(iOS) || os(visionOS)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.record, mode: .measurement, options: [.duckOthers])
        try? session.setActive(true, options: .notifyOthersOnDeactivation)
        #endif

        if #available(macOS 26, iOS 26, visionOS 26, *), useModernAnalyzer, let locale = analyzerLocale {
            startModernAnalyzer(locale: locale)
        } else {
            startLegacyOnDevice()
        }
    }

    // MARK: - Next-gen on-device SpeechAnalyzer + SpeechTranscriber (OS 26+)

    @available(macOS 26, iOS 26, visionOS 26, *)
    private func startModernAnalyzer(locale: Locale) {
        finalizedPrefix = ""
        isRecording = true

        modernStopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let transcriber = SpeechTranscriber(locale: locale, preset: .progressiveTranscription)
            let analyzer = SpeechAnalyzer(modules: [transcriber])
            self.modernAnalyzerRef = analyzer

            let inputNode = audioEngine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            let targetFormat = await SpeechAnalyzer.bestAvailableAudioFormat(
                compatibleWith: [transcriber],
                considering: inputFormat
            ) ?? inputFormat

            let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
            self.modernStreamContinuation = continuation

            let converter: AVAudioConverter? = (targetFormat != inputFormat)
                ? AVAudioConverter(from: inputFormat, to: targetFormat)
                : nil

            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { @Sendable buffer, _ in
                if let conv = converter,
                   let converted = Self.convert(buffer: buffer, using: conv, to: targetFormat) {
                    continuation.yield(AnalyzerInput(buffer: converted))
                } else {
                    continuation.yield(AnalyzerInput(buffer: buffer))
                }
            }

            audioEngine.prepare()
            do {
                try audioEngine.start()
                try await analyzer.start(inputSequence: stream)
            } catch {
                self.stopInternal()
                self.availability = .denied("Couldn't start on-device speech engine: \(error.localizedDescription)")
                return
            }

            do {
                for try await result in transcriber.results {
                    if Task.isCancelled { break }
                    let piece = String(result.text.characters)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if result.isFinal {
                        if !piece.isEmpty {
                            self.finalizedPrefix = self.finalizedPrefix.isEmpty
                                ? piece
                                : self.finalizedPrefix + " " + piece
                        }
                        self.transcript = self.finalizedPrefix
                    } else {
                        self.transcript = self.finalizedPrefix.isEmpty
                            ? piece
                            : (piece.isEmpty ? self.finalizedPrefix : self.finalizedPrefix + " " + piece)
                    }
                }
            } catch {
                // Cancellation or normal end-of-stream.
            }
        }
    }

    private nonisolated static func convert(buffer: AVAudioPCMBuffer,
                                            using converter: AVAudioConverter,
                                            to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let ratio = format.sampleRate / max(buffer.format.sampleRate, 1)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return nil
        }
        var consumed = false
        var err: NSError?
        converter.convert(to: output, error: &err) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        return err == nil && output.frameLength > 0 ? output : nil
    }

    // MARK: - Legacy on-device SFSpeechRecognizer fallback

    private func startLegacyOnDevice() {
        guard let legacyRecognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.requiresOnDeviceRecognition = true
        self.legacyRequest = req

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        nonisolated(unsafe) let request = req
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { @Sendable buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            availability = .denied("Couldn't start audio engine: \(error.localizedDescription)")
            return
        }

        isRecording = true
        legacyTask = legacyRecognizer.recognitionTask(with: req) { @Sendable [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let hasError = error != nil
            Task { @MainActor [weak self] in
                if let text { self?.transcript = text }
                if hasError || isFinal { self?.cleanupLegacyTask() }
            }
        }
    }

    private func stopInternal() {
        guard isRecording else { return }
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)

        if #available(macOS 26, iOS 26, visionOS 26, *) {
            if let cont = modernStreamContinuation as? AsyncStream<AnalyzerInput>.Continuation {
                cont.finish()
            }
            if let analyzer = modernAnalyzerRef as? SpeechAnalyzer {
                Task { try? await analyzer.finalizeAndFinishThroughEndOfInput() }
            }
        }
        modernStreamContinuation = nil
        modernAnalyzerRef = nil
        modernStopTask?.cancel()
        modernStopTask = nil

        legacyRequest?.endAudio()
        isRecording = false

        #if os(iOS) || os(visionOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        #endif
    }

    private func cleanupLegacyTask() {
        legacyTask?.cancel()
        legacyTask = nil
        legacyRequest = nil
        isRecording = false
    }
    #endif
}
