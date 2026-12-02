import AVKit
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Zero-OOM File Transferable for PhotosPicker (Photos & Videos)

struct PickedMediaFile: Transferable {
    let url: URL
    let isVideo: Bool

    private static func safeExtension(from url: URL, fallback: String) -> String {
        let cleaned = url.pathExtension.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let allowed = Set(["jpg", "jpeg", "png", "webp", "heic", "mp4", "mov", "m4v"])
        return allowed.contains(cleaned) ? cleaned : fallback
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = safeExtension(from: received.file, fallback: "mp4")
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: tmp)
            return Self(url: tmp, isVideo: true)
        }
        FileRepresentation(importedContentType: .image) { received in
            let ext = safeExtension(from: received.file, fallback: "jpg")
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("picked_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: tmp)
            return Self(url: tmp, isVideo: false)
        }
    }
}

// MARK: - Root Container

struct ContentView: View {
    @EnvironmentObject var ble: FlowLiteBLEManager
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @EnvironmentObject var voice: VoiceEngine
    @EnvironmentObject var media: LocalMediaStore
    @EnvironmentObject var proStore: ProUnlockStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var selectedTab: StudioTab = .ai

    var body: some View {
        Group {
            if bridge.isAppLocked {
                VStack(spacing: 20) {
                    Spacer()
                    Image(systemName: "faceid")
                        .font(.system(size: 54))
                        .foregroundStyle(.cyan)
                    Text("Open Smart Glasses Locked")
                        .font(.title2.bold())
                        .foregroundStyle(.white)
                    Button {
                        Task { await bridge.unlockAppWithDeviceAuth() }
                    } label: {
                        Label("Unlock with Face ID / Passcode", systemImage: "lock.open.fill")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 24)
                            .padding(.vertical, 14)
                            .background(.cyan)
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(red: 0.04, green: 0.05, blue: 0.09).ignoresSafeArea())
            } else {
                mainStudioTabs
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $proStore.showPaywall) {
            ProUnlockSheet()
                .environmentObject(proStore)
        }
        .onAppear {
            ble.ensureAutoReconnect()
            voice.onFinalTranscript = { spoken in
                guard proStore.isProUnlocked else {
                    proStore.showPaywall = true
                    return
                }
                Task {
                    await bridge.askAntigravity(
                        prompt: spoken,
                        voiceEnabled: voice.voiceEnabled,
                        requestRemoteTTS: !voice.instantOnDeviceVoice
                    ) { b64, reply in
                        voice.playNeuralResponse(audioBase64: b64, fallbackText: reply)
                    }
                }
            }
        }
        .onChange(of: bridge.isAuthenticated) { _, authed in
            if !authed {
                voice.stopAllAudio()
            } else {
                ble.ensureAutoReconnect()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                voice.refreshAudioRouteInfo()
                ble.ensureAutoReconnect()
            }
        }
        .onChange(of: voice.isUsingBluetoothAudio) { _, btActive in
            if btActive {
                ble.ensureAutoReconnect()
            }
        }
    }

    private var mainStudioTabs: some View {
        TabView(selection: $selectedTab) {
            AITabView(selectedTab: $selectedTab)
                .tabItem { Label("AI", systemImage: "mic.fill") }
                .tag(StudioTab.ai)

            CaptureTabView(selectedTab: $selectedTab)
                .tabItem { Label("Pic / Vid", systemImage: "camera.fill") }
                .tag(StudioTab.capture)

            ExportTabView()
                .tabItem { Label("Export", systemImage: "square.and.arrow.up.fill") }
                .tag(StudioTab.export)

            BluetoothSecurityTabView()
                .tabItem { Label("Bluetooth", systemImage: "dot.radiowaves.left.and.right") }
                .tag(StudioTab.bluetooth)
        }
        .tint(Color(red: 0.22, green: 0.74, blue: 0.97))
    }
}

// MARK: - Lock Screen (Multi-Profile Profiles + Password + Face ID)

struct LoginGateView: View {
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @EnvironmentObject var ble: FlowLiteBLEManager
    @State private var passwordInput: String = ""
    @State private var urlInput: String = ""
    @State private var showURLField: Bool = false

    private func profileTint(_ p: UserProfile) -> Color {
        switch p {
        case .primary: return .cyan
        case .member2: return Color(red: 0.96, green: 0.56, blue: 0.72)
        case .member3: return Color(red: 0.20, green: 0.83, blue: 0.60)
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.04, green: 0.05, blue: 0.09), Color(red: 0.07, green: 0.10, blue: 0.16)],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 18) {
                Spacer()

                VStack(spacing: 8) {
                    ZStack {
                        Circle()
                            .fill(profileTint(bridge.activeProfile).opacity(0.16))
                            .frame(width: 74, height: 74)
                        Image(systemName: "eyeglasses")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundStyle(profileTint(bridge.activeProfile))
                    }
                    Text("PDG")
                        .font(.largeTitle.bold())
                        .foregroundStyle(.white)
                    Text("Open Smart Glasses")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.cyan)
                }

                // Symmetrical 3-Profile Switcher (Primary · Profile 2 · Profile 3)
                VStack(spacing: 8) {
                    Text("SELECT PROFILE")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)

                    HStack(spacing: 8) {
                        ForEach(UserProfile.allCases) { prof in
                            let selected = bridge.activeProfile == prof
                            let tint = profileTint(prof)
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    bridge.selectProfile(prof)
                                    ble.setActiveProfile(prof)
                                    urlInput = bridge.bridgeURLString
                                    passwordInput = ""
                                }
                            } label: {
                                VStack(spacing: 5) {
                                    Image(systemName: prof.systemIcon)
                                        .font(.title3)
                                    Text(prof.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 11)
                                .background(selected ? tint.opacity(0.22) : Color.white.opacity(0.05))
                                .foregroundStyle(selected ? tint : .secondary)
                                .clipShape(RoundedRectangle(cornerRadius: 13))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 13)
                                        .stroke(selected ? tint : Color.white.opacity(0.09), lineWidth: selected ? 1.5 : 1)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Text(bridge.activeProfile.roleSubtitle)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 20)

