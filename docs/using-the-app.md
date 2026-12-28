# Using the app

For macOS, follow [Transfusion on macOS](workspace.md). The controls below describe the Omarchy interface.

See [Cloud drives](drives.md) for browser sign-in, reconnecting and sign-out.
See [Object storage](object-storage.md) for provider setup and CLI examples.

## SSH setup

For SFTP on `localhost` and `127.0.0.1`, Transfusion automatically saves the
first host key for each port and rejects changed keys.

All other hosts require a known key for both sign-in methods. Obtain the
fingerprint from the administrator and verify it during your first connection
with `sftp user@host`. Exit that session with `bye`. Load passphrase-protected
keys into your SSH agent before using **SSH key**.

**Password** requires a server that supports SSH password authentication.
The masked dialog sends the password directly to OpenSSH. The GUI reuses a private SSH connection until you disconnect,
quit, or leave it idle for five minutes. After an idle timeout, the next
operation prompts again. Keyboard-interactive challenges and MFA are unsupported.

## Connect to FTP or WebDAV

Choose **FTP** for explicit TLS (port 21), implicit TLS (port 990), or plain
FTP (port 21). Choose **WebDAV** for HTTPS or HTTP. Prefer TLS. Plain FTP
and HTTP expose credentials and file contents to anyone monitoring the network.

Enter a host and optional port and folder, such as `files.example.com:8443/dav/team`.
Use literal spaces and characters in paths. Enter your username separately
or leave it blank for anonymous access. The masked password prompt appears
when connecting with a username. The password stays in memory for that
connection unless you opt to save it in your system keyring.

FTP uses passive mode and supports MLSD or Unix-style listings. WebDAV uses
Basic authentication and requires the direct collection address. Redirects
are rejected. The house button goes to the server root. Use Back to return
to the starting folder. Recursive transfers need a new destination folder.
FTP duplication uses a temporary local file. WebDAV uses server-side COPY.

## Connect to S3

1. Install AWS CLI v2 with `brew install awscli` if needed. For a real AWS
   account, configure a profile with `aws configure --profile work` or use
   your existing AWS sign-in. Refresh an SSO session with
   `aws sso login --profile work` before connecting.
2. Click **Storage**. Enter a bucket name or an address like
   `s3://my-bucket/reports`. Enter your profile and region, or leave them
   blank for the AWS CLI defaults. For another compatible service, expand
   **Custom S3 endpoint** and enter its HTTPS URL.
3. Click **Connect**. The bucket must already exist. Browsing requires
   permission to list the chosen prefix. Downloads and uploads also require
   read and write permissions respectively. **Save server** remembers the
   bucket, profile name, region and endpoint. AWS credentials stay with the
   AWS CLI.

The S3 pane shows prefixes as folders. **New folder** creates a zero-byte
object ending in `/`. The house icon returns to the bucket root. Recursive
downloads require a new local folder and check the keys before writing.
Transfusion rejects ambiguous paths such as `a/../b` or `a//b` and keys
containing control characters or backslashes. Uploads skip symbolic links.

## Transfer files

1. For SFTP, click **Local Docker server** or enter your server and
   username. For an SSH alias you can leave the username empty. Choose
   **SSH key** or **Password** and click **Connect**. Password mode opens a
   masked password dialog. Use **SSH options** to browse for custom key files.
2. Open the destination folder. Click a folder name to enter it. Use the
   house icon, **Back**, **Up**, or click the path to type a location
   beginning with `/` or `~`. Press **Ctrl+O** on Omarchy or **⌘O** on macOS to choose a local folder.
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

## Transfer behavior

Folder transfers include their contents recursively, including hidden files.
The GUI hides symbolic links and blocks folder name conflicts. A remote
listing can become stale, so refresh it before transferring to a shared
folder. Transfers write directly to the target and an interruption can
leave partial data.

## Manage files

Select one remote file to reveal **Rename**, **Move**, **Duplicate** and
**Delete**. Enter a folder path for Move, such as `/reports` or `~/archive`.
Use a name without slashes for Rename or Duplicate. Delete requires a
separate confirmation. Escape cancels the prompt.

The app checks for an existing destination before writing. Another client
could still create a file between the check and the write. S3 moves and
renames copy the object within its bucket and then delete the source.
SFTP duplication requires server support for OpenSSH's copy-data extension.

On SFTP, select one or more files and choose **Permissions** (**Mode** in
compact windows). A dash means the files differ. Leave it alone to keep each
file’s setting, or click to cycle through on, off and mixed. You can also
enter a three-digit mode such as `640` to set all selected files alike.

Review each file’s preview before applying. The count includes only files
that will change. Folders, links and files with unreadable or special modes
are skipped. If some updates fail, the editor keeps just those files selected
with the proposed changes ready to retry.

On Omarchy, **Files** or **Ctrl+Shift+R** opens the current folder in the
default file manager.

See the [roadmap](../ROADMAP.md) for upcoming work.

## Save a connection

Enter an optional **Server name** in the connection form, or leave it blank
to use a label based on the connection details. Click **Save server** before
connecting on macOS or after connecting on Omarchy. Click the saved entry on the
connection screen to reconnect or **Remove** to forget it.

Click the pencil on macOS or **Edit** on Omarchy to change a saved server’s
name or connection details. **Save changes** updates the entry without
connecting. Clear the name to restore the automatic label. Changing a
password-based entry, including renaming it, clears its remembered password.
You can save the password again the next time you connect.

Transfusion saves
connection details, including SSH file paths or AWS profile names, in
`~/.local/share/transfusion/servers.json` on Omarchy or
`~/Library/Application Support/Transfusion/servers.json` on macOS. Passwords and
private key contents stay out of this file. Docker has its own shortcut.

Open a saved password-based server to remember its password. On macOS, check
**Save password in Keychain** and confirm the filled password on future visits.
On Omarchy, install **libsecret** and use a running Secret Service keyring.
Choose **Save** after entering the password to sign in automatically next time.
Without `secret-tool`, Transfusion continues to prompt. Remove the saved server
to clear its password. To replace it on Omarchy, remove and save the server again.
