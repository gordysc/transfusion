<img src="assets/icon.svg" width="64" height="64" alt="">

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

### Transfer a file

1. Enter a server such as `files.example.com:2222` or an SSH alias.
   Choose **Password**, enter your username, then click **Connect** and
   enter your password in the masked macOS dialog. For **SSH key**, enter
   `alice@files.example.com:2222` or an SSH alias and click **Connect**.
   **SSH options** accepts custom paths to the known hosts file and, in
   key mode, the private key.
2. Browse **This Mac** and **Remote**. Select a folder and click **Open folder**
   or click the selected folder again. **Up** returns to the parent directory.
3. Select a local file or folder and click **Upload**. For the reverse direction,
   select a remote item and click **Download**. The other pane shows the destination.
4. Check the status at the bottom. The destination refreshes after a transfer.
   Use **Refresh** to pick up changes made outside Transfusion.

The GUI transfers one selection at a time. Folder transfers include their
contents recursively, including dotfiles. The GUI hides symbolic links and
blocks folder name conflicts. It prompts before replacing a file found in
the destination listing. A remote listing can become stale, so refresh it
before transferring to a shared folder. Transfers write directly to the target
and an interruption can leave partial data.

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

With Docker Compose running, start the development server from the repo root.

```sh
make docker/up
```

This starts an OpenSSH container bound to loopback, creates a development
client key in `.dev/sftp/`, and reads the server's public key directly from
the container. It prints absolute paths for the GUI. Your personal SSH
configuration and known hosts file stay unchanged.

| GUI field | Value |
| --- | --- |
| Server | `127.0.0.1:2222` |
| Sign in with | **Password** |
| Username | `dev` |
| SSH options → Known hosts | Absolute path to `.dev/sftp/known_hosts` printed by `make docker/up` |
| Password when prompted | `transfusion` |

For **SSH key**, enter `dev@127.0.0.1:2222` and use the printed private key
and known hosts paths. Use the numeric address so it matches the host entry.
Both methods start in the writable `/files` directory with a sample
`welcome.txt`. These credentials are public and intended only for local testing.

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
