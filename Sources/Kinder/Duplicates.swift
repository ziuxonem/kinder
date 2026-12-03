import AppKit
import SwiftUI

// MARK: - Session

/// One Find Duplicates scan and its results, shown in a pane tab (see DuplicatesView).
@MainActor @Observable
final class DuplicateSession {
    enum Filter: String, CaseIterable { case all = "All", exact = "Exact", similar = "Similar" }
    enum State { case scanning(DupProgress?), ready, cancelled, failed(String) }

    let roots: [URL]
    let side: Side
    @ObservationIgnored weak var store: Store?

    private(set) var state: State = .scanning(nil)
    private(set) var result: DupScanResult?
    private(set) var groups: [DupGroup] = []
    var filter: Filter = .all
    /// How far photo matching goes. Photos are only grouped when their pixels match (same picture,
    /// or a crop found inside the other); look-alikes are shown only when asked for.
    var level = MatchLevel(rawValue: UserDefaults.standard.integer(forKey: "dupMatchLevel2") - 1) ?? .crops {
        didSet {
            UserDefaults.standard.set(level.rawValue + 1, forKey: "dupMatchLevel2")
            scheduleRegroup()
        }
    }
    /// Marks the user changed (true = remove). Unchanged files follow the suggestion: all but the keeper.
    private(set) var overrides: [URL: Bool] = [:]
    /// Files already trashed, moved or replaced by a clone: no longer shown.
    private(set) var resolved = Set<URL>()
    private(set) var groupID: String?
    private(set) var fileIndex = 0

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var regroupTask: Task<Void, Never>?

    init(store: Store, side: Side, roots: [URL]) {
        self.store = store
        self.side = side
        self.roots = roots
    }

    var title: String {
        roots.count > 1 ? "Duplicates: \(roots[0].lastPathComponent) and \(roots[1].lastPathComponent)"
                        : "Duplicates in \(roots[0].lastPathComponent)"
    }

    // MARK: Scanning

    func start(showHidden: Bool) {
        task?.cancel()
        state = .scanning(nil)
        overrides = [:]
        resolved = []
        let roots = roots
        let report: @Sendable (DupProgress) -> Void = { [weak self] p in
            Task { @MainActor in
                if let s = self, case .scanning = s.state { s.state = .scanning(p) }
            }
        }
        task = Task { [weak self] in
            do {
                let r = try await Task.detached(priority: .userInitiated) {
                    try await DupScanner.scan(roots: roots, showHidden: showHidden, progress: report)
                }.value
                guard let self, !Task.isCancelled else { return }
                self.result = r
                await self.regroup()
                self.state = .ready
            } catch is CancellationError {
                self?.state = .cancelled
            } catch {
                self?.state = .failed(error.localizedDescription)
            }
        }
    }

    func cancel() {
        task?.cancel()
        regroupTask?.cancel()
        if case .scanning = state { state = .cancelled }
    }

    var hasPhotoGroups: Bool { (result?.photos.count ?? 0) > 1 }