                VStack(spacing: 13) {
                    if bridge.hasSavedKeychainPassword {
                        Button {
                            Task { await bridge.unlockWithBiometrics() }
                        } label: {
                            HStack {
                                Image(systemName: "faceid")
                                Text("Unlock as \(bridge.activeProfile.displayName)")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                            .background(profileTint(bridge.activeProfile))
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .disabled(bridge.isLoggingIn)
                    }

                    SecureField("\(bridge.activeProfile.displayName)'s Password", text: $passwordInput)
                        .textContentType(.password)
                        .padding(14)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )
                        .onSubmit {
                            submitLogin()
                        }

                    if showURLField {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(bridge.activeProfile.displayName)'s Mac Antigravity URL")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            TextField("https://your-bridge.example.com", text: $urlInput)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.footnote.monospaced())
                                .padding(12)
                                .background(Color.white.opacity(0.06))
                                .clipShape(RoundedRectangle(cornerRadius: 10))
                        }
                    }

                    Button {
                        submitLogin()
                    } label: {
                        HStack {
                            if bridge.isLoggingIn {
                                ProgressView().tint(.white)
                            } else {
                                Image(systemName: "lock.open.fill")
                            }
                            Text(bridge.isLoggingIn ? "Signing In..." : "Sign In as \(bridge.activeProfile.displayName)")
                                .fontWeight(.semibold)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(Color.white.opacity(0.14))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .disabled(bridge.isLoggingIn)

                    Button {
                        withAnimation { showURLField.toggle() }
                    } label: {
                        Text(showURLField ? "Hide Mac URL" : "Link \(bridge.activeProfile.displayName)'s Mac Bridge URL")
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }

                    Button {
                        bridge.enterLocalOnlyMode()
                    } label: {
                        Text("Continue in Local Glasses Mode (No Sign-In)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 2)

                    Button {
                        bridge.enterDirectAIMode(.anthropic)
                    } label: {
                        Text("Use Direct AI (Claude · OpenAI · Gemini · Ollama)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.mint)
                    }

                    if !bridge.authErrorMessage.isEmpty {
                        Text(bridge.authErrorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(18)
                .background(Color.white.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 20))
                .overlay(
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(Color.white.opacity(0.10), lineWidth: 1)
                )
                .padding(.horizontal, 20)

                Spacer()
            }
        }
        .onAppear {
            urlInput = bridge.bridgeURLString
            ble.setActiveProfile(bridge.activeProfile)
        }
    }

    private func submitLogin() {
        let trimmedURL = urlInput.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedURL.isEmpty {
            let (ok, err) = bridge.saveBridgeURL(trimmedURL)
            if !ok {
                bridge.authErrorMessage = err
                return
            }
        }
        let pw = passwordInput
        Task {
            let success = await bridge.login(password: pw, saveToKeychain: true)
            if success {
                passwordInput = ""
            }
        }
    }
}

// MARK: - Tab 1: AI Voice + Vision Assistant (Symmetrical Apple-Grade Layout)

struct AITabView: View {
    @EnvironmentObject var ble: FlowLiteBLEManager
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @EnvironmentObject var voice: VoiceEngine
    @EnvironmentObject var proStore: ProUnlockStore
    @Binding var selectedTab: StudioTab

    @State private var typedPrompt: String = ""
    @State private var showFolderPicker: Bool = false
    @FocusState private var isComposerFocused: Bool

    private var silenceBadgeText: String {
        voice.silenceDelaySeconds == 0
            ? "Auto-Send: Manual"
            : "Auto-Send: \(String(format: "%.1f", voice.silenceDelaySeconds))s"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.05, blue: 0.09), Color(red: 0.06, green: 0.08, blue: 0.14)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                VStack(spacing: 10) {
                    // 0. Symmetrical Mac Project Folder Selector (Select before starting a conversation)
                    Button {
                        showFolderPicker = true
                        Task { await bridge.fetchWorkspaceFolders() }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "folder.fill")
                                .font(.subheadline)
                                .foregroundStyle(.cyan)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("PROJECT FOLDER")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                                Text(bridge.selectedFolderName)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                            HStack(spacing: 3) {
                                Text("Change")
                                    .font(.caption.weight(.semibold))
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.bold))
                            }
                            .foregroundStyle(.cyan)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.07))
                        .clipShape(RoundedRectangle(cornerRadius: 13))
                        .overlay(
                            RoundedRectangle(cornerRadius: 13)
                                .stroke(Color.cyan.opacity(0.28), lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16)
                    .padding(.top, 4)

                    // 1. Exact 50/50 Symmetrical AI Tier Switcher
                    HStack(spacing: 6) {
                        ForEach(AITier.allCases, id: \.self) { tier in
                            let selected = bridge.selectedTier == tier
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    bridge.selectedTier = tier
                                }
                            } label: {
                                Text(tier == .agent ? "🚀 Mac Agent ($0)" : "⚡ Fast Tools ($0)")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 36)
                                    .background(selected ? Color.cyan : Color.clear)
                                    .foregroundStyle(selected ? .black : .secondary)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(4)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 13))
                    .overlay(
                        RoundedRectangle(cornerRadius: 13)
                            .stroke(Color.white.opacity(0.09), lineWidth: 1)
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 4)

