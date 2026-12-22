"""Segmented, multi-connection HTTP downloader in the spirit of `aria2c -x N -s N -c`.

The real aria2c can't run on iOS (apps can't launch programs), so this does the same job in
Python: ask the server for the file size, cut the file into ranges, download the ranges over
several connections at once, and write every piece straight to its place in the file.
Interrupted downloads resume at chunk granularity.
"""
import http.client
import json
import os
import queue
import re
import ssl
import threading
import time
import urllib.parse

MAX_CONNECTIONS = 16          # aria2c's own per-server limit
MIN_CHUNK = 1 << 20           # 1 MiB
MAX_CHUNK = 32 << 20          # 32 MiB
READ_SIZE = 256 << 10
RETRIES = 5
MAX_REDIRECTS = 8
USER_AGENT = ("Mozilla/5.0 (iPad; CPU OS 26_0 like Mac OS X) AppleWebKit/605.1.15 "
              "(KHTML, like Gecko) Mobile/15E148")


class Cancelled(Exception):
    pass


class DownloadFailed(Exception):
    """Message is written for the user."""


class _Retry(Exception):
    pass


_CTX = None


def _ssl_context():
    global _CTX
    if _CTX is None:
        ctx = ssl.create_default_context()
        try:  # iOS has no system CA bundle in the usual place
            import certifi
            ctx.load_verify_locations(certifi.where())
        except Exception:  # noqa: BLE001
            pass
        _CTX = ctx
    return _CTX


def _connect(parts, timeout=30):
    if parts.scheme == "https":
        return http.client.HTTPSConnection(parts.hostname, parts.port, timeout=timeout,
                                           context=_ssl_context())
    if parts.scheme == "http":
        return http.client.HTTPConnection(parts.hostname, parts.port, timeout=timeout)
    raise DownloadFailed(f"Unsupported link type {parts.scheme or '(none)'}:// "
                         "(only http and https work)")


def _target(parts):
    return (parts.path or "/") + (("?" + parts.query) if parts.query else "")


# ---------------------------------------------------------------- names

def _name_from(content_disposition, url):
    if content_disposition:
        m = re.search(r"filename\*\s*=\s*([^']*)'[^']*'([^;]+)", content_disposition, re.I)
        if m:
            try:
                return urllib.parse.unquote(m.group(2).strip(), encoding=m.group(1) or "utf-8")
            except LookupError:
                pass
        m = (re.search(r'filename\s*=\s*"([^"]+)"', content_disposition, re.I)
             or re.search(r"filename\s*=\s*([^;]+)", content_disposition, re.I))
        if m:
            return m.group(1).strip()
    name = urllib.parse.unquote(os.path.basename(urllib.parse.urlsplit(url).path))
    return name or "download"


def _safe_name(name):
    name = re.sub(r'[\x00-\x1f/\\:*?"<>|]', "_", name).strip().strip(".")
    if not name:
        name = "download"
    if len(name) > 180:
        base, ext = os.path.splitext(name)
        name = base[:170] + ext[:10]
    return name


def _unique(out_dir, name):
    base, ext = os.path.splitext(name)
    candidate, n = name, 0
    while os.path.exists(os.path.join(out_dir, candidate)):
        n += 1
        candidate = f"{base} ({n}){ext}"
    return candidate


# ---------------------------------------------------------------- probing

