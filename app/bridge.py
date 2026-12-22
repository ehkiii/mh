"""Python side of Reis.

Every public function takes ONE json string and returns ONE json string,
so the Objective-C bridge stays tiny. Errors come back as {"error": "..."}.
Downloads run in worker threads and push events into a queue that Swift
drains with drain_events().
"""
import hashlib
import json
import os
import queue
import re
import shlex
import sys
import tempfile
import threading
import time
import traceback
import urllib.request
import zipfile

import segdl

_cfg = {}
_events = queue.Queue()
_cancelled = set()


class _UserError(Exception):
    """An error whose message is already written for the user."""


def _friendly_error(e, url):
    if "is not a valid URL" in str(e):
        return (f"yt-dlp couldn't use this link. It received: {url!r}. "
                "Paste the full address starting with https://")
    return f"{type(e).__name__}: {e}"


def _guard(fn):
    def wrapper(arg="{}"):
        try:
            return json.dumps(fn(json.loads(arg or "{}")))
        except _UserError as e:
            return json.dumps({"error": str(e)})
        except Exception as e:  # noqa: BLE001
            traceback.print_exc()
            return json.dumps({"error": f"{type(e).__name__}: {e}"})
    wrapper.__name__ = fn.__name__
    return wrapper


# --------------------------------------------------------------------------
# setup / updated-yt-dlp activation
# --------------------------------------------------------------------------
def _ytdlp_root():
    return os.path.join(_cfg["support"], "ytdlp")


def _activate_updated():
    """Prefer the downloaded yt-dlp over the bundled one, fall back if broken."""
    marker = os.path.join(_ytdlp_root(), "current.txt")
    if not os.path.isfile(marker):
        return
    with open(marker) as f:
        path = os.path.join(_ytdlp_root(), f.read().strip())
    if not os.path.isdir(path):
        return
    sys.path.insert(0, path)
    try:
        import yt_dlp.version  # noqa: F401
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        sys.path.remove(path)
        for name in [m for m in sys.modules if m.split(".")[0] in ("yt_dlp", "yt_dlp_ejs")]:
            del sys.modules[name]


def _version():
    import yt_dlp.version
    return yt_dlp.version.__version__


@_guard
def configure(a):
    _cfg.update(a)  # {"support": ..., "downloads": ...}
    try:  # iOS has no system CA bundle in the usual place
        import certifi
        os.environ.setdefault("SSL_CERT_FILE", certifi.where())
    except ImportError:
        pass
    _activate_updated()
    return {"version": _version()}


@_guard
def version(_a):
    return {"version": _version()}


def _cookiefile():
    p = os.path.join(_cfg["support"], "cookies.txt")
    return p if os.path.isfile(p) else None


# --------------------------------------------------------------------------
# info (for the format picker)
# --------------------------------------------------------------------------
@_guard
def extract_info(a):
    import yt_dlp
    warns = []

    class Log:
        def debug(self, m): pass
        def info(self, m): pass
        def warning(self, m): warns.append(m)
        def error(self, m): warns.append(m)

    opts = {
        "skip_download": True,
        "noplaylist": a.get("noplaylist", True),
        "extract_flat": "in_playlist",
        "logger": Log(),
        # return what was found (even nothing) so the app can explain why
        "ignore_no_formats_error": True,
    }
    if _cookiefile():
        opts["cookiefile"] = _cookiefile()
    url = a["url"].strip()
    try:
        with yt_dlp.YoutubeDL(opts) as ydl:
            info = ydl.sanitize_info(ydl.extract_info(url, download=False))
    except Exception as e:  # noqa: BLE001
        raise _UserError(_friendly_error(e, url)) from e

    formats = []
    for f in info.get("formats") or []:
        if f.get("ext") == "mhtml" or f.get("format_note") == "storyboard":
            continue
        formats.append({
            "id": f["format_id"],
            "ext": f.get("ext"),
            "resolution": f.get("resolution"),
            "height": f.get("height"),
            "vcodec": f.get("vcodec"),
            "acodec": f.get("acodec"),
            "fps": f.get("fps"),
            "filesize": int(f.get("filesize") or f.get("filesize_approx") or 0) or None,
            "tbr": f.get("tbr"),
            "abr": f.get("abr"),
            "note": f.get("format_note"),
            "protocol": f.get("protocol"),
        })
    entries = info.get("entries")
    return {
        "title": info.get("title") or url,
        "uploader": info.get("uploader"),
        "thumbnail": info.get("thumbnail"),
        "duration": info.get("duration"),
        "is_playlist": entries is not None,
        "count": len(list(entries)) if entries is not None else None,
        "formats": formats,
        "warnings": [w[:300] for w in warns[-5:]],
    }


