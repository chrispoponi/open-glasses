import AVFoundation
import Foundation
import Speech
import UIKit

/// Native iOS Voice Engine for Open Smart Glasses.
/// Uses Apple's standard `.playAndRecord` dictation during listening, cleanly deactivates HFP SCO on stop
/// so glasses return to full-volume Bluetooth A2DP stereo, and plays AI responses on pure `.playback`
/// (identical to Apple Music / YouTube / Safari).
@MainActor
final class VoiceEngine: NSObject, ObservableObject {
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false
    @Published var liveTranscript: String = ""
    @Published var voiceEnabled: Bool = true
    @Published var instantOnDeviceVoice: Bool = false
    @Published var autoRelisten: Bool = false
    @Published var useGlassesMicHFP: Bool = true
    @Published var silenceDelaySeconds: Double = 1.1 {
        didSet {
            if silenceDelaySeconds <= 0 {
                silenceTimer?.invalidate()
                silenceTimer = nil
            }
        }
    }
    @Published var voiceStatusText: String = "Tap Speak or type below"
    @Published var currentOutputName: String = "Checking audio..."
    @Published var audioRouteDetail: String = ""
    @Published var isUsingBluetoothAudio: Bool = false

    var onFinalTranscript: ((String) -> Void)?

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var activeRecognitionID: UUID?
    private var isStartingListening: Bool = false
    private var silenceTimer: Timer?

    private var audioPlayer: AVAudioPlayer?
    private let speechSynthesizer = AVSpeechSynthesizer()
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?

    override init() {
        super.init()
        speechSynthesizer.delegate = self
        speechSynthesizer.usesApplicationAudioSession = true
        installAudioSessionObservers()
        activatePurePlaybackSession()
    }

