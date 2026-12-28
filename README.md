<img src="assets/icon.png" width="64" height="64" alt="">

# Transfusion

A native macOS file transfer app written in [Blood](https://blood-lang.org/).
Connect to SFTP, FTP, FTPS, WebDAV, Amazon S3 and [ten more object
storage providers](docs/object-storage.md), including B2, Azure Blob and Swift.

[Cloud drives](docs/drives.md) include Dropbox, Google Drive, OneDrive,
OneDrive for Business and Box. Choose **Storage** and open **Provider** to sign in.

## Quick start

Install Blood and the Xcode command line tools, then build and open the app:

```sh
make app/open
```

To try it with a sample server, start Docker Desktop and run
`make docker/open` for SFTP. For S3, install AWS CLI v2 and run
`make docker/rustfs-open`. Both open a connected window.

## Develop

```sh
make app/run     # build and launch
make test/unit   # run the unit tests
make check/all   # types, lint, unit and SFTP tests (requires uv)
```

Run `make` to list every target. Start reading here:

| File | What it does |
| --- | --- |
| `window.blood` | Draws the GUI |
| `desktop.blood` | Holds app state and handles events |
| `main.blood` | Entry point and command line |
| `storage.blood` | Routes requests to the SFTP, S3, FTP and WebDAV adapters |

## Learn more

- [Workspace](docs/workspace.md) for tabs, sync, remote editing, Finder and resumable transfers. The native workspace requires macOS 14 and Swift.

- [Using the app](docs/using-the-app.md): connecting, transferring and managing files
- [Command line](docs/command-line.md): scripting transfers
- [Development](docs/development.md): local servers, tests and adding a storage provider
- [Roadmap](ROADMAP.md) and [contributing](CONTRIBUTING.md)
