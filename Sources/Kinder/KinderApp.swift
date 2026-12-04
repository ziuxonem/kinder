import Quartz
import SwiftUI
import WebKit

struct KinderApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var store = Store()

    var body: some Scene {
        Window("Kinder", id: "main") {
            ContentView(store: store)
                .frame(minWidth: 760, minHeight: 320)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1100, height: 620)
        // Folders opened by other apps go to AppDelegate.application(_:open:) only: SwiftUI handling
        // them too presented the window again, with its opening animation.
        .handlesExternalEvents(matching: [])
        .commands {
            CommandGroup(after: .appInfo) {
                let _ = store.defaultBrowserVersion
                Toggle("Use as Default File Browser", isOn: Binding(get: { store.isDefaultFileBrowser },
                                                                   set: { _ in store.toggleDefaultFileBrowser() }))
            }
            CommandGroup(replacing: .newItem) {
                Button("New Tab") { store.newTab(store.active) }
                    .keyboardShortcut("t")
                // ⌘W is handled by the key monitor: it closes a tab, or the window when only one is left.
                Button("Close Tab (⌘W)") { store.closeTab(store.active) }
                    .disabled(store.tabs(store.active).count < 2)
                Button("Show Next Tab") { store.cycleTab(store.active, by: 1) }
                    .keyboardShortcut("]", modifiers: [.command, .shift])
                Button("Show Previous Tab") { store.cycleTab(store.active, by: -1) }
                    .keyboardShortcut("[", modifiers: [.command, .shift])
                Divider()
                Button("New Folder (F7)") { store.newFolder(store.active) }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("New Folder with Selection") { store.newFolderWithSelection(store.active) }
                    .keyboardShortcut("n", modifiers: [.command, .control])
                Divider()
                Button("Quick Look (Space)") { store.toggleQuickLook(store.active) }
                    .keyboardShortcut("y")
            }
            // ⌘Z, ⌘C, ⌘V are handled by the key monitor in ContentView so they still work in text fields.
            CommandGroup(replacing: .undoRedo) {
                Button(store.undoLabel.map { "Undo \($0) (⌘Z)" } ?? "Undo (⌘Z)") { store.undo() }
                    .disabled(store.undoLabel == nil)
            }
            CommandGroup(after: .sidebar) {
                Button("as Thumbnails") { store.setViewMode(.thumbnails, store.active) }
                    .keyboardShortcut("1")
                Button("as List") { store.setViewMode(.list, store.active) }
                    .keyboardShortcut("2")
                Button("Bigger Thumbnails") { store.zoomThumbnails(32) }
                    .keyboardShortcut("+")
                Button("Smaller Thumbnails") { store.zoomThumbnails(-32) }
                    .keyboardShortcut("-")
                Button("Thumbnail Cache…") { store.manageThumbnailCache() }
                Toggle("Show Files in Subfolders", isOn: Binding(get: { store.activePane.flat }, set: { _ in store.toggleFlat(store.active) }))
                    .keyboardShortcut("b")
                Divider()
                Toggle("Folder Tree", isOn: Binding(get: { store.showTree }, set: { store.showTree = $0 }))
                    .keyboardShortcut("f", modifiers: [.command, .option])
                Toggle("Preview", isOn: Binding(get: { store.showPreview }, set: { store.showPreview = $0 }))
                    .keyboardShortcut("p", modifiers: [.command, .shift])
                Divider()
                Button(store.showHidden ? "Hide Hidden Files" : "Show Hidden Files") { store.showHidden.toggle() }
                    .keyboardShortcut(".", modifiers: [.command, .shift])
                Button("Reload") { store.reloadAll(rescanDU: true) }
                    .keyboardShortcut("r")
                Button("Filter") { store.searchFocusRequest += 1 }
                    .keyboardShortcut("f")
                Divider()
                Menu("Theme") { ThemePicker(store: store) }
                Divider()
            }
            CommandMenu("Go") {
                Button("Back") { store.goBack(store.active) }.keyboardShortcut("[")
                Button("Forward") { store.goForward(store.active) }.keyboardShortcut("]")
                Button("Enclosing Folder") { store.goUp(store.active) }
                    .keyboardShortcut(.upArrow)
                Button("Open Selection (Return)") { store.open(store.active) }
                Divider()
                Button("Go to Address or Folder…") { store.showGoTo() }
                    .keyboardShortcut("l")
                Divider()
                Button("Home") { store.navigate(store.active, to: FileManager.default.homeDirectoryForCurrentUser) }
                    .keyboardShortcut("h", modifiers: [.command, .shift])
                Button("Downloads") {
                    store.navigate(store.active, to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads"))
                }
                .keyboardShortcut("l", modifiers: [.command, .option])
                Button("Trash") { store.navigate(store.active, to: Store.trashURL) }
                Button("Applications") { store.navigate(store.active, to: URL(fileURLWithPath: "/Applications")) }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Divider()
                Button("Switch Pane (Tab)") { store.active = store.active.other; store.focusRequest += 1 }
                    .disabled(!store.split)
            }
            CommandMenu("Panes") {
                Toggle("Sidebar", isOn: Binding(get: { store.showSidebar }, set: { store.showSidebar = $0 }))
                    .keyboardShortcut("s", modifiers: [.control, .command])
                Toggle("Split View", isOn: Binding(get: { store.split }, set: { _ in store.toggleSplit() }))
                    .keyboardShortcut("\\")
                Divider()
                Button("Find Duplicates in Folder…") { store.findDuplicates([store.activePane.url], side: store.active) }
                    .disabled(!store.activePane.url.isFileURL)
                Button("Remove Empty Folders…") { store.removeEmptyFolders(in: store.activePane.url, side: store.active) }
                    .disabled(!store.activePane.url.isFileURL)
                Button("Find Files Also in Other Pane…") {
                    store.findDuplicates([store.activePane.url, store.pane(store.active.other).url], side: store.active)
                }
                .disabled(!store.split || !store.activePane.url.isFileURL || !store.pane(store.active.other).url.isFileURL
                          || store.activePane.url == store.pane(store.active.other).url)
                Divider()
                Button("Copy to Other Pane (F5)") { store.transfer(move: false) }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                Button("Move to Other Pane (F6)") { store.transfer(move: true) }
                    .keyboardShortcut("m", modifiers: [.command, .shift])
                Button("Sync Folders…") { store.openSync() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                Divider()
                Toggle("Sync Browsing", isOn: Binding(get: { store.syncBrowsing }, set: { store.syncBrowsing = $0 }))
                    .keyboardShortcut("b", modifiers: [.command, .shift])
                Toggle("Compare", isOn: Binding(get: { store.compare }, set: { store.compare = $0 }))
                    .keyboardShortcut("d", modifiers: [.command, .shift])
                Divider()
                Button("Show Same Folder in Other Pane") { store.mirrorActive() }
                    .keyboardShortcut("=", modifiers: [.command, .shift])
                Toggle("Disk Usage", isOn: Binding(get: { store.activePane.duMode },
                                                   set: { _ in store.toggleDiskUsage(store.active) }))
                    .keyboardShortcut("u", modifiers: [.command, .shift])
                Button(store.duApparent ? "Show Size on Disk" : "Show Apparent Size") { store.duApparent.toggle() }
                Divider()
                Button("Select by Pattern…") { store.showRegexSelect() }
                    .keyboardShortcut("s")
                Button("Invert Selection") { store.invertSelection(store.active) }
                    .keyboardShortcut("i", modifiers: [.command, .shift])
                Divider()
                Button("Add to Favorites") { store.addSelectionToFavorites(store.active) }
                    .keyboardShortcut("t", modifiers: [.command, .control])
                Button("Add SFTP Server…") { store.addServer() }
                    .keyboardShortcut("k")
                Divider()
                Button("Split Evenly") { UserDefaults.standard.set(0.5, forKey: "paneRatio") }
                    .disabled(!store.split)
                Button("Swap Panes") { store.swapPanes() }
                    .disabled(!store.split)
                    .keyboardShortcut("u")
                Divider()
                Button("Rename… (F2)") { store.beginRename(store.active) }
                Button("Batch Rename…") { store.beginBatchRename(store.active) }
                Button("Move to Trash (⌫)") { store.trashSelection(store.active) }
                Button("Copy Path") { store.copyPath(store.active) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                Button("Show in Finder") { store.revealInFinder(store.active) }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                Button("Open in Terminal") { store.openTerminal(store.active) }
                    .keyboardShortcut("t", modifiers: [.command, .option])
                Menu("Run Command") {
                    ForEach(store.commands.commands) { cmd in
                        Button(cmd.name) { store.runCommand(cmd, side: store.active) }
                    }
                    Divider()
                    Button("Edit Commands…") { store.commands.showEditor = true }
                }
                Menu("Terminal App") {
                    let _ = store.defaultBrowserVersion
                    ForEach(store.terminalApps, id: \.self) { app in
                        Toggle(Store.appName(app), isOn: Binding(get: { store.terminalApp == app },
                                                                 set: { _ in store.setTerminalApp(app) }))
                    }
                }
                Divider()
                Button("Empty Trash…") { store.emptyTrash() }
                    .keyboardShortcut(.delete, modifiers: [.command, .shift])
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Gives memory freed after a big job (a large listing, a duplicate scan, many thumbnails)
    /// back to macOS: malloc keeps freed pages otherwise, and they count against the app.
    static func releaseFreeMemory() { malloc_zone_pressure_relief(nil, 0) }

    func applicationDidResignActive(_ notification: Notification) { Self.releaseFreeMemory() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        HangRecorder.start()
        Timer.scheduledTimer(withTimeInterval: 120, repeats: true) { _ in AppDelegate.releaseFreeMemory() }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if ProcessInfo.processInfo.environment["KINDER_RESIZE_TEST"] != nil { ResizeTest.run() }
        if let path = ProcessInfo.processInfo.environment["KINDER_KEY_TEST"] { KeyTest.run(deleting: path) }
        if ProcessInfo.processInfo.environment["KINDER_DU_TEST"] != nil { DUTest.run() }
        if ProcessInfo.processInfo.environment["KINDER_GRID_TEST"] != nil { GridTest.run() }
        if let dir = ProcessInfo.processInfo.environment["KINDER_PREVIEW_TEST"] { PreviewTest.run(dir) }
        if ProcessInfo.processInfo.environment["KINDER_CLICK_TEST"] != nil { ClickTest.run() }
        if ProcessInfo.processInfo.environment["KINDER_HANG_TEST"] != nil {
            // Developer check: freeze the main thread for 5 s, then report whether a sample was saved.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                Thread.sleep(forTimeInterval: 5)
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Kinder")
                    let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                    print("hang samples:", files.filter { $0.hasPrefix("hang-") }.count)
                    fflush(stdout); exit(0)
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_TREE_TEST"] { TreeTest.run(dir) }
        if let spec = ProcessInfo.processInfo.environment["KINDER_SYNC_TEST"] { SyncTest.run(spec) }
        if ProcessInfo.processInfo.environment["KINDER_TABS_TEST"] != nil { TabsTest.run() }
        if let dir = ProcessInfo.processInfo.environment["KINDER_TREEWATCH_TEST"] { TreeWatchTest.run(dir) }
        if let dir = ProcessInfo.processInfo.environment["KINDER_CURSOR_TEST"] { CursorTest.run(dir) }
        if let dir = ProcessInfo.processInfo.environment["KINDER_THEME_TEST"] { ThemeTest.run(dir) }
        if let pdfs = ProcessInfo.processInfo.environment["KINDER_PDF_TEST"] { PDFTest.run(pdfs) }
        if let dir = ProcessInfo.processInfo.environment["KINDER_DUP_TEST"] { DupTest.run(dir) }
        if let spec = ProcessInfo.processInfo.environment["KINDER_DROP_FILE"] {
            // store.drop(file, into: folder) for "file|folder", then what happened.
            let parts = spec.split(separator: "|").map(String.init)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current, parts.count == 2 else { exit(2) }
                let ok = store.drop([URL(fileURLWithPath: parts[0])], into: URL(fileURLWithPath: parts[1]))
                print("drop returned:", ok, "| busy:", store.busy ?? "-")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    let name = URL(fileURLWithPath: parts[0]).lastPathComponent
                    print("in folder:", FileManager.default.fileExists(atPath: parts[1] + "/" + name), "| still at source:", FileManager.default.fileExists(atPath: parts[0]),
                          "| notice:", store.notice ?? "-", "| undo:", store.undoLabel ?? "-")
                    fflush(stdout); exit(0)
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_DROP_ROWS"] {
            // The drop row lookup: for some rows, a point in the middle of the row (in the list's
            // SwiftUI frame) must map back to that row; and the table must not take drags itself.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                if store.left.flat { store.toggleFlat(.left) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                store.setViewMode(.list, .left)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                    guard let table = TableTuner.tables[.left]?.value, let scroll = table.enclosingScrollView else { print("no table"); exit(2) }
                    let rows = store.visible(.left)
                    for i in [0, 1, rows.count - 1] where rows.indices.contains(i) {
                        let r = table.rect(ofRow: i)
                        let inScroll = scroll.convert(NSPoint(x: r.midX, y: r.midY), from: table)
                        let swiftUI = CGPoint(x: inScroll.x, y: scroll.isFlipped ? inScroll.y : scroll.bounds.height - inScroll.y)
                        let back = TableTuner.row(at: swiftUI, side: .left)
                        print("row \(i) (\(rows[i].name)) → found row", back.map(String.init) ?? "none", back == i ? "ok" : "WRONG")
                    }
                    print("below the last row → found:", TableTuner.row(at: CGPoint(x: 50, y: scroll.bounds.height - 2), side: .left).map(String.init) ?? "none")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        print("table takes drags itself:", !table.registeredDraggedTypes.isEmpty)
                        fflush(stdout); exit(0)
                    }
                }
            }
        }
        if let paths = ProcessInfo.processInfo.environment["KINDER_ARCHIVE_TEST"] {
            // Each archive ("a:b"): its tree, then one file and one folder extracted, then Extract All.
            for p in paths.split(separator: ":").map(String.init) {
                let u = URL(fileURLWithPath: p)
                print("==", u.lastPathComponent)
                switch Archive.list(u) {
                case .failure(let e): print("   list error:", e.localizedDescription)
                case .success(let l):
                    func show(_ nodes: [Archive.Node], _ depth: Int) {
                        for n in nodes { print("   " + String(repeating: "  ", count: depth) + n.name + (n.isDir ? "/" : ""), Format.bytes(n.size)); show(n.children ?? [], depth + 1) }
                    }
                    show(l.roots, 0)
                    print("   files", l.files, "folders", l.folders, "total", Format.bytes(l.total))
                    func find(_ nodes: [Archive.Node], _ name: String) -> Archive.Node? {
                        for n in nodes { if n.name == name { return n }; if let f = find(n.children ?? [], name) { return f } }
                        return nil
                    }
                    for name in ["readme.txt", "docs"] {
                        guard let n = find(l.roots, name) else { print("   no", name); continue }
                        do {
                            let f = try Archive.extract(n, from: u)
                            let inside = (FileManager.default.enumerator(atPath: f.path)?.allObjects as? [String])?.sorted() ?? []
                            print("   extracted \(name):", FileManager.default.fileExists(atPath: f.path), n.isDir ? inside : [])
                        } catch { print("   extract error:", error.localizedDescription) }
                    }
                    do {
                        let folder = try Archive.extractAll(u)
                        let all = (FileManager.default.enumerator(atPath: folder.path)?.allObjects as? [String])?.sorted() ?? []
                        print("   extract all →", folder.lastPathComponent, all)
                        try? FileManager.default.removeItem(at: folder)
                    } catch { print("   extract all error:", error.localizedDescription) }
                }
            }
            fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_QL_TAB"] {
            // Space on a PDF, Tab into the preview, an arrow there, Tab back, Space to close:
            // where the keyboard is after each step.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                NSApp.activate(ignoringOtherApps: true)
                store.showPreview = false
                if store.left.flat { store.toggleFlat(.left) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                func where_() -> String { NSApp.keyWindow is QLPreviewPanel ? "preview" : NSApp.keyWindow == nil ? "none" : "file list" }
                func key(_ code: UInt16, _ chars: String) -> NSEvent {
                    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                                     characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    store.left.selection = Set(store.visible(.left).filter { $0.name == "doc.pdf" }.map(\.url))
                    store.toggleQuickLook(.left)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        print("space: preview open:", QuickLook.isVisible, "| keyboard in:", where_())
                        QuickLook.shared.focusPanel()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            print("tab: keyboard in:", where_())
                            let panel = QLPreviewPanel.shared()!
                            let down = QuickLook.shared.previewPanel(panel, handle: key(125, "\u{F701}"))
                            print("↓ in preview: left to the preview:", !down, "| selection still doc.pdf:", store.left.selection.map(\.lastPathComponent))
                            _ = QuickLook.shared.previewPanel(panel, handle: key(48, "\t"))
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                print("tab again: keyboard in:", where_(), "| preview open:", QuickLook.isVisible)
                                QuickLook.shared.focusPanel()
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                                    _ = QuickLook.shared.previewPanel(panel, handle: key(49, " "))
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                        print("space in preview: preview open:", QuickLook.isVisible, "| keyboard in:", where_())
                                        fflush(stdout); exit(0)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if let key = ProcessInfo.processInfo.environment["KINDER_ALERT_KEYS"] {
            // A pop-up must get the keyboard: show an alert, press a key in it ("return", "escape",
            // or "right-return": → then Return), and report which button it chose.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                let alert = NSAlert()
                alert.messageText = "“a.txt” already exists in the other pane"
                alert.addButton(withTitle: "Replace")
                alert.addButton(withTitle: "Skip")
                alert.addButton(withTitle: "Keep Both")
                let codes: [UInt16] = key == "escape" ? [53] : key == "tab-space" ? [48, 49] : [36]
                // Timers in the common modes: they also fire while the pop-up runs (GCD blocks don't).
                func later(_ secs: Double, _ body: @escaping @MainActor () -> Void) {
                    let t = Timer(timeInterval: secs, repeats: false) { _ in MainActor.assumeIsolated { body() } }
                    RunLoop.main.add(t, forMode: .common)
                }
                for (i, code) in codes.enumerated() {
                    later(0.8 + Double(i) * 0.3) {
                        guard let w = NSApp.modalWindow else { print("no pop-up window"); return }
                        let chars = code == 36 ? "\r" : code == 53 ? "\u{1b}" : code == 48 ? "\t" : " "
                        for type in [NSEvent.EventType.keyDown, .keyUp] {
                            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: w.windowNumber, context: nil, characters: chars,
                                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                                NSApp.postEvent(e, atStart: false)
                            }
                        }
                    }
                }
                later(5) {
                    if NSApp.modalWindow != nil { print("pop-up still open: the key went elsewhere"); fflush(stdout); exit(1) }
                }
                let r = alert.runModal()
                let names: [NSApplication.ModalResponse: String] = [.alertFirstButtonReturn: "Replace", .alertSecondButtonReturn: "Skip", .alertThirdButtonReturn: "Keep Both"]
                print("key \(key): pop-up chose", names[r] ?? "\(r.rawValue)")
                fflush(stdout); exit(0)
            }
        }
        if ProcessInfo.processInfo.environment["KINDER_CLOSE_RIGHT"] != nil {
            // The right pane's ×: the left pane must keep its folder.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                if !store.split { store.toggleSplit() }
                store.left.go(URL(fileURLWithPath: "/Applications"))
                store.right.go(URL(fileURLWithPath: "/System/Library"))
                store.active = .right
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.closeRightPane()
                    print("split:", store.split, "| shown:", store.left.url.path, "| active:", store.active == .left ? "left" : "right")
                    fflush(stdout); exit(0)
                }
            }
        }
        if let out = ProcessInfo.processInfo.environment["KINDER_SIDEBAR_TEST"] {
            // Pictures of the window: sidebar with Favorites folded, then hidden (single, split, with tree).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
                let savedSidebar = store.showSidebar, savedFolded = store.collapsedSections
                var f = w.frame; f.size = NSSize(width: 1300, height: 560); w.setFrame(f, display: true)
                store.showPreview = false
                let steps: [(String, @MainActor () -> Void)] = [
                    ("folded", { store.showSidebar = true; store.collapsedSections = ["Favorites", "Sharing"]; store.showTree = false; if store.split { store.toggleSplit() } }),
                    ("hidden-single", { store.collapsedSections = savedFolded; store.showSidebar = false }),
                    ("hidden-split", { store.toggleSplit() }),
                    ("hidden-tree", { store.showTree = true }),
                ]
                var i = 0
                @MainActor func next() {
                    guard i < steps.count else {
                        store.showSidebar = savedSidebar; store.collapsedSections = savedFolded; store.showTree = false
                        if store.split { store.toggleSplit() }
                        fflush(stdout); exit(0)
                    }
                    let (name, act) = steps[i]; i += 1
                    act()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        MainActor.assumeIsolated {
                            if let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                                v.cacheDisplay(in: v.bounds, to: rep)
                                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)-\(name).png"))
                            }
                            next()
                        }
                    }
                }
                next()
            }
        }
        if let out = ProcessInfo.processInfo.environment["KINDER_CRUMB_TEST"] {
            // The breadcrumb of a deep folder at several window widths: a picture of the top strip each.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
                if !store.split { store.toggleSplit() }
                store.left.go(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("may/app/explorer/Sources/Kinder").normalized)
                var widths = [1600.0, 1200.0, 1000.0, 860.0]
                func next() {
                    guard !widths.isEmpty else { exit(0) }
                    let width = widths.removeFirst()
                    var f = w.frame; f.size.width = width; w.setFrame(f, display: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                        if let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: NSRect(x: 0, y: v.isFlipped ? 0 : v.bounds.height - 34, width: v.bounds.width, height: 34)) {
                            v.cacheDisplay(in: NSRect(x: 0, y: v.isFlipped ? 0 : v.bounds.height - 34, width: v.bounds.width, height: 34), to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "-\(Int(width)).png"))
                        }
                        next()
                    }
                }
                next()
            }
        }
        if ProcessInfo.processInfo.environment["KINDER_LAUNCH_FOCUS"] != nil {
            // What has the keyboard a second after launch (should be a pane's file list).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                let w = NSApp.windows.first { $0.isVisible && $0.contentView != nil }
                var r = w?.firstResponder as? NSView
                var chain: [String] = []
                while let v = r, chain.count < 6 { chain.append(String(describing: type(of: v))); r = v.superview }
                print("keyboard at:", chain.joined(separator: " ← "))
                print("inside a file table:", chain.contains { $0.contains("TableView") || $0.contains("OutlineView") })
                fflush(stdout); exit(0)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_REMOVE_TEST"] {
            // Removes a test folder made by KINDER_MAKE_TREE (only folders named kinder-…).
            let u = URL(fileURLWithPath: dir)
            guard u.lastPathComponent.hasPrefix("kinder-") else { print("refused: not a test folder"); exit(2) }
            do { try FileManager.default.removeItem(at: u); print("removed", dir) } catch { print("error:", error.localizedDescription) }
            fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_MAKE_TREE"] {
            // A small test tree (for places the test's shell can't write to, like Dropbox).
            let r = URL(fileURLWithPath: dir)
            let fm = FileManager.default
            for sub in ["big/inner", "mid", "small", "other1", "other2"] { try? fm.createDirectory(at: r.appendingPathComponent(sub), withIntermediateDirectories: true) }
            func file(_ p: String, _ n: Int) { try? Data((0..<n).map { _ in UInt8.random(in: 0...255) }).write(to: r.appendingPathComponent(p)) }
            file("big/a.bin", 3_000_000); file("big/delete-me.bin", 400_000); file("big/inner/b.bin", 1_000_000)
            file("mid/c.bin", 1_500_000); file("small/d.bin", 10_000); file("file.bin", 500_000)
            file("other1/e.bin", 2_000_000); file("other2/f.bin", 800_000)
            print("made tree in", dir); fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_EXPAND_SORT"] {
            // Expand the biggest folder in a size-sorted list (Disk Usage on, or KINDER_SORT_PLAIN for
            // the Size column) and print its row whenever it changes, for 3 seconds.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                let p = store.left
                if p.flat { store.toggleFlat(.left) }
                p.go(URL(fileURLWithPath: dir).normalized)
                store.setViewMode(.list, .left)
                let plain = ProcessInfo.processInfo.environment["KINDER_SORT_PLAIN"] != nil
                if p.duMode == plain { store.toggleDiskUsage(.left) }
                if plain { p.sortOrder = [KeyPathComparator(\FileItem.sortSize, order: .reverse)] }
                // KINDER_EXPAND_EARLY: expand while the sizes are still being measured, and reload
                // the list as a folder watcher would.
                let early = ProcessInfo.processInfo.environment["KINDER_EXPAND_EARLY"] != nil
                // KINDER_EXPAND_STALE: once measured, change a file inside "big" so it's measured again,
                // and expand it (with a reload, as a folder watcher does) while that runs.
                let stale = ProcessInfo.processInfo.environment["KINDER_EXPAND_STALE"] != nil
                if stale {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 7) {
                        try? Data(count: 1000).write(to: URL(fileURLWithPath: dir).appendingPathComponent("big/d1/changed.bin"))
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + (early ? 0.4 : stale ? 9.6 : 3)) {
                    if early || stale { DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { p.reload() } }
                    let rows = store.visible(.left)
                    print("before:", rows.map { "\($0.name) \(store.displaySize($0, in: .left).map(Format.bytes) ?? "–")" })
                    // KINDER_EXPAND_AFTER_DELETE=<file name>: move that file to the Trash first, as the user did.
                    if let doomed = ProcessInfo.processInfo.environment["KINDER_EXPAND_AFTER_DELETE"],
                       let item = rows.first(where: { $0.name == doomed }) {
                        store.active = .left
                        p.selection = [item.url]
                        store.trashSelection(.left)
                        print("deleted", doomed)
                    }
                    let want = ProcessInfo.processInfo.environment["KINDER_EXPAND_NAME"] ?? "big"
                    guard let big = rows.first(where: { $0.name == want }) ?? rows.first(where: \.isDir) else { print("no folder"); exit(2) }
                    let start = Date()
                    var last = -2
                    var lastSize: Int64 = -2
                    p.toggleExpanded(big)
                    // KINDER_DELETE_CHILD=<name>: a second after expanding, delete that file inside it.
                    if let child = ProcessInfo.processInfo.environment["KINDER_DELETE_CHILD"] {
                        let timer = Timer(timeInterval: 1, repeats: false) { _ in
                            MainActor.assumeIsolated {
                                guard let item = store.visible(.left).first(where: { $0.name == child }) else { print("no", child); return }
                                store.active = .left
                                p.selection = [item.url]
                                store.trashSelection(.left)
                                print(String(format: "%.2fs", Date().timeIntervalSince(start)), "deleted", child)
                            }
                        }
                        RunLoop.main.add(timer, forMode: .common)
                    }
                    // KINDER_EXPAND_SNAPS=<prefix>: window pictures right after expanding.
                    if let prefix = ProcessInfo.processInfo.environment["KINDER_EXPAND_SNAPS"] {
                        for t in [0.0, 0.05, 0.15, 0.3, 0.6] {
                            let timer = Timer(timeInterval: t, repeats: false) { _ in
                                MainActor.assumeIsolated {
                                    guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let v = w.contentView,
                                          let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return }
                                    v.cacheDisplay(in: v.bounds, to: rep)
                                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: prefix + String(format: "-%.2f.png", t)))
                                }
                            }
                            RunLoop.main.add(timer, forMode: .common)
                        }
                    }
                    let t = Timer(timeInterval: 0.02, repeats: true) { t in
                        MainActor.assumeIsolated {
                            let rows = store.visible(.left)
                            let i = rows.firstIndex { $0.url == big.url } ?? -1
                            let sizeNow = store.displaySize(big, in: .left) ?? -1
                            if i != last || sizeNow != lastSize {
                                lastSize = sizeNow
                                print(String(format: "%.2fs", Date().timeIntervalSince(start)), "\(big.name) at row \(i) of \(rows.count), size",
                                      store.displaySize(big, in: .left).map(Format.bytes) ?? "–")
                                last = i
                            }
                            if Date().timeIntervalSince(start) > 10 { t.invalidate(); fflush(stdout); exit(0) }
                        }
                    }
                    RunLoop.main.add(t, forMode: .common)
                }
            }
        }
        if let path = ProcessInfo.processInfo.environment["KINDER_TRASH_WAYS"] {
            // One file: the normal move to the Trash, then Finder's way, then a direct move into
            // ~/.Trash; stops at the first that works.
            let f = URL(fileURLWithPath: path)
            DispatchQueue.global().async {
                var r: NSURL?
                do { try FileManager.default.trashItem(at: f, resultingItemURL: &r); print("1 trashItem: ok →", r?.path ?? "?"); fflush(stdout); exit(0) }
                catch { print("1 trashItem: refused:", (error as NSError).code) }
                let done = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var ok = false
                DispatchQueue.main.async {
                    NSWorkspace.shared.recycle([f]) { m, e in
                        ok = e == nil
                        print("2 NSWorkspace.recycle:", e.map { "refused: \(($0 as NSError).code) \($0.localizedDescription)" } ?? "ok → \(m[f]?.path ?? "?")"); done.signal()
                    }
                }
                done.wait()
                if ok { fflush(stdout); exit(0) }
                let dest = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/" + f.lastPathComponent)
                do { try FileManager.default.moveItem(at: f, to: dest); print("3 move into ~/.Trash: ok →", dest.path) }
                catch { print("3 move into ~/.Trash: refused:", (error as NSError).code, error.localizedDescription) }
                fflush(stdout); exit(0)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_DBX_EXPERIMENT"] {
            // A file that Dropbox has synced: create it, wait, then try each way of moving it to the Trash.
            let wait = ProcessInfo.processInfo.environment["KINDER_DBX_WAIT"].flatMap(Double.init) ?? 60
            let folder = URL(fileURLWithPath: dir)
            let files = (1...3).map { folder.appendingPathComponent("synced-test-\($0).txt") }
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for f in files { try? Data("test".utf8).write(to: f) }
            print("created 3 files, waiting \(Int(wait)) s for Dropbox to sync them"); fflush(stdout)
            DispatchQueue.global().asyncAfter(deadline: .now() + wait) {
                var r: NSURL?
                do { try FileManager.default.trashItem(at: files[0], resultingItemURL: &r); print("1 trashItem: ok →", r?.path ?? "?") }
                catch { print("1 trashItem: refused:", (error as NSError).code) }
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async {
                    NSWorkspace.shared.recycle([files[1]]) { m, e in
                        print("2 NSWorkspace.recycle:", e.map { "refused: \(($0 as NSError).code)" } ?? "ok → \(m[files[1]]?.path ?? "?")"); done.signal()
                    }
                }
                done.wait()
                let dest = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/synced-test-3 \(Int(Date().timeIntervalSince1970)).txt")
                do { try FileManager.default.moveItem(at: files[2], to: dest); print("3 move into ~/.Trash: ok →", dest.path) }
                catch { print("3 move into ~/.Trash: refused:", (error as NSError).code, error.localizedDescription) }
                fflush(stdout); exit(0)
            }
        }
        if let paths = ProcessInfo.processInfo.environment["KINDER_TRASH_ONE"] {
            // FileOps.trash on each path ("a:b"), then the undo move back for each.
            for p in paths.split(separator: ":").map(String.init) {
                do {
                    // KINDER_TRASH_CREATE=1: make the file first (places the test's shell can't write to).
                    if ProcessInfo.processInfo.environment["KINDER_TRASH_CREATE"] != nil {
                        let u = URL(fileURLWithPath: p)
                        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
                        if p.hasSuffix("/") {
                            try FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
                            try Data("inner".utf8).write(to: u.appendingPathComponent("inner.txt"))
                        } else {
                            try Data("test".utf8).write(to: u)
                        }
                        print("created:", p)
                    }
                    let t = try FileOps.trash(URL(fileURLWithPath: p))
                    print("trashed:", p, "→", t.path)
                    try FileManager.default.moveItem(at: t, to: URL(fileURLWithPath: p))
                    print("undone:", FileManager.default.fileExists(atPath: p) ? "back" : "missing")
                } catch { print("error:", p, (error as NSError).domain, (error as NSError).code, error.localizedDescription) }
                if ProcessInfo.processInfo.environment["KINDER_TRASH_CREATE"] != nil {
                    try? FileManager.default.removeItem(at: URL(fileURLWithPath: p).deletingLastPathComponent())
                }
            }
            fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_TRASH_HANG"] {
            // Trash with a slow sync app (run with KINDER_SLOW_TRASH=3): the window must keep
            // responding, and the file must leave the list at once.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    let p = store.left
                    guard let target = store.visible(.left).first(where: { $0.name == "doomed.txt" })?.url else { print("no doomed.txt"); exit(2) }
                    var last = Date(), worst = 0.0
                    let probe = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
                        worst = max(worst, Date().timeIntervalSince(last)); last = Date()
                    }
                    let t0 = Date()
                    p.selection = [target]
                    store.trashSelection(.left)
                    print(String(format: "trashSelection returned after %.2f s; still listed: %@", Date().timeIntervalSince(t0),
                                 store.visible(.left).contains { $0.url == target } ? "yes" : "no"))
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                        probe.invalidate()
                        print(String(format: "longest main-thread gap while trashing: %.2f s", worst))
                        print("on disk:", FileManager.default.fileExists(atPath: target.path) ? "still there" : "gone",
                              "| listed:", store.visible(.left).map(\.name).sorted(), "| notice:", store.notice ?? "-")
                        fflush(stdout); exit(0)
                    }
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_FLAT_QUIET"] {
            // Flat list: actions must never empty the list. Prints the item count over time after each.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                let root = URL(fileURLWithPath: dir).normalized
                store.left.go(root)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    if !store.left.flat { store.toggleFlat(.left) }
                    let p = store.left
                    var minSeen = Int.max
                    let probe = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
                        MainActor.assumeIsolated { if p.loaded && !p.flatListing { minSeen = min(minSeen, p.items.count) } }
                    }
                    @MainActor func step(_ name: String, _ action: @escaping @MainActor () -> Void, then: @escaping @MainActor () -> Void) {
                        minSeen = Int.max
                        let before = p.items.count
                        action()
                        let right = p.items.count
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                            print(name, "| before", before, "right after", right, "lowest while updating", minSeen, "after 2.5 s", p.items.count, "| loading flag:", p.loading)
                            then()
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        let target = store.visible(.left).first { $0.name == "f2.txt" }!.url
                        step("trash f2.txt", { p.selection = [target]; store.trashSelection(.left) }) {
                            let r = store.visible(.left).first { $0.name == "f3.txt" }!.url
                            step("rename f3 → f3-renamed", { store.rename(r, to: "f3-renamed.txt") }) {
                                step("copy a file into sub", {
                                    try? FileManager.default.copyItem(at: root.appendingPathComponent("f1.txt"), to: root.appendingPathComponent("sub/f1-copy.txt"))
                                }) {
                                    step("⌘R", { store.reloadAll(rescanDU: true) }) {
                                        probe.invalidate()
                                        print("final:", store.visible(.left).map { ($0.subfolder.isEmpty ? "" : $0.subfolder + "/") + $0.name }.sorted())
                                        fflush(stdout); exit(0)
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_FLAT_PERF"] {
            let t = Date()
            let r = FlatListing.scan(URL(fileURLWithPath: dir), root: URL(fileURLWithPath: dir), showHidden: false, cancelled: { false })
            print("flat scan:", r.files.count, "files,", r.dirs.count, "folders, truncated:", r.truncated, String(format: "%.1fs", Date().timeIntervalSince(t)))
            exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_FLAT_TEST"] {
            // Files in Subfolders on <dir>/tree: listing, live updates, keep-subfolders copy to <dir>/dest.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                let root = URL(fileURLWithPath: dir).appendingPathComponent("tree"), dest = URL(fileURLWithPath: dir).appendingPathComponent("dest")
                if !store.split { store.toggleSplit() }
                store.left.go(root.normalized)
                store.right.go(dest.normalized)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    store.toggleFlat(.left)
                    @MainActor func list(_ t: String) {
                        let rows = store.visible(.left).map { ($0.subfolder.isEmpty ? "" : $0.subfolder + "/") + $0.name }
                        print(t, rows.sorted())
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        list("listed:")
                        let fm = FileManager.default
                        try? "n".write(to: root.appendingPathComponent("sub1/new.txt"), atomically: true, encoding: .utf8)
                        try? fm.moveItem(at: URL(fileURLWithPath: dir).appendingPathComponent("outside"), to: root.appendingPathComponent("moved-in"))
                        try? fm.removeItem(at: root.appendingPathComponent("sub1/deep"))
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                            list("after changes:")
                            let picks = store.visible(.left).filter { $0.name == "b.txt" || $0.name == "m1.txt" || $0.name == "a.txt" }
                            var subs: [URL: String] = [:]
                            for i in picks where !i.subfolder.isEmpty { subs[i.url.normalized] = i.subfolder }
                            store.transfer(picks.map(\.url), to: dest, move: false, subfolders: subs)
                            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                                let e = fm.enumerator(atPath: dest.path)?.allObjects as? [String] ?? []
                                print("dest:", e.sorted(), "| undo:", store.undoLabel ?? "-")
                                if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let w = NSApp.windows.first(where: { $0.isVisible }),
                                   let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                                    v.cacheDisplay(in: v.bounds, to: rep)
                                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                                }
                                fflush(stdout); exit(0)
                            }
                        }
                    }
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_RENAME_UI"] {
            // Opens Batch Rename on every file of the folder with a preset, and saves the sheet to KINDER_SNAPSHOT.
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    store.left.selection = Set(store.visible(.left).map(\.url))
                    UserDefaults.standard.set(nil, forKey: RenameRules.saved)
                    if let d = try? JSONEncoder().encode(RenameRules.presets[2].rules) { UserDefaults.standard.set(d, forKey: RenameRules.saved) }
                    NSApp.appearance = NSAppearance(named: .aqua) // snapshots of sheets come out on white
                    store.beginBatchRename(.left)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"],
                           let sheet = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }), let v = sheet.contentView,
                           let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                            v.cacheDisplay(in: v.bounds, to: rep)
                            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                        }
                        exit(0)
                    }
                }
            }
        }
        if let paths = ProcessInfo.processInfo.environment["KINDER_ITEM_TEST"] {
            // How items are classified: "path:path:…" → isDir / isSymlink / isPackage / size.
            for p in paths.split(separator: ":") {
                if let i = FileItem(url: URL(fileURLWithPath: String(p))) {
                    print(i.name, "dir:", i.isDir, "symlink:", i.isSymlink, "package:", i.isPackage, "size:", i.size)
                    if i.isDir {
                        do { print("   lists:", try FileItem.listFolder(i.url).map { $0.url.path.replacingOccurrences(of: i.url.path, with: "…") }) }
                        catch { print("   list error:", error.localizedDescription) }
                        let flat = FlatListing.scan(i.url, root: i.url, showHidden: false, cancelled: { false })
                        print("   flat:", flat.files.map { "\($0.subfolder.isEmpty ? "" : $0.subfolder + "/")\($0.name)" }.sorted())
                    }
                } else { print(p, "unreadable") }
            }
            fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_DU_MEM"] {
            // Memory while walking a tree: Disk Usage, Files in Subfolders and Remove Empty Folders,
            // each with the peak footprint during the walk and the footprint after it.
            func mb() -> Int {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
                _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
                return Int(info.phys_footprint >> 20)
            }
            let root = URL(fileURLWithPath: dir)
            DispatchQueue.global().async {
                Thread.sleep(forTimeInterval: 2)
                var peak = 0
                let sampler = DispatchSource.makeTimerSource(queue: .global())
                sampler.schedule(deadline: .now(), repeating: .milliseconds(20))
                sampler.setEventHandler { peak = max(peak, mb()) }
                sampler.resume()
                func run(_ name: String, _ work: () -> String) {
                    let before = mb(); peak = before
                    let t0 = Date()
                    let what = work()
                    Thread.sleep(forTimeInterval: 0.1)
                    print(String(format: "%@: %@ in %.1f s | before %d MB, peak %d MB, after %d MB", name, what, Date().timeIntervalSince(t0), before, peak, mb()))
                }
                run("disk usage") {
                    let s = DiskUsageWalker(root: root, isCancelled: { false }).size(of: root)
                    return Format.bytes(s.disk)
                }
                run("files in subfolders") { "\(FlatListing.scan(root, root: root, showHidden: true, cancelled: { false }).files.count) files" }
                run("empty folders") { "\(EmptyFolders.find(in: root).count) found" }
                sampler.cancel()
                fflush(stdout); exit(0)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_UI_MEM"] {
            // Memory in real use: a photo folder as thumbnails with the Preview panel, stepping
            // through 40 photos (as with ↓), footprint printed along the way.
            func mb() -> Int {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
                _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
                return Int(info.phys_footprint >> 20)
            }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard let store = Store.current else { exit(2) }
                if let t = ProcessInfo.processInfo.environment["MEM_THEME"].flatMap(Theme.init(rawValue:)) { store.theme = t }
                if let w = NSApp.windows.first(where: { $0.isVisible }) { print("window:", Int(w.frame.width), "×", Int(w.frame.height), "theme:", store.theme.rawValue) }
                try? await Task.sleep(for: .seconds(1))
                print("start:", mb(), "MB")
                store.showPreview = true
                if store.left.flat { store.toggleFlat(.left) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                store.setViewMode(.thumbnails, .left)
                try? await Task.sleep(for: .seconds(4))
                print("thumbnails shown:", mb(), "MB")
                store.active = .left
                let rows = store.visible(.left)
                for (i, r) in rows.prefix(40).enumerated() {
                    store.left.selection = [r.url]
                    try? await Task.sleep(for: .milliseconds(400))
                    if i % 10 == 9 { print("after \(i + 1) photos previewed:", mb(), "MB") }
                }
                try? await Task.sleep(for: .seconds(2))
                print("idle:", mb(), "MB")
                AppDelegate.releaseFreeMemory()
                print("after releasing free memory:", mb(), "MB")
                fflush(stdout)
                if let hold = ProcessInfo.processInfo.environment["MEM_HOLD"].flatMap(Double.init) { try? await Task.sleep(for: .seconds(hold)) }
                exit(0)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_MEM_TEST"] {
            // Memory: file icons, thumbnails at 1024 px and 40 full-size previews of the photos in
            // the folder, with the footprint after each step.
            func mb() -> String {
                var info = task_vm_info_data_t()
                var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
                _ = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) } }
                return "\(info.phys_footprint >> 20) MB"
            }
            let urls = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                print("start:", mb())
                for u in urls { _ = IconCache.icon(u, isDir: false) }
                print("after \(urls.count) file icons:", mb())
                for u in urls { if let item = FileItem(url: u) { _ = await Thumbnails.image(for: item, px: 1024) } }
                print("after \(urls.count) thumbnails at 1024 px:", mb())
                for u in urls.prefix(40) { _ = await Task.detached { PreviewLoader.image(u, px: 0) }.value }
                print("after 40 full-size previews:", mb())
                AppDelegate.releaseFreeMemory()
                print("after releasing free memory:", mb())
                fflush(stdout); exit(0)
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_VIDEO_TEST"] {
            // Frames and details of each video in the folder, then the Preview panel on the first MKV.
            let d = URL(fileURLWithPath: dir)
            print("ffmpeg:", VideoFrames.status)
            let files = ((try? FileManager.default.contentsOfDirectory(at: d, includingPropertiesForKeys: nil)) ?? []).sorted { $0.path < $1.path }
            for f in files {
                let t0 = Date()
                let info = VideoFrames.info(f)
                let cg = VideoFrames.frame(f, px: 256)
                print(f.lastPathComponent, "|", info?.summary ?? "no info", "|", cg.map { "\($0.width)×\($0.height)" } ?? "no frame",
                      String(format: "| %.2fs", Date().timeIntervalSince(t0)))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let store = Store.current, let mkv = files.first(where: { $0.lastPathComponent == (ProcessInfo.processInfo.environment["VIDEO_PICK"] ?? "") }) ?? files.first(where: { $0.pathExtension == "mkv" }) else { exit(2) }
                store.showPreview = true
                if store.left.flat { store.toggleFlat(.left) }
                store.left.go(d.normalized)
                store.setViewMode(.thumbnails, .left)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    store.left.selection = Set(store.visible(.left).filter { $0.name == mkv.lastPathComponent }.map(\.url))
                }
                let snapDelay = ProcessInfo.processInfo.environment["SNAP_DELAY"].flatMap(Double.init) ?? 4
                DispatchQueue.main.asyncAfter(deadline: .now() + snapDelay) {
                    // Web content isn't in cacheDisplay's picture: snapshot a web view on its own.
                    func webViews(_ v: NSView) -> [WKWebView] { (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap(webViews) }
                    if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let root = NSApp.windows.first?.contentView,
                       let web = webViews(root).first(where: { $0.window != nil && !$0.isHidden && $0.frame.width > 50 }) {
                        web.evaluateJavaScript("document.title + ' | svg elements: ' + document.querySelectorAll('svg *').length + ' | page height: ' + document.body.scrollHeight") { r, _ in
                            print("web page:", r ?? "-"); fflush(stdout)
                        }
                        web.takeSnapshot(with: nil) { img, _ in
                            if let tiff = img?.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff) {
                                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + ".web.png"))
                            }
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + snapDelay + 1) {
                    if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let v = NSApp.mainWindow?.contentView ?? NSApp.windows.first?.contentView,
                       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    }
                    fflush(stdout); exit(0)
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_EMPTY_TEST"] {
            let root = URL(fileURLWithPath: dir)
            for u in EmptyFolders.find(in: root) { print("empty:", u.path.dropFirst(root.path.count + 1)) }
            fflush(stdout); exit(0)
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_CMD_TEST"] {
            // Saved commands on a scratch folder: scripts printed, then two run quietly; files listed after.
            let d = URL(fileURLWithPath: dir)
            let picks = ["it's a.png", "b c.png"].map { d.appendingPathComponent($0) }
            for c in SavedCommand.examples { print("== \(c.name) perItem=\(c.perItem)\n" + c.script(dir: d, items: picks)) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                guard let store = Store.current else { exit(2) }
                store.left.go(d.normalized)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    store.active = .left
                    store.left.selection = Set(store.visible(.left).map(\.url))
                    print("selected:", store.commandItems(.left).map(\.path), "pane:", store.left.url.path)
                    store.runCommand(SavedCommand.examples[2], side: .left) // sips per file
                    store.runCommand(SavedCommand.examples[1], side: .left) // zip
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        print("running:", store.commands.running, "notice:", store.notice ?? "-")
                        print("after:", ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted())
                        NSApp.appearance = NSAppearance(named: .aqua)
                        store.commands.showEditor = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"],
                               let sheet = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }), let v = sheet.contentView,
                               let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                                v.cacheDisplay(in: v.bounds, to: rep)
                                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                            }
                            fflush(stdout); exit(0)
                        }
                    }
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_RENAME_TEST"] {
            // Batch Rename on a scratch folder: previews for several rules, then a shift 1→2, 2→3, 3→4 applied and undone.
            let d = URL(fileURLWithPath: dir)
            func items(_ names: [String]) -> [RenameItem] {
                names.map { RenameItem(url: d.appendingPathComponent($0), isDir: false, modified: Date(timeIntervalSince1970: 1_717_236_000)) }
            }
            func show(_ title: String, _ names: [String], _ r: RenameRules) {
                let p = BatchRename.plan(items(names), r)
                print("== \(title)\(p.regexError.map { " [\($0)]" } ?? "")")
                for row in p.rows { print("   \(row.url.lastPathComponent) → \(row.newName)\(row.problem.map { "   !! \($0)" } ?? "")") }
            }
            show("regex IMG_(\\d+) → Photo $1", ["IMG_0001.JPG", "IMG_0002.JPG", "notes.txt"],
                 RenameRules(find: "IMG_(\\d+)", replace: "Photo $1", regex: true, lowercaseExtension: true))
            show("numbering {name} {n}, auto width", (1...11).map { "f\($0).txt" }, RenameRules(template: "{name} {n}"))
            show("date + number from 7", ["a.txt", "b.txt"], RenameRules(template: "{date} {n:3}", start: 7))
            show("clash with existing other.txt", ["x.txt"], RenameRules(template: "other"))
            show("two get the same name", ["x.txt", "y.txt"], RenameRules(template: "same"))
            show("brackets preset", ["Report (final) [v2].pdf"], RenameRules.presets[5].rules)
            show("bad regex", ["x.txt"], RenameRules(find: "(", regex: true))
            let shift = BatchRename.plan(items(["1.txt", "2.txt", "3.txt"]), RenameRules(template: "{n}", start: 2, order: .name))
            print("== shift preview problems:", shift.problemCount)
            do {
                let moves = try BatchRename.apply(shift.rows)
                let after = (try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() ?? []
                print("after apply:", after, "| contents:", ["2.txt", "3.txt", "4.txt"].map { (try? String(contentsOf: d.appendingPathComponent($0), encoding: .utf8)) ?? "?" })
                try BatchRename.undo(moves)
                print("after undo:", ((try? FileManager.default.contentsOfDirectory(atPath: dir))?.sorted() ?? []),
                      "| contents:", ["1.txt", "2.txt", "3.txt"].map { (try? String(contentsOf: d.appendingPathComponent($0), encoding: .utf8)) ?? "?" })
            } catch { print("apply failed:", error) }
            exit(0)
        }
        if ProcessInfo.processInfo.environment["KINDER_KEYCHAIN_TEST"] != nil {
            // Needs KINDER_KEYCHAIN_SERVICE and KINDER_KEYCHAIN_LEGACY set to test-only item names,
            // and a legacy item "old-host" made with `security add-generic-password -A`.
            let a = Keychain.password(account: "old-host")
            Keychain.setPassword("s3cret", account: "new-host")
            Keychain.clearCache()
            let b = Keychain.password(account: "old-host"), c = Keychain.password(account: "new-host")
            Keychain.setPassword("", account: "old-host")
            Keychain.clearCache()
            let d = Keychain.password(account: "old-host")
            print("migrated:", a ?? "nil", "| after reload:", b ?? "nil", c ?? "nil", "| removed stays removed:", d == nil)
            exit(0)
        }
        if ProcessInfo.processInfo.environment["KINDER_TRASH_TEST"] != nil {
            // Opens the Trash and counts its items per drive (names aren't printed).
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let store = Store.current else { exit(2) }
                store.navigate(.left, to: Store.trashURL)
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    let p = store.left
                    let byDrive = Dictionary(grouping: p.items) { $0.url.path.hasPrefix("/Volumes/") ? $0.url.pathComponents[2] : "home" }
                    print("Trash pane:", p.items.count, "items", byDrive.mapValues(\.count), "error:", p.error ?? "-",
                          "in trash:", store.isInTrash(p.url))
                    fflush(stdout); exit(0)
                }
            }
        }
        if let dir = ProcessInfo.processInfo.environment["KINDER_LAN_TEST"] {
            // Serves `dir` as "Test" with key "testkey" (writable) without touching the saved settings.
            let s = LanServer(config: .init(shares: [("Test", URL(fileURLWithPath: dir).normalized)], writable: true, key: "testkey"))
            s.onActivity = { print("activity:", $0); fflush(stdout) }
            s.start(port: 8799) { port, err in print("LAN port:", port.map(String.init) ?? "-", err ?? ""); fflush(stdout) }
            LanTest.keep = s
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// Folders and files sent by other apps (default file browser, `open -a Kinder …`).
    func application(_ application: NSApplication, open urls: [URL]) {
        if let store = Store.current { store.reveal(urls) } else { Store.pendingOpen += urls }
    }
}

