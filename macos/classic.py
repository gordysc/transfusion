"""One storage operation per process. Only listing metadata goes to stdout."""
import base64
import ftplib
import getpass
import http.client
import json
import os
import re
import shutil
import socket
import ssl
import sys
import tempfile
import xml.etree.ElementTree as ET
from contextlib import closing
from pathlib import Path
from urllib.parse import quote, unquote, urlsplit

TIMEOUT = 30
FTP_BLOCK_SIZE = 262144
DAV_BLOCK_SIZE = 1024 * 1024


def tls_context():
    return ssl.create_default_context(cafile=os.environ.get("TRANSFUSION_CA_FILE"))


def entry(name, folder, size="", version=""):
    if not name or name in (".", "..") or "/" in name or re.search(r"[\x00-\x1f\x7f]", name):
        raise ValueError("Unsafe remote filename")
    return dict(name=name, folder=folder, size="" if folder else size, version="" if folder else version)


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


class FTP:
    def __init__(self, scheme, host, port, user, password):
        secure = scheme != "ftp"
        self.client = c = (SecureFTP(context=tls_context(), timeout=TIMEOUT)
                           if secure else ftplib.FTP(timeout=TIMEOUT))
        if scheme == "ftpsi":
            c.connect_implicit(host, port or 990)
        else:
            c.connect(host, port or 21)
        c.login(user, password)
        if secure:
            c.prot_p()

    def close(self):
        self.client.close()

    def listing(self, path):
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
        self.client.storbinary("STOR " + path, file, blocksize=FTP_BLOCK_SIZE)

    def get(self, path, file):
        self.client.retrbinary("RETR " + path, file.write, blocksize=FTP_BLOCK_SIZE)

    def manage(self, action, path, target):
        if action == "Delete":
            self.client.delete(path)
        elif action == "Duplicate":
            with tempfile.TemporaryFile() as tmp:
                self.get(path, tmp)
                tmp.seek(0)
                self.put(target, tmp)
        else:
            self.client.rename(path, target)


DAV = "{DAV:}"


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


def dav_entries(data, base):
    if b"<!DOCTYPE" in data.upper() or b"\0" in data:
        raise ValueError("Unsupported WebDAV XML")
    root = ET.fromstring(data)
    if root.tag != DAV + "multistatus":
        raise ValueError("Expected a WebDAV multistatus response")
    for response in root.findall(DAV + "response"):
        href = response.findtext(DAV + "href")
        if not href:
            raise ValueError("Missing WebDAV resource URL")
        raw = urlsplit(href).path.rstrip("/")
        parent, _, leaf = raw.rpartition("/")
        if unquote(raw, errors="strict") == base.rstrip("/"):
            continue
        if "/" in raw and unquote(parent, errors="strict") != base.rstrip("/"):
            raise ValueError("WebDAV returned a path outside this collection")
        folder, size, ver = dav_prop(response)
        yield entry(unquote(leaf, errors="strict"), folder, size, ver)


