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
and uses `/usr/bin/sftp`. Running `./transfusion` also opens the GUI.

### Transfer a file

1. Enter `alice@files.example.com:2222`, an SSH alias, or a full SFTP URL.
   Open **SSH options** to specify absolute paths to a private key and known
   hosts file if you use custom locations. Click **Connect**.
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
known host key and noninteractive authentication. Load passphrase-protected
keys into your SSH agent before transferring. Password prompts are unsupported.
Each operation opens its own OpenSSH session.

## Command line

The same executable accepts commands for scripts. Run `./transfusion --help`
for all options. CLI commands can overwrite files without a confirmation prompt.

```sh
./transfusion ls sftp://alice@files.example.com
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
