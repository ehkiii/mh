import SwiftUI
import PhotosUI
import UniformTypeIdentifiers

/// A toolbox for any video or audio file: convert and compress video, convert audio, trim, merge, edit tags.
struct FFmpegToolView: View {
    @Environment(DownloadManager.self) private var manager
    @State private var model = FFmpegToolModel()
    @State private var picker: PickerRequest?
    @State private var photoItem: PhotosPickerItem?
    @State private var showDownloaded = false
    @State private var showLog = false

    private enum ImportTarget { case main, second, cover }

    private struct PickerRequest: Identifiable {
        let id = UUID()
        let target: ImportTarget
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                if FFmpegTool.isAvailable {
                    content
                } else {
                    ContentUnavailableView("FFmpeg isn't part of this build",
                                           systemImage: "wand.and.rays",
                                           description: Text("Build the app with FFmpeg to use this tab (see SETUP.md)."))
                }
            }
            .padding()
        }
        .background(AppBackground())
        .navigationTitle("FFmpeg")
        .sheet(item: $picker) { request in
            DocumentPicker(
                types: request.target == .cover ? [.image] : DocumentPicker.mediaTypes,
                onPick: { url in
                    switch request.target {
                    case .main: model.pickInput(url, temporary: true)
                    case .second, .cover: model.pickSecond(url, temporary: true)
                    }
                    picker = nil
                },
                onCancel: { picker = nil })
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showDownloaded) { downloadedSheet }
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            Task {
                await model.pickPhoto(item)
                photoItem = nil
            }
        }
        .onChange(of: model.job) { _, job in
            switch job {
            case .merge:
                if !["mp4", "mkv", "mov"].contains(model.container) { model.container = "mp4" }
            case .container:
                if !model.containerChoices.contains(model.container) { model.container = model.containerChoices.first ?? "mp4" }
            default:
                break
            }
        }
        .onChange(of: model.videoCodec) { _, codec in
            if !codec.containers.contains(model.videoContainer) { model.videoContainer = codec.containers.first ?? .mp4 }
        }
    }

    @ViewBuilder private var content: some View {
        Group {
            VStack(spacing: 14) {
                fileCard
                if model.input != nil {
                    jobPicker
                    optionsCard
                    runCard
                }
            }
        }
    }

    // MARK: the file

    private var fileCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let input = model.input {
                Text(input.lastPathComponent).font(.headline).lineLimit(2)
                infoLines
                optionTitle("Choose another file")
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "wand.and.rays").font(.largeTitle)
                    Text("Pick a video or audio file").font(.headline)
                    Text("Convert and compress video, convert audio, trim, merge, change the container or edit tags.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
            }
            sourceButtons
            if let error = model.loadError {
                Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
            }
        }
        .glassCard()
    }

    private var sourceButtons: some View {
        HStack(spacing: 10) {
            Button {
                picker = PickerRequest(target: .main)
            } label: {
                Label("Files", systemImage: "folder").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)

            PhotosPicker(selection: $photoItem, matching: .videos) {
                Label("Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)

            Button {
                manager.library.refresh()
                showDownloaded = true
            } label: {
                Label("Finished", systemImage: "checkmark.circle").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
        .controlSize(.large)
    }

    private var downloadedSheet: some View {
        NavigationStack {
            Group {
                if manager.library.files.isEmpty {
                    ContentUnavailableView("Nothing finished yet", systemImage: "tray")
                } else {
                    List(manager.library.files) { file in
                        Button {
                            model.pickInput(file.url)
                            showDownloaded = false
                        } label: {
                            DownloadedRow(file: file, editing: true)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Choose a finished file")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Close", systemImage: "xmark") { showDownloaded = false }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder private var infoLines: some View {
        if let p = model.probe {
            Text([p.containerName,
                  FFmpegToolModel.clock(p.duration),
                  ByteCountFormatter.string(fromByteCount: p.size, countStyle: .file)].joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(p.streams.filter { ($0.type == "video" || $0.type == "audio") && !$0.attachedPic }) { stream in
                Label(stream.summary, systemImage: stream.type == "video" ? "film" : "waveform")
                    .font(.caption)
            }
            if p.hasCover {
                Label("Has cover art", systemImage: "photo").font(.caption)
            }
        } else if let error = model.probeError {
            Label(error, systemImage: "exclamationmark.triangle.fill").font(.footnote).foregroundStyle(.red)
        } else {
            ProgressView().controlSize(.small)
        }
    }

    // MARK: what to do

    private var jobPicker: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                ForEach(FFmpegToolModel.Job.allCases) { chip($0) }
            }
            .padding(.horizontal, 2)
        }
    }

    @ViewBuilder private func chip(_ job: FFmpegToolModel.Job) -> some View {
        if model.job == job {
            Button { model.job = job } label: { Label(job.rawValue, systemImage: job.symbol) }
                .buttonStyle(.glassProminent)
        } else {
            Button { model.job = job } label: { Label(job.rawValue, systemImage: job.symbol) }
                .buttonStyle(.glass)
        }
    }

    private var optionsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.job {
            case .video: videoOptions
            case .audio: audioOptions
            case .container: containerOptions
            case .trim: trimOptions
            case .merge: mergeOptions
            case .tags: tagOptions
            }
        }
        .transaction { $0.animation = nil }         // changing an option must not animate the whole card around
        .glassCard()
    }

    @ViewBuilder private var videoOptions: some View {
        optionTitle("Cut (optional)")
        HStack(alignment: .top, spacing: 12) {
            timeField("Start", placeholder: "0:00", text: $model.startText)
            timeField("End", placeholder: model.probe.map { FFmpegToolModel.clock($0.duration) } ?? "end",
                      text: $model.endText)
        }

        optionTitle("Video format")
        Picker("Video format", selection: $model.videoCodec) {
            ForEach(model.availableVideoCodecs) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).stableMenu()

        if model.videoCodec.isAnimation {
            gifControls
        } else if model.videoCodec != .copy {
            qualityControls
            optionTitle("Resolution (never enlarges)")
            Picker("Resolution", selection: $model.videoHeight) {
                ForEach(VideoHeight.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).stableMenu()
            optionTitle("Frame rate")
            Picker("Frame rate", selection: $model.videoFPS) {
                Text("As is").tag(0)
                ForEach([60, 50, 30, 25, 24, 15, 10], id: \.self) { Text("\($0) fps").tag($0) }
            }
            .pickerStyle(.menu).stableMenu()
            filterField("Video filter (optional)", text: $model.videoFilterText,
                        hint: "e.g. transpose=1  ·  hflip  ·  eq=brightness=0.1  ·  crop=iw:ih-100  ·  hue=s=0")
        }

        if !model.videoCodec.isAnimation {
            optionTitle("Audio")
            Picker("Audio", selection: $model.videoAudio) {
                ForEach(model.availableVideoAudio) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).stableMenu()
            if model.videoAudio != .remove && model.videoAudio != .copy {
                Picker("Audio quality", selection: $model.bitrate) {
                    ForEach([64, 96, 128, 160, 192, 256, 320], id: \.self) { Text("\($0) kbps").tag($0) }
                }
                .pickerStyle(.menu).stableMenu()
            }
            if model.videoAudio != .remove {
                filterField("Audio filter (optional)", text: $model.audioFilterText,
                            hint: "e.g. volume=1.5  ·  atempo=1.25  ·  loudnorm")
            }
        }

        optionTitle("Save as")
        Picker("File type", selection: $model.videoContainer) {
            ForEach(model.videoCodec.containers) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).stableMenu()

        if let size = model.estimatedSize {
            note("Estimated size ≈ " + ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                 + " (a guess from the bitrate; the real size varies).")
        }
        note("H.264 and HEVC (hardware) use the iPad's video engine and are fast. x264, x265, AV1, VP9, ProRes and the older codecs run on the processor and take longer. A filter needs that stream re-encoded.")
    }

    @ViewBuilder private var qualityControls: some View {
        switch model.videoCodec.rate {
        case .bitrate:
            optionTitle("Quality")
            qualityPicker
            numberField("Or set a bitrate in kbps (optional)", text: $model.customBitrateText,
                        hint: "overrides the quality above, e.g. 4000")
        case .crf:
            optionTitle("Quality")
            qualityPicker
            numberField("Or set a CRF value (optional)", text: $model.customCRFText,
                        hint: "lower is better and bigger, 0 to 63, e.g. 30 (x264 about 23, x265 about 28)")
        case .proresProfile:
            optionTitle("ProRes profile")
            Picker("ProRes profile", selection: $model.proresProfile) {
                ForEach(ProResProfile.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu).stableMenu()
        case .jpegQuality:
            optionTitle("Quality")
            qualityPicker
        case .none:
            note("Lossless: no quality setting. The file is large.")
        }
    }

    private var qualityPicker: some View {
        Picker("Quality", selection: $model.encodeQuality) {
            ForEach(EncodeQuality.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).stableMenu()
    }

    @ViewBuilder private var gifControls: some View {
        optionTitle("Width")
        Picker("Width", selection: $model.gifWidth) {
            Text("Original").tag(0)
            ForEach([240, 320, 480, 640, 800], id: \.self) { Text("\($0) px").tag($0) }
        }
        .pickerStyle(.menu).stableMenu()
        optionTitle("Frames per second")
        Picker("Frames per second", selection: $model.gifFPS) {
            ForEach([8, 10, 15, 20, 25], id: \.self) { Text("\($0)").tag($0) }
        }
        .pickerStyle(.segmented)
        filterField("Video filter (optional)", text: $model.videoFilterText,
                    hint: "applied before the picture is made, e.g. crop=iw:ih-100  ·  hflip")
        if model.videoCodec == .webp { optionTitle("Quality"); qualityPicker }
        note("Animated pictures have no sound and get big quickly: use a short cut, a smaller width and fewer frames per second. WebP is the smallest, GIF works everywhere.")
    }

    @ViewBuilder private var audioOptions: some View {
        optionTitle("Save audio as")
        Picker("Format", selection: $model.audioTarget) {
            ForEach(model.availableAudioTargets) { Text($0.title).tag($0) }
        }
        .pickerStyle(.menu).stableMenu()
        if model.audioTarget.isLossy {
            optionTitle("Quality")
            Picker("Quality", selection: $model.bitrate) {
                ForEach([64, 96, 128, 160, 192, 256, 320, 448], id: \.self) { Text("\($0) kbps").tag($0) }
            }
            .pickerStyle(.menu).stableMenu()
        }
        if model.audioTarget != .original {
            optionTitle("Channels")
            Picker("Channels", selection: $model.channels) {
                Text("As is").tag(0)
                Text("Mono").tag(1)
                Text("Stereo").tag(2)
            }
            .pickerStyle(.segmented)
            optionTitle("Sample rate")
            Picker("Sample rate", selection: $model.sampleRate) {
                Text("As is").tag(0)
                Text("22.05 kHz").tag(22050)
                Text("32 kHz").tag(32000)
                Text("44.1 kHz").tag(44100)
                Text("48 kHz").tag(48000)
            }
            .pickerStyle(.menu).stableMenu()
            filterField("Audio filter (optional)", text: $model.audioFilterText,
                        hint: "e.g. volume=1.5  ·  atempo=1.25  ·  loudnorm  ·  highpass=f=200")
        }
        note("Works on video files too: the picture is dropped and only the sound is kept. Tags and cover art carry over where the format allows. Not every format takes every bitrate or sample rate; the nearest valid one is used.")
    }

    @ViewBuilder private var containerOptions: some View {
        optionTitle("Save as")
        Picker("File type", selection: $model.container) {
            ForEach(model.containerChoices, id: \.self) { Text($0.uppercased()).tag($0) }
        }
        .pickerStyle(.menu).stableMenu()
        note("Moves the streams into another file type without re-encoding, so it is quick and lossless. Some codecs don't fit some file types (for example WebM only takes VP8, VP9, AV1, Vorbis and Opus); you'll get a message if so.")
    }

    @ViewBuilder private var trimOptions: some View {
        HStack(alignment: .top, spacing: 12) {
            timeField("Start", placeholder: "0:00", text: $model.startText)
            timeField("End", placeholder: model.probe.map { FFmpegToolModel.clock($0.duration) } ?? "end",
                      text: $model.endText)
        }
        note("Cuts without re-encoding. Times look like 90, 1:30 or 0:01:30.5. A video cut begins on the keyframe at or before your start time, so it can start a little early. For a frame-exact cut, use the Video tab with a start and end instead (it re-encodes).")
    }

    @ViewBuilder private var mergeOptions: some View {
        optionTitle("Second file")
        Button {
            picker = PickerRequest(target: .second)
        } label: {
            Label(model.second?.lastPathComponent ?? "Choose the second file", systemImage: "plus.rectangle.on.folder")
        }
        .buttonStyle(.bordered)
        optionTitle("Save as")
        Picker("File type", selection: $model.container) {
            Text("MP4").tag("mp4")
            Text("MKV").tag("mkv")
            Text("MOV").tag("mov")
        }
        .pickerStyle(.segmented)
        note("Takes the first video and the first audio found across the two files, for example a silent video plus a separate soundtrack. Nothing is re-encoded.")
    }

    @ViewBuilder private var tagOptions: some View {
        textField("Title", text: $model.title)
        textField("Artist", text: $model.artist)
        textField("Album", text: $model.album)
        textField("Year", text: $model.date)
        optionTitle("Cover picture")
        Button {
            picker = PickerRequest(target: .cover)
        } label: {
            Label(model.second?.lastPathComponent ?? "Choose a picture (optional)", systemImage: "photo")
        }
        .buttonStyle(.bordered)
        note("Writes a copy with these tags and keeps everything else. Cover art works in MP4, M4A and MP3 files. Fields left empty keep their current value.")
    }

    // MARK: run

    private var runCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch model.state {
            case .idle, .failed:
                if case .failed(let message) = model.state {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                if let problem = model.problem {
                    Text(problem).font(.footnote).foregroundStyle(.secondary)
                }
                Button {
                    model.run(library: manager.library)
                } label: {
                    Label("Start", systemImage: "play.fill").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .disabled(model.problem != nil)
            case .running:
                GlassProgressBar(value: model.progress)
                HStack {
                    Text("\(Int(model.progress * 100))%").monospacedDigit()
                    Spacer()
                    Button("Cancel", role: .destructive) { model.cancel() }
                        .buttonStyle(.bordered)
                }
            case .done(let name):
                Label("Saved \(name)", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text("It's in the Finished tab and in Files › Reis › Downloads.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    if let url = model.outputURL { ShareLink(item: url) }
                    Spacer()
                    Button("Do something else") { model.state = .idle }
                        .buttonStyle(.bordered)
                }
            }

            if !model.log.isEmpty {
                DisclosureGroup(isExpanded: $showLog) {
                    LogView(lines: model.log).padding(.top, 6)
                } label: {
                    Label("Log (\(model.log.count) lines)", systemImage: "text.alignleft").font(.caption)
                }
                .font(.caption)
                .tint(.secondary)
            }
        }
        .glassCard()
    }

    // MARK: small pieces

    private func optionTitle(_ text: String) -> some View {
        Text(text).font(.subheadline.bold())
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
    }

    private func textField(_ title: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            optionTitle(title)
            TextField(title, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func filterField(_ title: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            optionTitle(title)
            TextField("none", text: text)
                .textFieldStyle(.roundedBorder)
                .font(.system(.body, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Text(hint).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func numberField(_ title: String, text: Binding<String>, hint: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            optionTitle(title)
            TextField("auto", text: text)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)
            Text(hint).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func timeField(_ title: String, placeholder: String, text: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            optionTitle(title)
            TextField(placeholder, text: text)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
        }
    }
}
