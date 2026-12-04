<p align="center"><img src="pics/icon.png" width="128" height="128" alt="Kinder icon: a two-pane window drawn as two smiling children"></p>

<h1 align="center">Kinder</h1>

<p align="center"><em>Kinder</em> is a play on Finder, and German for “children”. The icon shows the app's two panes as two kids.</p>

<table align="center">
<tr>
<td align="center"><img src="pics/themes/kinder.webp" width="260" alt="Zwei Kinder theme"><br><sub><b>Zwei Kinder</b> · the kids from the icon</sub></td>
<td align="center"><img src="pics/themes/sandbox.webp" width="260" alt="Sandkasten theme"><br><sub><b>Sandkasten</b> · sandbox</sub></td>
<td align="center"><img src="pics/themes/crayon.webp" width="260" alt="Malbuch theme"><br><sub><b>Malbuch</b> · colouring book</sub></td>
</tr>
<tr>
<td align="center"><img src="pics/themes/night.webp" width="260" alt="Sternenhimmel theme"><br><sub><b>Sternenhimmel</b> · starry sky</sub></td>
<td align="center"><img src="pics/themes/chalk.webp" width="260" alt="Tafel theme"><br><sub><b>Tafel</b> · chalkboard</sub></td>
<td align="center"><img src="pics/themes/plain.webp" width="260" alt="Plain theme"><br><sub><b>Plain</b> · the usual macOS look</sub></td>
</tr>
</table>
<p align="center"><sub>Playful themes, picked from the palette button in the sidebar or View → Theme.</sub></p>

A compact, keyboard-driven two-pane file manager for macOS. It is pure Swift/SwiftUI with no third-party dependencies, and it reaches across your disks, SFTP servers, the web and the devices on your local network.

**Either pane can be a browser tab.** Open your NAS, document archive, photo library or any web app next to a folder. Drag files from the other pane onto the page to upload them.

![Kinder in dark mode: Disk Usage on the left, a photo library in a web pane on the right](pics/web-pane.webp)

On the left, Disk Usage scans `~/Library`. On the right, a photo library (Immich) is open in a web pane.

## Features

### Window and layout
- **No title bar.** The content reaches the top edge, the traffic lights sit in the sidebar, and the whole window follows light and dark mode.
- **Sidebar** with the actions, Favorites, SFTP Servers, Network Sharing, and Locations (mounted volumes with their free space, plus the Trash). It also has a quick filter field. Hide it with ⌃⌘S or its button (the panes then reach the left edge, with a button next to the traffic lights to bring it back); click a section's title to fold it.
- **Readable path in narrow panes.** Middle folders fold into "…" (click it to jump to one), and narrow panes gather the less-used header buttons into a ⋯ menu.
- **Split View** (⌘\\) shows one or two panes. Tab switches the active pane, Swap Panes (⌘U) swaps them, and Split Evenly resets the divider. Each pane and the sidebar keep the width you drag them to.
- **Tabs** in each pane: New Tab (⌘T), Open in New Tab, ⇧⌘[ and ⇧⌘] to switch, drag to reorder, and middle-click or × to close. Close Other Tabs is in the tab menu.
- **Status bar** for each pane: item count, selection count and size, free space on the volume, and Disk Usage progress.

### Themes
- **Playful backgrounds.** Pick a theme from the palette button in the sidebar header or View → Theme. Each one tints the panes, sidebar, folder tree and preview and scatters a faint pattern behind them. Text, icons and selection look as usual.
  - **Zwei Kinder:** the colours of the icon. The left pane is the coral kid, the right pane the blue one, with small smileys.
  - **Sandkasten** (sandbox): warm sand with pebbles and starfish.
  - **Malbuch** (colouring book): crayon stars, hearts, suns and squiggles.
  - **Sternenhimmel** (starry sky): a deep blue night full of stars.
  - **Tafel** (chalkboard): a green board with chalk letters and sums.
  - **Plain:** the usual macOS look.
