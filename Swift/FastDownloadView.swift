import SwiftUI

/// Download any file from a link over several connections at once (aria2c style).
struct FastDownloadView: View {
    @Environment(DownloadManager.self) private var manager
    @AppStorage("fastConnections") private var connections = 8
    @State private var urlText = ""
    @State private var invalidLink = false

    private static let choices = [1, 2, 4, 8, 16]

    private var trimmed: String { urlText.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var queue: [DownloadItem] { manager.items.filter { $0.kind == .aria2 } }

    var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                inputArea

                GlassEffectContainer(spacing: 14) {
                    VStack(spacing: 14) {
                        if queue.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "bolt.circle").font(.largeTitle)
                                Text("No active downloads").font(.headline)
                                Text("Paste a link to any file: a zip, PDF, video, disk image…")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity)
                            .glassCard()
                        }
                        ForEach(queue) { DownloadRow(item: $0) }
                    }
                }
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("aria2c")
        .onChange(of: urlText) { _, _ in invalidLink = false }
    }

    private var inputArea: some View {
        GlassEffectContainer(spacing: 14) {
            VStack(spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "link").foregroundStyle(.secondary)
                    TextField("Paste a file link", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .submitLabel(.go)
                        .onSubmit(start)
                    Button("Paste", systemImage: "doc.on.clipboard") {
                        urlText = UIPasteboard.general.string ?? urlText
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .glassEffect(.regular.interactive(), in: .capsule)

                if invalidLink {
                    Label("That doesn't look like a link. Paste the full address (https://…).",
                          systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Connections").font(.subheadline.bold())
                        Spacer()
                        Text("\(connections) at once").font(.subheadline).foregroundStyle(.secondary)
                    }
                    Picker("Connections", selection: $connections) {
                        ForEach(Self.choices, id: \.self) { Text("\($0)").tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Text("The file is cut into parts that download at the same time, like aria2c -x. "
                         + "More helps on fast servers that allow it; some servers limit or block it. "
                         + "This is a built-in aria2c-style downloader: the real aria2c program can't run on iOS.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 4)

                Button {
                    start()
                } label: {
                    Label("Download", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.glassProminent)
                .controlSize(.large)
                .disabled(trimmed.isEmpty)
            }
        }
    }

    private func start() {
        guard !trimmed.isEmpty else { return }
        guard let link = LinkParser.normalize(trimmed) else {
            invalidLink = true
            return
        }
        invalidLink = false
        manager.startFast(url: link, connections: connections)
        urlText = ""
    }
}
