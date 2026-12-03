import AppKit
import ImageIO
import Quartz
import SwiftUI
import UniformTypeIdentifiers
import WebKit

// MARK: - Loading

enum PreviewKind: Equatable {
    case image, markdown, html, drawio, archive, text, quickLook, videoFrames, video
}

enum PreviewLoader {
    /// Text files bigger than this show their beginning only.
    static let textLimit = 512 * 1024

    static func kind(_ url: URL) -> PreviewKind {
        let ext = url.pathExtension.lowercased()
        if ["md", "markdown", "mdown", "mkd"].contains(ext) { return .markdown }
        if ["html", "htm", "xhtml"].contains(ext) { return .html }
        if ext == "drawio" || url.lastPathComponent.lowercased().hasSuffix(".drawio.xml") { return .drawio }
        if VideoFrames.isForeign(url) { return .videoFrames }
        if Archive.isArchive(url) { return .archive }
        if UTType(filenameExtension: ext)?.conforms(to: .movie) == true { return .video }
        let type = UTType(filenameExtension: ext)
        if let type {
            if type.conforms(to: .image) && type != .pdf { return .image }
            if type.conforms(to: .text) || type.conforms(to: .sourceCode) || type.conforms(to: .json)
                || type.conforms(to: .xml) || type.conforms(to: .propertyList) && ext != "plist" { return .text }
            if type.conforms(to: .pdf) || type.conforms(to: .audiovisualContent) || type.conforms(to: .presentation)
                || type.conforms(to: .spreadsheet) || type.conforms(to: .archive) || type.conforms(to: .application) {
                return .quickLook
            }
        }
        // Unknown extension (logs, configs, files without one): text if it doesn't look binary.
        return looksLikeText(url) ? .text : .quickLook
    }