- **Light and dark.** The light themes follow your Mac's light or dark mode. Sternenhimmel and Tafel are night scenes, so they switch Kinder to dark mode while they're on.

### Browsing
- **List view** with sortable Name, Size and Modified columns. Folders expand in place with ← and → or a double-click.
- **Thumbnail view** (⌘1, and ⌘2 for the list). Change the thumbnail size with ⌘+ and ⌘−. Thumbnails are cached in one SQLite file in `~/Library/Caches`, so folders you've seen before open instantly. The cache can be managed under Thumbnail Cache….
- **Navigation:** Back and Forward (⌘[ and ⌘]), Enclosing Folder (⌘↑), Home (⇧⌘H), Downloads (⌥⌘L), Applications (⇧⌘A), and a clickable path bar.
- **Go to Address or Folder…** (⌘L) takes a path, `~/…`, an SFTP address or a web URL.
- **Files in Subfolders** (⌘B, or the stack button in the pane header): the tab lists every file in the folder and all its subfolders in one list, with no folders to expand. A Folder column shows where each file is and sorts like any other column. The filter, Select by Pattern, thumbnails (captioned with the subfolder), the preview, Batch Rename, Find Duplicates and copying all work across the whole tree.
  - The list fills in while it's being read, stops at 200,000 files (and says so), and updates by itself when files are added, removed or moved anywhere below.
  - Hidden files follow the Hidden files setting. App bundles and Photos libraries count as one item, and other drives aren't entered.
  - Copying or moving files from subfolders asks whether to **keep the subfolders** (`2024/Summer/a.jpg` → `target/2024/Summer/a.jpg`) or put them all into one folder.
  - Each tab remembers the mode. Local folders only for now.
- **Hidden files** toggle (⇧⌘.), Reload (⌘R), and Filter (⌘F) to narrow the current folder.
- **Folder Tree** (⌥⌘F): a folders panel like XnView's. It follows the active pane, lists folders only when you expand them, refreshes by itself, and accepts dropped files.
- **Live updates.** Panes refresh when files change on disk.
- **Full Disk Access.** If a folder needs it, the pane explains why and links to Privacy Settings.

### Selecting and opening
- **Finder-like keys.** A click selects, and ⇧-click and ⌘-click extend the selection. ⇧ with the arrow keys extends it in both list and thumbnail views. Return opens, Space opens Quick Look (also ⌘Y), F2 renames, and ⌫ or ⌦ moves items to the Trash. With Quick Look open, ↑/↓ step through the files; Tab moves the keyboard into the preview, where the arrows and Page Up/Down scroll a PDF or document, and Tab again goes back to the list.
- **Select by Pattern…** (⌘S): choose a wildcard pattern to Include or Exclude, or a ready-made set (All Files, All Folders, Pictures, Videos, Audio, Documents, Archives, Code, Larger than 100 MB or 1 GB, Top 10 by Size). Invert Selection is ⇧⌘I.
- **Open With** for one file, or **Always Open With** for every file of that type. Show Package Contents for app bundles.
- **Copy Path** (⌥⌘C), **Show in Finder** (⇧⌘R), and **Open in Terminal** (⌥⌘T), with a choice of Terminal app.
- **Use as Default File Browser** makes Kinder answer the standard "Show in Finder" request that apps send to reveal a file in its folder. Opening a folder from another app (and the Dock, Desktop and Open/Save dialogs) stays with Finder: recent macOS versions don't let another app be the default for folders.

