"""Storage helper for FTP, FTPS and WebDAV.

Supports both one-shot CLI execution and a scoped persistent Unix-socket worker
daemon (`--daemon`) that pools keep-alive HTTP/1.1 and FTP/FTPS connections.
"""
import json
import os
import re
import sys
from contextlib import closing
from pathlib import Path

TIMEOUT = 30
BLOCKSIZE = 1024 * 1024
MAX_DRAIN = 64 * 1024
MAX_XML_BYTES = 256 * 1024 * 1024
MAX_FRAME_BYTES = 1 * 1024 * 1024
DEFAULT_IDLE_TIMEOUT = 300.0
MAX_POOL_IDLE = 4
POOL_CONN_MAX_AGE = 120.0
DAEMON_MAX_WORKERS = 8
WEBDAV_WORKERS = 8
FTP_WORKERS = 4
DAV = "{DAV:}"

_TLS_CACHE = {}
_TLS_LOCK = None
_SECURE_FTP_CLS = None


def tls_context():
    global _TLS_LOCK
    import ssl
    if _TLS_LOCK is None:
        import threading
        _TLS_LOCK = threading.Lock()
    cafile = os.environ.get("TRANSFUSION_CA_FILE")
    with _TLS_LOCK:
        ctx = _TLS_CACHE.get(cafile)
        if ctx is None:
            ctx = ssl.create_default_context(cafile=cafile)
            _TLS_CACHE[cafile] = ctx
        return ctx


def entry(name, folder, size="", version=""):
    if not name or name in (".", "..") or "/" in name or re.search(r"[\x00-\x1f\x7f]", name):
        raise ValueError("Unsafe remote filename")
    return dict(name=name, folder=folder, size="" if folder else size, version="" if folder else version)


def _quiet_close(obj):
    if obj is None:
        return
    try:
        obj.close()
    except Exception:
        pass


def _secure_ftp_class():
    global _SECURE_FTP_CLS
    if _SECURE_FTP_CLS is None:
        import ftplib
        import socket

        class SecureFTP(ftplib.FTP_TLS):
            def connect_implicit(self, host, port):
                self.host = host
                raw = socket.create_connection((host, port), self.timeout)
                self.af = raw.family
                self.sock = self.context.wrap_socket(raw, server_hostname=host)
                self.file = self.sock.makefile("r", encoding=self.encoding)
                self.welcome = self.getresp()

            def ntransfercmd(self, cmd, rest=None):
                # Some servers require the data socket to resume the control session.
                raw, size = ftplib.FTP.ntransfercmd(self, cmd, rest)
                return self.context.wrap_socket(raw, server_hostname=self.host,
                                                session=self.sock.session), size

        _SECURE_FTP_CLS = SecureFTP
    return _SECURE_FTP_CLS


