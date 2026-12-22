# Reis

A Seal-style yt-dlp downloader for iPad/iPhone: SwiftUI with Liquid Glass, embedded CPython, and in-app yt-dlp updates.

Untested scaffold: I couldn't run Xcode or the Python iOS toolchain in my sandbox, so the first CI run will probably need a fix or two. Download the `build-log` artifact from the failed run and send me the errors.

## Build with GitHub Actions
1. Push this folder to a GitHub repo (branch `main`).
2. The **Build IPA** workflow runs automatically. You can also run it by hand from the Actions tab.
3. When it finishes, download the **Reis-ipa** artifact.
4. Tag a commit `v1.0` (`git tag v1.0 && git push --tags`) and the IPA is attached to a GitHub Release too.
5. Install the `.ipa` with AltStore, SideStore or Sideloadly. It's unsigned, and those tools sign it with your Apple ID.

The workflow:
- runs on `macos-26` with the latest stable Xcode (change the label to `macos-latest` if `macos-26` isn't available to you)
- downloads the official python.org iOS XCframework for Python 3.15 (the newest 3.15.x)
- installs yt-dlp, its exact pinned yt-dlp-ejs, and certifi from PyPI, and fails if any native modules sneak in
- generates the Xcode project from `project.yml` with XcodeGen, so there is no `.xcodeproj` to maintain
- builds, zips the app into `Reis.ipa`, and uploads it

## Build locally (Mac with Xcode 26)
```bash
./scripts/bootstrap.sh     # Python runtime + packages + Reis.xcodeproj
./scripts/build_ipa.sh     # produces Reis.ipa
```
Or run only the bootstrap and open `Reis.xcodeproj` in Xcode to run it on a device.

## Things to change
- **Bundle ID:** `PRODUCT_BUNDLE_IDENTIFIER` and `bundleIdPrefix` in `project.yml`.
- **Python version:** `PY_MINOR` in the workflow (or when running it manually). The Objective-C bridge reads the version from `Python.h`, so nothing else needs to match.

## FFmpeg (merging, MP3 and other conversions, cover art)
iOS apps can't launch the `ffmpeg` program, so the app links FFmpeg's libraries and calls them directly (`ObjC/SPFFmpeg.m`).
- **Build:** CI runs `scripts/build_ffmpeg.sh` before the app build. It compiles a full FFmpeg 7.1.x for iOS arm64 (static libraries, no network) plus extra codec libraries: LAME (MP3), libopus, libvorbis, Speex, TwoLAME (MP2), OpenCORE AMR, libvpx (VP8/VP9), SVT-AV1 (AV1 encoding), dav1d (AV1 decoding), libtheora, libwebp, OpenJPEG (JPEG 2000) and, by default, x264 and x265. The result is cached (the cache key is the script's hash, so changing the script rebuilds it), so only the first run is slow (expect roughly 40 to 70 minutes with everything). Each library is built on its own: if one fails, the rest still work and that codec just isn't listed. If FFmpeg itself fails with all of them it retries with fewer (first without hand-written assembly, then with only the original set, then with only MP3 and Opus). Locally, run `./scripts/build_ffmpeg.sh` on a Mac with Xcode (it installs cmake, meson, ninja and pkgconf with Homebrew if missing), then `./scripts/bootstrap.sh`.
- **Switch it off:** run the workflow by hand and untick "Build FFmpeg into the app". The app builds without it. `Config/Base.xcconfig` only links the libraries if `ffmpeg-ios/ffmpeg.xcconfig` exists.
- **What it does:** merges any video and audio streams (VP9, AV1, H.264 with Opus or AAC) into MP4 or MKV without re-encoding; converts audio to MP3, M4A (AAC), Opus, FLAC or WAV; embeds the thumbnail as cover art (MP4, M4A, MP3) and tags (title, artist, date, link); and powers the FFmpeg tab.
- **Size and licence:** it adds a few MB. With x264/x265 the build is GPL (FFmpeg and those two are GPL; the rest are LGPL, BSD or similar). That is fine for a personal sideloaded build. If you ever share the app, you must offer the source and a way to relink, or build LGPL-only with `FFMPEG_GPL=0` (that leaves out x264 and x265; hardware H.264/HEVC still work).
- **Settings > FFmpeg:** cover art and tags on/off, video container (Auto, MP4, MKV), MP3 quality.

## The FFmpeg tab (any file, not just downloads)
Choose a file from **Files**, your **Photos** library, or the app's own **Downloaded** list, then pick a job. Results go to Files › Reis › Downloads and show up in the Downloaded tab.
- **Video:** re-encode into one of these formats (the list only shows what your build contains):
  H.264 and HEVC (Apple's hardware encoders, fast), AV1 (SVT-AV1) and VP9/VP8 (libvpx), MPEG-4, MPEG-2, Apple ProRes (Proxy to 4444 XQ), FFV1 (lossless), Motion JPEG, animated GIF (with a proper colour palette), or keep the video as it is.
  Quality: five levels (Smallest to Maximum) for bitrate-based codecs, mapped to a CRF value for AV1 and VP9, plus your own bitrate in kbps or CRF number. Resolution up to 2160p and down to 144p (never enlarges), frame rate 10 to 60, optional start and end time for an exact cut, and a free-text **video filter** and **audio filter** that accept any libavfilter chain, for example `transpose=1`, `hflip`, `eq=brightness=0.1`, `crop=iw:ih-100`, `volume=1.5`, `atempo=1.25`, `loudnorm`.
  Save as: MP4, MKV, MOV, WebM, AVI, MPEG-TS, MPEG (.mpg), FLV or GIF, limited to the file types the chosen codec fits. The audio codec is picked to fit the file type (or choose AAC, MP3, Opus, Vorbis, AC-3, keep it, or remove it).
- **Audio:** convert to MP3, M4A (AAC), Opus, Ogg Vorbis, FLAC, Apple Lossless, WAV (16 or 24-bit), AIFF or AC-3, or keep the original audio. Bitrate from 64 to 448 kbps, mono or stereo, sample rate, and an optional audio filter. Works on video files too.
- **Container:** move the streams into another file type without re-encoding: MP4, MKV, MOV, WebM, AVI, TS, MPG, FLV for video; M4A, MP3, FLAC, Opus, Ogg, AC-3, WAV, AIFF for audio, depending on the codec inside.
- **Trim:** cut by start and/or end time without re-encoding, which is instant. A video cut begins on the keyframe at or before the start time, so it can start a little early. For a frame-exact cut, set a start and end in the **Video** job, which re-encodes.
- **Merge:** video from one file plus audio from another, into MP4 or MKV.
- **Tags:** edit title, artist, album and year, and set a cover picture (MP4, M4A and MP3 files). Existing tags and cover art are kept.

The build is a full FFmpeg: every built-in decoder, encoder, muxer, demuxer and filter, Apple's hardware encoders, plus the extra libraries listed above. What the FFmpeg tab can write:
- **Video:** H.264 and HEVC (hardware), x264 and x265 (software, best compression), AV1, VP9, VP8, Theora, MPEG-4, MPEG-2, MPEG-1, Sorenson H.263 (FLV), WMV2, ProRes, FFV1, FFVHuff, Ut Video, Motion JPEG, and animated GIF, APNG and WebP. File types: MP4, MKV, MOV, WebM, AVI, TS, MPG, FLV, Ogg Video, WMV, 3GP.
- **Audio:** MP3, AAC (M4A), Opus, Vorbis (libvorbis when built), FLAC, ALAC, WAV (16, 24 and 32-bit float), AIFF, AC-3, E-AC-3, MP2, WMA, WavPack, TTA, Speex and AMR-NB.
- **Reading:** anything FFmpeg can decode, including AV1 (via dav1d), so AV1 files can now be re-encoded.
- Software HEVC (x265) is tagged `hvc1` in MP4/MOV so Apple players accept it.
Not included: subtitle burning, JPEG XL, libaom, fdk-aac and the `ffmpeg` command line itself (running arbitrary `ffmpeg ...` commands needs FFmpeg's own command-line program running inside the app, which isn't possible to do safely here).

## Checking the FFmpeg engine without a phone
`bash tests/engine/run.sh` (Mac or Linux with a C compiler and python3) compiles the real engine code from `ObjC/SPFFmpeg.m` against a mock of FFmpeg's API and runs it under AddressSanitizer: merging, trimming, re-encoding with filters, GIF palettes, error messages and cancelling. It cannot check FFmpeg's real function signatures or real codecs, so a first CI build can still fail to compile or link.

## Torrents
The Torrents tab uses libtorrent (magnet links, .torrent files and URLs). CI builds it with `scripts/build_libtorrent.sh`; locally, run that before `bootstrap.sh`. The queue is not saved across app restarts: add the same link again to resume.

## Layout
- `Swift/`: SwiftUI app, download manager, the FFmpeg tab and the Python call wrapper
- `ObjC/`: the CPython embedding bridge, the FFmpeg engine (`SPFFmpeg.m`) and the bridging header
- `app/bridge.py`: the Python side (info, downloads, events, updater)
- `scripts/`: bootstrap, FFmpeg and IPA build scripts
- `tests/engine/`: the mock-based test of the FFmpeg engine
- `Config/Base.xcconfig`: optional FFmpeg link settings
- `project.yml`: the XcodeGen project spec (Info.plist keys, build settings and the "Process Python libraries" step live here)

Downloads land in **Files › On My iPad › Reis › Downloads**.

## Known gaps (next steps)
1. **YouTube JS challenges.** yt-dlp needs a JS runtime plus yt-dlp-ejs, and iOS can't spawn Deno or Node. Plan: a custom provider that calls JavaScriptCore through the bridge. Non-YouTube sites work without it.
2. **FFmpeg.** See the FFmpeg section above. If the libraries aren't in a build, the app still works: merging falls back to AVFoundation (H.264 video with AAC audio only) and conversion, MP3 and cover art are switched off.
3. **Background downloads.** The screen is kept awake while downloading because iOS suspends the app otherwise.
4. **Cookies.** Drop a Netscape `cookies.txt` at `Application Support/Reis/cookies.txt`. A WKWebView login flow can come later.
5. **Updates.** "Check for updates" pulls yt-dlp and its pinned yt-dlp-ejs from PyPI, verifies the SHA-256, and activates it on the next launch. A broken update falls back to the bundled copy.
6. **CI signing.** The IPA is built unsigned (`CODE_SIGNING_ALLOWED=NO`). The "Process Python libraries" step in `project.yml` exports an ad-hoc identity so `install_python` can still sign the Python extension frameworks. Both fixes came from your working repo.
7. **aria2c tab.** The real aria2c can't run on iOS (apps can't launch programs), so `app/segdl.py` is a built-in aria2c-style downloader: it splits a file into ranges, downloads them over 1 to 16 connections at once, resumes interrupted downloads, and retries dropped connections. It handles plain http(s) links only: no torrents, magnet links, metalinks or FTP.
