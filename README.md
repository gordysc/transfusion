<img src="assets/icon.svg" width="64" height="64" alt="">

# Transfusion

A command-line file transfer client written in [Blood](https://blood-lang.org/).
The SFTP adapter streams files through OpenSSH. It uses your SSH configuration,
agent, and trusted host keys.

## Quick start

Tested on macOS with Blood 0.0.25 and OpenSSH 10.6. Building requires Blood
and Make. The compiled client needs OpenSSH at `/usr/bin/sftp`.

```sh
make app/build
./transfusion --help
```

Use a server you already trust. For a new server, obtain its SSH host key
fingerprint from the administrator and verify it during your first connection
with `sftp user@host`. Exit that session with `bye`. Transfusion requires a
known host key and noninteractive authentication. Load passphrase-protected
keys into your SSH agent before transferring.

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
| `make app/run ARGS='--help'` | Build and run the client |
| `make app/release` | Build an optimized binary |
| `make check/all` | Check types, lint, run unit tests, build and test SFTP |
| `make test/unit` | Run the Blood tests |
| `make test/integration` | Exercise the compiled client against a temporary server |

Integration tests use [uv](https://docs.astral.sh/uv/) to provision Python and
AsyncSSH. The server binds to a random loopback port, uses disposable keys and
stores files in a temporary directory. The test verifies rejection of unknown
hosts, byte-for-byte transfers, unusual filenames, recursive copies and errors.

## Adding a storage provider

The CLI in `main.blood` converts arguments into an operation and a remote address.
In `storage.blood`, the dispatcher selects a Blood `Storage` layer by scheme
and passes it the address without the scheme and the operation. The layer
handles provider-specific paths, credentials, streaming and errors.

For S3 or Dropbox, implement a new layer alongside `sftp.blood`, register its
scheme in `dispatch`, and supply its configuration when constructing the layer.
Keep provider-specific options out of `Storage.execute`. Define how the provider
handles directories, including an explicit error for unsupported operations.
Only SFTP is implemented today.
