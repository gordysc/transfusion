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
if os.environ.get("FAIL_ON_CMD") and args and args[0] == os.environ["FAIL_ON_CMD"]:
    sys.exit("network drop PRIVATE")
if args[:2] == ["backend", "copyid"]:
    assert args[2] == "account:"
    if os.environ.get("FAIL_COPYID") and args[3] == os.environ["FAIL_COPYID"]:
        sys.exit("mid-transfer failure PRIVATE")
    Path(args[4]).write_bytes((root / args[3]).read_bytes())
    sys.exit()
if args[0] == "lsjson" and "--recursive" in args and os.environ.get("UNSAFE"):
    bad = os.environ["UNSAFE"]
    print(json.dumps([dict(Path=bad, Name=bad.split("/")[-1], ID="x", Size=3, IsDir=False)]))
    sys.exit()
if args[0] == "lsjson" and os.environ.get("CASE_COLLISION"):
    print(json.dumps([
        dict(Path="File.txt", Name="File.txt", ID="c1", Size=1, IsDir=False),
        dict(Path="file.txt", Name="file.txt", ID="c2", Size=1, IsDir=False),
    ]))
    sys.exit()
if args[0] == "lsjson" and os.environ.get("DUP_TREE"):
    manifest = json.loads(Path(os.environ["DUP_TREE"]).read_text())
    rid = ""
    for a in args:
        if a.startswith("--drive-root-folder-id="):
            rid = a.split("=", 1)[1]
    key = rid or "__root__"
    if "--recursive" in args:
        print(json.dumps(manifest["recursive"].get(key, [])))
    else:
        print(json.dumps(manifest["direct"].get(key, [])))
    sys.exit()
if args[0] == "lsjson" and os.environ.get("DUPLICATES"):
    print(json.dumps([dict(Path="same", Name="same", ID=k, Size=3, IsDir=False) for k in ("a","b")]))
    sys.exit()
if args[0] == "lsjson" and os.environ.get("BOX"):
    if "--box-root-folder-id=123" in args:
        print("[]")
    else:
        assert args[-1] == "account:"
        print('[{"Path":"Team","Name":"Team","ID":"123","Size":0,"IsDir":true}]')
    sys.exit()
root_id = ""
clean = []
for a in args:
    if a.startswith("--drive-root-folder-id=") or a.startswith("--box-root-folder-id="):
        root_id = a.split("=", 1)[1]
    elif a in ("--drive-skip-gdocs", "--drive-skip-shortcuts"):
        continue
    else:
        clean.append(a)
base = root / root_id if root_id else root
mapped = [str(base / a[8:].lstrip("/")) if a.startswith("account:") else a for a in clean]
if mapped[0] == "lsjson":
    import subprocess
    data = json.loads(subprocess.check_output([os.environ["REAL"], "--config=/dev/null", *mapped]))
    for row in data:
        rel = row.get("Path", row["Name"])
        row["ID"] = (root_id + "/" + rel).strip("/") if root_id else rel
    print(json.dumps(data))
