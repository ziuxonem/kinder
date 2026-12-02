import AppKit
import Quartz

/// Space-bar preview. QLPreviewPanel looks for a controller in the key window's responder chain,
/// so this responder is inserted right after the window (see WindowConfigurator).
final class QuickLook: NSResponder, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    @MainActor static let shared = QuickLook()
    private var urls: [URL] = []
    /// Moves the file list's selection by ±1 (↑/↓ pressed while the panel has focus).
    @MainActor var onArrow: ((Int) -> Void)?

    override init() { super.init() }
    required init?(coder: NSCoder) { fatalError() }

    @MainActor func install(in window: NSWindow) {
        guard window.nextResponder !== self else { return }
        nextResponder = window.nextResponder
        window.nextResponder = self
    }

    @MainActor static var isVisible: Bool {
        QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible
    }

    /// Shows (or refreshes) the panel without taking focus, so arrow keys keep moving the selection.
    @MainActor func show(_ urls: [URL]) {
        self.urls = urls
        guard !urls.isEmpty, let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible {
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
        } else {
            // The panel grabs focus when it opens; hand it back so ↑/↓ keep driving the file list.
            let main = NSApp.keyWindow
            panel.orderFront(nil)
            main?.makeKey()
        }
    }

    @MainActor func close() {
        if Self.isVisible { QLPreviewPanel.shared().orderOut(nil) }
    }

    // MARK: Panel control

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        urls.indices.contains(index) ? urls[index] as NSURL : nil
    }

    /// If the panel has focus anyway: Space/Esc close it, ↑/↓ move the file list's selection.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        switch event.keyCode {
        case 49, 53:
            panel.orderOut(nil)
            return true
        case 125, 126:
            let delta = event.keyCode == 125 ? 1 : -1
            MainActor.assumeIsolated { onArrow?(delta) }
            return true
        default:
            return false
        }
    }
}