# --------------------------------------------------------------------------
# downloads
# --------------------------------------------------------------------------
def _custom_overrides(arg_string):
    """Turn a yt-dlp CLI string into ydl opts, keeping only what the user set."""
    from yt_dlp import parse_options
    args = shlex.split(arg_string)
    base = parse_options([]).ydl_opts
    given = parse_options(args).ydl_opts
    return {k: v for k, v in given.items() if base.get(k) != v}


def _has(codec):
    return codec not in (None, "none")


def _is_http(f):
    return f.get("protocol") in ("https", "http")


def _muxable_video(f):
    """H.264 video-only in mp4: AVFoundation can merge it with AAC on the device, no re-encode."""
    return (_has(f.get("vcodec")) and not _has(f.get("acodec"))
            and f.get("ext") == "mp4"
            and str(f.get("vcodec")).startswith(("avc1", "h264"))
            and _is_http(f))


def _aac_audio(f):
    return (_has(f.get("acodec")) and not _has(f.get("vcodec"))
            and f.get("ext") == "m4a" and _is_http(f))


def _abr(f):
    return f.get("abr") or f.get("tbr") or 0


def _size(f):
    return f.get("filesize") or f.get("filesize_approx") or None


class _Progress:
    """Overall byte counter for one download (all of its parts) with smoothed speed and ETA.

    A merged video+audio download is two files. yt-dlp reports each file on its own, so its
    own percent/speed/eta restart for the second file. This adds the parts together, uses the
    sizes announced by the format list (so the total is known from the start), and smooths
    the speed so the ETA doesn't jump around.
    """

    def __init__(self, parts):
        self.expect = dict(parts or {})   # format_id -> expected bytes (or None)
        self.sizes = {}                   # part key -> best known size
        self.done = {}                    # part key -> bytes downloaded so far
        self.speed = None                 # smoothed bytes/s
        self._t = None
        self._b = 0

    def feed(self, key, fid, downloaded, exact_total, est_total):
        key = fid or key          # a part is identified by its format id when we have one
        size = exact_total or self.expect.get(fid) or est_total
        if size:
            self.sizes[key] = size
        self.done[key] = downloaded or 0
        got = sum(self.done.values())

        now = time.monotonic()
        if self._t is None:
            self._t, self._b = now, got
        elif now - self._t >= 0.5:
            inst = max(got - self._b, 0) / (now - self._t)
            self.speed = inst if self.speed is None else 0.3 * inst + 0.7 * self.speed
            self._t, self._b = now, got

        # Overall total: real size of parts already seen, announced size of the rest.
        known = dict(self.expect)
        known.update(self.sizes)
        total = max(sum(known.values()), got) if known and all(known.values()) else None

        eta = None
        if total and self.speed and self.speed > 1:
            eta = int((total - got) / self.speed)
        return got, total, self.speed, eta


def _mp4_family(f):
    """Video codecs that can live in an MP4 file."""
    return str(f.get("vcodec") or "").lower().startswith(("avc1", "h264", "hev1", "hvc1", "hevc", "av01"))


def _codec_family(f):
    c = str(f.get("acodec") or "").lower()
    if c.startswith(("mp4a", "aac")):
        return "aac"
    for name in ("mp3", "opus", "vorbis", "flac", "alac"):
        if c.startswith(name):
            return name
    return "pcm" if c.startswith("pcm") else c


_CONVERT_TARGET = {"m4a": "aac", "mp3": "mp3", "flac": "flac", "wav": "wav",
                   "opus": "opus", "vorbis": "vorbis", "alac": "alac"}