    private func scheduleRegroup() {
        regroupTask?.cancel()
        regroupTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            await self?.regroup()
        }
    }

    private func regroup() async {
        guard let r = result else { return }
        let l = level
        let built = await Task.detached(priority: .userInitiated) { DupGrouper.groups(r, level: l) }.value
        setGroups(built)
    }

    /// Drops resolved files; a group needs two files left to stay.
    private func setGroups(_ built: [DupGroup]) {
        groups = built.compactMap { g in
            let files = g.files.filter { !resolved.contains($0.url) }
            guard files.count > 1 else { return nil }
            return files.count == g.files.count ? g : DupGroup(id: g.id, kind: g.kind, files: files, notes: g.notes)
        }
        clampSelection()
    }

    // MARK: What's shown and selected

    var shown: [DupGroup] {
        switch filter {
        case .all: groups
        case .exact: groups.filter { $0.kind == .exact }
        case .similar: groups.filter { $0.kind == .similar }
        }
    }

    var currentGroup: DupGroup? {
        let s = shown
        return s.first { $0.id == groupID } ?? s.first
    }

    var currentFile: DupFile? {
        guard let g = currentGroup else { return nil }
        return g.files[min(fileIndex, g.files.count - 1)]
    }

    func select(group: DupGroup, file: Int = 0) {
        groupID = group.id
        fileIndex = file
        refreshQuickLook()
    }

    func moveGroup(_ delta: Int) {
        let s = shown
        guard !s.isEmpty else { NSSound.beep(); return }
        let i = s.firstIndex { $0.id == currentGroup?.id } ?? 0
        let j = min(max(i + delta, 0), s.count - 1)
        if j == i && delta != 0 { NSSound.beep() }
        select(group: s[j])
    }

    func moveFile(_ delta: Int) {
        guard let g = currentGroup else { NSSound.beep(); return }
        let j = min(max(fileIndex + delta, 0), g.files.count - 1)
        if j == fileIndex { NSSound.beep() }
        fileIndex = j
        refreshQuickLook()
    }

    private func clampSelection() {
        if let g = currentGroup { groupID = g.id; fileIndex = min(fileIndex, g.files.count - 1) } else { groupID = nil; fileIndex = 0 }
    }

    // MARK: Marks

    func isMarked(_ f: DupFile, in g: DupGroup) -> Bool { overrides[f.url] ?? (f.url != g.files[0].url) }

    func marked(in g: DupGroup) -> [DupFile] { g.files.filter { isMarked($0, in: g) } }

    /// Every file marked for removal in the groups shown; never the last copy of a group.
    var markedFiles: [(file: DupFile, group: DupGroup)] {
        shown.flatMap { g -> [(DupFile, DupGroup)] in
            let m = marked(in: g)
            return m.count < g.files.count ? m.map { ($0, g) } : []
        }
    }

    func toggle(_ f: DupFile, in g: DupGroup) {
        let mark = !isMarked(f, in: g)
        if mark, marked(in: g).count + 1 >= g.files.count {
            NSSound.beep()
            store?.flash("Keep at least one copy")
            return
        }
        overrides[f.url] = mark
    }

    /// Keeps this one and marks every other file of the group.
    func keepOnly(_ f: DupFile, in g: DupGroup) {
        for other in g.files { overrides[other.url] = other.url != f.url }
    }

    func keep(_ f: DupFile) { overrides[f.url] = false }

    // MARK: Resolving

    /// Files that changed since the scan are left alone (the comparison no longer holds).
    private func unchanged(_ f: DupFile) -> Bool {
        guard let v = try? f.url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return false }
        return Int64(v.fileSize ?? -1) == f.size && (v.contentModificationDate ?? .distantPast) == f.modified
    }

    private func targets() -> (ok: [DupFile], changed: Int) {
        let all = markedFiles.map(\.file)
        let ok = all.filter(unchanged)
        return (ok, all.count - ok.count)
    }

    func trashMarked() {
        let (ok, changed) = targets()
        guard !ok.isEmpty else { NSSound.beep(); return }
        store?.trashInBackground(ok.map(\.url), stopAtError: false) { [weak self] moved, _ in
            self?.finish(moved.map(\.0), verb: "Moved", place: "to the Trash", changed: changed, failed: ok.count - moved.count) { [weak self] in
                for (original, trashed) in moved.reversed() { try FileManager.default.moveItem(at: trashed, to: original) }
                self?.unresolve(moved.map(\.0))
            }
        }
    }

    func moveMarked() {
        let (ok, changed) = targets()
        guard !ok.isEmpty else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Move Here"
        panel.message = "Move \(Format.count(ok.count, "marked file")) to:"
        guard panel.runModal() == .OK, let dir = panel.url else { return }
        var moved: [(URL, URL)] = []
        var failed = 0
        for f in ok {
            let dest = FileOps.uniqueURL(for: f.url.lastPathComponent, in: dir)
            do { try FileManager.default.moveItem(at: f.url, to: dest); moved.append((f.url, dest)) } catch { failed += 1 }
        }
        finish(moved.map(\.0), verb: "Moved", place: "to “\(dir.lastPathComponent)”", changed: changed, failed: failed) { [weak self] in
            for (original, dest) in moved.reversed() { try FileManager.default.moveItem(at: dest, to: original) }
            self?.unresolve(moved.map(\.0))
        }
    }

    /// Exact copies only: each marked file becomes an APFS clone of the kept one. The path stays,
    /// the content is the same, and the copies share their disk space.
    func cloneMarked() {
        var replaced: [URL] = []
        var failed = 0
        var changed = 0
        for (f, g) in markedFiles where g.kind == .exact {
            guard let keeper = g.files.first(where: { !isMarked($0, in: g) }) else { continue }
            guard unchanged(f), unchanged(keeper) else { changed += 1; continue }
            if Self.replaceWithClone(f.url, of: keeper.url) { replaced.append(f.url) } else { failed += 1 }
        }
        guard !replaced.isEmpty || failed > 0 || changed > 0 else { NSSound.beep(); return }
        finish(replaced, verb: "Replaced", place: "with clones", changed: changed, failed: failed, undo: nil)
        if failed > 0 { store?.flash("\(Format.count(failed, "file")) couldn't be cloned (clones need the same APFS volume)") }
    }

    /// One file straight to the Trash (the trash button on a card, ⌘⌫). Undoable.
    func trashOne(_ f: DupFile) {
        guard unchanged(f) else {
            NSSound.beep(); store?.flash("“\(f.url.lastPathComponent)” changed since the scan and was left alone"); return
        }
        store?.trashInBackground([f.url]) { [weak self] moved, failure in
            if let (_, t) = moved.first {
                self?.finish([f.url], verb: "Moved", place: "to the Trash", changed: 0, failed: 0) { [weak self] in
                    try FileManager.default.moveItem(at: t, to: f.url)
                    self?.unresolve([f.url])
                }
            } else if let failure {
                NSSound.beep(); self?.store?.flash("Couldn't move to the Trash: \(failure.localizedDescription)")
            }
        }
    }

    var canClone: Bool { markedFiles.contains { $0.group.kind == .exact } }

    nonisolated static func replaceWithClone(_ target: URL, of source: URL) -> Bool {
        let fm = FileManager.default
        let tmp = target.deletingLastPathComponent().appendingPathComponent(".kinder-clone-\(UUID().uuidString)")
        guard clonefile(source.path, tmp.path, 0) == 0 else { return false }
        // Keep the replaced file's dates and permissions.
        if let attrs = try? fm.attributesOfItem(atPath: target.path) {
            var keep: [FileAttributeKey: Any] = [:]
            for k in [FileAttributeKey.creationDate, .modificationDate, .posixPermissions] { keep[k] = attrs[k] }
            try? fm.setAttributes(keep, ofItemAtPath: tmp.path)
        }
        guard rename(tmp.path, target.path) == 0 else { try? fm.removeItem(at: tmp); return false }
        return true
    }

    private func finish(_ done: [URL], verb: String, place: String, changed: Int, failed: Int,
                        undo: (() throws -> Void)?) {
        guard let store else { return }
        if !done.isEmpty {
            resolved.formUnion(done)
            setGroups(groups)
            store.pushUndo("\(verb) \(Format.count(done.count, "duplicate")) \(place)", undo)
        }
        var notes: [String] = []
        if changed > 0 { notes.append("\(Format.count(changed, "file")) changed since the scan and \(changed == 1 ? "was" : "were") left alone") }
        if failed > 0 { notes.append("\(failed) failed") }
        if !notes.isEmpty { store.flash(notes.joined(separator: "; ")) }
    }

    private func unresolve(_ urls: [URL]) {
        resolved.subtract(urls)
        Task { await regroup() }
    }

    // MARK: Keys and Quick Look

    /// Keys while the Duplicates tab is active. Returns true when handled; file commands that would
    /// act on the folder listing (F5, ⌫…) are swallowed so they can't touch hidden files.
    func handleKey(_ code: UInt16, _ mods: NSEvent.ModifierFlags) -> Bool {
        if mods == [.command], code == 51 { // ⌘⌫: this file to the Trash now
            if let f = currentFile { trashOne(f) } else { NSSound.beep() }
            return true
        }
        guard mods.isEmpty else { return [8, 9].contains(code) && mods == [.command] } // ⌘C, ⌘V
        switch code {
        case 125: moveGroup(1)
        case 126: moveGroup(-1)
        case 123: moveFile(-1)
        case 124: moveFile(1)
        case 49: toggleQuickLook()
        case 40: if let f = currentFile { keep(f) } // K
        case 51, 117: if let f = currentFile, let g = currentGroup { toggle(f, in: g) } // ⌫ ⌦
        case 36, 76: if let f = currentFile { NSWorkspace.shared.open(f.url) }
        case 53: if QuickLook.isVisible { QuickLook.shared.close() } else { return false }
        case 96, 97, 98, 120: NSSound.beep() // F5 F6 F7 F2
        default: return false
        }
        return true
    }

    func toggleQuickLook() {
        if QuickLook.isVisible { QuickLook.shared.close(); return }
        guard let f = currentFile else { NSSound.beep(); return }
        QuickLook.shared.onArrow = { [weak self] delta in self?.moveFile(delta) }
        QuickLook.shared.show([f.url])
    }

    private func refreshQuickLook() {
        if QuickLook.isVisible, let f = currentFile { QuickLook.shared.show([f.url]) }
    }

    func showInOtherPane(_ f: DupFile) {
        store?.navigate(side.other, to: f.url.deletingLastPathComponent(), select: f.url)
    }

    /// Folder of a file, relative to the scanned folder it's in.
    func folder(of f: DupFile) -> String {
        let root = roots[min(f.root, roots.count - 1)]
        let dir = f.url.deletingLastPathComponent().path
        let base = root.deletingLastPathComponent().path
        return dir.hasPrefix(base) ? String(dir.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/")) : dir
    }
}

