import Foundation
import LocalAuthentication

/// Connects securely to your self-hosted local AI Bridge ($0.00 extra AI cost, zero Chinese servers).
/// Uses Keychain-backed password lock, private in-memory HTTPCookieStorage, streaming file uploads,
/// centralized 401 re-auth, and strict HTTPS / RFC1918 LAN URL validation.
@MainActor
final class AntigravityBridgeClient: ObservableObject {
    static let defaultBridgeURL = "https://your-bridge.example.com"
    private static let activeProfileDefaultsKey = "pdg.active.profile"
    private static let legacyURLDefaultsKey = "flowlite.bridge.url"
    private static let urlDefaultsPrefix = "pdg.bridge.url"
    private static let keychainPasswordPrefix = "studio_bridge_password"

    @Published var activeProfile: UserProfile
    @Published var bridgeURLString: String
    @Published var isAuthenticated: Bool = true
    @Published var isLocalOnlyMode: Bool = true
    @Published var appLockEnabled: Bool = false
    @Published var isAppLocked: Bool = false
    @Published var aiProvider: DirectAIProvider = .anthropic
    @Published var directModelName: String = ""
    @Published var directBaseURL: String = ""
    @Published var hasDirectAPIKey: Bool = false
    @Published var isLoggingIn: Bool = false
    @Published var authErrorMessage: String = ""
    @Published var hasSavedKeychainPassword: Bool = false

    private var urlDefaultsKey: String {
        "\(Self.urlDefaultsPrefix).\(activeProfile.rawValue)"
    }

    private var keychainPasswordAccount: String {
        activeProfile == .primary ? Self.keychainPasswordPrefix : "\(Self.keychainPasswordPrefix)_\(activeProfile.rawValue)"
    }

    private static func savedURLFor(profile: UserProfile) -> String {
        let perProfile = UserDefaults.standard.string(forKey: "\(urlDefaultsPrefix).\(profile.rawValue)")?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let perProfile, !perProfile.isEmpty { return perProfile }
        if profile == .primary {
            let legacy = UserDefaults.standard.string(forKey: legacyURLDefaultsKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let legacy, !legacy.isEmpty { return legacy }
        }
        return defaultBridgeURL
    }

    @Published var isBusyAI: Bool = false
    @Published var aiStatusText: String = "Connected to your Mac Antigravity ($0)"
    @Published var selectedTier: AITier = .agent
    @Published var chatTurns: [ChatTurn] = []

    @Published var pendingMediaLocalURL: URL?
    @Published var pendingMediaKind: String? // "photo" or "video"
    @Published var pendingMediaName: String?

    @Published var availableFolders: [WorkspaceFolder] = []
    @Published var selectedFolderID: String = ""
    @Published var selectedFolderName: String = "Workspace"
    @Published var isLoadingFolders: Bool = false

    private let session: URLSession
    private let quickLogoutSession: URLSession
    private let cookieStorage: HTTPCookieStorage

    init() {
        let rawProfile = UserDefaults.standard.string(forKey: Self.activeProfileDefaultsKey) ?? UserProfile.primary.rawValue
        let initialProfile = UserProfile(rawValue: rawProfile) ?? .primary
        self.activeProfile = initialProfile
        self.selectedFolderName = initialProfile == .primary
            ? "My Workspace"
            : "\(initialProfile.displayName)'s Clean Build Folder"
        self.bridgeURLString = Self.savedURLFor(profile: initialProfile)
        let acct = initialProfile == .primary ? Self.keychainPasswordPrefix : "\(Self.keychainPasswordPrefix)_\(initialProfile.rawValue)"
        self.hasSavedKeychainPassword = KeychainStore.load(account: acct) != nil

        // Private ephemeral cookie storage: session cookies stay in memory and are wiped cleanly on lock/logout
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 180
        cfg.waitsForConnectivity = false
        cfg.httpShouldSetCookies = true
        cfg.httpCookieAcceptPolicy = .always
        self.cookieStorage = cfg.httpCookieStorage ?? HTTPCookieStorage.shared
        self.session = URLSession(configuration: cfg)

        let logoutCfg = URLSessionConfiguration.ephemeral
        logoutCfg.timeoutIntervalForRequest = 5
        logoutCfg.timeoutIntervalForResource = 5
        logoutCfg.waitsForConnectivity = false
        logoutCfg.httpCookieStorage = self.cookieStorage
        self.quickLogoutSession = URLSession(configuration: logoutCfg)

        LocalMediaStore.shared.setActiveProfile(initialProfile)
        self.appLockEnabled = UserDefaults.standard.bool(forKey: "og.app.lock.enabled")
        self.isAppLocked = self.appLockEnabled
        loadDirectProviderState()
    }

    func setAppLockEnabled(_ enabled: Bool) {
        appLockEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "og.app.lock.enabled")
        if !enabled { isAppLocked = false }
    }