    static func looksLikeText(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: 8192)) ?? Data()
        return !data.isEmpty && !data.contains(0)
    }

    /// The whole text, or its first `textLimit` bytes; `truncated` tells which.
    static func text(_ url: URL) -> (text: String, truncated: Bool, total: Int64) {
        let total = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
        guard let h = try? FileHandle(forReadingFrom: url) else { return ("", false, total) }
        defer { try? h.close() }
        let data = (try? h.read(upToCount: textLimit)) ?? Data()
        var s = String(decoding: data, as: UTF8.self)
        // Mostly invalid UTF-8: probably Latin-1 / Windows text.
        if s.unicodeScalars.lazy.filter({ $0 == "\u{FFFD}" }).count > data.count / 50,
           let latin = String(data: data, encoding: .windowsCP1252) {
            s = latin
        }
        return (s, total > Int64(data.count), total)
    }

    // MARK: Images

    /// Recently shown previews (and prefetched neighbours), decoded at panel size.
    private static let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 6 // the shown photo and the ones before and after it
        c.totalCostLimit = 160 << 20 // full-size photos can be 200 MB each when decoded
        return c
    }()

    private static func cacheKey(_ url: URL, _ px: Int) -> NSString {
        let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate?.timeIntervalSince1970 ?? 0
        return "\(url.path)|\(m)|\(px)" as NSString
    }

    /// Decoded to fit `px` (longest side); 0 = full size.
    static func image(_ url: URL, px: Int) -> NSImage? {
        let key = cacheKey(url, px)
        if let hit = cache.object(forKey: key) { return hit }
        if SVG.isSVG(url) {
            guard let cg = SVG.render(url, px: px) else { return nil }
            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            cache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
            return img
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else { return nil }
        var opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if px > 0 {
            opts[kCGImageSourceThumbnailMaxPixelSize] = px
        } else if let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
            opts[kCGImageSourceThumbnailMaxPixelSize] = max(w, h)
        }
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(img, forKey: key, cost: cg.width * cg.height * 4)
        return img
    }

    /// "6016 × 4016 · Canon EOS R6 · 50 mm · f/2.8 · 1/200 s · ISO 400 · 12 Mar 2025"
    static func imageInfo(_ url: URL) -> String {
        if SVG.isSVG(url) {
            return SVG.size(url).map { "SVG · \(Int($0.width.rounded())) × \(Int($0.height.rounded())) (vector, any size)" } ?? "SVG"
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return "" }
        var parts: [String] = []
        if let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int {
            let swap = (p[kCGImagePropertyOrientation] as? Int).map { $0 >= 5 } ?? false
            parts.append(swap ? "\(h) × \(w)" : "\(w) × \(h)")
        }
        let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = p[kCGImagePropertyExifDictionary] as? [CFString: Any]
        if let model = tiff?[kCGImagePropertyTIFFModel] as? String { parts.append(model.trimmingCharacters(in: .whitespaces)) }
        if let f = exif?[kCGImagePropertyExifFocalLength] as? Double { parts.append("\(Int(f.rounded())) mm") }
        if let n = exif?[kCGImagePropertyExifFNumber] as? Double { parts.append(String(format: "f/%.1f", n)) }
        if let t = exif?[kCGImagePropertyExifExposureTime] as? Double, t > 0 {
            parts.append(t < 1 ? "1/\(Int((1 / t).rounded())) s" : String(format: "%.1f s", t))
        }
        if let iso = (exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int])?.first { parts.append("ISO \(iso)") }
        if let d = exif?[kCGImagePropertyExifDateTimeOriginal] as? String { parts.append(String(d.prefix(10)).replacingOccurrences(of: ":", with: "-")) }
        return parts.joined(separator: " · ")
    }

    // MARK: Markdown

    /// CommonMark (Apple's parser) turned into styled text: headings, lists, quotes, code, links.
    static func markdown(_ source: String) -> NSAttributedString {
        let body = NSFont.systemFont(ofSize: 13)
        guard let parsed = try? AttributedString(markdown: source, options: .init(
            allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible))
        else { return NSAttributedString(string: source, attributes: [.font: body, .foregroundColor: NSColor.labelColor]) }

        let out = NSMutableAttributedString()
        var lastBlock: Int?
        for run in parsed.runs {
            let text = String(parsed[run.range].characters)
            let components = run.presentationIntent?.components ?? []
            let block = components.first?.identity
            var font = body
            var color = NSColor.labelColor
            let para = NSMutableParagraphStyle()
            para.paragraphSpacing = 6
            para.lineSpacing = 1.5
            var background: NSColor?
            var prefix = ""
            var listDepth = 0
            for c in components {
                switch c.kind {
                case .header(let level):
                    font = .boldSystemFont(ofSize: [24, 20, 17, 15, 14, 13][min(max(level, 1), 6) - 1])
                    para.paragraphSpacingBefore = 8
                case .codeBlock:
                    font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
                    background = NSColor.quaternaryLabelColor.withAlphaComponent(0.25)
                case .blockQuote:
                    color = .secondaryLabelColor
                    para.headIndent += 14
                    para.firstLineHeadIndent += 14
                case .listItem(let ordinal):
                    if prefix.isEmpty {
                        let ordered = components.contains { if case .orderedList = $0.kind { return true }; return false }
                        prefix = ordered ? "\(ordinal). " : "• "
                    }
                case .orderedList, .unorderedList:
                    listDepth += 1
                case .thematicBreak:
                    prefix = "―――――"
                default:
                    break
                }
            }
            if listDepth > 0 {
                para.headIndent = CGFloat(listDepth) * 16
                para.firstLineHeadIndent = CGFloat(listDepth - 1) * 16
                para.paragraphSpacing = 2
            }
            if let inline = run.inlinePresentationIntent {
                if inline.contains(.code) { font = .monospacedSystemFont(ofSize: font.pointSize - 1, weight: .regular); background = NSColor.quaternaryLabelColor.withAlphaComponent(0.25) }
                var traits: NSFontDescriptor.SymbolicTraits = []
                if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if inline.contains(.emphasized) { traits.insert(.italic) }
                if !traits.isEmpty {
                    let d = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(traits))
                    font = NSFont(descriptor: d, size: font.pointSize) ?? font
                }
            }
            if lastBlock != nil, block != lastBlock {
                out.append(NSAttributedString(string: "\n"))
            }
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color, .paragraphStyle: para]
            if let background { attrs[.backgroundColor] = background }
            if let link = run.link { attrs[.link] = link }
            if block != lastBlock, !prefix.isEmpty {
                out.append(NSAttributedString(string: prefix, attributes: attrs))
            }
            out.append(NSAttributedString(string: text.hasSuffix("\n") ? String(text.dropLast()) : text, attributes: attrs))
            lastBlock = block
        }
        return out
    }
}

// MARK: - Panel

struct PreviewPane: View {
    let store: Store
    @State private var showSource = false
    @State private var fullSize = false

