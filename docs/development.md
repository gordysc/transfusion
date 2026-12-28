# Development

## Building

Use Blood 0.0.25 and the [platform prerequisites](../README.md#quick-start).
The first build fetches Blood’s pinned UI packages.

- On Omarchy, use `make app/build` and `make test/unit`. Direct `blood build`
  and `blood test` commands can compile a renderer stub when wgpu-native is
  missing. The Make targets verify the wgpu-native v29.0.1.1 archive by SHA-256
  and use Bubblewrap to expose its headers and library to Blood for that
  command only. Keep `.dev/wgpu-29.0.1.1`, `linux/askpass` and the Python
  helpers in `helpers/` beside the executable. The Swift workspace is macOS-only.
- On macOS, `make app/open` builds `Transfusion.app`, signs it locally and launches it.
  Use `make app/install` to build and copy it to Applications.
- On macOS, `./transfusion` also opens the GUI after `make app/build`. Keep `transfusion-ui`, `macos/askpass`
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
| `make app/install` | Install or update the macOS app in `/Applications` or `INSTALL_DIR` |
| `make app/open` | Build and launch the optimized desktop app |
| `make app/release` | Build an optimized binary |
| `make check/all` | Check types, lint, run unit tests, build and test SFTP |
| `make test/unit` | Run the Blood tests |
| `make test/integration` | Exercise the compiled client against a temporary server |
| `make test/docker` | Test every storage provider and the workspace against Docker servers |
| `make docker/up` | Start the local SFTP and S3 servers (requires AWS CLI v2) |

Integration tests use [uv](https://docs.astral.sh/uv/) to provision Python and
AsyncSSH. The server binds to a random loopback port, uses disposable keys and
stores files in a temporary directory. The test verifies rejection of unknown
hosts, byte-for-byte transfers, unusual filenames, recursive copies and errors.

## Architecture and storage providers

The source folders depend on each other in one direction:

| Folder | Holds | May use |
| --- | --- | --- |
| `src/cli/` | The entry point and command line | `src/app/` (to open the window), `src/storage/`, `src/support/` |
| `src/app/` | The GUI | `src/storage/`, `src/support/` |
| `src/storage/` | Requests, the dispatcher and one folder for each adapter | `src/support/` |
| `src/support/` | Errors and helpers for sockets, daemons, files and bytes | Only the standard library |

An adapter folder never uses another adapter folder. Put a helper that two adapters
need in `src/support/`, or directly in `src/storage/` if it knows about remote addresses
or requests. All files share one namespace, so the compiler does not check these rules.
Some tests under `src/storage/` also drive the GUI model.

The GUI in `src/app/window.blood` renders the panes and controls. The model in
`src/app/desktop.blood` sends requests to a background worker and applies replies
on the UI thread. The CLI builds the same requests: `src/cli/args.blood` parses the
command line and `src/cli/main.blood` runs the result.
In `src/storage/storage.blood`, the dispatcher selects a Blood `Storage` layer by scheme
and passes it the address without the scheme and the operation. A `Request` also has
a `Command` for actions such as cloud sign-in that are not file operations. The layer
handles provider-specific paths, credentials, streaming and errors.

The SFTP adapter uses the system OpenSSH tools. The S3 adapter uses AWS CLI v2
for credentials, request signing and file transfers. Each adapter only needs
its own tools.

For another service such as Dropbox, add a layer folder alongside `src/storage/sftp/` and
`src/storage/s3/`, register its scheme in `dispatch`, and supply its configuration
when constructing the layer.
Return structured entries for `Browse` so the GUI can display files and folders.
Keep provider-specific options out of `Storage.execute`. Define how the provider
handles directories, including an explicit error for unsupported operations.

## Local SFTP server

Run this from the repository root with Docker Desktop running.

```sh
make sftp/open
```

This starts the container, prepares local SSH keys, builds the app and opens
a connected window with a sample `welcome.txt`. For a server without launching the app, run
`make sftp/up`. To reconnect, click **Local Docker server** in Transfusion.

To test password authentication, disconnect and enter `127.0.0.1:2222` in
**Server** and `dev` in **Username**. Choose **Password**, leave **SSH options**
alone, and click **Connect**. Enter `transfusion` in the password dialog.
These credentials are public and intended only for local testing.

The app in the checkout uses the host key read directly from the container
for that exact loopback address. Personal SSH files stay unchanged. A copy
moved to Applications cannot discover the checkout’s keys. In that case,
use **SSH options → Known hosts → Browse** to choose the file printed by
`make sftp/up`, or run `make sftp/open` from the checkout.

- `make sftp/status` and `make sftp/logs` show container health and logs.
- `make sftp/down` stops the server. The Docker volume preserves uploads and
  the server host key across restarts.
- `make sftp/reset` deletes the uploads and host key, then starts a fresh server.
  `make sftp/nuke` deletes them without restarting.
- If port 2222 is busy, use `make sftp/up SFTP_PORT=2223` and connect to
  the address printed by the command.

The same targets exist for `rustfs`. Use `docker/` in place of the service name
to start, stop or inspect both servers at once.

To list files through the command line using the test key:

```sh
./transfusion -i .dev/sftp/id_ed25519 --known-hosts .dev/sftp/known_hosts ls sftp://dev@127.0.0.1:2222
```

## Local S3 server

Run `make rustfs/open` to start RustFS, create `s3://transfusion`
and open the app. To reconnect, select **Storage** and click **Local RustFS**.
The shortcut and `--rustfs` use isolated development credentials and the
port recorded in `.dev/rustfs/port`. No real AWS account is required.

```sh
make rustfs/up
./transfusion --rustfs ls s3://transfusion
```

The [RustFS console](http://127.0.0.1:9001/rustfs/console/) uses access key
`transfusion` and secret key `transfusion-local`. Both ports bind to loopback.
These credentials are for local development only. To change ports, run
`make rustfs/open RUSTFS_PORT=9100 RUSTFS_CONSOLE_PORT=9101`.

## Docker integration tests

Run `make test/docker` with Docker Desktop running and AWS CLI v2 and rclone installed.
It builds the app, starts both local servers and runs every Docker test. To
repeat one test afterwards, run its command from the repository root:

| Command | Covers |
| --- | --- |
| `sh docker/test-sftp.sh` | SSH key and password sign-in |
| `sh docker/test-rustfs.sh` | The S3 adapter |
| `sh docker/test-management.sh` | File operations on both servers |
| `TF_TEST_SERVERS=1 ./transfusion-ui-test` | Sync, transfers, editing and recovery on both servers |
| `sh docker/classic/test.sh` | FTP, both FTPS modes and WebDAV |
| `sh docker/test-objects.sh` | The S3 presets, Azure Blob and Swift |

These use the last build, so rebuild with `make app/bundle` after a change. The
workspace checks are a separate program: rebuild them with `make test/workspace-build`.

The S3 test uses a temporary prefix and a temporary AWS profile
against RustFS. It checks the GUI model, binary files, Unicode names,
recursive copies, empty directories and symlink exclusion.

The FTP and WebDAV test starts an isolated Compose service with vsftpd and
Apache. It binds loopback ports 2121, 2990, 32100–32109, 8088 and 8443, generates
a temporary certificate and removes the service on exit. It covers plain
FTP, explicit and implicit FTPS, HTTP and HTTPS, including invalid logins,
untrusted certificates, Unicode filenames and recursive binary transfers.

Keep `helpers/classic.py` beside the checkout binary in its original directory.
The bundle copies the helper into Resources. It requires Python 3.9 or later
and uses only the standard library.

## Object storage integration tests

`make test/docker` includes this test. To run it alone, start RustFS with
`make rustfs/up` and run `sh docker/test-objects.sh`.
The test uses the Compose RustFS bucket, starts a disposable Azurite container
on loopback port 10000 and serves a small Swift identity and object API on
an ephemeral loopback port. It checks each S3 preset's generated endpoint,
profile and region before routing the AWS CLI request to local RustFS.
The tests use isolated credentials and do not contact live provider accounts.

## Website

The static site at [gordysc.github.io/transfusion](https://gordysc.github.io/transfusion/)
lives in `site/`. It has no build step, so open `site/index.html` to preview it.
Pushes to `main` that change `site/` deploy it through GitHub Pages.