extension Store {
    /// Opens a Duplicates tab for a folder, or for two folders (files of the first that are also in the second).
    func findDuplicates(_ roots: [URL], side: Side) {
        let roots = roots.map(\.normalized)
        guard let first = roots.first, roots.allSatisfy(\.isFileURL) else { NSSound.beep(); return }
        newTab(side, url: first)
        let s = DuplicateSession(store: self, side: side, roots: roots)
        pane(side).duplicates = s
        s.start(showHidden: showHidden)
    }
}

// MARK: - View

struct DuplicatesView: View {
    let store: Store
    let pane: Pane
    let session: DuplicateSession

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { store.active = pane.side })
    }

    private var header: some View {
        // One row when there's room, otherwise the controls go on a second row.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { titleBlock; Spacer(minLength: 4); controls; rescan }
                .frame(height: 30)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { titleBlock; Spacer(minLength: 4); rescan }
                HStack(spacing: 8) { controls; Spacer(minLength: 0) }
            }
            .padding(.vertical, 5)
        }
        .padding(.horizontal, 10)
    }

    private var titleBlock: some View {
        HStack(spacing: 6) {
            Image(systemName: "square.on.square").foregroundStyle(.secondary)
            Text(session.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                .layoutPriority(1)
            if case .ready = session.state {
                let total = session.shown.reduce(Int64(0)) { $0 + $1.reclaimable }
                Text("\(Format.count(session.shown.count, "group")) · \(Format.bytes(total)) can be freed")
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            }
        }
    }

    @ViewBuilder private var controls: some View {
        @Bindable var session = session
        if case .ready = session.state {
            Picker("", selection: $session.filter) {
                ForEach(DuplicateSession.Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .controlSize(.small)
            if session.hasPhotoGroups {
                Picker("Photos", selection: $session.level) {
                    ForEach(MatchLevel.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .controlSize(.small)
                .help("Same Picture: resized, re-saved or converted copies. With Crops: also crops of a photo. With Look-alikes: also photos that only look similar (not checked pixel by pixel).")
            }
        }
    }

    private var rescan: some View {
        IconButton(systemName: "arrow.clockwise", help: "Scan again") { session.start(showHidden: store.showHidden) }
    }

    @ViewBuilder private var content: some View {
        switch session.state {
        case .scanning(let p):
            ScanProgressView(progress: p) { session.cancel() }
        case .cancelled:
            message("Scan cancelled", detail: "Scan again with the button at the top right.")
        case .failed(let error):
            message("The scan stopped", detail: error)
        case .ready:
            if session.shown.isEmpty {
                message(session.groups.isEmpty ? "No duplicates found" : "Nothing in this filter",
                        detail: session.result.map { "\(Format.count($0.fileCount, "file")) compared." } ?? "")
            } else {
                GeometryReader { geo in
                HStack(spacing: 0) {
                    GroupList(session: session)
                        .frame(width: min(230, max(150, geo.size.width * 0.38)))
                    Divider()
                    VStack(spacing: 0) {
                        if let g = session.currentGroup { GroupDetail(store: store, session: session, group: g) }
                        Divider()
                        footer
                    }
                }
                }
            }
        }
    }

    private var footer: some View {
        let marked = session.markedFiles
        let bytes = marked.reduce(Int64(0)) { $0 + $1.file.size }
        return ViewThatFits(in: .horizontal) {
            footerRow(marked: marked.count, bytes: bytes, labels: true)
            footerRow(marked: marked.count, bytes: bytes, labels: false)
        }
        .controlSize(.small)
        .disabled(marked.isEmpty)
        .padding(.horizontal, 10)
        .frame(height: 34)
    }

    /// The resolve buttons, with words when they fit and as icons when the pane is narrow.
    private func footerRow(marked: Int, bytes: Int64, labels: Bool) -> some View {
        HStack(spacing: 8) {
            Text(labels ? "\(Format.count(marked, "file")) marked · \(Format.bytes(bytes))" : "\(marked) · \(Format.bytes(bytes))")
                .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1).fixedSize()
            Spacer(minLength: 4)
            if session.canClone {
                footerButton("Replace with Clones", icon: "square.on.square.dashed", labels: labels,
                             help: "Exact copies only: each marked file becomes an APFS clone of the kept one. Paths stay, disk space is shared.") {
                    session.cloneMarked()
                }
            }
            footerButton("Move to Folder…", icon: "folder", labels: labels, help: "Move the marked files to a folder") { session.moveMarked() }
            footerButton("Move to Trash", icon: "trash", labels: labels, help: "Move the marked files to the Trash (⌥⌘⌫)") { session.trashMarked() }
                .keyboardShortcut(.delete, modifiers: [.command, .option])
        }
    }

    private func footerButton(_ title: String, icon: String, labels: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if labels { Text(title).fixedSize() } else { Image(systemName: icon) }
        }
        .help(help)
    }

    private func message(_ title: String, detail: String) -> some View {
        VStack(spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail).font(.system(size: 12)).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ScanProgressView: View {
    let progress: DupProgress?
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 10) {
            Text(label).font(.system(size: 12)).foregroundStyle(.secondary).monospacedDigit()
            if let p = progress, p.total > 0 {
                ProgressView(value: Double(p.done), total: Double(p.total)).frame(width: 260)
            } else {
                ProgressView().controlSize(.small)
            }
            Button("Cancel", action: cancel).controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var label: String {
        guard let p = progress else { return "Starting…" }
        switch p.phase {
        case .listing: return "Listing files… \(p.done.formatted()) found"
        case .comparing: return "Comparing files… \(p.done.formatted()) of \(p.total.formatted())"
        case .photos: return "Looking at photos… \(p.done.formatted()) of \(p.total.formatted())"
        case .checking: return "Checking similar photos pixel by pixel… \(p.done.formatted()) of \(p.total.formatted())"
        }
    }
}

private struct GroupList: View {
    let session: DuplicateSession

    var body: some View {
        let current = session.currentGroup?.id
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(session.shown) { g in
                        GroupRow(group: g, selected: g.id == current)
                            .id(g.id)
                            .contentShape(Rectangle())
                            .onTapGesture { session.select(group: g) }
                        Divider().padding(.leading, 8)
                    }
                }
            }
            .onChange(of: current) { if let current { proxy.scrollTo(current) } }
        }
    }
}

private struct GroupRow: View {
    let group: DupGroup
    let selected: Bool

    var body: some View {
        HStack(spacing: 8) {
            ZStack(alignment: .leading) {
                ForEach(Array(group.files.prefix(3).enumerated()), id: \.offset) { i, f in
                    DupThumb(file: f, size: 28)
                        .frame(width: 28, height: 28)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .textBackgroundColor), lineWidth: 1))
                        .offset(x: CGFloat(i) * 9)
                }
            }
            .frame(width: 46, alignment: .leading)
            VStack(alignment: .leading, spacing: 1) {
                Text(group.kind == .exact ? "\(group.files.count) exact copies" : "\(group.files.count) similar photos")
                    .font(.system(size: 12, weight: .medium))
                Text("\(group.files[0].url.lastPathComponent) · \(Format.bytes(group.reclaimable))")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.18) : .clear)
    }
}