/// Developer check: KINDER_RESIZE_TEST=1 resizes the window 120 times and prints the time per step.
enum ResizeTest {
    @MainActor static func run() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            let start = w.frame
            var times: [Double] = []
            for i in 0..<(Int(ProcessInfo.processInfo.environment["KINDER_RESIZE_TEST"] ?? "") ?? 120) {
                var f = start
                f.size.width = start.width - 300 + CGFloat(i % 60) * 10
                let t = Date()
                w.setFrame(f, display: true)
                w.contentView?.layoutSubtreeIfNeeded()
                w.displayIfNeeded()
                CATransaction.flush()
                times.append(Date().timeIntervalSince(t) * 1000)
            }
            w.setFrame(start, display: true)
            w.contentView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            for t in tables(w.contentView!) {
                guard let clip = t.enclosingScrollView?.contentView else { continue }
                let cols = t.tableColumns.filter { !$0.isHidden }
                let used = cols.reduce(0) { $0 + $1.width } + t.intercellSpacing.width * CGFloat(cols.count)
                print(String(format: "table x=%.0f: columns %.0f / pane %.0f, scrolled sideways %.0f, name %.0f",
                             t.convert(NSPoint.zero, to: nil).x, used, clip.bounds.width, clip.bounds.origin.x, cols.first?.width ?? 0))
            }
            func webs(_ v: NSView) -> [WKWebView] { (v as? WKWebView).map { [$0] } ?? v.subviews.flatMap(webs) }
            RunLoop.main.run(until: Date().addingTimeInterval(4))
            for wv in webs(w.contentView!) {
                print("web page: url=\(wv.url?.absoluteString ?? "-") title=\(wv.title ?? "-") loading=\(wv.isLoading)")
            }
                        let sorted = times.sorted()
            print(String(format: "resize ms: median %.1f  p90 %.1f  max %.1f  total %.0f",
                         sorted[sorted.count / 2], sorted[sorted.count * 9 / 10], sorted.last!, times.reduce(0, +)))
            fflush(stdout)
            exit(0)
        }
    }
}

