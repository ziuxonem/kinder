import AppKit

/// Extract from PDF (context menu on PDFs): saves a PDF's photos or pages as image files in a new
/// folder named after the PDF, next to it ("report.pdf" → "report/", or "report 2/" if taken).
/// Uses Poppler's pdfimages and pdftoppm (`brew install poppler`).
enum PDFExtraction: CaseIterable {
    case photos, pagesPNG, pagesJPEG

    var title: String {
        switch self {
        case .photos: "Photos (Embedded Images)"
        case .pagesPNG: "Pages as PNG"
        case .pagesJPEG: "Pages as JPEG"
        }
    }

    var tool: String { self == .photos ? "pdfimages" : "pdftoppm" }

    /// Arguments for the tool; `prefix` is the output path without a number or extension.
    func arguments(pdf: URL, prefix: URL) -> [String] {
        switch self {
        // Images in their original format (JPEG photos stay JPEG), named with their page number.
        case .photos: ["-all", "-p", pdf.path, prefix.appendingPathComponent("image").path]
        case .pagesPNG: ["-png", "-r", "150", pdf.path, prefix.appendingPathComponent("page").path]
        case .pagesJPEG: ["-jpeg", "-jpegopt", "quality=90", "-r", "150", pdf.path, prefix.appendingPathComponent("page").path]
        }
    }

    /// Finds a Poppler tool in the usual Homebrew and MacPorts places, then on PATH.
    static func toolURL(_ name: String) -> URL? {
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.lazy.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
            .first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

extension Store {
    func extractFromPDFs(_ pdfs: [URL], _ kind: PDFExtraction, side: Side) {
        guard !pdfs.isEmpty else { return }
        guard let tool = PDFExtraction.toolURL(kind.tool) else {
            let alert = NSAlert()
            alert.messageText = "Extracting from PDFs needs Poppler"
            alert.informativeText = "Kinder uses Poppler's \(kind.tool) for this. Install it with Homebrew:\n\nbrew install poppler"
            alert.addButton(withTitle: "Copy Command")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString("brew install poppler", forType: .string)
            }
            return
        }
        let what = pdfs.count == 1 ? "“\(pdfs[0].lastPathComponent)”" : "\(pdfs.count) PDFs"
        flash("Extracting \(kind == .photos ? "photos" : "pages") from \(what)…")

        DispatchQueue.global(qos: .userInitiated).async {
            var made: [(folder: URL, files: Int)] = []
            var problems: [String] = []
            for pdf in pdfs {
                let dir = pdf.deletingLastPathComponent()
                let folder = FileOps.uniqueURL(for: pdf.deletingPathExtension().lastPathComponent, in: dir)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                } catch {
                    problems.append("\(pdf.lastPathComponent): \(error.localizedDescription)"); continue
                }
                let p = Process()
                p.executableURL = tool
                p.arguments = kind.arguments(pdf: pdf, prefix: folder)
                let err = Pipe()
                p.standardError = err
                p.standardOutput = FileHandle.nullDevice
                var message: String?
                do {
                    try p.run()
                    let data = err.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    if p.terminationStatus != 0 {
                        message = String(decoding: data, as: UTF8.self)
                            .split(separator: "\n").first.map(String.init) ?? "\(kind.tool) failed"
                    }
                } catch {
                    message = error.localizedDescription
                }
                let count = (try? FileManager.default.contentsOfDirectory(atPath: folder.path))?.count ?? 0
                if count == 0 {
                    // Nothing came out (no embedded photos, or an error): don't leave an empty folder.
                    try? FileManager.default.removeItem(at: folder)
                    problems.append("\(pdf.lastPathComponent): \(message ?? (kind == .photos ? "no embedded photos" : "no pages"))")
                } else {
                    made.append((folder, count))
                    if let message { problems.append("\(pdf.lastPathComponent): \(message)") }
                }
            }
            DispatchQueue.main.async { [self] in
                finishExtraction(made: made, problems: problems, kind: kind, side: side)
            }
        }
    }

    private func finishExtraction(made: [(folder: URL, files: Int)], problems: [String], kind: PDFExtraction, side: Side) {
        let noun = kind == .photos ? "photo" : "page"
        if !made.isEmpty {
            let folders = made.map(\.folder)
            let total = made.reduce(0) { $0 + $1.files }
            let label = folders.count == 1
                ? "Extracted \(Format.count(total, noun)) to “\(folders[0].lastPathComponent)”"
                : "Extracted \(Format.count(total, noun)) to \(folders.count) folders"
            pushUndo(label) { for f in folders { try FileOps.trash(f) } }
            // Select the new folder(s) in every pane showing their parent.
            for p in allPanes where p.loaded {
                let mine = folders.filter { $0.deletingLastPathComponent().normalized == p.url }
                if let first = mine.first { p.go(p.url, select: first, history: false) }
            }
        }
        if !problems.isEmpty {
            NSSound.beep()
            flash(problems.count == 1 ? problems[0] : "\(problems.count) PDFs had problems: \(problems[0])…")
        }
    }
}
