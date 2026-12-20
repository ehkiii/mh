import Foundation

/// What still has to be done with a finished download (decided by yt-dlp's side in bridge.py).
struct PostJob {
    enum Kind: String { case merge, convert, tag }

    var kind: Kind
    var files: [String]          // merge: [video, audio]; otherwise one file
    var container: String?       // merge: "mp4" or "mkv"
    var convertTo: String?       // convert: "mp3", "aac", "flac" or "wav"
    var bitrate: Int
    var meta: [String: String]
    var thumbnail: String?

    init?(_ dict: [String: Any]) {
        guard let raw = dict["kind"] as? String, let kind = Kind(rawValue: raw),
              let files = dict["files"] as? [String], !files.isEmpty else { return nil }
        if kind == .merge && files.count < 2 { return nil }
        self.kind = kind
        self.files = files
        self.container = dict["container"] as? String
        self.convertTo = dict["to"] as? String
        self.bitrate = dict["bitrate"] as? Int ?? 192
        self.meta = dict["meta"] as? [String: String] ?? [:]
        self.thumbnail = dict["thumbnail"] as? String
    }
}