/// Developer check: KINDER_KEY_TEST=/folder (containing "sub/" and "victim.txt"): presses → and ← on
/// "sub" and ⌫ on "victim.txt", and reports what happened.
enum KeyTest {
    @MainActor static func run(deleting folder: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            store.active = .left
            store.focusRequest += 1
            @MainActor func press(_ code: UInt16, then: @escaping @MainActor () -> Void) {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: w.windowNumber, context: nil, characters: " ",
                                         charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!
                NSApp.postEvent(e, atStart: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { MainActor.assumeIsolated(then) }
            }
            @MainActor func select(_ name: String) {
                if let row = store.visible(.left).first(where: { $0.name == name }) { store.left.selection = [row.url] }
            }
            select("sub")
            press(124) {
                let sub = store.visible(.left).first { $0.name == "sub" }!.url
                print("→ expanded sub:", store.left.isExpanded(sub), "rows:", store.visible(.left).map(\.name))
                press(123) {
                    print("← collapsed sub:", !store.left.isExpanded(sub))
                    select("victim.txt")
                    press(51) {
                        print("⌫ trashed victim.txt:", !FileManager.default.fileExists(atPath: folder + "/victim.txt"),
                              "banner:", store.banner ?? "-")
                        fflush(stdout)
                        exit(0)
                    }
                }
            }
        }
    }
}

