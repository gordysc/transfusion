"""Transfusion-owned OAuth profiles and ID-aware rclone operations."""
import base64
import collections
import concurrent.futures
import configparser
import fcntl
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import urllib.request

BACKENDS = {"dropbox": "dropbox", "gdrive": "drive", "box": "box",
            "onedrive": "onedrive", "business": "onedrive"}
TAG = " [drive-id="
TRANSFER_WORKERS = 8


def fail(message):
    raise SystemExit(message)


def valid_name(name):
    if not name or name in (".", "..") or re.search(r"[/\\\x00-\x1f\x7f]", name):
        fail("Unsafe cloud file name.")


def is_case_insensitive_dir(directory):
    """Probe whether the local filesystem treats sibling names case-insensitively."""
    probe_lower = directory / ".transfusion-case-probe"
    probe_upper = directory / ".TRANSFUSION-CASE-PROBE"
    try:
        probe_lower.touch(exist_ok=False)
        try:
            return probe_upper.exists()
        finally:
            probe_lower.unlink(missing_ok=True)
    except OSError:
        return sys.platform == "darwin"


class Drive:
    def __init__(self, scheme, account):
        self.scheme = scheme
        self.backend = BACKENDS[scheme]
        if not re.fullmatch("[a-z0-9][a-z0-9_-]{0,62}", account):
            fail("Use a lowercase account label with letters, digits, - or _.")
        data = ".local/share/transfusion" if sys.platform.startswith("linux") else "Library/Application Support/Transfusion"
        self.directory = Path.home() / data / "Drives" / scheme / account
        self.directory.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.config = self.directory / "account.conf"
        self.binary = next((str(p / "rclone") for p in (
            Path.home() / ".local/bin", Path("/opt/homebrew/bin"), Path("/usr/local/bin")
        ) if (p / "rclone").is_file()), "rclone")
        self._folder_cache = {}

    def run(self, *args, config=None):
        # Ignore global rclone settings, especially backend and token overrides.
        env = {k: v for k, v in os.environ.items() if not k.startswith("RCLONE_")}
        cmd = [self.binary, "--config", str(config or self.config), "--ask-password=false",
               "--retries=1", "--low-level-retries=2", *args]
        try:
            proc = subprocess.run(cmd, stdin=subprocess.DEVNULL, capture_output=True, env=env,
                                  timeout=300 if config else None)
        except FileNotFoundError:
            fail("Install rclone and make sure it is on PATH.")
        except subprocess.TimeoutExpired:
            fail("Sign-in timed out. Try Sign in again.")
        if proc.returncode:
            # Diagnostics can contain OAuth callback URLs and tokens.
            error = proc.stderr.lower()
            if b"aadsts" in error or b"consent" in error:
                fail("Microsoft consent required. Ask your administrator to approve rclone, then sign in again.")
            if any(s in error for s in (b"401", b"invalid_grant", b"revoked", b"expired", b"refresh token")):
                fail("Access expired or revoked. Sign in again with the same account label.")
            if any(s in error for s in (b"403", b"forbidden", b"permission", b"access_denied")):
                fail("Access denied. Check sharing permissions and app consent for this account.")
            if config:
                fail("Sign-in failed. Check browser consent and the selected account.")
            if proc.returncode in (3, 4) or any(s in error for s in (b"object not found", b"directory not found", b"file not found")):
                fail("Remote file not found.")
            fail("Transfer failed. Refresh the folder and check the path, access and network.")
        return proc.stdout

    def verify(self, file):
        config = configparser.ConfigParser(interpolation=None)
        config.read(file)
        if not config.has_section("account") or config["account"].get("type") != self.backend:
            fail("Sign in to this account before connecting.")
        if self.backend == "onedrive":
            expected = "personal" if self.scheme == "onedrive" else "business"
            if config["account"].get("drive_type") != expected or not config["account"].get("drive_id"):
                fail("Wrong Microsoft drive. Choose OneDrive for personal or OneDrive for Business for work or school.")

    def shutdown_rcd(self):
        session_file = self.directory / "rcd.json"
        activity_file = self.directory / "rcd.activity"
        try:
            data = json.loads(session_file.read_text())
        except (OSError, ValueError):
            session_file.unlink(missing_ok=True)
            activity_file.unlink(missing_ok=True)
            return
        session_file.unlink(missing_ok=True)
        activity_file.unlink(missing_ok=True)
        port = data.get("port")
        user = data.get("user", "")
        password = data.get("pass", "")
        if isinstance(port, int) and 0 < port <= 65535 and user and password:
            token = base64.b64encode(f"{user}:{password}".encode()).decode()
            req = urllib.request.Request(
                f"http://127.0.0.1:{port}/core/quit",
                data=b"{}",
                headers={"Authorization": "Basic " + token, "Content-Type": "application/json"},
            )
            try:
                urllib.request.urlopen(req, timeout=1).close()
            except OSError:
                pass

    def authorize(self):
        # A cancelled sign-in must leave the previous credentials untouched.
        with tempfile.TemporaryDirectory(dir=self.directory) as tmp:
            candidate = Path(tmp) / "new.conf"
            self.run("config", "create", "account", self.backend, "--no-output", config=candidate)
            self.verify(candidate)
            candidate.chmod(0o600)
            candidate.replace(self.config)

    def children(self, folder, flags):
        data = self.run("lsjson", "--no-mimetype", *flags, "account:" + folder)
        rows = json.loads(data)
        counts = collections.Counter(row["Name"] for row in rows)
        entries = {}
        for row in rows:
            name = row["Name"]
            valid_name(name)
            if counts[name] > 1 or TAG in name:
                if self.scheme != "gdrive" or not row.get("ID"):
                    fail("Ambiguous cloud names. Rename duplicates in the provider app.")
                name += TAG + row["ID"] + "]"
            valid_name(name)
            if name in entries:
                fail("Duplicate cloud IDs. Refresh and try again.")
            entries[name] = row
        return entries

    def folder(self, parts):
        if self.scheme not in ("gdrive", "box"):
            return "/".join(parts), []
        base_flags = ["--drive-skip-gdocs", "--drive-skip-shortcuts"] if self.scheme == "gdrive" else []
        key = tuple(parts)
        if key in self._folder_cache:
            return "", list(self._folder_cache[key])
        start = 0
        flags = list(base_flags)
        for i in range(len(parts) - 1, 0, -1):
            prefix = key[:i]
            if prefix in self._folder_cache:
                flags = list(self._folder_cache[prefix])
                start = i
                break
        for i in range(start, len(parts)):
            name = parts[i]
            row = self.children("", flags).get(name)
            if not row or not row["IsDir"] or not row.get("ID"):
                fail("Folder moved or missing. Refresh its parent.")
            flags = [f for f in flags if "-root-folder-id=" not in f]
            flags.append(f"--{self.backend}-root-folder-id=" + row["ID"])
            self._folder_cache[key[:i + 1]] = list(flags)
        self._folder_cache[key] = list(flags)
        return "", list(flags)

    def _inspect_remote_tree(self, folder, flags):
        remote = "account:" + folder
        data = self.run("lsjson", "--recursive", "--no-mimetype", "--no-modtime", *flags, remote)
        rows = json.loads(data)
        counts = collections.Counter()
        case_seen = set()
        has_case_collision = False
        has_gdrive_duplicates = False
        dirs = []
        has_files = False
        for row in rows:
            rel_path = row.get("Path", "")
            if not rel_path or rel_path.startswith("/") or rel_path.endswith("/") or "\\" in rel_path:
                fail("Unsafe cloud file name.")
            segs = rel_path.split("/")
            for seg in segs:
                valid_name(seg)
            name = row["Name"]
            valid_name(name)
            if segs[-1] != name:
                fail("Unsafe cloud file name.")
            parent = tuple(segs[:-1])
            key = (parent, name)
            counts[key] += 1
            if counts[key] > 1 or TAG in name:
                if self.scheme != "gdrive" or not row.get("ID"):
                    fail("Ambiguous cloud names. Rename duplicates in the provider app.")
                has_gdrive_duplicates = True
            cf_key = (tuple(s.casefold() for s in parent), name.casefold())
            if cf_key in case_seen:
                has_case_collision = True
            case_seen.add(cf_key)
            if row["IsDir"]:
                dirs.append(segs)
            else:
                has_files = True
        return dirs, has_files, has_case_collision, has_gdrive_duplicates

    def _get_recursive_gdrive_duplicates(self, root_flags, dest):
        tasks = []
        case_insensitive = None

        def walk(dir_flags, local_dir):
            nonlocal case_insensitive
            seen_cf = set()
            for label, row in self.children("", dir_flags).items():
                cf = label.casefold()
                if cf in seen_cf:
                    if case_insensitive is None:
                        case_insensitive = is_case_insensitive_dir(dest)
                    if case_insensitive:
                        fail("Conflicting local file names.")
                seen_cf.add(cf)
                child = local_dir / label
                if child.exists() or child.is_symlink():
                    fail("Conflicting local file names.")
                if row["IsDir"]:
                    if not row.get("ID"):
                        fail("Folder moved or missing. Refresh its parent.")
                    child.mkdir()
                    next_flags = [f for f in dir_flags if "-root-folder-id=" not in f]
                    next_flags.append("--drive-root-folder-id=" + row["ID"])
                    walk(next_flags, child)
                else:
                    if not row.get("ID"):
                        fail("Google Drive file missing. Refresh its folder.")
                    tasks.append((row["ID"], str(child.absolute())))

        walk(root_flags, dest)
        if not tasks:
            return
        if len(tasks) == 1:
            self.run("backend", "copyid", "account:", tasks[0][0], tasks[0][1])
            return
        with concurrent.futures.ThreadPoolExecutor(max_workers=min(TRANSFER_WORKERS, len(tasks))) as pool:
            futures = [pool.submit(self.run, "backend", "copyid", "account:", fid, local)
                       for fid, local in tasks]
            try:
                for fut in concurrent.futures.as_completed(futures):
                    fut.result()
            except BaseException:
                for fut in futures:
                    fut.cancel()
                raise

    def _get_recursive(self, parts, value):
        dest = Path(value)
        if dest.exists() or dest.is_symlink():
            raise FileExistsError(str(dest))
        folder, flags = self.folder(parts)
        dirs, has_files, has_case_collision, has_gdrive_duplicates = self._inspect_remote_tree(folder, flags)
        dest.mkdir()
        if has_gdrive_duplicates:
            self._get_recursive_gdrive_duplicates(flags, dest)
            return
        if has_case_collision and is_case_insensitive_dir(dest):
            dest.rmdir()
            fail("Conflicting local file names.")
        if has_files:
            remote = "account:" + folder
            self.run("copy", "--ignore-times", f"--transfers={TRANSFER_WORKERS}",
                     f"--checkers={TRANSFER_WORKERS}", *flags, remote, str(dest.absolute()))
        for segs in dirs:
            (dest / Path(*segs)).mkdir(parents=True, exist_ok=True)

    def _validate_local_tree(self, root_path):
        has_files = False
        has_dirs = False
        stack = [root_path]
        while stack:
            current = stack.pop()
            with os.scandir(current) as entries:
                for entry in entries:
                    valid_name(entry.name)
                    if self.scheme == "gdrive" and TAG in entry.name:
                        fail("Ambiguous or stale Google Drive name. Refresh and select an ID.")
                    if entry.is_symlink():
                        fail("Select a regular file or use -r for a folder.")
                    if entry.is_dir(follow_symlinks=False):
                        has_dirs = True
                        stack.append(Path(entry.path))
                    elif entry.is_file(follow_symlinks=False):
                        has_files = True
                    else:
                        fail("Select a regular file or use -r for a folder.")
        return has_files, has_dirs

    @staticmethod
    def item_version(row):
        if row["IsDir"]:
            return ""
        return f"drive:{row.get('Size', '')}:{row.get('ModTime', '')}:{row.get('ID', '')}"

    def list_tree(self, folder, flags):
        data = self.run("lsjson", "--recursive", "--no-mimetype", *flags, "account:" + folder)
        rows = json.loads(data)
        counts = collections.Counter()
        parsed = []
        for row in rows:
            rel_path = row.get("Path", "")
            if not rel_path or rel_path.startswith("/") or rel_path.endswith("/") or "\\" in rel_path:
                fail("Unsafe cloud file name.")
            segs = rel_path.split("/")
            for seg in segs:
                valid_name(seg)
            name = row["Name"]
            valid_name(name)
            if segs[-1] != name:
                fail("Unsafe cloud file name.")
            parent = tuple(segs[:-1])
            counts[(parent, name)] += 1
            parsed.append((parent, name, row))
        entries = []
        seen_paths = set()
        for parent, name, row in parsed:
            if counts[(parent, name)] > 1 or TAG in name:
                if self.scheme != "gdrive" or not row.get("ID"):
                    fail("Ambiguous cloud names. Rename duplicates in the provider app.")
                if row["IsDir"]:
                    fail("Duplicate Google Drive folders require per-folder listing.")
                name = name + TAG + row["ID"] + "]"
                valid_name(name)
            rel = "/".join((*parent, name)) if parent else name
            if rel in seen_paths:
                fail("Duplicate cloud IDs. Refresh and try again.")
            seen_paths.add(rel)
            entries.append(dict(
                name=rel,
                folder=bool(row["IsDir"]),
                size="" if row["IsDir"] else str(row["Size"]),
                link=bool(row.get("IsLink", False)),
                version=self.item_version(row),
            ))
        return entries

    def execute(self, parts, action, value):
        if action == "ls":
            rows = self.children(*self.folder(parts))
            print(json.dumps([dict(name=k, folder=v["IsDir"], size=str(v["Size"]) if not v["IsDir"] else "",
                                   version=self.item_version(v))
                              for k, v in rows.items()], ensure_ascii=False))
            return
        if action == "ls-tree":
            entries = self.list_tree(*self.folder(parts))
            print(json.dumps(entries, ensure_ascii=False))
            return
        if action == "get-r":
            self._get_recursive(parts, value)
            return
        if not parts:
            fail("Choose a path below the drive root.")
        folder, flags = self.folder(parts[:-1])
        name = parts[-1]
        target = "account:" + (folder + "/" if folder else "") + name
        local = str(Path(value).absolute())
        if action == "version" and self.scheme not in ("gdrive", "box"):
            data = self.run("lsjson", "--stat", "--no-mimetype", *flags, target)
            row = json.loads(data)
            if row.get("IsDir"):
                fail("Expected a regular remote file.")
            print(json.dumps(dict(etag=self.item_version(row), size=int(row.get("Size") or 0)), ensure_ascii=False))
            return
        row = None
        if self.scheme == "gdrive" or action == "version":
            rows = self.children(folder, flags)
            row = rows.get(name)
            if self.scheme == "gdrive":
                if not row and (TAG in name or any(item["Name"] == name for item in rows.values())):
                    fail("Ambiguous or stale Google Drive name. Refresh and select an ID.")
                if row and TAG in name and action not in ("get", "version"):
                    fail("Rename duplicate items in Google Drive before modifying them.")
        if action == "version":
            if not row:
                fail("Remote file not found.")
            if row["IsDir"]:
                fail("Expected a regular remote file.")
            print(json.dumps(dict(etag=self.item_version(row), size=int(row.get("Size") or 0)), ensure_ascii=False))
            return
        if action == "get":
            if self.scheme == "gdrive":
                if not row or row["IsDir"] or not row.get("ID"):
                    fail("Google Drive file missing. Refresh its folder.")
                self.run("backend", "copyid", "account:", row["ID"], local)
            else:
                self.run("copyto", "--ignore-times", *flags, target, local)
        elif action in ("put", "put-r"):
            recursive = action == "put-r"
            local_path = Path(local)
            if local_path.is_symlink() or not (local_path.is_dir() if recursive else local_path.is_file()):
                fail("Select a regular file or use -r for a folder.")
            if recursive and self.scheme == "gdrive":
                if row:
                    fail("Use a new Google Drive folder for recursive uploads.")
                has_files, has_dirs = self._validate_local_tree(local_path)
                self.run("mkdir", *flags, target)
                if has_files or has_dirs:
                    created = self.children(folder, flags).get(name)
                    if not created or not created["IsDir"] or not created.get("ID"):
                        fail("Folder moved or missing. Refresh its parent.")
                    dest_flags = [f for f in flags if "-root-folder-id=" not in f]
                    dest_flags.append("--drive-root-folder-id=" + created["ID"])
                    self._folder_cache[tuple(parts)] = list(dest_flags)
                    self.run("copy", "--ignore-times", f"--transfers={TRANSFER_WORKERS}",
                             f"--checkers={TRANSFER_WORKERS}", "--create-empty-src-dirs",
                             *dest_flags, local, "account:")
            elif recursive:
                self.run("copy", "--ignore-times", f"--transfers={TRANSFER_WORKERS}",
                         f"--checkers={TRANSFER_WORKERS}", "--create-empty-src-dirs",
                         *flags, local, target)
            else:
                self.run("copyto", "--ignore-times", *flags, local, target)
        elif action in ("mkdir", "rmdir", "Delete"):
            self.run("deletefile" if action == "Delete" else action, *flags, target)
        elif action in ("Rename", "Move", "Duplicate"):
            if self.scheme == "gdrive" and TAG in value:
                fail("Use an unambiguous Google Drive destination.")
            if self.scheme == "gdrive":
                # A path-based move could otherwise address a different duplicate parent.
                if TAG in "/".join(parts):
                    fail("Rename duplicate folders in Google Drive before moving files.")
                if not row or not row.get("ID"):
                    fail("Refresh the Google Drive folder.")
                self.run("backend", "copyid" if action == "Duplicate" else "moveid",
                         "account:", row["ID"], "account:" + value)
            else:
                self.run("copyto" if action == "Duplicate" else "moveto", "--immutable",
                         "account:" + "/".join(parts), "account:" + value)
        else:
            fail("Unsupported cloud operation.")


def main():
    os.umask(0o077)
    scheme, account, path, action, value = sys.argv[1:]
    drive = Drive(scheme, account)
    parts = path.rstrip("/").split("/") if path else []
    for part in parts:
        valid_name(part)
    is_auth = action in ("signin", "signout")
    with (drive.directory / "lock").open("a") as lock:
        # Hold LOCK_EX only during signin/signout so concurrent fallback ops never serialize.
        fcntl.flock(lock, fcntl.LOCK_EX if is_auth else fcntl.LOCK_SH)
        if action == "signout":
            drive.shutdown_rcd()
            for file in (drive.config, drive.config.with_suffix(".conf.old")):
                file.unlink(missing_ok=True)
            return
        if action == "signin":
            drive.shutdown_rcd()
            drive.authorize()
            return
        drive.verify(drive.config)
        drive.execute(parts, action, value)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, configparser.Error):
        fail("Cannot read the drive response or local files. Check paths, permissions and sign-in.")
