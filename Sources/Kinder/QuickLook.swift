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
            if let main, !(main is QLPreviewPanel) { mainWindow = main }
            wantsPanelFocus = false
            panel.orderFront(nil)
            main?.makeKey()
            // The panel takes the keyboard again a moment later, once it has opened.
            for delay in [0.05, 0.25] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, !self.wantsPanelFocus, NSApp.keyWindow is QLPreviewPanel else { return }
                    self.mainWindow?.makeKey()
                }
            }
        }
    }

    @MainActor func close() {
        if Self.isVisible { QLPreviewPanel.shared().orderOut(nil) }
        mainWindow?.makeKey()
    }

    /// The window the keyboard returns to (Tab, Space, Esc in the panel).
    @MainActor private weak var mainWindow: NSWindow?

    /// Tab from the file list: the keyboard goes into the preview, like Finder, so arrows and
    /// Page Up/Down move around inside a PDF or document instead of changing the file.
    @MainActor private var wantsPanelFocus = false

    @MainActor func focusPanel() {
        guard Self.isVisible, let panel = QLPreviewPanel.shared() else { return }
        wantsPanelFocus = true
        if let key = NSApp.keyWindow, !(key is QLPreviewPanel) { mainWindow = key }
        // makeKeyAndOrderFront alone leaves the panel without the keyboard: resign the main window first.
        mainWindow?.resignKey()
        panel.makeKey()
        if !panel.isKeyWindow { panel.makeKeyAndOrderFront(nil) }
    }

    @MainActor static var panelHasFocus: Bool { isVisible && NSApp.keyWindow is QLPreviewPanel }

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

    /// While the panel has the keyboard (Tab, or a click into it): Space/Esc close it, Tab goes
    /// back to the file list, and everything else (arrows, Page Up/Down…) moves around inside
    /// the preview, as in Finder.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch event.keyCode {
        case 49 where mods.isEmpty, 53:
            MainActor.assumeIsolated { close() }
            return true
        case 48 where mods.isEmpty || mods == [.shift]: // Tab, ⇧Tab
            MainActor.assumeIsolated { wantsPanelFocus = false; mainWindow?.makeKey() }
            return true
        default:
            return false
        }
    }
}