class FTP:
    max_workers = FTP_WORKERS
    fallback_on_limit = True

    def __init__(self, scheme, host, port, user, password):
        self._args = (scheme, host, port, user, password)
        self._healthy = True
        self.client = self._connect(scheme, host, port, user, password)

    @staticmethod
    def _connect(scheme, host, port, user, password):
        import ftplib
        secure = scheme != "ftp"
        c = (_secure_ftp_class()(context=tls_context(), timeout=TIMEOUT)
             if secure else ftplib.FTP(timeout=TIMEOUT))
        try:
            if scheme == "ftpsi":
                c.connect_implicit(host, port or 990)
            else:
                c.connect(host, port or 21)
            c.login(user, password)
            if secure:
                c.prot_p()
        except Exception:
            _quiet_close(c)
            raise
        return c

    def clone(self):
        return FTP(*self._args)

    def reconnect(self):
        _quiet_close(self.client)
        self._healthy = True
        self.client = self._connect(*self._args)

    def close(self):
        self._healthy = False
        _quiet_close(self.client)

    def is_reusable(self):
        return self._healthy and getattr(self.client, "sock", None) is not None

    def check_idle_alive(self):
        import select
        import socket
        sock = getattr(self.client, "sock", None)
        if sock is None:
            return False
        ssl_mod = sys.modules.get("ssl")
        if ssl_mod is not None and isinstance(sock, ssl_mod.SSLSocket):
            return True
        try:
            ready, _, _ = select.select([sock], [], [], 0)
            if not ready:
                return True
            peek = sock.recv(4, socket.MSG_PEEK)
            if not peek or peek.startswith(b"421"):
                return False
            return True
        except OSError:
            return False

    def listing(self, path):
        import ftplib
        c = self.client
        c.cwd(path)
        try:
            rows = list(c.mlsd())
        except ftplib.error_perm as error:
            if not str(error).startswith(("500", "501", "502", "504")):
                raise
            # Unix LIST fallback for servers without MLSD, including vsftpd.
            lines = []
            c.retrlines("LIST -a", lines.append)
            for line in lines:
                if line.startswith(("total ", "l")):
                    continue
                match = re.fullmatch(r"([-d])\S*\s+\S+\s+\S+\s+\S+\s+(\d+)\s+(\S+\s+\S+\s+\S+) (.+)", line)
                if not match:
                    raise ValueError("Unsupported FTP directory listing")
                kind, size, mtime, name = match.groups()
                if name not in (".", ".."):
                    ver = f"ftp:{size}:{'-'.join(mtime.split())}"
                    yield entry(name, kind == "d", size, ver)
            return
        for name, facts in rows:
            kind = facts.get("type", "").lower()
            if kind in ("dir", "file"):
                size = facts.get("size", "")
                ver = f"ftp:{size}:{facts.get('modify', '')}"
                yield entry(name, kind == "dir", size, ver)

    def version(self, path):
        import ftplib
        c = self.client
        try:
            resp = c.sendcmd("MLST " + path)
            lines = [line.strip() for line in resp.splitlines() if line.startswith(" ")]
            if lines:
                facts_part = lines[0].split(" ", 1)[0]
                facts = {}
                for kv in facts_part.split(";"):
                    if "=" in kv:
                        k, v = kv.split("=", 1)
                        facts[k.lower()] = v
                if facts.get("type", "").lower() != "file":
                    raise ValueError("Expected a regular remote file")
                size = facts.get("size", "")
                return dict(etag=f"ftp:{size}:{facts.get('modify', '')}", size=int(size or 0))
        except ftplib.error_perm as error:
            if not str(error).startswith(("500", "501", "502", "504")):
                raise
        parent, _, leaf = path.rpartition("/")
        parent = parent or "/"
        for item in self.listing(parent):
            if item["name"] == leaf:
                if item["folder"]:
                    raise ValueError("Expected a regular remote file")
                return dict(etag=item["version"], size=int(item["size"] or 0))
        raise ValueError("Remote file not found")

    def rmdir(self, path):
        self.client.rmd(path)

    def mkdir(self, path):
        self.client.mkd(path)

    def put(self, path, file):
        self.client.storbinary("STOR " + path, file, blocksize=BLOCKSIZE)

    def get(self, path, file):
        self.client.retrbinary("RETR " + path, file.write, blocksize=BLOCKSIZE)

    def manage(self, action, path, target):
        if action == "Delete":
            self.client.delete(path)
        elif action == "Duplicate":
            import tempfile
            with tempfile.TemporaryFile() as tmp:
                self.get(path, tmp)
                tmp.seek(0)
                self.put(target, tmp)
        else:
            self.client.rename(path, target)


class _GuardedXMLStream:
    """Streaming guard that enforces a byte cap and rejects NUL and <!DOCTYPE across chunks."""

    _NEEDLE = b"<!DOCTYPE"
    _TAIL = len(_NEEDLE) - 1

    def __init__(self, stream, limit=MAX_XML_BYTES):
        self._stream = stream
        self._limit = limit
        self._total = 0
        self._tail = b""

    def _scan_chunk(self, chunk):
        self._total += len(chunk)
        if self._total > self._limit:
            raise ValueError("WebDAV listing exceeds size limit")
        if b"\0" in chunk:
            raise ValueError("Unsupported WebDAV XML")
        upper = chunk.upper()
        if self._NEEDLE in upper or self._NEEDLE in (self._tail + upper[:self._TAIL]):
            raise ValueError("Unsupported WebDAV XML")
        if len(upper) >= self._TAIL:
            self._tail = upper[-self._TAIL:]
        else:
            self._tail = (self._tail + upper)[-self._TAIL:]
        return chunk

    def read(self, size=-1):
        if size is None or size < 0:
            parts = []
            while True:
                chunk = self.read(65536)
                if not chunk:
                    break
                parts.append(chunk)
            return b"".join(parts)
        remaining = self._limit - self._total
        to_read = min(size, remaining + 1)
        if to_read <= 0:
            return b""
        chunk = self._stream.read(to_read)
        if not chunk:
            return b""
        return self._scan_chunk(chunk)


def dav_prop(response):
    for stat in response.findall(DAV + "propstat"):
        if " 200 " in (stat.findtext(DAV + "status", "") + " "):
            prop = stat.find(DAV + "prop")
            if prop is not None and prop.find(DAV + "resourcetype") is not None:
                folder = prop.find(DAV + "resourcetype/" + DAV + "collection") is not None
                size = prop.findtext(DAV + "getcontentlength") or ""
                etag = (prop.findtext(DAV + "getetag") or "").strip()
                modified = (prop.findtext(DAV + "getlastmodified") or "").strip()
                ver = "" if folder else (
                    f"dav:{size}:{modified}|{etag}" if modified and etag
                    else f"dav:{size}:{modified}" if modified
                    else f"dav:{size}:{etag}" if etag
                    else ""
                )
                return folder, size, ver
    raise ValueError("Cannot read WebDAV resource properties")


