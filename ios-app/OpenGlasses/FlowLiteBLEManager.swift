import CoreBluetooth
import Foundation
import NetworkExtension

/// 100% Local Native CoreBluetooth Controller for VisionRay Flow Lite Glasses.
/// Implements the verified 'MY' Protobuf GATT protocol directly on iPhone
/// with zero third-party SDK binaries and zero Chinese cloud connections.
@MainActor
final class FlowLiteBLEManager: NSObject, ObservableObject {
    nonisolated static let serviceMainUUID = CBUUID(string: "FEA8")
    nonisolated static let charNotifyFE10 = CBUUID(string: "FE10")
    nonisolated static let charWriteFE11 = CBUUID(string: "FE11")
    nonisolated static let serviceBatteryUUID = CBUUID(string: "180F")
    nonisolated static let charBatteryLevel = CBUUID(string: "2A19")

    private static let savedPeripheralPrefix = "flowlite.saved.peripheral.uuid"
    private static let maxMYPayload = 4096
    private static let maxRxBufferBytes = 65_536
    nonisolated static let defaultWifiSSID = "Glass-01"
    nonisolated static let defaultWifiPass = "12345678"

    @Published var activeProfile: UserProfile = .primary
    @Published var bluetoothStateText: String = "Initializing Bluetooth..."
    @Published var isScanning: Bool = false
    @Published var isConnecting: Bool = false
    @Published var isSnappingPhoto: Bool = false
    @Published var isRecordingVideo: Bool = false
    @Published var recordingSeconds: Int = 0
    @Published var telemetry: GlassesTelemetry = GlassesTelemetry()
    @Published var discoveredDevices: [DiscoveredGlasses] = []
    @Published var lastStatusMessage: String = "Tap Scan Glasses to connect your Flow Lite."
    @Published var lastCapturedPhotoURL: URL?

    // Persistent Glasses Wi-Fi Video & HD Photo Sync State
    @Published var isWifiSyncActive: Bool = false
    @Published var isDownloadingGlassesMedia: Bool = false
    @Published var glassesFileSyncReady: Bool = false
    @Published var glassesFileBaseURL: String = ""
    @Published var wifiSyncStatusMessage: String = ""
    @Published var lastDepositBanner: String = ""

    var onPhotoCaptured: ((URL) -> Void)?

    private var savedPeripheralKey: String {
        "\(Self.savedPeripheralPrefix).\(activeProfile.rawValue)"
    }
    private var wifiSyncPollTask: Task<Void, Never>?
    private var wifiBootTask: Task<Void, Never>?

    private var central: CBCentralManager!
    private var peripheralsByID: [UUID: CBPeripheral] = [:]
    private var activePeripheral: CBPeripheral?
    private var writeCharFE11: CBCharacteristic?
    private var notifyCharFE10: CBCharacteristic?
    private var batteryChar: CBCharacteristic?
    private var didInitialTelemetrySync: Bool = false
    private var userRequestedDisconnect: Bool = false

    private var rxBuffer = Data()
    private var photoChunks: [Int: Data] = [:]
    private var orderedPhotoChunks: [Data] = []
    private var photoCaptureContinuation: CheckedContinuation<URL?, Never>?
    private var photoTimeoutTask: Task<Void, Never>?
    private var scanTimeoutTask: Task<Void, Never>?
    private var recTimer: Timer?
    private var recordingTargetSeconds: Int = 60

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: - Scanning & Connection

