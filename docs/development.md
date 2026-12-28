# Development

## Building

Tested on macOS with Blood 0.0.25 and OpenSSH 10.6. The first build fetches
Blood’s pinned UI packages.

- `make app/open` builds `Transfusion.app`, signs it locally and launches it.
  You can move a copy to Applications.
- `./transfusion` also opens the GUI after a build. Keep `macos/askpass`
  and `assets/icon.png` alongside the source when running it. The app bundle
  includes its own copies.
- The Make targets run `blood pkg fetch` to verify the packages in
  `package.lock`. If a direct Blood command reports a missing package
  provenance receipt, run `make app/deps` before retrying.

## Make targets

Run `make` for all targets or `make test/help` for one section.

| Command | Purpose |
| --- | --- |
| `make app/run` | Build and launch the desktop window |
| `make app/bundle` | Build a locally signed macOS application |
| `make app/open` | Build and launch the app bundle |
| `make app/release` | Build an optimized binary |
| `make check/all` | Check types, lint, run unit tests, build and test SFTP |
| `make test/unit` | Run the Blood tests |
| `make test/integration` | Exercise the compiled client against a temporary server |

Integration tests use [uv](https://docs.astral.sh/uv/) to provision Python and
AsyncSSH. The server binds to a random loopback port, uses disposable keys and
stores files in a temporary directory. The test verifies rejection of unknown
hosts, byte-for-byte transfers, unusual filenames, recursive copies and errors.

## Architecture and storage providers

The GUI in `window.blood` renders the panes and controls. The model in
`desktop.blood` sends requests to a background worker and applies replies
on the UI thread. The CLI in `main.blood` builds the same requests.
In `storage.blood`, the dispatcher selects a Blood `Storage` layer by scheme
and passes it the address without the scheme and the operation. The layer
handles provider-specific paths, credentials, streaming and errors.

The SFTP adapter uses the macOS OpenSSH tools. The S3 adapter uses AWS CLI v2
for credentials, request signing and file transfers. Each adapter only needs
its own tools.

For another service such as Dropbox, add a layer alongside `sftp.blood` and
`s3.blood`, register its scheme in `dispatch`, and supply its configuration
when constructing the layer.
Return structured entries for `Browse` so the GUI can display files and folders.
Keep provider-specific options out of `Storage.execute`. Define how the provider
handles directories, including an explicit error for unsupported operations.

## Local SFTP server

Run this from the repository root with Docker Desktop running.

```sh
make docker/open
```

This starts the container, prepares local SSH keys, builds the app and opens
a connected window with a sample `welcome.txt`. For a server without launching the app, run
`make docker/up`. To reconnect, click **Local Docker server** in Transfusion.

To test password authentication, disconnect and enter `127.0.0.1:2222` in
**Server** and `dev` in **Username**. Choose **Password**, leave **SSH options**
alone, and click **Connect**. Enter `transfusion` in the password dialog.
These credentials are public and intended only for local testing.

The app in the checkout uses the host key read directly from the container
for that exact loopback address. Personal SSH files stay unchanged. A copy
moved to Applications cannot discover the checkout’s keys. In that case,
use **SSH options → Known hosts → Browse** to choose the file printed by
`make docker/up`, or run `make docker/open` from the checkout.

- `make docker/test` checks both sign-in methods against Docker with a test password helper.
- `make docker/ls` lists files through the Transfusion CLI using the test key.
- `make docker/status` and `make docker/logs` show container health and logs.
- `make docker/down` stops both servers. The Docker volume preserves uploads and
  the server host key across restarts.
- If port 2222 is busy, use `make docker/up SFTP_PORT=2223` and connect to
  the address printed by the command.

Run `make docker/manage-test` to exercise file operations against both
the SFTP and S3 development servers.

## Local S3 server

Run `make docker/rustfs-open` to start RustFS, create `s3://transfusion`
and open the app. To reconnect, select **Storage** and click **Local RustFS**.
The shortcut and `--rustfs` use isolated development credentials and the
port recorded in `.dev/rustfs/port`. No real AWS account is required.

```sh
make docker/rustfs-up
./transfusion --rustfs ls s3://transfusion
make docker/rustfs-test
```

The [RustFS console](http://127.0.0.1:9001/rustfs/console/) uses access key
`transfusion` and secret key `transfusion-local`. Both ports bind to loopback.
These credentials are for local development only. To change ports, run
`make docker/rustfs-open RUSTFS_PORT=9100 RUSTFS_CONSOLE_PORT=9101`.
The integration test uses a temporary prefix and a temporary AWS profile
against RustFS. It checks the GUI model, binary files, Unicode names,
recursive copies, empty directories and symlink exclusion.

## FTP and WebDAV integration tests

Run `make docker/classic-test` with Docker Desktop running. The test builds
the Blood client and an isolated Compose service with vsftpd and Apache.
It binds loopback ports 2121, 2990, 32100–32109, 8088 and 8443, generates
a temporary certificate and removes the service on exit. It covers plain
FTP, explicit and implicit FTPS, HTTP and HTTPS, including invalid logins,
untrusted certificates, Unicode filenames and recursive binary transfers.

Keep `macos/classic.py` beside the checkout binary in its original directory.
The bundle copies the helper into Resources. It requires Python 3.9 or later
and uses only the standard library.

## Object storage integration tests

Install Docker Desktop, AWS CLI v2 and rclone. Run `make docker/objects-test`.
The test uses the Compose RustFS bucket, starts a disposable Azurite container
on loopback port 10000 and serves a small Swift identity and object API on
an ephemeral loopback port. It checks each S3 preset's generated endpoint,
profile and region before routing the AWS CLI request to local RustFS.
The tests use isolated credentials and do not contact live provider accounts.
