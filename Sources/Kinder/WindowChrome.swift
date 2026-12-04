import AppKit
import SwiftUI

/// Removes the title bar strip so content reaches the top edge.
struct WindowConfigurator: NSViewRepresentable {
    final class ConfigView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let w = window else { return }
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
            w.styleMask.insert(.fullSizeContentView)
            w.titlebarSeparatorStyle = .none
            w.toolbar = nil
            // No zoom-in animation when the window comes forward (e.g. a folder opened from another app).
            w.animationBehavior = .none
            QuickLook.shared.install(in: w)
        }
    }

    func makeNSView(context: Context) -> NSView { ConfigView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Lets the user drag the window from an otherwise empty header area.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { window?.performZoom(nil) } else { window?.performDrag(with: event) }
        }
    }

    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct VisualEffect: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .sidebar
        v.blendingMode = .behindWindow
        v.state = .followsWindowActiveState
        return v
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// Small icon button with a hover highlight, for the sidebar header.
struct IconButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 24, height: 22)
                .background(RoundedRectangle(cornerRadius: 5).fill(hovering ? Color.primary.opacity(0.1) : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false) // the file list keeps the keyboard (with Full Keyboard Access on too)
        .foregroundStyle(.secondary)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// 1pt divider with a wider invisible grab area; width persists via the binding.
struct DragDivider: View {
    @Binding var width: Double
    let range: ClosedRange<Double>
    /// For a pane on the right: dragging left makes it wider.
    var inverted = false
    @State private var startWidth: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? width
                                startWidth = start
                                let delta = inverted ? -value.translation.width : value.translation.width
                                width = min(max(start + delta, range.lowerBound), range.upperBound)
                            }
                            .onEnded { _ in startWidth = nil }
                    )
            }
    }
}

/// In a full-size-content window, AppKit's title bar handling swallows mouse-downs on a
/// table header that sits under the (invisible) title bar, so columns can't be resized
/// or sorted there. This hands such clicks straight to the header.
enum TitlebarHeaderFix {
    private static var monitor: Any?

    static func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown], handler: handle)
    }

    /// Returns nil when the click was delivered to a header, otherwise the event unchanged.
    static func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, let frame = window.contentView?.superview else { return event }
        guard event.locationInWindow.y >= window.contentLayoutRect.maxY, // inside the title bar zone
              let hit = frame.hitTest(frame.convert(event.locationInWindow, from: nil)) else { return event }
        var view: NSView? = hit
        while let v = view, !(v is NSTableHeaderView) { view = v.superview }
        guard let header = view else { return event }
        if event.type == .rightMouseDown {
            header.rightMouseDown(with: event) // column show/hide menu
        } else {
            header.mouseDown(with: event) // runs the header's own tracking loop (resize, sort, reorder)
        }
        return nil
    }
}

/// Minimal determinate progress bar: an accent fill on a faint track.
struct ThinProgressBar: View {
    let value: Double
    var height: CGFloat = 2
    var rounded = true

    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Rectangle().fill(Color.primary.opacity(0.08))
                Rectangle().fill(Color.accentColor)
                    .frame(width: g.size.width * min(max(value, 0), 1))
                    .animation(.linear(duration: 0.15), value: value)
            }
            .clipShape(RoundedRectangle(cornerRadius: rounded ? height / 2 : 0))
        }
        .frame(height: height)
    }
}

/// Makes the neighbouring NSTableView give width changes to the Name column only (like Finder).
/// By default every column resizes, so each window-resize step re-lays out every cell of every row.
struct TableTuner: NSViewRepresentable {
    /// Which pane each file table belongs to (for select-on-press).
    @MainActor static var sides: [ObjectIdentifier: Side] = [:]
    /// Each pane's table (for working out the row under a drop).
    @MainActor static var tables: [Side: Weak<NSTableView>] = [:]

    final class Weak<T: AnyObject> { weak var value: T?; init(_ v: T) { value = v } }

