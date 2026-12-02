import Foundation

enum UserProfile: String, CaseIterable, Identifiable {
    case primary = "primary"
    case member2 = "member2"
    case member3 = "member3"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .primary: return "Primary"
        case .member2: return "Profile 2"
        case .member3: return "Profile 3"
        }
    }

    var roleSubtitle: String {
        switch self {
        case .primary: return "Primary Workspace · Local AI Bridge"
        case .member2: return "Isolated Sandbox · Own Bridge Link"
        case .member3: return "Isolated Sandbox · Own Bridge Link"
        }
    }

    var systemIcon: String {
        switch self {
        case .primary: return "person.crop.circle.badge.checkmark"
        case .member2: return "sparkles"
        case .member3: return "bolt.circle.fill"
        }
    }
}

enum StudioTab: Int, CaseIterable {
    case ai = 0
    case capture = 1
    case export = 2
    case bluetooth = 3
}

enum AITier: String, CaseIterable {
    case agent = "pro"
    case quick = "flash"

    var label: String {
        switch self {
        case .agent: return "🚀 Full Mac Agent ($0)"
        case .quick: return "⚡ Fast Tools ($0)"
        }
    }
}

struct DiscoveredGlasses: Identifiable, Equatable {
    let id: UUID
    let name: String
    let rssi: Int
    let isLikelyGlasses: Bool
}

struct GlassesFilesCount: Equatable {
    var total: Int = 0
    var pictures: Int = 0
    var videos: Int = 0
    var audio: Int = 0
}

struct GlassesTelemetry: Equatable {
    var connected: Bool = false
    var deviceName: String = "Flow Lite"
    var peripheralID: String = ""
    var battery: Int? = nil
    var voltageMV: Int? = nil
    var charging: Bool = false
    var files: GlassesFilesCount = GlassesFilesCount()
}

struct LocalCaptureItem: Identifiable, Equatable {
    let id: String
    let url: URL
    let filename: String
    let kind: String // "photo" or "video"
    let byteCount: Int64
    let createdAt: Date

    var sizeLabel: String {
        if byteCount >= 1_048_576 {
            return String(format: "%.1f MB", Double(byteCount) / 1_048_576.0)
        }
        return "\(max(1, byteCount / 1024)) KB"
    }
}

struct ChatTurn: Identifiable, Equatable {
    let id = UUID()
    let isUser: Bool
    let text: String
    let mediaBadge: String?
    let timestamp: Date = Date()
}

struct BridgeLoginResponse: Decodable {
    let ok: Bool?
    let profile: String?
    let error: String?
}

struct BridgeUploadResponse: Decodable {
    let ok: Bool?
    let path: String?
    let filename: String?
    let kind: String?
    let error: String?
}

struct BridgeAskResponse: Decodable {
    let status: String?
    let conversation_id: String?
    let reply: String?
    let error: String?
}

struct BridgePollResponse: Decodable {
    let done: Bool?
    let run_state: String?
    let reply: String?
    let audio_b64: String?
    let error: String?
}

struct BridgeMacExportResponse: Decodable {
    let ok: Bool?
    let dest: String?
    let count: Int?
    let error: String?
}

struct WorkspaceFolder: Identifiable, Decodable, Equatable {
    let id: String
    let name: String
    let path: String
    let short_path: String
    let chat_count: Int
}

struct BridgeProjectsResponse: Decodable {
    let ok: Bool?
    let active_project_id: String?
    let active_project_name: String?
    let projects: [WorkspaceFolder]?
    let error: String?
}

struct BridgeSelectProjectResponse: Decodable {
    let ok: Bool?
    let active_project_id: String?
    let active_project_name: String?
    let error: String?
}