### File operations
- **Copy or Move to the other pane** (F5 or ⇧⌘C, F6 or ⇧⌘M) with progress. On APFS a copy on the same volume is an instant clone.
- **Drag and drop** onto a folder (in the list, the thumbnails or the folder tree), or out to other apps. Following Finder, dropping on the same volume moves and dropping on another volume copies. Hold ⌥ to force a copy or ⌘ to force a move.
- **Copy and Paste** (⌘C and ⌘V) between folders, and to and from Finder.
- **New Folder** (F7 or ⇧⌘N), **New Folder with Selection** (⌃⌘N), and **New Text File** or **New Markdown File**. These are also buttons in the pane header.
- **Rename** in place (F2).
- **Batch Rename.** Select several items and press F2, or right-click and choose **Rename N Items…** (also **Batch Rename…** for one item). Every step shows its result in a live preview before anything changes:
  - **Find and replace**, as plain text or a regular expression, with capture groups (`IMG_(\d+)` → `Photo $1`). Optionally match case and include the extension.
  - **A name template** with tokens: `{name}` (after find and replace), `{orig}`, `{n}` (a number with start, step and digits, or `{n:3}`), `{date}` (modified), `{taken}` (when a photo was taken, from its EXIF data), `{parent}` (folder name) and `{ext}`. Dates take a format, for example `{taken:yyyy-MM-dd HH.mm.ss}`.
  - **Numbering order:** as shown, by name, by date modified or by date taken.
  - **Letter case** (lowercase, UPPERCASE, Title Case) and a **new or lowercased extension**.
  - **Presets** for common jobs: numbering, photos by date taken, folder name and number, spaces to dashes, removing text in brackets.

  Names that would clash, with each other or with files already there, are marked, and nothing is renamed until they're fixed. Names can be swapped or shifted within the batch (1→2, 2→3…). One ⌘Z undoes the whole batch. Local folders only for now.