def _make_selector(a, stats):
    """Format selector that inspects the real format list first (like -F), then picks.

    Without ffmpeg only things the device can finish itself are chosen:
      * a single file that already has video+audio, or
      * H.264/mp4 video-only + AAC/m4a audio, merged on the device by AVFoundation.
    With ffmpeg ("ffmpeg": true) any video-only stream can be paired with an audio stream,
    and audio can be converted (mp3, m4a, flac, wav).
    Whatever is picked is recorded in `stats` for the worker: merge, container, convert, parts.
    Options (all optional): mode (video|audio), format_id (pinned), max_height, format_height,
    audio_format (m4a|original|mp3|flac|wav), ffmpeg, container (auto|mp4|mkv), mp3_bitrate.
    """
    mode = a.get("mode")
    pinned = a.get("format_id")
    max_h = int(a.get("max_height") or 0)
    target_h = int(a.get("format_height") or 0) or max_h
    audio_pref = a.get("audio_format") or "m4a"
    ffmpeg_on = bool(a.get("ffmpeg"))
    container_pref = a.get("container") or "auto"
    mp3_bitrate = int(a.get("mp3_bitrate") or 192)

    def selector(ctx):
        for key in ("merge", "convert", "container", "fallback"):
            stats.pop(key, None)                     # every playlist item starts clean
        fmts = [f for f in ctx["formats"]
                if f.get("ext") != "mhtml" and f.get("format_note") != "storyboard"]
        combined = [f for f in fmts if _has(f.get("vcodec")) and _has(f.get("acodec")) and _is_http(f)]
        video_only = [f for f in fmts if _has(f.get("vcodec")) and not _has(f.get("acodec"))]
        audio_only = [f for f in fmts if _has(f.get("acodec")) and not _has(f.get("vcodec"))]
        aac_pool = [f for f in audio_only if _aac_audio(f)]
        stats.update(total=len(fmts), combined=len(combined), video_only=len(video_only),
                     audio_only=len(audio_only), aac=len(aac_pool),
                     muxable=len([f for f in video_only if _muxable_video(f)]))
        best_aac = max(aac_pool, key=_abr) if aac_pool else None
        web_audio = [f for f in audio_only if _is_http(f)]
        best_any = max(web_audio, key=_abr) if web_audio else None

        def audio_for(v):
            """Which audio stream goes with this video-only stream (None = can't be merged)."""
            if not ffmpeg_on:
                return best_aac if _muxable_video(v) else None
            if not _is_http(v):
                return None
            if _mp4_family(v) and best_aac:
                return best_aac                      # AAC + H.264/AV1 -> a normal MP4
            if container_pref == "mp4":
                return best_aac
            return best_any or best_aac

        def pair(v, au):
            if ffmpeg_on:
                ok_mp4 = _mp4_family(v) and _codec_family(au) == "aac"
                container = "mkv" if container_pref == "mkv" or not ok_mp4 else "mp4"
            else:
                container = "mp4"
            stats["merge"] = True
            stats["container"] = container
            stats["parts"] = {v["format_id"]: _size(v), au["format_id"]: _size(au)}
            return {
                "format_id": f'{v["format_id"]}+{au["format_id"]}',
                "ext": container,
                "requested_formats": [v, au],
                "protocol": f'{v.get("protocol", "https")}+{au.get("protocol", "https")}',
            }

        def set_convert(f):
            target = _CONVERT_TARGET.get(audio_pref)
            if ffmpeg_on and target and _codec_family(f) != target:
                stats["convert"] = {"to": target, "bitrate": mp3_bitrate}

        # A format the user picked by hand
        if pinned:
            f = next((x for x in fmts if x["format_id"] == pinned), None)
            if f is not None:
                if _has(f.get("vcodec")) and not _has(f.get("acodec")):
                    au = audio_for(f)
                    if au:
                        yield pair(f, au)
                        return
                stats["parts"] = {f["format_id"]: _size(f)}
                if not _has(f.get("vcodec")) and _has(f.get("acodec")):
                    set_convert(f)
                yield f
                return
            # The id picked in the preview isn't offered this time (the list can differ between
            # two requests): fall back to the best match of the same kind and height.
            stats["fallback"] = True

        if mode == "audio":
            if ffmpeg_on and audio_pref in ("mp3", "flac", "wav", "opus", "vorbis", "alac"):
                pool = audio_only
            elif audio_pref == "m4a":
                pool = aac_pool or audio_only
            else:
                pool = audio_only
            if pool:
                best = max(pool, key=_abr)
                stats["parts"] = {best["format_id"]: _size(best)}
                set_convert(best)
                yield best
            return

        # Video: best of {combined files, video-only streams we can pair with audio}
        pool_all = list(combined) + [f for f in video_only if audio_for(f)]
        if not pool_all:
            return
        if ffmpeg_on and container_pref == "mp4":
            mp4_ok = [f for f in pool_all if _mp4_family(f)]
            pool_all = mp4_ok or pool_all
        within = [f for f in pool_all if not target_h or (f.get("height") or 0) <= target_h]
        if ffmpeg_on:
            # prefer codecs that play everywhere (H.264/AV1 in MP4), then the tallest picture
            def key(f): return (_mp4_family(f), f.get("height") or 0, _has(f.get("acodec")), f.get("tbr") or 0)
        else:
            def key(f): return (f.get("height") or 0, _has(f.get("acodec")), f.get("tbr") or 0)
        if within:
            best = max(within, key=key)
        else:  # everything is above the requested height: take the smallest
            best = min(pool_all, key=lambda f: f.get("height") or 0)
        if _has(best.get("acodec")):
            stats["parts"] = {best["format_id"]: _size(best)}
            yield best
        else:
            yield pair(best, audio_for(best))

    return selector


