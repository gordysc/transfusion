# Transfusion on macOS

## Install on macOS 14.4 or later

Download **Transfusion-universal.dmg** from [GitHub Releases](https://github.com/gordysc/transfusion/releases).
Open it, drag Transfusion onto Applications, eject the disk image and open the app
from Applications. The same build runs on Apple silicon and Intel Macs.

These builds are ad hoc signed and **not notarized by Apple**. If macOS cannot
verify the developer, follow [Apple’s guidance](https://support.apple.com/en-us/102445).
Only use **System Settings → Privacy & Security → Open Anyway** if you trust the download.

SFTP works with the SSH tools included in macOS. Install other tools as needed.

- FTP, FTPS and WebDAV use [Python 3](https://www.python.org/downloads/macos/).
  The app looks in Homebrew’s standard locations and supports Apple’s developer tools.
- [Cloud drives](drives.md) use Python 3 and rclone.
- [S3-compatible storage](object-storage.md) uses AWS CLI v2. Azure Blob and Swift use rclone.

## Connect

Each new tab opens with **New connection**. Choose
**SFTP**, **S3** (Amazon S3), or **WebDAV** (HTTPS). Open **More** for
FTP, FTPS, WebDAV over HTTP, cloud drives, and other object storage providers.
Enter the connection details and click **Connect**. You can also enter a
remote URL or select a saved server.
Choose **Save server** to reuse settings across tabs. Open the saved server
and check **Save password in Keychain** in the password dialog. Next time,
confirm the filled password with **Connect**. Edit it to update Keychain, or
uncheck the box and connect to forget it. Removing the saved server also
removes its password.

For SFTP on `localhost` and `127.0.0.1`, you can leave **Known hosts** blank.
Transfusion automatically saves the first host key for each port and rejects
changed keys. Other hosts require a known key.

Once connected, your home folder appears on the left and the remote location
on the right. Use **Connect…** on the left for transfers between two remote
locations. Choose **Disconnect** in the right location menu to return to the
connection screen.

## Connect and transfer

- Use the left location menu to choose a Mac folder. Both menus offer saved connections, Local
  Docker SFTP or Local RustFS. For local servers run `make docker/up` first.
- Enter an absolute Mac path (left only) or remote URL in the address bar and click
  **Go**. Use **Connect…** for SSH keys, known hosts, profiles, browser
  sign-in or password authentication. Never paste passwords into addresses.
- Select **Actions → New folder** to create a directory. Right-click a row
  for file actions. Use **Show in Finder** on local items or **Permissions**
  on SFTP files to review and apply changes to their modes.
- **⌘T** opens a tab. Each pane remembers its connection, selection, and
  history. Closing a tab leaves its queued work intact.
- Select files or folders using Command or Shift and click the directional
  **Upload**, **Download** or **Copy** button. You can also drag files
  or folders from Finder onto a remote list. Both methods queue copies
  immediately after checking the destination, including hidden files in
  selected folders. A replacement or conflict opens a preview of the entire
  selection before anything is queued.
- **Actions** includes move, rename, duplicate and delete. Moves copy first, then check the
  destination again before removing the source. Deletion is permanent.
- Drag the share icon beside a remote item to Finder to export it. Finder exports
  use their own system progress and do not join the transfer queue.

## Synchronize

Open separate folders. Click **Sync** on the source side. This compares the
whole tree, including hidden items, in one direction. The search field only
filters the visible rows. A type or name conflict blocks the plan. By
default files unique to the destination stay in place. Select **Delete
unmatched destination items** to mirror, inspect the list and confirm the
deletions separately. Links are excluded from normal browsing and can
block a recursive operation.

Comparisons and change checks use lightweight file metadata (size, timestamps,
and ETags) rather than downloading remote files. Small cross-provider syncs
still verify content hashes when sizes match. Moves and renames within one
non-S3 server use server-side rename; copies within one bucket or SFTP server
prefer server-side copy (SFTP requires the copy-data extension). Local uploads
stream directly from the source file without copying to a temporary staging
folder, and same-volume local copies use APFS clones. Remote downloads stream
with live progress and stage on the destination volume when saving to another
drive. Upload progress shows how much of the file the upload tool has read,
which can be slightly ahead of what the server has received.

## Pause and recover

Approved batches run in order with up to two independent copies in flight.
Password prompts and initial SSH control-socket setup serialize without
blocking active transfers or browsing. All tabs share the queue. Pause takes
effect at a safe boundary; Cancel terminates active transfer commands and
discards remaining work and staging files without undoing completed writes.

Transfusion saves pending operations in
`~/Library/Application Support/Transfusion/Transfers`. It stores connection
metadata and paths, without passwords or access keys. Reopen Transfusion
and click **Resume** to continue. Resumed S3 downloads and cross-volume local
copies verify saved progress and continue in 64 MiB chunks. Fresh S3 downloads
stream in parallel through AWS CLI. If a destination changed, cancel and
preview the operation again. Leave temporary files in place until completion or
cancellation. Checks reduce accidental replacement, but remote changes between
a check and a write are still possible.

## Edit a remote file

Select one remote file and choose **Actions → Edit in…**. Choose an editor
and save normally. Transfusion checks working copies every three seconds.
Click **Upload saved changes** to publish. If another writer changed the
remote version, the upload stops. Use **Reveal** to compare or recover your
work. Working copies survive disconnects and restarts under
`~/Library/Application Support/Transfusion/Edits`. **Close** stops tracking
a copy and leaves the file on disk.

## Development

The native window lives in `macos/workspace`. It uses SwiftUI and AppKit
for Finder file promises, editor selection and tabs. Remote storage calls
run through the Blood executable in the same bundle.

Run `make test/docker` to check both local servers, including
server-side copies, a cross-provider transfer, a partial S3 download,
edit conflicts, synchronization and queue recovery.

Run `make test/workspace` for the local-only checks. These also run as part of
`make check/all` without Docker or AWS credentials.
