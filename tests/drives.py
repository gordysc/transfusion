"""Compiled-client tests. Simulate OAuth and remote metadata, use rclone for local transfers."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

FAKE = r'''#!/usr/bin/python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
config = Path(args[args.index("--config")+1])
args = args[5:]
root = Path.home() / "files"
if args[:3] == ["config", "create", "account"]:
    assert args[4] == "--no-output"
    config.write_text("[account]\ntype = "+args[3]+"\ndrive_id = abc\ndrive_type = "+os.environ["KIND"]+"\n")
    sys.exit()
if os.environ.get("ERROR"):
    sys.exit(os.environ["ERROR"] + " PRIVATE")
if args[:2] == ["backend", "copyid"]:
    assert args[2] == "account:"
    Path(args[4]).write_bytes((root / args[3]).read_bytes())
    sys.exit()
if args[0] == "lsjson" and os.environ.get("DUPLICATES"):
    print(json.dumps([dict(Name="same", ID=k, Size=3, IsDir=False) for k in ("a","b")]))
    sys.exit()
if args[0] == "lsjson" and os.environ.get("BOX"):
    if "--box-root-folder-id=123" in args:
        print("[]")
    else:
        assert args[-1] == "account:"
        print('[{"Name":"Team","ID":"123","Size":0,"IsDir":true}]')
    sys.exit()
args = [str(root/a[8:]) if a.startswith("account:") else a for a in args]
if args[0] == "lsjson":
    import subprocess
    data = json.loads(subprocess.check_output([os.environ["REAL"], "--config=/dev/null", *args]))
    for row in data:
        row["ID"] = row["Name"]
    print(json.dumps(data))
else:
    os.execv(os.environ["REAL"], ["rclone", "--config=/dev/null", *args])
'''


def test(home):
    binary = os.environ.get("TF_BINARY", "./transfusion")
    fake = home / ".local/bin/rclone"
    fake.parent.mkdir(parents=True)
    fake.write_text(FAKE)
    fake.chmod(0o700)
    env = dict(HOME=str(home), PATH="/usr/bin:/bin", REAL=shutil.which("rclone"), KIND="personal")

    def call(*args, error="", **options):
        result = subprocess.run([binary, *args], env={**env, **options}, capture_output=True, timeout=20)
        if error:
            assert result.returncode and error in result.stderr.decode() and b"PRIVATE" not in result.stderr, result
        else:
            assert result.returncode == 0, result
        return result.stdout

    source = home / "input"
    source.write_bytes(os.urandom(8193))
    files = home / "files"
    files.mkdir()
    dest = home / "output"
    for scheme in ("dropbox", "onedrive", "business", "box", "gdrive"):
        root = scheme + "://demo/"
        env["KIND"] = "business" if scheme == "business" else "personal"
        call("signin", root)
        if scheme in ("business", "onedrive"):
            call("signin", root, KIND="personal" if scheme == "business" else "business", error="Wrong Microsoft")
        name = scheme + " ☃.bin"
        call("put", source, root + name)
        assert name.encode() in call("ls", root)
        call("get", root + name, dest)
        assert dest.read_bytes() == source.read_bytes()
        dest.unlink()
        if scheme == "dropbox":
            (files / name).rename(files / "moved")
            listing = call("ls", root)
            assert name.encode() not in listing and b"moved" in listing
        if scheme == "box":
            assert call("entries", root + "Team", BOX="1") == b"[]"
        if scheme == "business":
            call("ls", root, ERROR="AADSTS65001", error="consent")
        if scheme == "gdrive":
            for key in ("a", "b"):
                (files / key).write_text(key)
            rows = json.loads(call("entries", root, DUPLICATES="1"))
            assert len(rows) == 2
            for key, item in zip(("a", "b"), rows):
                call("get", root + item["name"], dest, DUPLICATES="1")
                assert dest.read_text() == key
                dest.unlink()
            call("get", root + "same", dest, DUPLICATES="1", error="Ambiguous")
        call("ls", root, ERROR="invalid_grant", error="revoked")
        call("put", source, root + name, ERROR="403", error="Access denied")
        call("signout", root)
        call("ls", root, error="Sign in")
        print(scheme, "passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        test(Path(tmp))
