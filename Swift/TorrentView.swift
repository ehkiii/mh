import SwiftUI
import Observation
import UniformTypeIdentifiers

struct TorrentItem: Identifiable {
    let id: String            // info hash
    let source: String
    var name = "Fetching metadata…"
    var done: Int64 = 0
    var total: Int64 = 0
    var speed: Int64 = 0
    var peers = 0
    var note = ""
    var paused = false
}

@Observable @MainActor
final class TorrentManager {
    var items: [TorrentItem] = []
    var error: String?
    private var polling = false
    private let root = URL.applicationSupportDirectory.appendingPathComponent("Reis/torrents")

    func add(_ source: String, library: Library) {
        error = nil
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let key = try SPTorrent.add(source, directory: root.path)
            if let i = items.firstIndex(where: { $0.id == key }) { items[i].paused = false }
            else { items.insert(TorrentItem(id: key, source: source), at: 0) }
            poll(library)
        } catch { self.error = error.localizedDescription }
    }

    /// Accepts a magnet link, or an http(s) link to a .torrent file.
    func addLink(_ text: String, library: Library) async {
        let link = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if link.hasPrefix("magnet:") { return add(link, library: library) }
        guard let url = URL(string: link), url.scheme?.hasPrefix("http") == true else {
            error = "Paste a magnet link or a link to a .torrent file."
            return
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            addFile(data, library: library)
        } catch { self.error = error.localizedDescription }
    }

    func addFile(_ data: Data, library: Library) {
        let file = URL.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).torrent")
        do {
            try data.write(to: file)
            add(file.path, library: library)
        } catch { self.error = error.localizedDescription }
    }

    func pause(_ id: String) {
        _ = SPTorrent.remove(id)          // partial data stays on disk
        if let i = items.firstIndex(where: { $0.id == id }) { items[i].paused = true }
    }

    func discard(_ id: String) {
        _ = SPTorrent.remove(id)
        items.removeAll { $0.id == id }
        try? FileManager.default.removeItem(at: root.appendingPathComponent(id))
    }

    private func poll(_ library: Library) {
        guard !polling else { return }
        polling = true
        Task {
            while items.contains(where: { !$0.paused }) {
                UIApplication.shared.isIdleTimerDisabled = true
                for item in items where !item.paused { update(item.id, library) }
                try? await Task.sleep(for: .seconds(1))
            }
            polling = false
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func update(_ id: String, _ library: Library) {
        guard let s = SPTorrent.status(id), let i = items.firstIndex(where: { $0.id == id }) else { return }
        if s["metadata"] as? Bool == true { items[i].name = s["name"] as? String ?? items[i].name }
        items[i].done = (s["done"] as? NSNumber)?.int64Value ?? 0
        items[i].total = (s["total"] as? NSNumber)?.int64Value ?? 0
        items[i].speed = (s["speed"] as? NSNumber)?.int64Value ?? 0
        items[i].peers = s["peers"] as? Int ?? 0
        let message = s["error"] as? String ?? ""
        items[i].note = !message.isEmpty ? message : (s["checking"] as? Bool == true ? "Checking files…" : "")
        if s["finished"] as? Bool == true { finish(id, library) }
    }

    /// Stops seeding and moves the files to Downloads, where the Finished tab lists them.
    private func finish(_ id: String, _ library: Library) {
        let fm = FileManager.default
        var moved = 0, failed = 0
        for path in SPTorrent.remove(id) where fm.fileExists(atPath: path) {
            let from = URL(fileURLWithPath: path)
            var to = Py.downloadsDir.appendingPathComponent(from.lastPathComponent)
            var n = 2
            while fm.fileExists(atPath: to.path) {
                to = Py.downloadsDir.appendingPathComponent("\(n) \(from.lastPathComponent)")
                n += 1
            }
            do { try fm.moveItem(at: from, to: to); moved += 1 } catch { failed += 1 }
        }
        items.removeAll { $0.id == id }
        if failed == 0 { try? fm.removeItem(at: root.appendingPathComponent(id)) }
        else { error = "\(failed) files couldn't be moved to Downloads." }
        library.refresh()
        library.unseen += moved
    }
}

struct TorrentView: View {
    @Environment(DownloadManager.self) private var manager
    let torrents: TorrentManager
    @State private var link = ""
    @State private var picking = false

    var body: some View {
        List {
            if !SPTorrent.available {
                Text("libtorrent isn't part of this build.")
            } else {
                Section {
                    TextField("Magnet link or .torrent URL", text: $link)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Download", systemImage: "arrow.down.circle") {
                        let text = link
                        link = ""
                        Task { await torrents.addLink(text, library: manager.library) }
                    }
                    .disabled(link.isEmpty)
                    Button("Open .torrent file", systemImage: "folder") { picking = true }
                    if let error = torrents.error { Text(error).foregroundStyle(.red) }
                } footer: {
                    Text("Keep the app open while downloading. Seeding stops when a download completes. Your IP address is visible to other peers.")
                }
                ForEach(torrents.items) { item in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.name).font(.headline).lineLimit(2)
                        if item.total > 0 { ProgressView(value: Double(item.done), total: Double(item.total)) }
                        Text(detail(item)).font(.caption).foregroundStyle(.secondary)
                        HStack {
                            Button(item.paused ? "Resume" : "Pause") {
                                if item.paused { torrents.add(item.source, library: manager.library) }
                                else { torrents.pause(item.id) }
                            }
                            Button("Delete", role: .destructive) { torrents.discard(item.id) }
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
        .navigationTitle("Torrents")
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: [UTType(filenameExtension: "torrent") ?? .data]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            if let data = try? Data(contentsOf: url) { torrents.addFile(data, library: manager.library) }
        }
    }

    private func detail(_ t: TorrentItem) -> String {
        let f = { (n: Int64) in ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
        if t.paused { return "Paused · \(f(t.done))" }
        if !t.note.isEmpty { return t.note }
        return "\(f(t.done)) of \(f(t.total)) · \(f(t.speed))/s · \(t.peers) peers"
    }
}
