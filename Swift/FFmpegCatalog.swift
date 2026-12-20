import Foundation

// What the FFmpeg tab can offer: output file types, video codecs, audio formats and quality levels.
// Anything that depends on an encoder checks `FFmpegTool.has(...)`, so a build without (say) AV1 simply hides it.

/// An output file type for video.
enum VideoContainer: String, CaseIterable, Identifiable {
    case mp4, mkv, mov, webm, avi, ts, mpg, flv, gif
    case ogv, wmv, apng, webp
    case threegp = "3gp"

    var id: String { rawValue }
    var ext: String { rawValue }
    var title: String {
        switch self {
        case .mp4: "MP4"
        case .mkv: "MKV"
        case .mov: "MOV"
        case .webm: "WebM"
        case .avi: "AVI"
        case .ts: "MPEG-TS (.ts)"
        case .mpg: "MPEG (.mpg)"
        case .flv: "FLV"
        case .gif: "GIF"
        case .ogv: "Ogg Video (.ogv)"
        case .wmv: "WMV (Windows Media)"
        case .apng: "Animated PNG"
        case .webp: "Animated WebP"
        case .threegp: "3GP (old phones)"
        }
    }

    /// An audio encoder that always fits this container (nil: no sound, as in GIF).
    var defaultAudioEncoder: String? {
        switch self {
        case .mp4, .mkv, .mov, .ts, .flv: "aac"
        case .webm: FFmpegTool.has("libopus") ? "libopus" : "vorbis"
        case .avi: FFmpegTool.has("libmp3lame") ? "libmp3lame" : "aac"
        case .mpg: "mp2"
        case .ogv: FFmpegTool.has("libvorbis") ? "libvorbis" : FFmpegTool.has("libopus") ? "libopus" : "vorbis"
        case .wmv: "wmav2"
        case .threegp: FFmpegTool.has("libopencore_amrnb") ? "libopencore_amrnb" : "aac"
        case .gif, .apng, .webp: nil
        }
    }
}

enum RateControl {
    case bitrate          // target bitrate in kbit/s
    case crf              // constant quality: lower number = better picture
    case proresProfile    // ProRes flavours
    case jpegQuality      // MJPEG quality
    case none             // lossless or nothing to set
}

enum VideoCodec: String, CaseIterable, Identifiable {
    case h264, hevc, x264, x265, av1, vp9, vp8, theora, mpeg4, mpeg2, mpeg1, flv1, wmv2
    case prores, ffv1, huffyuv, utvideo, mjpeg, gif, apng, webp, copy

    var id: String { rawValue }

    var encoder: String? {
        switch self {
        case .h264: "h264_videotoolbox"
        case .hevc: "hevc_videotoolbox"
        case .x264: "libx264"
        case .x265: "libx265"
        case .av1: "libsvtav1"
        case .vp9: "libvpx-vp9"
        case .vp8: "libvpx"
        case .theora: "libtheora"
        case .mpeg4: "mpeg4"
        case .mpeg2: "mpeg2video"
        case .mpeg1: "mpeg1video"
        case .flv1: "flv"
        case .wmv2: "wmv2"
        case .prores: "prores_ks"
        case .ffv1: "ffv1"
        case .huffyuv: "ffvhuff"
        case .utvideo: "utvideo"
        case .mjpeg: "mjpeg"
        case .gif: "gif"
        case .apng: "apng"
        case .webp: "libwebp_anim"
        case .copy: nil
        }
    }

    var title: String {
        switch self {
        case .h264: "H.264 (hardware, plays everywhere)"
        case .hevc: "HEVC / H.265 (hardware, smaller)"
        case .x264: "H.264 x264 (processor, best quality per size)"
        case .x265: "HEVC x265 (processor, smallest, slow)"
        case .av1: "AV1 (smallest, slow to encode)"
        case .vp9: "VP9 (for WebM, smaller than H.264)"
        case .vp8: "VP8 (older WebM)"
        case .theora: "Theora (Ogg video)"
        case .mpeg4: "MPEG-4 (old, very compatible)"
        case .mpeg2: "MPEG-2 (DVD style)"
        case .mpeg1: "MPEG-1 (Video CD)"
        case .flv1: "Sorenson H.263 (old Flash video)"
        case .wmv2: "Windows Media Video 8 (WMV2)"
        case .prores: "Apple ProRes (editing, huge files)"
        case .ffv1: "FFV1 (lossless)"
        case .huffyuv: "FFVHuff (lossless, fast)"
        case .utvideo: "Ut Video (lossless, fast)"
        case .mjpeg: "Motion JPEG (every frame a picture)"
        case .gif: "Animated GIF"
        case .apng: "Animated PNG (lossless, sharp)"
        case .webp: "Animated WebP (smaller than GIF)"
        case .copy: "Keep the video as it is"
        }
    }

