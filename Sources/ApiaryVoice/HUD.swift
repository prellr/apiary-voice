// The glance surface: a small floating, non-activating panel near the top
// of the screen. It never steals focus (you keep working), shows state
// while you hold the key, and shows the reply text alongside the spoken
// reply — some answers cannot be spoken (links, lists, code) and every
// answer deserves to be readable.

import AppKit
import SwiftUI

@MainActor
final class HUDModel: ObservableObject {
    enum Phase { case idle, listening, transcribing, thinking(String), speaking, error }
    @Published var phase: Phase = .idle
    @Published var heard: String = ""
    @Published var reply: String = ""
    @Published var meta: String = ""
    @Published var agentName: String = "agent"
    @Published var attachedImage: Bool = false
    /// Set by the app: dismiss the panel and stop speaking.
    var onDismiss: (() -> Void)?
    /// Thin bar: header only (dot, name, one-line status), no transcript
    /// or reply body. Remembered.
    @Published var compact: Bool = UserDefaults.standard.bool(forKey: "hudCompact") {
        didSet { UserDefaults.standard.set(compact, forKey: "hudCompact"); onLayoutChange?() }
    }
    var onLayoutChange: (() -> Void)?
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(dotColor).frame(width: 9, height: 9)
                Text(headline).font(.system(size: 13, weight: .semibold, design: .rounded))
                if model.attachedImage {
                    Image(systemName: "photo").font(.system(size: 12)).foregroundStyle(.secondary)
                }
                if model.compact, !compactLine.isEmpty {
                    Text(compactLine)
                        .font(.system(size: 12)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                }
                Spacer()
                if !model.meta.isEmpty, !model.compact {
                    Text(model.meta).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }
                Button { model.compact.toggle() } label: {
                    Image(systemName: model.compact ? "chevron.down.circle" : "chevron.up.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(model.compact ? "Expand" : "Collapse to a thin bar")
                Button { model.onDismiss?() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Dismiss (or tap the talk key)")
            }
            if !model.heard.isEmpty, !model.compact {
                Text("“\(model.heard)”")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
                    .lineLimit(3)
            }
            if !model.reply.isEmpty, !model.compact {
                ScrollView {
                    Text(model.reply)
                        .font(.system(size: 13))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
        }
        .padding(14)
        .frame(width: 460, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(.white.opacity(0.12)))
    }

    /// One line for the thin bar: the reply while there is one, else what
    /// was heard.
    private var compactLine: String {
        let r = model.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if !r.isEmpty { return "— " + r.replacingOccurrences(of: "\n", with: " ") }
        let h = model.heard.trimmingCharacters(in: .whitespacesAndNewlines)
        return h.isEmpty ? "" : "“\(h)”"
    }

    private var headline: String {
        switch model.phase {
        case .idle: return model.agentName
        case .listening: return "Listening…"
        case .transcribing: return "Transcribing on this Mac…"
        case .thinking(let s): return s.isEmpty ? "\(model.agentName) is thinking…" : "\(model.agentName): \(s)"
        case .speaking: return model.agentName
        case .error: return "Problem"
        }
    }

    private var dotColor: Color {
        switch model.phase {
        case .idle: return .gray
        case .listening: return .red
        case .transcribing, .thinking: return .orange
        case .speaking: return .green
        case .error: return .red
        }
    }
}

@MainActor
final class HUD {
    let model = HUDModel()
    private var panel: NSPanel?
    private var hideTimer: Timer?

    func show() {
        if model.onLayoutChange == nil {
            model.onLayoutChange = { [weak self] in self?.relayout() }
        }
        if panel == nil {
            let p = NSPanel(contentRect: .zero,
                            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                            backing: .buffered, defer: false)
            p.level = .statusBar
            p.isFloatingPanel = true
            p.hidesOnDeactivate = false
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            p.contentView = NSHostingView(rootView: HUDView(model: model))
            panel = p
        }
        guard let p = panel else { return }
        p.contentView?.layoutSubtreeIfNeeded()
        let size = p.contentView?.fittingSize ?? NSSize(width: 460, height: 80)
        let screen = NSScreen.main?.visibleFrame ?? NSScreen.screens[0].frame
        let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 24)
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        p.orderFrontRegardless()
        hideTimer?.invalidate()
    }

    func relayout() {
        guard let p = panel, p.isVisible else { return }
        p.contentView?.layoutSubtreeIfNeeded()
        let size = p.contentView?.fittingSize ?? p.frame.size
        var f = p.frame
        let top = f.maxY
        f.size = size
        f.origin.y = top - size.height
        f.origin.x = (NSScreen.main?.visibleFrame.midX ?? f.midX) - size.width / 2
        p.setFrame(f, display: true)
    }

    func hide(after seconds: TimeInterval = 0) {
        hideTimer?.invalidate()
        if seconds <= 0 { panel?.orderOut(nil); return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.panel?.orderOut(nil) }
        }
    }
}
