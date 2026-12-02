# Explorer

A compact, keyboard-friendly two-pane file manager for macOS, written in Swift and SwiftUI with no third-party dependencies.

## Features

- **Two panes with tabs.** Each side has its own tabs (drag to reorder, middle-click to close). Copy, move and compare between the panes.
- **Finder-like handling.** Click selects and previews, double-click or Return opens, ⌫ moves to the Trash with an Undo banner (⌘Z). Drag files onto a folder to move or copy them into it, following Finder's rules (⌥ copies, ⌘ moves).
- **List and thumbnail views.** Thumbnails are cached in one SQLite file in `~/Library/Caches`, so folders seen before open instantly.
- **Preview pane and Quick Look.** Space opens Quick Look. With several items selected, the preview follows the last one added.
- **Folder tree** in the sidebar that follows the active pane and refreshes by itself.
- **Disk usage** of folders, like `du`, with cached results.
- **SFTP servers.** Browse and transfer over `/usr/bin/sftp`. Passwords are kept in the login Keychain, or you can use your SSH key.
- **Sync.** Compares the two panes' folders recursively and copies, updates or deletes so they match.
- **Network sharing.** Lets phones, tablets and other computers on the local network browse chosen folders in a web browser. Access needs a key, which the app also shows as a QR code. Downloads (also as ZIP) and optional uploads. Traffic is plain HTTP, so only use it on networks you trust.
- **Web pane.** A pane can show a web page.
- Toolbar buttons for a new text or Markdown file, a new folder, and Open in Terminal.

## Requirements

- macOS 14 or later
- Xcode command line tools (Swift 6 toolchain)

## Build

```sh
./build.sh            # builds build/Explorer.app
./build.sh --run      # builds and launches it
./build.sh --install  # builds, copies to /Applications and launches that copy
```

The build passes a shared Swift module cache at `~/may/app/swift-module-cache`, which is created if missing. Edit `build.sh` to put it somewhere else.

If a certificate named "Explorer Local Signing" exists in your login keychain, the app is signed with it. A stable signature keeps macOS's folder access and Full Disk Access permissions across rebuilds. Otherwise the app is signed ad hoc.

## License

[PolyForm Noncommercial 1.0.0](LICENSE.md)
