import AppKit

/// Remove Empty Folders: folders below a folder that hold nothing, or only .DS_Store files and
/// other such empty folders. Only the topmost of them are listed (trashing one takes its empty
/// subfolders along). Hidden folders, packages and other drives are left alone; the folder itself
/// is never removed.
enum EmptyFolders {
    static let ignorable: Set<String> = [".DS_Store"]

    static func find(in root: URL, cancelled: () -> Bool = { false }) -> [URL] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isPackageKey, .volumeIdentifierKey]
        let rootVolume = (try? root.resourceValues(forKeys: [.volumeIdentifierKey]))?.volumeIdentifier as? NSObject
        var found: [URL] = []

        /// Whether `dir` is empty (in the sense above); adds its empty subfolders to `found` when it isn't.
        func visit(_ dir: URL) -> Bool { autoreleasepool { visitFolder(dir) } }
        func visitFolder(_ dir: URL) -> Bool {
            if cancelled() { return false }
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: []) else { return false }
            var empty = true
            var emptyChildren: [URL] = []
            for u in entries {
                let name = u.lastPathComponent
                if ignorable.contains(name) { continue }
                let v = try? u.resourceValues(forKeys: Set(keys))
                guard v?.isDirectory == true, v?.isSymbolicLink != true, v?.isPackage != true, !name.hasPrefix("."),
                      rootVolume == nil || (v?.volumeIdentifier as? NSObject)?.isEqual(rootVolume) == true
                else { empty = false; continue }
                if visit(u) { emptyChildren.append(u) } else { empty = false }
            }
            if !empty { found += emptyChildren }
            return empty
        }

        if visit(root) {
            // The folder itself is empty: offer its subfolders, not the folder.
            found = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
                .filter { !ignorable.contains($0.lastPathComponent) }
        }
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

extension Store {
    func removeEmptyFolders(in root: URL, side: Side) {
        let root = root.normalized
        guard root.isFileURL, !isInTrash(root) else { NSSound.beep(); return }
        flash("Looking for empty folders in “\(root.lastPathComponent)”…")
        DispatchQueue.global(qos: .userInitiated).async {
            let found = EmptyFolders.find(in: root)
            DispatchQueue.main.async { [self] in confirmRemoveEmpty(found, root: root, side: side) }
        }
    }

    private func confirmRemoveEmpty(_ found: [URL], root: URL, side: Side) {
        guard !found.isEmpty else { flash("No empty folders in “\(root.lastPathComponent)”"); return }
        let rootPath = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let rel = found.map { $0.path.hasPrefix(rootPath) ? String($0.path.dropFirst(rootPath.count)) : $0.path }
        let alert = NSAlert()
        alert.messageText = found.count == 1 ? "Move 1 empty folder to the Trash?"
                                             : "Move \(found.count) empty folders to the Trash?"
        var list = rel.prefix(12).map { "• " + $0 }.joined(separator: "\n")
        if rel.count > 12 { list += "\n… and \(rel.count - 12) more" }
        alert.informativeText = "In “\(root.lastPathComponent)”. These folders hold nothing, or only .DS_Store files and other empty folders:\n\n" + list
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        for p in allPanes { p.forget(Set(found)) }
        trashInBackground(found, stopAtError: false) { [self] moved, failure in
            finishRemoveEmpty(moved, failure, root: root)
        }
    }

    private func finishRemoveEmpty(_ moved: [(URL, URL)], _ failure: Error?, root: URL) {
        if !moved.isEmpty {
            pushUndo(moved.count == 1 ? "Moved empty folder “\(moved[0].0.lastPathComponent)” to Trash"
                                      : "Moved \(moved.count) empty folders to Trash") {
                for (original, trashed) in moved.reversed() {
                    try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try FileManager.default.moveItem(at: trashed, to: original)
                }
                Store.current?.tree.refresh(root)
            }
            tree.refresh(root)
        }
        reloadAll()
        if let failure { NSSound.beep(); flash("Couldn't move some folders to Trash: \(failure.localizedDescription)") }
    }
}
