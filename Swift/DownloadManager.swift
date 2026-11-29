import SwiftUI
import Observation

enum DownloadMode: String, CaseIterable, Identifiable {
    case video, audio
    var id: String { rawValue }
    var title: String { self == .video ? "Video" : "Audio" }
}

enum VideoQuality: Int, CaseIterable, Identifiable {
    case best = 0, p1080 = 1080, p720 = 720, p480 = 480, p360 = 360
    var id: Int { rawValue }
    var title: String { self == .best ? "Best available" : "\(rawValue)p" }
}

enum AudioFormat: String, CaseIterable, Identifiable {
    case m4a, original
    var id: String { rawValue }
    var title: String { self == .m4a ? "M4A (AAC)" : "Best quality (Opus/WebM)" }
}

/// Which engine runs a download.
enum DownloadKind { case ytdlp, aria2 }

/// Everything needed to start (or retry) a download.
struct DownloadRequest {
    var url: String
    var mode: DownloadMode
    var formatID: String?
    var formatHeight: Int?
    var title: String?
    var quality: VideoQuality = .best
    var audio: AudioFormat = .m4a
    var noPlaylist = false
    var kind: DownloadKind = .ytdlp
    var connections = 8
}

struct DownloadItem: Identifiable {
    enum State { case starting, downloading, merging, finished, failed, cancelled }
    let id = UUID().uuidString
    var url: String
    var title: String
    var state: State = .starting
    var progress: Double = 0
    var downloadedBytes: Int64 = 0
    var totalBytes: Int64?          // nil = size unknown (shows an indeterminate bar)
    var speed: Double?
    var eta: Int?
    var part: String?               // "video" / "audio" while downloading a merged pair
    var itemIndex: Int?             // playlist position
    var itemCount: Int?
    var files: [String] = []
    var message: String?
    var request: DownloadRequest?
    var kind: DownloadKind = .ytdlp
    var connections: Int?           // aria2c-style downloads: connections in use right now

    var isActive: Bool { state == .starting || state == .downloading || state == .merging }
}

struct FormatInfo: Identifiable, Decodable, Hashable {
    let id: String
    let ext: String?
    let resolution: String?
    let height: Int?
    let fps: Double?
    let vcodec: String?
    let acodec: String?
    let filesize: Int?
    let tbr: Double?
    let abr: Double?
    let note: String?
    let proto: String?

    enum CodingKeys: String, CodingKey {
        case id, ext, resolution, height, fps, vcodec, acodec, filesize, tbr, abr, note
        case proto = "protocol"
    }

    var hasVideo: Bool { vcodec != nil && vcodec != "none" }
    var hasAudio: Bool { acodec != nil && acodec != "none" }
    /// Plain https download (not an HLS/DASH manifest)
    var isHTTP: Bool { proto == nil || proto == "https" || proto == "http" }
    var isAAC: Bool { hasAudio && !hasVideo && ext == "m4a" && isHTTP }
    /// H.264 video-only mp4: can be merged with AAC audio on the device (no ffmpeg).
    var isMuxableVideo: Bool {
        hasVideo && !hasAudio && ext == "mp4" && isHTTP && (vcodec?.hasPrefix("avc1") ?? false)
    }
}

struct MediaInfo: Decodable {
    let title: String
    let uploader: String?
    let thumbnail: String?
    let duration: Double?
    let isPlaylist: Bool
    let count: Int?
    let formats: [FormatInfo]
    let warnings: [String]?

    enum CodingKeys: String, CodingKey {
        case title, uploader, thumbnail, duration, count, formats, warnings
        case isPlaylist = "is_playlist"
    }
}

@Observable @MainActor
final class DownloadManager {
    var items: [DownloadItem] = []
    let library = Library()
    var version = "loading…"
    var bootError: String?
    var updateStatus = ""
    var isUpdating = false
    private var polling = false

    // MARK: boot / info

    func boot() async {
        library.refresh()
        do {
            let data = try await Py.call("version")
            let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            version = obj?["version"] as? String ?? "?"
        } catch {
            bootError = error.localizedDescription
            version = "unavailable"
        }
    }

    func fetchInfo(url: String) async throws -> MediaInfo {
        let data = try await Py.call("extract_info", ["url": url])
        return try JSONDecoder().decode(MediaInfo.self, from: data)
    }

    // MARK: downloads

    func start(url: String, mode: DownloadMode, formatID: String? = nil, formatHeight: Int? = nil,
               title: String? = nil, quality: VideoQuality = .best, audio: AudioFormat = .m4a,
               noPlaylist: Bool = false) {
        launch(DownloadRequest(url: url, mode: mode, formatID: formatID, formatHeight: formatHeight,
                               title: title, quality: quality, audio: audio, noPlaylist: noPlaylist))
    }

    /// Runs the same request again after a failure or cancel.
    func retry(_ id: String) {
        guard let request = items.first(where: { $0.id == id })?.request else { return }
        items.removeAll { $0.id == id }
        launch(request)
    }

    /// A plain file link, downloaded over several connections at once (aria2c style).
    func startFast(url: String, connections: Int) {
        launch(DownloadRequest(url: url, mode: .video, kind: .aria2, connections: connections))
    }