/// Developer check: KINDER_DU_TEST=1 with the left pane on a folder containing "sub/a/b/" in Disk Usage
/// mode: writes 3 MB deep inside and reports whether "sub" updates by itself, without flicker.
enum DUTest {
    @MainActor static func run() {
        // KINDER_DU_TEST=<folder>: show that folder in Disk Usage mode first.
        if let dir = ProcessInfo.processInfo.environment["KINDER_DU_TEST"], dir.hasPrefix("/") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                guard let store = Store.current else { exit(2) }
                if store.left.flat { store.toggleFlat(.left) }
                store.left.go(URL(fileURLWithPath: dir).normalized)
                if !store.left.duMode { store.toggleDiskUsage(.left) }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            guard let store = Store.current else { exit(2) }
            let p = store.left
            print("app active:", NSApp.isActive)
            guard let sub = p.items.first(where: { $0.name == "sub" }) else { print("no sub"); exit(2) }
            let before = p.duSizes[sub.url]?.apparent
            print("sub before:", before.map(String.init) ?? "nil")
            let file = sub.url.appendingPathComponent("a/b/big.bin")
            FileManager.default.createFile(atPath: file.path, contents: Data(count: 3_000_000))
            var lostSize = false
            var changedAfter: Double?
            let start = Date()
            Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { t in
                MainActor.assumeIsolated {
                    let now = p.duSizes[sub.url]?.apparent
                    if now == nil { lostSize = true }
                    if changedAfter == nil, let now, now != before { changedAfter = Date().timeIntervalSince(start) }
                    if Date().timeIntervalSince(start) > 12 {
                        t.invalidate()
                        print("sub after:", now.map(String.init) ?? "nil",
                              "updated after:", changedAfter.map { String(format: "%.1fs", $0) } ?? "never",
                              "size ever missing:", lostSize)
                        fflush(stdout)
                        exit(0)
                    }
                }
            }
        }
    }
}

