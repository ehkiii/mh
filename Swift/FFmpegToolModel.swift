import SwiftUI
import Observation

/// State and logic of the FFmpeg tab: pick a file, choose what to do, run it.
@Observable @MainActor
final class FFmpegToolModel {
    enum Job: String, CaseIterable, Identifiable {
        case audio = "Audio"
        case container = "Container"
        case trim = "Trim"
        case merge = "Merge"
        case tags = "Tags"

        var id: String { rawValue }
        var symbol: String {
            switch self {
            case .audio: "waveform"
            case .container: "arrow.left.arrow.right"
            case .trim: "scissors"
            case .merge: "rectangle.stack.badge.plus"
            case .tags: "tag"
            }
        }
    }

    enum AudioTarget: String, CaseIterable, Identifiable {
        case mp3, m4a, flac, wav, original
        var id: String { rawValue }
        var title: String {
            switch self {
            case .mp3: "MP3"
            case .m4a: "M4A (AAC)"
            case .flac: "FLAC (lossless)"
            case .wav: "WAV (uncompressed)"
            case .original: "Original (no re-encoding)"
            }
        }
        var isLossy: Bool { self == .mp3 || self == .m4a }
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

    // what to do
    var job: Job = .audio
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

    // running
    var state: RunState = .idle
    var progress = 0.0
    var outputURL: URL?

    private var flag: CancelFlag?
    private var scoped: [URL] = []        // files picked from the Files app that we keep open

    // MARK: picking files

    func pickInput(_ url: URL) {
        releaseAll()
        hold(url)
        input = url
        second = nil
        probe = nil
        probeError = nil
        state = .idle
        outputURL = nil
        startText = ""
        endText = ""
        Task { await loadProbe(url) }
    }

    func pickSecond(_ url: URL) {
        if let old = second { release(old) }
        hold(url)
        second = url
    }

    func reset() {
        releaseAll()
        input = nil
        second = nil
        probe = nil
        probeError = nil
        state = .idle
        outputURL = nil
    }

    private func hold(_ url: URL) {
        if url.startAccessingSecurityScopedResource() { scoped.append(url) }
    }

    private func release(_ url: URL) {
        if let i = scoped.firstIndex(of: url) {
            url.stopAccessingSecurityScopedResource()
            scoped.remove(at: i)
        }
    }

    private func releaseAll() {
        for url in scoped { url.stopAccessingSecurityScopedResource() }
        scoped.removeAll()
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
            if info.video == nil { audioTarget = .mp3 }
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
            case .original: return originalAudioExtension != nil
            default: return true
            }
        }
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

    /// Why the job can't start yet, or nil if it can.
    var problem: String? {
        guard input != nil else { return "Choose a file first." }
        guard probe != nil else { return probeError ?? "Reading the file…" }
        switch job {
        case .audio:
            if probe?.audio == nil { return "This file has no audio." }
            if audioTarget == .original && originalAudioExtension == nil { return "This audio can't be saved as it is." }
        case .trim:
            let start = Self.parseTime(startText)
            let end = Self.parseTime(endText)
            if !startText.trimmingCharacters(in: .whitespaces).isEmpty && start == nil { return "Start time isn't valid (try 1:30)." }
            if !endText.trimmingCharacters(in: .whitespaces).isEmpty && end == nil { return "End time isn't valid (try 2:45)." }
            if start == nil && end == nil { return "Enter a start and/or end time." }
            if let end, end <= (start ?? 0) { return "The end must come after the start." }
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
        var encoder: String?
        var ext = input.pathExtension.lowercased()
        var suffix = ""
        var dropVideo = false
        var start = 0.0
        var end = 0.0
        var metadata: [String: String] = [:]
        var coverSource: URL?

        switch job {
        case .audio:
            dropVideo = true
            switch audioTarget {
            case .mp3: encoder = "libmp3lame"; ext = "mp3"; suffix = "MP3"
            case .m4a: encoder = "aac"; ext = "m4a"; suffix = "M4A"
            case .flac: encoder = "flac"; ext = "flac"; suffix = "FLAC"
            case .wav: encoder = "pcm_s16le"; ext = "wav"; suffix = "WAV"
            case .original: ext = originalAudioExtension ?? "m4a"; suffix = "audio"
            }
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
        let bitrate = encoder == "libmp3lame" || encoder == "aac" ? self.bitrate : 0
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
                    inputs: inputs, output: output, audioEncoder: encoder, bitrate: bitrate,
                    cover: cover, metadata: metadata, copyMetadata: true, dropVideo: dropVideo,
                    start: start, end: end, sampleRate: sampleRate, channels: channels,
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
