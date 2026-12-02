import Foundation

/// A cancel flag that the FFmpeg thread and the UI can both touch safely.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() {
        lock.lock(); value = true; lock.unlock()
    }

    var isSet: Bool {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}

/// Swift face of the in-process FFmpeg (ObjC/SPFFmpeg.m).
enum FFmpegTool {
    static var isAvailable: Bool { SPFFmpeg.isAvailable }
    static var version: String { SPFFmpeg.versionString }
    static var canMakeMP3: Bool { SPFFmpeg.hasEncoder("libmp3lame") }

    /// Merge, convert, trim or tag. See SPFFmpeg.h for what each argument does.
    static func run(inputs: [URL], output: URL, audioEncoder: String? = nil, bitrate: Int = 0,
                    cover: URL? = nil, metadata: [String: String] = [:],
                    copyMetadata: Bool = false, dropVideo: Bool = false, dropAudio: Bool = false,
                    start: Double = 0, end: Double = 0, sampleRate: Int = 0, channels: Int = 0,
                    cancel: CancelFlag, progress: @escaping @Sendable (Double) -> Void) async throws {
        var job: [String: Any] = [
            "inputs": inputs.map(\.path),
            "output": output.path,
            "bitrate": bitrate,
            "metadata": metadata,
            "copyMetadata": copyMetadata,
            "dropVideo": dropVideo,
            "dropAudio": dropAudio,
            "start": start,
            "end": end,
            "sampleRate": sampleRate,
            "channels": channels,
        ]
        if let audioEncoder { job["audioEncoder"] = audioEncoder }
        if let cover { job["cover"] = cover.path }
        let request = job

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try SPFFmpeg.runJob(request, progress: { fraction in
                        progress(fraction)
                        return !cancel.isSet            // returning false cancels
                    })
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// What is inside a file.
    static func probe(_ url: URL) async throws -> MediaProbe {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<MediaProbe, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let info = try SPFFmpeg.probeFile(url.path)
                    if let probe = MediaProbe(info) {
                        continuation.resume(returning: probe)
                    } else {
                        continuation.resume(throwing: NSError(domain: "SealPad", code: 2, userInfo: [
                            NSLocalizedDescriptionKey: "Couldn't read this file's details"]))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