                    // 2. Exact 50/50 Symmetrical Lens Controls
                    HStack(spacing: 12) {
                        Button {
                            guard proStore.isProUnlocked else {
                                proStore.showPaywall = true
                                return
                            }
                            Task {
                                if let url = await ble.snapAIPhoto() {
                                    bridge.stagePendingMedia(url: url, kind: "photo")
                                    await bridge.askAntigravity(
                                        prompt: "Describe what my smart glasses are looking at right now in 2 crisp sentences.",
                                        voiceEnabled: voice.voiceEnabled,
                                        requestRemoteTTS: !voice.instantOnDeviceVoice
                                    ) { b64, reply in
                                        voice.playNeuralResponse(audioBase64: b64, fallbackText: reply)
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: "eye.fill")
                                    .font(.subheadline.weight(.semibold))
                                Text(ble.isSnappingPhoto ? "Snapping..." : "Snap & Ask")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(ble.isReady ? Color.cyan.opacity(0.18) : Color.white.opacity(0.05))
                            .foregroundStyle(ble.isReady ? .cyan : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                            .overlay(
                                RoundedRectangle(cornerRadius: 13)
                                    .stroke(ble.isReady ? Color.cyan.opacity(0.35) : Color.white.opacity(0.08), lineWidth: 1)
                            )
                        }
                        .disabled(!ble.isReady || ble.isSnappingPhoto || bridge.isBusyAI)

                        Button {
                            if ble.isRecordingVideo {
                                ble.stopVideo()
                            } else {
                                ble.startVideo(durationSeconds: 60)
                            }
                        } label: {
                            HStack(spacing: 7) {
                                Image(systemName: ble.isRecordingVideo ? "stop.circle.fill" : "video.fill")
                                    .font(.subheadline.weight(.semibold))
                                Text(ble.isRecordingVideo ? "Stop (\(ble.recordingSeconds)s)" : "Rec Video")
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(ble.isRecordingVideo ? Color.red.opacity(0.26) : (ble.isReady ? Color.white.opacity(0.08) : Color.white.opacity(0.05)))
                            .foregroundStyle(ble.isRecordingVideo ? .red : (ble.isReady ? .white : .secondary))
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                            .overlay(
                                RoundedRectangle(cornerRadius: 13)
                                    .stroke(ble.isRecordingVideo ? Color.red.opacity(0.5) : Color.white.opacity(0.09), lineWidth: 1)
                            )
                        }
                        .disabled(!ble.isReady)
                    }
                    .padding(.horizontal, 16)

                    // Symmetrical Live Audio Output & Glasses Route Strip (1-tap AirPlay / Bluetooth Picker)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Image(systemName: voice.isUsingBluetoothAudio ? "headphones" : "iphone.radiowaves.left.and.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(voice.isUsingBluetoothAudio ? .green : .orange)

                            Text(voice.isUsingBluetoothAudio
                                 ? "Audio: \(voice.currentOutputName)"
                                 : "Audio: \(voice.currentOutputName) · Tap icon to pick Glasses")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(voice.isUsingBluetoothAudio ? .green : .orange)
                                .lineLimit(1)

                            Spacer(minLength: 4)

                            AudioRoutePickerButton()
                                .frame(width: 26, height: 26)
                        }

                        if !voice.isUsingBluetoothAudio {
                            Text("Not listed in AirPlay? Pair FLOW LITE Audio in iPhone Settings → Bluetooth (separate from app BLE).")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background((voice.isUsingBluetoothAudio ? Color.green : Color.orange).opacity(0.11))
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke((voice.isUsingBluetoothAudio ? Color.green : Color.orange).opacity(0.28), lineWidth: 1)
                    )
                    .padding(.horizontal, 16)

                    // Optional centered BLE status bar (1-tap instant reconnect right from AI tab)
                    if !ble.isReady {
                        HStack(spacing: 8) {
                            Button {
                                isComposerFocused = false
                                ble.connectSavedOrScan()
                            } label: {
                                HStack(spacing: 6) {
                                    if ble.isConnecting || ble.isScanning {
                                        ProgressView()
                                            .scaleEffect(0.75)
                                            .tint(.orange)
                                    } else {
                                        Image(systemName: "arrow.clockwise.circle.fill")
                                            .font(.caption)
                                    }
                                    Text(ble.isConnecting ? "Auto-Reconnecting Glasses..." : "Tap to Reconnect Glasses")
                                        .font(.caption.weight(.semibold))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)

                            Button {
                                isComposerFocused = false
                                selectedTab = .bluetooth
                            } label: {
                                Image(systemName: "slider.horizontal.3")
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                        }
                        .background(Color.orange.opacity(0.12))
                        .foregroundStyle(.orange)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.orange.opacity(0.28), lineWidth: 1)
                        )
                        .padding(.horizontal, 16)
                    }

                    // Pending Attachment Pill (full-width aligned)
                    if let name = bridge.pendingMediaName {
                        HStack(spacing: 8) {
                            Image(systemName: bridge.pendingMediaKind == "video" ? "film.fill" : "photo.fill")
                                .foregroundStyle(.cyan)
                            Text("Attached: \(name)")
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Button("Clear") { bridge.clearPendingMedia() }
                                .font(.caption.bold())
                                .foregroundStyle(.orange)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.cyan.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: 11))
                        .overlay(
                            RoundedRectangle(cornerRadius: 11)
                                .stroke(Color.cyan.opacity(0.28), lineWidth: 1)
                        )
                        .padding(.horizontal, 16)
                    }

                    // 3. True-Centered Conversation Viewport
                    GeometryReader { geo in
                        ScrollViewReader { proxy in
                            ScrollView {
                                if bridge.chatTurns.isEmpty {
                                    VStack(spacing: 14) {
                                        ZStack {
                                            Circle()
                                                .fill(Color.cyan.opacity(0.12))
                                                .frame(width: 72, height: 72)
                                            Image(systemName: "waveform")
                                                .font(.system(size: 30, weight: .semibold))
                                                .foregroundStyle(.cyan)
                                        }
                                        Text("Open Smart Glasses")
                                            .font(.headline)
                                            .foregroundStyle(.white)
                                        Text("Tap Speak below to talk hands-free through your glasses, or pick a Mac project folder before starting.")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                            .multilineTextAlignment(.center)
                                            .padding(.horizontal, 28)

                                        Button {
                                            showFolderPicker = true
                                            Task { await bridge.fetchWorkspaceFolders() }
                                        } label: {
                                            HStack(spacing: 6) {
                                                Image(systemName: "folder.badge.gearshape")
                                                Text("Folder: \(bridge.selectedFolderName)")
                                                    .lineLimit(1)
                                            }
                                            .font(.caption.weight(.semibold))
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 8)
                                            .background(Color.cyan.opacity(0.14))
                                            .foregroundStyle(.cyan)
                                            .clipShape(Capsule())
                                        }
                                        .padding(.top, 2)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .frame(minHeight: geo.size.height)
                                } else {
                                    LazyVStack(alignment: .leading, spacing: 10) {
                                        ForEach(bridge.chatTurns) { turn in
                                            ChatBubble(turn: turn)
                                                .id(turn.id)
                                        }
                                    }
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                }
                            }
                            .scrollDismissesKeyboard(.interactively)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                isComposerFocused = false
                            }
                            .onChange(of: bridge.chatTurns.count) { _, _ in
                                if let lastID = bridge.chatTurns.last?.id {
                                    withAnimation { proxy.scrollTo(lastID, anchor: .bottom) }
                                }
                            }
                        }
                    }

                    // 4. Symmetrical Bottom Control Dock (Exact 16pt Left & Right Edges)
                    VStack(spacing: 10) {
                        // Centered Live Transcript / Status + Inline Auto-Send Pill
                        VStack(spacing: 6) {
                            if voice.isListening && !voice.liveTranscript.isEmpty {
                                Text("“\(voice.liveTranscript)”")
                                    .font(.subheadline.italic())
                                    .foregroundStyle(.cyan)
                                    .multilineTextAlignment(.center)
                                    .lineLimit(2)
                            }

                            HStack(spacing: 6) {
                                Text(bridge.isBusyAI ? bridge.aiStatusText : voice.voiceStatusText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Button {
                                    voice.autoRelisten.toggle()
                                } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: "repeat")
                                        Text(voice.autoRelisten ? "Loop ON" : "Loop")
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(voice.autoRelisten ? Color.green.opacity(0.22) : Color.white.opacity(0.08))
                                    .foregroundStyle(voice.autoRelisten ? .green : .secondary)
                                    .clipShape(Capsule())
                                }

                                Menu {
                                    Section("Auto-Send Dwell") {
                                        Button("⚡ Snappy (1.1s)") { voice.silenceDelaySeconds = 1.1 }
                                        Button("Normal (2.0s)") { voice.silenceDelaySeconds = 2.0 }
                                        Button("Patient (3.5s)") { voice.silenceDelaySeconds = 3.5 }
                                        Button("Manual Tap-to-Send") { voice.silenceDelaySeconds = 0 }
                                    }
                                    Section("AI Voice Speed") {
                                        Button(voice.instantOnDeviceVoice ? "✓ ⚡ Instant iOS Voice (0.0s wait)" : "⚡ Instant iOS Voice (0.0s wait)") {
                                            voice.instantOnDeviceVoice = true
                                        }
                                        Button(!voice.instantOnDeviceVoice ? "✓ 🎙️ Antigravity Neural Voice" : "🎙️ Antigravity Neural Voice") {
                                            voice.instantOnDeviceVoice = false
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: voice.instantOnDeviceVoice ? "bolt.fill" : "timer")
                                        Text(voice.silenceDelaySeconds == 0 ? "Manual" : "\(String(format: "%.1f", voice.silenceDelaySeconds))s")
                                    }
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Color.white.opacity(0.08))
                                    .foregroundStyle(.cyan)
                                    .clipShape(Capsule())
                                }
                            }
                        }

                        // Full-Width Centered Primary Push-to-Talk Button
                        Button {
                            isComposerFocused = false
                            voice.toggleListening()
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: voice.isListening ? "stop.fill" : "mic.fill")
                                    .font(.title3.weight(.semibold))
                                Text(voice.isListening ? "Tap to Send" : "Tap to Speak")
                                    .font(.headline)
                            }
                            .frame(maxWidth: .infinity)
                            .frame(height: 54)
                            .background(voice.isListening ? Color.red : Color.cyan)
                            .foregroundStyle(voice.isListening ? .white : .black)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                        }
                        .disabled(bridge.isBusyAI)

                        // Unified Full-Width Rounded Prompt Composer (Dismisses cleanly on Done, Send, Speak, Tap, or Swipe)
                        HStack(spacing: 8) {
                            TextField("Message Antigravity...", text: $typedPrompt)
                                .font(.subheadline)
                                .focused($isComposerFocused)
                                .submitLabel(.send)
                                .onSubmit { sendTypedPrompt() }

                            if isComposerFocused {
                                Button {
                                    isComposerFocused = false
                                } label: {
                                    Image(systemName: "keyboard.chevron.compact.down")
                                        .font(.system(size: 17, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 4)
                                }
                            }

                            Button {
                                sendTypedPrompt()
                            } label: {
                                Image(systemName: "arrow.up.circle.fill")
                                    .font(.system(size: 28))
                                    .foregroundStyle(
                                        typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bridge.isBusyAI
                                            ? Color.white.opacity(0.25)
                                            : Color.cyan
                                    )
                            }
                            .disabled(typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || bridge.isBusyAI)
                        }
                        .padding(.leading, 14)
                        .padding(.trailing, 8)
                        .frame(height: 46)
                        .background(Color.white.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 23))
                        .overlay(
                            RoundedRectangle(cornerRadius: 23)
                                .stroke(Color.white.opacity(0.11), lineWidth: 1)
                        )
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
            }
            .navigationTitle("PDG · \(bridge.activeProfile.displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        selectedTab = .bluetooth
                    } label: {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(ble.isReady ? Color.green : Color.orange)
                                .frame(width: 7, height: 7)
                            Text(ble.isReady ? (ble.telemetry.battery.map { "\($0)%" } ?? "BLE") : "BLE")
                                .font(.caption.bold())
                                .foregroundStyle(ble.isReady ? .green : .orange)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background((ble.isReady ? Color.green : Color.orange).opacity(0.14))
                        .clipShape(Capsule())
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        voice.voiceEnabled.toggle()
                        if !voice.voiceEnabled { voice.stopSpeaking() }
                    } label: {
                        Image(systemName: voice.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .foregroundStyle(voice.voiceEnabled ? .cyan : .secondary)
                    }

                    Button {
                        isComposerFocused = false
                        Task { await bridge.resetSession() }
                    } label: {
                        Image(systemName: "arrow.counterclockwise")
                            .foregroundStyle(.secondary)
                    }
                }

                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") {
                        isComposerFocused = false
                    }
                    .fontWeight(.semibold)
                    .foregroundStyle(.cyan)
                }
            }
            .sheet(isPresented: $showFolderPicker) {
                FolderPickerSheet()
            }
            .onAppear {
                if bridge.availableFolders.isEmpty {
                    Task { await bridge.fetchWorkspaceFolders() }
                }
            }
        }
    }

    private func sendTypedPrompt() {
        isComposerFocused = false
        guard proStore.isProUnlocked else {
            proStore.showPaywall = true
            return
        }
        let txt = typedPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !txt.isEmpty else { return }
        typedPrompt = ""
        Task {
            await bridge.askAntigravity(
                prompt: txt,
                voiceEnabled: voice.voiceEnabled,
                requestRemoteTTS: !voice.instantOnDeviceVoice
            ) { b64, reply in
                voice.playNeuralResponse(audioBase64: b64, fallbackText: reply)
            }
        }
    }
}

