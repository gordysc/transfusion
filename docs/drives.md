# Cloud drives

Install rclone with `sudo pacman -S rclone` on Omarchy or `brew install rclone`
on macOS. Transfusion uses Python 3 and a separate rclone configuration
for each drive. No global rclone remote is required.

1. Select **Connect…** on macOS or **Storage** on Omarchy and choose a drive under **Provider**.
2. Enter a local label such as `work`. Use up to 63 lowercase letters,
   digits, underscores and hyphens, starting with a letter or digit.
   Use a distinct label for each account so saved locations and queued tasks
   always refer to the same drive.
3. Choose **Sign in**. In the browser, check the account and approve rclone's
   request. Return to Transfusion when authorization finishes.
4. Use **Save server** in the connection form on macOS or after connecting on Omarchy. For an existing
   sign-in, enter the same label or a location like `work/Reports` and choose
   **Connect**. Choose **Mac home** on macOS or **Disconnect** on Omarchy to leave the drive signed in.

## Provider details

| Provider | Example address | Behavior |
| --- | --- | --- |
| Dropbox | `dropbox://home/` | Refresh the parent after a file moves or changes name. |
| Google Drive | `gdrive://home/` | Starts in My Drive. Duplicate names include a drive ID. Use the displayed name to download the exact file. |
| OneDrive | `onedrive://home/` | Sign in with a personal Microsoft account. |
| OneDrive for Business | `business://work/` | Use a work or school account in the intended organization. Transfusion checks the selected drive ID and drive type. |
| Box | `box://work/` | Folder navigation resolves Box folder IDs. Downloads and uploads respect folder permissions. |

Google-native documents and shortcuts are hidden. Export native documents
from Google Drive first. Rename duplicate items in Drive before changing them
in Transfusion. Recursive uploads to Google Drive require a new destination.

If Microsoft blocks consent, ask your administrator to approve rclone for
your organization and sign in again. For a sharing error, check the account
and folder permissions with the owner. Expired tokens normally refresh through
rclone. If access was revoked, repeat **Sign in** with the same account label.
A cancelled sign-in leaves the previous credentials in place.

## Signing out

Disconnect, choose the provider and enter the account label. **Sign out** (**Sign out locally** on Omarchy) removes the local OAuth configuration for that label. Saved
locations remain and require a new sign-in. Removing a favorite alone keeps
the sign-in. To revoke the app's grant, also remove rclone in the provider's
account settings.

The OAuth tokens live in owner-only files under
`~/.local/share/transfusion/Drives` on Omarchy or
`~/Library/Application Support/Transfusion/Drives` on macOS. These are local rclone
configuration files, so protect them like passwords. Favorites contain
location and provider information only.

## Command line

```sh
./transfusion signin gdrive://home
./transfusion ls gdrive://home
./transfusion mkdir gdrive://home/Reports
./transfusion put report.pdf gdrive://home/Reports/report.pdf
./transfusion get gdrive://home/Reports/report.pdf ./copy.pdf
./transfusion signout gdrive://home
```

Use the schemes above with the same commands. The CLI shares the app's
accounts. Use `-r` for folders and a new local destination when downloading.

## Local verification

Run `make test/drives` with rclone installed. It uses a temporary home,
simulated account authorization and provider responses, and local rclone
file transfers. It does not request live credentials. For a live check,
use a disposable folder, upload and download a sample file, compare the
bytes, reconnect from a saved location, sign out and confirm listing fails.