def probe(url, headers, timeout=30):
    """Follow redirects and learn size, range support and file name.

    A 1-byte ranged GET answers all of that at once and also works on servers that reject HEAD.
    """
    current = url
    for _ in range(MAX_REDIRECTS + 1):
        parts = urllib.parse.urlsplit(current)
        if not parts.hostname:
            raise DownloadFailed(f"That doesn't look like a download link: {current!r}")
        conn = _connect(parts, timeout)
        try:
            conn.request("GET", _target(parts), headers=dict(headers, Range="bytes=0-0"))
            resp = conn.getresponse()
            status = resp.status
            if status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                if not loc:
                    raise DownloadFailed(f"The server redirected (HTTP {status}) without saying where")
                current = urllib.parse.urljoin(current, loc)
                continue
            if status == 416:                       # empty file
                size, ranges = 0, False
            elif status == 206:
                m = re.match(r"\s*bytes\s+\d+-\d+/(\d+|\*)", resp.getheader("Content-Range") or "")
                size = int(m.group(1)) if m and m.group(1).isdigit() else None
                ranges = size is not None
            elif status == 200:                     # Range ignored
                cl = resp.getheader("Content-Length")
                size = int(cl) if cl and cl.isdigit() else None
                ranges = False
            else:
                raise DownloadFailed(f"The server answered HTTP {status} {resp.reason}")
            return {
                "url": current,
                "size": size,
                "ranges": ranges,
                "name": _name_from(resp.getheader("Content-Disposition"), current),
                "etag": resp.getheader("ETag"),
            }
        except (OSError, http.client.HTTPException) as e:
            raise DownloadFailed(f"Couldn't reach the server: {e}") from e
        finally:
            conn.close()
    raise DownloadFailed("Too many redirects")


# ---------------------------------------------------------------- resume bookkeeping

def _find_resume(out_dir, name, url, info):
    part = os.path.join(out_dir, name + ".part")
    try:
        with open(part + ".json") as f:
            meta = json.load(f)
        if (meta.get("url") == url and meta.get("size") == info["size"]
                and meta.get("etag") == info["etag"] and os.path.getsize(part) == info["size"]):
            return meta
    except (OSError, ValueError):
        pass
    return None


def _save_meta(path, meta):
    tmp = path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(meta, f)
    os.replace(tmp, path)


def discard(*paths):
    for p in paths:
        for q in (p, p + ".tmp"):
            try:
                os.remove(q)
            except OSError:
                pass


# ---------------------------------------------------------------- the download itself

class _State:
    def __init__(self, url, headers, fd, is_cancelled):
        self.url = url
        self.headers = headers
        self.fd = fd
        self.stop = threading.Event()
        self._cancelled = is_cancelled
        self.lock = threading.Lock()
        self.downloaded = 0

    def should_stop(self):
        return self.stop.is_set() or self._cancelled()

    def add(self, n):
        with self.lock:
            self.downloaded += n


def _close(holder):
    conn = holder.get("conn")
    holder["conn"] = None
    if conn is not None:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _fetch_range(state, holder, start, end):
    """Download bytes start..end (inclusive) into the file, retrying and resuming mid-range."""
    pos, attempt, redirects = start, 0, 0
    while pos <= end:
        if state.should_stop():
            raise Cancelled()
        try:
            parts = urllib.parse.urlsplit(state.url)
            if holder.get("conn") is None:
                holder["conn"] = _connect(parts, 30)
            conn = holder["conn"]
            conn.request("GET", _target(parts), headers=dict(state.headers, Range=f"bytes={pos}-{end}"))
            resp = conn.getresponse()
            status = resp.status
            if status in (301, 302, 303, 307, 308):
                loc = resp.getheader("Location")
                resp.read()
                redirects += 1
                if not loc or redirects > MAX_REDIRECTS:
                    raise DownloadFailed("Too many redirects")
                state.url = urllib.parse.urljoin(state.url, loc)
                _close(holder)
                continue
            if status == 200:
                resp.close()
                raise DownloadFailed("The server stopped honoring range requests mid-download")
            if status != 206:
                resp.read()
                err = DownloadFailed(f"The server answered HTTP {status} {resp.reason}")
                if status in (408, 429) or status >= 500:
                    raise _Retry(str(err))
                raise err
            while pos <= end:
                data = resp.read(min(READ_SIZE, end - pos + 1))
                if not data:
                    raise ConnectionError("connection closed early")
                if state.should_stop():
                    raise Cancelled()
                try:
                    os.pwrite(state.fd, data, pos)
                except OSError as e:
                    raise DownloadFailed(f"Couldn't write the file: {e}") from e
                pos += len(data)
                state.add(len(data))
        except (Cancelled, DownloadFailed):
            raise
        except (_Retry, OSError, http.client.HTTPException) as e:
            _close(holder)
            attempt += 1
            if attempt >= RETRIES:
                raise DownloadFailed(f"The connection kept failing: {e}") from e
            state.stop.wait(min(0.5 * 2 ** attempt, 8))


