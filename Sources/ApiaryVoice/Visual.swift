// Eyes in, glance out.
//
// IN: the ⌥⇧Space variant attaches whatever image is on the clipboard
// (screenshot, copied picture) as an image attachment on the run — the
// same shape a Telegram photo takes host-side. Deliberately opt-in per
// utterance: the clipboard is not sent unless you asked with the shifted
// key. Screen-region capture: later (ScreenCaptureKit, permission-gated).
//
// OUT: any image an agent hands back is dropped in ~/Downloads/apiary-
// voice/ and opened immediately in Quick Look — durable copy, instant
// glance, no window of ours to manage. (Agents don't produce images yet;
// generation is an open question. The delivery half is generation-
// agnostic and costs nothing to have ready.)

import AppKit
import Foundation

enum Visual {
    /// Clipboard image → JPEG (bounded) as a run attachment.
    static func clipboardImageAttachment(maxEdge: CGFloat = 1600) -> RunAttachment? {
        let pb = NSPasteboard.general
        guard let img = NSImage(pasteboard: pb) else { return nil }
        return jpegAttachment(img, maxEdge: maxEdge)
    }

    static func jpegAttachment(_ img: NSImage, maxEdge: CGFloat) -> RunAttachment? {
        var size = img.size
        if max(size.width, size.height) > maxEdge {
            let s = maxEdge / max(size.width, size.height)
            size = NSSize(width: size.width * s, height: size.height * s)
        }
        let scaled = NSImage(size: size)
        scaled.lockFocus()
        img.draw(in: NSRect(origin: .zero, size: size))
        scaled.unlockFocus()
        guard let tiff = scaled.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])
        else { return nil }
        return RunAttachment(kind: "image", media_type: "image/jpeg", base64: jpeg.base64EncodedString())
    }

    /// Save bytes to ~/Downloads/apiary-voice/ and open with Quick Look.
    @discardableResult
    static func deliverImage(_ data: Data, mediaType: String, hint: String = "reply") -> URL? {
        let ext: String = switch mediaType {
        case "image/png": "png"
        case "image/webp": "webp"
        case "image/gif": "gif"
        default: "jpg"
        }
        let dir = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("apiary-voice", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        let safe = hint.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "-", options: .regularExpression)
        let url = dir.appendingPathComponent("\(f.string(from: Date()))-\(safe).\(ext)")
        guard (try? data.write(to: url)) != nil else { return nil }
        quickLook(url)
        return url
    }

    static func quickLook(_ url: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/qlmanage")
        p.arguments = ["-p", url.path]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
    }
}