// MARK: - Tab 2: Direct BLE Pictures, 1080p Video & Captures Gallery

struct CaptureTabView: View {
    @EnvironmentObject var ble: FlowLiteBLEManager
    @EnvironmentObject var proStore: ProUnlockStore
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @EnvironmentObject var media: LocalMediaStore
    @Binding var selectedTab: StudioTab

    @State private var videoDuration: Int = 60
    @State private var pickerItem: PhotosPickerItem?
    @State private var actionNotice: String = ""
    @State private var previewItem: LocalCaptureItem?

    private let durations = [30, 60, 180, 300]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Direct BLE Lens Controls Card
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Label("Direct iPhone BLE Lens Control", systemImage: "eyeglasses")
                                .font(.headline)
                            Spacer()
                            Circle()
                                .fill(ble.isReady ? Color.green : Color.orange)
                                .frame(width: 10, height: 10)
                        }

                        Text(ble.lastStatusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)

                        HStack(spacing: 10) {
                            Button {
                                Task {
                                    if let url = await ble.snapAIPhoto() {
                                        actionNotice = "Captured \(url.lastPathComponent)!"
                                    }
                                }
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "eye.circle.fill").font(.title2)
                                    Text(ble.isSnappingPhoto ? "Streaming..." : "Live AI Photo")
                                        .font(.caption.bold())
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.cyan.opacity(0.22))
                                .foregroundStyle(.cyan)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .disabled(!ble.isReady || ble.isSnappingPhoto)

                            Button {
                                ble.snapHDPhoto()
                            } label: {
                                VStack(spacing: 4) {
                                    Image(systemName: "camera.aperture").font(.title2)
                                    Text("8MP HD Photo")
                                        .font(.caption.bold())
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.emeraldAccent.opacity(0.20))
                                .foregroundStyle(Color.emeraldAccent)
                                .clipShape(RoundedRectangle(cornerRadius: 14))
                            }
                            .disabled(!ble.isReady)
                        }

                        Divider().overlay(Color.white.opacity(0.1))

                        // 1080p Lens Video Controls
                        HStack {
                            Text("1080p Lens Video")
                                .font(.subheadline.bold())
                            Spacer()
                            Picker("Duration", selection: $videoDuration) {
                                ForEach(durations, id: \.self) { sec in
                                    Text(sec >= 60 ? "\(sec / 60)m" : "\(sec)s").tag(sec)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 190)
                        }

                        Button {
                            if ble.isRecordingVideo {
                                ble.stopVideo()
                            } else {
                                ble.startVideo(durationSeconds: videoDuration)
                            }
                        } label: {
                            HStack {
                                Image(systemName: ble.isRecordingVideo ? "stop.fill" : "record.circle")
                                Text(ble.isRecordingVideo
                                     ? "Stop Recording (\(ble.recordingSeconds)s)"
                                     : "Start 1080p Glasses Video")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .background(ble.isRecordingVideo ? Color.red : Color.white.opacity(0.12))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .disabled(!ble.isReady)

                        // Persistent Glasses Video & 8MP HD Photo Sync Card
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Label("Saved on Glasses: \(ble.telemetry.files.videos) vids · \(ble.telemetry.files.pictures) pics", systemImage: "internaldrive.fill")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.cyan)
                                Spacer()
                                Button {
                                    ble.refreshTelemetry()
                                } label: {
                                    Image(systemName: "arrow.clockwise")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .disabled(!ble.isReady)
                            }

                            HStack(spacing: 8) {
                                Button {
                                    guard proStore.isProUnlocked else {
                                        proStore.showPaywall = true
                                        return
                                    }
                                    if ble.isWifiSyncActive {
                                        Task { await ble.pullFilesFromGlassesHTTP(silentProbe: false) }
                                    } else {
                                        ble.startGlassesWifiVideoSync()
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if ble.isDownloadingGlassesMedia {
                                            ProgressView().tint(.black)
                                        } else {
                                            Image(systemName: ble.isWifiSyncActive ? "arrow.down.circle.fill" : "wifi")
                                        }
                                        Text(ble.isDownloadingGlassesMedia
                                             ? "Saving Videos..."
                                             : (ble.isWifiSyncActive ? "Download Now" : "Sync Videos to Gallery"))
                                            .font(.caption.weight(.bold))
                                            .lineLimit(1)
                                    }
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Color.cyan)
                                    .foregroundStyle(.black)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                                .disabled(!ble.isReady || ble.isDownloadingGlassesMedia)

                                if ble.isWifiSyncActive {
                                    Button("Wi-Fi Off") {
                                        ble.disableGlassesWifi()
                                    }
                                    .font(.caption.weight(.semibold))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(Color.orange.opacity(0.2))
                                    .foregroundStyle(.orange)
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }

                            if !ble.lastDepositBanner.isEmpty {
                                Text(ble.lastDepositBanner)
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(.green)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.green.opacity(0.14))
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }

                            if !ble.wifiSyncStatusMessage.isEmpty && ble.wifiSyncStatusMessage != ble.lastDepositBanner {
                                Text(ble.wifiSyncStatusMessage)
                                    .font(.caption2.weight(ble.isWifiSyncActive ? .semibold : .regular))
                                    .foregroundStyle(ble.isWifiSyncActive ? .cyan : .secondary)
                            } else if ble.lastDepositBanner.isEmpty {
                                Text("Videos auto-download directly to your iPhone Photos & Gallery via Glass-01 Wi-Fi when recording stops.")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(12)
                        .background(Color.cyan.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(Color.cyan.opacity(0.22), lineWidth: 1)
                        )

                        // Import from iPhone Photos Library
                        PhotosPicker(selection: $pickerItem, matching: .any(of: [.images, .videos])) {
                            HStack {
                                Image(systemName: "photo.on.rectangle.angled")
                                Text("Import Photo or Video from iPhone Photos")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.white.opacity(0.08))
                            .foregroundStyle(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                        }
                        .onChange(of: pickerItem) { _, newItem in
                            guard let newItem else { return }
                            Task {
                                actionNotice = "Importing media..."
                                do {
                                    if let picked = try await newItem.loadTransferable(type: PickedMediaFile.self) {
                                        if let saved = await media.importMediaFileAsync(from: picked.url, isVideo: picked.isVideo, moveSource: true) {
                                            actionNotice = "Imported \(saved.lastPathComponent)"
                                        } else {
                                            try? FileManager.default.removeItem(at: picked.url)
                                            actionNotice = media.lastExportMessage
                                        }
                                    } else {
                                        actionNotice = "Unsupported photo/video format."
                                    }
                                } catch {
                                    actionNotice = "Import failed: \(error.localizedDescription)"
                                }
                                pickerItem = nil
                            }
                        }
                    }
                    .padding(16)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 18))

                    if !actionNotice.isEmpty {
                        Text(actionNotice)
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }

                    // Local Captures Gallery
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Captures Gallery (\(media.items.count))")
                                .font(.headline)
                            Spacer()
                            Button("Refresh") { media.reload() }
                                .font(.caption)
                                .foregroundStyle(.cyan)
                        }

                        if media.items.isEmpty {
                            Text("Snap a Live AI Photo above or import a clip from Photos — every capture appears here instantly.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 18)
                        } else {
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                                ForEach(media.items) { item in
                                    CaptureCardView(
                                        item: item,
                                        onTapPreview: { previewItem = item },
                                        onAskAI: {
                                            bridge.stagePendingMedia(url: item.url, kind: item.kind)
                                            selectedTab = .ai
                                        },
                                        onSavePhotos: {
                                            Task {
                                                let (_, msg) = await media.saveToPhotosLibrary(item)
                                                actionNotice = msg
                                            }
                                        },
                                        onDelete: { media.delete(item) }
                                    )
                                }
                            }
                        }
                    }
                }
                .padding()
            }
            .navigationTitle("Pictures & Video")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(item: $previewItem) { item in
                CapturePreviewSheet(item: item)
            }
        }
    }
}