def _tags(info):
    """Metadata worth writing into the file."""
    year = str(info.get("release_year") or (info.get("release_date") or info.get("upload_date") or "")[:4] or "")
    tags = {
        "title": info.get("track") or info.get("title"),
        "artist": info.get("artist") or info.get("uploader") or info.get("channel"),
        "album": info.get("album") or info.get("playlist_title"),
        "date": year,
        "comment": info.get("webpage_url"),
    }
    return {k: str(v) for k, v in tags.items() if v}


def _best_thumbnail(info):
    """A JPEG/PNG thumbnail URL if there is one (the app converts anything else itself)."""
    thumbs = [t for t in info.get("thumbnails") or [] if t.get("url")]
    pictures = [t for t in thumbs if re.search(r"\.(jpe?g|png)(\?|$)", t["url"], re.I)]
    if pictures:
        return max(pictures, key=lambda t: (t.get("preference") or 0, t.get("height") or 0))["url"]
    return info.get("thumbnail")


def _no_format_message(stats, warns):
    total = stats.get("total", 0)
    msg = (f"No format this app can save. yt-dlp found {total} formats "
           f"({stats.get('combined', 0)} video+audio, {stats.get('video_only', 0)} video-only "
           f"[{stats.get('muxable', 0)} H.264/mp4], {stats.get('audio_only', 0)} audio-only "
           f"[{stats.get('aac', 0)} AAC/m4a]). ")
    if total == 0:
        msg += ("Zero formats usually means the site's JavaScript challenge wasn't solved "
                "(YouTube needs a JS runtime). ")
    else:
        msg += ("Without ffmpeg only video+audio files, or H.264 video with AAC audio "
                "(merged on the device), can be saved. ")
    msg += "Tap Formats to see what exists."
    if warns:
        msg += " yt-dlp said: " + " | ".join(w[:160] for w in warns[-3:])
    return msg


def _jobs(groups):
    """What the app still has to do with each downloaded item: merge, convert or just tag."""
    jobs = []
    for g in groups:
        files, plan, roles = g["files"], g["plan"], g["roles"]
        if not files:
            continue
        common = {"meta": _tags(g["info"]), "thumbnail": _best_thumbnail(g["info"])}
        if plan.get("merge") and len(files) >= 2:
            video = next((f for f in files if roles.get(f) == "video"), files[0])
            audio = next((f for f in files if roles.get(f) == "audio"), files[-1])
            jobs.append({"kind": "merge", "files": [video, audio],
                         "container": plan.get("container") or "mp4", **common})
        elif plan.get("convert"):
            jobs.append({"kind": "convert", "files": [files[0]], "to": plan["convert"]["to"],
                         "bitrate": plan["convert"].get("bitrate", 192), **common})
        else:
            jobs.extend({"kind": "tag", "files": [f], **common} for f in files)
    return jobs


_TRANSIENT = re.compile(
    r"HTTP Error (?:403|408|429|5\d\d)|timed out|timeout|connection|unable to download|"
    r"incompleteread|remote end closed|reset by peer|ssl|eof occurred", re.I)