def dav_entries(source, base, max_bytes=MAX_XML_BYTES):
    import io
    import xml.etree.ElementTree as ET
    from urllib.parse import unquote, urlsplit

    if isinstance(source, (bytes, bytearray, memoryview)):
        stream = io.BytesIO(source)
    else:
        stream = source
    guarded = _GuardedXMLStream(stream, limit=max_bytes)
    base_clean = base.rstrip("/")
    root = None
    depth = 0
    for event, elem in ET.iterparse(guarded, events=("start", "end")):
        if event == "start":
            if depth == 0:
                root = elem
                if root.tag != DAV + "multistatus":
                    raise ValueError("Expected a WebDAV multistatus response")
            depth += 1
            continue
        depth -= 1
        if depth != 1:
            continue
        if elem.tag != DAV + "response":
            elem.clear()
            root.clear()
            continue
        href = elem.findtext(DAV + "href")
        if not href:
            raise ValueError("Missing WebDAV resource URL")
        raw = urlsplit(href).path.rstrip("/")
        parent, _, leaf = raw.rpartition("/")
        if unquote(raw, errors="strict") == base_clean:
            elem.clear()
            root.clear()
            continue
        if "/" in raw and unquote(parent, errors="strict") != base_clean:
            raise ValueError("WebDAV returned a path outside this collection")
        folder, size, ver = dav_prop(elem)
        item = entry(unquote(leaf, errors="strict"), folder, size, ver)
        elem.clear()
        root.clear()
        yield item


class WebDAV:
    max_workers = WEBDAV_WORKERS
    fallback_on_limit = False

    def __init__(self, scheme, host, port, user, password):
        import base64
        import http.client
        self._args = (scheme, host, port, user, password)
        self.origin = scheme + "://" + host + (":" + str(port) if port else "")
        if scheme == "https":
            self.client = http.client.HTTPSConnection(
                host, port, timeout=TIMEOUT, context=tls_context(), blocksize=BLOCKSIZE)
        else:
            self.client = http.client.HTTPConnection(
                host, port, timeout=TIMEOUT, blocksize=BLOCKSIZE)
        self.headers = {}
        if user:
            token = base64.b64encode((user + ":" + password).encode()).decode()
            self.headers["Authorization"] = "Basic " + token
        self._used = False
        self._healthy = True
        self._nodelay_set = False

    def clone(self):
        return WebDAV(*self._args)

    def close(self):
        self._healthy = False
        self._nodelay_set = False
        _quiet_close(self.client)

    def is_reusable(self):
        return self._healthy and getattr(self.client, "sock", None) is not None

    def check_idle_alive(self):
        import select
        sock = getattr(self.client, "sock", None)
        if sock is None:
            return False
        ssl_mod = sys.modules.get("ssl")
        if ssl_mod is not None and isinstance(sock, ssl_mod.SSLSocket):
            return True
        try:
            ready, _, _ = select.select([sock], [], [], 0)
            return not ready
        except OSError:
            return False

    def _ensure_nodelay(self):
        import socket
        sock = getattr(self.client, "sock", None)
        if sock is not None and not self._nodelay_set:
            try:
                sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            except OSError:
                pass
            self._nodelay_set = True

    def _set_timeout(self, seconds):
        self.client.timeout = seconds
        if self.client.sock is not None:
            self.client.sock.settimeout(seconds)

    def _drain(self, response):
        try:
            data = response.read(MAX_DRAIN + 1)
            if len(data) > MAX_DRAIN or not response.isclosed() or response.will_close:
                self.close()
        except Exception:
            self.close()
        finally:
            response.close()

    def request(self, method, path, body=None, **headers):
        import http.client
        from urllib.parse import quote
        target = quote(path)
        req_headers = dict(self.headers)
        req_headers["Connection"] = "keep-alive"
        req_headers.update(headers)
        retryable = (
            self._used
            and method in ("GET", "PROPFIND", "PUT")
            and (body is None or isinstance(body, (bytes, bytearray)) or hasattr(body, "seek"))
        )
        for attempt in range(2):
            try:
                if self.client.sock is None:
                    self._nodelay_set = False
                    self.client.connect()
                self._ensure_nodelay()
                self.client.request(method, target, body, req_headers)
                response = self.client.getresponse()
                break
            except (http.client.RemoteDisconnected, BrokenPipeError, ConnectionResetError):
                self._nodelay_set = False
                self.client.close()
                if attempt == 0 and retryable:
                    if body is not None and hasattr(body, "seek"):
                        body.seek(0)
                    continue
                raise
        self._used = True
        expected = {"PROPFIND": (207,), "GET": (200,)}.get(method, (200, 201, 204))
        if response.status not in expected:
            status, reason = response.status, response.reason
            self._drain(response)
            if status in (401, 403) or status >= 500:
                self.close()
            raise ValueError(f"WebDAV {method} failed ({status} {reason}). "
                             "Check the collection path, credentials and permissions.")
        return response

    def listing(self, path):
        body = (b'<propfind xmlns="DAV:"><prop><resourcetype/>'
                b'<getcontentlength/><getetag/><getlastmodified/></prop></propfind>')
        response = self.request("PROPFIND", path.rstrip("/") + "/", body, Depth="1",
                                **{"Content-Type": "application/xml"})
        try:
            yield from dav_entries(response, path)
        finally:
            if not response.isclosed():
                self.client.close()
            response.close()

    def version(self, path):
        import xml.etree.ElementTree as ET
        body = (b'<propfind xmlns="DAV:"><prop><resourcetype/>'
                b'<getcontentlength/><getetag/><getlastmodified/></prop></propfind>')
        response = self.request("PROPFIND", path, body, Depth="0",
                                **{"Content-Type": "application/xml"})
        try:
            guarded = _GuardedXMLStream(response, limit=1024 * 1024)
            root = None
            depth = 0
            found = []
            for event, elem in ET.iterparse(guarded, events=("start", "end")):
                if event == "start":
                    if depth == 0:
                        root = elem
                        if root.tag != DAV + "multistatus":
                            raise ValueError("Expected a WebDAV multistatus response")
                    depth += 1
                    continue
                depth -= 1
                if depth == 1:
                    if elem.tag == DAV + "response":
                        found.append(dav_prop(elem))
                    elem.clear()
                    root.clear()
        finally:
            if not response.isclosed():
                self.client.close()
            response.close()
        if len(found) != 1:
            raise ValueError("Remote file not found")
        folder, size, ver = found[0]
        if folder:
            raise ValueError("Expected a regular remote file")
        return dict(etag=ver, size=int(size or 0))

    def rmdir(self, path):
        raise ValueError("WebDAV cannot guarantee an empty-only directory deletion")

    def mkdir(self, path):
        self._drain(self.request("MKCOL", path.rstrip("/") + "/"))

    def put(self, path, file):
        length = os.fstat(file.fileno()).st_size
        self._drain(self.request("PUT", path, file, **{"Content-Length": str(length)}))

    def get(self, path, file):
        import shutil
        response = self.request("GET", path)
        try:
            shutil.copyfileobj(response, file, length=BLOCKSIZE)
            if response.length:
                raise ValueError("Incomplete WebDAV download")
        finally:
            if not response.isclosed():
                self.client.close()
            response.close()

    def manage(self, action, path, target):
        from urllib.parse import quote
        self._set_timeout(600)
        try:
            if action == "Delete":
                self._drain(self.request("DELETE", path))
            else:
                method = "COPY" if action == "Duplicate" else "MOVE"
                self._drain(self.request(method, path, Destination=self.origin + quote(target), Overwrite="F"))
        finally:
            self._set_timeout(TIMEOUT)