else:
    os.execv(os.environ["REAL"], ["rclone", "--config=/dev/null", *mapped])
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
    tree = home / "tree"
    (tree / "nested" / "empty").mkdir(parents=True)
    (tree / "top.txt").write_text("top-data")
    (tree / "nested" / "deep ☃.bin").write_bytes(b"deep-bytes")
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
        # Recursive upload + download with nested files and empty dirs.
        remote_dir = scheme + "-tree"
        call("-r", "put", tree, root + remote_dir)
        tree_entries = json.loads(call("entries-tree", root + remote_dir))
        tree_map = {row["name"]: row for row in tree_entries}
        assert "top.txt" in tree_map and not tree_map["top.txt"]["folder"] and tree_map["top.txt"]["version"].startswith("drive:")
        assert "nested/deep ☃.bin" in tree_map and not tree_map["nested/deep ☃.bin"]["folder"]
        assert "nested/empty" in tree_map and tree_map["nested/empty"]["folder"]
        call("entries-tree", root + remote_dir, UNSAFE="../escape", error="Unsafe cloud file name")
        out_tree = home / ("out-" + scheme)
        call("-r", "get", root + remote_dir, out_tree)
        assert (out_tree / "top.txt").read_text() == "top-data"
        assert (out_tree / "nested" / "deep ☃.bin").read_bytes() == b"deep-bytes"
        assert (out_tree / "nested" / "empty").is_dir()
        # Existing destination must fail without overwriting.
        call("-r", "get", root + remote_dir, out_tree, error="Cannot read")
        shutil.rmtree(out_tree)
        # Unsafe filenames and mid-transfer failures must fail cleanly.
        call("-r", "get", root + remote_dir, home / ("bad1-" + scheme), UNSAFE="../escape", error="Unsafe cloud file name")
        call("-r", "get", root + remote_dir, home / ("bad2-" + scheme), UNSAFE="bad\x07name", error="Unsafe cloud file name")
        call("-r", "get", root + remote_dir, home / ("fail-" + scheme), FAIL_ON_CMD="copy", error="Transfer failed")
        if scheme == "dropbox":
            (files / name).rename(files / "moved")
            listing = call("ls", root)
            assert name.encode() not in listing and b"moved" in listing
            call("-r", "get", root, home / "dup-dropbox", DUPLICATES="1", error="Ambiguous cloud names")
            # Case-insensitive local FS collision check (macOS APFS).
            probe = home / "case-check"
            probe.mkdir()
            (probe / "a").touch()
            if (probe / "A").exists():
                call("-r", "get", root, home / "case-out", CASE_COLLISION="1", error="Conflicting local file names")
        if scheme == "box":
            assert call("entries", root + "Team", BOX="1") == b"[]"
            call("-r", "get", root, home / "dup-box", DUPLICATES="1", error="Ambiguous cloud names")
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
            # Recursive download of Google Drive tree with duplicate sibling files & folders.
            (files / "fa").write_text("alpha")
            (files / "fb").write_text("beta")
            manifest = home / "dup-tree.json"
            manifest.write_text(json.dumps({
                "direct": {
                    "__root__": [
                        dict(Path="same.txt", Name="same.txt", ID="a", Size=1, IsDir=False),
                        dict(Path="same.txt", Name="same.txt", ID="b", Size=1, IsDir=False),
                        dict(Path="sub", Name="sub", ID="d1", Size=0, IsDir=True),
                        dict(Path="sub", Name="sub", ID="d2", Size=0, IsDir=True),
                    ],
                    "d1": [dict(Path="one.txt", Name="one.txt", ID="fa", Size=5, IsDir=False)],
                    "d2": [dict(Path="two.txt", Name="two.txt", ID="fb", Size=4, IsDir=False)],
                },
                "recursive": {
                    "__root__": [
                        dict(Path="same.txt", Name="same.txt", ID="a", Size=1, IsDir=False),
                        dict(Path="same.txt", Name="same.txt", ID="b", Size=1, IsDir=False),
                        dict(Path="sub", Name="sub", ID="d1", Size=0, IsDir=True),
                        dict(Path="sub", Name="sub", ID="d2", Size=0, IsDir=True),
                        dict(Path="sub/one.txt", Name="one.txt", ID="fa", Size=5, IsDir=False),
                        dict(Path="sub/two.txt", Name="two.txt", ID="fb", Size=4, IsDir=False),
                    ],
                },
            }))
            dup_out = home / "dup-gdrive"
            call("entries-tree", root, DUP_TREE=str(manifest), error="Duplicate Google Drive folders")
            call("-r", "get", root, dup_out, DUP_TREE=str(manifest))
            assert (dup_out / "same.txt [drive-id=a]").read_text() == "a"
            assert (dup_out / "same.txt [drive-id=b]").read_text() == "b"
            assert (dup_out / "sub [drive-id=d1]" / "one.txt").read_text() == "alpha"
            assert (dup_out / "sub [drive-id=d2]" / "two.txt").read_text() == "beta"
            # Mid-transfer failure in parallel copyid pool.
            call("-r", "get", root, home / "dup-fail", DUP_TREE=str(manifest), FAIL_COPYID="fb", error="Transfer failed")
            # Symlink inside local tree must be rejected on gdrive put -r.
            sym_tree = home / "sym-tree"
            sym_tree.mkdir()
            (sym_tree / "link").symlink_to(source)
            call("-r", "put", sym_tree, root + "sym-dest", error="Select a regular file")
            # Existing destination folder must be rejected on gdrive put -r.
            call("-r", "put", tree, root + remote_dir, error="Use a new Google Drive folder")
        call("ls", root, ERROR="invalid_grant", error="revoked")
        call("put", source, root + name, ERROR="403", error="Access denied")
        call("signout", root)
        call("ls", root, error="Sign in")
        print(scheme, "passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        test(Path(tmp))