// MARK: - Tab 3: Ultra-Simple Save & Share Center

struct ExportTabView: View {
    @EnvironmentObject var media: LocalMediaStore
    @EnvironmentObject var bridge: AntigravityBridgeClient

    @State private var statusBanner: String = ""
    @State private var localZipURL: URL?
    @State private var macZipURL: URL?
    @State private var transcriptURL: URL?
    @State private var isWorking: Bool = false
    @State private var showAdvanced: Bool = false

    private var photoCount: Int { media.items.filter { $0.kind == "photo" }.count }
    private var videoCount: Int { media.items.filter { $0.kind == "video" }.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // Auto-Save Confirmation Card
                    VStack(spacing: 8) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.green)
                        Text("Automatically Saved in PDG")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text("\(photoCount) Photos · \(videoCount) Videos stored in \(bridge.activeProfile.displayName)'s gallery")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                    .background(Color.green.opacity(0.10))
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.green.opacity(0.26), lineWidth: 1)
                    )

                    // Two Simple 1-Click Save Buttons
                    VStack(spacing: 12) {
                        Button {
                            Task {
                                isWorking = true
                                statusBanner = await media.saveAllToPhotosLibrary(kindFilter: "photo")
                                isWorking = false
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "photo.on.rectangle.angled")
                                    .font(.title3)
                                Text("Save Photos to iPhone (\(photoCount))")
                                    .font(.headline)
                                Spacer()
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                            }
                            .padding(.horizontal, 18)
                            .frame(maxWidth: .infinity)
                            .frame(height: 58)
                            .background(photoCount > 0 ? Color.cyan : Color.white.opacity(0.08))
                            .foregroundStyle(photoCount > 0 ? .black : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                        }
                        .disabled(photoCount == 0 || isWorking)

                        Button {
                            Task {
                                isWorking = true
                                statusBanner = await media.saveAllToPhotosLibrary(kindFilter: "video")
                                isWorking = false
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "video.fill")
                                    .font(.title3)
                                Text("Save Videos to iPhone (\(videoCount))")
                                    .font(.headline)
                                Spacer()
                                Image(systemName: "arrow.down.circle.fill")
                                    .font(.title3)
                            }
                            .padding(.horizontal, 18)
                            .frame(maxWidth: .infinity)
                            .frame(height: 58)
                            .background(videoCount > 0 ? Color.emeraldAccent : Color.white.opacity(0.08))
                            .foregroundStyle(videoCount > 0 ? .black : .secondary)
                            .clipShape(RoundedRectangle(cornerRadius: 15))
                        }
                        .disabled(videoCount == 0 || isWorking)

                        if photoCount > 0 && videoCount > 0 {
                            Button {
                                Task {
                                    isWorking = true
                                    statusBanner = await media.saveAllToPhotosLibrary(kindFilter: nil)
                                    isWorking = false
                                }
                            } label: {
                                Text("Save Everything (\(media.items.count) items)")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 44)
                                    .background(Color.white.opacity(0.10))
                                    .foregroundStyle(.white)
                                    .clipShape(RoundedRectangle(cornerRadius: 12))
                            }
                            .disabled(isWorking)
                        }
                    }

                    if !statusBanner.isEmpty {
                        Text(statusBanner)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.cyan)
                            .multilineTextAlignment(.center)
                            .padding(12)
                            .frame(maxWidth: .infinity)
                            .background(Color.cyan.opacity(0.10))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }

                    // Advanced Mac / ZIP / Transcript Options (Collapsed by default)
                    DisclosureGroup("Advanced (Mac, ZIP & Transcript)", isExpanded: $showAdvanced) {
                        VStack(spacing: 10) {
                            Button {
                                Task {
                                    isWorking = true
                                    statusBanner = "Building ZIP..."
                                    let md = bridge.buildLocalTranscriptMarkdown()
                                    localZipURL = await media.createLocalZipArchive(transcriptMarkdown: md)
                                    statusBanner = media.lastExportMessage
                                    isWorking = false
                                }
                            } label: {
                                Label("Build Local ZIP (Media + Transcript)", systemImage: "archivebox.fill")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(isWorking)

                            if let zip = localZipURL {
                                ShareLink(item: zip) {
                                    Label("AirDrop / Share ZIP", systemImage: "square.and.arrow.up")
                                        .foregroundStyle(.cyan)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                        .background(Color.cyan.opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }

                            Button {
                                let md = bridge.buildLocalTranscriptMarkdown()
                                transcriptURL = media.writeTranscriptTempFile(md)
                                statusBanner = transcriptURL != nil ? "Transcript ready to share." : "Could not write transcript."
                            } label: {
                                Label("Export AI Transcript (.md)", systemImage: "doc.text.fill")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(isWorking)

                            if let mdURL = transcriptURL {
                                ShareLink(item: mdURL) {
                                    Label("Share Transcript (.md)", systemImage: "square.and.arrow.up")
                                        .foregroundStyle(.cyan)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                        .background(Color.cyan.opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }

                            Button {
                                Task {
                                    isWorking = true
                                    statusBanner = await bridge.exportToMacDownloads()
                                    isWorking = false
                                }
                            } label: {
                                Label("Copy Mac Bridge Captures to Mac ~/Downloads", systemImage: "desktopcomputer.and.arrow.down")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(isWorking)

                            Button {
                                Task {
                                    isWorking = true
                                    macZipURL = await bridge.downloadMacExportZip()
                                    statusBanner = macZipURL != nil ? "Mac ZIP downloaded!" : "Could not download Mac ZIP."
                                    isWorking = false
                                }
                            } label: {
                                Label("Download Mac Bridge ZIP", systemImage: "icloud.and.arrow.down")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                                    .background(Color.white.opacity(0.06))
                                    .clipShape(RoundedRectangle(cornerRadius: 10))
                            }
                            .disabled(isWorking)

                            if let mZip = macZipURL {
                                ShareLink(item: mZip) {
                                    Label("Share Mac ZIP", systemImage: "square.and.arrow.up")
                                        .foregroundStyle(.green)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(12)
                                        .background(Color.green.opacity(0.12))
                                        .clipShape(RoundedRectangle(cornerRadius: 10))
                                }
                            }
                        }
                        .padding(.top, 10)
                    }
                    .padding(14)
                    .background(Color.white.opacity(0.05))
                    .clipShape(RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(.secondary)
                }
                .padding(16)
            }
            .navigationTitle("Save & Share")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

// MARK: - Tab 4: Direct CoreBluetooth Manager & Studio Security

struct BluetoothSecurityTabView: View {
    @EnvironmentObject var ble: FlowLiteBLEManager
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @EnvironmentObject var voice: VoiceEngine
    @EnvironmentObject var proStore: ProUnlockStore

    @State private var bridgeURLDraft: String = ""
    @State private var bridgePasswordDraft: String = ""
    @State private var directAPIKeyDraft: String = ""
    @State private var directModelDraft: String = ""
    @State private var directBaseURLDraft: String = ""
    @State private var testStatusMessage: String = ""
    @State private var isTestingAI: Bool = false
    @State private var showTroubleshooter: Bool = false
    @State private var newPasswordDraft: String = ""
    @State private var securityNotice: String = ""

    var body: some View {
        NavigationStack {
            List {
                // Lifetime Pro Unlock (Free BLE Test + $7.99 One-Time Non-Consumable)
                Section("OpenGlasses Lifetime Pro (Zero Subscriptions)") {
                    if proStore.isProUnlocked {
                        Label("Lifetime Pro Active — Thank You!", systemImage: "checkmark.seal.fill")
                            .foregroundStyle(.green)
                    } else {
                        Button {
                            proStore.showPaywall = true
                        } label: {
                            HStack {
                                Label("Unlock Lifetime Pro", systemImage: "sparkles")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(.cyan)
                                Spacer()
                                Text(proStore.formattedPrice)
                                    .font(.subheadline.bold())
                                    .foregroundStyle(.mint)
                            }
                        }
                    }

                    Button("Restore Purchases") {
                        Task { await proStore.restorePurchases() }
                    }
                    .foregroundStyle(.secondary)

                    if !proStore.statusMessage.isEmpty {
                        Text(proStore.statusMessage)
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }
                }

                // Glasses Speaker & Microphone Classic Bluetooth Audio Route
                Section("Glasses Speaker & Mic (Bluetooth Audio)") {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(voice.currentOutputName)
                                .font(.headline)
                                .foregroundStyle(voice.isUsingBluetoothAudio ? .green : .orange)
                            Text(voice.isUsingBluetoothAudio
                                 ? "Bluetooth glasses audio active"
                                 : "Connect glasses in iPhone Settings → Bluetooth, or tap the speaker icon →")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        AudioRoutePickerButton()
                            .frame(width: 34, height: 34)
                    }

                    Button {
                        voice.testGlassesAudio()
                    } label: {
                        Label("Test Glasses Speakers", systemImage: "speaker.wave.3.fill")
                            .foregroundStyle(.cyan)
                    }

                    if ble.isReady && !voice.isUsingBluetoothAudio {
                        Button {
                            ble.clearGlassesPairInfo()
                        } label: {
                            Label("Reset Glasses BT Audio Pairing", systemImage: "arrow.triangle.2.circlepath.circle")
                                .foregroundStyle(.orange)
                        }
                    }

                    if !voice.audioRouteDetail.isEmpty {
                        Text(voice.audioRouteDetail)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    Toggle("Instant 0.0s On-Device Voice", isOn: $voice.instantOnDeviceVoice)
                    Toggle("Hands-Free Auto-Listen Loop", isOn: $voice.autoRelisten)
                    Toggle("Use Glasses Mic (HFP Call Mode)", isOn: $voice.useGlassesMicHFP)
                }

                // Live PDG Hardware Telemetry
                Section("PDG Glasses Hardware (CoreBluetooth)") {
                    HStack {
                        Label(ble.telemetry.connected ? ble.telemetry.deviceName : "Not Connected", systemImage: "eyeglasses")
                            .font(.headline)
                        Spacer()
                        Text(ble.telemetry.connected ? "CONNECTED" : ble.bluetoothStateText)
                            .font(.caption.bold())
                            .foregroundStyle(ble.telemetry.connected ? .green : .orange)
                    }

                    if ble.telemetry.connected {
                        HStack {
                            Label("Battery", systemImage: "battery.100")
                            Spacer()
                            Text(ble.telemetry.battery.map { "\($0)%" } ?? "—")
                                .fontWeight(.semibold)
                            if let mv = ble.telemetry.voltageMV {
                                Text("(\(mv) mV)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        HStack {
                            Label("On-Glasses Storage", systemImage: "internaldrive")
                            Spacer()
                            Text("\(ble.telemetry.files.pictures) pics · \(ble.telemetry.files.videos) vids")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Text(ble.lastStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        Button(ble.isScanning ? "Scanning..." : "Scan Glasses") {
                            ble.startScan()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.cyan)
                        .disabled(ble.isScanning)

                        if ble.telemetry.connected {
                            Button("Refresh") { ble.refreshTelemetry() }
                                .buttonStyle(.bordered)
                            Button("Disconnect", role: .destructive) { ble.disconnect() }
                                .buttonStyle(.bordered)
                        }
                    }

                    if ble.isReady {
                        Button {
                            ble.disableGlassesWifi()
                        } label: {
                            Label("Turn Off Glasses Wi-Fi (Save Battery)", systemImage: "wifi.slash")
                                .foregroundStyle(.orange)
                        }
                    }
                }

                // Discovered Peripherals
                if !ble.discoveredDevices.isEmpty {
                    Section("Nearby Bluetooth Devices") {
                        ForEach(ble.discoveredDevices) { dev in
                            Button {
                                ble.connect(deviceID: dev.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading) {
                                        Text(dev.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(dev.isLikelyGlasses ? "Flow Lite / Smart Glasses · RSSI \(dev.rssi)" : "BLE Device · RSSI \(dev.rssi)")
                                            .font(.caption)
                                            .foregroundStyle(dev.isLikelyGlasses ? .cyan : .secondary)
                                    }
                                    Spacer()
                                    Text("Connect")
                                        .font(.caption.bold())
                                        .foregroundStyle(.cyan)
                                }
                            }
                        }
                    }
                }

                // Bring Your Own AI Provider (Claude, OpenAI, Gemini, OpenRouter, Ollama, or Self-Hosted Bridge)
                Section("AI Provider (Bring Your Own Key or Local LLM)") {
                    Picker("AI Backend", selection: Binding(
                        get: { bridge.aiProvider },
                        set: { prov in
                            bridge.selectDirectProvider(prov)
                            directModelDraft = bridge.directModelName
                            directBaseURLDraft = bridge.directBaseURL
                            directAPIKeyDraft = ""
                        }
                    )) {
                        ForEach(DirectAIProvider.allCases) { prov in
                            Text(prov.displayName).tag(prov)
                        }
                    }

                    if bridge.aiProvider != .bridge {
                        if bridge.aiProvider.requiresAPIKey || bridge.aiProvider == .ollama {
                            SecureField(
                                bridge.hasDirectAPIKey ? "Key saved in Keychain (enter to replace)" : bridge.aiProvider.keyPlaceholder,
                                text: $directAPIKeyDraft
                            )
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())
                        }

                        TextField("Model (\(bridge.aiProvider.defaultModel))", text: $directModelDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.footnote.monospaced())

                        if bridge.aiProvider == .ollama || bridge.aiProvider == .openrouter {
                            TextField("Base URL (\(bridge.aiProvider.defaultBaseURL))", text: $directBaseURLDraft)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                                .font(.footnote.monospaced())
                        }

                        Button("Save \(bridge.aiProvider.shortBadge) Settings to Keychain") {
                            securityNotice = bridge.saveDirectProviderSettings(
                                provider: bridge.aiProvider,
                                apiKey: directAPIKeyDraft,
                                model: directModelDraft,
                                baseURL: directBaseURLDraft
                            )
                            directAPIKeyDraft = ""
                        }
                        .foregroundStyle(.mint)
                    }

                    Button {
                        isTestingAI = true
                        testStatusMessage = "Testing \(bridge.aiProvider.displayName)..."
                        Task {
                            let (_, msg) = await bridge.testActiveDirectProvider()
                            testStatusMessage = msg
                            isTestingAI = false
                        }
                    } label: {
                        HStack {
                            if isTestingAI { ProgressView().tint(.cyan) }
                            Text(isTestingAI ? "Testing Connection..." : "Test AI Connection")
                        }
                    }
                    .disabled(isTestingAI)
                    .foregroundStyle(.cyan)

                    if !testStatusMessage.isEmpty {
                        Text(testStatusMessage)
                            .font(.caption)
                            .foregroundStyle(testStatusMessage.hasPrefix("✅") ? .green : .orange)
                    }
                }

                // Self-Healing Setup Guide & Live Diagnostics
                Section("Setup Help & Troubleshooting") {
                    Button {
                        showTroubleshooter = true
                    } label: {
                        Label("Open Interactive Setup & Fix Guide", systemImage: "wrench.and.screwdriver.fill")
                            .foregroundStyle(.cyan)
                    }

                    Button {
                        let diag = """
                        Open Smart Glasses Diagnostics
                        iOS: \(UIDevice.current.systemVersion) (\(UIDevice.current.model))
                        BLE Connected: \(ble.telemetry.connected ? "Yes (\(ble.telemetry.deviceName))" : "No")
                        Battery: \(ble.telemetry.battery.map { "\($0)%" } ?? "N/A")
                        Audio Route: \(voice.currentOutputName)
                        AI Provider: \(bridge.aiProvider.displayName) (\(bridge.directModelName))
                        API Key Stored: \(bridge.hasDirectAPIKey ? "Yes" : "No")
                        """
                        UIPasteboard.general.string = diag
                        securityNotice = "Copied privacy-safe diagnostic summary (zero API keys included)."
                    } label: {
                        Label("Copy Privacy-Safe Diagnostic Report", systemImage: "doc.on.doc")
                            .foregroundStyle(.secondary)
                    }
                }

                // Optional On-Device Face ID Privacy Lock
                Section("On-Device Privacy") {
                    Toggle("Require Face ID / Passcode on Launch", isOn: Binding(
                        get: { bridge.appLockEnabled },
                        set: { bridge.setAppLockEnabled($0) }
                    ))
                }

                // Self-Hosted Bridge URL & Optional Sign-In (Power Users)
                Section("Self-Hosted AI Bridge (Optional Power Users)") {
                    TextField("https://your-bridge.example.com", text: $bridgeURLDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())

                    SecureField("Bridge Password (optional)", text: $bridgePasswordDraft)
                        .textContentType(.password)

                    Button("Save & Sign In to Self-Hosted Bridge") {
                        let (okURL, msgURL) = bridge.saveBridgeURL(bridgeURLDraft)
                        if !okURL {
                            securityNotice = msgURL
                            return
                        }
                        bridge.selectDirectProvider(.bridge)
                        let pw = bridgePasswordDraft
                        if pw.isEmpty {
                            securityNotice = "Saved Bridge URL."
                        } else {
                            Task {
                                let ok = await bridge.login(password: pw, saveToKeychain: true)
                                securityNotice = ok ? "✅ Signed in to Self-Hosted Bridge!" : bridge.authErrorMessage
                                if ok { bridgePasswordDraft = "" }
                            }
                        }
                    }
                    .foregroundStyle(.cyan)
                }

                // Studio Password Lock & Profile Switch
                Section("Profile & Security (\(bridge.activeProfile.displayName))") {
                    SecureField("New Password for \(bridge.activeProfile.displayName) (6+ chars)", text: $newPasswordDraft)
                    Button("Update \(bridge.activeProfile.displayName)'s Password") {
                        let pw = newPasswordDraft
                        Task {
                            let (ok, msg) = await bridge.changePassword(newPassword: pw)
                            securityNotice = msg
                            if ok { newPasswordDraft = "" }
                        }
                    }
                    .disabled(newPasswordDraft.count < 6)

                    Button("Switch Profile / Lock App", role: .destructive) {
                        Task { await bridge.logout(clearSavedPassword: false) }
                    }

                    Button("Lock & Forget \(bridge.activeProfile.displayName)'s Saved Password", role: .destructive) {
                        Task { await bridge.logout(clearSavedPassword: true) }
                    }

                    if !securityNotice.isEmpty {
                        Text(securityNotice)
                            .font(.caption)
                            .foregroundStyle(.cyan)
                    }
                }
            }
            .navigationTitle("Bluetooth & Setup")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                bridgeURLDraft = bridge.bridgeURLString
                directModelDraft = bridge.directModelName
                directBaseURLDraft = bridge.directBaseURL
            }
            .sheet(isPresented: $showTroubleshooter) {
                SetupTroubleshooterSheet()
            }
        }
    }
}

private struct SetupTroubleshooterSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("1. Glasses Not Showing Up (BLE)") {
                    Text("Power on your compatible FEA8 smart glasses and hold them within 3 feet of your iPhone. Make sure Bluetooth permission is enabled in iOS Settings. If another vendor app is running in the background, force-close it so it releases the BLE connection.")
                        .font(.footnote)
                }
                Section("2. No Sound in Glasses Speakers or Mic") {
                    Text("Smart glasses use two separate Bluetooth links: BLE (handled automatically inside this app) and Classic Bluetooth Audio (handled by iOS). Open iOS Settings -> Bluetooth and pair your glasses audio device there. If audio still won't pair, tap 'Reset Glasses BT Audio Pairing' on the Bluetooth tab, power-cycle the frames, and pair again in iOS Settings.")
                        .font(.footnote)
                }
                Section("3. Wi-Fi Photo / Video Sync Popup") {
                    Text("When syncing media from your glasses, iOS will ask 'Join Wi-Fi Network Glass-01?'. Tap Join and wait ~5 seconds while the frames boot their local hotspot. Your iPhone stays 100% local and never sends media to external vendor servers.")
                        .font(.footnote)
                }
                Section("4. AI Key Errors (401 / 429)") {
                    Text("• HTTP 401: Re-paste your full API key from Anthropic, OpenAI, Google AI Studio, or OpenRouter with zero extra spaces.\n• HTTP 429 / Billing: Consumer web plans (ChatGPT Plus / Claude Pro) are billed separately from developer API keys — add $5 in API credits on your provider's developer console, OR run free local Ollama on your Wi-Fi network.\n• Tap 'Test AI Connection' on the Bluetooth tab to verify in 2 seconds.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Setup & Troubleshooter")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Supporting Views

private struct StatusPill: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.caption.bold())
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(tint.opacity(0.18))
        .foregroundStyle(tint)
        .clipShape(Capsule())
    }
}

private struct ChatBubble: View {
    let turn: ChatTurn

    var body: some View {
        HStack {
            if turn.isUser { Spacer(minLength: 36) }
            VStack(alignment: .leading, spacing: 5) {
                if let badge = turn.mediaBadge {
                    Text(badge)
                        .font(.caption2.bold())
                        .foregroundStyle(.cyan)
                }
                Text(turn.text)
                    .font(.subheadline)
                    .foregroundStyle(turn.isUser ? .black : .white)
                    .textSelection(.enabled)
            }
            .padding(12)
            .background(turn.isUser ? Color.cyan : Color.white.opacity(0.09))
            .clipShape(RoundedRectangle(cornerRadius: 15))
            if !turn.isUser { Spacer(minLength: 36) }
        }
    }
}

private struct CaptureCardView: View {
    let item: LocalCaptureItem
    let onTapPreview: () -> Void
    let onAskAI: () -> Void
    let onSavePhotos: () -> Void
    let onDelete: () -> Void

    @EnvironmentObject var media: LocalMediaStore
    @State private var thumbnail: UIImage?

    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "MMM d, h:mm a"
        return df
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // 1. Clean Thumbnail with Subtle Type Badge
            ZStack(alignment: .topLeading) {
                Group {
                    if let img = thumbnail {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Rectangle()
                            .fill(Color.white.opacity(0.08))
                            .overlay(
                                Image(systemName: item.kind == "video" ? "play.circle.fill" : "photo")
                                    .font(.title2)
                                    .foregroundStyle(.cyan.opacity(0.75))
                            )
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 124)
                .clipped()

                // Top-left crisp media type pill
                HStack(spacing: 4) {
                    Image(systemName: item.kind == "video" ? "video.fill" : "camera.fill")
                        .font(.system(size: 9, weight: .bold))
                    Text(item.kind == "video" ? "VIDEO" : "PHOTO")
                        .font(.system(size: 9, weight: .bold))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.65))
                .foregroundStyle(item.kind == "video" ? .cyan : .white)
                .clipShape(Capsule())
                .padding(7)
            }
            .clipShape(RoundedRectangle(cornerRadius: 11))
            .contentShape(Rectangle())
            .onTapGesture(perform: onTapPreview)
            .task(id: item.id) {
                thumbnail = await media.loadThumbnail(for: item, maxPixelSize: 360)
            }

            // 2. Clean, Single-Line Metadata (Never jumbled!)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.timeFormatter.string(from: item.createdAt))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(item.sizeLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 2)

            // 3. Full-Width Centered Primary CTA (Never wraps!)
            Button(action: onAskAI) {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.caption2.weight(.bold))
                    Text("Ask AI")
                        .font(.caption.weight(.bold))
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(Color.cyan.opacity(0.20))
                .foregroundStyle(.cyan)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)

            // 4. Three Evenly-Spaced Symmetrical Utility Icons (Save | Share | Delete)
            HStack(spacing: 6) {
                Button(action: onSavePhotos) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.08))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)

                ShareLink(item: item.url) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(Color.white.opacity(0.08))
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }

                Button(role: .destructive, action: onDelete) {
                    Image(systemName: "trash")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 30)
                        .background(Color.red.opacity(0.14))
                        .foregroundStyle(.red)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(9)
        .background(Color.white.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.08), lineWidth: 1)
        )
    }
}