/// Developer check: KINDER_GRID_TEST=1 with the left pane in thumbnail view and the folder tree shown:
/// presses →, →, ↓ and reports the selection, the grid's columns and the tree's state.
enum GridTest {
    @MainActor static func run() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            let p = store.left
            store.active = .left
            let rows = store.visible(.left)
            p.selection = rows.first.map { [$0.url] } ?? []
            @MainActor func press(_ codes: [UInt16], then: @escaping @MainActor () -> Void) {
                guard let code = codes.first else { then(); return }
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: w.windowNumber, context: nil, characters: " ",
                                         charactersIgnoringModifiers: " ", isARepeat: false, keyCode: code)!
                NSApp.postEvent(e, atStart: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { press(Array(codes.dropFirst()), then: then) } }
            }
            press([124, 124, 125]) {
                let idx = rows.firstIndex { p.selection.contains($0.url) } ?? -1
                print("view:", p.viewMode.rawValue, "columns:", p.gridColumns, "selected index:", idx,
                      "expected:", min(rows.count - 1, 2 + p.gridColumns))
                print("tree highlighted current folder:", store.tree.highlighted == p.url.normalized,
                      "expanded levels:", store.tree.expanded.count)
                fflush(stdout)
                exit(0)
            }
        }
    }
}

