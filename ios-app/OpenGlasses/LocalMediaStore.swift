import AVFoundation
import Foundation
import ImageIO
import Photos
import UIKit

/// Manages 100% local on-iPhone photos & videos isolated strictly per UserProfile (Primary, Profile 2, Profile 3).
@MainActor
final class LocalMediaStore: ObservableObject {
    static let shared = LocalMediaStore()

    @Published var items: [LocalCaptureItem] = []
    @Published var lastExportMessage: String = ""
    @Published private(set) var activeProfile: UserProfile = .primary

    private(set) var capturesDirectory: URL
    private let profilesRootDirectory: URL
    private let thumbnailCache = NSCache<NSString, UIImage>()

    private init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        profilesRootDirectory = docs.appendingPathComponent("PDGProfiles", isDirectory: true)
        let primaryDir = profilesRootDirectory
            .appendingPathComponent(UserProfile.primary.rawValue, isDirectory: true)
            .appendingPathComponent("Captures", isDirectory: true)
        capturesDirectory = primaryDir
        try? FileManager.default.createDirectory(at: primaryDir, withIntermediateDirectories: true)

        // One-time non-destructive migration of legacy captures into primary profile folder
        let legacyDir = docs.appendingPathComponent("FlowLiteCaptures", isDirectory: true)
        if let legacyFiles = try? FileManager.default.contentsOfDirectory(at: legacyDir, includingPropertiesForKeys: nil) {
            for src in legacyFiles {
                let dst = primaryDir.appendingPathComponent(src.lastPathComponent)
                if !FileManager.default.fileExists(atPath: dst.path) {
                    try? FileManager.default.moveItem(at: src, to: dst)
                }
            }
        }

        // Exclude private glasses captures from iCloud backup
        var resourceValues = URLResourceValues()
        resourceValues.isExcludedFromBackup = true
        var rootCopy = profilesRootDirectory
        try? rootCopy.setResourceValues(resourceValues)

