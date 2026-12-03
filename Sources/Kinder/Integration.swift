import AppKit
import UniformTypeIdentifiers

// Default file browser, Open in Terminal, Trash.
extension Store {
    // MARK: Opened by other apps

    /// Folders open in the active pane; files are revealed (their folder, with them selected),
    /// which is what "Show in Finder"-style requests expect from a file browser.
    func reveal(_ urls: [URL]) {
        let urls = urls.filter(\.isFileURL)
        guard let first = urls.first else { return }
        let side = active
        if FileOps.isDirectory(first) && !NSWorkspace.shared.isFilePackage(atPath: first.path) {
            navigate(side, to: first)
        } else {
            let folder = first.parentFolder
            navigate(side, to: folder, select: first)
            let siblings = urls.filter { $0.parentFolder == folder }.map(\.normalized)
            if siblings.count > 1 { pane(side).selection = Set(siblings) }
        }
        focusRequest += 1
        NSApp.activate(ignoringOtherApps: true)
        NSApp.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
    }

    // MARK: Show in Finder

    /// Always Finder, by name: the usual "reveal in file viewer" calls would come straight back
    /// here when Kinder is the default file browser.
    /// `select`: reveal the items in their folder; otherwise open the folders themselves.
    func showInFinder(_ urls: [URL], select: Bool) {
        let urls = urls.filter(\.isFileURL)
        guard !urls.isEmpty else { NSSound.beep(); return }
        if !select {
            NSWorkspace.shared.open(urls, withApplicationAt: Self.finderURL, configuration: NSWorkspace.OpenConfiguration())
            return
        }
        // Selecting items needs Finder's "reveal" (macOS asks once to allow controlling Finder).
        let list = urls.map { "POSIX file \"\($0.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\""))\"" }
            .joined(separator: ", ")
        let source = "tell application \"Finder\"\nreveal {\(list)}\nactivate\nend tell"
        let folders = Array(Set(urls.map(\.parentFolder)))
        Task {
            if await Self.runFinderScript(source) != nil {
                // Not allowed to control Finder: at least open the folder there.
                NSWorkspace.shared.open(folders, withApplicationAt: Self.finderURL,
                                        configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            }
        }
    }

    // MARK: Default file browser

    static let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")

    /// Kinder answers "Show in Finder"-style requests (NSWorkspace's reveal in file viewer).
    /// Opening folders stays with Finder: macOS 26 refuses any other app for folders (paramErr).
    var isDefaultFileBrowser: Bool {
        let id = Bundle.main.bundleIdentifier ?? "local.kinder.app"
        return CFPreferencesCopyAppValue("NSFileViewer" as CFString, kCFPreferencesAnyApplication) as? String == id
    }

    func toggleDefaultFileBrowser() {
        let turnOn = !isDefaultFileBrowser
        let alert = NSAlert()
        if turnOn {
            alert.messageText = "Use Kinder as the default file browser?"
            alert.informativeText = """
                Apps that use the standard “Show in Finder” request (reveal a file in its folder) will \
                show it in Kinder.

                Opening a folder from another app still uses Finder: recent macOS versions don't let \
                another app be the default for folders. The Dock, Desktop and Open/Save dialogs stay \
                with Finder too.

                You can switch back to Finder from the same menu item.
                """
            if !Bundle.main.bundlePath.hasPrefix("/Applications/") {
                alert.informativeText += "\n\nKinder isn't in /Applications; if you move it later, turn this on again."
            }
            alert.addButton(withTitle: "Use Kinder")
        } else {
            alert.messageText = "Go back to Finder as the default file browser?"
            alert.addButton(withTitle: "Use Finder")
        }
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        // Read by AppKit's "reveal in file viewer" (NSWorkspace.activateFileViewerSelecting).
        let id = Bundle.main.bundleIdentifier ?? "local.kinder.app"
        CFPreferencesSetAppValue("NSFileViewer" as CFString, turnOn ? id as CFString : nil, kCFPreferencesAnyApplication)
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)

        // Folders too, where macOS still allows it (older versions); macOS 26 refuses, which is fine.
        let app = turnOn ? Bundle.main.bundleURL : Self.finderURL
        NSWorkspace.shared.setDefaultApplication(at: app, toOpen: .folder) { _ in
            Task { @MainActor in
                self.flash(turnOn ? "“Show in Finder” requests now open in Kinder" : "Finder handles “Show in Finder” requests again")
                self.defaultBrowserVersion += 1
            }
        }
    }

    // MARK: Terminal

    static let knownTerminals = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty",
        "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "dev.zed.Zed",
    ]

    /// Installed terminal apps, Terminal first.
    var terminalApps: [URL] {
        Self.knownTerminals.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    var terminalApp: URL {
        if let id = UserDefaults.standard.string(forKey: "terminalApp"),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) { return url }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
    }

    func setTerminalApp(_ app: URL) {
        UserDefaults.standard.set(Bundle(url: app)?.bundleIdentifier, forKey: "terminalApp")
        defaultBrowserVersion += 1 // refresh menus
    }

    /// ⌥⌘T: a terminal in the selected folder, or the pane's folder. On a server: an ssh session there.
    func openTerminal(_ side: Side, folder: URL? = nil) {
        let p = pane(side)
        let selectedFolder = p.selectedItems.count == 1 ? p.selectedItems.first.flatMap { $0.isDir ? $0.url : nil } : nil
        let dir = folder ?? selectedFolder ?? p.url
        if dir.isWeb { NSSound.beep(); flash("A web page has no folder to open a terminal in"); return }
        if dir.isRemote { openRemoteTerminal(dir); return }
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([dir], withApplicationAt: terminalApp, configuration: config) { _, error in
            if let error {
                Task { @MainActor in NSSound.beep(); self.flash("Couldn't open the terminal: \(error.localizedDescription)") }
            }
        }
    }

    /// Writes a small .command script that runs ssh (reusing Kinder's connection when it's open)
    /// and opens it in Terminal.
    private func openRemoteTerminal(_ dir: URL) {
        func shq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let target = dir.user.map { "\($0)@\(dir.host ?? "")" } ?? (dir.host ?? "")
        let remote = "cd \(shq(dir.path)) 2>/dev/null; exec \"$SHELL\" -l"
        let script = """
            #!/bin/sh
            rm -f "$0"
            exec ssh -t -p \(dir.port ?? 22) -o ControlMaster=auto -o ControlPath=/tmp/kinder-\(getuid())/%C \(shq(target)) \(shq(remote))

            """
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ssh-\(dir.host ?? "server")-\(UUID().uuidString.prefix(6)).command")
        do {
            try script.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") ?? terminalApp
            NSWorkspace.shared.open([file], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
        } catch {
            NSSound.beep()
            flash("Couldn't open the terminal: \(error.localizedDescription)")
        }
    }

    // MARK: Trash

    static var trashURL: URL { TrashFolders.home }

    func isInTrash(_ url: URL) -> Bool {
        guard url.isFileURL else { return false }
        let t = Self.trashURL.normalized.path
        return url.path == t || url.path.hasPrefix(t + "/") || url.path.contains("/.Trashes/")
    }

    /// Items in the Trash can't be "moved to the Trash" again: they're deleted for good, after asking.
    func deleteFromTrash(_ side: Side, _ items: [FileItem]) {
        let alert = NSAlert()
        alert.messageText = items.count == 1 ? "Delete “\(items[0].name)” immediately?" : "Delete \(items.count) items immediately?"
        alert.informativeText = "This can't be undone."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        var failed: String?
        for item in items {
            do { try FileManager.default.removeItem(at: item.url) } catch { failed = error.localizedDescription }
        }
        if let failed { NSSound.beep(); flash("Couldn't delete: \(failed)") }
        pane(side).reload()
    }

    /// ⇧⌘⌫. Deletes what's in your Trash (and your trash folders on other drives) after asking.
    /// Without Full Disk Access the Trash can't be read, so Finder is asked to empty it instead.
    func emptyTrash() {
        let fm = FileManager.default
        let folders = [Self.trashURL] + TrashFolders.others()
        var readable = true
        var items: [URL] = []
        for f in folders {
            do { items += try fm.contentsOfDirectory(at: f, includingPropertiesForKeys: nil) } catch {
                if f == Self.trashURL { readable = false }
            }
        }
        if readable && items.isEmpty { NSSound.beep(); flash("The Trash is empty"); return }
        let alert = NSAlert()
        alert.messageText = "Are you sure you want to permanently erase the items in the Trash?"
        alert.informativeText = (readable ? "\(Format.count(items.count, "item")) will be deleted. " : "")
            + "You can't undo this action."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Empty Trash")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        guard readable else { emptyTrashWithFinder(); return }
        busy = "Emptying the Trash…"
        let doomed = items
        Task { [self] in
            let failures = await Task.detached { () -> Int in
                var failed = 0
                for u in doomed where (try? FileManager.default.removeItem(at: u)) == nil { failed += 1 }
                return failed
            }.value
            busy = nil
            if failures > 0 {
                // Locked or in-use items: Finder knows how to deal with those.
                emptyTrashWithFinder()
            } else {
                NSSound(named: "Purr")?.play()
                flash("Emptied the Trash (\(Format.count(doomed.count, "item")))")
            }
            reloadAll()
        }
    }

    private func emptyTrashWithFinder() {
        busy = "Emptying the Trash…"
        Task { [self] in
            let error = await Self.runFinderScript("tell application \"Finder\" to empty trash")
            busy = nil
            if let error {
                NSSound.beep()
                flash("Couldn't empty the Trash: \(error)")
            } else {
                flash("Emptied the Trash")
            }
            reloadAll()
        }
    }

    /// Runs an AppleScript for Finder in a separate process, off the main thread: waiting for
    /// Finder (or for the "allow Kinder to control Finder" prompt) must never freeze the window.
    /// Returns the error text, or nil on success.
    static func runFinderScript(_ source: String) async -> String? {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", source]
            let err = Pipe()
            p.standardError = err
            p.standardOutput = FileHandle.nullDevice
            do { try p.run() } catch { return error.localizedDescription }
            p.waitUntilExit()
            guard p.terminationStatus != 0 else { return nil }
            let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "permission denied" : text
        }.value
    }

    static func openFullDiskAccessSettings() {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(u)
        }
    }
}

/// Where trashed files are: your Trash in your home folder, and on every other drive a hidden
/// `.Trashes/<your user id>` folder (macOS keeps files trashed from a drive on that drive).
/// The Trash view lists them all together, like Finder.
enum TrashFolders {
    static var home: URL {
        FileManager.default.urls(for: .trashDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
    }

    static func isHome(_ url: URL) -> Bool { url.isFileURL && url.normalized.path == home.normalized.path }

    /// Your trash folders on other mounted drives that exist.
    static func others() -> [URL] {
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: nil, options: [.skipHiddenVolumes]) ?? []
        return volumes.filter { $0.path != "/" }
            .map { $0.appendingPathComponent(".Trashes/\(getuid())", isDirectory: true) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Everything in the Trash, on every drive. Fails only if nothing at all can be read.
    static func list() throws -> [FileItem] {
        var items: [FileItem] = []
        var homeError: Error?
        do { items = try FileItem.listFolder(home) } catch { homeError = error }
        for folder in others() { items += (try? FileItem.listFolder(folder)) ?? [] }
        if let homeError, items.isEmpty { throw homeError }
        return items
    }
}