def _is_ftp_conn_limit(error, cloning=False):
    ftplib = sys.modules.get("ftplib")
    if ftplib is not None:
        if isinstance(error, ftplib.error_temp) and str(error).startswith("421"):
            return True
        if isinstance(error, ftplib.error_perm):
            msg = str(error).lower()
            if any(tok in msg for tok in ("too many", "max connection", "maximum number", "connection limit", "connections from")):
                return True
    if cloning and isinstance(error, (EOFError, ConnectionResetError, ConnectionRefusedError, BrokenPipeError)):
        return True
    return False


class _WorkerPool:
    """Bounded worker pool that reuses per-worker connections across recursive phases."""

    def __init__(self, server):
        self.server = server
        self.max_workers = getattr(server, "max_workers", 1)
        self.can_fallback = getattr(server, "fallback_on_limit", False)
        self.single_only = self.max_workers <= 1
        self._extras = {}

    def close(self):
        for conn in self._extras.values():
            _quiet_close(conn)
        self._extras.clear()

    def run(self, items, worker_fn):
        if len(items) <= 1 or self.single_only:
            for item in items:
                worker_fn(self.server, item)
            return

        from collections import deque
        from concurrent.futures import ThreadPoolExecutor
        import threading

        pending = deque(items)
        lock = threading.Lock()
        abort = threading.Event()
        fallback = threading.Event()
        first_error = [None]
        primary_broken = [False]
        workers = min(len(items), self.max_workers)

        def run_worker(worker_id):
            conn = self.server if worker_id == 0 else self._extras.get(worker_id)
            try:
                if worker_id != 0 and conn is None:
                    if abort.is_set() or fallback.is_set():
                        return
                    try:
                        conn = self.server.clone()
                    except Exception as error:
                        if self.can_fallback and _is_ftp_conn_limit(error, cloning=True):
                            fallback.set()
                            return
                        with lock:
                            if first_error[0] is None:
                                first_error[0] = error
                        abort.set()
                        return
                    with lock:
                        self._extras[worker_id] = conn
                while not abort.is_set() and not fallback.is_set():
                    with lock:
                        if not pending:
                            return
                        item = pending.popleft()
                    try:
                        worker_fn(conn, item)
                    except Exception as error:
                        if self.can_fallback and (
                            _is_ftp_conn_limit(error, cloning=False)
                            or (fallback.is_set() and worker_id != 0 and isinstance(error, (EOFError, ConnectionResetError, BrokenPipeError)))
                        ):
                            with lock:
                                pending.appendleft(item)
                                if worker_id == 0:
                                    primary_broken[0] = True
                            fallback.set()
                            return
                        if worker_id != 0:
                            with lock:
                                self._extras.pop(worker_id, None)
                            _quiet_close(conn)
                            conn = None
                        with lock:
                            if first_error[0] is None:
                                first_error[0] = error
                        abort.set()
                        return
            except Exception as error:
                with lock:
                    if first_error[0] is None:
                        first_error[0] = error
                abort.set()

        with ThreadPoolExecutor(max_workers=workers) as pool:
            futures = [pool.submit(run_worker, i) for i in range(workers)]
            for fut in futures:
                fut.result()

        if first_error[0] is not None:
            self.close()
            raise first_error[0]

        if fallback.is_set():
            self.close()
            self.single_only = True
            if primary_broken[0]:
                self.server.reconnect()
            while pending:
                worker_fn(self.server, pending.popleft())