def _chunk_size(size, connections):
    # many chunks, not one per connection: fast connections pick up the slack of slow ones
    return min(MAX_CHUNK, max(MIN_CHUNK, size // (connections * 4)))


def _check_space(out_dir, needed):
    try:
        st = os.statvfs(out_dir)
        free = st.f_bavail * st.f_frsize
    except OSError:
        return
    if free < needed:
        raise DownloadFailed(f"Not enough free storage: need {needed / 1e6:.0f} MB, "
                             f"have {free / 1e6:.0f} MB")


def download(url, out_dir, connections=8, emit=None, is_cancelled=None, new_progress=None,
             on_part=None, headers=None):
    """Download `url` into `out_dir`. Returns the final file path.

    emit(**event)            progress events (same shape the yt-dlp worker sends)
    is_cancelled()           polled often; true means "stop and clean up"
    new_progress(parts)      factory for a speed/ETA smoother with .feed(key, fid, done, total, est)
    on_part(paths)           told which temporary files exist, so they can be discarded later
    """
    emit = emit or (lambda **kw: None)
    is_cancelled = is_cancelled or (lambda: False)
    connections = max(1, min(int(connections or 1), MAX_CONNECTIONS))
    hdrs = {"User-Agent": USER_AGENT, "Accept": "*/*", "Accept-Encoding": "identity"}
    hdrs.update(headers or {})
    os.makedirs(out_dir, exist_ok=True)

    info = probe(url, hdrs)
    size = info["size"]
    name = _safe_name(info["name"])

    resume = _find_resume(out_dir, name, url, info) if info["ranges"] else None
    if resume and os.path.exists(os.path.join(out_dir, name)):
        resume = None
    if not resume:
        name = _unique(out_dir, name)
    final = os.path.join(out_dir, name)
    part = final + ".part"
    meta_path = part + ".json"
    if on_part:
        on_part([part, meta_path])

    tracker = new_progress({"file": size}) if new_progress else None

    def report(done, workers, status="downloading"):
        total, speed, eta = size, None, None
        if tracker:
            done, total, speed, eta = tracker.feed("file", "file", done, size, None)
        emit(type="progress", status=status, title=name, downloaded=done, total=total,
             speed=speed, eta=eta, part=None, item=None, items=None, connections=workers)

    if size == 0:                                   # empty file
        open(final, "wb").close()
        report(0, 1, "finished")
        return final

    if size:
        _check_space(out_dir, size)
    already = 0
    if resume:
        step = resume["chunk_size"]
        already = sum(min(i * step + step, size) - i * step for i in resume["done"])
    report(already, 1)

    try:
        if info["ranges"]:
            _download_chunked(info, size, hdrs, part, meta_path, url, connections, resume,
                              is_cancelled, report)
        else:
            _download_stream(info, hdrs, part, is_cancelled, report)
    except Cancelled:
        discard(part, meta_path)
        raise
    # (other failures keep the partial file so "Try again" can resume)

    os.replace(part, final)
    discard(meta_path)
    report(size or os.path.getsize(final), 1, "finished")
    return final


def _download_chunked(info, size, hdrs, part, meta_path, original_url, connections, resume,
                      is_cancelled, report):
    chunk = resume["chunk_size"] if resume else _chunk_size(size, connections)
    chunks = [(i, s, min(s + chunk, size) - 1) for i, s in enumerate(range(0, size, chunk))]
    done = set(resume["done"]) if resume else set()

    fd = os.open(part, os.O_RDWR | os.O_CREAT, 0o644)
    try:
        if not resume:
            os.ftruncate(fd, 0)
            os.ftruncate(fd, size)                  # sparse; every piece lands at its own offset
        state = _State(info["url"], hdrs, fd, is_cancelled)
        state.downloaded = sum(e - s + 1 for i, s, e in chunks if i in done)

        pending = queue.Queue()
        for i, s, e in chunks:
            if i not in done:
                pending.put((i, s, e))
        workers = max(1, min(connections, pending.qsize()))
        errors, lock = [], threading.Lock()

        def worker():
            holder = {}
            try:
                while not state.should_stop():
                    try:
                        i, s, e = pending.get_nowait()
                    except queue.Empty:
                        return
                    _fetch_range(state, holder, s, e)
                    with lock:
                        done.add(i)
            except BaseException as exc:  # noqa: BLE001
                with lock:
                    errors.append(exc)
                state.stop.set()
            finally:
                _close(holder)

        threads = [threading.Thread(target=worker, daemon=True) for _ in range(workers)]
        for t in threads:
            t.start()

        last_meta, saved = 0.0, -1
        while any(t.is_alive() for t in threads):
            time.sleep(0.2)
            alive = sum(t.is_alive() for t in threads)
            with state.lock:
                got = state.downloaded
            report(got, max(alive, 1))
            now = time.monotonic()
            if now - last_meta >= 1.0:
                with lock:
                    count = len(done)
                    snapshot = sorted(done)
                if count != saved:
                    _save_meta(meta_path, {"url": original_url, "size": size, "etag": info["etag"],
                                           "chunk_size": chunk, "done": snapshot})
                    saved = count
                last_meta = now
        for t in threads:
            t.join()

        with lock:
            snapshot = sorted(done)
        _save_meta(meta_path, {"url": original_url, "size": size, "etag": info["etag"],
                               "chunk_size": chunk, "done": snapshot})

        if is_cancelled():
            raise Cancelled()
        real = [e for e in errors if not isinstance(e, Cancelled)]
        if real:
            raise real[0]
        if errors:
            raise Cancelled()
        if len(done) != len(chunks):
            raise DownloadFailed("The download ended early; try again to resume it")
    finally:
        os.close(fd)


def _download_stream(info, hdrs, part, is_cancelled, report):
    """No range support (or unknown size): one plain connection, restarted on failure."""
    size = info["size"]
    last_error = None
    for attempt in range(3):
        if is_cancelled():
            raise Cancelled()
        url, redirects = info["url"], 0
        try:
            while True:
                parts = urllib.parse.urlsplit(url)
                conn = _connect(parts, 30)
                try:
                    conn.request("GET", _target(parts), headers=hdrs)
                    resp = conn.getresponse()
                    if resp.status in (301, 302, 303, 307, 308):
                        loc = resp.getheader("Location")
                        redirects += 1
                        if not loc or redirects > MAX_REDIRECTS:
                            raise DownloadFailed("Too many redirects")
                        url = urllib.parse.urljoin(url, loc)
                        continue
                    if resp.status != 200:
                        raise DownloadFailed(f"The server answered HTTP {resp.status} {resp.reason}")
                    got, last = 0, 0.0
                    with open(part, "wb") as f:
                        while True:
                            data = resp.read(READ_SIZE)
                            if not data:
                                break
                            if is_cancelled():
                                raise Cancelled()
                            f.write(data)
                            got += len(data)
                            now = time.monotonic()
                            if now - last >= 0.2:
                                report(got, 1)
                                last = now
                    if size is not None and got != size:
                        raise ConnectionError(f"got {got} of {size} bytes")
                    return
                finally:
                    conn.close()
        except (Cancelled, DownloadFailed):
            raise
        except (OSError, http.client.HTTPException) as e:
            last_error = e
            time.sleep(min(1.0 * (attempt + 1), 3))
    raise DownloadFailed(f"The connection kept failing: {last_error}")
