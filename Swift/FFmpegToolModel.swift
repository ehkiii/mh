import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import Observation

/// A video chosen from the Photos library, copied to a temporary file.
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .movie) { movie in
            SentTransferredFile(movie.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let copy = FileManager.default.temporaryDirectory.appendingPathComponent("photo-\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: copy)
            return PickedMovie(url: copy)
        }
    }
}

/// State and logic of the FFmpeg tab: pick a file, choose what to do, run it.
@Observable @MainActor
final class FFmpegToolModel {
    enum Job: String, CaseIterable, Identifiable {
        case video = "Video"
        case audio = "Audio"
        case container = "Container"
        case trim = "Trim"
        case merge = "Merge"
        case tags = "Tags"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .video: "film"
            case .audio: "waveform"
            case .container: "arrow.left.arrow.right"
            case .trim: "scissors"
            case .merge: "rectangle.stack.badge.plus"
            case .tags: "tag"
            }
        }
    }

    enum AudioTarget: String, CaseIterable, Identifiable {
        case mp3, m4a, opus, flac, wav, original
        var id: String { rawValue }
        var title: String {
            switch self {
            case .mp3: "MP3"
            case .m4a: "M4A (AAC)"
            case .opus: "Opus"
            case .flac: "FLAC (lossless)"
            case .wav: "WAV (uncompressed)"
            case .original: "Original (no re-encoding)"
            }
        }
        var isLossy: Bool { self == .mp3 || self == .m4a || self == .opus }
    }

    enum VideoCodec: String, CaseIterable, Identifiable {
        case h264 = "h264_videotoolbox"
        case hevc = "hevc_videotoolbox"
        case mpeg4 = "mpeg4"
        case copy = "copy"
        var id: String { rawValue }
        var title: String {
            switch self {
            case .h264: "H.264 (hardware, plays everywhere)"
            case .hevc: "HEVC / H.265 (hardware, smaller)"
            case .mpeg4: "MPEG-4 (old, very compatible)"
            case .copy: "Keep the video as it is"
            }
        }
    }

    enum EncodeQuality: String, CaseIterable, Identifiable {
        case small, balanced, high
        var id: String { rawValue }
        var title: String { self == .small ? "Small file" : self == .balanced ? "Balanced" : "High quality" }
        var factor: Double { self == .small ? 0.6 : self == .balanced ? 1.0 : 1.6 }
    }

    enum VideoHeight: Int, CaseIterable, Identifiable {
        case original = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720, p480 = 480, p360 = 360
        var id: Int { rawValue }
        var title: String { self == .original ? "Original size" : "\(rawValue)p" }
    }

    enum VideoAudio: String, CaseIterable, Identifiable {
        case aac, copy, remove
        var id: String { rawValue }
        var title: String { self == .aac ? "AAC" : self == .copy ? "Keep" : "None" }
    }

    enum RunState: Equatable {
        case idle
        case running
        case done(String)          // file name of the result
        case failed(String)
    }

    // the files
    var input: URL?
    var second: URL?               // merge: the other file; tags: the cover picture
    var probe: MediaProbe?
    var probeError: String?
    var loadError: String?         // a file that couldn't be brought in at all

    // what to do
    var job: Job = .video
    var audioTarget: AudioTarget = .mp3
    var bitrate = 192
    var channels = 0               // 0 = as is, 1 = mono, 2 = stereo
    var sampleRate = 0             // 0 = as is
    var container = "mp4"
    var startText = ""
    var endText = ""
    var title = ""
    var artist = ""
    var album = ""
    var date = ""
    // video
    var videoCodec: VideoCodec = .h264
    var encodeQuality: EncodeQuality = .balanced
    var videoHeight: VideoHeight = .original
    var videoFPS = 0               // 0 = as is
    var videoAudio: VideoAudio = .aac
    var videoFilterText = ""
    var audioFilterText = ""

    // running
    var state: RunState = .idle
    var progress = 0.0
    var outputURL: URL?

    private var flag: CancelFlag?
    private var temporaryFiles: [URL] = []      // copies we made; deleted when replaced

    // MARK: bringing files in

    /// `temporary`: the file is our own copy (from the picker or Photos) and can be deleted later.
    func pickInput(_ url: URL, temporary: Bool = false) {
        clearTemporaryFiles()
        if temporary { temporaryFiles.append(url) }
        input = url
        second = nil
        probe = nil
        probeError = nil
        loadError = nil
        state = .idle
        outputURL = nil
        startText = ""
        endText = ""
        Task { await loadProbe(url) }
    }

    func pickSecond(_ url: URL, temporary: Bool = false) {
        if let old = second, let i = temporaryFiles.firstIndex(of: old) {
            try? FileManager.default.removeItem(at: old)
            temporaryFiles.remove(at: i)
        }
        if temporary { temporaryFiles.append(url) }
        second = url
    }

    func pickPhoto(_ item: PhotosPickerItem) async {
        loadError = nil
        do {
            if let movie = try await item.loadTransferable(type: PickedMovie.self) {
                pickInput(movie.url, temporary: true)
            } else {
                loadError = "Couldn't load that video from Photos."
            }
        } catch {
            loadError = "Couldn't load that video from Photos: \(error.localizedDescription)"
        }
    }

    func reset() {
        clearTemporaryFiles()
        input = nil
        second = nil
        probe = nil
        probeError = nil
        loadError = nil
        state = .idle
        outputURL = nil
    }

    private func clearTemporaryFiles() {
        for url in temporaryFiles { try? FileManager.default.removeItem(at: url) }
        temporaryFiles.removeAll()
    }

    private func loadProbe(_ url: URL) async {
        do {
            var info = try await FFmpegTool.probe(url)
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            info.size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            guard input == url else { return }        // the user picked another file meanwhile
            probe = info
            title = info.tags["title"] ?? ""
            artist = info.tags["artist"] ?? ""
            album = info.tags["album"] ?? ""
            date = info.tags["date"] ?? ""
            container = containerChoices.first ?? "mp4"
            if info.video == nil {
                job = .audio
            } else if job == .audio || job == .container {
                container = containerChoices.first ?? "mp4"
            }
        } catch {
            guard input == url else { return }
            probeError = error.localizedDescription
        }
    }

    // MARK: what the chosen file allows

    /// Containers the streams can be copied into without re-encoding.
    var containerChoices: [String] {
        guard let probe else { return ["mp4", "mkv"] }
        if probe.video != nil { return ["mp4", "mkv"] }
        switch probe.audio?.codec {
        case "aac", "alac": return ["m4a", "mp4", "mkv"]
        case "mp3": return ["mp3", "mkv"]
        case "flac": return ["flac", "mkv"]
        default: return ["mkv"]
        }
    }

    /// File extension for "keep the audio as it is", or nil if no common container fits.
    var originalAudioExtension: String? {
        guard let codec = probe?.audio?.codec else { return nil }
        switch codec {
        case "aac", "alac": return "m4a"
        case "mp3": return "mp3"
        case "flac": return "flac"
        default: return codec.hasPrefix("pcm_") ? "wav" : nil
        }
    }

    var availableAudioTargets: [AudioTarget] {
        AudioTarget.allCases.filter { target in
            switch target {
            case .mp3: return FFmpegTool.canMakeMP3
            case .opus: return FFmpegTool.canMakeOpus
            case .original: return originalAudioExtension != nil
            default: return true
            }
        }
    }

    // MARK: video helpers

    /// A bitrate that matches the chosen size and quality, never above what the source already has.
    func suggestedVideoBitrate() -> Int {
        let sourceHeight = probe?.video?.height ?? 1080
        let height = videoHeight == .original ? sourceHeight : min(videoHeight.rawValue, sourceHeight)
        var kbps: Double
        if height >= 2000 { kbps = 16000 }
        else if height >= 1300 { kbps = 9000 }
        else if height >= 1000 { kbps = 5000 }
        else if height >= 700 { kbps = 2500 }
        else if height >= 450 { kbps = 1200 }
        else { kbps = 700 }
        if videoFPS >= 50 || (videoFPS == 0 && (probe?.video?.fps ?? 0) >= 50) { kbps *= 1.5 }
        if videoCodec == .hevc { kbps *= 0.7 }
        if videoCodec == .mpeg4 { kbps *= 1.4 }
        kbps *= encodeQuality.factor
        if let source = probe?.video?.bitrate, source > 0 {
            kbps = min(kbps, Double(source) / 1000 * (encodeQuality == .high ? 1.3 : 1.0))
        }
        return max(300, Int(kbps))
    }

    /// Your resize (never upscaling) followed by your own filter text.
    func combinedVideoFilter() -> String {
        var parts: [String] = []
        if videoHeight != .original { parts.append("scale=-2:min(\(videoHeight.rawValue)\\,ih)") }
        let custom = videoFilterText.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { parts.append(custom) }
        return parts.joined(separator: ",")
    }

    // MARK: validation

    static func parseTime(_ text: String) -> Double? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        let parts = trimmed.split(separator: ":").map(String.init)
        guard parts.count <= 3 else { return nil }
        var total = 0.0
        for part in parts {
            guard let value = Double(part.replacingOccurrences(of: ",", with: ".")), value >= 0 else { return nil }
            total = total * 60 + value
        }
        return total
    }

    static func clock(_ seconds: Double) -> String {
        let t = Int(seconds.rounded())
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    private func timeProblem(requireOne: Bool) -> String? {
        let start = Self.parseTime(startText)
        let end = Self.parseTime(endText)
        if !startText.trimmingCharacters(in: .whitespaces).isEmpty && start == nil { return "Start time isn't valid (try 1:30)." }
        if !endText.trimmingCharacters(in: .whitespaces).isEmpty && end == nil { return "End time isn't valid (try 2:45)." }
        if requireOne && start == nil && end == nil { return "Enter a start and/or end time." }
        if let end, end <= (start ?? 0) { return "The end must come after the start." }
        return nil
    }

    /// Why the job can't start yet, or nil if it can.
    var problem: String? {
        guard input != nil else { return "Choose a file first." }
        guard probe != nil else { return probeError ?? "Reading the file…" }
        switch job {
        case .video:
            if probe?.video == nil { return "This file has no video." }
            return timeProblem(requireOne: false)
        case .audio:
            if probe?.audio == nil { return "This file has no audio." }
            if audioTarget == .original && originalAudioExtension == nil { return "This audio can't be saved as it is." }
        case .trim:
            return timeProblem(requireOne: true)
        case .merge:
            if second == nil { return "Choose the second file." }
        case .container, .tags:
            break
        }
        return nil
    }

    // MARK: running

    func run(library: Library) {
        guard problem == nil, let input, state != .running else { return }

        var inputs = [input]
        var audioEncoder: String?
        var ext = input.pathExtension.lowercased()
        var suffix = ""
        var dropVideo = false
        var dropAudio = false
        var start = 0.0
        var end = 0.0
        var metadata: [String: String] = [:]
        var coverSource: URL?
        var videoEncoder: String?
        var videoBitrate = 0
        var videoFilter = ""
        var audioFilter = ""
        var fps = 0
        let customAudioFilter = audioFilterText.trimmingCharacters(in: .whitespaces)

        switch job {
        case .video:
            ext = container == "mkv" ? "mkv" : "mp4"
            start = Self.parseTime(startText) ?? 0
            end = Self.parseTime(endText) ?? 0
            suffix = videoHeight == .original ? "converted" : "\(videoHeight.rawValue)p"
            if videoCodec != .copy {
                videoEncoder = videoCodec.rawValue
                videoBitrate = suggestedVideoBitrate()
                videoFilter = combinedVideoFilter()
                fps = videoFPS
            }
            switch videoAudio {
            case .aac: audioEncoder = "aac"
            case .copy: if !customAudioFilter.isEmpty { audioEncoder = "aac" }   // a filter needs re-encoding
            case .remove: dropAudio = true
            }
            if audioEncoder != nil { audioFilter = customAudioFilter }
        case .audio:
            dropVideo = true
            switch audioTarget {
            case .mp3: audioEncoder = "libmp3lame"; ext = "mp3"; suffix = "MP3"
            case .m4a: audioEncoder = "aac"; ext = "m4a"; suffix = "M4A"
            case .opus: audioEncoder = "libopus"; ext = "opus"; suffix = "Opus"
            case .flac: audioEncoder = "flac"; ext = "flac"; suffix = "FLAC"
            case .wav: audioEncoder = "pcm_s16le"; ext = "wav"; suffix = "WAV"
            case .original: ext = originalAudioExtension ?? "m4a"; suffix = "audio"
            }
            if audioEncoder != nil { audioFilter = customAudioFilter }
        case .container:
            ext = container
            suffix = container.uppercased()
        case .trim:
            start = Self.parseTime(startText) ?? 0
            end = Self.parseTime(endText) ?? 0
            suffix = "trimmed"
            if ext.isEmpty { ext = "mp4" }
        case .merge:
            if let second { inputs.append(second) }
            ext = container == "mkv" ? "mkv" : "mp4"
            suffix = "merged"
        case .tags:
            suffix = "tagged"
            if ext.isEmpty { ext = "mp4" }
            for (key, value) in [("title", title), ("artist", artist), ("album", album), ("date", date)]
            where !value.trimmingCharacters(in: .whitespaces).isEmpty {
                metadata[key] = value
            }
            coverSource = second
        }

        let output = uniqueOutput(base: input.deletingPathExtension().lastPathComponent, suffix: suffix, ext: ext)
        let cover = coverSource.flatMap(Self.coverJPEG)
        let audioKbps = (audioEncoder == "aac" || audioEncoder == "libmp3lame" || audioEncoder == "libopus") ? bitrate : 0
        let channels = self.channels
        let sampleRate = self.sampleRate

        let cancel = CancelFlag()
        flag = cancel
        state = .running
        progress = 0
        outputURL = nil
        library.inFlight.insert(output.lastPathComponent)

        Task {
            do {
                try await FFmpegTool.run(
                    inputs: inputs, output: output, audioEncoder: audioEncoder, bitrate: audioKbps,
                    cover: cover, metadata: metadata, copyMetadata: true, dropVideo: dropVideo, dropAudio: dropAudio,
                    start: start, end: end, sampleRate: sampleRate, channels: channels,
                    videoEncoder: videoEncoder, videoBitrate: videoBitrate, videoFilter: videoFilter,
                    audioFilter: audioFilter, fps: fps,
                    cancel: cancel,
                    progress: { [weak self] fraction in
                        Task { @MainActor in
                            guard let self else { return }
                            self.progress = max(self.progress, fraction)
                        }
                    })
                library.inFlight.remove(output.lastPathComponent)
                library.refresh()
                library.unseen += 1
                outputURL = output
                progress = 1
                state = .done(output.lastPathComponent)
            } catch let error as NSError where error.domain == "SPFFmpeg" && error.code == SPFFmpegCancelledCode {
                library.inFlight.remove(output.lastPathComponent)
                state = .idle
            } catch {
                library.inFlight.remove(output.lastPathComponent)
                state = .failed(error.localizedDescription)
            }
            if let cover { try? FileManager.default.removeItem(at: cover) }
            flag = nil
        }
    }

    func cancel() {
        flag?.set()
    }

    // MARK: helpers

    private func uniqueOutput(base: String, suffix: String, ext: String) -> URL {
        let dir = Py.downloadsDir
        let stem = suffix.isEmpty ? base : "\(base) (\(suffix))"
        var url = dir.appendingPathComponent("\(stem).\(ext)")
        var n = 1
        while FileManager.default.fileExists(atPath: url.path) {
            n += 1
            url = dir.appendingPathComponent("\(stem) \(n).\(ext)")
        }
        return url
    }

    /// A picture the user chose, as a JPEG file FFmpeg can attach.
    private static func coverJPEG(_ url: URL) -> URL? {
        guard let data = try? Data(contentsOf: url), let image = UIImage(data: data),
              let jpeg = image.jpegData(compressionQuality: 0.92) else { return nil }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("cover-\(UUID().uuidString).jpg")
        do { try jpeg.write(to: file) } catch { return nil }
        return file
    }
}
