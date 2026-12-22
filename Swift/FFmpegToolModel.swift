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

    enum RunState: Equatable {
        case idle
        case running
        case done(String)          // file name of the result
        case failed(String)
    }

    /// Everything an encoder needs beyond the picture itself.
    struct Encoding {
        var bitrate = 0            // kbit/s, 0 = not used
        var options = ""           // "key=value:key=value"
        var pixFmt = ""
    }

    // the files
    var input: URL?
    var second: URL?               // merge: the other file; tags: the cover picture
    var probe: MediaProbe?
    var probeError: String?
    var loadError: String?         // a file that couldn't be brought in at all

    // what to do
    var job: Job = .video
    // audio
    var audioTarget: AudioTarget = .mp3
    var bitrate = 192
    var channels = 0               // 0 = as is, 1 = mono, 2 = stereo
    var sampleRate = 0             // 0 = as is
    // container / merge
    var container = "mp4"
    // trim (also used by the video job)
    var startText = ""
    var endText = ""
    // tags
    var title = ""
    var artist = ""
    var album = ""
    var date = ""
    // video
    var videoCodec: VideoCodec = .h264
    var videoContainer: VideoContainer = .mp4
    var encodeQuality: EncodeQuality = .balanced
    var proresProfile: ProResProfile = .hq
    var customBitrateText = ""
    var customCRFText = ""
    var videoHeight: VideoHeight = .original
    var videoFPS = 0               // 0 = as is
    var videoAudio: VideoAudio = .auto
    var gifWidth = 480             // 0 = original width
    var gifFPS = 15
    var videoFilterText = ""
    var audioFilterText = ""

    // running
    var log: [String] = []         // what the last job did, newest at the end
    private var logBucket = 0
    var state: RunState = .idle
    var progress = 0.0
    var outputURL: URL?

    private var flag: CancelFlag?
    private var temporaryFiles: [URL] = []      // copies we made; deleted when replaced

    init() {
        if !VideoCodec.h264.isAvailable { videoCodec = availableVideoCodecs.first ?? .copy }
        videoContainer = videoCodec.containers.first ?? .mp4
    }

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
            if info.video == nil { job = .audio }
        } catch {
            guard input == url else { return }
            probeError = error.localizedDescription
        }
    }

    // MARK: what is available

    var availableVideoCodecs: [VideoCodec] { VideoCodec.allCases.filter(\.isAvailable) }
    var availableVideoAudio: [VideoAudio] { VideoAudio.allCases.filter(\.isAvailable) }

    var availableAudioTargets: [AudioTarget] {
        AudioTarget.allCases.filter { $0 == .original ? originalAudioExtension != nil : $0.isAvailable }
    }

    /// File types the streams can be copied into without re-encoding (the Container job).
    var containerChoices: [String] {
        guard let probe else { return ["mp4", "mkv"] }
        if probe.video != nil { return ["mp4", "mkv", "mov", "webm", "avi", "ts", "mpg", "flv", "ogv", "wmv", "3gp"] }
        switch probe.audio?.codec {
        case "aac": return ["m4a", "mkv", "mp4", "mov", "ts"]
        case "alac": return ["m4a", "mov", "mkv"]
        case "mp3": return ["mp3", "mkv", "avi", "mp4"]
        case "flac": return ["flac", "mkv"]
        case "opus": return ["opus", "ogg", "mkv", "webm"]
        case "vorbis": return ["ogg", "mkv", "webm"]
        case "mp2": return ["mp2", "mkv", "mpg", "ts"]
        case "speex": return ["spx", "ogg", "mkv"]
        case "wmav2", "wmav1": return ["wma", "mkv"]
        case "wavpack": return ["wv", "mkv"]
        case "tta": return ["tta", "mkv"]
        case "amr_nb": return ["amr", "3gp", "mkv"]
        case "ac3", "eac3": return ["ac3", "mkv", "mp4", "mov", "ts", "avi"]
        case let codec? where codec.hasPrefix("pcm_"): return ["wav", "aiff", "mkv", "mov"]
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
        case "opus": return "opus"
        case "vorbis": return "ogg"
        case "ac3": return "ac3"
        case "eac3": return "eac3"
        case "mp2": return "mp2"
        case "speex": return "spx"
        case "wmav2", "wmav1": return "wma"
        case "wavpack": return "wv"
        case "tta": return "tta"
        case "amr_nb": return "amr"
        default: return codec.hasPrefix("pcm_") ? "wav" : nil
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
        else if height >= 300 { kbps = 700 }
        else { kbps = 350 }
        if videoFPS >= 50 || (videoFPS == 0 && (probe?.video?.fps ?? 0) >= 50) { kbps *= 1.5 }
        switch videoCodec {
        case .hevc: kbps *= 0.7
        case .mpeg4: kbps *= 1.4
        case .mpeg2: kbps *= 2.0
        case .mpeg1: kbps *= 2.5
        case .flv1: kbps *= 1.6
        case .wmv2: kbps *= 1.5
        case .theora: kbps *= 1.2
        case .vp8: kbps *= 1.1
        default: break
        }
        kbps *= encodeQuality.factor
        if let source = probe?.video?.bitrate, source > 0 {
            kbps = min(kbps, Double(source) / 1000 * (encodeQuality == .max ? 1.6 : encodeQuality == .high ? 1.3 : 1.0))
        }
        return max(200, Int(kbps))
    }

    /// Bitrate, encoder options and pixel format for the chosen codec and quality.
    func videoEncoding() -> Encoding {
        if videoCodec == .webp {
            return Encoding(options: "quality=\(encodeQuality.webpQuality):compression_level=4")
        }
        switch videoCodec.rate {
        case .bitrate:
            let custom = Int(customBitrateText.trimmingCharacters(in: .whitespaces))
            var encoding = Encoding(bitrate: custom ?? suggestedVideoBitrate())
            if videoCodec == .vp8 { encoding.options = "deadline=good:cpu-used=4" }
            return encoding
        case .crf:
            let custom = Int(customCRFText.trimmingCharacters(in: .whitespaces))
            if videoCodec == .vp9 {
                return Encoding(options: "crf=\(custom ?? encodeQuality.vp9CRF):deadline=good:cpu-used=4:row-mt=1")
            }
            if videoCodec == .x264 {
                return Encoding(options: "crf=\(custom ?? encodeQuality.x264CRF):preset=faster")
            }
            if videoCodec == .x265 {
                return Encoding(options: "crf=\(custom ?? encodeQuality.x265CRF):preset=faster:x265-params=log-level=error")
            }
            return Encoding(options: "crf=\(custom ?? encodeQuality.av1CRF):preset=8")
        case .proresProfile:
            return Encoding(options: "profile=\(proresProfile.option):vendor=apl0", pixFmt: proresProfile.pixelFormat)
        case .jpegQuality:
            return Encoding(options: "flags=+qscale:global_quality=\(encodeQuality.jpegQ * 118)")
        case .none:
            return Encoding()
        }
    }

    /// Your resize (never upscaling) followed by your own filter text.
    func combinedVideoFilter() -> String {
        var parts: [String] = []
        if videoHeight != .original { parts.append("scale=-2:min(\(videoHeight.rawValue)\\,ih)") }
        let custom = videoFilterText.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { parts.append(custom) }
        return parts.joined(separator: ",")
    }

    /// Frame rate, size and a two-pass palette: what makes a GIF look decent.
    func gifFilter() -> String {
        var parts: [String] = []
        let custom = videoFilterText.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { parts.append(custom) }
        parts.append("fps=\(gifFPS)")
        if gifWidth > 0 { parts.append("scale=\(gifWidth):-1:flags=lanczos") }
        parts.append("split[s0][s1];[s0]palettegen=stats_mode=diff[p];[s1][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle")
        return parts.joined(separator: ",")
    }

    /// APNG and animated WebP: frame rate and size only (no palette step, they keep full colour).
    func animationFilter() -> String {
        var parts: [String] = []
        let custom = videoFilterText.trimmingCharacters(in: .whitespaces)
        if !custom.isEmpty { parts.append(custom) }
        parts.append("fps=\(gifFPS)")
        if gifWidth > 0 { parts.append("scale=\(gifWidth):-2:flags=lanczos") }
        return parts.joined(separator: ",")
    }

    /// The audio encoder for the video job, or nil to copy / drop.
    func resolvedVideoAudioEncoder(container: VideoContainer) -> String? {
        switch videoAudio {
        case .auto: return container.defaultAudioEncoder
        case .copy: return audioFilterText.trimmingCharacters(in: .whitespaces).isEmpty ? nil : container.defaultAudioEncoder   // a filter needs re-encoding
        case .remove: return nil
        default: return videoAudio.encoder
        }
    }

    private static let lossyAudioEncoders: Set<String> = ["aac", "libmp3lame", "libopus", "vorbis", "libvorbis", "ac3", "eac3",
                                                           "mp2", "libtwolame", "wmav2"]

    /// A rough result size for bitrate-based video, so you can judge the quality setting.
    var estimatedSize: Int64? {
        guard job == .video, !videoCodec.isAnimation, videoCodec != .copy, videoCodec.rate == .bitrate,
              let duration = probe?.duration, duration > 0 else { return nil }
        let start = Self.parseTime(startText) ?? 0
        let end = min(Self.parseTime(endText) ?? duration, duration)
        let span = max(0, end - start)
        let videoKbps = videoEncoding().bitrate
        var audioKbps = 0
        switch videoAudio {
        case .remove: audioKbps = 0
        case .copy: audioKbps = (probe?.audio?.bitrate ?? 0) / 1000
        default: audioKbps = bitrate
        }
        return Int64(Double(videoKbps + audioKbps) * 1000 / 8 * span)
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
            if !videoCodec.isAvailable { return "This build doesn't include that video format." }
            let bitrateText = customBitrateText.trimmingCharacters(in: .whitespaces)
            if videoCodec.rate == .bitrate, !bitrateText.isEmpty, !(100...200_000).contains(Int(bitrateText) ?? 0) {
                return "Bitrate must be a number between 100 and 200000 kbps."
            }
            let crfText = customCRFText.trimmingCharacters(in: .whitespaces)
            if videoCodec.rate == .crf, !crfText.isEmpty, !(0...63).contains(Int(crfText) ?? -1) {
                return "CRF must be a number between 0 and 63."
            }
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
        var videoOptions = ""
        var videoPixFmt = ""
        var videoFilter = ""
        var audioFilter = ""
        var fps = 0
        let customAudioFilter = audioFilterText.trimmingCharacters(in: .whitespaces)

        switch job {
        case .video:
            ext = videoContainer.ext
            start = Self.parseTime(startText) ?? 0
            end = Self.parseTime(endText) ?? 0
            if videoCodec == .gif {
                videoEncoder = "gif"
                videoFilter = gifFilter()
                dropAudio = true
                suffix = "GIF"
            } else if videoCodec.isAnimation {                 // animated PNG / WebP
                videoEncoder = videoCodec.encoder
                videoOptions = videoEncoding().options
                videoFilter = animationFilter()
                dropAudio = true
                suffix = videoCodec == .apng ? "APNG" : "WebP"
            } else {
                if videoCodec != .copy {
                    let encoding = videoEncoding()
                    videoEncoder = videoCodec.encoder
                    videoBitrate = encoding.bitrate
                    videoOptions = encoding.options
                    videoPixFmt = encoding.pixFmt
                    videoFilter = combinedVideoFilter()
                    fps = videoFPS
                }
                audioEncoder = resolvedVideoAudioEncoder(container: videoContainer)
                dropAudio = videoAudio == .remove
                if audioEncoder != nil { audioFilter = customAudioFilter }
                suffix = videoCodec == .copy ? "remuxed" : videoHeight == .original ? "converted" : "\(videoHeight.rawValue)p"
            }
        case .audio:
            dropVideo = true
            audioEncoder = audioTarget.encoder
            ext = audioTarget == .original ? (originalAudioExtension ?? "m4a") : audioTarget.ext
            suffix = audioTarget.suffix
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
            ext = container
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
        let audioKbps = audioEncoder.map { Self.lossyAudioEncoders.contains($0) ? bitrate : 0 } ?? 0
        let channels = self.channels
        let sampleRate = self.sampleRate

        let cancel = CancelFlag()
        flag = cancel
        state = .running
        progress = 0
        outputURL = nil
        log = []
        logBucket = 0
        let began = Date()
        addLog("Job: \(job.rawValue)")
        addLog("Input: " + inputs.map(\.lastPathComponent).joined(separator: " + "))
        addLog("Output: \(output.lastPathComponent)")
        if start > 0 || end > 0 { addLog("Cut: \(start)s to \(end > 0 ? "\(end)s" : "the end")") }
        if let videoEncoder {
            var line = "Video: \(videoEncoder)"
            if videoBitrate > 0 { line += ", \(videoBitrate) kbps" }
            if !videoOptions.isEmpty { line += ", options \(videoOptions)" }
            if !videoPixFmt.isEmpty { line += ", pixel format \(videoPixFmt)" }
            if !videoFilter.isEmpty { line += ", filter \(videoFilter)" }
            if fps > 0 { line += ", \(fps) fps" }
            addLog(line)
        } else if !dropVideo {
            addLog("Video: copied without re-encoding")
        }
        if let audioEncoder {
            var line = "Audio: \(audioEncoder)"
            if audioKbps > 0 { line += ", \(audioKbps) kbps" }
            if channels > 0 { line += ", \(channels == 1 ? "mono" : "stereo")" }
            if sampleRate > 0 { line += ", \(sampleRate) Hz" }
            if !audioFilter.isEmpty { line += ", filter \(audioFilter)" }
            addLog(line)
        } else if !dropAudio {
            addLog("Audio: copied without re-encoding")
        }
        if dropVideo { addLog("Video removed") }
        if dropAudio { addLog("Audio removed") }
        library.inFlight.insert(output.lastPathComponent)

        Task {
            do {
                try await FFmpegTool.run(
                    inputs: inputs, output: output, audioEncoder: audioEncoder, bitrate: audioKbps,
                    cover: cover, metadata: metadata, copyMetadata: true, dropVideo: dropVideo, dropAudio: dropAudio,
                    start: start, end: end, sampleRate: sampleRate, channels: channels,
                    videoEncoder: videoEncoder, videoBitrate: videoBitrate, videoFilter: videoFilter,
                    audioFilter: audioFilter, fps: fps, videoOptions: videoOptions, videoPixFmt: videoPixFmt,
                    cancel: cancel,
                    progress: { [weak self] fraction in
                        Task { @MainActor in
                            guard let self else { return }
                            self.progress = max(self.progress, fraction)
                            let bucket = Int(self.progress * 10)
                            if bucket > self.logBucket {
                                self.logBucket = bucket
                                self.addLog("\(bucket * 10)%")
                            }
                        }
                    })
                library.inFlight.remove(output.lastPathComponent)
                library.refresh()
                library.unseen += 1
                outputURL = output
                progress = 1
                let bytes = (try? FileManager.default.attributesOfItem(atPath: output.path))?[.size] as? Int64 ?? 0
                addLog("Finished in \(String(format: "%.1f", Date().timeIntervalSince(began))) s, "
                       + ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                state = .done(output.lastPathComponent)
            } catch let error as NSError where error.domain == "SPFFmpeg" && error.code == SPFFmpegCancelledCode {
                library.inFlight.remove(output.lastPathComponent)
                addLog("Cancelled")
                state = .idle
            } catch {
                library.inFlight.remove(output.lastPathComponent)
                addLog("Failed: \(error.localizedDescription)")
                state = .failed(error.localizedDescription)
            }
            if let cover { try? FileManager.default.removeItem(at: cover) }
            flag = nil
        }
    }

    func cancel() {
        flag?.set()
    }

    private func addLog(_ text: String) {
        log.append(text)
        if log.count > 500 { log.removeFirst(log.count - 500) }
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
