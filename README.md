<img src="assets/icon.png" width="64" height="64" alt="">

# Transfusion

A native macOS file transfer app written in [Blood](https://blood-lang.org/).
The SFTP adapter streams files through OpenSSH. It uses your SSH configuration,
agent, and trusted host keys.

## Quick start

Tested on macOS with Blood 0.0.25 and OpenSSH 10.6. Install Blood and the
Xcode command line tools. The first build fetches Blood’s pinned UI packages.

```sh
make app/open
```

This builds and launches `Transfusion.app`. Double-click it in Finder on
subsequent runs or move a copy to Applications. The bundle is signed locally
and uses the macOS OpenSSH tools. Running `./transfusion` from the checkout
also opens the GUI. Keep `macos/askpass` alongside the source when running
the unbundled executable. The app bundle includes its own copy.

The Make targets run `blood pkg fetch` to verify the packages in `package.lock`.
If a direct Blood command reports a missing package provenance receipt,
run `make app/deps` before retrying.

### Try it locally

With Docker Desktop running, run `make docker/open` in this repo. The app
opens connected to **Local Docker server**. You should see `welcome.txt`
on the right. No host, password or SSH file paths are needed.

### Transfer files

1. If disconnected, click **Local Docker server** or enter your server and
   username. For an SSH alias you can leave the username empty. Choose
   **SSH key** or **Password** and click **Connect**. Password mode opens a
   masked macOS dialog. Use **SSH options** to browse for custom key files.
2. Open the destination folder. Click a folder name to enter it. Use the
   house icon, **Back**, **Up**, or click the path to type a location
   beginning with `/` or `~`. Press **⌘O** to choose a local folder in Finder.
3. Drag a file or folder onto the opposite pane. Release when the destination
   lights up. To copy several items, check them and drag any checked item,
   or click **Upload** or **Download**. Narrow windows use tabs and the
   transfer buttons. **Select all** applies to visible search results.
4. For existing files, choose **Replace**, **Skip**, or **Stop**. During a
   batch, **Stop after this file** lets the current item finish. Open
   **Transfers** for the queue and the last 100 results in this window.
5. After a stop or failure, **Retry** restarts unfinished items from the
   beginning of each file. It appears when both original folders are open.
   Disconnecting or starting another batch discards the retry list.

Click **Name** or **Size** to sort, then click again to reverse. Refreshing
keeps your search and selected names. **New folder** works on either side.

### Save a connection

After connecting, click **Save server**. Click the saved entry on the
connection screen to reconnect or **Remove** to forget it. Transfusion saves
the address, username, authentication method and any SSH file paths in
`~/Library/Application Support/Transfusion/servers.json`. Passwords and
private key contents stay out of this file. Docker has its own shortcut.

### Transfer behavior

Folder transfers include their contents recursively, including hidden files.
The GUI hides symbolic links and blocks folder name conflicts. A remote
listing can become stale, so refresh it before transferring to a shared
folder. Transfers write directly to the target and an interruption can
leave partial data.

### SSH setup

Use a server you already trust. For a new server, obtain its SSH host key
fingerprint from the administrator and verify it during your first connection
with `sftp user@host`. Exit that session with `bye`. Transfusion requires a
known host key for both sign-in methods. Load passphrase-protected keys
into your SSH agent before using **SSH key**.

**Password** requires a server that supports SSH password authentication.
The masked dialog sends the password directly to OpenSSH. Transfusion does
not save it. The GUI reuses a private SSH connection until you disconnect,
quit, or leave it idle for five minutes. After an idle timeout, the next
operation prompts again. Keyboard-interactive challenges and MFA are unsupported.

## Command line

The same executable accepts commands for scripts. Run `./transfusion --help`
for all options. Use `--password` to prompt for a password on the terminal.
Keep passwords out of URLs and command arguments. CLI commands can overwrite
files without a confirmation prompt.

```sh
./transfusion ls sftp://alice@files.example.com
./transfusion --password ls sftp://alice@files.example.com
./transfusion mkdir sftp://alice@files.example.com/~/incoming
./transfusion put "June report.pdf" "sftp://alice@files.example.com/~/incoming/June report.pdf"
./transfusion get "sftp://alice@files.example.com/~/incoming/June report.pdf" ./copy.pdf
./transfusion -r put ./photos sftp://alice@files.example.com/~/photos
./transfusion -i ~/.ssh/work --known-hosts ~/.ssh/work_hosts ls sftp://alice@files.example.com:2222/
```

- A bare host selects the login directory. Use `/~/reports` for a path relative
  to that directory and `/reports` for an absolute path.
- SSH aliases work, including aliases configured for IPv6 hosts. Direct host
  and user names accept ASCII letters, digits, dots, underscores and hyphens.
- Quote paths containing spaces in your shell. Paths are literal, without URL
  decoding. Control characters and batch commands over 2,000 bytes are rejected.
- OpenSSH can overwrite existing files and leave partial files on failure.
  Create parent directories before uploading. Recursive transfers use OpenSSH's
  directory handling.
- Exit codes are `0` for success, `1` for transfer or I/O errors and `2` for
  invalid arguments. Listings go to stdout and status messages go to stderr.

## Local SFTP server

Run this from the repository root with Docker Desktop running.

```sh
make docker/open
```

This starts the container, prepares local SSH keys, builds the app and opens
a connected window. For a server without launching the app, run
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
- `make docker/down` stops the server. The Docker volume preserves uploads and
  the server host key across restarts.
- If port 2222 is busy, use `make docker/up SFTP_PORT=2223` and connect to
  the address printed by the command.

## Development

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

## Adding a storage provider

The GUI in `window.blood` renders the panes and controls. The model in
`desktop.blood` sends requests to a background worker and applies replies
on the UI thread. The CLI in `main.blood` builds the same requests.
In `storage.blood`, the dispatcher selects a Blood `Storage` layer by scheme
and passes it the address without the scheme and the operation. The layer
handles provider-specific paths, credentials, streaming and errors.

For S3 or Dropbox, implement a new layer alongside `sftp.blood`, register its
scheme in `dispatch`, and supply its configuration when constructing the layer.
Return structured entries for `Browse` so the GUI can display files and folders.
Keep provider-specific options out of `Storage.execute`. Define how the provider
handles directories, including an explicit error for unsupported operations.
Only SFTP is implemented today.
