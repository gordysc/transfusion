# Transfers workspace

Build with `make app/bundle` on macOS 14 or later with Swift and Blood installed.
Click **Workspace** in the Transfusion header. On first launch it opens the
current local and SFTP or S3 paths. Subsequent launches bring the workspace
forward. The quick-transfer window keeps its original queue.

## Connect and transfer

- Use either pane's location menu for a Mac folder, a saved SFTP or S3
  connection, Local Docker SFTP, or Local RustFS. For local servers run
  `make docker/up` and `make docker/rustfs-up` first.
- You can also paste an absolute Mac path, `sftp://user@host/~/`, or
  `s3://bucket/prefix` and click **Go**. New addresses use the SSH or AWS
  defaults. Save a connection in the main window for custom profiles,
  trusted host files, keys or password prompts. Never paste passwords.
- **⌘T** opens a tab. Each pane remembers its connection, selection, and
  history. Closing a tab leaves its queued work intact.
- Select files or folders using Command or Shift and click the directional
  **Copy** button. **Actions** includes move, rename, duplicate and delete.
  The preview includes hidden children. Moves copy first, then check the
  destination again before removing the source. Deletion is permanent.
- Drag files or folders from Finder onto a list to preview a copy. Drag the
  share icon beside a remote item to Finder to export it. Finder exports
  use their own system progress and do not join the workspace queue.

## Synchronize

Open separate folders. Click **Sync** on the source side. This compares the
whole tree, including hidden items, in one direction. The search field only
filters the visible rows. A type or name conflict blocks the plan. By
default files unique to the destination stay in place. Select **Delete
unmatched destination items** to mirror, inspect the list and confirm the
deletions separately. Links are excluded from normal browsing and can
block a recursive operation.

SFTP comparisons read file contents through this Mac to compute hashes.
S3 comparisons use object ETags or download the content for cross-provider
comparisons. A preview can incur network and storage costs. Copies within
one bucket or SFTP server prefer server-side copy. SFTP requires the
copy-data extension for that operation. Other remote transfers stage data
on the Mac. Keep enough disk space for two concurrent files.

## Pause and recover

Approved batches run in order with up to two independent copies in flight.
Password-based SFTP commands serialize access to the login session. All tabs
share the queue. Pause or cancel takes effect at a safe boundary, after
in-flight provider commands finish. Cancel discards remaining work and
staging files. It does not undo completed writes.

The workspace saves pending operations in
`~/Library/Application Support/Transfusion/Transfers`. It stores connection
metadata and paths, without passwords or access keys. Reopen the workspace
and click **Resume** to continue. Large S3 downloads and local source
reads checkpoint every 8 MiB. Resume checks the partial file and source
identity. SFTP reads, uploads and server-side copies restart at file
boundaries. If a destination changed, cancel and preview the operation
again. Leave temporary files in place until completion or cancellation.
Checks reduce accidental replacement, but remote changes between a check
and a write are still possible.

## Edit a remote file

Select one remote file and choose **Actions → Edit in…**. Choose an editor
and save normally. The workspace checks working copies every three seconds.
Click **Upload saved changes** to publish. If another writer changed the
remote version, the upload stops. Use **Reveal** to compare or recover your
work. Working copies survive disconnects and restarts under
`~/Library/Application Support/Transfusion/Edits`. **Close** stops tracking
a copy and leaves the file on disk.

## Development

The native window lives in `macos/workspace`. It uses SwiftUI and AppKit
for Finder file promises, editor selection and tabs. Remote storage calls
run through the Blood executable in the same bundle.

Run `make docker/workspace-test` to check both local servers, including
server-side copies, a cross-provider transfer, a partial S3 download,
edit conflicts, synchronization and queue recovery.

Run `make test/workspace` for the local-only checks. These also run as part of
`make check/all` without Docker or AWS credentials.