def _put_file(server, pair):
    remote_path, local_path = pair
    with local_path.open("rb") as file:
        server.put(remote_path, file)


def _get_file(server, pair):
    import tempfile
    remote_path, local_path = pair
    with tempfile.NamedTemporaryFile(dir=local_path.parent, prefix=local_path.name + ".", delete=False) as file:
        tmp_name = file.name
        try:
            server.get(remote_path, file)
            file.close()
            os.replace(tmp_name, local_path)
        finally:
            Path(tmp_name).unlink(missing_ok=True)


def _put_recursive(server, path, local):
    if not local.is_dir():
        raise ValueError("Select a directory for recursive upload")
    dir_levels = [[path]]
    files = []
    cur_level = [(local, path)]
    while cur_level:
        next_level = []
        next_dirs = []
        for cur_local, cur_remote in cur_level:
            base = cur_remote.rstrip("/")
            for child in cur_local.iterdir():
                if child.is_symlink():
                    raise ValueError("Cannot upload a symbolic link")
                is_dir = child.is_dir()
                name = entry(child.name, is_dir)["name"]
                remote_child = base + "/" + name
                if is_dir:
                    next_dirs.append(remote_child)
                    next_level.append((child, remote_child))
                elif child.is_file():
                    files.append((remote_child, child))
                else:
                    raise ValueError("Select a regular file or use -r for a directory")
        if next_dirs:
            dir_levels.append(next_dirs)
        cur_level = next_level

    with closing(_WorkerPool(server)) as pool:
        for level in dir_levels:
            pool.run(level, lambda conn, d: conn.mkdir(d))
        pool.run(files, _put_file)


def _get_recursive(server, path, local):
    local.mkdir()
    files = []
    level = [(path, local)]
    with closing(_WorkerPool(server)) as pool:
        while level:
            listings = {}

            def list_one(conn, pair):
                remote_dir, _ = pair
                listings[remote_dir] = list(conn.listing(remote_dir))

            pool.run(level, list_one)
            next_level = []
            for cur_remote, cur_local in level:
                seen_ci = set()
                base = cur_remote.rstrip("/")
                for item in listings[cur_remote]:
                    name = item["name"]
                    key = name.casefold()
                    child = cur_local / name
                    if key in seen_ci or child.exists() or child.is_symlink():
                        raise ValueError("Conflicting names in remote directory")
                    seen_ci.add(key)
                    remote_child = base + "/" + name
                    if item["folder"]:
                        child.mkdir()
                        next_level.append((remote_child, child))
                    else:
                        files.append((remote_child, child))
            level = next_level

        pool.run(files, _get_file)


def transfer(server, action, path, local, recursive):
    if action == "ls":
        print(json.dumps(list(server.listing(path)), ensure_ascii=False))
    elif action == "version":
        print(json.dumps(server.version(path), ensure_ascii=False))
    elif action == "rmdir":
        server.rmdir(path)
    elif action == "mkdir":
        server.mkdir(path)
    elif action == "put":
        if local.is_symlink():
            raise ValueError("Cannot upload a symbolic link")
        if recursive:
            _put_recursive(server, path, local)
        elif local.is_file():
            _put_file(server, (path, local))
        else:
            raise ValueError("Select a regular file or use -r for a directory")
    elif recursive:
        _get_recursive(server, path, local)
    else:
        _get_file(server, (path, local))


def _handled_errors():
    errors = [OSError, ValueError, EOFError]
    ftplib = sys.modules.get("ftplib")
    if ftplib is not None:
        errors.append(ftplib.Error)
    http_client = sys.modules.get("http.client")
    if http_client is not None:
        errors.append(http_client.HTTPException)
    et = sys.modules.get("xml.etree.ElementTree")
    if et is not None:
        errors.append(et.ParseError)
    return tuple(errors)


def execute_operation(server, action, path, value):
    if action in ("Delete", "Rename", "Move", "Duplicate"):
        server.manage(action, path, value)
        return ("none", None)
    base_action = action.removesuffix("-r")
    recursive = action.endswith("-r")
    local = Path(value)
    if base_action == "ls":
        return ("items", list(server.listing(path)))
    if base_action == "version":
        return ("text", json.dumps(server.version(path), ensure_ascii=False))
    transfer(server, base_action, path, local, recursive)
    return ("none", None)