    /// Output file types this codec can go into.
    var containers: [VideoContainer] {
        switch self {
        case .h264: [.mp4, .mkv, .mov, .ts, .flv, .avi]
        case .hevc, .x265: [.mp4, .mkv, .mov, .ts]
        case .x264: [.mp4, .mkv, .mov, .ts, .flv, .avi]
        case .av1: [.mp4, .mkv, .webm]
        case .vp9: [.webm, .mkv, .mp4]
        case .vp8: [.webm, .mkv]
        case .theora: [.ogv, .mkv]
        case .mpeg4: [.mp4, .mkv, .mov, .avi, .threegp]
        case .mpeg2: [.mpg, .ts, .mkv, .mov, .avi]
        case .mpeg1: [.mpg, .mkv, .avi]
        case .flv1: [.flv, .avi]
        case .wmv2: [.wmv, .avi]
        case .prores: [.mov, .mkv]
        case .ffv1: [.mkv, .avi]
        case .huffyuv: [.avi, .mkv, .mov]
        case .utvideo: [.mkv, .avi]
        case .mjpeg: [.avi, .mov, .mkv]
        case .gif: [.gif]
        case .apng: [.apng]
        case .webp: [.webp]
        case .copy: [.mp4, .mkv, .mov, .webm, .avi, .ts, .mpg, .flv, .ogv, .wmv, .threegp]
        }
    }

    var rate: RateControl {
        switch self {
        case .h264, .hevc, .vp8, .theora, .mpeg4, .mpeg2, .mpeg1, .flv1, .wmv2: .bitrate
        case .av1, .vp9, .x264, .x265: .crf
        case .prores: .proresProfile
        case .mjpeg: .jpegQuality
        case .ffv1, .huffyuv, .utvideo, .gif, .apng, .webp, .copy: .none
        }
    }

    /// Short silent loops (GIF, APNG, WebP) get their own size / frame rate controls and never carry sound.
    var isAnimation: Bool { self == .gif || self == .apng || self == .webp }

    var isAvailable: Bool {
        guard let encoder else { return true }
        return FFmpegTool.has(encoder)
    }
}

/// How hard to squeeze: bitrate-based codecs scale the size with this, constant-quality codecs map it to a CRF value.
enum EncodeQuality: String, CaseIterable, Identifiable {
    case tiny, small, balanced, high, max

    var id: String { rawValue }
    var title: String {
        switch self {
        case .tiny: "Smallest"
        case .small: "Small"
        case .balanced: "Balanced"
        case .high: "High"
        case .max: "Maximum"
        }
    }
    var factor: Double {
        switch self {
        case .tiny: 0.4
        case .small: 0.6
        case .balanced: 1.0
        case .high: 1.6
        case .max: 2.5
        }
    }
    var vp9CRF: Int {
        switch self {
        case .tiny: 42
        case .small: 37
        case .balanced: 33
        case .high: 28
        case .max: 22
        }
    }
    var av1CRF: Int {
        switch self {
        case .tiny: 46
        case .small: 40
        case .balanced: 35
        case .high: 30
        case .max: 24
        }
    }
    /// x264 and x265 use different CRF scales (x265's 28 looks like x264's 23).
    var x264CRF: Int {
        switch self {
        case .tiny: 32
        case .small: 28
        case .balanced: 23
        case .high: 19
        case .max: 15
        }
    }
    var x265CRF: Int {
        switch self {
        case .tiny: 36
        case .small: 31
        case .balanced: 28
        case .high: 23
        case .max: 18
        }
    }
    /// libwebp quality, 0 to 100 (higher is better).
    var webpQuality: Int {
        switch self {
        case .tiny: 40
        case .small: 55
        case .balanced: 70
        case .high: 85
        case .max: 95
        }
    }
    /// MJPEG quality scale: 2 is best, 31 worst.
    var jpegQ: Int {
        switch self {
        case .tiny: 12
        case .small: 8
        case .balanced: 5
        case .high: 3
        case .max: 2
        }
    }
}

enum ProResProfile: String, CaseIterable, Identifiable {
    case proxy, lt, standard, hq, p4444, xq

    var id: String { rawValue }
    var option: String {
        switch self {
        case .proxy: "proxy"
        case .lt: "lt"
        case .standard: "standard"
        case .hq: "hq"
        case .p4444: "4444"
        case .xq: "4444xq"
        }
    }
    var title: String {
        switch self {
        case .proxy: "Proxy (smallest)"
        case .lt: "LT"
        case .standard: "Standard (422)"
        case .hq: "HQ (422)"
        case .p4444: "4444"
        case .xq: "4444 XQ (largest)"
        }
    }
    var pixelFormat: String { self == .p4444 || self == .xq ? "yuv444p10le" : "" }
}

enum VideoHeight: Int, CaseIterable, Identifiable {
    case original = 0, p2160 = 2160, p1440 = 1440, p1080 = 1080, p720 = 720
    case p576 = 576, p480 = 480, p360 = 360, p240 = 240, p144 = 144