private struct CapturePreviewSheet: View {
    let item: LocalCaptureItem
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var media: LocalMediaStore

    @State private var player: AVPlayer?
    @State private var fullImage: UIImage?

    var body: some View {
        NavigationStack {
            Group {
                if item.kind == "video" {
                    if let player {
                        VideoPlayer(player: player)
                            .ignoresSafeArea(edges: .bottom)
                    } else {
                        ProgressView("Loading video...")
                    }
                } else if let img = fullImage {
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .padding()
                } else {
                    ProgressView("Loading photo...")
                }
            }
            .navigationTitle(item.filename)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ShareLink(item: item.url)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                if item.kind == "video" {
                    let avPlayer = AVPlayer(url: item.url)
                    player = avPlayer
                    avPlayer.play()
                }
            }
            .onDisappear {
                player?.pause()
                player = nil
            }
            .task(id: item.id) {
                if item.kind == "photo" {
                    fullImage = await media.loadThumbnail(for: item, maxPixelSize: 1600)
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct FolderPickerSheet: View {
    @EnvironmentObject var bridge: AntigravityBridgeClient
    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""

    private var filteredFolders: [WorkspaceFolder] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return bridge.availableFolders }
        return bridge.availableFolders.filter {
            $0.name.lowercased().contains(q) || $0.short_path.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if bridge.isLoadingFolders && bridge.availableFolders.isEmpty {
                    HStack {
                        Spacer()
                        ProgressView("Loading Mac project folders...")
                        Spacer()
                    }
                    .padding(.vertical, 24)
                } else if filteredFolders.isEmpty {
                    Text("No matching folders found on your Mac.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    Section("Select Folder Before Starting Conversation (\(filteredFolders.count))") {
                        ForEach(filteredFolders) { folder in
                            let isSelected = folder.id == bridge.selectedFolderID
                            Button {
                                Task {
                                    let ok = await bridge.selectWorkspaceFolder(folder)
                                    if ok { dismiss() }
                                }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isSelected ? "folder.fill.badge.person.crop" : "folder.fill")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? .cyan : .secondary)
                                        .frame(width: 28)

                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(folder.name)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.white)
                                        Text(folder.short_path)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer(minLength: 6)

                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.cyan)
                                    }
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search Mac project folders...")
            .navigationTitle("Project Folders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await bridge.fetchWorkspaceFolders() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .preferredColorScheme(.dark)
    }
}

private struct AudioRoutePickerButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.activeTintColor = UIColor.systemCyan
        picker.tintColor = UIColor.white
        picker.prioritizesVideoDevices = false
        return picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

private extension Color {
    static let emeraldAccent = Color(red: 0.20, green: 0.83, blue: 0.60)
}


// MARK: - StoreKit 2 Lifetime Pro Paywall ($7.99 One-Time, Zero Subscriptions)

private struct ProUnlockSheet: View {
    @EnvironmentObject var proStore: ProUnlockStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.04, green: 0.06, blue: 0.11), Color(red: 0.07, green: 0.11, blue: 0.18)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 20) {
                        ZStack {
                            Circle()
                                .fill(Color.cyan.opacity(0.16))
                                .frame(width: 80, height: 80)
                            Image(systemName: "eyeglasses")
                                .font(.system(size: 36, weight: .semibold))
                                .foregroundStyle(.cyan)
                        }
                        .padding(.top, 12)

                        VStack(spacing: 6) {
                            Text("OpenGlasses Lifetime Pro")
                                .font(.title2.bold())
                                .foregroundStyle(.white)
                            Text("Pay Once (\(proStore.formattedPrice)). Zero Subscriptions. Zero Vendor Cloud.")
                                .font(.subheadline)
                                .foregroundStyle(.mint)
                                .multilineTextAlignment(.center)
                        }

                        VStack(alignment: .leading, spacing: 14) {
                            proRow("wifi", "Unlimited Direct Wi-Fi Sync", "Pull full-resolution photos & 1080p videos straight to Apple Photos over local Wi-Fi.")
                            proRow("brain.head.profile", "Bring Your Own AI (Any Provider)", "Use Anthropic Claude, OpenAI, Google Gemini, OpenRouter, Local Ollama, or your own self-hosted bridge.")
                            proRow("eye.fill", "Hands-Free Snap & Ask Vision", "Snap a lens photo and ask AI to inspect labels, manuals, parts, or products aloud.")
                            proRow("lock.shield.fill", "100% Private & Local-First", "API keys stay encrypted in Apple Keychain on your iPhone. Zero tracking, zero monthly fees.")
                        }
                        .padding(18)
                        .background(Color.white.opacity(0.05))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.white.opacity(0.10), lineWidth: 1))

                        Button {
                            Task { await proStore.purchaseLifetime() }
                        } label: {
                            HStack {
                                if proStore.isPurchasing {
                                    ProgressView().tint(.black)
                                } else {
                                    Image(systemName: "sparkles")
                                }
                                Text(proStore.isPurchasing ? "Processing..." : "Unlock Lifetime Pro — \(proStore.formattedPrice)")
                                    .fontWeight(.bold)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(Color.cyan)
                            .foregroundStyle(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                        }
                        .disabled(proStore.isPurchasing)

                        Button("Restore Purchases") {
                            Task { await proStore.restorePurchases() }
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)

                        if !proStore.statusMessage.isEmpty {
                            Text(proStore.statusMessage)
                                .font(.caption)
                                .foregroundStyle(.cyan)
                                .multilineTextAlignment(.center)
                        }

                        Text("BLE pairing, battery telemetry, media counts, BT Audio reset, and AI Connection Test are always 100% free so you can verify your glasses work before unlocking.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                }
            }
        }
    }

    private func proRow(_ icon: String, _ title: String, _ subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(.cyan)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.subheadline.bold()).foregroundStyle(.white)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