    /// What to preview: the single selected item, or with several selected the one the selection
    /// was last extended to (Shift+Arrow, ⇧-click); nil shows a summary.
    private var item: FileItem? {
        let p = store.activePane
        if let d = p.duplicates { return d.currentFile.flatMap { FileItem(url: $0.url) } }
        if p.selection.count == 1, let u = p.selection.first { return p.item(u) }
        if let c = p.cursor, p.selection.contains(c) { return p.item(c) }
        return nil
    }

    var body: some View {
        let p = store.activePane
        let item = item
        let kind = item.flatMap { $0.isDir ? nil : PreviewLoader.kind($0.url) }
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Text(item.map { p.selection.count > 1 ? "\($0.name)  (\(p.selection.count) selected)" : $0.name }
                     ?? (p.selection.count > 1 ? "\(p.selection.count) items" : "Preview"))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item?.url.path ?? "")
                Spacer(minLength: 4)
                if kind == .image {
                    Button(fullSize ? "Fit" : "1:1") { fullSize.toggle() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .medium))
                        .help(fullSize ? "Fit to the panel (double-click)" : "Actual size (double-click)")
                }
                if kind == .markdown || kind == .html || kind == .drawio {
                    Button(showSource ? "Rendered" : "Source") { showSource.toggle() }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11, weight: .medium))
                }
                if let item, !item.isDir {
                    IconButton(systemName: "arrow.up.forward.app", help: "Open (Return)") {
                        store.open(store.active, ids: [item.url])
                    }
                }
                IconButton(systemName: "xmark", help: "Hide Preview (⇧⌘P)") { store.showPreview = false }
            }
            .padding(.leading, 10)
            .padding(.trailing, 4)
            .frame(height: 32)
            .background(WindowDragArea())
            Divider()
            content(item: item, kind: kind, pane: p)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(ThemeBackground(theme: store.theme, surface: .preview))
        .onChange(of: item?.url) { fullSize = false }
    }

    @ViewBuilder
    private func content(item: FileItem?, kind: PreviewKind?, pane: Pane) -> some View {
        if pane.isWeb {
            Placeholder(text: "No preview for web pages")
        } else if let item {
            if item.isDir {
                FolderSummary(item: item, size: pane.duSize(item, apparent: store.duApparent))
            } else if pane.isRemote && item.size > 20_000_000 {
                Placeholder(text: "Large server file: press Space for Quick Look")
            } else if let kind {
                LocalFile(item: item, remote: pane.isRemote) { url in
                    switch kind {
                    case .image:
                        ImagePreview(url: url, fullSize: $fullSize, neighbours: neighbours(of: item, in: pane))
                    case .markdown:
                        TextPreview(url: url, markdown: !showSource)
                    case .archive:
                        ArchivePreview(store: store, url: url)
                    case .drawio:
                        if showSource { TextPreview(url: url, markdown: false) } else { DrawioPreview(url: url) }
                    case .html:
                        if showSource { TextPreview(url: url, markdown: false) } else { HTMLPreview(url: url) }
                    case .text:
                        TextPreview(url: url, markdown: false)
                    case .quickLook:
                        QuickLookPreview(url: url)
                    case .video:
                        VideoPreview(url: url)
                    case .videoFrames:
                        VideoFramesPreview(url: url)
                    }
                }
                .id(item.url)
            }
        } else if pane.selection.count > 1 {
            let size = store.knownSize(Array(pane.selection))
            Placeholder(text: "\(pane.selection.count) items selected" + (size.map { "\n\(Format.bytes($0))" } ?? ""))
        } else {
            Placeholder(text: "Select a file to preview it")
        }
    }

    /// The images just before and after, decoded ahead so ↑/↓ feel instant.
    private func neighbours(of item: FileItem, in pane: Pane) -> [URL] {
        guard pane.url.isFileURL else { return [] }
        let rows = store.visible(pane.side)
        guard let i = rows.firstIndex(where: { $0.url == item.url }) else { return [] }
        return [i + 1, i - 1, i + 2].compactMap { rows.indices.contains($0) ? rows[$0] : nil }
            .filter { !$0.isDir && PreviewLoader.kind($0.url) == .image }
            .map(\.url)
    }
}

private struct Placeholder: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding(20)
    }
}

private struct FolderSummary: View {
    let item: FileItem
    let size: Int64?
    @State private var count: Int?