    private func launch(_ request: DownloadRequest) {
        let fallbackTitle = URL(string: request.url)?.lastPathComponent ?? ""
        var item = DownloadItem(url: request.url,
                                title: request.title ?? (fallbackTitle.isEmpty ? request.url : fallbackTitle))
        item.request = request
        item.kind = request.kind
        items.insert(item, at: 0)

        let function: String
        var payload: [String: Any]
        if request.kind == .aria2 {
            function = "start_fast"
            payload = ["id": item.id, "url": request.url, "connections": request.connections]
        } else {
            function = "start_download"
            payload = [
                "id": item.id,
                "url": request.url,
                "mode": request.mode.rawValue,
                "max_height": request.quality.rawValue,
                "audio_format": request.audio.rawValue,
                "noplaylist": request.noPlaylist,
                "custom_args": UserDefaults.standard.string(forKey: "customArgs") ?? "",
            ]
            if let id = request.formatID { payload["format_id"] = id }
            if let h = request.formatHeight { payload["format_height"] = h }
        }

        let itemID = item.id
        Task {
            do {
                _ = try await Py.call(function, payload)
                startPolling()
            } catch {
                update(itemID) { $0.state = .failed; $0.message = error.localizedDescription }
            }
        }
    }

    /// Removes an item from the queue. Active ones are cancelled; half-downloaded files are deleted.
    func discard(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        if item.isActive { cancel(id) }
        items.removeAll { $0.id == id }
        if item.kind == .aria2 {
            Task { _ = try? await Py.call("fast_discard", ["id": id]) }
        }
    }

    func cancel(_ id: String) {
        Task { _ = try? await Py.call("cancel", ["id": id]) }
    }

    /// A download is complete: it leaves the queue and appears in the Downloaded tab.
    private func finish(id: String, count: Int) {
        items.removeAll { $0.id == id }
        library.refresh()
        library.unseen += count
    }

    private func update(_ id: String, _ change: (inout DownloadItem) -> Void) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i])
    }

    private func startPolling() {
        guard !polling else { return }
        polling = true
        UIApplication.shared.isIdleTimerDisabled = true   // iOS suspends us if the screen locks
        Task {
            while items.contains(where: { $0.isActive }) {
                if let data = try? await Py.call("drain_events"),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let events = obj["events"] as? [[String: Any]] {
                    events.forEach(apply)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
            polling = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func apply(_ event: [String: Any]) {
        guard let id = event["id"] as? String, let type = event["type"] as? String else { return }

        // Video and audio came down as two files: merge them on the device.
        if type == "done", event["merge"] as? Bool == true,
           let files = event["files"] as? [String], files.count >= 2 {
            update(id) { $0.state = .merging; $0.progress = 1; $0.files = files }
            Task { await merge(id: id, files: files) }
            return
        }
        if type == "done" {
            let files = event["files"] as? [String] ?? []
            finish(id: id, count: max(files.count, 1))
            return
        }
        update(id) { item in
            switch type {
            case "progress":
                item.state = .downloading
                if let t = event["title"] as? String { item.title = t }

                // next item of a playlist: start the bar over
                let index = event["item"] as? Int
                if index != item.itemIndex {
                    item.progress = 0
                    item.speed = nil
                    item.eta = nil
                }
                item.itemIndex = index
                item.itemCount = event["items"] as? Int
                item.part = event["part"] as? String
                item.connections = event["connections"] as? Int

                if let done = event["downloaded"] as? Double { item.downloadedBytes = Int64(done) }
                if let total = event["total"] as? Double, total > 0 {
                    item.totalBytes = Int64(total)
                    // never move backwards
                    item.progress = max(item.progress, min(Double(item.downloadedBytes) / total, 1))
                } else {
                    item.totalBytes = nil
                }
                if let s = event["speed"] as? Double { item.speed = s }
                item.eta = event["eta"] as? Int
            case "error":
                item.state = .failed
                item.message = event["text"] as? String
            case "cancelled":
                item.state = .cancelled
            case "log":
                item.message = event["text"] as? String
            default: break
            }
        }
    }

    private func merge(id: String, files: [String]) async {
        let urls = files.map { URL(fileURLWithPath: $0) }
        guard let audio = urls.first(where: { ["m4a", "aac"].contains($0.pathExtension.lowercased()) }),
              let video = urls.first(where: { $0 != audio }) else {
            update(id) { $0.state = .failed; $0.message = "Couldn't tell which downloaded file is video and which is audio." }
            return
        }
        // "Title [id].f137.mp4" -> "Title [id].mp4"
        let base = video.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: #"\.f[0-9A-Za-z_-]+$"#, with: "", options: .regularExpression)
        let output = video.deletingLastPathComponent().appendingPathComponent(base + ".mp4")
        library.inFlight.insert(output.lastPathComponent)   // hide the half-written file
        do {
            try await Muxer.merge(video: video, audio: audio, output: output)
            try? FileManager.default.removeItem(at: video)
            try? FileManager.default.removeItem(at: audio)
            library.inFlight.remove(output.lastPathComponent)
            finish(id: id, count: 1)
        } catch {
            library.inFlight.remove(output.lastPathComponent)
            try? FileManager.default.removeItem(at: output)   // drop the partial result
            update(id) {
                $0.state = .failed
                $0.message = "Merge failed: \(error.localizedDescription). The separate video and audio files are still in Downloads."
            }
        }
    }

    // MARK: yt-dlp updater

    func checkForUpdates() {
        guard !isUpdating else { return }
        isUpdating = true
        updateStatus = "Checking PyPI…"
        Task {
            defer { isUpdating = false }
            do {
                let data = try await Py.call("update")
                let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                if obj["up_to_date"] as? Bool == true {
                    updateStatus = "Already on the latest version (\(obj["version"] as? String ?? "?"))."
                } else if let v = obj["installed"] as? String {
                    updateStatus = "Installed \(v). Fully quit and reopen the app to use it."
                }
            } catch {
                updateStatus = "Update failed: \(error.localizedDescription)"
            }
        }
    }
}