def _download_worker(job, opts, stats):
    import yt_dlp
    jid = job["id"]
    files = []
    warns = []
    errors = []

    def emit(**kw):
        _events.put({"id": jid, **kw})

    tracker = {"scope": None, "p": None}   # one _Progress per playlist item
    last_emit = [0.0]
    groups = []                            # one entry per downloaded item (several for playlists)

    def hook(d):
        if jid in _cancelled:
            raise yt_dlp.utils.DownloadCancelled("cancelled")
        info = d.get("info_dict") or {}

        scope = info.get("playlist_index")
        if tracker["p"] is None or scope != tracker["scope"]:
            tracker["scope"] = scope
            tracker["p"] = _Progress(stats.get("parts"))
            # the selector has just run for this item: remember what it decided
            groups.append({"files": [], "roles": {}, "info": info,
                           "plan": {"merge": stats.get("merge"), "container": stats.get("container"),
                                    "convert": stats.get("convert")}})
        if d["status"] == "finished" and d["filename"] not in files:
            files.append(d["filename"])
            vcodec_, acodec_ = info.get("vcodec"), info.get("acodec")
            groups[-1]["files"].append(d["filename"])
            groups[-1]["roles"][d["filename"]] = (
                "audio" if _has(acodec_) and not _has(vcodec_)
                else "video" if _has(vcodec_) and not _has(acodec_) else "both")
        fid = info.get("format_id")
        got, total, speed, eta = tracker["p"].feed(
            fid or d.get("filename") or "?", fid,
            d.get("downloaded_bytes"), d.get("total_bytes"), d.get("total_bytes_estimate"))

        # yt-dlp reports on every chunk; the UI only needs ~5 updates a second
        now = time.monotonic()
        if d["status"] != "finished" and now - last_emit[0] < 0.2:
            return
        last_emit[0] = now

        vcodec, acodec = info.get("vcodec"), info.get("acodec")
        part = ("audio" if _has(acodec) and not _has(vcodec)
                else "video" if _has(vcodec) and not _has(acodec) else None)
        emit(type="progress", status=d["status"], title=info.get("title"),
             downloaded=got, total=total, speed=speed, eta=eta, part=part,
             item=scope, items=info.get("n_entries"))

    class Log:
        # yt-dlp's normal output ("[youtube] Extracting URL", "[download] Destination: ...") goes to the log view only
        def debug(self, m): emit(type="logline", text=str(m))
        def info(self, m): emit(type="logline", text=str(m))
        def warning(self, m):
            warns.append(m)
            emit(type="log", text=m)
        def error(self, m):
            errors.append(m)
            warns.append(m)
            emit(type="log", text=m)

    # "only_download" is the yt-dlp CLI default. Without it, asking for two formats to be merged
    # aborts with "ffmpeg is not installed"; with it yt-dlp just downloads both files separately
    # and the app merges them on the device. Errors then come back as a return code + logger.error,
    # so they are turned back into exceptions below.
    opts = dict(opts, progress_hooks=[hook], logger=Log(), noprogress=True,
                ignoreerrors="only_download")
    for attempt in (1, 2):
        files.clear()
        errors.clear()
        stats.clear()
        groups.clear()
        tracker["p"] = None
        try:
            with yt_dlp.YoutubeDL(opts) as ydl:
                ret = ydl.download([job["url"]])
            if jid in _cancelled:
                raise RuntimeError("cancelled")
            if ret and not files:
                raise RuntimeError(" | ".join(errors[-2:]) or "yt-dlp reported an error")
            if stats.get("merge") and len(files) < 2:
                raise RuntimeError("Only one of the two streams (video, audio) was downloaded. "
                                   + " | ".join(errors[-2:]))
            emit(type="done", files=files, merge=bool(stats.get("merge")), jobs=_jobs(groups))
            return
        except Exception as e:  # noqa: BLE001
            if jid in _cancelled:
                emit(type="cancelled")
                return
            traceback.print_exc()
            # A flaky connection or a one-off 403: try once more from scratch (partial files resume).
            if attempt == 1 and not files and _TRANSIENT.search(str(e)):
                emit(type="log", text="Connection problem, trying once more…")
                time.sleep(1.5)
                continue
            text = f"{type(e).__name__}: {e}"
            if "Requested format is not available" in str(e) or "No video formats found" in str(e):
                text = _no_format_message(stats, warns)
            elif "is not a valid URL" in str(e):
                text = _friendly_error(e, job["url"])
            elif warns and not errors:
                text += " | " + " | ".join(w[:160] for w in warns[-2:])
            emit(type="error", text=text)
            return


@_guard
def start_download(a):
    out = _cfg["downloads"]
    a["url"] = a["url"].strip()
    stats = {}
    opts = {
        # Looks at the real format list first, then picks (see _make_selector)
        "format": _make_selector(a, stats),
        "outtmpl": os.path.join(out, "%(title).150B [%(id)s].%(ext)s"),
        "noplaylist": bool(a.get("noplaylist", False)),
        "concurrent_fragment_downloads": 4,
        "restrictfilenames": False,
        "windowsfilenames": True,
    }
    if _cookiefile():
        opts["cookiefile"] = _cookiefile()
    if a.get("custom_args", "").strip():
        opts.update(_custom_overrides(a["custom_args"]))
    threading.Thread(target=_download_worker, args=(a, opts, stats), daemon=True).start()
    return {"started": True}