        thumbnailCache.countLimit = 80
        cleanupTemporaryExportFiles()
        reload()
    }

    func setActiveProfile(_ profile: UserProfile) {
        activeProfile = profile
        let dir = profilesRootDirectory
            .appendingPathComponent(profile.rawValue, isDirectory: true)
            .appendingPathComponent("Captures", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        capturesDirectory = dir
        thumbnailCache.removeAllObjects()
        reload()
    }

    func hasCaptureNamed(_ filename: String) -> Bool {
        let safeName = URL(fileURLWithPath: filename).lastPathComponent
        return FileManager.default.fileExists(atPath: capturesDirectory.appendingPathComponent(safeName).path)
    }

    /// Saves a downloaded glasses file (1080p MP4 video or 8MP JPG photo) preserving its glasses filename to prevent duplicate syncs.
    func saveGlassesSyncedFile(from tempURL: URL, remoteFilename: String) async -> URL? {
        let cleanBase = URL(fileURLWithPath: remoteFilename).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        let ext = Self.sanitizeExt(URL(fileURLWithPath: cleanBase).pathExtension, fallback: "mp4")
        let stem = URL(fileURLWithPath: cleanBase).deletingPathExtension().lastPathComponent
        let safeStem = Self.sanitizePrefix(stem.isEmpty ? "glasses_media" : stem)
        let dest = capturesDirectory.appendingPathComponent("\(safeStem).\(ext)")

        let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.moveItem(at: tempURL, to: dest)
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: dest.path
                )
                return .success(dest)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let saved):
            reload()
            return saved
        case .failure:
            return nil
        }
    }

    func reload() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: capturesDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            items = []
            return
        }

        let allowedPhoto = Set(["jpg", "jpeg", "png", "webp", "heic"])
        let allowedVideo = Set(["mp4", "mov", "m4v"])

        var loaded: [LocalCaptureItem] = []
        for url in urls {
            let ext = url.pathExtension.lowercased()
            let kind: String
            if allowedPhoto.contains(ext) {
                kind = "photo"
            } else if allowedVideo.contains(ext) {
                kind = "video"
            } else {
                continue
            }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .creationDateKey, .contentModificationDateKey])
            let bytes = Int64(vals?.fileSize ?? 0)
            let created = vals?.contentModificationDate ?? vals?.creationDate ?? Date()
            loaded.append(
                LocalCaptureItem(
                    id: url.lastPathComponent,
                    url: url,
                    filename: url.lastPathComponent,
                    kind: kind,
                    byteCount: bytes,
                    createdAt: created
                )
            )
        }
        loaded.sort { $0.createdAt > $1.createdAt }
        items = loaded
    }

    @discardableResult
    func savePhotoData(_ data: Data, prefix: String = "flow_lite_lens", ext: String = "jpg") -> URL? {
        let safePrefix = Self.sanitizePrefix(prefix)
        let safeExt = Self.sanitizeExt(ext, fallback: "jpg")
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let filename = "\(safePrefix)_\(stamp)_\(suffix).\(safeExt)"
        let dest = capturesDirectory.appendingPathComponent(filename)
        do {
            try data.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            reload()
            return dest
        } catch {
            lastExportMessage = "Save failed: \(error.localizedDescription)"
            return nil
        }
    }

    func importMediaFileAsync(from sourceURL: URL, isVideo: Bool, moveSource: Bool = true) async -> URL? {
        let ext = Self.sanitizeExt(sourceURL.pathExtension, fallback: isVideo ? "mp4" : "jpg")
        let prefix = isVideo ? "glasses_video" : "glasses_photo"
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(6).lowercased()
        let dest = capturesDirectory.appendingPathComponent("\(prefix)_\(stamp)_\(suffix).\(ext)")

        let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            do {
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                if moveSource {
                    try fm.moveItem(at: sourceURL, to: dest)
                } else {
                    try fm.copyItem(at: sourceURL, to: dest)
                }
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: dest.path
                )
                return .success(dest)
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let saved):
            reload()
            return saved
        case .failure(let error):
            lastExportMessage = "Import failed: \(error.localizedDescription)"
            return nil
        }
    }

    func delete(_ item: LocalCaptureItem) {
        let resolvedParent = capturesDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let candidate = item.url.resolvingSymlinksInPath().standardizedFileURL.path
        guard candidate.hasPrefix(resolvedParent + "/") else { return }
        try? FileManager.default.removeItem(at: item.url)
        thumbnailCache.removeObject(forKey: item.id as NSString)
        reload()
    }

    func loadThumbnail(for item: LocalCaptureItem, maxPixelSize: CGFloat = 360) async -> UIImage? {
        let key = item.id as NSString
        if let cached = thumbnailCache.object(forKey: key) {
            return cached
        }
        let url = item.url
        let isVideo = item.kind == "video"
        let img: UIImage? = await Task.detached(priority: .userInitiated) {
            if isVideo {
                let asset = AVURLAsset(url: url)
                let gen = AVAssetImageGenerator(asset: asset)
                gen.appliesPreferredTrackTransform = true
                gen.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
                if let cg = try? gen.copyCGImage(at: .zero, actualTime: nil) {
                    return UIImage(cgImage: cg)
                }
                return nil
            } else {
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                let opts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
                return UIImage(cgImage: cg)
            }
        }.value
        if let img {
            thumbnailCache.setObject(img, forKey: key)
        }
        return img
    }

    func saveToPhotosLibrary(_ item: LocalCaptureItem) async -> (Bool, String) {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return (false, "Allow Photos access in iOS Settings to save captures.")
        }

        return await withCheckedContinuation { cont in
            PHPhotoLibrary.shared().performChanges {
                if item.kind == "video" {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: item.url)
                } else {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: item.url)
                }
            } completionHandler: { ok, error in
                if ok {
                    cont.resume(returning: (true, "Saved \(item.filename) to iPhone Photos!"))
                } else {
                    cont.resume(returning: (false, "Photos save failed: \(error?.localizedDescription ?? "Unknown error")"))
                }
            }
        }
    }

    func saveAllToPhotosLibrary(kindFilter: String? = nil) async -> String {
        let filtered = kindFilter == nil ? items : items.filter { $0.kind == kindFilter }
        let label = kindFilter == "photo" ? "photos" : (kindFilter == "video" ? "videos" : "items")
        guard !filtered.isEmpty else { return "No \(label) in your gallery yet." }
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            return "Allow Photos access in iOS Settings first."
        }
        var saved = 0
        for item in filtered {
            let (ok, _) = await saveToPhotosLibrary(item)
            if ok { saved += 1 }
        }
        let msg = "Saved \(saved) \(label) to your iPhone Photos app!"
        lastExportMessage = msg
        return msg
    }

    /// Creates a local ZIP archive off the main thread using Apple's native NSFileCoordinator (.forUploading).
    func createLocalZipArchive(transcriptMarkdown: String) async -> URL? {
        let snapshot = items
        let count = snapshot.count
        let result: Result<URL, Error> = await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let stagingDir = fm.temporaryDirectory.appendingPathComponent(
                "FlowLite_iPhone_Export_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(4))",
                isDirectory: true
            )
            defer { try? fm.removeItem(at: stagingDir) }
            do {
                try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
                for item in snapshot {
                    let dst = stagingDir.appendingPathComponent(item.filename)
                    try? fm.copyItem(at: item.url, to: dst)
                }
                let mdURL = stagingDir.appendingPathComponent("PDG_AI_Transcript.md")
                try transcriptMarkdown.write(to: mdURL, atomically: true, encoding: .utf8)

                var coordinatorError: NSError?
                var finalZipURL: URL?
                var copyErr: Error?
                let coordinator = NSFileCoordinator()
                coordinator.coordinate(readingItemAt: stagingDir, options: [.forUploading], error: &coordinatorError) { zippedTempURL in
                    let persistentZip = fm.temporaryDirectory.appendingPathComponent("PDG_Export.zip")
                    try? fm.removeItem(at: persistentZip)
                    do {
                        try fm.copyItem(at: zippedTempURL, to: persistentZip)
                        finalZipURL = persistentZip
                    } catch {
                        copyErr = error
                    }
                }
                if let finalZipURL {
                    return .success(finalZipURL)
                }
                throw copyErr ?? coordinatorError ?? NSError(domain: "PDG", code: -1, userInfo: [NSLocalizedDescriptionKey: "ZIP archive failed"])
            } catch {
                return .failure(error)
            }
        }.value

        switch result {
        case .success(let zipURL):
            lastExportMessage = "ZIP ready (\(count) captures + transcript)."
            return zipURL
        case .failure(let error):
            lastExportMessage = "ZIP failed: \(error.localizedDescription)"
            return nil
        }
    }

    func writeTranscriptTempFile(_ markdown: String) -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("PDG_AI_Transcript.md")
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            return nil
        }
    }

    func cleanupTemporaryExportFiles() {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        let targets = [
            "PDG_Export.zip",
            "PDG_Mac_Studio_Export.zip",
            "PDG_AI_Transcript.md"
        ]
        for name in targets {
            try? fm.removeItem(at: tmp.appendingPathComponent(name))
        }
        if let contents = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for url in contents where url.lastPathComponent.hasPrefix("picked_") || url.lastPathComponent.hasPrefix("FlowLite_iPhone_Export_") {
                try? fm.removeItem(at: url)
            }
        }
    }

    private static func sanitizePrefix(_ prefix: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_-"))
        let cleaned = prefix.unicodeScalars.filter { allowed.contains($0) }.map(String.init).joined()
        return cleaned.isEmpty ? "flow_lite" : String(cleaned.prefix(32))
    }

    private static func sanitizeExt(_ ext: String, fallback: String) -> String {
        let clean = ext.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        let allowed = Set(["jpg", "jpeg", "png", "webp", "heic", "mp4", "mov", "m4v"])
        return allowed.contains(clean) ? clean : fallback
    }
}
