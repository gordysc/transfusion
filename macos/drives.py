"""Transfusion-owned OAuth profiles and ID-aware rclone operations."""
import collections
import configparser
import fcntl
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

BACKENDS = {"dropbox": "dropbox", "gdrive": "drive", "box": "box",
            "onedrive": "onedrive", "business": "onedrive"}
TAG = " [drive-id="


def fail(message):
    raise SystemExit(message)


def valid_name(name):
    if not name or name in (".", "..") or re.search(r"[/\\\x00-\x1f\x7f]", name):
        fail("Unsafe cloud file name.")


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
        flags = ["--drive-skip-gdocs", "--drive-skip-shortcuts"] if self.scheme == "gdrive" else []
        for name in parts:
            row = self.children("", flags).get(name)
            if not row or not row["IsDir"] or not row.get("ID"):
                fail("Folder moved or missing. Refresh its parent.")
            flags = [f for f in flags if "-root-folder-id=" not in f]
            flags.append(f"--{self.backend}-root-folder-id=" + row["ID"])
        return "", flags

    @staticmethod
    def item_version(row):
        if row["IsDir"]:
            return ""
        return f"drive:{row.get('Size', '')}:{row.get('ModTime', '')}:{row.get('ID', '')}"

    def execute(self, parts, action, value):
        if action == "ls":
            rows = self.children(*self.folder(parts))
            print(json.dumps([dict(name=k, folder=v["IsDir"], size=str(v["Size"]) if not v["IsDir"] else "",
                                   version=self.item_version(v))
                              for k, v in rows.items()], ensure_ascii=False))
            return
        if action == "get-r":
            dest = Path(value)
            dest.mkdir()
            for label, row in self.children(*self.folder(parts)).items():
                child = dest / label
                if child.exists() or child.is_symlink():
                    fail("Conflicting local file names.")
                self.execute(parts + [label], "get-r" if row["IsDir"] else "get", str(child))
            return
        if not parts:
            fail("Choose a path below the drive root.")
        folder, flags = self.folder(parts[:-1])
        name = parts[-1]
        target = "account:" + (folder + "/" if folder else "") + name
        local = str(Path(value).absolute())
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
            if not row or row["IsDir"]:
                fail("Remote file not found.")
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
            if Path(local).is_symlink() or not (Path(local).is_dir() if recursive else Path(local).is_file()):
                fail("Select a regular file or use -r for a folder.")
            if recursive and self.scheme == "gdrive":
                if row:
                    fail("Use a new Google Drive folder for recursive uploads.")
                self.run("mkdir", *flags, target)
                for child in Path(local).iterdir():
                    valid_name(child.name)
                    self.execute(parts + [child.name], "put-r" if child.is_dir() else "put", str(child))
            else:
                self.run("copy" if recursive else "copyto", "--ignore-times", *flags, local, target)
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
    with (drive.directory / "lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if action == "signout":
            for file in (drive.config, drive.config.with_suffix(".conf.old")):
                file.unlink(missing_ok=True)
            return
        if action == "signin":
            drive.authorize()
            return
        drive.verify(drive.config)
        drive.execute(parts, action, value)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError, configparser.Error):
        fail("Cannot read the drive response or local files. Check paths, permissions and sign-in.")
