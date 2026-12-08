import Foundation
import Observation

struct DownloadedFile: Identifiable, Hashable {
    let url: URL
    let size: Int64
    let date: Date

    var id: String { url.path }
    var ext: String { url.pathExtension.lowercased() }

    private static let videoTypes: Set<String> = ["mp4", "m4v", "mov", "webm", "mkv"]
    private static let audioTypes: Set<String> = ["m4a", "mp3", "aac", "opus", "ogg", "wav", "flac"]

    var symbol: String {
        switch ext {
        case _ where Self.videoTypes.contains(ext): "film"
        case _ where Self.audioTypes.contains(ext): "music.note"
        case "jpg", "jpeg", "png", "gif", "webp", "heic": "photo"
        case "zip", "rar", "7z", "tar", "gz", "tgz", "xz", "bz2": "doc.zipper"
        case "pdf": "doc.richtext"
        case "ipa", "dmg", "pkg", "iso", "apk": "shippingbox"
        default: "doc"
        }
    }

    var displayName: String {
        let base = url.deletingPathExtension().lastPathComponent
        guard Self.videoTypes.contains(ext) || Self.audioTypes.contains(ext) else { return base }
        return base.replacingOccurrences(of: #"\s*\[[^\]]+\]$"#, with: "", options: .regularExpression)
    }
}



@Observable @MainActor
final class Library {
    var files: [DownloadedFile] = []
    var unseen = 0                 
    var deleteError: String?
    var inFlight: Set<String> = []

    private static let hiddenSuffixes = [".part", ".part.json", ".part.json.tmp", ".ytdl", ".temp", ".tmp", ".aria2"]

    func refresh() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: Py.downloadsDir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []

        files = urls.compactMap { url -> DownloadedFile? in
            let name = url.lastPathComponent
            guard !Self.hiddenSuffixes.contains(where: { name.lowercased().hasSuffix($0) }) else { return nil }
            guard !inFlight.contains(name) else { return nil }
            if name.range(of: #"\]\.f[0-9A-Za-z_-]+\.[A-Za-z0-9]+$"#, options: .regularExpression) != nil {
                return nil
            }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile ?? true else { return nil }
            return DownloadedFile(url: url,
                                  size: Int64(values?.fileSize ?? 0),
                                  date: values?.contentModificationDate ?? .distantPast)
        }
        .sorted { $0.date > $1.date }
    }

    
    func delete(_ targets: [DownloadedFile]) {
        var failed = 0
        for file in targets {
            do {
                try FileManager.default.removeItem(at: file.url)
            } catch {
                if FileManager.default.fileExists(atPath: file.url.path) { failed += 1 }
            }
        }
        refresh()
        if failed > 0 {
            deleteError = failed == 1 ? "1 file couldn't be deleted." : "\(failed) files couldn't be deleted."
        }
    }
}
