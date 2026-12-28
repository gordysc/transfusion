"""Exercise the compiled client with real AWS CLI and rclone processes, no cloud accounts."""
import concurrent.futures
import hashlib
import json
import os
import shutil
import signal
import stat
import subprocess
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlsplit


class Swift(BaseHTTPRequestHandler):
    """Minimal local identity catalog and object API for rclone's Swift backend."""
    objects = {}

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", **headers):
        if isinstance(body, (dict, list)):
            body = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        for key, value in headers.items():
            self.send_header(key, value)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_POST(self):
        auth = json.loads(self.rfile.read(int(self.headers["Content-Length"])))["auth"]
        if auth.get("tenantName") != "team":
            return self.reply(403)
        endpoint = {"region": "DFW", "publicURL": self.server.base + "/v1/team"}
        self.reply(200, {"access": {"token": {"id": "demo", "expires": "2099-01-01T00:00:00Z"},
                                   "serviceCatalog": [{"type": "object-store", "name": "swift",
                                                       "endpoints": [endpoint]}]}})

    def serve(self):
        url = urlsplit(self.path)
        if self.headers.get("X-Auth-Token") != "demo" or not url.path.startswith("/v1/team/files"):
            return self.reply(403)
        name = unquote(url.path[len("/v1/team/files/"):])
        if not name:
            if self.command == "HEAD":
                return self.reply(204, **{"X-Container-Bytes-Used": "0", "X-Container-Object-Count": str(len(self.objects))})
            query = parse_qs(url.query)
            prefix = query.get("prefix", [""])[0]
            rows = []
            for key, data in self.objects.items():
                if not key.startswith(prefix):
                    continue
                if "delimiter" in query and "/" in key[len(prefix):]:
                    rows.append({"subdir": prefix + key[len(prefix):].split("/")[0] + "/"})
                else:
                    rows.append({"name": key, "bytes": len(data), "hash": hashlib.md5(data).hexdigest(),
                                 "last_modified": "2026-01-01T01:00:00.000000", "content_type": "text/plain"})
            return self.reply(200, rows)
        if self.command == "PUT":
            data = self.rfile.read(int(self.headers["Content-Length"]))
            self.objects[name] = data
            return self.reply(201, ETag=hashlib.md5(data).hexdigest())
        if name not in self.objects:
            return self.reply(404)
        data = self.objects[name]
        self.reply(200, data, ETag=hashlib.md5(data).hexdigest(),
                   **{"Content-Type": "application/octet-stream", "Last-Modified": self.date_time_string()})

    do_GET = do_HEAD = do_PUT = serve