def _is_transport_error(exc):
    import errno
    ssl_mod = sys.modules.get("ssl")
    if ssl_mod is not None:
        if isinstance(exc, ssl_mod.SSLCertVerificationError):
            return False
        if isinstance(exc, ssl_mod.SSLError):
            return True
    http_client = sys.modules.get("http.client")
    if http_client is not None and isinstance(exc, (
        http_client.RemoteDisconnected,
        http_client.BadStatusLine,
        http_client.CannotSendRequest,
        http_client.ResponseNotReady,
        http_client.LineTooLong,
        http_client.IncompleteRead,
    )):
        return True
    if isinstance(exc, (EOFError, BrokenPipeError, ConnectionResetError, ConnectionAbortedError)):
        return True
    ftplib = sys.modules.get("ftplib")
    if ftplib is not None and isinstance(exc, ftplib.error_temp) and str(exc).startswith("421"):
        return True
    if isinstance(exc, OSError) and getattr(exc, "errno", None) in (
        errno.EPIPE,
        errno.ECONNRESET,
        errno.ECONNABORTED,
        errno.ENOTCONN,
        errno.EBADF,
        errno.ETIMEDOUT,
    ):
        return True
    return False


def _is_reusable_app_error(exc):
    if isinstance(exc, ValueError):
        return True
    ftplib = sys.modules.get("ftplib")
    if ftplib is not None and isinstance(exc, ftplib.error_perm) and not str(exc).startswith("530"):
        return True
    return False


class ConnectionPool:
    def __init__(self, scheme, host, port_str, user, max_idle=MAX_POOL_IDLE):
        import threading
        self.scheme = scheme
        self.host = host
        self.port = int(port_str) if port_str else None
        self.user = user
        self.max_idle = max_idle
        self.adapter_cls = WebDAV if scheme in ("http", "https") else FTP
        self._lock = threading.Lock()
        self._idle = []  # [(pw_digest, adapter, last_used)]
        self._closed = False

    def _open(self, password):
        return self.adapter_cls(self.scheme, self.host, self.port, self.user, password)

    def _acquire(self, pw_digest, password):
        import time
        stale = []
        chosen = None
        now = time.monotonic()
        with self._lock:
            while self._idle:
                digest, adapter, last_used = self._idle.pop()
                if digest != pw_digest:
                    stale.append(adapter)
                    continue
                if now - last_used > POOL_CONN_MAX_AGE or not adapter.is_reusable():
                    stale.append(adapter)
                    continue
                chosen = adapter
                break
        for dead in stale:
            dead.close()
        if chosen is not None:
            if chosen.check_idle_alive():
                return chosen, True
            chosen.close()
        return self._open(password), False

    def _release(self, pw_digest, adapter):
        import time
        if not adapter.is_reusable():
            adapter.close()
            return
        discard = None
        with self._lock:
            if self._closed:
                discard = adapter
            else:
                if len(self._idle) >= self.max_idle:
                    _, discard, _ = self._idle.pop(0)
                self._idle.append((pw_digest, adapter, time.monotonic()))
        if discard is not None:
            discard.close()

    def execute(self, password, action, path, value):
        import hashlib
        pw_digest = hashlib.sha256(password.encode("utf-8")).digest()
        adapter, reused = self._acquire(pw_digest, password)
        retryable = reused and action not in ("put-r", "get-r")
        try:
            result = execute_operation(adapter, action, path, value)
            self._release(pw_digest, adapter)
            return result
        except Exception as exc:
            if retryable and _is_transport_error(exc):
                adapter.close()
                fresh = self._open(password)
                try:
                    result = execute_operation(fresh, action, path, value)
                    self._release(pw_digest, fresh)
                    return result
                except Exception as retry_exc:
                    if _is_reusable_app_error(retry_exc) and not _is_transport_error(retry_exc):
                        self._release(pw_digest, fresh)
                    else:
                        fresh.close()
                    raise
            if _is_reusable_app_error(exc) and not _is_transport_error(exc):
                self._release(pw_digest, adapter)
            else:
                adapter.close()
            raise

    def close_all(self):
        with self._lock:
            self._closed = True
            items = self._idle
            self._idle = []
        for _, adapter, _ in items:
            adapter.close()


_LIBC = None


def verify_peer_uid(conn):
    global _LIBC
    my_uid = os.geteuid()
    if sys.platform == "darwin":
        import ctypes
        if _LIBC is None:
            _LIBC = ctypes.CDLL(None)
        euid = ctypes.c_uint32(0xFFFFFFFF)
        egid = ctypes.c_uint32(0xFFFFFFFF)
        rc = _LIBC.getpeereid(conn.fileno(), ctypes.byref(euid), ctypes.byref(egid))
        return rc == 0 and euid.value == my_uid
    if sys.platform.startswith("linux"):
        import socket
        import struct
        so_peercred = getattr(socket, "SO_PEERCRED", 17)
        creds = conn.getsockopt(socket.SOL_SOCKET, so_peercred, struct.calcsize("3i"))
        _pid, uid, _gid = struct.unpack("3i", creds)
        return uid == my_uid
    return False


