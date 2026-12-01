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

    /// Merge, convert or tag. See SPFFmpeg.h for what each argument does.
    static func run(inputs: [URL], output: URL, audioEncoder: String? = nil, bitrate: Int = 0,
                    cover: URL? = nil, metadata: [String: String] = [:],
                    cancel: CancelFlag, progress: @escaping @Sendable (Double) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try SPFFmpeg.processInputs(inputs.map(\.path),
                                               output: output.path,
                                               audioEncoder: audioEncoder,
                                               bitrate: bitrate,
                                               cover: cover?.path,
                                               metadata: metadata,
                                               progress: { fraction in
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
}