    func startScan() {
        guard central.state == .poweredOn else {
            lastStatusMessage = "Turn on iPhone Bluetooth first."
            return
        }
        scanTimeoutTask?.cancel()
        discoveredDevices.removeAll()
        isScanning = true
        lastStatusMessage = "Scanning for Flow Lite glasses..."
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])

        // Also surface already-connected peripherals exposing FEA8
        let alreadyConnected = central.retrieveConnectedPeripherals(withServices: [Self.serviceMainUUID])
        for p in alreadyConnected {
            registerDiscovered(peripheral: p, advertisedName: p.name, hasGlassesService: true, rssi: -45)
        }

        scanTimeoutTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        scanTimeoutTask?.cancel()
        scanTimeoutTask = nil
        isScanning = false
        if central.state == .poweredOn {
            central.stopScan()
        }
        if discoveredDevices.isEmpty && !telemetry.connected {
            lastStatusMessage = "No glasses found — make sure Flow Lite is powered on."
        }
    }

    func setActiveProfile(_ profile: UserProfile) {
        guard activeProfile != profile else { return }
        activeProfile = profile
        // Keep current glasses connected if same person, or reconnect to that profile's saved pair
        if let savedStr = UserDefaults.standard.string(forKey: savedPeripheralKey),
           let uuid = UUID(uuidString: savedStr),
           activePeripheral?.identifier != uuid,
           central.state == .poweredOn {
            let known = central.retrievePeripherals(withIdentifiers: [uuid])
            if let p = known.first {
                connect(peripheral: p)
            }
        }
    }

    /// Silently re-arms CoreBluetooth's persistent pending connection whenever glasses sleep, drop out of range,
    /// or the app returns to the foreground (zero manual re-scanning needed).
    func ensureAutoReconnect() {
        guard central.state == .poweredOn, !telemetry.connected, !userRequestedDisconnect else { return }
        if let p = activePeripheral {
            isConnecting = true
            lastStatusMessage = "Waiting for Flow Lite to wake up — auto-reconnecting..."
            central.connect(p, options: nil)
            return
        }
        if let savedStr = UserDefaults.standard.string(forKey: savedPeripheralKey)
            ?? (activeProfile == .primary ? UserDefaults.standard.string(forKey: Self.savedPeripheralPrefix) : nil),
           let uuid = UUID(uuidString: savedStr),
           let p = central.retrievePeripherals(withIdentifiers: [uuid]).first {
            connect(peripheral: p)
            return
        }
        if let already = central.retrieveConnectedPeripherals(withServices: [Self.serviceMainUUID]).first {
            connect(peripheral: already)
        }
    }

    func connectSavedOrScan() {
        guard central.state == .poweredOn else { return }
        userRequestedDisconnect = false
        if let savedStr = UserDefaults.standard.string(forKey: savedPeripheralKey)
            ?? (activeProfile == .primary ? UserDefaults.standard.string(forKey: Self.savedPeripheralPrefix) : nil),
           let uuid = UUID(uuidString: savedStr) {
            let known = central.retrievePeripherals(withIdentifiers: [uuid])
            if let p = known.first {
                connect(peripheral: p)
                return
            }
        }
        let connected = central.retrieveConnectedPeripherals(withServices: [Self.serviceMainUUID])
        if let first = connected.first {
            connect(peripheral: first)
            return
        }
        startScan()
    }

    func connect(deviceID: UUID) {
        if let p = peripheralsByID[deviceID] {
            connect(peripheral: p)
        }
    }

    func connect(peripheral: CBPeripheral) {
        stopScan()
        userRequestedDisconnect = false
        if let current = activePeripheral, current.identifier != peripheral.identifier {
            central.cancelPeripheralConnection(current)
        }
        cleanupConnectionState()
        isConnecting = true
        activePeripheral = peripheral
        peripheral.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedPeripheralKey)
        lastStatusMessage = "Connecting to \(peripheral.name ?? "Flow Lite")..."
        central.connect(peripheral, options: nil)
    }

    func disconnect() {
        userRequestedDisconnect = true
        if let p = activePeripheral {
            central.cancelPeripheralConnection(p)
        }
        activePeripheral = nil
        cleanupConnectionState()
        lastStatusMessage = "Disconnected from Flow Lite."
    }

    // MARK: - Verified 'MY' Protobuf Commands

    func refreshTelemetry() {
        guard isReady else {
            lastStatusMessage = "Connect Flow Lite on the Bluetooth tab first."
            return
        }
        if let bChar = batteryChar {
            activePeripheral?.readValue(for: bChar)
        }
        sendMY(group: 1, cmd: 1, payload: Data())
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, let self, self.isReady else { return }
            self.sendMY(group: 1, cmd: 4, payload: Data())
            try? await Task.sleep(nanoseconds: 180_000_000)
            guard !Task.isCancelled, self.isReady else { return }
            self.sendMY(group: 1, cmd: 9, payload: Data())
        }
        lastStatusMessage = "Refreshing live battery & file counts..."
    }

    /// Syncs iPhone clock and switches glasses voice prompts to English (language = 0) on BLE connect.
    private func syncClockAndEnglishPrompts() {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 550_000_000)
            guard !Task.isCancelled, let self, self.isReady else { return }
            // SetTimeInfo: group=2, cmd=3, field 1=uint32 unix timestamp, field 2=int32 tz minutes
            let ts = UInt32(max(0, Int(Date().timeIntervalSince1970)))
            let tzMin = Int32(TimeZone.current.secondsFromGMT() / 60)
            var timePayload = Data([0x08])
            timePayload.append(Self.encodeVarint(UInt64(ts)))
            timePayload.append(0x10)
            timePayload.append(Self.encodeVarint(UInt64(bitPattern: Int64(tzMin))))
            self.sendMY(group: 2, cmd: 3, payload: timePayload)

            // SetLanguageInfo: group=2, cmd=4, field 1=uint32 language (0=English, 1=Chinese)
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, self.isReady else { return }
            self.sendMY(group: 2, cmd: 4, payload: Data([0x08, 0x00]))
        }
    }

    /// Triggers ModeAIRecognition (4d59 0200 0200 0801) and streams the live JPEG over BLE FE10.
    func snapAIPhoto() async -> URL? {
        guard isReady else {
            lastStatusMessage = "Connect Flow Lite glasses first."
            return nil
        }
        guard !isSnappingPhoto else { return nil }

        isSnappingPhoto = true
        photoChunks.removeAll()
        orderedPhotoChunks.removeAll()
        rxBuffer.removeAll()
        lastStatusMessage = "Firing Flow Lite lens..."

        return await withCheckedContinuation { cont in
            self.photoCaptureContinuation = cont
            self.sendMY(group: 2, cmd: 0, payload: Data([0x08, 0x01]))

            self.photoTimeoutTask?.cancel()
            self.photoTimeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 12_000_000_000)
                guard !Task.isCancelled, let self, self.isSnappingPhoto else { return }
                self.finalizePhotoCapture(timedOut: true)
            }
        }
    }

    func snapHDPhoto() {
        guard isReady else {
            lastStatusMessage = "Connect Flow Lite glasses first."
            return
        }
        sendMY(group: 2, cmd: 0, payload: Data([0x08, 0x00]))
        lastStatusMessage = "8MP HD Photo snapped onto Flow Lite storage!"
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, let self, self.isReady else { return }
            self.sendMY(group: 1, cmd: 4, payload: Data())
        }
    }

    func startVideo(durationSeconds: Int) {
        guard isReady else {
            lastStatusMessage = "Connect Flow Lite glasses first."
            return
        }
        let clamped = max(15, min(600, durationSeconds))
        // Exact CRPVideoConfig protobuf: field 1 (fps) = 30, field 2 (maxDuration) = clamped
        var cfg = Data([0x08, 30, 0x10])
        cfg.append(Self.encodeVarint(UInt64(clamped)))

        // Exact CRPVideoRecord protobuf: field 1 (action) = 1 (StartRecord), field 2 (config) = cfg
        var payload = Data([0x08, 0x01, 0x12])
        payload.append(Self.encodeVarint(UInt64(cfg.count)))
        payload.append(cfg)

        sendMY(group: 2, cmd: 1, payload: payload)
        recordingTargetSeconds = clamped
        isRecordingVideo = true
        recordingSeconds = 0
        recTimer?.invalidate()
        recTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRecordingVideo else { return }
                self.recordingSeconds += 1
                if self.recordingSeconds >= self.recordingTargetSeconds {
                    self.isRecordingVideo = false
                    self.recTimer?.invalidate()
                    self.recTimer = nil
                    self.lastStatusMessage = "Video finished — auto-downloading to your iPhone..."
                    self.scheduleFileCountRefresh(autoSyncAfter: true)
                }
            }
        }
        lastStatusMessage = "Recording 1080p 30fps video on PDG lens..."
    }

    func stopVideo() {
        guard isReady else { return }
        // Exact CRPVideoRecord protobuf: action = 0 (StopRecord), config = {fps: 0, maxDuration: 0}
        let stopPayload = Data([0x08, 0x00, 0x12, 0x04, 0x08, 0x00, 0x10, 0x00])
        sendMY(group: 2, cmd: 1, payload: stopPayload)
        isRecordingVideo = false
        recTimer?.invalidate()
        recTimer = nil
        lastStatusMessage = "Video stopped — auto-downloading to your iPhone..."
        scheduleFileCountRefresh(autoSyncAfter: true)
    }

    private func scheduleFileCountRefresh(autoSyncAfter: Bool = false) {
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            guard !Task.isCancelled, let self, self.isReady else { return }
            self.sendMY(group: 1, cmd: 4, payload: Data())
            if autoSyncAfter && !self.isWifiSyncActive {
                try? await Task.sleep(nanoseconds: 500_000_000)
                guard !Task.isCancelled, self.isReady, !self.isWifiSyncActive else { return }
                self.startGlassesWifiVideoSync()
            }
        }
    }

    func disableGlassesWifi() {
        wifiBootTask?.cancel()
        wifiBootTask = nil
        wifiSyncPollTask?.cancel()
        wifiSyncPollTask = nil
        isWifiSyncActive = false
        isDownloadingGlassesMedia = false
        glassesFileSyncReady = false
        glassesFileBaseURL = ""
        leaveGlassesHotspot()
        guard isReady else {
            lastStatusMessage = "Connect PDG Glasses first."
            return
        }
        sendMY(group: 4, cmd: 2, payload: Data())
        wifiSyncStatusMessage = "Glasses Wi-Fi turned OFF."
        lastStatusMessage = "Sent Wi-Fi OFF command to PDG Glasses."
    }

    /// Sends verified clearPairInfo (group=2, cmd=0x10) to wipe stuck Classic Bluetooth Audio pairing
    /// inside the Flow Lite glasses so iPhone Settings -> Bluetooth can pair Speakers + Mic cleanly.
    func clearGlassesPairInfo() {
        guard isReady else {
            lastStatusMessage = "Connect PDG Glasses first."
            return
        }
        sendMY(group: 2, cmd: 0x10, payload: Data())
        lastStatusMessage = "Cleared glasses BT pairing! Now open iPhone Settings → Bluetooth → Forget FLOW LITE and pair fresh for speakers/mic."
    }

    /// Enables Glasses Wi-Fi AP (MY group 4 cmd 1, CRPWifiCtrl mode=0 StartAp, default SSID Glass-01),
    /// waits for the verified glasses RunningStatus fileSync=true + 5s AP hostapd boot window,
    /// triggers Apple's native 1-tap NEHotspotConfiguration Join dialog (with automatic retry),
    /// and automatically downloads all 1080p MP4 videos & 8MP photos into iPhone Photos & Gallery!
    func startGlassesWifiVideoSync(ssid: String = defaultWifiSSID, password: String = defaultWifiPass) {
        guard isReady else {
            wifiSyncStatusMessage = "Connect PDG Glasses on Bluetooth first."
            return
        }
        wifiBootTask?.cancel()
        wifiSyncPollTask?.cancel()
        isWifiSyncActive = true
        glassesFileSyncReady = false
        glassesFileBaseURL = ""
        wifiSyncStatusMessage = "Step 1/4: Waking glasses Wi-Fi (\(ssid))..."

        var payload = Data()
        // field 1 (enum varint) = 0 (CRPWifiModeStartAp)
        payload.append(contentsOf: [0x08, 0x00])
        // field 2 (string) = ssid
        if let ssidData = ssid.data(using: .utf8) {
            payload.append(0x12)
            payload.append(Self.encodeVarint(UInt64(ssidData.count)))
            payload.append(ssidData)
        }
        // field 3 (string) = password
        if let passData = password.data(using: .utf8) {
            payload.append(0x1A)
            payload.append(Self.encodeVarint(UInt64(passData.count)))
            payload.append(passData)
        }
        // field 4 (uint32) = 0 (channel)
        payload.append(contentsOf: [0x20, 0x00])

        sendMY(group: 4, cmd: 1, payload: payload)

        wifiBootTask = Task { [weak self] in
            // Poll RunningStatus (group=1, cmd=9) until glasses confirm fileSync=true (up to ~7.5s)
            for _ in 0..<5 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard !Task.isCancelled, let self, self.isWifiSyncActive else { return }
                if self.glassesFileSyncReady { break }
                self.sendMY(group: 1, cmd: 9, payload: Data())
            }
            guard !Task.isCancelled, let self, self.isWifiSyncActive else { return }

            // Exact verified official delay: wait 5s after fileSync=true for Allwinner hostapd to broadcast SSID
            self.wifiSyncStatusMessage = self.glassesFileSyncReady
                ? "Step 2/4: Glasses Wi-Fi ON — finishing AP boot (5s)..."
                : "Step 2/4: Waiting for \(ssid) hotspot to broadcast (5s)..."
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled, self.isWifiSyncActive else { return }

            self.wifiSyncStatusMessage = "Step 3/4: Tap 'Join' on the \(ssid) popup..."
            let joined = await self.joinGlassesHotspotAutomatically(ssid: ssid, password: password)
            if !joined && self.isWifiSyncActive {
                // Retry once 4s later in case hostapd finished broadcasting right after attempt 1
                self.wifiSyncStatusMessage = "Step 3/4: Retrying \(ssid) hotspot join in 4s..."
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard !Task.isCancelled, self.isWifiSyncActive else { return }
                _ = await self.joinGlassesHotspotAutomatically(ssid: ssid, password: password)
            }
            guard !Task.isCancelled, self.isWifiSyncActive else { return }
            self.beginAutoSyncPolling()
        }
    }

    @discardableResult
    private func joinGlassesHotspotAutomatically(ssid: String, password: String) async -> Bool {
        let cfg = NEHotspotConfiguration(ssid: ssid, passphrase: password, isWEP: false)
        cfg.joinOnce = true
        let err: Error? = await withCheckedContinuation { cont in
            NEHotspotConfigurationManager.shared.apply(cfg) { error in
                cont.resume(returning: error)
            }
        }
        if let err {
            let nsErr = err as NSError
            if nsErr.domain == NEHotspotConfigurationErrorDomain && nsErr.code == NEHotspotConfigurationError.alreadyAssociated.rawValue {
                wifiSyncStatusMessage = "Step 4/4: Connected to \(ssid) — downloading videos now..."
                _ = await pullFilesFromGlassesHTTP(silentProbe: false)
                return true
            }
            if nsErr.domain == NEHotspotConfigurationErrorDomain && nsErr.code == NEHotspotConfigurationError.userDenied.rawValue {
                wifiSyncStatusMessage = "Join canceled — join '\(ssid)' (pass \(password)) in Wi-Fi Settings or tap Sync again."
                return true // Don't auto-pop again if user tapped Cancel
            }
            wifiSyncStatusMessage = "Couldn't auto-join '\(ssid)' (\(nsErr.localizedDescription)) — or join '\(ssid)' (pass \(password)) in Wi-Fi Settings."
            return false
        } else {
            wifiSyncStatusMessage = "Step 4/4: Joined \(ssid)! Pulling 1080p videos to iPhone Photos..."
            try? await Task.sleep(nanoseconds: 1_400_000_000)
            _ = await pullFilesFromGlassesHTTP(silentProbe: false)
            return true
        }
    }

    private func leaveGlassesHotspot() {
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: Self.defaultWifiSSID)
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: "PDG-Glasses")
    }

    private func beginAutoSyncPolling() {
        wifiSyncPollTask?.cancel()
        wifiSyncPollTask = Task { [weak self] in
            for _ in 0..<45 {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self, self.isWifiSyncActive else { return }
                let downloaded = await self.pullFilesFromGlassesHTTP(silentProbe: true)
                if downloaded > 0 {
                    return
                }
            }
        }
    }

    /// Downloads recorded 1080p MP4 videos & 8MP photos from glasses HTTP media.config into persistent profile gallery.
    @discardableResult
    func pullFilesFromGlassesHTTP(silentProbe: Bool = false) async -> Int {
        guard !isDownloadingGlassesMedia else { return 0 }
        let candidates = buildGlassesBaseURLCandidates()
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = silentProbe ? 2.5 : 8.0
        cfg.timeoutIntervalForResource = 120
        let http = URLSession(configuration: cfg)

        var activeBase: URL? = nil
        var fileNames: [String] = []

        for base in candidates {
            let configURL = base.appendingPathComponent("media.config")
            do {
                let (data, resp) = try await http.data(from: configURL)
                if (resp as? HTTPURLResponse)?.statusCode == 200,
                   let text = String(data: data, encoding: .utf8) {
                    let parsed = text
                        .components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    activeBase = base
                    fileNames = parsed
                    break
                }
            } catch {
                continue
            }
        }

        guard let base = activeBase else {
            if !silentProbe {
                wifiSyncStatusMessage = "Not on glasses Wi-Fi yet — join '\(Self.defaultWifiSSID)' (pass \(Self.defaultWifiPass)) first."
            }
            return 0
        }

        guard !fileNames.isEmpty else {
            wifiSyncStatusMessage = "Connected to glasses Wi-Fi, no new files in media.config."
            return 0
        }

        isDownloadingGlassesMedia = true
        defer { isDownloadingGlassesMedia = false }

        var savedVideos = 0
        var savedPhotos = 0
        var depositedToPhonePhotos = 0

        for (idx, name) in fileNames.enumerated() {
            let safeName = URL(fileURLWithPath: name).lastPathComponent
            if safeName.isEmpty { continue }
            if LocalMediaStore.shared.hasCaptureNamed(safeName) {
                continue
            }
            wifiSyncStatusMessage = "Downloading \(idx + 1)/\(fileNames.count): \(safeName)..."
            let fileURL = base.appendingPathComponent(safeName)
            do {
                let (tempFile, resp) = try await http.download(from: fileURL)
                if (resp as? HTTPURLResponse)?.statusCode == 200 {
                    if let savedURL = await LocalMediaStore.shared.saveGlassesSyncedFile(from: tempFile, remoteFilename: safeName) {
                        let ext = savedURL.pathExtension.lowercased()
                        let isVid = (ext == "mp4" || ext == "mov" || ext == "m4v")
                        if isVid { savedVideos += 1 } else { savedPhotos += 1 }

                        // Automatically deposit directly into iPhone Photos library too!
                        if let item = LocalMediaStore.shared.items.first(where: { $0.url == savedURL }) {
                            let (ok, _) = await LocalMediaStore.shared.saveToPhotosLibrary(item)
                            if ok { depositedToPhonePhotos += 1 }
                        }
                    } else {
                        try? FileManager.default.removeItem(at: tempFile)
                    }
                } else {
                    try? FileManager.default.removeItem(at: tempFile)
                }
            } catch {
                continue
            }
        }

        let totalSaved = savedVideos + savedPhotos
        wifiBootTask?.cancel()
        wifiBootTask = nil
        wifiSyncPollTask?.cancel()
        wifiSyncPollTask = nil
        isWifiSyncActive = false
        glassesFileSyncReady = false
        leaveGlassesHotspot()
        sendMY(group: 4, cmd: 2, payload: Data()) // Auto-turn off glasses Wi-Fi to save battery

        if totalSaved > 0 {
            var parts: [String] = []
            if savedVideos > 0 { parts.append("\(savedVideos) \(savedVideos == 1 ? "VID" : "VIDs")") }
            if savedPhotos > 0 { parts.append("\(savedPhotos) \(savedPhotos == 1 ? "PIC" : "PICs")") }
            let summary = parts.joined(separator: " & ")
            let phoneNote = depositedToPhonePhotos > 0 ? " to iPhone Photos & Gallery" : " to Gallery"
            let banner = "✓ \(summary) deposited\(phoneNote)"
            lastDepositBanner = banner
            wifiSyncStatusMessage = banner
            lastStatusMessage = banner
        } else {
            wifiSyncStatusMessage = "All glasses files are already saved in your gallery."
            lastStatusMessage = wifiSyncStatusMessage
        }
        return totalSaved
    }

    private func buildGlassesBaseURLCandidates() -> [URL] {
        var list: [String] = []
        let announced = glassesFileBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !announced.isEmpty { list.append(announced) }
        list.append(contentsOf: [
            "http://192.168.43.1/files/",
            "http://192.168.1.1/files/",
            "http://192.168.4.1/files/",
            "http://192.168.43.1:8080/files/",
            "http://192.168.1.1:8080/files/"
        ])
        var seen = Set<String>()
        return list.compactMap { raw in
            let norm = raw.hasSuffix("/") ? raw : raw + "/"
            guard !seen.contains(norm) else { return nil }
            seen.insert(norm)
            return URL(string: norm)
        }
    }

    var isReady: Bool {
        telemetry.connected && activePeripheral != nil && writeCharFE11 != nil
    }

    // MARK: - Wire Framing & Safe Protobuf Helpers

    private func sendMY(group: UInt8, cmd: UInt8, payload: Data) {
        guard let p = activePeripheral, let ch = writeCharFE11 else { return }
        guard let frame = Self.buildMYPacket(group: group, cmd: cmd, payload: payload) else { return }
        // Match verified CRPGlassesManager/CRPGlassesBle write strategy:
        // Use .withResponse whenever supported (only use .withoutResponse if writeWithoutResponse is the sole property),
        // and chunk any frame larger than the peripheral's safe MTU write size (e.g. 30-byte WifiCtrl frames).
        let writeType: CBCharacteristicWriteType = (ch.properties == .writeWithoutResponse) ? .withoutResponse : (ch.properties.contains(.write) ? .withResponse : .withoutResponse)
        let rawMax = p.maximumWriteValueLength(for: writeType)
        let alignedMax = max(20, (min(256, max(20, rawMax)) / 4) * 4)

        if frame.count <= alignedMax {
            p.writeValue(frame, for: ch, type: writeType)
            return
        }

        // Split multi-chunk frames cleanly across MTU boundaries
        var slices: [Data] = []
        var offset = 0
        while offset < frame.count {
            let end = min(offset + alignedMax, frame.count)
            slices.append(frame.subdata(in: offset..<end))
            offset = end
        }
        Task { [weak self] in
            for (idx, chunk) in slices.enumerated() {
                guard let self, let liveP = self.activePeripheral, liveP.identifier == p.identifier, let liveCh = self.writeCharFE11 else { return }
                liveP.writeValue(chunk, for: liveCh, type: writeType)
                if idx + 1 < slices.count {
                    try? await Task.sleep(nanoseconds: 25_000_000)
                }
            }
        }
    }

    static func buildMYPacket(group: UInt8, cmd: UInt8, payload: Data) -> Data? {
        guard payload.count <= Int(UInt16.max) else { return nil }
        var out = Data([0x4D, 0x59]) // "MY"
        let len = UInt16(payload.count)
        out.append(UInt8(len & 0xFF))
        out.append(UInt8((len >> 8) & 0xFF))
        out.append(group)
        out.append(cmd)
        out.append(payload)
        return out
    }

    static func encodeVarint(_ value: UInt64) -> Data {
        var n = value
        var out = Data()
        while true {
            let b = UInt8(n & 0x7F)
            n >>= 7
            if n != 0 {
                out.append(b | 0x80)
            } else {
                out.append(b)
                break
            }
        }
        return out
    }

    private static func decodeVarint(_ data: Data, pos: inout Int) -> UInt64 {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while pos < data.count {
            let b = data[pos]
            pos += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return result
            }
            shift += 7
            if shift > 63 { break }
        }
        return result
    }

    private static func parseVarintsMap(_ payload: Data) -> [Int: Int] {
        var res: [Int: Int] = [:]
        var pos = 0
        while pos < payload.count {
            let tag = decodeVarint(payload, pos: &pos)
            let fieldNum = Int(clamping: tag >> 3)
            let wireType = Int(tag & 0x07)
            switch wireType {
            case 0:
                res[fieldNum] = Int(clamping: decodeVarint(payload, pos: &pos))
            case 2:
                let rawLen = decodeVarint(payload, pos: &pos)
                let remaining = payload.count - pos
                let safeLen = Int(min(rawLen, UInt64(max(0, remaining))))
                pos += safeLen
            case 5:
                pos += min(4, payload.count - pos)
            case 1:
                pos += min(8, payload.count - pos)
            default:
                return res
            }
        }
        return res
    }

    private static func parsePhotoChunkProto(_ payload: Data) -> (seq: Int?, chunk: Data) {
        var seq: Int? = nil
        var chunk = Data()
        var pos = 0
        while pos < payload.count {
            let tag = decodeVarint(payload, pos: &pos)
            let fieldNum = Int(clamping: tag >> 3)
            let wireType = Int(tag & 0x07)
            switch wireType {
            case 0:
                let val = Int(clamping: decodeVarint(payload, pos: &pos))
                if fieldNum == 1 { seq = val }
            case 2:
                let rawLen = decodeVarint(payload, pos: &pos)
                let remaining = payload.count - pos
                let safeLen = Int(min(rawLen, UInt64(max(0, remaining))))
                let end = pos + safeLen
                let slice = payload.subdata(in: pos..<end)
                pos = end
                if fieldNum == 2 { chunk = slice }
            case 5:
                pos += min(4, payload.count - pos)
            case 1:
                pos += min(8, payload.count - pos)
            default:
                return (seq, chunk)
            }
        }
        return (seq, chunk)
    }

    private func drainMYFrames() {
        if rxBuffer.count > Self.maxRxBufferBytes {
            rxBuffer.removeFirst(rxBuffer.count - Self.maxMYPayload)
        }
        let magic = Data([0x4D, 0x59])
        while true {
            guard let range = rxBuffer.range(of: magic) else {
                // Preserve trailing 'M' across split BLE MTU boundaries
                if rxBuffer.last == 0x4D {
                    rxBuffer = Data([0x4D])
                } else {
                    rxBuffer.removeAll(keepingCapacity: true)
                }
                return
            }
            if range.lowerBound > 0 {
                rxBuffer.removeSubrange(0..<range.lowerBound)
            }
            if rxBuffer.count < 6 { return }
            let plen = Int(rxBuffer[2]) | (Int(rxBuffer[3]) << 8)
            if plen > Self.maxMYPayload {
                rxBuffer.removeSubrange(0..<2)
                continue
            }
            let totalLen = 6 + plen
            if rxBuffer.count < totalLen { return }

            let group = rxBuffer[4]
            let cmd = rxBuffer[5]
            let payload = rxBuffer.subdata(in: 6..<totalLen)
            rxBuffer.removeSubrange(0..<totalLen)
            handleMYFrame(group: group, cmd: cmd, payload: payload)
        }
    }

    private func handleMYFrame(group: UInt8, cmd: UInt8, payload: Data) {
        if group == 1 && cmd == 1 {
            let fields = Self.parseVarintsMap(payload)
            if let b = fields[2] { telemetry.battery = b }
            if let mv = fields[3] { telemetry.voltageMV = mv }
            if let chg = fields[7] { telemetry.charging = chg != 0 }
            lastStatusMessage = "Flow Lite connected (\(telemetry.battery ?? 0)% battery)."
        } else if group == 1 && cmd == 4 {
            let fields = Self.parseVarintsMap(payload)
            telemetry.files = GlassesFilesCount(
                total: fields[1] ?? 0,
                pictures: fields[2] ?? 0,
                videos: fields[3] ?? 0,
                audio: fields[4] ?? 0
            )
        } else if group == 1 && cmd == 9 {
            // RunningStatus (group=1, cmd=9): field 4 = videoRecording, field 5 = fileSync
            let fields = Self.parseVarintsMap(payload)
            if let vid = fields[4] {
                if vid == 0 && isRecordingVideo {
                    isRecordingVideo = false
                    recTimer?.invalidate()
                    recTimer = nil
                }
            }
            let fs = (fields[5] ?? 0) != 0
            glassesFileSyncReady = fs
            if fs && isWifiSyncActive && glassesFileBaseURL.isEmpty {
                wifiSyncStatusMessage = "Step 2/4: Glasses confirmed Wi-Fi ON — joining \(Self.defaultWifiSSID)..."
            }
        } else if group == 3 && cmd == 2 {
            guard isSnappingPhoto else { return }
            let parsed = Self.parsePhotoChunkProto(payload)
            if !parsed.chunk.isEmpty {
                if let seq = parsed.seq {
                    photoChunks[seq] = parsed.chunk
                }
                orderedPhotoChunks.append(parsed.chunk)
            }
        } else if group == 3 && cmd == 3 {
            guard isSnappingPhoto else { return }
            finalizePhotoCapture(timedOut: false)
        } else if group == 4 {
            // Capture glasses HTTP fileBaseUrl announced over BLE (e.g. http://192.168.x.x/files/)
            if let extracted = Self.extractHTTPURL(from: payload) {
                glassesFileBaseURL = extracted
                wifiSyncStatusMessage = "Step 4/4: Glasses Wi-Fi linked (\(extracted)) — downloading videos now..."
                Task { [weak self] in
                    guard let self else { return }
                    _ = await self.pullFilesFromGlassesHTTP(silentProbe: false)
                }
            }
        }
    }

    private static func extractHTTPURL(from payload: Data) -> String? {
        guard let raw = String(data: payload, encoding: .utf8) ?? String(data: payload, encoding: .ascii),
              let range = raw.range(of: "http://") else { return nil }
        let suffix = raw[range.lowerBound...]
        let allowed = CharacterSet.urlQueryAllowed.union(CharacterSet(charactersIn: ":/._-"))
        let cleaned = suffix.prefix { scalar in
            scalar.unicodeScalars.allSatisfy { allowed.contains($0) && $0.value >= 33 && $0.value < 127 }
        }
        let str = String(cleaned)
        return str.count >= 12 ? str : nil
    }

    private func finalizePhotoCapture(timedOut: Bool) {
        guard isSnappingPhoto || photoCaptureContinuation != nil else { return }
        photoTimeoutTask?.cancel()
        photoTimeoutTask = nil
        isSnappingPhoto = false

        var jpeg = Data()
        if !photoChunks.isEmpty {
            for k in photoChunks.keys.sorted() {
                if let c = photoChunks[k] { jpeg.append(c) }
            }
        } else {
            for c in orderedPhotoChunks { jpeg.append(c) }
        }
        photoChunks.removeAll()
        orderedPhotoChunks.removeAll()

        let soi = Data([0xFF, 0xD8])
        let eoi = Data([0xFF, 0xD9])
        if let startRange = jpeg.range(of: soi) {
            jpeg = jpeg.subdata(in: startRange.lowerBound..<jpeg.count)
        }
        if let endRange = jpeg.range(of: eoi, options: .backwards) {
            jpeg = jpeg.subdata(in: 0..<endRange.upperBound)
        }

        var savedURL: URL? = nil
        if jpeg.count >= 200 && jpeg.starts(with: soi) && jpeg.suffix(2) == eoi {
            savedURL = LocalMediaStore.shared.savePhotoData(jpeg, prefix: "flow_lite_lens")
            lastCapturedPhotoURL = savedURL
            lastStatusMessage = "Live lens photo captured (\(jpeg.count / 1024) KB)!"
            if let url = savedURL {
                onPhotoCaptured?(url)
            }
        } else {
            lastStatusMessage = timedOut ? "Lens photo timed out — retry closer to glasses." : "Incomplete JPEG received (\(jpeg.count)B)."
        }

        let cont = photoCaptureContinuation
        photoCaptureContinuation = nil
        cont?.resume(returning: savedURL)
    }

    private func registerDiscovered(
        peripheral: CBPeripheral,
        advertisedName: String?,
        hasGlassesService: Bool,
        rssi: Int
    ) {
        let rawName = (advertisedName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
            ? advertisedName!
            : (peripheral.name ?? "")
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty || hasGlassesService else { return }
        let displayName = name.isEmpty ? "PDG Glasses" : name

        // CoreBluetooth reports +127 when RSSI is unavailable; clamp so it doesn't sort above real signals
        let clampedRSSI = (rssi == 127 || rssi > 0) ? -100 : rssi

        peripheralsByID[peripheral.identifier] = peripheral
        let low = displayName.lowercased()
        let likely = hasGlassesService
            || low.contains("pdg")
            || low.contains("flow")
            || low.contains("vision")
            || low.contains("glass")
            || low.contains("echo")
            || low.contains("cyan")
            || low.contains("moyoung")

        let item = DiscoveredGlasses(id: peripheral.identifier, name: displayName, rssi: clampedRSSI, isLikelyGlasses: likely)
        if let idx = discoveredDevices.firstIndex(where: { $0.id == item.id }) {
            discoveredDevices[idx] = item
        } else {
            discoveredDevices.append(item)
        }
        discoveredDevices.sort { lhs, rhs in
            if lhs.isLikelyGlasses != rhs.isLikelyGlasses { return lhs.isLikelyGlasses }
            return lhs.rssi > rhs.rssi
        }
    }

    private func cleanupConnectionState() {
        wifiBootTask?.cancel()
        wifiBootTask = nil
        isConnecting = false
        telemetry.connected = false
        glassesFileSyncReady = false
        writeCharFE11 = nil
        notifyCharFE10 = nil
        batteryChar = nil
        didInitialTelemetrySync = false
        rxBuffer.removeAll()
        isRecordingVideo = false
        recTimer?.invalidate()
        recTimer = nil
        if isSnappingPhoto || photoCaptureContinuation != nil {
            finalizePhotoCapture(timedOut: true)
        } else {
            photoChunks.removeAll()
            orderedPhotoChunks.removeAll()
        }
    }
}

