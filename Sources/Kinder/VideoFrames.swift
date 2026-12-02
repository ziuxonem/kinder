import AppKit
import AVKit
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

    /// Mean brightness 0…1, from a 16×16 grey copy.
    static func brightness(_ cg: CGImage) -> Double {
        var px = [UInt8](repeating: 0, count: 256)
        guard let ctx = CGContext(data: &px, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return 1 }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        return Double(px.reduce(0) { $0 + Int($1) }) / (256 * 255)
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

    /// A frame that shows something: 10% in, or later if that one is nearly black.
    static func poster(_ url: URL, px: Int) -> CGImage? {
        let d = info(url)?.duration
        var first: CGImage?
        for at in [0.1, 0.25, 0.5] {
            guard let cg = frame(url, px: px, at: at, duration: d) else { if first == nil { return nil }; continue }
            if brightness(cg) > 0.08 { return cg }
            if first == nil { first = cg }
            if (d ?? 0) <= 2 { break }
        }
        return first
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
        if let cg = await Task.detached(priority: .userInitiated, operation: { VideoFrames.poster(u, px: 1024) }).value {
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

// MARK: - Playable videos (mp4, mov, m4v…)

/// Preview for videos macOS plays: a still from 10% into the video with a play button (Quick
/// Look's player shows the first frame, often black, until you press play). Clicking plays it
/// from the start in a normal player.
struct VideoPreview: View {
    let url: URL
    @State private var poster: NSImage?
    @State private var info: String?
    @State private var playing = false
    @State private var playable = true

    var body: some View {
        if !playable {
            QuickLookFallback(url: url)
        } else if playing {
            PlayerView(url: url)
        } else {
            VStack(spacing: 8) {
                ZStack {
                    if let poster {
                        Image(nsImage: poster).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Rectangle().fill(Color.black.opacity(0.25)).aspectRatio(16 / 9, contentMode: .fit)
                    }
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 54))
                        .foregroundStyle(.white.opacity(0.9), .black.opacity(0.35))
                        .shadow(radius: 4)
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .onTapGesture { playing = true }
                .help("Play")
                if let info { Text(info).font(.caption).foregroundStyle(.secondary) }
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: url) { await load() }
        }
    }

    private func load() async {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true else { playable = false; return }
        let duration = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
        var parts: [String] = []
        if duration.isFinite, duration > 0 { parts.append(Format.duration(duration)) }
        if let track = try? await asset.loadTracks(withMediaType: .video).first,
           let (size, transform) = try? await track.load(.naturalSize, .preferredTransform) {
            let s = size.applying(transform)
            parts.append("\(Int(abs(s.width)))×\(Int(abs(s.height)))")
        }
        info = parts.joined(separator: "  ·  ")
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 1280, height: 1280)
        gen.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
        gen.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        // 10% in, unless that frame is (nearly) black, as in a fade-in or title card: then later.
        let times = duration > 2 ? [0.1, 0.25, 0.5].map { duration * $0 } : [0]
        var fallback: CGImage?
        for t in times {
            guard let (cg, _) = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)) else { continue }
            if fallback == nil { fallback = cg }
            if VideoFrames.brightness(cg) > 0.08 { fallback = cg; break }
        }
        if let cg = fallback { poster = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)) }
    }
}

private struct PlayerView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let v = AVPlayerView()
        v.controlsStyle = .inline
        v.showsFullScreenToggleButton = true
        v.player = AVPlayer(url: url)
        v.player?.play()
        return v
    }

    func updateNSView(_ v: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ v: AVPlayerView, coordinator: ()) {
        v.player?.pause()
        v.player = nil
    }
}
