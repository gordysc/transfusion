# Transfusion roadmap

Prioritize everyday work across the existing SFTP and S3 adapters before adding providers.

1. **File management and Finder.** The first release covers rename, move, duplicate and confirmed deletion for one remote file, basic SFTP permissions, and revealing local files in Finder. Follow with multi-selection, folder operations with a preview, and Finder drag and drop.
2. **Concurrent and resumable transfers.** Track each item independently, cap concurrency per connection and add pause and cancel. Persist checkpoints without secrets. Verify source and destination identity before resuming from a byte offset. Show when a provider requires restarting an item.
3. **Multiple connection tabs.** Give each tab its own credentials, navigation history, selection and active jobs. Keep transfers visible when switching tabs.
4. **Remote-to-remote transfers.** Allow either pane to select a connection. Prefer provider-side copies when possible. Show when a copy will pass through the Mac and clean up temporary data after errors.
5. **Directory synchronization.** Preview additions, changes, conflicts and removals before copying. Start with one-way sync, default to keeping unmatched files, and require explicit approval for deletions.
6. **Remote editing.** Open a working copy in a chosen editor, detect saves, and check for remote changes before uploading. Preserve unsent edits after a disconnect.
