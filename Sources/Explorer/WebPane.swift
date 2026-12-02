import AppKit
import SwiftUI
import WebKit

/// A web page shown in a pane. Uses the default website data store, so cookies and
/// sign-ins persist between launches (kept in ~/Library/WebKit for this app).
@MainActor
final class WebController: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let webView: WKWebView
    @Published var title = ""
    @Published var currentURL: URL?
    @Published var canGoBack = false
    @Published var canGoForward = false
    @Published var progress: Double = 0
    @Published var isLoading = false
    @Published var errorText: String?

    /// The page moved to another address (link click, redirect): the pane updates its location.
    var onURLChange: (URL) -> Void = { _ in }
    /// Where downloads go and where upload pickers start.
    var downloadFolder: () -> URL = { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads") }
    /// Download started (savedTo nil) or finished/failed.
    var onDownload: (_ message: String, _ savedTo: URL?) -> Void = { _, _ in }

    private var observations: [NSKeyValueObservation] = []
    private var downloads: [ObjectIdentifier: URL] = [:]

    override init() {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        observations = [
            webView.observe(\.title) { [weak self] wv, _ in
                MainActor.assumeIsolated { self?.title = wv.title ?? "" }
            },
            webView.observe(\.url) { [weak self] wv, _ in
                MainActor.assumeIsolated {
                    guard let self, let u = wv.url, u != self.currentURL else { return }
                    self.currentURL = u
                    self.onURLChange(u)
                }
            },
            webView.observe(\.canGoBack) { [weak self] wv, _ in MainActor.assumeIsolated { self?.canGoBack = wv.canGoBack } },
            webView.observe(\.canGoForward) { [weak self] wv, _ in MainActor.assumeIsolated { self?.canGoForward = wv.canGoForward } },
            webView.observe(\.estimatedProgress) { [weak self] wv, _ in MainActor.assumeIsolated { self?.progress = wv.estimatedProgress } },
            webView.observe(\.isLoading) { [weak self] wv, _ in MainActor.assumeIsolated { self?.isLoading = wv.isLoading } },
        ]
    }

    func load(_ url: URL) {
        guard webView.url != url else { return }
        errorText = nil
        currentURL = url
        webView.load(URLRequest(url: url))
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
        decisionHandler(navigationAction.shouldPerformDownload ? .download : .allow)
    }

    /// Anything the page can't display (zip, dmg, pdf with attachment headers…) is downloaded.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let attachment = (navigationResponse.response as? HTTPURLResponse)?
            .value(forHTTPHeaderField: "Content-Disposition")?.lowercased().hasPrefix("attachment") == true
        decisionHandler(navigationResponse.canShowMIMEType && !attachment ? .allow : .download)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { errorText = nil }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        report(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { report(error) }

    private func report(_ error: Error) {
        let ns = error as NSError
        // Cancelled loads and "frame load interrupted" (a page that became a download) aren't errors.
        if ns.code == NSURLErrorCancelled || (ns.domain == "WebKitErrorDomain" && ns.code == 102) { return }
        errorText = error.localizedDescription
    }

    // MARK: Downloads

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String,
                  completionHandler: @escaping @MainActor (URL?) -> Void) {
        let dir = downloadFolder()
        let dst = FileOps.uniqueURL(for: suggestedFilename, in: dir)
        downloads[ObjectIdentifier(download)] = dst
        onDownload("Downloading “\(dst.lastPathComponent)” to “\(dir.lastPathComponent)”…", nil)
        completionHandler(dst)
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let dst = downloads.removeValue(forKey: ObjectIdentifier(download)) else { return }
        onDownload("Downloaded “\(dst.lastPathComponent)” to “\(dst.deletingLastPathComponent().lastPathComponent)”", dst)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let dst = downloads.removeValue(forKey: ObjectIdentifier(download))
        onDownload("Download failed\(dst.map { " (\($0.lastPathComponent))" } ?? ""): \(error.localizedDescription)", nil)
    }

    // MARK: Page UI (pop-ups, alerts, file pickers)

    /// Links and sign-in flows that want a new window open in this pane instead.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
        return nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "This page says"
        alert.informativeText = message
        alert.runModal()
        completionHandler()
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host ?? "This page asks"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        completionHandler(alert.runModal() == .alertFirstButtonReturn)
    }

    /// Upload buttons: the picker starts in the other pane's folder.
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.directoryURL = downloadFolder()
        completionHandler(panel.runModal() == .OK ? panel.urls : nil)
    }
}

/// The page itself.
struct WebPaneView: NSViewRepresentable {
    let controller: WebController
    func makeNSView(context: Context) -> WKWebView { controller.webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// Overlay for a web pane: load progress hairline and errors.
struct WebPaneOverlay: View {
    @ObservedObject var controller: WebController

    var body: some View {
        ZStack(alignment: .top) {
            if controller.isLoading {
                ThinProgressBar(value: controller.progress, height: 2, rounded: false)
            }
            if let error = controller.errorText {
                VStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                    Text(error).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button("Try Again") { controller.webView.reload() }.controlSize(.small)
                }
                .padding(20)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
            }
        }
        .allowsHitTesting(controller.errorText != nil)
    }
}

/// Footer text for a web pane.
struct WebFooter: View {
    @ObservedObject var controller: WebController

    var body: some View {
        HStack(spacing: 5) {
            if controller.currentURL?.scheme == "https" {
                Image(systemName: "lock.fill").font(.system(size: 9))
            }
            Text(controller.title.isEmpty ? (controller.currentURL?.host ?? "") : controller.title)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if controller.isLoading { Text("\(Int(controller.progress * 100))%").monospacedDigit() }
        }
    }
}

/// Editable location: the page address in web panes, and the ⌘L "Go to" field in folder panes.
struct AddressBar: View {
    let initial: String
    let autoFocus: Bool
    let onSubmit: (String) -> Void
    let onCancel: () -> Void
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("Address, path or sftp://…", text: $text)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .focused($focused)
                .onSubmit { onSubmit(text) }
                .onExitCommand {
                    text = initial
                    onCancel()
                }
        }
        .padding(.horizontal, 7)
        .frame(height: 22)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(focused ? 0.1 : 0.06)))
        .onAppear {
            text = initial
            if autoFocus { DispatchQueue.main.async { focused = true } }
        }
        .onChange(of: initial) { if !focused { text = initial } }
    }
}

/// Toolbar-style buttons for a web pane header.
struct WebHeaderButtons: View {
    @ObservedObject var controller: WebController
    let fallbackBack: () -> Void
    let canFallBack: Bool

    var body: some View {
        IconButton(systemName: "chevron.left", help: "Back (⌘[)") {
            if controller.canGoBack { controller.webView.goBack() } else { fallbackBack() }
        }
        .disabled(!controller.canGoBack && !canFallBack)
        IconButton(systemName: "chevron.right", help: "Forward (⌘])") { controller.webView.goForward() }
            .disabled(!controller.canGoForward)
        IconButton(systemName: controller.isLoading ? "xmark" : "arrow.clockwise",
                   help: controller.isLoading ? "Stop" : "Reload (⌘R)") {
            if controller.isLoading { controller.webView.stopLoading() } else { controller.webView.reload() }
        }
    }
}