_fast_parts = {}     # job id -> temporary files of an aria2c-style download


def _fast_worker(job):
    jid = job["id"]

    def emit(**kw):
        _events.put({"id": jid, **kw})

    try:
        path = segdl.download(
            job["url"], _cfg["downloads"], connections=job["connections"], emit=emit,
            is_cancelled=lambda: jid in _cancelled, new_progress=_Progress,
            on_part=lambda paths: _fast_parts.__setitem__(jid, paths))
        _fast_parts.pop(jid, None)
        emit(type="done", files=[path], merge=False)
    except segdl.Cancelled:
        _fast_parts.pop(jid, None)
        emit(type="cancelled")
    except Exception as e:  # noqa: BLE001
        traceback.print_exc()
        text = str(e) if isinstance(e, segdl.DownloadFailed) else f"{type(e).__name__}: {e}"
        emit(type="error", text=text)


@_guard
def start_fast(a):
    """Plain file link, downloaded over several connections at once (aria2c style)."""
    job = {"id": a["id"], "url": a["url"].strip(), "connections": int(a.get("connections") or 8)}
    threading.Thread(target=_fast_worker, args=(job,), daemon=True).start()
    return {"started": True}


@_guard
def fast_discard(a):
    """Delete the half-downloaded file of a failed aria2c-style job."""
    segdl.discard(*_fast_parts.pop(a["id"], []))
    return {"ok": True}


@_guard
def cancel(a):
    _cancelled.add(a["id"])
    return {"ok": True}


@_guard
def drain_events(_a):
    events = []
    while True:
        try:
            events.append(_events.get_nowait())
        except queue.Empty:
            return {"events": events}


# --------------------------------------------------------------------------
# updater: pulls yt-dlp + its pinned yt-dlp-ejs from PyPI, verifies SHA-256
# --------------------------------------------------------------------------
def _pypi(name, version=None):
    path = f"{name}/{version}/json" if version else f"{name}/json"
    with urllib.request.urlopen(f"https://pypi.org/pypi/{path}", timeout=30) as r:
        return json.load(r)


def _install_wheel(meta, dest):
    wheel = next(u for u in meta["urls"]
                 if u["packagetype"] == "bdist_wheel" and u["filename"].endswith("none-any.whl"))
    fd, tmp = tempfile.mkstemp(suffix=".whl")
    os.close(fd)
    h = hashlib.sha256()
    with urllib.request.urlopen(wheel["url"], timeout=120) as r, open(tmp, "wb") as f:
        while chunk := r.read(1 << 16):
            h.update(chunk)
            f.write(chunk)
    if h.hexdigest() != wheel["digests"]["sha256"]:
        os.remove(tmp)
        raise RuntimeError(f"checksum mismatch for {wheel['filename']}")
    with zipfile.ZipFile(tmp) as z:
        z.extractall(dest)
        meta_txt = next((z.read(n).decode() for n in z.namelist()
                         if n.endswith(".dist-info/METADATA")), "")
    os.remove(tmp)
    return meta_txt


@_guard
def update(_a):
    current = _version()
    meta = _pypi("yt-dlp")
    latest = meta["info"]["version"]
    root = _ytdlp_root()
    dest = os.path.join(root, latest)

    if latest == current:
        return {"up_to_date": True, "version": current}
    if os.path.isdir(dest):
        return {"installed": latest, "previous": current, "restart_required": True}

    os.makedirs(root, exist_ok=True)
    tmp_dest = dest + ".part"
    if os.path.isdir(tmp_dest):
        import shutil
        shutil.rmtree(tmp_dest)

    metadata = _install_wheel(meta, tmp_dest)
    # Each yt-dlp release pins one exact yt-dlp-ejs version; install that one.
    m = re.search(r"Requires-Dist:\s*yt-dlp-ejs\s*\(?==\s*([\w.]+)", metadata)
    if m:
        _install_wheel(_pypi("yt-dlp-ejs", m.group(1)), tmp_dest)

    os.rename(tmp_dest, dest)
    with open(os.path.join(root, "current.txt"), "w") as f:
        f.write(latest)

    # keep the newest two installs, delete the rest
    import shutil
    olds = sorted(d for d in os.listdir(root)
                  if os.path.isdir(os.path.join(root, d)) and not d.endswith(".part"))
    for d in olds[:-2]:
        shutil.rmtree(os.path.join(root, d), ignore_errors=True)

    return {"installed": latest, "previous": current, "restart_required": True}