/// Developer check: KINDER_PREVIEW_TEST=/folder: reports how each file would be previewed, times the
/// photo decode, then shows the preview panel for a photo and steps to the next one.
enum PreviewTest {
    @MainActor static func run(_ dir: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard let store = Store.current else { exit(2) }
            let urls = ((try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            for u in urls {
                let k = PreviewLoader.kind(u)
                var extra = ""
                switch k {
                case .text, .markdown:
                    let t = PreviewLoader.text(u)
                    extra = "chars=\(t.text.count) truncated=\(t.truncated)"
                    if k == .markdown {
                        let a = PreviewLoader.markdown(t.text)
                        let first = a.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
                        extra += " firstLine=\"\(a.string.split(separator: "\n").first ?? "")\" font=\(Int(first?.pointSize ?? 0))pt lines=\(a.string.split(separator: "\n").count)"
                    }
                case .image:
                    let t = Date()
                    let img = PreviewLoader.image(u, px: 1600)
                    extra = String(format: "decoded %dx%d in %.0f ms; ", Int(img?.size.width ?? 0), Int(img?.size.height ?? 0), Date().timeIntervalSince(t) * 1000) + PreviewLoader.imageInfo(u)
                default: break
                }
                print(u.lastPathComponent, "→", k, extra)
            }
            store.showPreview = true
            store.active = .left
            let rows = store.visible(.left)
            if let firstImage = rows.first(where: { PreviewLoader.kind($0.url) == .image }) {
                store.left.selection = [firstImage.url]
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    MainActor.assumeIsolated { store.moveSelection(.left, by: 1) }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        print("preview shown, stepped to:", store.left.selection.first?.lastPathComponent ?? "-", "— still running")
                        fflush(stdout)
                        exit(0)
                    }
                }
            } else { exit(0) }
        }
    }
}