extension FlowLiteBLEManager: CBCentralManagerDelegate {
    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        Task { @MainActor in
            switch central.state {
            case .poweredOn:
                bluetoothStateText = "Bluetooth Ready"
                connectSavedOrScan()
            case .poweredOff:
                bluetoothStateText = "Bluetooth OFF"
                cleanupConnectionState()
            case .unauthorized:
                bluetoothStateText = "Bluetooth Permission Needed"
            default:
                bluetoothStateText = "Bluetooth Unavailable"
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager,
        didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any],
        rssi RSSI: NSNumber
    ) {
        // Extract non-Sendable dictionary values synchronously before hopping to MainActor
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let advServices = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let hasMainService = advServices.contains(Self.serviceMainUUID)
        let rssiVal = RSSI.intValue
        Task { @MainActor in
            registerDiscovered(
                peripheral: peripheral,
                advertisedName: advName,
                hasGlassesService: hasMainService,
                rssi: rssiVal
            )
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            isConnecting = false
            telemetry.connected = true
            let rawName = (peripheral.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            telemetry.deviceName = rawName.isEmpty ? "PDG Glasses" : "PDG (\(rawName))"
            telemetry.peripheralID = peripheral.identifier.uuidString
            lastStatusMessage = "Connected to \(telemetry.deviceName) — discovering lens services..."
            peripheral.discoverServices([Self.serviceMainUUID, Self.serviceBatteryUUID])
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            cleanupConnectionState()
            lastStatusMessage = "Connect failed: \(error?.localizedDescription ?? "Unknown error")"
        }
    }

    nonisolated func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            cleanupConnectionState()
            if !userRequestedDisconnect && central.state == .poweredOn {
                // Keep a pending CoreBluetooth connect open (no timeout on iOS) so the glasses snap back
                // automatically the instant they wake up or come back into range!
                lastStatusMessage = "Flow Lite asleep / out of range — auto-reconnecting..."
                isConnecting = true
                central.connect(peripheral, options: nil)
            } else {
                lastStatusMessage = "Flow Lite disconnected."
            }
        }
    }
}

