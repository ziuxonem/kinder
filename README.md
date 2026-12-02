# Explorer

A compact, keyboard-driven two-pane file manager for macOS. It is pure Swift/SwiftUI with no third-party dependencies, and it reaches across your disks, SFTP servers, the web and the devices on your local network.

**Either pane can be a browser tab.** Open your NAS, document archive, photo library or any web app next to a folder. Drag files from the other pane onto the page to upload them. Downloads land straight in the folder shown in the other pane, so you don't have to dig them out of ~/Downloads.

![Two panes with a Markdown preview](pics/panes.webp)

## Showcase

**Two panes and a preview.** Browse with two panes side by side and a preview panel. The preview renders Markdown (shown here), PDFs, videos, images and more. The active pane shows Disk Usage sizes.

**A web app next to your files.** On the left, Disk Usage draws folder sizes on an external drive as bars inside a tree. On the right, a pane is a browser tab showing a self-hosted document archive (Paperless-ngx). It has just confirmed two uploaded scans.

![Disk usage and a web app in a pane](pics/disk-usage.webp)

**Dark mode.** On the left, Disk Usage scans `~/Library`. On the right, a photo library (Immich) is open in a web pane, and downloads from it go into the folder on the left.

![Dark mode with a web pane](pics/web-pane.webp)

## Features

### Window and layout
- **No title bar.** The content reaches the top edge, the traffic lights sit in the sidebar, and the whole window follows light and dark mode.
- **Sidebar** with the actions, Favorites, SFTP Servers, Network Sharing, and Locations (mounted volumes with their free space, plus the Trash). It also has a quick filter field.
- **Split View** (⌘\\) shows one or two panes. Tab switches the active pane, Swap Panes (⌘U) swaps them, and Split Evenly resets the divider. Each pane and the sidebar keep the width you drag them to.
- **Tabs** in each pane: New Tab (⌘T), Open in New Tab, ⇧⌘[ and ⇧⌘] to switch, drag to reorder, and middle-click or × to close. Close Other Tabs is in the tab menu.
- **Status bar** for each pane: item count, selection count and size, free space on the volume, and Disk Usage progress.

### Browsing
- **List view** with sortable Name, Size and Modified columns. Folders expand in place with ← and → or a double-click.
- **Thumbnail view** (⌘1, and ⌘2 for the list). Change the thumbnail size with ⌘+ and ⌘−. Thumbnails are cached in one SQLite file in `~/Library/Caches`, so folders you've seen before open instantly. The cache can be managed under Thumbnail Cache….
- **Navigation:** Back and Forward (⌘[ and ⌘]), Enclosing Folder (⌘↑), Home (⇧⌘H), Downloads (⌥⌘L), Applications (⇧⌘A), and a clickable path bar.
- **Go to Address or Folder…** (⌘L) takes a path, `~/…`, an SFTP address or a web URL.
- **Hidden files** toggle (⇧⌘.), Reload (⌘R), and Filter (⌘F) to narrow the current folder.
- **Folder Tree** (⌥⌘F): a folders panel like XnView's. It follows the active pane, lists folders only when you expand them, refreshes by itself, and accepts dropped files.
- **Live updates.** Panes refresh when files change on disk.
- **Full Disk Access.** If a folder needs it, the pane explains why and links to Privacy Settings.

### Selecting and opening
- **Finder-like keys.** A click selects, and ⇧-click and ⌘-click extend the selection. ⇧ with the arrow keys extends it in both list and thumbnail views. Return opens, Space opens Quick Look (also ⌘Y), F2 renames, and ⌫ or ⌦ moves items to the Trash.
- **Select by Pattern…** (⌘S): choose a wildcard pattern to Include or Exclude, or a ready-made set (All Files, All Folders, Pictures, Videos, Audio, Documents, Archives, Code, Larger than 100 MB or 1 GB, Top 10 by Size). Invert Selection is ⇧⌘I.
- **Open With** for one file, or **Always Open With** for every file of that type. Show Package Contents for app bundles.
- **Copy Path** (⌥⌘C), **Show in Finder** (⇧⌘R), and **Open in Terminal** (⌥⌘T), with a choice of Terminal app.
- **Use as Default File Browser** makes Explorer open folders that other apps reveal.

### File operations
- **Copy or Move to the other pane** (F5 or ⇧⌘C, F6 or ⇧⌘M) with progress. On APFS a copy on the same volume is an instant clone.
- **Drag and drop** onto a folder (in the list, the thumbnails or the folder tree), or out to other apps. Following Finder, dropping on the same volume moves and dropping on another volume copies. Hold ⌥ to force a copy or ⌘ to force a move.
- **Copy and Paste** (⌘C and ⌘V) between folders, and to and from Finder.
- **New Folder** (F7 or ⇧⌘N), **New Folder with Selection** (⌃⌘N), and **New Text File** or **New Markdown File**. These are also buttons in the pane header.
- **Rename** in place (F2).
- **Move to Trash with Undo.** A banner offers Undo (⌘Z) for trashing, copies, moves, renames and new items. Empty Trash… is ⇧⌘⌫.

### Comparing and syncing
- **Compare** (⇧⌘D) colors items by how they compare with the other pane: only here, newer, older, or different.
- **Sync Folders…** (⇧⌘S) compares the two folders recursively and lists what it would copy, update, delete or flag as a conflict. You can review the list before it runs.
- **Sync Browsing** (⇧⌘B) keeps both panes in step as you move through matching folder trees.
- **Same Folder** (⇧⌘=) shows the active pane's folder in the other pane.

