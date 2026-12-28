# /// script
# requires-python = ">=3.11"
# dependencies = ["asyncssh>=2.21.1,<3"]
# ///
"""Run with make test/integration."""
import asyncio
import os
import socket
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory

import asyncssh

PROJECT = Path(__file__).resolve().parents[1]
BINARY = Path(os.environ.get("TRANSFUSION_DOCKER_BINARY", PROJECT / "transfusion")).resolve()


async def exercise(root):
    client = asyncssh.generate_private_key("ssh-ed25519")
    host = asyncssh.generate_private_key("ssh-ed25519")
    identity = root / "test key"
    client.write_private_key(identity)
    identity.chmod(0o600)
    remote = root / "remote"
    remote.mkdir()

    password_logins = []
    ssh_connections = []

    class Server(asyncssh.SSHServer):
        def connection_made(self, conn):
            ssh_connections.append(conn)

        def password_auth_supported(self):
            return True

        def validate_password(self, username, password):
            password_logins.append(username)
            return username == "tester" and password == "mock $ecret ' test"

        def public_key_auth_supported(self):
            return True

        def validate_public_key(self, username, key):
            return username == "tester" and key == client.convert_to_public()

    async with asyncssh.listen(
        "127.0.0.1", 0, server_factory=Server, server_host_keys=[host],
        sftp_factory=lambda channel: asyncssh.SFTPServer(channel, chroot=str(remote)),
    ) as server:
        port = server.get_port()
        url = f"sftp://tester@127.0.0.1:{port}"
        known = root / "known hosts"

        async def run(*args, expected=0, extra_env=None):
            env = dict(os.environ, **extra_env) if extra_env else None
            proc = await asyncio.create_subprocess_exec(
                BINARY, "-i", identity, "--known-hosts", known, *args, cwd=root, env=env,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            try:
                out, err = await asyncio.wait_for(proc.communicate(), 15)
            finally:
                if proc.returncode is None:
                    proc.kill()
                    await proc.wait()
            assert proc.returncode == expected, (args, proc.returncode, out, err)
            return out, err

        for name in ["localhost", "127.0.0.1"]:
            known.write_bytes(b"")
            await run("ls", url.replace("127.0.0.1", name))
            assert host.export_public_key().split()[1] in known.read_bytes()
        known.write_bytes(f"[127.0.0.1]:{port} ".encode() + client.export_public_key())
        _, err = await run("ls", url, expected=1)
        assert b"Host key verification failed" in err, err
        known.write_bytes(f"[127.0.0.1]:{port} ".encode() + host.export_public_key())
        await run("mkdir", url + "/incoming")
        data = bytes(range(256)) * 8192
        for name in ["two words.bin", "-dash", 'a"b', "café", "file[1]*?", r"back\slash", "hash#tag"]:
            (root / name).write_bytes(data)
            dest = url + "/~/incoming/" + name
            await run("put", name, dest)
            assert (remote / "incoming" / name).read_bytes() == data
            await run("get", dest, "local copy")
            assert (root / "local copy").read_bytes() == data
            (root / "local copy").unlink()
        (root / "downloads").mkdir()
        # OpenSSH invokes this test double instead of displaying a macOS dialog.
        helper = root / "test askpass"
        helper.write_text(r"""#!/bin/sh
echo "mock \$ecret ' test"
""")
        helper.chmod(0o700)
        gui = await asyncio.create_subprocess_exec(
            "blood", "test", "-k", "desktop SFTP round trip", "--show-output",
            cwd=PROJECT, env=dict(os.environ, TRANSFUSION_TEST_DIR=str(root),
                TRANSFUSION_TEST_PORT=str(port), BLOOD_NO_VERDICT_CACHE="1"),
        )
        assert await gui.wait() == 0
        assert (root / "downloads/two words.bin").read_bytes() == data
        for name in ["café", "-dash"]:
            assert (remote / name).read_bytes() == data
        assert password_logins == ["tester"], password_logins
        assert not (root / "mux").exists()
        async def password_cli(login, expected):
            proc = await asyncio.create_subprocess_exec(
                BINARY, "--password", "--known-hosts", known, "ls", login,
                env=dict(os.environ, SSH_ASKPASS=str(helper), SSH_ASKPASS_REQUIRE="force"),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            out, err = await asyncio.wait_for(proc.communicate(), 15)
            assert proc.returncode == expected, (out, err)
            assert b"mock $ecret" not in out + err
            return out

        assert b"incoming" in await password_cli(url, 0)
        await password_cli(url.replace("tester@", "unknown@"), 1)
        assert password_logins == ["tester", "tester", "unknown"]
        listing, _ = await run("ls", url + "/incoming")
        assert b"two words.bin" in listing
        entries_out, _ = await run("entries", url + "/incoming")
        import json
        entries = json.loads(entries_out)
        match = next(e for e in entries if e["name"] == "two words.bin")
        assert match["version"].startswith(f"sftp:{len(data)}:"), match
        ver_parts = match["version"].split(":")
        assert len(ver_parts) == 4 and ver_parts[3].isdigit() and int(ver_parts[3]) > 1_000_000_000, match
        ver_out, _ = await run("version-of", url + "/~/incoming/two words.bin")
        ver = json.loads(ver_out)
        assert ver["etag"] == match["version"] and ver["size"] == len(data), (ver, match)
        await run("version-of", url + "/incoming", expected=1)
        await run("version-of", url + "/missing", expected=1)
        await run("move-file", url + "/~/incoming/two words.bin", url + "/~/incoming/moved file.bin")
        assert (remote / "incoming" / "moved file.bin").read_bytes() == data
        assert not (remote / "incoming" / "two words.bin").exists()
        await run("move-file", url + "/~/incoming/moved file.bin", url + "/~/incoming/two words.bin")
        await run("get", url + "/missing", "absent", expected=1)
        assert not (root / "absent").exists()
        await run("put", "two words.bin", url + "/bad\nmkdir /injected", expected=2)
        assert not (remote / "injected").exists()
        (root / "tree/sub").mkdir(parents=True)
        (root / "tree/sub/empty").touch()
        await run("-r", "put", "tree", url + "/backup")
        await run("-r", "get", url + "/backup", "restored")
        assert (root / "restored/sub/empty").read_bytes() == b""

        # Key-auth persistent SFTP v3 daemon reuse + stale socket recovery + multi-op batching.
        mux_sock = root / "key-mux"
        mux_env = {"TF_WORKSPACE_SOCKET": str(mux_sock)}
        try:
            # 1. Stale Unix socket on disk is cleaned up and replaced cleanly.
            stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            stale.bind(str(mux_sock))
            stale.close()
            before_conns = len(ssh_connections)
            await run("entries", url + "/incoming", extra_env=mux_env)
            assert len(ssh_connections) == before_conns + 1, len(ssh_connections) - before_conns
            assert mux_sock.exists()
            assert (mux_sock.stat().st_mode & 0o777) == 0o600

            # 2. Subsequent key-auth ops reuse the live SFTP v3 session with zero new SSH handshakes.
            await run("entries", url + "/incoming", extra_env=mux_env)
            await run("put-batch",
                "two words.bin", url + "/incoming/batch one.bin",
                "-dash", url + "/incoming/-batch",
                "café", url + "/incoming/batch café",
                extra_env=mux_env)
            assert (remote / "incoming/batch one.bin").read_bytes() == data
            assert (remote / "incoming/-batch").read_bytes() == data
            assert (remote / "incoming/batch café").read_bytes() == data

            await run("get-batch",
                url + "/incoming/batch one.bin", "got one",
                url + "/incoming/batch café", "got cafe",
                extra_env=mux_env)
            assert (root / "got one").read_bytes() == data
            assert (root / "got cafe").read_bytes() == data

            # 3. Batched set-mode updates all valid files and reports structured partial failures accurately.
            sm_out, _ = await run("set-mode",
                url + "/incoming/batch one.bin", "640",
                url + "/incoming/no-such-file", "640",
                url + "/incoming/-batch", "600",
                expected=1, extra_env=mux_env)
            sm_report = json.loads(sm_out)
            assert sm_report["completed"] == 2, sm_report
            assert len(sm_report["failures"]) == 1 and sm_report["failures"][0]["index"] == 1, sm_report
            assert ((remote / "incoming/batch one.bin").stat().st_mode & 0o777) == 0o640
            assert ((remote / "incoming/-batch").stat().st_mode & 0o777) == 0o600

            # 4. Batched version-of checks regular files, missing paths, folders and symlinks in one mux call.
            (remote / "incoming/sym-dir").symlink_to(remote / "incoming")
            bv_out, _ = await run("version-of",
                url + "/incoming/batch one.bin",
                url + "/incoming/no-such-file",
                url + "/incoming",
                url + "/incoming/sym-dir",
                url + "/incoming/-batch",
                extra_env=mux_env)
            bv = json.loads(bv_out)
            assert len(bv) == 5, bv
            assert bv[0]["ok"] and bv[0]["size"] == len(data) and ":640:" in bv[0]["etag"], bv[0]
            assert not bv[1]["ok"] and ("not found" in bv[1]["error"].lower() or "no such" in bv[1]["error"].lower()), bv[1]
            assert not bv[2]["ok"] and "regular" in bv[2]["error"].lower(), bv[2]
            assert not bv[3]["ok"] and "regular" in bv[3]["error"].lower(), bv[3]
            assert bv[4]["ok"] and bv[4]["size"] == len(data) and ":600:" in bv[4]["etag"], bv[4]
            (remote / "incoming/sym-dir").unlink()

            # 5. Batched remove-file removes all valid files and reports structured partial failures accurately.
            rm_out, _ = await run("remove-file",
                url + "/incoming/batch one.bin",
                url + "/incoming/no-such-file",
                url + "/incoming/-batch",
                url + "/incoming/batch café",
                expected=1, extra_env=mux_env)
            rm_report = json.loads(rm_out)
            assert rm_report["completed"] == 3, rm_report
            assert len(rm_report["failures"]) == 1 and rm_report["failures"][0]["index"] == 1, rm_report
            assert not (remote / "incoming/batch one.bin").exists()
            assert not (remote / "incoming/-batch").exists()
            assert not (remote / "incoming/batch café").exists()

            # 5. Resumable offset read-range on SFTP + etag mismatch rejection + symlink rejection
            mid_start, mid_end = 100000, 350000
            await run("read-range", url + "/~/incoming/two words.bin", "slice.bin", f"{mid_start}-{mid_end}", ver["etag"], extra_env=mux_env)
            assert (root / "slice.bin").read_bytes() == data[mid_start:mid_end + 1]
            (root / "slice.bin").unlink()
            await run("read-range", url + "/~/incoming/two words.bin", "bad-etag.bin", "0-100", "sftp:stale", expected=1, extra_env=mux_env)
            assert not (root / "bad-etag.bin").exists()
            os.symlink(remote / "incoming" / "two words.bin", remote / "incoming" / "sym.bin")
            await run("version-of", url + "/~/incoming/sym.bin", expected=1, extra_env=mux_env)
            await run("read-range", url + "/~/incoming/sym.bin", "sym-out.bin", "0-10", "", expected=1, extra_env=mux_env)
            (remote / "incoming" / "sym.bin").unlink()

            # 6. Server-side duplicate (clone-file) over persistent SFTP v3 session
            await run("clone-file", url + "/~/incoming/two words.bin", url + "/~/incoming/dup.bin", extra_env=mux_env)
            assert (remote / "incoming" / "dup.bin").read_bytes() == data
            await run("remove-file", url + "/~/incoming/dup.bin", extra_env=mux_env)
            assert not (remote / "incoming" / "dup.bin").exists()

            # 7. Pipelined JSON sftp-batch over the same persistent SFTP v3 session
            batch_dir = root / "batch-local"
            batch_dir.mkdir()
            (remote / "batch-remote").mkdir()
            put_ops, mode_ops, get_ops, rm_ops = [], [], [], []
            for idx in range(10):
                payload = f"batch-file-{idx}-".encode() * 256
                src = batch_dir / f"b_{idx}.bin"
                src.write_bytes(payload)
                dst_url = f"{url}/batch-remote/b_{idx}.bin"
                put_ops.append(json.dumps({"op": "put", "local": str(src), "remote": dst_url}))
                mode_ops.append(json.dumps({"op": "set-mode", "remote": dst_url, "mode": "640"}))
                get_ops.append(json.dumps({"op": "get", "remote": dst_url, "local": str(batch_dir / f"got_{idx}.bin")}))
                rm_ops.append(json.dumps({"op": "remove-file", "remote": dst_url}))

            async def run_batch(lines):
                proc = await asyncio.create_subprocess_exec(
                    BINARY, "-i", identity, "--known-hosts", known, "sftp-batch", url,
                    cwd=root, env=dict(os.environ, **mux_env),
                    stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                )
                out, err = await asyncio.wait_for(proc.communicate(("\n".join(lines) + "\n").encode()), 15)
                assert proc.returncode == 0, (out, err)
                return json.loads(out)

            assert await run_batch(put_ops) == [""] * 10
            assert await run_batch(mode_ops) == [""] * 10
            for idx in range(10):
                assert ((remote / "batch-remote" / f"b_{idx}.bin").stat().st_mode & 0o777) == 0o640
            assert await run_batch(get_ops) == [""] * 10
            for idx in range(10):
                assert (batch_dir / f"got_{idx}.bin").read_bytes() == (batch_dir / f"b_{idx}.bin").read_bytes()
            assert await run_batch(rm_ops) == [""] * 10
            for idx in range(10):
                assert not (remote / "batch-remote" / f"b_{idx}.bin").exists()

            # 7b. Pipelined BFS entries-tree + level-pipelined -r get (nested dirs, empty dirs, symlink safety)
            walk_root = remote / "walk-tree"
            (walk_root / "alpha" / "deep").mkdir(parents=True)
            (walk_root / "alpha" / "empty-sub").mkdir(parents=True)
            (walk_root / "beta").mkdir(parents=True)
            (walk_root / "top.txt").write_bytes(b"top-data")
            (walk_root / "alpha" / "a1.txt").write_bytes(b"alpha-1")
            (walk_root / "alpha" / "deep" / "d1.txt").write_bytes(b"deep-1")
            (walk_root / "beta" / "empty.bin").write_bytes(b"")
            # Symlink pointing back to parent directory (cycle test: must be reported with link=True and NOT descended!)
            (walk_root / "alpha" / "loop-link").symlink_to(walk_root)

            tree_out, _ = await run("entries-tree", url + "/walk-tree", extra_env=mux_env)
            tree_items = json.loads(tree_out)
            by_name = {item["name"]: item for item in tree_items}
            assert set(by_name.keys()) == {
                "alpha",
                "alpha/deep",
                "alpha/empty-sub",
                "beta",
                "top.txt",
                "alpha/a1.txt",
                "alpha/deep/d1.txt",
                "alpha/loop-link",
                "beta/empty.bin",
            }, by_name.keys()
            assert by_name["alpha"]["folder"] and not by_name["alpha"]["link"]
            assert by_name["alpha/empty-sub"]["folder"] and not by_name["alpha/empty-sub"]["link"]
            assert by_name["alpha/loop-link"]["link"] and not by_name["alpha/loop-link"]["folder"]
            assert by_name["alpha/deep/d1.txt"]["size"] == "6" and by_name["alpha/deep/d1.txt"]["version"].startswith("sftp:6:")
            assert by_name["beta/empty.bin"]["size"] == "0" and by_name["beta/empty.bin"]["version"].startswith("sftp:0:")

            # Missing path fails cleanly and leaves daemon healthy
            await run("entries-tree", url + "/walk-tree/does-not-exist", expected=1, extra_env=mux_env)

            # Level-pipelined -r get restores all dirs (including empty) and files while skipping symlinks
            walk_restored = root / "walk-restored"
            await run("-r", "get", url + "/walk-tree", str(walk_restored), extra_env=mux_env)
            assert (walk_restored / "top.txt").read_bytes() == b"top-data"
            assert (walk_restored / "alpha" / "a1.txt").read_bytes() == b"alpha-1"
            assert (walk_restored / "alpha" / "deep" / "d1.txt").read_bytes() == b"deep-1"
            assert (walk_restored / "beta" / "empty.bin").read_bytes() == b""
            assert (walk_restored / "alpha" / "empty-sub").is_dir()
            assert not (walk_restored / "alpha" / "loop-link").exists()

            # 7c. Multi-window (> 64 files) sftp-batch put & get with 0-byte file and per-file error attribution
            mw_local = root / "mw-local"
            mw_local.mkdir()
            (remote / "mw-remote").mkdir()
            mw_put, mw_get = [], []
            for idx in range(70):
                p = mw_local / f"m_{idx:03d}.bin"
                p.write_bytes(b"" if idx == 0 else f"mw-{idx:03d}-payload".encode())
                dst = f"{url}/mw-remote/m_{idx:03d}.bin"
                mw_put.append(json.dumps({"op": "put", "local": str(p), "remote": dst}))
                mw_get.append(json.dumps({"op": "get", "remote": dst, "local": str(mw_local / f"dl_{idx:03d}.bin")}))
            # Insert one bad put (non-existent parent dir) at index 65 (in second window!)
            mw_put[65] = json.dumps({"op": "put", "local": str(mw_local / "m_065.bin"), "remote": f"{url}/no-such-dir/m_065.bin"})
            proc_mw = await asyncio.create_subprocess_exec(
                BINARY, "-i", identity, "--known-hosts", known, "sftp-batch", url,
                cwd=root, env=dict(os.environ, **mux_env),
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            mw_out, _ = await asyncio.wait_for(proc_mw.communicate(("\n".join(mw_put) + "\n").encode()), 15)
            assert proc_mw.returncode == 1
            mw_res = json.loads(mw_out)
            assert len(mw_res) == 70 and mw_res[65] != "", mw_res[65]
            assert all(mw_res[k] == "" for k in range(70) if k != 65)
            assert (remote / "mw-remote" / "m_000.bin").read_bytes() == b""
            assert (remote / "mw-remote" / "m_069.bin").read_bytes() == b"mw-069-payload"
            # Download all 69 uploaded files + 1 missing at index 65
            proc_mwg = await asyncio.create_subprocess_exec(
                BINARY, "-i", identity, "--known-hosts", known, "sftp-batch", url,
                cwd=root, env=dict(os.environ, **mux_env),
                stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            mwg_out, _ = await asyncio.wait_for(proc_mwg.communicate(("\n".join(mw_get) + "\n").encode()), 15)
            assert proc_mwg.returncode == 1
            mwg_res = json.loads(mwg_out)
            assert len(mwg_res) == 70 and mwg_res[65] != ""
            assert all(mwg_res[k] == "" for k in range(70) if k != 65)
            assert (mw_local / "dl_000.bin").read_bytes() == b""
            assert (mw_local / "dl_069.bin").read_bytes() == b"mw-069-payload"

            # All of the above operations reused the single persistent SFTP v3 session!
            assert len(ssh_connections) == before_conns + 1, len(ssh_connections) - before_conns

            # 8. Clean daemon shutdown via sftp-close removes socket cleanly
            close_proc = await asyncio.create_subprocess_exec(BINARY, "sftp-close", str(mux_sock), cwd=root)
            assert await close_proc.wait() == 0
            assert not mux_sock.exists()
        finally:
            if mux_sock.exists():
                subprocess.run([str(BINARY), "sftp-close", str(mux_sock)],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)
                subprocess.run(
                    ["/usr/bin/ssh", "-F", "/dev/null", "-S", str(mux_sock), "-O", "exit", "localhost"],
                    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3,
                )

        # Legacy fallback via TF_SFTP_LEGACY=1 remains functional (and rejects entries-tree cleanly for fallback)
        leg_out, _ = await run("ls", url + "/incoming", extra_env={"TF_SFTP_LEGACY": "1"})
        assert b"two words.bin" in leg_out
        await run("entries-tree", url + "/walk-tree", expected=2, extra_env={"TF_SFTP_LEGACY": "1"})

        # Persistent desktop SFTP management uses O(1) lstat check (collision on file/dir + rename).
        big = remote / "big"
        big.mkdir()
        (big / "file_0000.txt").write_bytes(b"existing")
        (big / "target.txt").write_bytes(b"hello")
        (big / "subdir").mkdir()
        key_copy = root / "id_ed25519"
        key_copy.write_bytes(identity.read_bytes())
        key_copy.chmod(0o600)
        mgmt = await asyncio.create_subprocess_exec(
            "blood", "test", "-k", "persistent desktop SFTP management", "--show-output",
            cwd=PROJECT,
            env=dict(
                os.environ,
                TF_PERSISTENT_SFTP_DIR=str(root),
                TF_PERSISTENT_SFTP_PORT=str(port),
                TF_PERSISTENT_SFTP_KNOWN=str(known),
                TF_PERSISTENT_CHECK_SUBDIR="1",
                BLOOD_NO_VERDICT_CACHE="1",
            ),
        )
        assert await mgmt.wait() == 0
        assert (big / "renamed.txt").read_bytes() == b"hello" and not (big / "target.txt").exists()

        # Plain http:// WebDAV version-of returns clean JSON on stdout without unencrypted stderr warning.
        import http.server
        import threading

        dav_body = b"plain-http-dav-payload"

        class DavHandler(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def log_message(self, fmt, *args):
                pass
            def do_PROPFIND(self):
                cl = int(self.headers.get("Content-Length", "0"))
                if cl > 0:
                    self.rfile.read(cl)
                xml = (
                    '<?xml version="1.0" encoding="utf-8"?>'
                    '<D:multistatus xmlns:D="DAV:"><D:response><D:href>/dav/report.txt</D:href>'
                    '<D:propstat><D:prop><D:resourcetype/>'
                    f'<D:getcontentlength>{len(dav_body)}</D:getcontentlength>'
                    '<D:getlastmodified>Mon, 28 Dec 2026 04:15:00 GMT</D:getlastmodified>'
                    '<D:getetag>"dav-1"</D:getetag></D:prop>'
                    '<D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>'
                ).encode()
                self.send_response(207)
                self.send_header("Content-Type", "application/xml; charset=utf-8")
                self.send_header("Content-Length", str(len(xml)))
                self.end_headers()
                self.wfile.write(xml)

        dav_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), DavHandler)
        dav_srv.daemon_threads = True
        dav_thread = threading.Thread(target=dav_srv.serve_forever, daemon=True)
        dav_thread.start()
        try:
            dav_proc = await asyncio.create_subprocess_exec(
                BINARY, "version-of", f"http://127.0.0.1:{dav_srv.server_address[1]}/dav/report.txt",
                cwd=root,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            dav_out, dav_err = await asyncio.wait_for(dav_proc.communicate(), 15)
            assert dav_proc.returncode == 0, (dav_out, dav_err)
            assert b"Warning:" not in dav_err, dav_err
            dav_ver = json.loads(dav_out)
            assert dav_ver["size"] == len(dav_body) and dav_ver["etag"].startswith("dav:"), dav_ver
        finally:
            dav_srv.shutdown()
            dav_srv.server_close()

        print("SFTP integration passed")


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        asyncio.run(exercise(Path(directory)))