    deinit {
        if let obs = interruptionObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    // MARK: - Bluetooth Glasses Audio Route Management

    /// Pure media playback session — 100% identical to Apple Music, YouTube, and Safari.
    /// Automatically routes to paired Bluetooth A2DP glasses speakers at full volume.
    func activatePurePlaybackSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try? session.setPreferredInput(nil)
            try session.setCategory(.playback, mode: .default, options: [])
            try session.overrideOutputAudioPort(.none)
            try session.setActive(true)
        } catch {
            audioRouteDetail = "Playback session error: \(error.localizedDescription)"
        }
        refreshAudioRouteInfo()
    }

    func refreshAudioRouteInfo() {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let inputs = session.currentRoute.inputs
        let outSummary = outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: ", ")
        let inSummary = inputs.map { "\($0.portName)" }.joined(separator: ", ")
        audioRouteDetail = "Out: \(outSummary.isEmpty ? "None" : outSummary) | In: \(inSummary.isEmpty ? "None" : inSummary)"

        if let btOut = outputs.first(where: { Self.isBluetoothPort($0.portType) }) {
            currentOutputName = btOut.portName
            isUsingBluetoothAudio = true
        } else if let first = outputs.first {
            currentOutputName = first.portName
            isUsingBluetoothAudio = false
        } else {
            currentOutputName = "iPhone Speaker"
            isUsingBluetoothAudio = false
        }
    }

    private static func isBluetoothPort(_ port: AVAudioSession.Port) -> Bool {
        port == .bluetoothA2DP || port == .bluetoothHFP || port == .bluetoothLE
    }

    func testGlassesAudio() {
        if isListening {
            stopListening(sendIfNonEmpty: false)
        }
        stopSpeaking()

        Task {
            // Release any prior session briefly so iOS locks onto A2DP Bluetooth glasses cleanly
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            try? await Task.sleep(nanoseconds: 180_000_000)
            activatePurePlaybackSession()

            if let wav = Self.makeTestChimeWAV(), let player = try? AVAudioPlayer(data: wav) {
                player.volume = 1.0
                player.prepareToPlay()
                audioPlayer = player
                player.play()
            }

            let routeMsg = isUsingBluetoothAudio
                ? "Audio is routed to \(currentOutputName)."
                : "Audio is routed to \(currentOutputName). Tap the AirPlay icon to choose your glasses."
            try? await Task.sleep(nanoseconds: 380_000_000)
            speakFallback(text: "Open Smart Glasses check. \(routeMsg)")
        }
    }

    private static func makeTestChimeWAV() -> Data? {
        let sampleRate = 22_050
        let duration = 0.28
        let count = Int(Double(sampleRate) * duration)
        var pcm = Data(capacity: count * 2)
        for i in 0..<count {
            let t = Double(i) / Double(sampleRate)
            let freq = t < 0.14 ? 587.33 : 880.0
            let env = min(1.0, t / 0.015) * min(1.0, (duration - t) / 0.04)
            let sample = Int16(max(-32767, min(32767, sin(2.0 * .pi * freq * t) * env * 22000.0)))
            var le = sample.littleEndian
            withUnsafeBytes(of: &le) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        let byteRate = UInt32(sampleRate * 2)
        let dataSize = UInt32(pcm.count)
        let chunkSize = 36 + dataSize
        wav.append(contentsOf: "RIFF".utf8)
        var cs = chunkSize.littleEndian; withUnsafeBytes(of: &cs) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "WAVEfmt ".utf8)
        var fmtLen: UInt32 = 16; fmtLen = fmtLen.littleEndian; withUnsafeBytes(of: &fmtLen) { wav.append(contentsOf: $0) }
        var audioFmt: UInt16 = 1; audioFmt = audioFmt.littleEndian; withUnsafeBytes(of: &audioFmt) { wav.append(contentsOf: $0) }
        var channels: UInt16 = 1; channels = channels.littleEndian; withUnsafeBytes(of: &channels) { wav.append(contentsOf: $0) }
        var sr = UInt32(sampleRate).littleEndian; withUnsafeBytes(of: &sr) { wav.append(contentsOf: $0) }
        var br = byteRate.littleEndian; withUnsafeBytes(of: &br) { wav.append(contentsOf: $0) }
        var ba: UInt16 = 2; ba = ba.littleEndian; withUnsafeBytes(of: &ba) { wav.append(contentsOf: $0) }
        var bps: UInt16 = 16; bps = bps.littleEndian; withUnsafeBytes(of: &bps) { wav.append(contentsOf: $0) }
        wav.append(contentsOf: "data".utf8)
        var ds = dataSize.littleEndian; withUnsafeBytes(of: &ds) { wav.append(contentsOf: $0) }
        wav.append(pcm)
        return wav
    }

    private func installAudioSessionObservers() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .began {
                    if self.isListening { self.stopListening(sendIfNonEmpty: false) }
                    if self.isSpeaking { self.stopSpeaking() }
                    self.voiceStatusText = "Audio interrupted — tap Speak when ready"
                }
                self.refreshAudioRouteInfo()
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo,
                  let reasonVal = info[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.refreshAudioRouteInfo()
                if reason == .oldDeviceUnavailable && self.isListening {
                    self.stopListening(sendIfNonEmpty: !self.liveTranscript.isEmpty)
                }
            }
        }
    }

    // MARK: - Reliable Tap-to-Speak Speech Recognition

    func toggleListening() {
        if isListening {
            stopListening(sendIfNonEmpty: true)
        } else {
            Task { await startListening() }
        }
    }

    func startListening() async {
        guard !isListening && !isStartingListening else { return }
        isStartingListening = true
        defer { isStartingListening = false }

        stopSpeaking()

        let speechAuth = await requestSpeechPermission()
        guard speechAuth == .authorized else {
            voiceStatusText = "Enable Speech Recognition in iOS Settings → PDG."
            return
        }

        let micAllowed = await requestMicPermission()
        guard micAllowed else {
            voiceStatusText = "Enable Microphone in iOS Settings → PDG."
            return
        }

        guard let recognizer = speechRecognizer, recognizer.isAvailable else {
            voiceStatusText = "iOS Speech Recognizer unavailable right now."
            return
        }

        cleanupRecognitionPipeline()
        voiceStatusText = "Opening microphone..."

        // Cleanly release any prior .playback session before entering .playAndRecord
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)

        // Attempt 1: Try Glasses Mic (HFP) when enabled; poll up to 1.2s with fresh AVAudioEngine instances
        var readyEngine: AVAudioEngine? = nil
        if useGlassesMicHFP {
            readyEngine = await openFreshInputEngine(
                options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker],
                preferBuiltInMic: false,
                maxAttempts: 6
            )
        }

        // Attempt 2: Automatic seamless fallback to iPhone Built-In Mic (keeps Bluetooth A2DP glasses speakers active!)
        if readyEngine == nil {
            readyEngine = await openFreshInputEngine(
                options: [.allowBluetoothA2DP, .defaultToSpeaker],
                preferBuiltInMic: true,
                maxAttempts: 4
            )
        }

        guard let engine = readyEngine else {
            voiceStatusText = "Could not open microphone — check iOS Settings → PDG."
            activatePurePlaybackSession()
            return
        }

        audioEngine = engine
        refreshAudioRouteInfo()

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // Allow Apple's standard Speech Recognition (on-device when ready, automatic cloud fallback if offline model missing)
        request.requiresOnDeviceRecognition = false
        recognitionRequest = request

        let inputNode = engine.inputNode
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak request] buffer, _ in
            request?.append(buffer)
        }

        engine.prepare()
        do {
            try engine.start()
        } catch {
            cleanupRecognitionPipeline()
            activatePurePlaybackSession()
            voiceStatusText = "Mic start failed: \(error.localizedDescription)"
            return
        }

        let sessionID = UUID()
        activeRecognitionID = sessionID
        liveTranscript = ""
        isListening = true
        let activeMicName = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portName ?? "Mic"
        voiceStatusText = "Listening (\(activeMicName))... speak now"
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.activeRecognitionID == sessionID else { return }
                if let result {
                    let spoken = result.bestTranscription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !spoken.isEmpty {
                        self.liveTranscript = spoken
                        self.armSilenceTimer()
                    }
                    if result.isFinal && self.isListening {
                        self.stopListening(sendIfNonEmpty: true)
                        return
                    }
                }
                if let error, self.isListening {
                    if !self.liveTranscript.isEmpty {
                        self.stopListening(sendIfNonEmpty: true)
                    } else {
                        self.stopListening(sendIfNonEmpty: false)
                        self.voiceStatusText = "Speech stopped: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func stopListening(sendIfNonEmpty: Bool) {
        let captured = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        activeRecognitionID = nil
        cleanupRecognitionPipeline()
        isListening = false
        UIImpactFeedbackGenerator(style: .light).impactOccurred()

        // Cleanly release HFP recording session, then re-lock pure A2DP stereo playback while Antigravity thinks!
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 220_000_000)
            guard let self, !self.isListening else { return }
            self.activatePurePlaybackSession()
        }

        if sendIfNonEmpty && !captured.isEmpty {
            voiceStatusText = "Sending to Antigravity..."
            onFinalTranscript?(captured)
        } else {
            voiceStatusText = "Tap Speak or type below"
        }
    }

    func stopAllAudio() {
        autoRelisten = false
        if isListening {
            stopListening(sendIfNonEmpty: false)
        }
        stopSpeaking()
    }

    private func armSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        guard silenceDelaySeconds > 0 else { return }
        silenceTimer = Timer.scheduledTimer(withTimeInterval: silenceDelaySeconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isListening, self.silenceDelaySeconds > 0 else { return }
                self.stopListening(sendIfNonEmpty: true)
            }
        }
    }

    /// Allocates a brand-new AVAudioEngine after configuring AVAudioSession so iOS 18/26 HAL never sticks on a 0Hz cached input bus.
    private func openFreshInputEngine(
        options: AVAudioSession.CategoryOptions,
        preferBuiltInMic: Bool,
        maxAttempts: Int
    ) async -> AVAudioEngine? {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: options)
            if preferBuiltInMic,
               let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                try? session.setPreferredInput(builtIn)
            } else {
                try? session.setPreferredInput(nil)
            }
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            return nil
        }

        for attempt in 0..<maxAttempts {
            if attempt > 0 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            let engine = AVAudioEngine()
            let fmt = engine.inputNode.outputFormat(forBus: 0)
            if fmt.sampleRate > 0 && fmt.channelCount > 0 {
                return engine
            }
        }
        return nil
    }

    private func cleanupRecognitionPipeline() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        if let engine = audioEngine {
            if engine.isRunning {
                engine.stop()
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.reset()
        }
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    // MARK: - Playback (Pure Apple-Music-Style A2DP Bluetooth Stereo)

    func playNeuralResponse(audioBase64: String?, fallbackText: String) {
        guard voiceEnabled else { return }
        if isListening {
            stopListening(sendIfNonEmpty: false)
        }
        stopSpeaking()
        activatePurePlaybackSession()

        if !instantOnDeviceVoice,
           let b64 = audioBase64,
           !b64.isEmpty,
           let mp3Data = Data(base64Encoded: b64) {
            do {
                let player = try AVAudioPlayer(data: mp3Data)
                player.delegate = self
                player.volume = 1.0
                player.prepareToPlay()
                if player.play() {
                    audioPlayer = player
                    isSpeaking = true
                    voiceStatusText = "Speaking on \(currentOutputName)..."
                    return
                }
            } catch {
                // Fall back to on-device speech synthesizer
            }
        }

        speakFallback(text: fallbackText)
    }

    func speakFallback(text: String) {
        let clean = text
            .replacingOccurrences(of: "```", with: "")
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "#", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        activatePurePlaybackSession()
        let utterance = AVSpeechUtterance(string: String(clean.prefix(600)))
        utterance.voice = Self.bestEnglishVoice()
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 1.05
        utterance.volume = 1.0
        isSpeaking = true
        voiceStatusText = "Speaking on \(currentOutputName)..."
        speechSynthesizer.speak(utterance)
    }

    private static func bestEnglishVoice() -> AVSpeechSynthesisVoice? {
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix("en-US") }
        let preferredNames = ["Evan", "Nathan", "Aaron", "Alex", "Tom", "Nicky"]
        for name in preferredNames {
            if let match = voices.first(where: { $0.name.localizedCaseInsensitiveContains(name) && $0.quality == .premium }) {
                return match
            }
            if let match = voices.first(where: { $0.name.localizedCaseInsensitiveContains(name) && $0.quality == .enhanced }) {
                return match
            }
        }
        if let male = voices.first(where: { $0.gender == .male && ($0.quality == .premium || $0.quality == .enhanced) }) {
            return male
        }
        if let maleAny = voices.first(where: { $0.gender == .male }) {
            return maleAny
        }
        return AVSpeechSynthesisVoice(language: "en-US")
    }

    func stopSpeaking() {
        if audioPlayer?.isPlaying == true {
            audioPlayer?.stop()
        }
        audioPlayer = nil
        if speechSynthesizer.isSpeaking {
            speechSynthesizer.stopSpeaking(at: .immediate)
        }
        isSpeaking = false
    }

    private func handlePlaybackFinished() {
        audioPlayer = nil
        isSpeaking = false
        voiceStatusText = "Ready — tap Speak anytime"
        if autoRelisten {
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 450_000_000)
                guard let self, self.autoRelisten, !self.isListening, !self.isSpeaking else { return }
                await self.startListening()
            }
        }
    }

    private func requestSpeechPermission() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { status in
                cont.resume(returning: status)
            }
        }
    }

    private func requestMicPermission() async -> Bool {
        if #available(iOS 17.0, *) {
            return await AVAudioApplication.requestRecordPermission()
        } else {
            return await withCheckedContinuation { cont in
                AVAudioSession.sharedInstance().requestRecordPermission { ok in
                    cont.resume(returning: ok)
                }
            }
        }
    }
}

extension VoiceEngine: AVAudioPlayerDelegate {
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.handlePlaybackFinished()
        }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in
            self.audioPlayer = nil
            self.isSpeaking = false
            self.voiceStatusText = "Audio decode error — ready"
        }
    }
}

extension VoiceEngine: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.handlePlaybackFinished()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
        }
    }
}