/// Developer check: KINDER_CLICK_TEST=1 clicks items in the left pane with real mouse events and
/// reports how long until each shows as selected.
enum ClickTest {
    @MainActor static func run() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            let p = store.left
            let rows = store.visible(.left)
            // Click targets in window coordinates.
            var points: [(CGPoint, URL)] = []
            func tables(_ v: NSView) -> [NSTableView] { (v as? NSTableView).map { [$0] } ?? v.subviews.flatMap(tables) }
            if p.viewMode == .list, let t = tables(w.contentView!).min(by: { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }) {
                for r in [2, 5, 3, 8, 6, 9, 4, 7] where r < t.numberOfRows && r < rows.count {
                    let rect = t.rect(ofRow: r)
                    points.append((t.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil), rows[r].url))
                }
            } else {
                // Grid: first row of cells, estimated from the layout constants.
                let originX: CGFloat = 171 + 8, top = w.contentView!.bounds.height - 33 - 8
                let cell = CGFloat(store.thumbSize) + 16
                for c in [1, 0, 2, 1, 0, 2] where c < rows.count {
                    points.append((CGPoint(x: originX + CGFloat(c) * (cell + 8) + cell / 2, y: top - cell / 2), rows[c].url))
                }
            }
            var results: [Double] = []
            @MainActor func click(_ i: Int) {
                if i == points.count, ProcessInfo.processInfo.environment["KINDER_DOUBLE"] != nil {
                    // Double-click the first row (a folder) the way the mouse does: two presses, clickCount 1 then 2.
                    let (pt, _) = points[0]
                    let before = p.url
                    for n in [1, 2] {
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            NSApp.postEvent(NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                                windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: 1)!, atStart: false)
                        }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        print("double-click opened folder:", p.url != before, "now in:", p.url.lastPathComponent)
                        fflush(stdout); exit(0)
                    }
                    return
                }
                guard i < points.count else {
                    if ProcessInfo.processInfo.environment["KINDER_DOUBLE"] != nil { click(points.count); return }
                    let s = results.sorted()
                    print(p.viewMode.rawValue, "click → selected ms:", results.map { String(format: "%.0f", $0) }.joined(separator: " "),
                          "median:", s.isEmpty ? "-" : String(format: "%.0f", s[s.count / 2]))
                    fflush(stdout); exit(0)
                }
                var (pt, url) = points[i]
                // The row's file right now (Disk Usage can re-sort the list).
                if p.viewMode == .list, let t = tables(w.contentView!).min(by: { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }) {
                    let r = t.row(at: t.convert(pt, from: nil))
                    let now = store.visible(.left)
                    if now.indices.contains(r) { url = now[r].url }
                }
                let start = Date()
                // Press, and release only 300 ms later (like a real click held a moment).
                let hold = ProcessInfo.processInfo.environment["KINDER_CLICK_HOLD"] != nil
                for type in hold ? [NSEvent.EventType.leftMouseDown] : [.leftMouseDown, .leftMouseUp] {
                    NSApp.postEvent(NSEvent.mouseEvent(with: type, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                        windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
                }
                if hold {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                        NSApp.postEvent(NSEvent.mouseEvent(with: .leftMouseUp, location: pt, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!, atStart: false)
                    }
                }
                var polls = 0
                @MainActor func poll() {
                    polls += 1
                    if Date().timeIntervalSince(start) > 0.28 && Date().timeIntervalSince(start) < 0.3 { print("polls during the held press:", polls) }
                    // List: the row's highlight (what you see) rather than the app's selection.
                    var highlighted = p.selection == [url]
                    if p.viewMode == .list, let t = tables(w.contentView!).min(by: { $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x }) {
                        highlighted = t.selectedRowIndexes == [t.row(at: t.convert(pt, from: nil))]
                    }
                    if highlighted {
                        // Include the redraw that shows it.
                        w.displayIfNeeded()
                        results.append(Date().timeIntervalSince(start) * 1000)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { MainActor.assumeIsolated { click(i + 1) } }
                    } else if Date().timeIntervalSince(start) > 2 {
                        let t = tables(w.contentView!).first
                        print("missed: point", pt, "table rows selected:", Array(t?.selectedRowIndexes ?? []),
                              "store selection:", p.selection.map(\.lastPathComponent), "wanted:", url.lastPathComponent,
                              "hit view:", w.contentView?.hitTest(pt).map { String(describing: type(of: $0)) } ?? "nil")
                        results.append(9999)
                        click(i + 1)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.002) { MainActor.assumeIsolated { poll() } }
                    }
                }
                poll()
            }
            click(0)
        }
    }
}

/// Developer check: KINDER_TREE_TEST=/folder/victim: with the left pane inside "victim", focuses the
/// tree on it, presses ⌦, then ⌘Z, then tries ⌦ on the home folder.
enum TreeTest {
    @MainActor static func run(_ path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            let victim = URL(fileURLWithPath: path).normalized
            @MainActor func press(_ code: UInt16, _ mods: NSEvent.ModifierFlags = [], then: @escaping @MainActor () -> Void) {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: w.windowNumber,
                                         context: nil, characters: mods.contains(.command) ? "z" : " ", charactersIgnoringModifiers: mods.contains(.command) ? "z" : " ",
                                         isARepeat: false, keyCode: code)!
                NSApp.postEvent(e, atStart: false)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { MainActor.assumeIsolated(then) }
            }
            print("pane before:", store.left.url.path.replacingOccurrences(of: victim.parentFolder.path, with: "…"))
            store.tree.highlighted = victim
            store.treeFocused = true
            press(117) {
                print("⌦ in tree: folder gone:", !FileManager.default.fileExists(atPath: victim.path),
                      "pane moved to:", store.left.url.path.replacingOccurrences(of: victim.parentFolder.path, with: "…"),
                      "banner:", store.banner ?? "-")
                store.treeFocused = false
                press(6, .command) {
                    print("⌘Z: folder back:", FileManager.default.fileExists(atPath: victim.path))
                    let home = FileManager.default.homeDirectoryForCurrentUser.normalized
                    store.tree.highlighted = home
                    store.treeFocused = true
                    press(117) {
                        print("⌦ on home folder: still there:", FileManager.default.fileExists(atPath: home.path), "notice:", store.notice ?? "-")
                        fflush(stdout); exit(0)
                    }
                }
            }
        }
    }
}

/// Developer check: KINDER_SYNC_TEST="/local/dir|sftp://user@host:port/dir|direction|delete" plans a
/// sync between the two folders, prints the plan, runs it, then prints the plan again (should be empty).
enum SyncTest {
    static func run(_ spec: String) {
        let parts = spec.split(separator: "|").map(String.init)
        let left = URL(fileURLWithPath: parts[0]), right = URL(string: parts[1])!
        let dir = SyncDirection(rawValue: parts.count > 2 ? parts[2] : "leftToRight") ?? .leftToRight
        let del = parts.count > 3 && parts[3] == "delete"
        Task.detached {
            do {
                let plan = try SyncItem.plan(left: left, right: right, direction: dir, deleteExtras: del, includeHidden: false, isCancelled: { false })
                for i in plan { print("plan:", i.label, i.rel, i.isDir ? "(dir)" : "", i.size) }
                for i in plan where i.op != .conflict { try i.run(left: left, right: right) }
                let again = try SyncItem.plan(left: left, right: right, direction: dir, deleteExtras: del, includeHidden: false, isCancelled: { false })
                print("after: \(again.count) left to do", again.map { "\($0.label) \($0.rel)" })
            } catch { print("error:", error.localizedDescription) }
            fflush(stdout); exit(0)
        }
    }
}

/// Developer check: KINDER_TABS_TEST=1 opens tabs, switches with ⌃Tab, closes with ⌘W, and prints the state.
enum TabsTest {
    @MainActor static func run() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current, let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { exit(2) }
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
            @MainActor func state(_ label: String) {
                print(label, store.tabs(.left).map { $0.tabTitle }, "selected:", store.selectedTab(.left), "pane:", store.left.tabTitle)
            }
            @MainActor func key(_ code: UInt16, _ mods: NSEvent.ModifierFlags, _ ch: String) {
                let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: w.windowNumber,
                                         context: nil, characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
                NSApp.postEvent(e, atStart: false)
            }
            let home = FileManager.default.homeDirectoryForCurrentUser
            state("start:")
            store.newTab(.left, url: URL(fileURLWithPath: "/usr"))
            store.newTab(.left, url: URL(fileURLWithPath: "/System"))
            state("after 2 new tabs:")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let v = w.contentView,
                   let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                    v.cacheDisplay(in: v.bounds, to: rep)
                    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                }
                print("WINDOW", w.windowNumber); fflush(stdout)
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    key(48, .control, "\t")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                        state("after ⌃Tab:")
                        key(13, .command, "w")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                            state("after ⌘W:")
                            print("saved:", UserDefaults.standard.stringArray(forKey: "tabs-left") ?? [], UserDefaults.standard.integer(forKey: "tabIndex-left"))
                            store.moveTab(.left, from: 1, to: 0)
                            state("after move 1→0:")
                            store.closeOtherTabs(.left, keep: store.selectedTab(.left))
                            store.navigate(.left, to: home)
                            state("after close others:")
                            print("window still open:", w.isVisible)
                            fflush(stdout); exit(0)
                        }
                    }
                }
            }
        }
    }
}