private struct GroupDetail: View {
    let store: Store
    let session: DuplicateSession
    let group: DupGroup

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 170, maximum: 260), spacing: 10)], spacing: 10) {
                ForEach(Array(group.files.enumerated()), id: \.element.id) { i, f in
                    DupCard(session: session, group: group, file: f, current: i == min(session.fileIndex, group.files.count - 1))
                        // One click handler for the card: a separate double-click recognizer made
                        // the buttons on the card (trash, Keep/Remove) ignore clicks.
                        .onTapGesture {
                            store.active = session.side
                            session.select(group: group, file: i)
                            if (NSApp.currentEvent?.clickCount ?? 1) >= 2 { session.showInOtherPane(f) }
                        }
                        .contextMenu {
                            Button("Keep") { session.keep(f) }
                            Button("Keep Only This") { session.keepOnly(f, in: group) }
                            Button(session.isMarked(f, in: group) ? "Unmark" : "Mark for Removal") { session.toggle(f, in: group) }
                            Button("Move to Trash (⌘⌫)") { session.trashOne(f) }
                            Divider()
                            Button("Open") { NSWorkspace.shared.open(f.url) }
                            Button("Quick Look") { session.select(group: group, file: i); session.toggleQuickLook() }
                            Button("Show in Other Pane") { session.showInOtherPane(f) }
                            Button("Show in Finder") { store.showInFinder([f.url], select: true) }
                        }
                }
            }
            .padding(10)
            Text("Click to select · ⌫ marks or unmarks · K keeps · ⌘⌫ or the trash button moves one file to the Trash · Space for Quick Look · double-click shows it in the other pane")
                .font(.system(size: 11)).foregroundStyle(.tertiary)
                .padding(.horizontal, 10).padding(.bottom, 10)
        }
    }
}