    func unlockAppWithDeviceAuth() async {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            isAppLocked = false
            return
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock Open Smart Glasses")
            if ok { isAppLocked = false }
        } catch {
            authErrorMessage = "Authentication canceled."
        }
    }

    func testActiveDirectProvider() async -> (Bool, String) {
        if aiProvider == .bridge {
            guard let base = validatedBaseURL() else {
                return (false, "❌ Invalid Bridge URL. Enter `https://...` or your local `http://192.168.x.x:8787` address.")
            }
            var req = URLRequest(url: base.appendingPathComponent("api/health"))
            req.timeoutInterval = 8
            do {
                let (_, resp) = try await session.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code == 200 {
                    return (true, "✅ Self-Hosted Bridge reachable at \(base.absoluteString)")
                }
                return (false, "⚠️ Bridge returned HTTP \(code). Check that `open_glasses_bridge.py` is running.")
            } catch {
                return (false, "❌ Cannot reach bridge: \(error.localizedDescription)")
            }
        }
        let storedKey = KeychainStore.load(account: directKeychainAccount(for: aiProvider)) ?? ""
        return await DirectAIProviderClient.testConnection(
            provider: aiProvider,
            apiKey: storedKey,
            model: directModelName,
            customBaseURL: directBaseURL
        )
    }

    private func directKeychainAccount(for provider: DirectAIProvider) -> String {
        "direct_ai_key_\(activeProfile.rawValue)_\(provider.rawValue)"
    }

    func loadDirectProviderState() {
        let savedRaw = UserDefaults.standard.string(forKey: "og.ai.provider.\(activeProfile.rawValue)") ?? DirectAIProvider.anthropic.rawValue
        let prov = DirectAIProvider(rawValue: savedRaw) ?? .anthropic
        aiProvider = prov
        directModelName = UserDefaults.standard.string(forKey: "og.ai.model.\(activeProfile.rawValue).\(prov.rawValue)") ?? prov.defaultModel
        directBaseURL = UserDefaults.standard.string(forKey: "og.ai.baseurl.\(activeProfile.rawValue).\(prov.rawValue)") ?? prov.defaultBaseURL
        hasDirectAPIKey = !(KeychainStore.load(account: directKeychainAccount(for: prov)) ?? "").isEmpty
    }

    func selectDirectProvider(_ provider: DirectAIProvider) {
        aiProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "og.ai.provider.\(activeProfile.rawValue)")
        directModelName = UserDefaults.standard.string(forKey: "og.ai.model.\(activeProfile.rawValue).\(provider.rawValue)") ?? provider.defaultModel
        directBaseURL = UserDefaults.standard.string(forKey: "og.ai.baseurl.\(activeProfile.rawValue).\(provider.rawValue)") ?? provider.defaultBaseURL
        hasDirectAPIKey = !(KeychainStore.load(account: directKeychainAccount(for: provider)) ?? "").isEmpty
        if provider != .bridge {
            aiStatusText = "Direct AI ready · \(provider.displayName)"
        }
    }

    func saveDirectProviderSettings(provider: DirectAIProvider, apiKey: String, model: String, baseURL: String) -> String {
        selectDirectProvider(provider)
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanURL = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        UserDefaults.standard.set(cleanModel.isEmpty ? provider.defaultModel : cleanModel, forKey: "og.ai.model.\(activeProfile.rawValue).\(provider.rawValue)")
        UserDefaults.standard.set(cleanURL.isEmpty ? provider.defaultBaseURL : cleanURL, forKey: "og.ai.baseurl.\(activeProfile.rawValue).\(provider.rawValue)")
        directModelName = cleanModel.isEmpty ? provider.defaultModel : cleanModel
        directBaseURL = cleanURL.isEmpty ? provider.defaultBaseURL : cleanURL
        if !cleanKey.isEmpty {
            _ = KeychainStore.save(cleanKey, account: directKeychainAccount(for: provider))
            hasDirectAPIKey = true
        }
        aiStatusText = "Direct AI active · \(provider.displayName) (\(directModelName))"
        return "Saved \(provider.displayName) settings to iPhone Keychain."
    }

    func enterDirectAIMode(_ provider: DirectAIProvider = .anthropic) {
        selectDirectProvider(provider)
        isLocalOnlyMode = true
        isAuthenticated = true
        authErrorMessage = ""
        selectedFolderName = "\(provider.shortBadge) Direct Mode"
        aiStatusText = hasDirectAPIKey || !provider.requiresAPIKey
            ? "Direct AI ready · \(provider.displayName)"
            : "Add \(provider.displayName) key on Bluetooth tab to chat"
    }

    func enterLocalOnlyMode() {
        purgeAllCookies()
        isLocalOnlyMode = true
        isAuthenticated = true
        authErrorMessage = ""
        selectedFolderName = "Local Glasses Mode (BLE Only)"
        aiStatusText = "Local Glasses Mode · Sign in to enable AI Bridge"
    }

    func selectProfile(_ profile: UserProfile) {
        guard activeProfile != profile else { return }
        purgeAllCookies()
        isLocalOnlyMode = false
        isAuthenticated = false
        authErrorMessage = ""
        chatTurns.removeAll()
        clearPendingMedia()
        availableFolders.removeAll()
        selectedFolderID = ""
        selectedFolderName = profile == .primary ? "My Workspace" : "\(profile.displayName)'s Clean Build Folder"

        activeProfile = profile
        UserDefaults.standard.set(profile.rawValue, forKey: Self.activeProfileDefaultsKey)
        bridgeURLString = Self.savedURLFor(profile: profile)
        hasSavedKeychainPassword = KeychainStore.load(account: keychainPasswordAccount) != nil
        LocalMediaStore.shared.setActiveProfile(profile)
    }

    // MARK: - Strict URL Validation & Security

    static func validateBridgeURL(_ raw: String) -> URL? {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(),
              !host.isEmpty,
              url.user == nil,
              url.password == nil,
              url.query == nil,
              url.fragment == nil else {
            return nil
        }

        if scheme == "https" {
            return url
        }

        // Plain HTTP is strictly limited to loopback, valid <label>.local Bonjour host, or RFC1918 IPv4 literals
        if scheme == "http" {
            if host == "127.0.0.1" || host == "localhost" {
                return url
            }
            if host.hasSuffix(".local") && host.count > ".local".count && !host.hasPrefix(".") {
                return url
            }
            if isPrivateRFC1918IPv4(host) {
                return url
            }
        }
        return nil
    }

    private static func isPrivateRFC1918IPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return false }
        if octets[0] == 10 { return true }
        if octets[0] == 192 && octets[1] == 168 { return true }
        if octets[0] == 172 && (16...31).contains(octets[1]) { return true }
        return false
    }

    func validatedBaseURL() -> URL? {
        Self.validateBridgeURL(bridgeURLString)
    }

    @discardableResult
    func saveBridgeURL(_ raw: String) -> (Bool, String) {
        guard let valid = Self.validateBridgeURL(raw) else {
            return (false, "URL must be https:// or a local Mac LAN IP (e.g. http://192.168.x.x:8787).")
        }
        let oldOrigin = originKey(for: validatedBaseURL())
        let newOrigin = originKey(for: valid)
        let normalized = valid.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        bridgeURLString = normalized
        UserDefaults.standard.set(normalized, forKey: urlDefaultsKey)

        // Never silently post Keychain password to a newly changed host
        if isAuthenticated && oldOrigin != newOrigin {
            purgeAllCookies()
            isAuthenticated = false
            authErrorMessage = "Bridge URL changed — sign in to verify the new host."
            return (true, "Bridge URL saved — please sign in again to verify the new host.")
        }
        return (true, "Saved Bridge URL.")
    }

    private func originKey(for url: URL?) -> String {
        guard let url else { return "" }
        return "\(url.scheme?.lowercased() ?? "")://\(url.host?.lowercased() ?? ""):\(url.port ?? -1)"
    }

    private func purgeAllCookies() {
        for cookie in cookieStorage.cookies ?? [] {
            cookieStorage.deleteCookie(cookie)
        }
    }

    // MARK: - Authentication & Fail-Closed Biometric Unlock

    func unlockWithBiometrics() async {
        guard let savedPw = KeychainStore.load(account: keychainPasswordAccount), !savedPw.isEmpty else {
            authErrorMessage = "Enter \(activeProfile.displayName)'s password once to enable Face ID."
            return
        }
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            // Fail closed — never auto-login without verifying the device owner
            authErrorMessage = "Face ID / Passcode unavailable — enter your password below."
            return
        }
        do {
            let ok = try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock PDG (\(activeProfile.displayName))")
            if ok {
                await login(password: savedPw, saveToKeychain: true)
            } else {
                authErrorMessage = "Authentication required — enter your password."
            }
        } catch {
            authErrorMessage = "Face ID canceled — enter password below."
        }
    }

    @discardableResult
    func login(password: String, saveToKeychain: Bool = true) async -> Bool {
        let trimmedPw = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPw.isEmpty else {
            authErrorMessage = "Enter \(activeProfile.displayName)'s password."
            return false
        }
        guard let base = validatedBaseURL() else {
            authErrorMessage = "Bridge URL must be https:// (or local Mac LAN IP)."
            return false
        }

        isLoggingIn = true
        authErrorMessage = ""
        defer { isLoggingIn = false }

        var req = URLRequest(url: base.appendingPathComponent("api/login"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "password": trimmedPw,
            "profile": activeProfile.rawValue
        ])

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = try? JSONDecoder().decode(BridgeLoginResponse.self, from: data)
            if code == 200 && parsed?.ok == true {
                if saveToKeychain {
                    hasSavedKeychainPassword = KeychainStore.save(trimmedPw, account: keychainPasswordAccount)
                }
                let normalized = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                bridgeURLString = normalized
                UserDefaults.standard.set(normalized, forKey: urlDefaultsKey)
                LocalMediaStore.shared.setActiveProfile(activeProfile)
                isAuthenticated = true
                aiStatusText = "\(activeProfile.displayName) connected ($0)"
                Task { await fetchWorkspaceFolders() }
                return true
            } else {
                authErrorMessage = parsed?.error ?? "Sign-in failed (HTTP \(code))."
                return false
            }
        } catch {
            authErrorMessage = "Cannot reach Mac bridge: \(error.localizedDescription)"
            return false
        }
    }

    func changePassword(newPassword: String) async -> (Bool, String) {
        let clean = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count >= 6 && clean.count <= 128 else {
            return (false, "Password must be 6 to 128 characters.")
        }
        guard let base = validatedBaseURL() else {
            return (false, "Invalid Bridge URL.")
        }
        var req = URLRequest(url: base.appendingPathComponent("api/change-password"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["new_password": clean])

        do {
            let (data, code) = try await performAuthorizedData(for: req)
            let parsed = try? JSONDecoder().decode(BridgeLoginResponse.self, from: data)
            if code == 200 && parsed?.ok == true {
                hasSavedKeychainPassword = KeychainStore.save(clean, account: keychainPasswordAccount)
                return (true, "\(activeProfile.displayName)'s password updated on Mac & Keychain!")
            }
            return (false, parsed?.error ?? "Update failed (HTTP \(code)).")
        } catch {
            return (false, "Network error: \(error.localizedDescription)")
        }
    }

    func logout(clearSavedPassword: Bool = false) async {
        // Lock immediately on device, even if offline, then notify Mac bridge asynchronously with a 5s timeout
        let baseToNotify = validatedBaseURL()
        var notifyReq: URLRequest? = nil
        if let baseToNotify {
            var r = URLRequest(url: baseToNotify.appendingPathComponent("api/logout"))
            r.httpMethod = "POST"
            if let cookies = cookieStorage.cookies(for: baseToNotify), !cookies.isEmpty {
                for (k, v) in HTTPCookie.requestHeaderFields(with: cookies) {
                    r.setValue(v, forHTTPHeaderField: k)
                }
            }
            notifyReq = r
        }

        purgeAllCookies()
        if clearSavedPassword {
            KeychainStore.delete(account: keychainPasswordAccount)
            hasSavedKeychainPassword = false
        }
        LocalMediaStore.shared.cleanupTemporaryExportFiles()
        isAuthenticated = false

        if let notifyReq {
            let logoutClient = quickLogoutSession
            Task.detached {
                _ = try? await logoutClient.data(for: notifyReq)
            }
        }
    }

    // MARK: - Media Queueing & Streaming Upload

    func stagePendingMedia(url: URL, kind: String) {
        pendingMediaLocalURL = url
        pendingMediaKind = kind
        pendingMediaName = url.lastPathComponent
    }

    func clearPendingMedia() {
        pendingMediaLocalURL = nil
        pendingMediaKind = nil
        pendingMediaName = nil
    }

    /// Streams local file directly from disk via URLSession.upload(for:fromFile:) — zero OOM even for 200MB videos.
    func uploadLocalFile(_ fileURL: URL, kind: String) async throws -> BridgeUploadResponse {
        guard let base = validatedBaseURL(),
              var comps = URLComponents(url: base.appendingPathComponent("api/upload-media"), resolvingAgainstBaseURL: false) else {
            throw NSError(domain: "OpenGlasses", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid Bridge URL"])
        }
        comps.queryItems = [
            URLQueryItem(name: "kind", value: kind),
            URLQueryItem(name: "name", value: fileURL.lastPathComponent)
        ]
        guard let uploadURL = comps.url else {
            throw NSError(domain: "OpenGlasses", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid upload URL"])
        }

        var req = URLRequest(url: uploadURL)
        req.httpMethod = "POST"
        let ext = fileURL.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "mp4", "m4v": mime = "video/mp4"
        case "mov": mime = "video/quicktime"
        case "png": mime = "image/png"
        case "webp": mime = "image/webp"
        default: mime = kind == "video" ? "video/mp4" : "image/jpeg"
        }
        req.setValue(mime, forHTTPHeaderField: "Content-Type")

        var (data, resp) = try await session.upload(for: req, fromFile: fileURL)
        var code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            let reauthed = await silentReauthenticate()
            if reauthed {
                (data, resp) = try await session.upload(for: req, fromFile: fileURL)
                code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            }
        }
        if code == 401 {
            isAuthenticated = false
            throw NSError(domain: "OpenGlasses", code: 401, userInfo: [NSLocalizedDescriptionKey: "Session expired — sign in again."])
        }
        let parsed = try? JSONDecoder().decode(BridgeUploadResponse.self, from: data)
        if code == 200, let parsed, parsed.ok == true {
            return parsed
        }
        throw NSError(domain: "OpenGlasses", code: code, userInfo: [NSLocalizedDescriptionKey: parsed?.error ?? "Upload failed (HTTP \(code))"])
    }

    // MARK: - Ask Antigravity & Poll

    func askAntigravity(
        prompt: String,
        voiceEnabled: Bool,
        requestRemoteTTS: Bool = true,
        onVoiceAudio: @escaping (String?, String) -> Void
    ) async {
        let cleanPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty, !isBusyAI else { return }

        // Direct-from-iPhone BYO-AI mode (Claude, OpenAI, Gemini, OpenRouter, or Local Ollama — ZERO Mac server needed!)
        if aiProvider != .bridge {
            isBusyAI = true
            defer { isBusyAI = false }
            let pendingImage = (pendingMediaKind != "video") ? pendingMediaLocalURL : nil
            let mediaBadge: String? = pendingImage.map { "📷 \($0.lastPathComponent)" }
            let priorHistory = chatTurns
            chatTurns.append(ChatTurn(isUser: true, text: cleanPrompt, mediaBadge: mediaBadge))
            aiStatusText = "\(aiProvider.shortBadge) thinking..."
            do {
                let storedKey = KeychainStore.load(account: directKeychainAccount(for: aiProvider)) ?? ""
                let res = try await DirectAIProviderClient.ask(
                    provider: aiProvider,
                    apiKey: storedKey,
                    model: directModelName,
                    customBaseURL: directBaseURL,
                    prompt: cleanPrompt,
                    history: priorHistory,
                    imageURL: pendingImage,
                    wantOpenAITTS: voiceEnabled && requestRemoteTTS
                )
                if pendingImage != nil { clearPendingMedia() }
                let displayReply = res.text.isEmpty ? "Done!" : res.text
                chatTurns.append(ChatTurn(isUser: false, text: displayReply, mediaBadge: nil))
                aiStatusText = "\(aiProvider.shortBadge) replied"
                if voiceEnabled {
                    onVoiceAudio(res.audioBase64, displayReply)
                }
            } catch {
                let errMsg = error.localizedDescription
                chatTurns.append(ChatTurn(isUser: false, text: errMsg, mediaBadge: nil))
                aiStatusText = errMsg
            }
            return
        }

        guard let base = validatedBaseURL() else {
            aiStatusText = "Check Bridge URL on Bluetooth tab."
            return
        }

        isBusyAI = true
        defer { isBusyAI = false }

        var remoteMediaPath: String? = nil
        var remoteMediaKind: String? = nil
        var mediaBadge: String? = nil
        let hadPendingMedia = (pendingMediaLocalURL != nil && pendingMediaKind != nil)

        if let localURL = pendingMediaLocalURL, let kind = pendingMediaKind {
            aiStatusText = "Uploading \(kind) securely to your Mac..."
            do {
                let uploaded = try await uploadLocalFile(localURL, kind: kind)
                remoteMediaPath = uploaded.path
                remoteMediaKind = uploaded.kind ?? kind
                mediaBadge = kind == "video" ? "🎬 \(localURL.lastPathComponent)" : "📷 \(localURL.lastPathComponent)"
            } catch {
                aiStatusText = "Upload failed: \(error.localizedDescription)"
                return
            }
        }

        chatTurns.append(ChatTurn(isUser: true, text: cleanPrompt, mediaBadge: mediaBadge))
        aiStatusText = "Antigravity thinking ($0)..."

        var payload: [String: Any] = [
            "text": cleanPrompt,
            "tier": remoteMediaPath != nil && selectedTier == .quick ? AITier.agent.rawValue : selectedTier.rawValue
        ]
        if !selectedFolderID.isEmpty { payload["project_id"] = selectedFolderID }
        if let path = remoteMediaPath { payload["media_path"] = path }
        if let kind = remoteMediaKind { payload["media_kind"] = kind }

        var askReq = URLRequest(url: base.appendingPathComponent("api/ask"))
        askReq.httpMethod = "POST"
        askReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        askReq.httpBody = try? JSONSerialization.data(withJSONObject: payload)

        do {
            let (data, code) = try await performAuthorizedData(for: askReq)
            if code == 401 {
                aiStatusText = "Session expired — sign in again."
                return
            }
            let askParsed = try? JSONDecoder().decode(BridgeAskResponse.self, from: data)
            guard code == 200, let cid = askParsed?.conversation_id, !cid.isEmpty else {
                let errText = askParsed?.error ?? "Antigravity error (HTTP \(code))."
                chatTurns.append(ChatTurn(isUser: false, text: errText, mediaBadge: nil))
                aiStatusText = errText
                return
            }

            if hadPendingMedia {
                clearPendingMedia()
            }

            // Immediate server-side long-polling (150ms local check on Mac, up to 12s/round × 20 rounds = 4 min for full Mac Agent tool/subagent runs!)
            let wantServerTTS = voiceEnabled && requestRemoteTTS
            let startedAt = Date()
            for attempt in 0..<20 {
                if attempt > 0 {
                    let elapsed = Int(Date().timeIntervalSince(startedAt))
                    aiStatusText = "Mac Agent working with tools (\(elapsed)s)..."
                    try? await Task.sleep(nanoseconds: 150_000_000)
                }
                guard var comps = URLComponents(url: base.appendingPathComponent("api/poll"), resolvingAgainstBaseURL: false) else {
                    aiStatusText = "Invalid poll URL."
                    return
                }
                comps.queryItems = [
                    URLQueryItem(name: "cid", value: cid),
                    URLQueryItem(name: "tts", value: wantServerTTS ? "1" : "0"),
                    URLQueryItem(name: "wait", value: "12")
                ]
                guard let pollURL = comps.url else { continue }
                let (pollData, pollCode) = try await performAuthorizedData(for: URLRequest(url: pollURL))
                if pollCode == 401 {
                    aiStatusText = "Session expired — sign in again."
                    return
                }
                if pollCode != 200 { continue }
                guard let poll = try? JSONDecoder().decode(BridgePollResponse.self, from: pollData) else { continue }
                if poll.done == true {
                    let reply = (poll.reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let displayReply = reply.isEmpty ? "Done!" : reply
                    chatTurns.append(ChatTurn(isUser: false, text: displayReply, mediaBadge: nil))
                    aiStatusText = "Antigravity replied ($0)"
                    if voiceEnabled {
                        onVoiceAudio(poll.audio_b64, displayReply)
                    }
                    return
                }
            }
            aiStatusText = "Antigravity is still executing a deep Mac task — check back in a moment."
        } catch {
            aiStatusText = "Bridge error: \(error.localizedDescription)"
        }
    }

    func resetSession() async {
        chatTurns.removeAll()
        clearPendingMedia()
        guard let base = validatedBaseURL() else {
            aiStatusText = "Cleared local chat (check Bridge URL)."
            return
        }
        var req = URLRequest(url: base.appendingPathComponent("api/reset-session"))
        req.httpMethod = "POST"
        do {
            let (_, code) = try await performAuthorizedData(for: req)
            aiStatusText = (code == 200) ? "Fresh Antigravity session started." : "Local chat cleared (Mac bridge HTTP \(code))."
        } catch {
            aiStatusText = "Local chat cleared (Mac bridge unreachable)."
        }
    }

    // MARK: - Workspace Folder Selection

    func fetchWorkspaceFolders() async {
        guard let base = validatedBaseURL() else { return }
        isLoadingFolders = true
        defer { isLoadingFolders = false }

        let req = URLRequest(url: base.appendingPathComponent("api/projects"))
        do {
            let (data, code) = try await performAuthorizedData(for: req)
            guard code == 200,
                  let parsed = try? JSONDecoder().decode(BridgeProjectsResponse.self, from: data),
                  parsed.ok == true else { return }
            if let folders = parsed.projects {
                availableFolders = folders
            }
            if let activeID = parsed.active_project_id, !activeID.isEmpty {
                selectedFolderID = activeID
            }
            if let activeName = parsed.active_project_name, !activeName.isEmpty {
                selectedFolderName = activeName
            }
        } catch {
            // Keep existing cached list if temporarily offline
        }
    }

    func selectWorkspaceFolder(_ folder: WorkspaceFolder) async -> Bool {
        guard let base = validatedBaseURL() else { return false }
        var req = URLRequest(url: base.appendingPathComponent("api/select-project"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["project_id": folder.id])

        do {
            let (data, code) = try await performAuthorizedData(for: req)
            guard code == 200,
                  let parsed = try? JSONDecoder().decode(BridgeSelectProjectResponse.self, from: data),
                  parsed.ok == true else {
                aiStatusText = "Could not switch folder (HTTP \(code))."
                return false
            }
            selectedFolderID = folder.id
            selectedFolderName = folder.name
            chatTurns.removeAll()
            clearPendingMedia()
            aiStatusText = "Folder: \(folder.name) — ready!"
            return true
        } catch {
            aiStatusText = "Folder switch failed: \(error.localizedDescription)"
            return false
        }
    }

    // MARK: - Exports

    func exportToMacDownloads() async -> String {
        guard let base = validatedBaseURL() else { return "Invalid Bridge URL." }
        var req = URLRequest(url: base.appendingPathComponent("api/export-to-mac"))
        req.httpMethod = "POST"
        do {
            let (data, code) = try await performAuthorizedData(for: req)
            if code == 401 { return "Session expired — sign in again." }
            let parsed = try? JSONDecoder().decode(BridgeMacExportResponse.self, from: data)
            if code == 200, parsed?.ok == true {
                return "Exported \(parsed?.count ?? 0) files to Mac Downloads!"
            }
            return parsed?.error ?? "Mac export failed (HTTP \(code))."
        } catch {
            return "Mac export error: \(error.localizedDescription)"
        }
    }

    func downloadMacExportZip() async -> URL? {
        guard let base = validatedBaseURL() else { return nil }
        let url = base.appendingPathComponent("api/export-zip")
        do {
            var (tempURL, resp) = try await session.download(from: url)
            var code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code == 401 {
                try? FileManager.default.removeItem(at: tempURL)
                let reauthed = await silentReauthenticate()
                if reauthed {
                    (tempURL, resp) = try await session.download(from: url)
                    code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                }
            }
            if code == 401 {
                isAuthenticated = false
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
            guard code == 200 else {
                try? FileManager.default.removeItem(at: tempURL)
                return nil
            }
            let dst = FileManager.default.temporaryDirectory.appendingPathComponent("PDG_Mac_Studio_Export.zip")
            try? FileManager.default.removeItem(at: dst)
            try FileManager.default.moveItem(at: tempURL, to: dst)
            return dst
        } catch {
            return nil
        }
    }

    func buildLocalTranscriptMarkdown() -> String {
        var lines = ["# Open Smart Glasses AI Transcript", ""]
        if chatTurns.isEmpty {
            lines.append("No messages recorded in this session yet.")
        } else {
            let df = DateFormatter()
            df.dateStyle = .short
            df.timeStyle = .medium
            for turn in chatTurns {
                let speaker = turn.isUser ? "**You**" : "**Antigravity**"
                let badge = turn.mediaBadge.map { " [\($0)]" } ?? ""
                lines.append("### \(speaker)\(badge) — \(df.string(from: turn.timestamp))")
                lines.append(turn.text)
                lines.append("")
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Centralized Authorized Request Helper

    private func performAuthorizedData(for req: URLRequest) async throws -> (Data, Int) {
        var (data, resp) = try await session.data(for: req)
        var code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 401 {
            let reauthed = await silentReauthenticate()
            if reauthed {
                (data, resp) = try await session.data(for: req)
                code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            }
        }
        if code == 401 {
            isAuthenticated = false
        }
        return (data, code)
    }

    private func silentReauthenticate() async -> Bool {
        guard let savedPw = KeychainStore.load(account: keychainPasswordAccount),
              !savedPw.isEmpty,
              let base = validatedBaseURL() else { return false }
        var req = URLRequest(url: base.appendingPathComponent("api/login"))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: [
            "password": savedPw,
            "profile": activeProfile.rawValue
        ])
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let parsed = try? JSONDecoder().decode(BridgeLoginResponse.self, from: data)
            return code == 200 && parsed?.ok == true
        } catch {
            return false
        }
    }
}
