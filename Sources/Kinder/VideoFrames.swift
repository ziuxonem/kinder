import AppKit
import SwiftUI

/// Frames and details of videos macOS can't read itself (MKV, AVI, WMV…), from ffmpeg and
/// ffprobe (`brew install ffmpeg`). Used for thumbnails when Quick Look has none, and for the
/// Preview panel, which shows frames instead of playing these files.
enum VideoFrames {
    /// Containers AVFoundation doesn't play: the Preview panel shows frames for these.
    static let foreign: Set<String> = ["mkv", "avi", "wmv", "flv", "webm", "vob", "rm", "rmvb", "asf", "divx", "ogv", "ogm"]

    static func isForeign(_ url: URL) -> Bool { foreign.contains(url.pathExtension.lowercased()) }

    enum Status: Sendable { case ok, missing, broken }

    /// Whether ffmpeg is there and starts (a Homebrew update can leave it missing a library).
    /// Checked once per launch, off the main thread on first use.
    static let status: Status = {
        guard PDFExtraction.toolURL("ffmpeg") != nil, PDFExtraction.toolURL("ffprobe") != nil else { return .missing }
        return run("ffmpeg", ["-version"], timeout: 5) != nil ? .ok : .broken
    }()

    static var available: Bool { status == .ok }

    struct Info: Sendable {
        var duration: Double?
        var width: Int?, height: Int?
        var video: String?, audio: [String] = []

        var summary: String {
            var parts: [String] = []
            if let duration { parts.append(Format.duration(duration)) }
            if let width, let height { parts.append("\(width)×\(height)") }
            let codecs = ([video].compactMap { $0 } + audio).map(Self.pretty)
            if !codecs.isEmpty { parts.append(codecs.joined(separator: " · ")) }
            return parts.joined(separator: "  ·  ")
        }

        static func pretty(_ c: String) -> String {
            ["h264": "H.264", "hevc": "HEVC", "mpeg4": "MPEG-4", "msmpeg4v3": "DivX 3", "wmv1": "WMV 7", "wmv2": "WMV 8",
             "wmv3": "WMV 9", "vc1": "VC-1", "vp8": "VP8", "vp9": "VP9", "av1": "AV1", "mpeg2video": "MPEG-2",
             "aac": "AAC", "ac3": "AC-3", "eac3": "E-AC-3", "dts": "DTS", "mp3": "MP3", "flac": "FLAC", "opus": "Opus",
             "vorbis": "Vorbis", "wmav2": "WMA", "truehd": "TrueHD", "pcm_s16le": "PCM"][c] ?? c.uppercased()
        }
    }

    /// Runs a tool and returns its output, giving up after `timeout` seconds (a broken file
    /// must not hang a thumbnail slot).
    fileprivate static func run(_ tool: String, _ args: [String], timeout: Double = 20) -> Data? {
        guard let exe = PDFExtraction.toolURL(tool) else { return nil }
        let p = Process()
        p.executableURL = exe
        p.arguments = args
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return p.terminationStatus == 0 ? data : nil
    }

    static func info(_ url: URL) -> Info? {
        guard let data = run("ffprobe", ["-v", "error", "-show_entries",
                                         "format=duration:stream=codec_type,codec_name,width,height:stream_disposition=attached_pic",
                                         "-of", "json", url.path], timeout: 10),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var info = Info()
        if let f = json["format"] as? [String: Any], let d = f["duration"] as? String { info.duration = Double(d) }
        for s in json["streams"] as? [[String: Any]] ?? [] {
            let name = s["codec_name"] as? String
            let cover = ((s["disposition"] as? [String: Any])?["attached_pic"] as? Int) == 1
            switch s["codec_type"] as? String {
            case "video" where info.video == nil && !cover:
                info.video = name
                info.width = s["width"] as? Int
                info.height = s["height"] as? Int
            case "audio":
                if let name { info.audio.append(name) }
            default: break
            }
        }
        return info
    }

