# SealPad

A Seal-style yt-dlp downloader for iPad/iPhone: SwiftUI with Liquid Glass, embedded CPython, and in-app yt-dlp updates.

Untested scaffold: I couldn't run Xcode or the Python iOS toolchain in my sandbox, so the first CI run will probably need a fix or two. Download the `build-log` artifact from the failed run and send me the errors.

## Build with GitHub Actions
1. Push this folder to a GitHub repo (branch `main`).
2. The **Build IPA** workflow runs automatically. You can also run it by hand from the Actions tab.
3. When it finishes, download the **SealPad-ipa** artifact.
4. Tag a commit `v1.0` (`git tag v1.0 && git push --tags`) and the IPA is attached to a GitHub Release too.
5. Install the `.ipa` with AltStore, SideStore or Sideloadly. It's unsigned, and those tools sign it with your Apple ID.

The workflow:
- runs on `macos-26` with the latest stable Xcode (change the label to `macos-latest` if `macos-26` isn't available to you)
- downloads the official python.org iOS XCframework for Python 3.15 (the newest 3.15.x)
- installs yt-dlp, its exact pinned yt-dlp-ejs, and certifi from PyPI, and fails if any native modules sneak in
- generates the Xcode project from `project.yml` with XcodeGen, so there is no `.xcodeproj` to maintain
- builds, zips the app into `SealPad.ipa`, and uploads it

## Build locally (Mac with Xcode 26)
```bash
./scripts/bootstrap.sh     # Python runtime + packages + SealPad.xcodeproj
./scripts/build_ipa.sh     # produces SealPad.ipa
```
Or run only the bootstrap and open `SealPad.xcodeproj` in Xcode to run it on a device.

## Things to change
- **Bundle ID:** `PRODUCT_BUNDLE_IDENTIFIER` and `bundleIdPrefix` in `project.yml`.
- **Python version:** `PY_MINOR` in the workflow (or when running it manually). The Objective-C bridge reads the version from `Python.h`, so nothing else needs to match.

## FFmpeg (merging, MP3 and other conversions, cover art)
iOS apps can't launch the `ffmpeg` program, so the app links FFmpeg's libraries and calls them directly (`ObjC/SPFFmpeg.m`).
- **Build:** CI runs `scripts/build_ffmpeg.sh` before the app build. It compiles a full FFmpeg 7.1.x for iOS arm64 (static libraries, LGPL only, no network) plus LAME for MP3 and libopus. The result is cached, so only the first run is slow (roughly 20 to 40 minutes); if hand-written assembly fails to build it retries without it. Locally, run `./scripts/build_ffmpeg.sh` on a Mac with Xcode, then `./scripts/bootstrap.sh`.
- **Switch it off:** run the workflow by hand and untick "Build FFmpeg into the app". The app builds without it. `Config/Base.xcconfig` only links the libraries if `ffmpeg-ios/ffmpeg.xcconfig` exists.
- **What it does:** merges any video and audio streams (VP9, AV1, H.264 with Opus or AAC) into MP4 or MKV without re-encoding; converts audio to MP3, M4A (AAC), Opus, FLAC or WAV; embeds the thumbnail as cover art (MP4, M4A, MP3) and tags (title, artist, date, link); and powers the FFmpeg tab.
- **Size and licence:** it adds a few MB. FFmpeg and LAME are LGPL; that is fine for a personal build. If you ever share the app, you must also offer the source of the two libraries and a way to relink.
- **Settings > FFmpeg:** cover art and tags on/off, video container (Auto, MP4, MKV), MP3 quality.

## The FFmpeg tab (any file, not just downloads)
Choose a file from **Files**, your **Photos** library, or the app's own **Downloaded** list, then pick a job. Results go to Files › SealPad › Downloads and show up in the Downloaded tab.
- **Video:** re-encode with Apple's hardware H.264 or HEVC encoder (or MPEG-4), choose quality, resolution (never enlarges), frame rate and audio, or keep the video as it is. Optional start and end times cut it exactly. A free-text **video filter** and **audio filter** accept any libavfilter chain, for example `transpose=1`, `hflip`, `eq=brightness=0.1`, `crop=iw:ih-100`, `volume=1.5`, `atempo=1.25`, `loudnorm`. Container: MP4 or MKV.
- **Audio:** convert to MP3, M4A (AAC), Opus, FLAC or WAV, or keep the original audio. Optional channels, sample rate and audio filter. Works on video files too.
- **Container:** move the streams into MP4 or MKV (or M4A, MP3, FLAC for audio files) without re-encoding.
- **Trim:** cut by start and/or end time without re-encoding, which is instant. A video cut begins on the keyframe at or before the start time, so it can start a little early. For a frame-exact cut, set a start and end in the **Video** job, which re-encodes.
- **Merge:** video from one file plus audio from another, into MP4 or MKV.
- **Tags:** edit title, artist, album and year, and set a cover picture (MP4, M4A and MP3 files). Existing tags and cover art are kept.

The build is a full FFmpeg: every built-in decoder, encoder, muxer, demuxer and filter, Apple's hardware encoders, LAME (MP3) and libopus. Not included: x264/x265 (they are GPL), AV1 and VP9 *encoders*, subtitle burning, and the `ffmpeg` command line itself (running arbitrary `ffmpeg ...` commands needs FFmpeg's own command-line program running inside the app, which isn't possible to do safely here). Decoding AV1 needs a hardware decoder FFmpeg can't use in this build, so AV1 input is copied but not re-encoded.

## Layout
- `Swift/`: SwiftUI app, download manager, the FFmpeg tab and the Python call wrapper
- `ObjC/`: the CPython embedding bridge, the FFmpeg engine (`SPFFmpeg.m`) and the bridging header
- `app/bridge.py`: the Python side (info, downloads, events, updater)
- `scripts/`: bootstrap, FFmpeg and IPA build scripts
- `Config/Base.xcconfig`: optional FFmpeg link settings
- `project.yml`: the XcodeGen project spec (Info.plist keys, build settings and the "Process Python libraries" step live here)

Downloads land in **Files › On My iPad › SealPad › Downloads**.

## Known gaps (next steps)
1. **YouTube JS challenges.** yt-dlp needs a JS runtime plus yt-dlp-ejs, and iOS can't spawn Deno or Node. Plan: a custom provider that calls JavaScriptCore through the bridge. Non-YouTube sites work without it.
2. **FFmpeg.** See the FFmpeg section above. If the libraries aren't in a build, the app still works: merging falls back to AVFoundation (H.264 video with AAC audio only) and conversion, MP3 and cover art are switched off.
3. **Background downloads.** The screen is kept awake while downloading because iOS suspends the app otherwise.
4. **Cookies.** Drop a Netscape `cookies.txt` at `Application Support/SealPad/cookies.txt`. A WKWebView login flow can come later.
5. **Updates.** "Check for updates" pulls yt-dlp and its pinned yt-dlp-ejs from PyPI, verifies the SHA-256, and activates it on the next launch. A broken update falls back to the bundled copy.
6. **CI signing.** The IPA is built unsigned (`CODE_SIGNING_ALLOWED=NO`). The "Process Python libraries" step in `project.yml` exports an ad-hoc identity so `install_python` can still sign the Python extension frameworks. Both fixes came from your working repo.
7. **aria2c tab.** The real aria2c can't run on iOS (apps can't launch programs), so `app/segdl.py` is a built-in aria2c-style downloader: it splits a file into ranges, downloads them over 1 to 16 connections at once, resumes interrupted downloads, and retries dropped connections. It handles plain http(s) links only: no torrents, magnet links, metalinks or FTP.
