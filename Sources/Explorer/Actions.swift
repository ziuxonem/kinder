import AppKit
import UniformTypeIdentifiers

// Quick Look, Open With and New Folder with Selection.
extension Store {
    // MARK: Quick Look

    /// Space: preview the selection, or close the preview.
    func toggleQuickLook(_ side: Side) {
        if QuickLook.isVisible { QuickLook.shared.close(); return }
        QuickLook.shared.onArrow = { [weak self] delta in
            guard let self else { return }
            self.moveSelection(self.active, by: delta)
        }
        updateQuickLook(side, force: true)
    }

    /// Keeps an open preview in step with the selection (arrow keys).
    func updateQuickLook(_ side: Side, force: Bool = false) {
        guard force || QuickLook.isVisible else { return }
        let p = pane(side)
        let items = visible(side).filter { p.selection.contains($0.url) }
        guard !items.isEmpty else { if force { NSSound.beep() }; return }
        if !p.isRemote { QuickLook.shared.show(items.map(\.url)); return }
        // Server files are downloaded first; folders can't be previewed there.
        let files = items.filter { !$0.isDir }
        guard !files.isEmpty else { if force { NSSound.beep() }; return }
        Task { [self] in
            guard let local = await downloadForViewing(files),
                  pane(side).selection == p.selection else { return }
            QuickLook.shared.show(local)
        }
    }

    /// Selects the next/previous row (single selection) and scrolls to it.
    func moveSelection(_ side: Side, by delta: Int) {
        let p = pane(side)
        let rows = visible(side)
        guard !rows.isEmpty else { return }
        let current = rows.lastIndex { p.selection.contains($0.url) }
        let next = current.map { min(max($0 + delta, 0), rows.count - 1) } ?? (delta > 0 ? 0 : rows.count - 1)
        p.selection = [rows[next].url]
        p.requestScroll()
    }

    // MARK: Open With

    func contentType(_ item: FileItem) -> UTType {
        if item.url.isFileURL, let t = (try? item.url.resourceValues(forKeys: [.contentTypeKey]))?.contentType { return t }
        return UTType(filenameExtension: item.url.pathExtension) ?? .data
    }

    /// Apps that can open the type, default first, then by name.
    func apps(for type: UTType) -> (default: URL?, all: [URL]) {
        let ws = NSWorkspace.shared
        let def = ws.urlForApplication(toOpen: type)
        var seen = Set<String>()
        var list: [URL] = []
        for app in ([def].compactMap { $0 } + ws.urlsForApplications(toOpen: type)) {
            let id = Bundle(url: app)?.bundleIdentifier ?? app.path
            if seen.insert(id).inserted { list.append(app) }
        }
        let rest = list.dropFirst(def == nil ? 0 : 1).sorted {
            Self.appName($0).localizedStandardCompare(Self.appName($1)) == .orderedAscending
        }
        return (def, (def.map { [$0] } ?? []) + rest)
    }

    static func appName(_ app: URL) -> String {
        FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
    }

    static func appIcon(_ app: URL) -> NSImage {
        let img = NSWorkspace.shared.icon(forFile: app.path)
        img.size = NSSize(width: 16, height: 16)
        return img
    }

    /// Opens the selected files once with `app` (nil = choose an app).
    func openSelection(_ side: Side, ids: Set<URL>, with app: URL?) {
        guard let app = app ?? chooseApp() else { return }
        let p = pane(side)
        let files = p.allItems.filter { ids.contains($0.url) && !$0.isDir }
        guard !files.isEmpty else { NSSound.beep(); return }
        if p.isRemote { openRemoteFiles(files, with: app) } else { open(files.map(\.url), with: app) }
    }

    private func openRemoteFiles(_ files: [FileItem], with app: URL) {
        Task { [self] in
            guard let local = await downloadForViewing(files) else { return }
            open(local, with: app)
        }
    }

    /// Makes `app` the default for every file of this type (like Finder's Get Info → Change All).
    func setDefaultApp(_ appOrNil: URL?, for type: UTType, example: String) {
        guard let app = appOrNil ?? chooseApp() else { return }
        let name = Self.appName(app)
        let what = type.preferredFilenameExtension.map { "“.\($0)”" } ?? (type.localizedDescription ?? "these")
        let alert = NSAlert()
        alert.messageText = "Always open \(what) files with \(name)?"
        alert.informativeText = "This changes the default app for all \(type.localizedDescription ?? "files of this kind") on this Mac, like “\(example)”."
        alert.addButton(withTitle: "Change All")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type) { error in
            Task { @MainActor in
                if let error {
                    NSSound.beep()
                    self.flash("Couldn't change the default app: \(error.localizedDescription)")
                } else {
                    self.flash("\(what) files now open with \(name)")
                }
            }
        }
    }

    private func chooseApp() -> URL? {
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = "Choose"
        panel.message = "Choose an application"
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: New Folder with Selection

    /// ⌃⌘N: puts the selected items into a new folder, then asks for its name.
    func newFolderWithSelection(_ side: Side) {
        let p = pane(side)
        let items = p.selectedItems
        guard !items.isEmpty else { NSSound.beep(); flash("Select the items to put in the new folder"); return }
        let baseName = "New Folder With Items"
        if p.isRemote {
            var name = baseName
            var n = 2
            while p.itemsByName[name] != nil { name = "\(baseName) \(n)"; n += 1 }
            let folder = p.url.appendingPathComponent(name)
            runRemote("Moving", items.count) {
                try SFTP.mkdir(folder)
                for item in items { try SFTP.rename(item.url, to: folder.appendingPathComponent(item.name)) }
            } done: { [self] err in
                if err == nil {
                    p.selection = [folder.normalized]
                    renameTarget = folder.normalized
                }
            }
            return
        }
        let fm = FileManager.default
        let folder = FileOps.uniqueURL(for: baseName, in: p.url)
        var moved: [(from: URL, to: URL)] = []
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            for item in items {
                let dst = folder.appendingPathComponent(item.name)
                try fm.moveItem(at: item.url, to: dst)
                moved.append((item.url, dst))
            }
        } catch {
            // Put back whatever moved, so a failure leaves things as they were.
            for m in moved.reversed() { try? fm.moveItem(at: m.to, to: m.from) }
            try? fm.removeItem(at: folder)
            NSSound.beep()
            flash("Couldn't create the folder: \(error.localizedDescription)")
            p.reload()
            return
        }
        pushUndo("Moved \(Format.count(moved.count, "item")) into “\(folder.lastPathComponent)”") {
            for m in moved.reversed() { try fm.moveItem(at: m.to, to: m.from) }
            try fm.removeItem(at: folder)
        }
        p.go(p.url, select: folder, history: false)
        renameTarget = folder.normalized
    }
}
