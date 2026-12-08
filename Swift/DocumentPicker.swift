import SwiftUI
import UniformTypeIdentifiers

/// The system file picker, in "import a copy" mode: the chosen file is copied into the app, so it can always be
/// opened (no permission problems with iCloud or other providers) and nothing is left half-selected.
struct DocumentPicker: UIViewControllerRepresentable {
    let types: [UTType]
    let onPick: (URL) -> Void
    let onCancel: () -> Void

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onPick: onPick, onCancel: onCancel) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        let onCancel: () -> Void

        init(onPick: @escaping (URL) -> Void, onCancel: @escaping () -> Void) {
            self.onPick = onPick
            self.onCancel = onCancel
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first { onPick(url) } else { onCancel() }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { onCancel() }
    }

    /// Everything we might want to open. `.item` already covers all files; the rest is a safety net, and the
    /// extension list makes sure types iOS doesn't know by name (mkv, webm, opus…) are never greyed out.
    static var mediaTypes: [UTType] {
        var types: [UTType] = [.item, .data, .movie, .video, .audiovisualContent, .audio,
                               .mpeg4Movie, .quickTimeMovie, .mp3, .mpeg4Audio, .wav, .aiff]
        for ext in ["mkv", "webm", "opus", "ogg", "oga", "flac", "m4a", "m4v", "3gp", "flv", "wmv", "wma",
                    "ts", "mts", "m2ts", "avi", "aac", "ac3", "amr", "mka", "caf"] {
            if let type = UTType(filenameExtension: ext) { types.append(type) }
        }
        return types
    }
}
