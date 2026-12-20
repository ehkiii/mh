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
    case original, m4a, mp3, opus, vorbis, flac, alac, wav
    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: "Original (no conversion)"
        case .m4a: "M4A (AAC)"
        case .mp3: "MP3"
        case .opus: "Opus"
        case .vorbis: "Ogg Vorbis"
        case .flac: "FLAC (lossless)"
        case .alac: "Apple Lossless (M4A)"
        case .wav: "WAV (uncompressed)"
        }
    }

    /// Converting into this format needs FFmpeg.
    var needsFFmpeg: Bool { self != .original && self != .m4a }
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
    var stage: String?              // what the post-processing step is doing right now
    var processing: Double?         // 0...1 while FFmpeg works
    var log: [String] = []          // everything yt-dlp / the app reported, oldest first

    /// Adds text to the log: one entry per line, colour codes removed, repeats skipped, newest 1000 kept.
    mutating func addLog(_ text: String) {
        let clean = text.replacingOccurrences(of: "\u{1B}\\[[0-9;]*[A-Za-z]", with: "", options: .regularExpression)
        for raw in clean.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, log.last != line else { continue }
            log.append(line)
        }
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
    }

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
    /// H.264, HEVC or AV1: fits in an MP4 file.
    var isMP4Family: Bool {
        guard let c = vcodec?.lowercased() else { return false }
        return ["avc1", "h264", "hev1", "hvc1", "hevc", "av01"].contains { c.hasPrefix($0) }
    }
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
    private var processingFlags: [String: CancelFlag] = [:]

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
        guard let old = items.first(where: { $0.id == id }), let request = old.request else { return }
        items.removeAll { $0.id == id }
        launch(request)
        if !items.isEmpty {                                  // keep the earlier attempt's log above the new one
            items[0].log = old.log + ["— Trying again —"] + items[0].log
        }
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
        item.addLog("Started: \(request.url)")
        if request.kind == .aria2 {
            item.addLog("Fast download with \(request.connections) connections")
        } else {
            item.addLog(request.mode == .audio ? "Audio only, save as \(request.audio.title)"
                                               : "Video, \(request.formatID.map { "format \($0)" } ?? request.quality.title)")
        }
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
                "ffmpeg": FFmpegTool.isAvailable,
                "container": UserDefaults.standard.string(forKey: "mergeContainer") ?? "auto",
                "mp3_bitrate": UserDefaults.standard.object(forKey: "mp3Bitrate") as? Int ?? 192,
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
                update(itemID) {
                    $0.state = .failed
                    $0.message = error.localizedDescription
                    $0.addLog("Couldn't start: \(error.localizedDescription)")
                }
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
        processingFlags[id]?.set()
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

        if type == "done" {
            let files = event["files"] as? [String] ?? []
            let jobs = (event["jobs"] as? [[String: Any]] ?? []).compactMap(PostJob.init)
            update(id) { $0.addLog("Download finished (\(files.count) file\(files.count == 1 ? "" : "s"))") }
            if jobs.contains(where: needsWork) {
                update(id) {
                    $0.state = .merging
                    $0.progress = 1
                    $0.files = files
                    $0.processing = 0
                    $0.stage = "Finishing…"
                }
                Task { await postProcess(id: id, jobs: jobs) }
            } else {
                finish(id: id, count: max(files.count, 1))
            }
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
                item.addLog("Error: " + (item.message ?? "unknown"))
            case "cancelled":
                item.state = .cancelled
                item.addLog("Cancelled")
            case "log":
                item.message = event["text"] as? String
                item.addLog(item.message ?? "")
            case "logline":
                item.addLog(event["text"] as? String ?? "")
            default: break
            }
        }
    }

    // MARK: post-processing: merge, convert, cover art and tags

    private var embedMetadata: Bool { UserDefaults.standard.object(forKey: "embedMetadata") as? Bool ?? true }
    private var embedCover: Bool { UserDefaults.standard.object(forKey: "embedThumbnail") as? Bool ?? true }

    private func needsWork(_ job: PostJob) -> Bool {
        switch job.kind {
        case .merge:
            return true                                   // FFmpeg, or AVFoundation when FFmpeg isn't built in
        case .convert:
            return FFmpegTool.isAvailable
        case .tag:
            let ext = URL(fileURLWithPath: job.files[0]).pathExtension.lowercased()
            return FFmpegTool.isAvailable && (embedMetadata || embedCover)
                && ["mp4", "m4v", "m4a", "mp3"].contains(ext)
        }
    }

    private func postProcess(id: String, jobs: [PostJob]) async {
        let flag = CancelFlag()
        processingFlags[id] = flag
        defer { processingFlags[id] = nil }

        for (index, job) in jobs.enumerated() {
            guard needsWork(job) else { continue }
            if flag.isSet {
                discardInputs(of: jobs[index...])
                update(id) { $0.state = .cancelled }
                return
            }
            update(id) {
                $0.state = .merging
                $0.stage = Self.stage(for: job, index: index, count: jobs.count)
                $0.processing = 0
                $0.addLog($0.stage ?? "Processing…")
            }
            do {
                try await process(job, id: id, flag: flag)
            } catch let error as NSError where error.domain == "SPFFmpeg" && error.code == SPFFmpegCancelledCode {
                discardInputs(of: jobs[index...])
                update(id) { $0.state = .cancelled }
                return
            } catch {
                update(id) {
                    $0.state = .failed
                    $0.message = "\(error.localizedDescription). The downloaded files are still in the Downloads folder."
                    $0.addLog("Processing failed: \(error.localizedDescription)")
                }
                return
            }
        }
        finish(id: id, count: max(jobs.count, 1))
    }

    private func discardInputs(of jobs: ArraySlice<PostJob>) {
        for job in jobs {
            for file in job.files { try? FileManager.default.removeItem(atPath: file) }
        }
    }

    private static func stage(for job: PostJob, index: Int, count: Int) -> String {
        let prefix = count > 1 ? "\(index + 1)/\(count) · " : ""
        switch job.kind {
        case .merge: return prefix + "Merging video and audio…"
        case .tag: return prefix + "Adding cover and tags…"
        case .convert:
            let name = ["mp3": "MP3", "aac": "M4A", "flac": "FLAC", "wav": "WAV", "opus": "Opus", "vorbis": "Vorbis", "alac": "ALAC"][job.convertTo ?? ""] ?? "audio"
            return prefix + "Converting to \(name)…"
        }
    }

    /// "Title [id].f137" -> "Title [id]"
    private static func cleanBase(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
            .replacingOccurrences(of: #"\.f[0-9A-Za-z_-]+$"#, with: "", options: .regularExpression)
    }

    /// FFmpeg encoder and file extension for a conversion target.
    private static func encoder(for target: String?) -> (name: String, ext: String)? {
        switch target {
        case "mp3": return ("libmp3lame", "mp3")
        case "aac": return ("aac", "m4a")
        case "flac": return ("flac", "flac")
        case "wav": return ("pcm_s16le", "wav")
        case "opus": return ("libopus", "opus")
        case "vorbis": return ("vorbis", "ogg")
        case "alac": return ("alac", "m4a")
        default: return nil
        }
    }

    /// The thumbnail as a JPEG file (any image type iOS can read: WebP too), or nil.
    private static func fetchCover(_ urlString: String?) async -> URL? {
        guard let urlString, let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let image = UIImage(data: data),
              let jpeg = image.jpegData(compressionQuality: 0.92) else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).jpg")
        do { try jpeg.write(to: file) } catch { return nil }
        return file
    }

    private func process(_ job: PostJob, id: String, flag: CancelFlag) async throws {
        let inputs = job.files.map { URL(fileURLWithPath: $0) }
        let dir = inputs[0].deletingLastPathComponent()
        let base = Self.cleanBase(inputs[0])
        let tags = embedMetadata ? job.meta : [:]
        let cover = embedCover ? await Self.fetchCover(job.thumbnail) : nil
        defer { if let cover { try? FileManager.default.removeItem(at: cover) } }

        let report: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.update(id) { $0.processing = fraction } }
        }
        let fm = FileManager.default

        switch job.kind {
        case .merge:
            let output = dir.appendingPathComponent("\(base).\(job.container == "mkv" ? "mkv" : "mp4")")
            library.inFlight.insert(output.lastPathComponent)          // hide the half-written file
            defer { library.inFlight.remove(output.lastPathComponent) }
            if FFmpegTool.isAvailable {
                try await FFmpegTool.run(inputs: inputs, output: output, cover: cover,
                                         metadata: tags, cancel: flag, progress: report)
            } else {
                try await Muxer.merge(video: inputs[0], audio: inputs[1], output: output)   // H.264 + AAC only
            }
            for file in inputs { try? fm.removeItem(at: file) }

        case .convert:
            guard let target = Self.encoder(for: job.convertTo) else {
                throw NSError(domain: "Reis", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Unknown audio format"])
            }
            let final = dir.appendingPathComponent("\(base).\(target.ext)")
            let temp = dir.appendingPathComponent("\(base).processing.\(target.ext)")
            library.inFlight.insert(temp.lastPathComponent)
            defer { library.inFlight.remove(temp.lastPathComponent) }
            try await FFmpegTool.run(inputs: [inputs[0]], output: temp, audioEncoder: target.name,
                                     bitrate: job.bitrate, cover: cover, metadata: tags,
                                     cancel: flag, progress: report)
            try? fm.removeItem(at: inputs[0])
            try? fm.removeItem(at: final)
            try fm.moveItem(at: temp, to: final)

        case .tag:
            let ext = inputs[0].pathExtension
            let temp = dir.appendingPathComponent("\(base).processing.\(ext)")
            library.inFlight.insert(temp.lastPathComponent)
            defer { library.inFlight.remove(temp.lastPathComponent) }
            try await FFmpegTool.run(inputs: [inputs[0]], output: temp, cover: cover,
                                     metadata: tags, cancel: flag, progress: report)
            _ = try fm.replaceItemAt(inputs[0], withItemAt: temp)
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