    /// The row at a point in the table's SwiftUI frame (top-left origin), or nil (header, empty space).
    @MainActor static func row(at point: CGPoint, side: Side) -> Int? {
        guard let table = tables[side]?.value, let scroll = table.enclosingScrollView else { return nil }
        let inScroll = NSPoint(x: point.x, y: scroll.isFlipped ? point.y : scroll.bounds.height - point.y)
        let r = table.row(at: table.convert(inScroll, from: scroll))
        return r >= 0 ? r : nil
    }

    /// Shows the drop highlight on a row (nil: none).
    @MainActor static func highlight(row: Int?, side: Side) {
        tables[side]?.value?.setDropRow(row ?? -1, dropOperation: .on)
    }
    var side: Side? = nil

    final class TunerView: NSView {
        private weak var tuned: NSTableView?
        var side: Side?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in self?.tune() }
        }

        override func layout() {
            super.layout()
            if tuned == nil { tune() }
        }

        private func tune() {
            guard tuned == nil, let window, let root = window.contentView else { return }
            let mine = convert(bounds, to: nil)
            func find(_ v: NSView) -> NSTableView? {
                if let t = v as? NSTableView, t.convert(t.visibleRect, to: nil).intersects(mine) || mine.isEmpty { return t }
                for s in v.subviews { if let t = find(s) { return t } }
                return nil
            }
            // Only the table that sits where this (zero-size background) view is.
            guard !mine.isEmpty || frame.origin != .zero, let table = find(root) else { return }
            table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
            tuned = table
            if let side {
                TableTuner.sides[ObjectIdentifier(table)] = side
                TableTuner.tables[side] = Weak(table)
            }
            // Drops are handled by PaneDrop around the table: SwiftUI's own drop checking on table
            // rows crashed (row index out of range) when the list changed during a drag.
            table.unregisterDraggedTypes()
            // Keep the columns inside the pane: a pane whose width is fixed (the left one in split
            // view) never gets the resize that would shrink them, so its list scrolled sideways
            // and pushed the Name column out of view.
            if let clip = table.enclosingScrollView?.contentView {
                clip.postsFrameChangedNotifications = true
                clip.postsBoundsChangedNotifications = true
                for name in [NSView.frameDidChangeNotification, NSView.boundsDidChangeNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(fit), name: name, object: clip)
                }
            }
            DispatchQueue.main.async { [weak self] in self?.fit() }
        }

        @objc private func fit() {
            guard let table = tuned, let scroll = table.enclosingScrollView else { return }
            if !table.registeredDraggedTypes.isEmpty { table.unregisterDraggedTypes() } // SwiftUI may register again
            let clip = scroll.contentView
            let available = clip.bounds.width
            guard available > 0 else { return }
            let columns = table.tableColumns.filter { !$0.isHidden }
            let spacing = table.intercellSpacing.width * CGFloat(columns.count)
            let used = columns.reduce(0) { $0 + $1.width } + spacing
            if used > available + 0.5 {
                // Shrink Name first, then the other columns from the right, down to their minimums.
                var excess = used - available
                for col in [columns.first].compactMap({ $0 }) + columns.dropFirst().reversed() where excess > 0 {
                    let cut = min(excess, col.width - col.minWidth)
                    if cut > 0 { col.width -= cut; excess -= cut }
                }
            } else if used < available - 0.5, let name = columns.first {
                name.width += available - used // Name takes any spare room
            }
            // Never scroll sideways: Name stays visible; in a very narrow pane the last column is cut off.
            scroll.hasHorizontalScroller = false
            if clip.bounds.origin.x != 0 {
                clip.scroll(to: NSPoint(x: 0, y: clip.bounds.origin.y))
                scroll.reflectScrolledClipView(clip)
            }
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }

    func makeNSView(context: Context) -> NSView {
        let v = TunerView()
        v.side = side
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// SwiftUI's table only selects a row when the mouse button is released, so every click felt
/// late. This selects the row on press (like Finder) and then lets the table carry on as usual:
/// double-click, dragging, ⌘/⇧-click and the context menu are untouched.
enum SelectOnPress {
    private static var monitor: Any?

    @MainActor static func install() {
        guard monitor == nil, ProcessInfo.processInfo.environment["KINDER_NO_SELECT_ON_PRESS"] == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { event in
            MainActor.assumeIsolated { handle(event) }
            return event
        }
    }

    @MainActor private static func handle(_ event: NSEvent) {
        // Any press ends the folder tree's keyboard focus; clicking a tree folder (handled after
        // this, on release) gives it back. So ⌦ never deletes a tree folder by surprise.
        if let w = event.window, !w.isSheet, w.attachedSheet == nil { Store.current?.treeFocused = false }
        let mods = event.modifierFlags.intersection([.command, .shift, .control, .option])
        guard mods.isEmpty, event.clickCount == 1, let window = event.window, let store = Store.current,
              let frame = window.contentView?.superview else { return }
        var view = frame.hitTest(frame.convert(event.locationInWindow, from: nil))
        while let v = view, !(v is NSTableView) { view = v.superview }
        guard let table = view as? NSTableView, let side = TableTuner.sides[ObjectIdentifier(table)] else { return }
        let row = table.row(at: table.convert(event.locationInWindow, from: nil))
        let rows = store.visible(side)
        guard rows.indices.contains(row) else { return }
        let url = rows[row].url
        let pane = store.pane(side)
        store.active = side
        // Pressing inside a multiple selection keeps it (to drag it); otherwise select just this.
        if !pane.selection.contains(url) { pane.selection = [url] }
    }
}

/// Divider between the two panes. Stores the split as a fraction of the space, so it looks the
/// same at any window size. Double-click to split evenly.
struct RatioDivider: View {
    @Binding var ratio: Double
    let available: CGFloat
    static let minPane: CGFloat = 220
    @State private var startWidth: CGFloat?

    static func leftWidth(ratio: Double, available: CGFloat) -> CGFloat {
        guard available > minPane * 2 else { return max(0, available / 2) }
        return min(max(CGFloat(ratio) * available, minPane), available - minPane)
    }

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(width: 1)
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .contentShape(Rectangle())
                    .onHover { inside in
                        if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
                    }
                    .gesture(
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { value in
                                let start = startWidth ?? Self.leftWidth(ratio: ratio, available: available)
                                startWidth = start
                                let w = min(max(start + value.translation.width, Self.minPane), available - Self.minPane)
                                if available > 0 { ratio = Double(w / available) }
                            }
                            .onEnded { _ in startWidth = nil }
                    )
                    .onTapGesture(count: 2) { ratio = 0.5 }
                    .help("Drag to resize the panes; double-click to split evenly")
            }
    }
}

/// If the main thread stops responding for 3 s, saves a stack sample to ~/Library/Logs/Kinder/
/// (once per hang) so the cause can be found afterwards.
enum HangRecorder {
    private static var started = false

    static func start() {
        guard !started else { return }
        started = true
        let thread = Thread {
            var recorded = false
            while true {
                let answered = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { answered.signal() }
                if answered.wait(timeout: .now() + 3) == .success {
                    recorded = false
                    Thread.sleep(forTimeInterval: 1)
                    continue
                }
                if !recorded {
                    recorded = true
                    record()
                }
                answered.wait() // until the main thread is back
            }
        }
        thread.name = "kinder.hang-recorder"
        thread.qualityOfService = .utility
        thread.start()
    }

    private static func record() {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Kinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let file = dir.appendingPathComponent("hang-\(f.string(from: Date())).txt")
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
        p.arguments = [String(ProcessInfo.processInfo.processIdentifier), "3", "-mayDie", "-file", file.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
        // Keep the 10 most recent.
        let old = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("hang-") }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
            .dropFirst(10)
        old.forEach { try? FileManager.default.removeItem(at: $0) }
    }
}
