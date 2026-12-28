<img src="assets/icon.png" width="64" height="64" alt="">

# Transfusion

A native file transfer app for Omarchy Linux and macOS written in [Blood](https://blood-lang.org/).
Connect to SFTP, FTP, FTPS, WebDAV, Amazon S3 and [ten more object
storage providers](docs/object-storage.md), including B2, Azure Blob and Swift.
See screenshots at [gordysc.github.io/transfusion](https://gordysc.github.io/transfusion/).

[Cloud drives](docs/drives.md) include Dropbox, Google Drive, OneDrive,
OneDrive for Business and Box. Choose **Connect…** on macOS or **Storage** on Omarchy, then pick a provider to sign in.

## Download for Mac

Look for **Transfusion-universal.dmg** on [GitHub Releases](https://github.com/gordysc/transfusion/releases).
The same download works on Apple silicon and Intel Macs running macOS 14.4 or later.
These builds are not notarized. Read the [Mac setup guide](docs/workspace.md) for
first launch and optional tools.

## Build from source

Install Blood 0.0.25. On **Omarchy**, run the following from a desktop terminal
with a working Vulkan driver and Omarchy’s default Nerd Font for monospace. The first build downloads and verifies wgpu-native
in the checkout. No system-wide renderer installation is needed.

```sh
sudo pacman -S --needed make clang curl unzip bubblewrap wayland libxkbcommon libxcb freetype2 harfbuzz fontconfig openssh python zenity xdg-utils
make app/open
```

On **macOS with Apple silicon**, install the Xcode command line tools, then run

```sh
make app/open
```

To install or update `/Applications/Transfusion.app`, run `make app/install`.
For a per-user install, run `make app/install INSTALL_DIR="$HOME/Applications"`.

To try it with a sample server, start Docker with Compose and run
`make sftp/open` for SFTP. For S3, install AWS CLI v2 and run
`make rustfs/open`. Both open a connected window.

## Develop

```sh
make app/dmg     # build a universal Mac download in dist/
make app/run     # build and launch
make test/unit   # run the unit tests
make check/all   # types, lint, unit and SFTP tests (requires uv)
```

See [Releasing for macOS](docs/releases.md) for packaging and publishing.
Run `make` to list every target. Start reading here:

| File | What it does |
| --- | --- |
| `macos/workspace/` | macOS window and shared transfer queue |
| `src/app/window.blood` | Draws the Linux GUI |
| `src/app/desktop.blood` | Holds app state and handles events |
| `src/cli/main.blood` | Entry point |
| `src/cli/args.blood` | Turns the command line into a request |
| `src/storage/storage.blood` | Routes requests to the SFTP, S3, FTP and WebDAV adapters |

## Learn more

- [Transfusion on macOS](docs/workspace.md) for connections, tabs, sync, remote editing, Finder and resumable transfers. Requires macOS 14.4 or later.

- [Using the app](docs/using-the-app.md): connecting, transferring and managing files
- [Command line](docs/command-line.md): scripting transfers
- [Development](docs/development.md): local servers, tests and adding a storage provider
- [Roadmap](ROADMAP.md) and [contributing](CONTRIBUTING.md)