    var id: Int { rawValue }
    var title: String { self == .original ? "Original size" : "\(rawValue)p" }
}

/// What to do with the sound when re-encoding video.
enum VideoAudio: String, CaseIterable, Identifiable {
    case auto, aac, mp3, opus, vorbis, ac3, eac3, mp2, wma, flac, copy, remove

    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: "Automatic (fits the file type)"
        case .aac: "AAC"
        case .mp3: "MP3"
        case .opus: "Opus"
        case .vorbis: "Vorbis"
        case .ac3: "AC-3 (Dolby Digital)"
        case .eac3: "E-AC-3 (Dolby Digital Plus)"
        case .mp2: "MP2 (MPEG audio, DVD/TV)"
        case .wma: "WMA (Windows Media Audio)"
        case .flac: "FLAC (lossless)"
        case .copy: "Keep as it is"
        case .remove: "No sound"
        }
    }
    var encoder: String? {
        switch self {
        case .aac: "aac"
        case .mp3: "libmp3lame"
        case .opus: "libopus"
        case .vorbis: FFmpegTool.has("libvorbis") ? "libvorbis" : "vorbis"
        case .ac3: "ac3"
        case .eac3: "eac3"
        case .mp2: FFmpegTool.has("libtwolame") ? "libtwolame" : "mp2"
        case .wma: "wmav2"
        case .flac: "flac"
        default: nil
        }
    }
    var isAvailable: Bool { encoder.map { FFmpegTool.has($0) } ?? true }
}

/// Audio-only output formats.
enum AudioTarget: String, CaseIterable, Identifiable {
    case mp3, m4a, opus, vorbis, flac, alac, wav16, wav24, wav32f, aiff, ac3, eac3, mp2, wma, wavpack, tta, speex, amr, original

    var id: String { rawValue }
    var title: String {
        switch self {
        case .mp3: "MP3"
        case .m4a: "M4A (AAC)"
        case .opus: "Opus (.opus)"
        case .vorbis: "Ogg Vorbis (.ogg)"
        case .flac: "FLAC (lossless)"
        case .alac: "Apple Lossless (.m4a)"
        case .wav16: "WAV 16-bit"
        case .wav24: "WAV 24-bit"
        case .wav32f: "WAV 32-bit float"
        case .aiff: "AIFF 16-bit"
        case .ac3: "AC-3 (Dolby Digital)"
        case .eac3: "E-AC-3 (Dolby Digital Plus)"
        case .mp2: "MP2 (MPEG audio)"
        case .wma: "WMA (Windows Media Audio)"
        case .wavpack: "WavPack (lossless, .wv)"
        case .tta: "TTA (lossless, .tta)"
        case .speex: "Speex (speech, .spx)"
        case .amr: "AMR-NB (phone voice, .amr)"
        case .original: "Original (no re-encoding)"
        }
    }
    var encoder: String? {
        switch self {
        case .mp3: "libmp3lame"
        case .m4a: "aac"
        case .opus: "libopus"
        case .vorbis: FFmpegTool.has("libvorbis") ? "libvorbis" : "vorbis"
        case .flac: "flac"
        case .alac: "alac"
        case .wav16: "pcm_s16le"
        case .wav24: "pcm_s24le"
        case .wav32f: "pcm_f32le"
        case .aiff: "pcm_s16be"
        case .ac3: "ac3"
        case .eac3: "eac3"
        case .mp2: FFmpegTool.has("libtwolame") ? "libtwolame" : "mp2"
        case .wma: "wmav2"
        case .wavpack: "wavpack"
        case .tta: "tta"
        case .speex: "libspeex"
        case .amr: "libopencore_amrnb"
        case .original: nil
        }
    }
    var ext: String {
        switch self {
        case .mp3: "mp3"
        case .m4a, .alac: "m4a"
        case .opus: "opus"
        case .vorbis: "ogg"
        case .flac: "flac"
        case .wav16, .wav24, .wav32f: "wav"
        case .aiff: "aiff"
        case .ac3: "ac3"
        case .eac3: "eac3"
        case .mp2: "mp2"
        case .wma: "wma"
        case .wavpack: "wv"
        case .tta: "tta"
        case .speex: "spx"
        case .amr: "amr"
        case .original: ""
        }
    }
    var suffix: String {
        switch self {
        case .m4a: "M4A"
        case .alac: "ALAC"
        case .wav16: "WAV"
        case .wav24: "WAV 24-bit"
        case .wav32f: "WAV float"
        case .original: "audio"
        default: title.components(separatedBy: " ").first ?? title
        }
    }
    var isLossy: Bool { [.mp3, .m4a, .opus, .vorbis, .ac3, .eac3, .mp2, .wma].contains(self) }   // Speex and AMR have no bitrate menu
    var isAvailable: Bool { encoder.map { FFmpegTool.has($0) } ?? true }
}