- **Extract from PDF.** Right-click one or more PDFs and choose what to save:
  - **Photos:** the embedded images, unchanged (JPEG photos stay JPEG).
  - **Pages as PNG** or **Pages as JPEG:** every page drawn as sharp as the photos in the PDF (their own resolution, between 150 and 600 dpi; 300 dpi for pages without photos).

  The images go into a new folder named after the PDF, next to it (`report.pdf` → `report/`, or `report 2/` if that's taken). Undo moves the folder to the Trash. This uses [Poppler](https://poppler.freedesktop.org)'s `pdfimages` and `pdftoppm` (`brew install poppler`).
- **Remove Empty Folders…** (right-click a folder or empty space, or the Panes menu) finds folders below it that hold nothing, or only `.DS_Store` files and other such empty folders. It lists them first, then moves them to the Trash, undoable with ⌘Z. Hidden folders, packages and other drives are left alone.
- **Trash on every drive.** The Trash lists files trashed from external drives too (macOS keeps them on that drive), like Finder.
- **Move to Trash with Undo.** A banner offers Undo (⌘Z) for trashing, copies, moves, renames and new items. Empty Trash… is ⇧⌘⌫.

### Commands
- **Run your own commands on the selection.** The terminal button above each pane opens a menu: **Open in Terminal**, then your saved commands, which run on the selected items (or in the pane's folder). They're also in File → Run Command.
- **Placeholders:** `{files}` (all selected items, full paths), `{names}` (relative to the folder), `{dir}` (the pane's folder), and `{file}`, `{name}`, `{stem}`, `{ext}`, which run the command once per item, in that item's folder. Names are quoted for the shell, so spaces and quotes are safe.
- **Two ways to run:** quietly in the background (the panes refresh afterwards, and the output is shown if it fails), or in Terminal, to see the output or answer prompts. Commands run in a login shell, so Homebrew tools work.
- **Edit Commands…** adds, changes and reorders them; they're remembered. Examples to start with: `du -sh {files}`, `zip -qr Archive.zip {names}`, `sips -s format jpeg {file} --out {stem}.jpg`, `git status`.

### Finding duplicates
- **Find Duplicates.** Right-click a folder (or empty space for the folder you're in) and choose **Find Duplicates…**. Kinder looks through the folder and its subfolders. It finds:
  - **exact copies** of any file, whatever their names or dates. Files are compared by size, then by their first and last 64 KB, then by a SHA-256 of the whole file, so most files are never read in full.
  - **similar photos:** the same picture resized, re-saved or converted (HEIC ↔ JPEG), and crops of a photo. Apple's on-device Vision framework suggests candidates, and Kinder then checks every pair pixel by pixel: a copy must match the whole picture, and a crop must be found inside the other photo. Photos that merely show the same scene are not grouped. Nothing leaves your Mac.
- **Results in a tab.** The groups are listed with the space you'd free, and the selected group's files are shown side by side with size, dimensions, folder and a note such as "Smaller copy" or "Cropped or edited".
  - In each group, one file is suggested to keep. For exact copies, that's the oldest one not in Downloads or the Trash and not named like a copy. For photos, it's the one with the most pixels (RAW first, then the original rather than a later conversion).
  - Filter by **Exact** or **Similar**. The photo menu chooses how far matching goes: **Same Picture**, **With Crops** (the default), or **With Look-alikes**, which adds photos Vision finds very close but that aren't the same picture, labelled as such. Switching regroups instantly without scanning again.
  - Keys: ↑/↓ between groups, ←/→ between files, ⌫ marks or unmarks, K keeps, ⌘⌫ moves the selected file to the Trash right away (also the trash button on each thumbnail), Space for Quick Look, Return opens. Double-click shows the file in the other pane. The Preview panel shows the selected file.
- **Resolving,** undoable with ⌘Z: **Move to Trash**, **Move to Folder…**, or **Replace with Clones** for exact copies, which keeps every path but makes the copies share their disk space (APFS). A group always keeps at least one file, and files that changed since the scan are left alone.
- **Two folders.** With two panes open, **Find Files Also in "…"** (right-click empty space, or the Panes menu) shows only files of this pane that are also in the other one, and suggests keeping the other pane's copy. Handy for a camera import against your photo library.
- **Fast again.** Fingerprints are cached with the thumbnails, so scanning the same photos again is quick.

### Comparing and syncing
- **Compare** (⇧⌘D) colors items by how they compare with the other pane: only here, newer, older, or different.
- **Sync Folders…** (⇧⌘S) compares the two folders recursively and lists what it would copy, update, delete or flag as a conflict. You can review the list before it runs.
- **Sync Browsing** (⇧⌘B) keeps both panes in step as you move through matching folder trees.
- **Same Folder** (⇧⌘=) shows the active pane's folder in the other pane.

### Preview
- **Preview panel** (⇧⌘P) shows the selected file next to the panes, with no extra window:
  - **Markdown** is rendered (headings, lists, links, code), with a Source button to see the raw text;
  - **archives** (zip, rar, 7z, tar, tar.gz, tar.bz2, tar.xz…) show their contents as a folder tree with sizes. Drag any file or folder out of the list into a pane, Finder or another app; double-click opens it; right-click extracts it next to the archive; **Extract All** unpacks everything into a new folder (undoable). Uses macOS's own `tar` (libarchive), nothing to install;
  - **draw.io diagrams** (`.drawio`) are drawn by draw.io's own viewer, loaded from viewer.diagrams.net when shown (so it needs internet; the diagram isn't uploaded), with page switching and zoom, and a Source button;
  - **HTML pages** are rendered like in a browser, with their styles and pictures from the same folder, and a Source button. Scripts don't run, and clicked links open in your browser;
  - **PDFs** can be scrolled through, page by page;
  - **videos and audio** (mp4, mov, mp3…) play right in the panel;
  - **MKV, AVI, WMV and other videos macOS can't play** show a large frame, four more from through the video, the length, size and codecs, and a button to open them in your video app. They also get thumbnails. This uses [ffmpeg](https://ffmpeg.org) (`brew install ffmpeg`);
  - **images** (including HEIC, RAW and SVG) are shown fitted to the panel. SVG drawings are rendered sharp at any size, on white like a browser shows them, and get thumbnails too;
  - **text, code, logs and config files** are shown as plain text, including files without an extension;
  - **Office documents, Keynote and Pages files, fonts and more** get a Quick Look preview.
- **Multiple selection.** With several items selected, the preview follows the last one added, for example the newest photo after ⇧→.
- **Server files.** Small files on SFTP servers are downloaded so they can be previewed.

### Disk usage
- **Disk Usage** (⇧⌘U) adds folder sizes to the list, with a bar for each. Toggle between size on disk (like `du`) and apparent size.
- **Fast and cached.** The scan runs in the background with progress in the status bar. Results are cached, so entering a subfolder or going back up is instant. A cached size is refreshed when something inside that folder changes.

### SFTP servers
- **Add SFTP Server…** (⌘K): use a host name or an `~/.ssh/config` alias.
- **Login.** Passwords are stored in the login Keychain, all in one item ("Kinder passwords"), so after an update macOS asks once for access rather than once per server. Click **Always Allow**. Leave the password empty to log in with your SSH key. New host keys are remembered in `~/.ssh/known_hosts`.
- **Browse and transfer.** Browse remote folders like local ones. Copy, move, rename, delete, upload, download and create folders or files. Connect a server in either pane.
- **Fast.** It uses the system `sftp` with a shared SSH connection, so you log in only once per host.

### Web pane: a browser tab beside your files
- **Any pane can be a browser tab.** Type a web address in Go to Address (⌘L) and the pane shows the page, with Back, Forward, Reload, a load-progress bar and tabs like any other pane. This is handy for NAS dashboards, document archives, photo libraries, cloud drives and self-hosted apps.
- **Upload by dragging.** Drag files from the other pane onto the page. When a page shows an upload button, the file picker starts in the other pane's folder.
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
| Open / Quick Look / Rename (several: Batch Rename) | Return / Space / F2 |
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
| Files in subfolders (flat list) | ⌘B |
| Folder tree / Preview / Disk usage | ⌥⌘F / ⇧⌘P / ⇧⌘U |
| Compare / Sync folders / Sync browsing | ⇧⌘D / ⇧⌘S / ⇧⌘B |
| Same folder in other pane | ⇧⌘= |
| Hidden files / Reload | ⇧⌘. / ⌘R |
| Add to Favorites / Add SFTP server | ⌃⌘T / ⌘K |
| Copy path / Show in Finder / Terminal | ⌥⌘C / ⇧⌘R / ⌥⌘T |
| Empty Trash | ⇧⌘⌫ |

## Download

Get the latest `Kinder-<version>.zip` from [Releases](https://github.com/ziuxonem/kinder/releases), unzip it and move `Kinder.app` to Applications. Kinder isn't notarized by Apple, so macOS blocks the first launch. To allow it, open System Settings → Privacy & Security and click **Open Anyway**. Or run `xattr -dr com.apple.quarantine /Applications/Kinder.app` once.

## Requirements

- macOS 14 or later
- Xcode command line tools (Swift 6 toolchain)
- Optional: Poppler (`brew install poppler`) for extracting from PDFs, and ffmpeg (`brew install ffmpeg`) for MKV, AVI and WMV thumbnails

## Build

```sh
./build.sh
```

This builds Kinder, installs it to `/Applications` (quitting the running copy first) and launches it. No app bundle is left in the project folder.

The build uses a shared Swift module cache at `~/may/app/swift-module-cache`, which is created if missing. Edit `build.sh` to put it somewhere else.

If a code-signing certificate named "Kinder Local Signing" (or "Explorer Local Signing", from the app's earlier name) is in your login keychain, the app is signed with it. A stable signature keeps macOS's folder access and Full Disk Access permissions across rebuilds. Otherwise the app is signed ad hoc.

To make a release build, run `scripts/release.sh`. It builds one universal app for Apple silicon and Intel, signs it ad hoc and zips it to `.build/dist/Kinder-<version>.zip`. The version comes from `Resources/Info.plist`.

Kinder used to be called Explorer. On its first launch it takes over Explorer's settings, thumbnail cache and web sign-ins.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md). You may use, change and share Kinder for any non-commercial purpose. Commercial use is not permitted.