private struct DupCard: View {
    let session: DuplicateSession
    let group: DupGroup
    let file: DupFile
    let current: Bool
    @State private var hovering = false

    var body: some View {
        let marked = session.isMarked(file, in: group)
        VStack(alignment: .leading, spacing: 3) {
            DupThumb(file: file, size: 240)
                .frame(maxWidth: .infinity)
                .frame(height: 130)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .opacity(marked ? 0.55 : 1)
                .overlay(alignment: .topTrailing) {
                    if hovering || current {
                        Image(systemName: "trash")
                            .font(.system(size: 11, weight: .semibold))
                            .frame(width: 24, height: 22)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 6))
                            .contentShape(Rectangle())
                            // Ahead of the card's own click handling, which otherwise takes the click.
                            .highPriorityGesture(TapGesture().onEnded { session.trashOne(file) })
                            .accessibilityAddTraits(.isButton)
                            .accessibilityLabel("Move to Trash")
                            .padding(5)
                            .help("Move this file to the Trash now (⌘⌫)")
                    }
                }
            Text(file.url.lastPathComponent)
                .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                .help(file.url.path)
            Text(file.width > 0 ? "\(file.width)×\(file.height) · \(Format.bytes(file.size))" : Format.bytes(file.size))
                .font(.system(size: 11)).foregroundStyle(.secondary).monospacedDigit()
            Text(session.folder(of: file))
                .font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                .help(file.url.deletingLastPathComponent().path)
            HStack(spacing: 6) {
                Label(marked ? "Remove" : "Keep", systemImage: marked ? "trash" : "checkmark")
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .fixedSize() // a narrow pane squeezed it into a tall sliver
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Capsule().fill((marked ? Color.red : Color.green).opacity(0.16)))
                    .foregroundStyle(marked ? Color.red : Color.green)
                    .contentShape(Capsule())
                    .highPriorityGesture(TapGesture().onEnded { session.toggle(file, in: group) })
                    .accessibilityAddTraits(.isButton)
                .help(marked ? "Marked for removal: click to keep" : "Kept: click to mark for removal")
                if let note = group.notes[file.url] {
                    Text(note).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .padding(.top, 2)
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(current ? 0.07 : 0.03)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(current ? Color.accentColor : Color.primary.opacity(0.1), lineWidth: current ? 2 : 0.5))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// A file's thumbnail (photos, videos, PDFs) or its icon, from the shared thumbnail cache.
private struct DupThumb: View {
    let file: DupFile
    let size: Int
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            Color.primary.opacity(0.04)
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: size <= 40 ? .fill : .fit)
            } else {
                Image(nsImage: NSWorkspace.shared.icon(forFile: file.url.path)).resizable().aspectRatio(contentMode: .fit)
                    .padding(size <= 40 ? 2 : 24)
            }
        }
        .task(id: file.url) {
            guard let item = FileItem(url: file.url), Thumbnails.hasThumbnail(item) else { return }
            image = await Thumbnails.image(for: item, px: size <= 40 ? 128 : 256)
        }
    }
}