def run_tests(tmp, server, mode):
    env = dict(PATH=os.environ["PATH"], HOME=str(tmp), RCLONE_CONFIG=str(tmp / "remotes"),
               AWS_CONFIG_FILE="/dev/null", AWS_SHARED_CREDENTIALS_FILE=str(tmp / "profiles"),
               AWS_EC2_METADATA_DISABLED="true", AWS_MAX_ATTEMPTS="1")
    source = tmp / "source"
    source.write_bytes(os.urandom(8193))

    def client(flags, *args, denied=False):
        result = subprocess.run([os.environ.get("TF_BINARY", "./transfusion"), *flags, *args], env=env, capture_output=True, timeout=40)
        if denied:
            assert result.returncode and b"denied" in result.stderr.lower(), result
        elif result.returncode:
            raise RuntimeError((args, result.stderr))
        return result.stdout

    def transfer(flags, base):
        name = "snow ☃.bin"
        target = base + "/nested/" + name
        client(flags, "put", source, target)
        assert b"nested/" in client(flags, "ls", base)
        assert name.encode() in client(flags, "ls", base + "/nested")
        dest = tmp / str(uuid.uuid4())
        client(flags, "get", target, dest)
        assert dest.read_bytes() == source.read_bytes()
        ver = json.loads(client(flags, "version-of", target))
        assert ver["etag"] and ver["size"] == len(source.read_bytes()), ver

    Path(env["RCLONE_CONFIG"]).write_text(f"""[demo]
type = swift
user = test
key = test
auth = {server.base}/v2.0
tenant = team
[az]
type = azureblob
use_emulator = true
[blocked]
type = azureblob
sas_url = http://127.0.0.1:10000/devstoreaccount1/files?sig=invalid&sp=rl&sv=2021-04-10&sr=c&se=2099-01-01
""")
    if mode in ("all", "swift"):
        env["TF_RCD_IDLE_SECONDS"] = "2"
        for scheme in ("swift", "rackspace"):
            flags = ["--profile", "demo", "--region", "DFW"]
            if scheme == "swift":
                flags += ["--project", "team"]
            Swift.objects.clear()
            transfer(flags, scheme + "://files")
            client(flags, "ls", scheme + "://denied", denied=True)
            print(scheme, "passed", flush=True)
        # Verify persistent rclone rcd session security (0600), concurrency, crash recovery, and idle exit.
        rcd_files = list(tmp.rglob("rcd.json"))
        assert len(rcd_files) == 1, rcd_files
        session_file = rcd_files[0]
        assert (stat.S_IMODE(session_file.stat().st_mode) & 0o077) == 0, oct(session_file.stat().st_mode)
        assert (stat.S_IMODE(session_file.parent.stat().st_mode) & 0o077) == 0, oct(session_file.parent.stat().st_mode)
        first_session = json.loads(session_file.read_text())
        first_pid = first_session["pid"]
        # Concurrent requests must succeed cleanly over the same persistent rcd PID.
        swift_flags = ["--profile", "demo", "--region", "DFW", "--project", "team"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as pool:
            futs = [
                pool.submit(client, swift_flags, "entries", "swift://files"),
                pool.submit(client, swift_flags, "entries", "swift://files/nested"),
                pool.submit(client, swift_flags, "version-of", "swift://files/nested/snow ☃.bin"),
                pool.submit(client, swift_flags, "ls", "swift://files"),
            ]
            for f in futs:
                f.result()
        assert json.loads(session_file.read_text())["pid"] == first_pid
        # Kill rclone rcd mid-session and verify transparent automatic restart with zero errors.
        os.kill(first_pid, signal.SIGKILL)
        time.sleep(0.1)
        assert b"nested/" in client(swift_flags, "ls", "swift://files")
        restarted_pid = json.loads(session_file.read_text())["pid"]
        assert restarted_pid != first_pid
        # Wait past TF_RCD_IDLE_SECONDS=2 and verify auto-exit with zero leaked rclone rcd process.
        deadline = time.monotonic() + 8.0
        exited = False
        while time.monotonic() < deadline:
            try:
                os.kill(restarted_pid, 0)
            except ProcessLookupError:
                exited = True
                break
            time.sleep(0.2)
        assert exited, f"rclone rcd pid {restarted_pid} leaked after idle timeout"
        assert not session_file.exists(), "rcd.json was not cleaned up after idle exit"
        print("rcd lifecycle passed", flush=True)
    if mode in ("all", "azure"):
        subprocess.run(["rclone", "mkdir", "az:files"], env=env, check=True)
        transfer(["--profile", "az"], "azure://files")
        client(["--profile", "blocked"], "ls", "azure://files", denied=True)
        print("azure passed", flush=True)
    if mode not in ("all", "s3"):
        return
    endpoint = "http://" + subprocess.check_output(["docker", "compose", "port", "rustfs", "9000"], text=True).strip()
    assert endpoint.startswith("http://127.0.0.1:")
    env["AWS_REAL"] = shutil.which("aws")
    env["TEST_ENDPOINT"] = endpoint
    Path(env["AWS_SHARED_CREDENTIALS_FILE"]).write_text(
        "[test]\naws_access_key_id=transfusion\naws_secret_access_key=transfusion-local\n"
        "[invalid]\naws_access_key_id=invalid\naws_secret_access_key=invalid\n")
    # Check the exact host and signing region before redirecting only the test AWS process to RustFS.
    shim = tmp / ".local/bin/aws"
    shim.parent.mkdir(parents=True)
    shim.write_text("""#!/usr/bin/python3
import os, sys
args = sys.argv[1:]
assert '--region=' + os.environ['ZONE'] in args
assert '--profile=test' in args or '--profile=invalid' in args
i = args.index('--endpoint-url=' + os.environ['EXPECTED'])
args[i] = '--endpoint-url=' + os.environ['TEST_ENDPOINT']
os.execv(os.environ['AWS_REAL'], ['aws', *args])
""")
    shim.chmod(0o700)
    account = "a" * 32
    for provider, zone, host in [
        ("rustfs", "us-east-1", endpoint), ("minio", "us-east-1", endpoint),
        ("b2", "us-west-004", "https://s3.us-west-004.backblazeb2.com"),
        ("dreamobjects", "us-east-005", "https://s3.us-east-005.dream.io"),
        ("spaces", "nyc3", "https://nyc3.digitaloceanspaces.com"),
        ("wasabi", "eu-central-1", "https://s3.eu-central-1.wasabisys.com"),
        ("r2", "auto", f"https://{account}.r2.cloudflarestorage.com"),
    ]:
        env.update(ZONE=zone, EXPECTED=host)
        # Local loopback presets exercise the direct SigV4 HTTP client; cloud hostnames use the AWS CLI shim redirect.
        if host == endpoint:
            env.pop("TRANSFUSION_S3_CLI", None)
        else:
            env["TRANSFUSION_S3_CLI"] = "1"
        flags = ["--provider", provider, "--profile", "test"]
        if provider == "r2":
            flags += ["--account", account]
        elif host == endpoint:
            flags += ["--endpoint-url", endpoint]
        elif provider != "dreamobjects":
            flags += ["--region", zone]
        base = "s3://transfusion/objects-" + str(uuid.uuid4())
        try:
            transfer(flags, base)
            if provider in ("b2", "dreamobjects"):
                client(["invalid" if v == "test" else v for v in flags], "ls", base, denied=True)
            print(provider, "passed", flush=True)
        finally:
            subprocess.run([env["AWS_REAL"], "--profile", "test", "--region", "us-east-1",
                            "--endpoint-url", endpoint, "s3", "rm", base + "/", "--recursive"], env=env, check=True)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as folder, ThreadingHTTPServer(("127.0.0.1", 0), Swift) as api:
        api.base = "http://127.0.0.1:" + str(api.server_port)
        threading.Thread(target=api.serve_forever, daemon=True).start()
        run_tests(Path(folder), api, os.environ.get("TEST_BACKEND", "all"))