def _recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


def _send_frame(conn, obj):
    import struct
    data = json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    conn.sendall(struct.pack(">I", len(data)) + data)


def _check_private_dir(sock_path):
    import stat
    parent = os.path.dirname(sock_path)
    if not parent:
        raise ValueError("Invalid socket path")
    st = os.lstat(parent)
    if not stat.S_ISDIR(st.st_mode):
        raise ValueError("Socket directory is not a directory")
    if st.st_uid != os.geteuid():
        raise ValueError("Socket directory is not owned by current user")
    if (st.st_mode & 0o077) != 0:
        raise ValueError("Socket directory must have 0700 permissions")


def _bind_daemon_socket(sock_path):
    import fcntl
    import socket
    import stat
    _check_private_dir(sock_path)
    lock_path = sock_path + ".lock"
    lock_fd = os.open(lock_path, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        if os.path.lexists(sock_path):
            sst = os.lstat(sock_path)
            if not stat.S_ISSOCK(sst.st_mode) or sst.st_uid != os.geteuid():
                raise ValueError("Refusing to overwrite non-socket file")
            probe = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            probe.settimeout(1.0)
            try:
                probe.connect(sock_path)
                return None, None
            except OSError:
                os.unlink(sock_path)
            finally:
                probe.close()
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        old_umask = os.umask(0o177)
        try:
            srv.bind(sock_path)
            os.chmod(sock_path, 0o600)
            srv.listen(64)
        except Exception:
            srv.close()
            try:
                if os.path.lexists(sock_path):
                    os.unlink(sock_path)
            except OSError:
                pass
            raise
        finally:
            os.umask(old_umask)
        bound_stat = os.lstat(sock_path)
        return srv, (bound_stat.st_dev, bound_stat.st_ino)
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)


def _unlink_owned_socket(sock_path, sock_id):
    if sock_id is None:
        return
    try:
        st = os.lstat(sock_path)
        if (st.st_dev, st.st_ino) == sock_id:
            os.unlink(sock_path)
    except OSError:
        pass


def serve_daemon(sock_path, scheme, host, port_str, user, idle_timeout, ready_fd=None):
    import concurrent.futures
    import select
    import signal
    import struct
    import threading
    import time

    ca_file = os.environ.get("TRANSFUSION_CA_FILE") or ""
    srv = None
    sock_id = None
    try:
        srv, sock_id = _bind_daemon_socket(sock_path)
    except Exception as exc:
        if ready_fd is not None:
            try:
                os.write(ready_fd, ("E:" + str(exc)).encode("utf-8")[:512])
            except OSError:
                pass
            os.close(ready_fd)
        return 1

    if srv is None:
        if ready_fd is not None:
            try:
                os.write(ready_fd, b"1")
            except OSError:
                pass
            os.close(ready_fd)
        return 0

    if ready_fd is not None:
        try:
            os.write(ready_fd, b"1")
        except OSError:
            pass
        os.close(ready_fd)

    pool = ConnectionPool(scheme, host, port_str, user)
    state_lock = threading.Lock()
    active = [0]
    last_activity = [time.monotonic()]
    stop_event = threading.Event()
    wake_r, wake_w = os.pipe()
    os.set_blocking(wake_r, False)
    os.set_blocking(wake_w, False)

    def wake_loop():
        try:
            os.write(wake_w, b"x")
        except OSError:
            pass

    def on_signal(_signum, _frame):
        stop_event.set()
        wake_loop()

    signal.signal(signal.SIGTERM, on_signal)
    signal.signal(signal.SIGINT, on_signal)
    if hasattr(signal, "SIGPIPE"):
        signal.signal(signal.SIGPIPE, signal.SIG_IGN)

    def handle_client(conn):
        with state_lock:
            active[0] += 1
            last_activity[0] = time.monotonic()
        try:
            conn.settimeout(30.0)
            if not verify_peer_uid(conn):
                return
            header = _recv_exact(conn, 4)
            if not header:
                return
            length = struct.unpack(">I", header)[0]
            if length == 0 or length > MAX_FRAME_BYTES:
                _send_frame(conn, dict(ok=False, error="Invalid worker request frame"))
                return
            payload = _recv_exact(conn, length)
            if not payload:
                return
            req = json.loads(payload.decode("utf-8"))
            op = req.get("op", "")
            if op == "shutdown":
                stop_event.set()
                wake_loop()
                try:
                    _send_frame(conn, dict(ok=True))
                except OSError:
                    pass
                return
            if op != "exec":
                _send_frame(conn, dict(ok=False, error="Unknown worker operation"))
                return
            if (req.get("scheme") != scheme or req.get("host") != host or
                    req.get("port", "") != port_str or req.get("user", "") != user or
                    req.get("ca_file", "") != ca_file):
                _send_frame(conn, dict(ok=False, error="Session scope mismatch"))
                return
            password = req.get("password", "")
            action = req.get("action", "")
            path = req.get("path", "")
            value = req.get("value", "")
            kind, out = pool.execute(password, action, path, value)
            if kind == "items":
                _send_frame(conn, dict(ok=True, items=out))
            elif kind == "text":
                _send_frame(conn, dict(ok=True, text=out))
            else:
                _send_frame(conn, dict(ok=True))
        except Exception as error:
            if isinstance(error, _handled_errors()):
                try:
                    _send_frame(conn, dict(ok=False, error=str(error) or "Server closed the connection"))
                except OSError:
                    pass
            else:
                try:
                    _send_frame(conn, dict(ok=False, error=str(error) or "Internal worker error"))
                except OSError:
                    pass
        finally:
            try:
                conn.close()
            except OSError:
                pass
            with state_lock:
                active[0] -= 1
                last_activity[0] = time.monotonic()

    executor = concurrent.futures.ThreadPoolExecutor(max_workers=DAEMON_MAX_WORKERS)
    srv.setblocking(False)
    try:
        while not stop_event.is_set():
            try:
                readable, _, _ = select.select([srv, wake_r], [], [], 1.0)
            except (InterruptedError, OSError):
                continue
            if wake_r in readable:
                try:
                    os.read(wake_r, 64)
                except OSError:
                    pass
                if stop_event.is_set():
                    break
            if srv in readable:
                while not stop_event.is_set():
                    try:
                        conn, _ = srv.accept()
                    except BlockingIOError:
                        break
                    except OSError:
                        stop_event.set()
                        break
                    conn.setblocking(True)
                    executor.submit(handle_client, conn)
            else:
                with state_lock:
                    if active[0] == 0 and (time.monotonic() - last_activity[0]) >= idle_timeout:
                        break
    finally:
        try:
            srv.close()
        except OSError:
            pass
        for fd in (wake_r, wake_w):
            try:
                os.close(fd)
            except OSError:
                pass
        executor.shutdown(wait=True)
        pool.close_all()
        _unlink_owned_socket(sock_path, sock_id)
    return 0