/// Developer check: KINDER_TREEWATCH_TEST=/tmp/dir changes folders on disk and prints what the tree shows.
enum TreeWatchTest {
    @MainActor static func run(_ path: String) {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path).normalized
        try? fm.removeItem(at: root)
        for d in ["a/x", "b", "c"] { try? fm.createDirectory(at: root.appendingPathComponent(d), withIntermediateDirectories: true) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current else { exit(2) }
            let tree = store.tree
            let a = root.appendingPathComponent("a").normalized
            tree.reveal(a.appendingPathComponent("x"), roots: FolderTreeView.roots(store))
            @MainActor func show(_ label: String) {
                let top = (tree.children[a.parentFolder] ?? []).map(\.name)
                let inA = tree.children[a].map { $0.map(\.name).description } ?? "nil"
                print(label, "root:", top, "a:", inA, "a expanded:", tree.isExpanded(a))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                show("start:")
                try? fm.removeItem(at: root.appendingPathComponent("b"))
                try? fm.createDirectory(at: root.appendingPathComponent("new"), withIntermediateDirectories: true)
                try? fm.moveItem(at: root.appendingPathComponent("c"), to: root.appendingPathComponent("c2"))
                try? fm.createDirectory(at: a.appendingPathComponent("y"), withIntermediateDirectories: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    show("after rm b, mkdir new, mv c→c2, mkdir a/y:")
                    try? fm.removeItem(at: a)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        show("after rm -r a (expanded):")
                        try? fm.removeItem(at: root)
                        fflush(stdout); exit(0)
                    }
                }
            }
        }
    }
}

/// KINDER_THEME_TEST=<output folder>: split view with preview and folder tree, one snapshot per theme.
enum ThemeTest {
    @MainActor static func run(_ out: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current else { exit(2) }
            if !store.split { store.toggleSplit() }
            // KINDER_THEME_SHOWCASE=1: just the two panes on system folders, for the README pictures.
            let showcase = ProcessInfo.processInfo.environment["KINDER_THEME_SHOWCASE"] != nil
            store.showTree = !showcase
            store.showPreview = !showcase
            store.left.go(showcase ? URL(fileURLWithPath: "/Applications")
                                   : FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("may/app").normalized)
            store.right.go(URL(fileURLWithPath: "/System/Library/Desktop Pictures").normalized)
            store.setViewMode(.list, .left)
            store.setViewMode(.thumbnails, .right)
            var themes = Theme.allCases
            @MainActor func next() {
                guard !themes.isEmpty else { exit(0) }
                let t = themes.removeFirst()
                store.theme = t
                // KINDER_THEME_LIGHT=1: show the light themes in light mode whatever the system uses.
                if ProcessInfo.processInfo.environment["KINDER_THEME_LIGHT"] != nil, !t.forcesDark {
                    NSApp.appearance = NSAppearance(named: .aqua)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if let w = NSApp.windows.first(where: { $0.isVisible }), let v = w.contentView,
                       let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out).appendingPathComponent("\(t.rawValue).png"))
                    }
                    print("snap", t.rawValue); fflush(stdout)
                    next()
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { next() }
        }
    }
}

/// KINDER_DUP_TEST=<folder>: Find Duplicates on the folder; prints the groups with their marks
/// (KINDER_SNAPSHOT=<png> also saves the window). KINDER_DUP_LEVEL=0/1/2 sets the photo match level.
enum DupTest {
    @MainActor static func run(_ path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current else { exit(2) }
            if let s = ProcessInfo.processInfo.environment["KINDER_DUP_LEVEL"], let v = Int(s) {
                UserDefaults.standard.set(v + 1, forKey: "dupMatchLevel2")
            }
            var roots = [URL(fileURLWithPath: path)]
            if let second = ProcessInfo.processInfo.environment["KINDER_DUP_OTHER"] { roots.append(URL(fileURLWithPath: second)) }
            store.findDuplicates(roots, side: .left)
            let start = Date()
            @MainActor func wait() {
                guard let d = store.left.duplicates else { print("no session"); exit(3) }
                if case .scanning = d.state, Date().timeIntervalSince(start) < 120 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { wait() }; return
                }
                print("state:", d.state, "files:", d.result?.fileCount ?? -1, "photos:", d.result?.photos.count ?? -1,
                      "time:", String(format: "%.1fs", Date().timeIntervalSince(start)))
                for g in d.groups {
                    print(g.kind == .exact ? "EXACT" : "SIMILAR", Format.bytes(g.reclaimable))
                    for f in g.files {
                        print("   ", d.isMarked(f, in: g) ? "remove" : "KEEP  ", f.url.path.replacingOccurrences(of: path + "/", with: ""),
                              f.width > 0 ? "\(f.width)x\(f.height)" : "", "—", g.notes[f.url] ?? "")
                    }
                }
                fflush(stdout)
                // KINDER_DUP_ACTION=trash (then undo) or clone: resolve the marked files and report.
                let action = ProcessInfo.processInfo.environment["KINDER_DUP_ACTION"]
                let marked = d.markedFiles.map(\.file.url)
                @MainActor func exist() -> Int { marked.filter { FileManager.default.fileExists(atPath: $0.path) }.count }
                if action == "trash" {
                    d.trashMarked() // runs in the background: report once it's done
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                        print("after trash: groups", d.groups.count, "marked files still there:", exist(), "of", marked.count, "| undo:", store.undoLabel ?? "-")
                        store.undo()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            print("after undo: groups", d.groups.count, "files back:", exist(), "of", marked.count); fflush(stdout); exit(0)
                        }
                    }
                    return
                }
                if action == "trashone", let g = d.groups.first {
                    let f = g.files[1]
                    let before = d.groups.first?.files.count ?? 0
                    d.trashOne(f)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    print("after trashing one:", FileManager.default.fileExists(atPath: f.url.path) ? "still there" : "gone",
                          "| group files", before, "→", d.groups.first(where: { $0.id == g.id || $0.files[0].url == g.files[0].url })?.files.count ?? 0,
                          "| undo:", store.undoLabel ?? "-")
                    store.undo()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        print("after undo:", FileManager.default.fileExists(atPath: f.url.path) ? "back" : "missing",
                              "| groups", d.groups.count); fflush(stdout); exit(0)
                    }
                    }
                    return
                }
                if action == "clone" {
                    d.filter = .exact
                    d.cloneMarked()
                    print("after clone: groups", d.groups.count, "| undo:", store.undoLabel ?? "-"); fflush(stdout); exit(0)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let w = NSApp.windows.first(where: { $0.isVisible }),
                       let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    }
                    exit(0)
                }
            }
            wait()
        }
    }
}

/// KINDER_PDF_TEST=<a.pdf:b.pdf>: runs each Extract from PDF kind on the PDFs, then lists the results.
enum PDFTest {
    @MainActor static func run(_ list: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current else { exit(2) }
            let pdfs = list.split(separator: ":").map { URL(fileURLWithPath: String($0)) }
            store.left.go(pdfs[0].deletingLastPathComponent().normalized)
            var kinds = PDFExtraction.allCases
            @MainActor func next() {
                guard !kinds.isEmpty else {
                    let dir = pdfs[0].deletingLastPathComponent()
                    for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted() {
                        let sub = (try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(name).path))?.sorted()
                        print(name, sub.map { "→ \($0.joined(separator: " "))" } ?? "")
                    }
                    print("undo:", store.undoLabel ?? "-", "| selected:", store.left.selection.map(\.lastPathComponent).sorted())
                    fflush(stdout); exit(0)
                }
                let k = kinds.removeFirst()
                store.extractFromPDFs(pdfs, k, side: .left)
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { next() }
            }
            next()
        }
    }
}

/// KINDER_CURSOR_TEST=<folder with a…f>: Shift+Arrow cursor tracking (list and grid), new file.
enum CursorTest {
    @MainActor static func run(_ path: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            guard let store = Store.current else { exit(2) }
            let p = store.left
            store.active = .left
            p.go(URL(fileURLWithPath: path).normalized)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let rows = store.visible(.left).map(\.url)
                @MainActor func st(_ s: String) { print(s, p.selection.map(\.lastPathComponent).sorted(), "cursor:", p.cursor?.lastPathComponent ?? "-"); fflush(stdout) }
                p.selection = [rows[2]]; st("click c:")
                p.selection.insert(rows[3]); st("list ⇧↓:")
                p.selection.insert(rows[4]); st("list ⇧↓:")
                p.selection.remove(rows[4]); st("list ⇧↑:")
                p.selection = Set(rows[2...5]); st("⇧-click f:")
                p.selection = [rows[2]]
                p.selection = Set(rows[0...2]); st("⇧-click a (from c):")
                p.selection = [rows[2]]
                p.extendSelection(by: 1, in: rows); st("grid ⇧→:")
                p.extendSelection(by: 2, in: rows); st("grid ⇧↓(2 cols):")
                p.extendSelection(by: -4, in: rows); st("grid ⇧↑↑:")
                store.newFile(.left, ext: "md")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    st("new md:")
                    if let out = ProcessInfo.processInfo.environment["KINDER_SNAPSHOT"], let w = NSApp.windows.first(where: { $0.isVisible }),
                       let v = w.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                        v.cacheDisplay(in: v.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
                    }
                    exit(0)
                }
            }
        }
    }
}

enum LanTest { nonisolated(unsafe) static var keep: LanServer? }