class WebDAV:
    def __init__(self, scheme, host, port, user, password):
        self.origin = scheme + "://" + host + (":" + str(port) if port else "")
        if scheme == "https":
            self.client = http.client.HTTPSConnection(host, port, timeout=TIMEOUT, context=tls_context(),
                                                      blocksize=DAV_BLOCK_SIZE)
        else:
            self.client = http.client.HTTPConnection(host, port, timeout=TIMEOUT, blocksize=DAV_BLOCK_SIZE)
        self.headers = {}
        if user:
            token = base64.b64encode((user + ":" + password).encode()).decode()
            self.headers["Authorization"] = "Basic " + token

    def close(self):
        self.client.close()

    def request(self, method, path, body=None, **headers):
        self.client.request(method, quote(path), body, {**self.headers, **headers})
        response = self.client.getresponse()
        expected = {"PROPFIND": (207,), "GET": (200,)}.get(method, (200, 201, 204))
        if response.status not in expected:
            raise ValueError(f"WebDAV {method} failed ({response.status} {response.reason}). "
                             "Check the collection path, credentials and permissions.")
        return response

    def listing(self, path):
        body = (b'<propfind xmlns="DAV:"><prop><resourcetype/>'
                b'<getcontentlength/><getetag/><getlastmodified/></prop></propfind>')
        with self.request("PROPFIND", path.rstrip("/") + "/", body, Depth="1",
                          **{"Content-Type": "application/xml"}) as response:
            yield from dav_entries(response.read(16 * 1024 * 1024), path)

    def version(self, path):
        body = (b'<propfind xmlns="DAV:"><prop><resourcetype/>'
                b'<getcontentlength/><getetag/><getlastmodified/></prop></propfind>')
        with self.request("PROPFIND", path, body, Depth="0",
                          **{"Content-Type": "application/xml"}) as response:
            data = response.read(1024 * 1024)
        if b"<!DOCTYPE" in data.upper() or b"\0" in data:
            raise ValueError("Unsupported WebDAV XML")
        root = ET.fromstring(data)
        if root.tag != DAV + "multistatus":
            raise ValueError("Expected a WebDAV multistatus response")
        responses = root.findall(DAV + "response")
        if len(responses) != 1:
            raise ValueError("Remote file not found")
        folder, size, ver = dav_prop(responses[0])
        if folder:
            raise ValueError("Expected a regular remote file")
        return dict(etag=ver, size=int(size or 0))

    def rmdir(self, path):
        raise ValueError("WebDAV cannot guarantee an empty-only directory deletion")

    def mkdir(self, path):
        self.request("MKCOL", path.rstrip("/") + "/").close()

    def put(self, path, file):
        length = os.fstat(file.fileno()).st_size
        self.request("PUT", path, file, **{"Content-Length": str(length)}).close()

    def get(self, path, file):
        with self.request("GET", path) as response:
            shutil.copyfileobj(response, file, length=DAV_BLOCK_SIZE)
            if response.length:
                raise ValueError("Incomplete WebDAV download")

    def manage(self, action, path, target):
        self.client.timeout = 600
        if self.client.sock is not None:
            self.client.sock.settimeout(600)
        if action == "Delete":
            self.request("DELETE", path).close()
        else:
            method = "COPY" if action == "Duplicate" else "MOVE"
            self.request(method, path, Destination=self.origin + quote(target), Overwrite="F").close()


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
            if not local.is_dir():
                raise ValueError("Select a directory for recursive upload")
            server.mkdir(path)
            for child in local.iterdir():
                name = entry(child.name, child.is_dir())["name"]
                transfer(server, action, path + "/" + name, child, child.is_dir())
        elif local.is_file():
            with local.open("rb") as file:
                server.put(path, file)
        else:
            raise ValueError("Select a regular file or use -r for a directory")
    elif recursive:
        local.mkdir()
        for item in server.listing(path):
            name = item["name"]
            child = local / name
            if child.exists() or child.is_symlink():
                raise ValueError("Conflicting names in remote directory")
            transfer(server, action, path.rstrip("/") + "/" + name, child, item["folder"])
    else:
        with tempfile.NamedTemporaryFile(dir=local.parent, prefix=local.name + ".", delete=False) as file:
            try:
                server.get(path, file)
                file.close()
                os.replace(file.name, local)
            finally:
                Path(file.name).unlink(missing_ok=True)


def main():
    scheme, host, port, user, path, action, value, auth = sys.argv[1:]
    password = sys.stdin.read()
    if auth == "prompt":
        password = os.environ.get("TRANSFUSION_PASSWORD")
        if password is None:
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
    except (OSError, ValueError, EOFError, ftplib.Error, http.client.HTTPException, ET.ParseError) as error:
        sys.exit(str(error) or "Server closed the connection")