### Preview
- **Preview panel** (⇧⌘P) shows the selected file next to the panes, with no extra window:
  - **Markdown** is rendered (headings, lists, links, code), with a Source button to see the raw text;
  - **PDFs** can be scrolled through, page by page;
  - **videos and audio** (mp4, mov, mp3…) play right in the panel;
  - **images** (including HEIC and RAW) are shown fitted to the panel;
  - **text, code, logs and config files** are shown as plain text, including files without an extension;
  - **Office documents, Keynote and Pages files, fonts and more** get a Quick Look preview.
- **Multiple selection.** With several items selected, the preview follows the last one added, for example the newest photo after ⇧→.
- **Server files.** Small files on SFTP servers are downloaded so they can be previewed.

### Disk usage
- **Disk Usage** (⇧⌘U) adds folder sizes to the list, with a bar for each. Toggle between size on disk (like `du`) and apparent size.
- **Fast and cached.** The scan runs in the background with progress in the status bar. Results are cached, so entering a subfolder or going back up is instant. A cached size is refreshed when something inside that folder changes.

### SFTP servers
- **Add SFTP Server…** (⌘K): use a host name or an `~/.ssh/config` alias.
- **Login.** Passwords are stored in the login Keychain. Leave the password empty to log in with your SSH key. New host keys are remembered in `~/.ssh/known_hosts`.
- **Browse and transfer.** Browse remote folders like local ones. Copy, move, rename, delete, upload, download and create folders or files. Connect a server in either pane.
- **Fast.** It uses the system `sftp` with a shared SSH connection, so you log in only once per host.

### Web pane: a browser tab beside your files
- **Any pane can be a browser tab.** Type a web address in Go to Address (⌘L) and the pane shows the page, with Back, Forward, Reload, a load-progress bar and tabs like any other pane. This is handy for NAS dashboards, document archives, photo libraries, cloud drives and self-hosted apps.
- **Upload by dragging.** Drag files from the other pane onto the page. When a page shows an upload button, the file picker starts in the other pane's folder.
- **Downloads go where you're looking.** A download is saved into the folder open in the other pane (or ~/Downloads when there's none), and the new file is selected there.
- **Sign-ins persist.** Cookies and sign-ins are kept between launches, so your web apps stay signed in.

### Network sharing
- **Browse from other devices.** Phones, tablets and other computers on the same network can browse chosen folders in a web browser. Share a folder from the Network Sharing sheet in the sidebar, or right-click a folder and choose **Share on Network…**.
- **Sign in with a key** or by scanning the QR code, which carries the key. Repeated wrong keys are slowed down. Hidden files are never shown, and the server won't follow links that lead outside a shared folder.
- **Browser view.** List and grid views with thumbnails, file downloads (which can be resumed), and whole folders as ZIP files.
- **Optional uploads** and new folders. You can also drag files onto the page to upload them.
- **Advertised on the network** through Bonjour. The connection is plain HTTP, so share only on networks you trust.

## Keyboard shortcuts

| Action | Keys |
|---|---|
| Switch pane | Tab |
| Open / Quick Look / Rename | Return / Space / F2 |
| Copy / Move to other pane | F5 / F6 |
| New folder | F7 or ⇧⌘N |
| New folder with selection | ⌃⌘N |
| Move to Trash / Undo | ⌫ or ⌦ / ⌘Z |
| Split View / Swap panes | ⌘\\ / ⌘U |
| New tab / next / previous | ⌘T / ⇧⌘] / ⇧⌘[ |
| Back / Forward / Up | ⌘[ / ⌘] / ⌘↑ |
| Go to address or folder | ⌘L |
| Filter / Select by pattern / Invert | ⌘F / ⌘S / ⇧⌘I |
| Thumbnails / List / size | ⌘1 / ⌘2 / ⌘+ ⌘− |
| Folder tree / Preview / Disk usage | ⌥⌘F / ⇧⌘P / ⇧⌘U |
| Compare / Sync folders / Sync browsing | ⇧⌘D / ⇧⌘S / ⇧⌘B |
| Same folder in other pane | ⇧⌘= |
| Hidden files / Reload | ⇧⌘. / ⌘R |
| Add to Favorites / Add SFTP server | ⌃⌘T / ⌘K |
| Copy path / Show in Finder / Terminal | ⌥⌘C / ⇧⌘R / ⌥⌘T |
| Empty Trash | ⇧⌘⌫ |

## Requirements

- macOS 14 or later
- Xcode command line tools (Swift 6 toolchain)

## Build

```sh
./build.sh            # builds build/Explorer.app
./build.sh --run      # builds and launches it
./build.sh --install  # builds, copies to /Applications and launches that copy
```

The build uses a shared Swift module cache at `~/may/app/swift-module-cache`, which is created if missing. Edit `build.sh` to put it somewhere else.

If a certificate named "Explorer Local Signing" exists in your login keychain, the app is signed with it. A stable signature keeps macOS's folder access and Full Disk Access permissions across rebuilds. Otherwise the app is signed ad hoc.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md). You may use, change and share Explorer for any non-commercial purpose. Commercial use is not permitted.