    /// The frame at `at` (0…1 of the length), at most `px` pixels on its longest side.
    static func frame(_ url: URL, px: Int, at: Double = 0.1, duration: Double? = nil) -> CGImage? {
        let length = duration ?? info(url)?.duration ?? 0
        // Seek before -i: fast (jumps to the nearest keyframe). Very short clips start at 0.
        let t = length > 2 ? length * at : 0
        let scale = "scale=\(px):\(px):force_original_aspect_ratio=decrease"
        guard let data = run("ffmpeg", ["-v", "error", "-ss", String(format: "%.2f", t), "-i", url.path,
                                        "-frames:v", "1", "-vf", scale, "-f", "image2pipe", "-c:v", "png", "-"]),
              let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }
}

extension Format {
    /// 1:42:05, 4:07, 0:12
    static func duration(_ s: Double) -> String {
        let t = Int(s.rounded())
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60)
    }
}

/// Preview panel for MKV, AVI, WMV…: a large frame, four more from through the video, and its
/// length and codecs, with a button to open it in the app that plays it.
struct VideoFramesPreview: View {
    let url: URL
    @State private var info: VideoFrames.Info?
    @State private var main: NSImage?
    @State private var strip: [NSImage?] = Array(repeating: nil, count: 4)
    @State private var failed = false

    var body: some View {
        if VideoFrames.status != .ok {
            let broken = VideoFrames.status == .broken
            VStack(spacing: 10) {
                Text(broken ? "ffmpeg is installed but doesn't start (often a library missing after a Homebrew update). Reinstall it:"
                            : "Kinder shows frames of MKV, AVI and WMV videos with ffmpeg:")
                    .multilineTextAlignment(.center)
                Text(broken ? "brew reinstall ffmpeg" : "brew install ffmpeg").font(.system(.body, design: .monospaced)).textSelection(.enabled)
                openButton
            }
            .font(.callout).foregroundStyle(.secondary).padding(20)
        } else {
            ScrollView {
                VStack(spacing: 10) {
                    ZStack {
                        if let main {
                            Image(nsImage: main).resizable().aspectRatio(contentMode: .fit)
                        } else {
                            Rectangle().fill(Color.primary.opacity(0.06)).aspectRatio(16 / 9, contentMode: .fit)
                                .overlay { if failed { Text("No frame could be read").font(.caption).foregroundStyle(.secondary) } else { ProgressView().controlSize(.small) } }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 4))
                    if !failed, (info?.duration ?? 0) > 10 { HStack(spacing: 6) {
                        ForEach(0..<4, id: \.self) { i in
                            ZStack {
                                if let img = strip[i] { Image(nsImage: img).resizable().aspectRatio(contentMode: .fit) }
                                else { Rectangle().fill(Color.primary.opacity(0.06)).aspectRatio(16 / 9, contentMode: .fit) }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 3))
                        }
                    } }
                    if let info { Text(info.summary).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center) }
                    openButton
                }
                .padding(12)
            }
            .task(id: url) { await load() }
        }
    }

    private var openButton: some View {
        let app = NSWorkspace.shared.urlForApplication(toOpen: url)
        return Button(app.map { "Open in \(Store.appName($0))" } ?? "Open") { NSWorkspace.shared.open(url) }
            .controlSize(.small)
    }

    private func load() async {
        let u = url
        let i = await Task.detached(priority: .userInitiated) { VideoFrames.info(u) }.value
        info = i
        let d = i?.duration
        if let cg = await Task.detached(priority: .userInitiated, operation: { VideoFrames.frame(u, px: 1024, at: 0.1, duration: d) }).value {
            main = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        } else { failed = true }
        guard (d ?? 0) > 10 else { return }
        await withTaskGroup(of: (Int, CGImage?).self) { group in
            for (k, at) in [0.3, 0.5, 0.7, 0.9].enumerated() {
                group.addTask { (k, VideoFrames.frame(u, px: 320, at: at, duration: d)) }
            }
            for await (k, cg) in group {
                if let cg { strip[k] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)) }
            }
        }
    }
}