def launch_daemon(sock_path, scheme, host, port_str, user, foreground=False):
    import select
    idle_raw = os.environ.get("TF_CLASSIC_IDLE_TIMEOUT", "")
    try:
        idle_timeout = float(idle_raw) if idle_raw else DEFAULT_IDLE_TIMEOUT
    except ValueError:
        idle_timeout = DEFAULT_IDLE_TIMEOUT
    idle_timeout = max(0.5, min(3600.0, idle_timeout))

    if foreground:
        sys.exit(serve_daemon(sock_path, scheme, host, port_str, user, idle_timeout))

    r_fd, w_fd = os.pipe()
    pid = os.fork()
    if pid > 0:
        os.close(w_fd)
        try:
            ready, _, _ = select.select([r_fd], [], [], 10.0)
            msg = os.read(r_fd, 512) if ready else b""
        finally:
            os.close(r_fd)
        try:
            os.waitpid(pid, 0)
        except OSError:
            pass
        if msg == b"1":
            sys.exit(0)
        detail = msg.decode("utf-8", "replace")
        if detail.startswith("E:"):
            sys.exit(detail[2:])
        sys.exit("Failed to start classic session worker")

    os.close(r_fd)
    os.setsid()
    pid2 = os.fork()
    if pid2 > 0:
        os._exit(0)

    devnull = os.open(os.devnull, os.O_RDWR)
    try:
        os.dup2(devnull, 0)
        os.dup2(devnull, 1)
        os.dup2(devnull, 2)
    finally:
        if devnull > 2:
            os.close(devnull)

    code = serve_daemon(sock_path, scheme, host, port_str, user, idle_timeout, ready_fd=w_fd)
    os._exit(code)


def main():
    if len(sys.argv) >= 2 and sys.argv[1] in ("--daemon", "--daemon-fg"):
        if len(sys.argv) != 7:
            sys.exit("Usage: classic.py --daemon SOCK SCHEME HOST PORT USER")
        _, mode, sock_path, scheme, host, port, user = sys.argv
        launch_daemon(sock_path, scheme, host, port, user, foreground=(mode == "--daemon-fg"))
        return

    scheme, host, port, user, path, action, value, auth = sys.argv[1:]
    password = sys.stdin.read()
    if auth == "prompt":
        password = os.environ.get("TRANSFUSION_PASSWORD")
        if password is None:
            import getpass
            password = getpass.getpass(f"Password for {user}@{host}: ")
    adapter = WebDAV if scheme in ("http", "https") else FTP
    with closing(adapter(scheme, host, int(port) if port else None, user, password)) as server:
        if action in ("Delete", "Rename", "Move", "Duplicate"):
            server.manage(action, path, value)
        else:
            transfer(server, action.removesuffix("-r"), path, Path(value), action.endswith("-r"))


if __name__ == "__main__":
    try:
        main()
    except Exception as error:
        if isinstance(error, _handled_errors()):
            sys.exit(str(error) or "Server closed the connection")
        raise