    var body: some View {
        VStack(spacing: 8) {
            Image(nsImage: IconCache.icon(item.url, isDir: true))
                .resizable()
                .frame(width: 96, height: 96)
            Text(item.name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
            Text([count.map { Format.count($0, "item") }, size.map(Format.bytes), Format.date(item.modified)]
                    .compactMap { $0 }.joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(20)
        .task(id: item.url) {
            guard item.url.isFileURL else { return }
            let u = item.url
            count = await Task.detached { (try? FileManager.default.contentsOfDirectory(atPath: u.path).count) }.value
        }
    }
}

/// Gives its content a local file: the file itself, or (for small server files) a downloaded copy.
private struct LocalFile<Content: View>: View {
    let item: FileItem
    let remote: Bool
    @ViewBuilder let content: (URL) -> Content
    @State private var local: URL?
    @State private var failed: String?

    var body: some View {
        Group {
            if !remote {
                content(item.url)
            } else if let local {
                content(local)
            } else if let failed {
                Placeholder(text: failed)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: item.url) {
            guard remote else { return }
            let src = item.url, name = item.name
            let result = await Task.detached { () -> Result<URL, Error> in
                let dst = SFTP.cacheFolder(for: src).appendingPathComponent(name)
                try? FileManager.default.removeItem(at: dst)
                return Result { try SFTP.download(src, to: dst); return dst }
            }.value
            switch result {
            case .success(let u): local = u
            case .failure(let e): failed = "Couldn't download: \(e.localizedDescription)"
            }
        }
    }
}

// MARK: - Image

private struct ImagePreview: View {
    let url: URL
    @Binding var fullSize: Bool
    let neighbours: [URL]
    @State private var image: NSImage?
    @State private var full: NSImage?
    @State private var info = ""
    @Environment(\.displayScale) private var scale

    var body: some View {
        VStack(spacing: 0) {
            GeometryReader { geo in
                let px = Int(max(geo.size.width, geo.size.height) * scale)
                Group {
                    if fullSize, let full {
                        ScrollView([.horizontal, .vertical]) {
                            Image(nsImage: full)
                                .interpolation(.high)
                                .resizable()
                                .frame(width: full.size.width / scale, height: full.size.height / scale)
                        }
                    } else if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .padding(8)
                    } else {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(count: 2) { fullSize.toggle() }
                // Panel-sized decode (bucketed so small resizes reuse it), then the neighbours.
                .task(id: "\(url.path)|\(px / 256)") {
                    let target = max(256, (px / 256 + 1) * 256)
                    let u = url
                    image = await Task.detached(priority: .userInitiated) { PreviewLoader.image(u, px: target) }.value
                    info = await Task.detached(priority: .utility) { PreviewLoader.imageInfo(u) }.value
                    for n in neighbours {
                        if Task.isCancelled { return }
                        _ = await Task.detached(priority: .utility) { PreviewLoader.image(n, px: target) }.value
                    }
                }
            }
            .task(id: "\(url.path)|\(fullSize)") {
                guard fullSize, full == nil else { return }
                let u = url
                full = await Task.detached(priority: .userInitiated) { PreviewLoader.image(u, px: 0) }.value
            }
            if !info.isEmpty {
                Divider()
                Text(info)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .frame(maxWidth: .infinity)
                    .textSelection(.enabled)
            }
        }
    }
}

// MARK: - Text

private struct TextPreview: View {
    let url: URL
    let markdown: Bool
    @State private var content: NSAttributedString?
    @State private var note: String?

    var body: some View {
        VStack(spacing: 0) {
            if let note {
                Text(note)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                    .background(Color.orange.opacity(0.12))
            }
            if let content {
                TextViewer(text: content)
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: "\(url.path)|\(markdown)") {
            let u = url, md = markdown
            let (box, truncated, total) = await Task.detached(priority: .userInitiated) { () -> (TextBox, Bool, Int64) in
                let r = PreviewLoader.text(u)
                let a = md ? PreviewLoader.markdown(r.text)
                    : NSAttributedString(string: r.text, attributes: [
                        .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular),
                        .foregroundColor: NSColor.labelColor,
                    ])
                return (TextBox(a), r.truncated, r.total)
            }.value
            content = box.text
            note = truncated ? "Showing the first \(Format.bytes(Int64(PreviewLoader.textLimit))) of \(Format.bytes(total))" : nil
        }
    }
}

/// Built off the main thread, then only read: safe to hand over.
private final class TextBox: @unchecked Sendable {
    let text: NSAttributedString
    init(_ text: NSAttributedString) { self.text = text }
}

/// Read-only, selectable text (NSTextView handles large files far better than SwiftUI Text).
private struct TextViewer: NSViewRepresentable {
    let text: NSAttributedString

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = false
        if let tv = scroll.documentView as? NSTextView {
            tv.isEditable = false
            tv.isSelectable = true
            tv.drawsBackground = false
            tv.textContainerInset = NSSize(width: 8, height: 8)
            tv.isAutomaticLinkDetectionEnabled = false
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let tv = scroll.documentView as? NSTextView, tv.textStorage?.isEqual(to: text) != true else { return }
        tv.textStorage?.setAttributedString(text)
        tv.scroll(.zero)
    }
}

// MARK: - Everything else

/// macOS's own Quick Look viewer, inline (PDF, video, audio, Office documents…).
/// Quick Look, for files the other previews hand back (e.g. a video AVFoundation can't play).
struct QuickLookFallback: View {
    let url: URL
    var body: some View { QuickLookPreview(url: url) }
}

private struct QuickLookPreview: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let v = QLPreviewView(frame: .zero, style: .normal)!
        v.autostarts = false
        v.previewItem = url as NSURL
        return v
    }

    func updateNSView(_ v: QLPreviewView, context: Context) {
        if (v.previewItem as? NSURL) as URL? != url { v.previewItem = url as NSURL }
    }

    static func dismantleNSView(_ v: QLPreviewView, coordinator: ()) { v.close() }
}

// MARK: - HTML

/// An HTML file drawn like a browser would, with its pictures and styles from the same folder.
/// Scripts don't run (a preview shouldn't act), and clicked links open in the default browser.
private struct HTMLPreview: NSViewRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let v = WKWebView(frame: .zero, configuration: config)
        v.navigationDelegate = context.coordinator
        load(v)
        return v
    }

    func updateNSView(_ v: WKWebView, context: Context) {
        if context.coordinator.loaded != url { load(v); context.coordinator.loaded = url }
    }

    private func load(_ v: WKWebView) {
        v.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: URL?

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            // The page itself and jumps within it load here; a clicked link opens elsewhere.
            if action.navigationType == .linkActivated, let target = action.request.url {
                if target.isFileURL, target.path == webView.url?.path { decisionHandler(.allow); return }
                NSWorkspace.shared.open(target)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}

// MARK: - draw.io

/// A .drawio diagram drawn by draw.io's own viewer, loaded from viewer.diagrams.net when shown
/// (needs internet; the diagram itself stays in the page and isn't uploaded). All pages, with
/// page switching and zoom from the viewer's toolbar.
private struct DrawioPreview: NSViewRepresentable {
    let url: URL
    static let viewer = "https://viewer.diagrams.net/js/viewer-static.min.js"

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let v = WKWebView(frame: .zero, configuration: config)
        v.navigationDelegate = context.coordinator
        load(v)
        context.coordinator.loaded = url
        return v
    }

    func updateNSView(_ v: WKWebView, context: Context) {
        if context.coordinator.loaded != url { load(v); context.coordinator.loaded = url }
    }

    static func page(xml: String) -> String {
        let config: [String: Any] = ["xml": xml, "toolbar": "pages zoom layers", "nav": true, "lightbox": false,
                                     "resize": true, "fit": true, "highlight": "#0000ff", "page": 0]
        let json = (try? JSONSerialization.data(withJSONObject: config)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        let attr = json.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "'", with: "&#39;")
            .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
        return """
            <!doctype html><html><head><meta charset="utf-8">
            <style>html,body{margin:0;background:#fff;font:13px -apple-system,sans-serif;color:#555}
            .mxgraph{max-width:100%;border:0}#off{padding:24px;text-align:center;display:none}</style></head>
            <body><script>window.onerror=function(m){document.title='error: '+m}</script><div class="mxgraph" style="max-width:100%" data-mxgraph='\(attr)'></div>
            <div id="off">Couldn't load draw.io's viewer from viewer.diagrams.net (offline?).<br>Use Source to see the file.</div>
            <script src="\(viewer)" onerror="document.getElementById('off').style.display='block'"></script>
            </body></html>
            """
    }

    private func load(_ v: WKWebView) {
        let xml = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        v.loadHTMLString(Self.page(xml: xml), baseURL: URL(string: "https://viewer.diagrams.net/"))
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var loaded: URL?

        /// Links in a diagram open in the browser rather than inside the preview.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let target = action.request.url {
                NSWorkspace.shared.open(target)
                decisionHandler(.cancel)
                return
            }
            decisionHandler(.allow)
        }
    }
}
