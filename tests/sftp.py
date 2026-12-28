# /// script
# requires-python = ">=3.11"
# dependencies = ["asyncssh>=2.21.1,<3"]
# ///
"""Run with make test/integration."""
import asyncio
import os
from pathlib import Path
from tempfile import TemporaryDirectory

import asyncssh

BINARY = Path(__file__).resolve().parents[1] / "transfusion"


async def exercise(root):
    client = asyncssh.generate_private_key("ssh-ed25519")
    host = asyncssh.generate_private_key("ssh-ed25519")
    identity = root / "test key"
    client.write_private_key(identity)
    identity.chmod(0o600)
    remote = root / "remote"
    remote.mkdir()

    password_logins = []

    class Server(asyncssh.SSHServer):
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

        async def run(*args, expected=0):
            proc = await asyncio.create_subprocess_exec(
                BINARY, "-i", identity, "--known-hosts", known, *args, cwd=root,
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
            cwd=BINARY.parent, env=dict(os.environ, TRANSFUSION_TEST_DIR=str(root),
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
        print("SFTP integration passed")


if __name__ == "__main__":
    with TemporaryDirectory() as directory:
        asyncio.run(exercise(Path(directory)))
