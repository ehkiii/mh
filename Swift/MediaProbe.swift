import Foundation

/// What FFmpeg found inside a file.
struct MediaProbe: Sendable {
    struct Stream: Identifiable, Sendable {
        let id: Int
        let type: String            // "video", "audio", "subtitle", "other"
        let codec: String
        var width = 0
        var height = 0
        var fps = 0.0
        var sampleRate = 0
        var channels = 0
        var bitrate = 0
        var attachedPic = false

        var codecName: String {
            let names = ["h264": "H.264", "hevc": "HEVC", "vp9": "VP9", "av1": "AV1", "vp8": "VP8",
                         "mpeg4": "MPEG-4", "aac": "AAC", "mp3": "MP3", "opus": "Opus", "vorbis": "Vorbis",
                         "flac": "FLAC", "alac": "ALAC", "ac3": "AC-3", "eac3": "E-AC-3", "mjpeg": "JPEG",
                         "png": "PNG"]
            if let n = names[codec] { return n }
            return codec.hasPrefix("pcm_") ? "PCM" : codec.uppercased()
        }

        /// One line for the info card, e.g. "H.264 · 1920×1080 · 30 fps".
        var summary: String {
            var parts = [codecName]
            if type == "video", width > 0 { parts.append("\(width)×\(height)") }
            if type == "video", fps > 0 { parts.append(String(format: "%g fps", (fps * 100).rounded() / 100)) }
            if type == "audio", sampleRate > 0 { parts.append(String(format: "%g kHz", Double(sampleRate) / 1000)) }
            if type == "audio", channels > 0 { parts.append(channels == 1 ? "mono" : channels == 2 ? "stereo" : "\(channels) ch") }
            if bitrate > 0 { parts.append("\(bitrate / 1000) kbps") }
            return parts.joined(separator: " · ")
        }
    }

    var format: String
    var duration: Double
    var bitrate: Int
    var tags: [String: String]
    var streams: [Stream]
    var size: Int64 = 0

    var video: Stream? { streams.first { $0.type == "video" && !$0.attachedPic } }
    var audio: Stream? { streams.first { $0.type == "audio" } }
    var hasCover: Bool { streams.contains { $0.attachedPic } }

    /// "MP4", "MKV", "MP3"…
    var containerName: String {
        let f = format.lowercased()
        if f.contains("mp4") || f.contains("mov") { return "MP4 / MOV" }
        if f.contains("matroska") || f.contains("webm") { return "MKV / WebM" }
        return f.split(separator: ",").first.map { $0.uppercased() } ?? "?"
    }

    init?(_ d: [String: Any]) {
        guard let format = d["format"] as? String else { return nil }
        self.format = format
        self.duration = (d["duration"] as? NSNumber)?.doubleValue ?? 0
        self.bitrate = (d["bitrate"] as? NSNumber)?.intValue ?? 0
        self.tags = d["tags"] as? [String: String] ?? [:]
        var list: [Stream] = []
        for (index, s) in (d["streams"] as? [[String: Any]] ?? []).enumerated() {
            var stream = Stream(id: index, type: s["type"] as? String ?? "other", codec: s["codec"] as? String ?? "?")
            stream.width = (s["width"] as? NSNumber)?.intValue ?? 0
            stream.height = (s["height"] as? NSNumber)?.intValue ?? 0
            stream.fps = (s["fps"] as? NSNumber)?.doubleValue ?? 0
            stream.sampleRate = (s["sampleRate"] as? NSNumber)?.intValue ?? 0
            stream.channels = (s["channels"] as? NSNumber)?.intValue ?? 0
            stream.bitrate = (s["bitrate"] as? NSNumber)?.intValue ?? 0
            stream.attachedPic = (s["attachedPic"] as? NSNumber)?.boolValue ?? false
            list.append(stream)
        }
        self.streams = list
    }
}