extension FlowLiteBLEManager: CBPeripheralDelegate {
    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            guard error == nil, let services = peripheral.services else { return }
            for svc in services {
                if svc.uuid == Self.serviceMainUUID {
                    peripheral.discoverCharacteristics([Self.charNotifyFE10, Self.charWriteFE11], for: svc)
                } else if svc.uuid == Self.serviceBatteryUUID {
                    peripheral.discoverCharacteristics([Self.charBatteryLevel], for: svc)
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            guard error == nil, let chars = service.characteristics else { return }
            for ch in chars {
                if ch.uuid == Self.charNotifyFE10 {
                    notifyCharFE10 = ch
                    peripheral.setNotifyValue(true, for: ch)
                } else if ch.uuid == Self.charWriteFE11 {
                    writeCharFE11 = ch
                } else if ch.uuid == Self.charBatteryLevel {
                    batteryChar = ch
                    peripheral.readValue(for: ch)
                    peripheral.setNotifyValue(true, for: ch)
                }
            }
            if notifyCharFE10?.isNotifying == true && writeCharFE11 != nil && !didInitialTelemetrySync {
                didInitialTelemetrySync = true
                lastStatusMessage = "Flow Lite lens & controls ready!"
                refreshTelemetry()
                syncClockAndEnglishPrompts()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        Task { @MainActor in
            guard peripheral.identifier == activePeripheral?.identifier else { return }
            guard error == nil, characteristic.uuid == Self.charNotifyFE10, characteristic.isNotifying else { return }
            if writeCharFE11 != nil && !didInitialTelemetrySync {
                didInitialTelemetrySync = true
                lastStatusMessage = "Flow Lite lens & controls ready!"
                refreshTelemetry()
                syncClockAndEnglishPrompts()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value else { return }
        let charUUID = characteristic.uuid
        let periphID = peripheral.identifier
        Task { @MainActor in
            guard periphID == activePeripheral?.identifier else { return }
            if charUUID == Self.charBatteryLevel, let first = data.first {
                telemetry.battery = Int(first)
            } else if charUUID == Self.charNotifyFE10 {
                rxBuffer.append(data)
                drainMYFrames()
            }
        }
    }
}
