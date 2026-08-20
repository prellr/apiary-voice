// The glance surface: a branded, non-activating voice capsule near the top
// of the screen. It never steals focus. The layout stays stable while text
// streams so listening to an agent does not make the rest of the screen jump.

import AppKit
import SwiftUI

@MainActor
final class HUDModel: ObservableObject {
    enum Phase: Equatable { case idle, listening, transcribing, thinking(String), speaking, error }

    @Published var phase: Phase = .idle
    @Published var heard: String = ""
    @Published var reply: String = ""
    @Published var meta: String = ""
    @Published var agentName: String = "agent"
    @Published var attachedImage: Bool = false
    @Published var voiceLevel: Double = 0
    @Published var interactionHint: String = ""

    /// Set by the app: dismiss the panel and stop speaking.
    var onDismiss: (() -> Void)?

    /// Thin bar: one-line state and response. Remembered between launches.
    @Published var compact: Bool = UserDefaults.standard.bool(forKey: "hudCompact") {
        didSet {
            UserDefaults.standard.set(compact, forKey: "hudCompact")
            onLayoutChange?()
        }
    }
    var onLayoutChange: (() -> Void)?
}

private enum HUDPalette {
    static let surface = Color(red: 0.075, green: 0.067, blue: 0.055)
    static let raised = Color(red: 0.125, green: 0.108, blue: 0.082)
    static let line = Color(red: 0.31, green: 0.26, blue: 0.18)
    static let honey = Color(red: 0.89, green: 0.68, blue: 0.33)
    static let text = Color(red: 0.94, green: 0.91, blue: 0.86)
    static let dim = Color(red: 0.67, green: 0.62, blue: 0.55)
    static let danger = Color(red: 0.86, green: 0.40, blue: 0.34)
}

struct HUDView: View {
    @ObservedObject var model: HUDModel

    var body: some View {
        VStack(spacing: 0) {
            header

            if !model.compact {
                Rectangle()
                    .fill(HUDPalette.line.opacity(0.55))
                    .frame(height: 1)
                    .padding(.horizontal, 16)

                conversation
                    .frame(height: conversationHeight, alignment: .top)
                    .padding(.horizontal, 16)
                    .padding(.top, 14)

                footer
            }
        }
        .frame(width: model.compact ? 480 : 520, alignment: .leading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(.ultraThinMaterial)
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(HUDPalette.surface.opacity(0.91))
                RadialGradient(
                    colors: [HUDPalette.honey.opacity(0.11), .clear],
                    center: .topLeading,
                    startRadius: 0,
                    endRadius: 280
                )
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(HUDPalette.line.opacity(0.82), lineWidth: 1)
        }
        .shadow(color: Color(red: 0.10, green: 0.07, blue: 0.03).opacity(0.42), radius: 24, y: 12)
        .animation(.spring(response: 0.28, dampingFraction: 0.86), value: model.compact)
        .animation(.easeOut(duration: 0.18), value: model.phase)
    }

    private var header: some View {
        HStack(spacing: 11) {
            PhaseMark(phase: model.phase, level: model.voiceLevel)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(model.agentName)
                        .font(.custom("Avenir Next", fixedSize: 14).weight(.semibold))
                        .foregroundStyle(HUDPalette.text)
                        .lineLimit(1)

                    if model.attachedImage {
                        Image(systemName: "photo")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(HUDPalette.honey)
                            .help("Clipboard image attached")
                    }
                }

                Text(model.compact && !compactLine.isEmpty ? compactLine : statusText)
                    .font(.custom("Avenir Next", fixedSize: 11).weight(.medium))
                    .foregroundStyle(model.phase == .error ? HUDPalette.danger : HUDPalette.dim)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .layoutPriority(1)

            Spacer(minLength: 10)

            if !model.meta.isEmpty, !model.compact {
                Text(model.meta)
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(HUDPalette.dim.opacity(0.82))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .monospacedDigit()
                    .frame(maxWidth: 185, alignment: .trailing)
            }

            Button { model.compact.toggle() } label: {
                Image(systemName: model.compact ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
            }
            .buttonStyle(HUDIconButtonStyle())
            .help(model.compact ? "Show transcript" : "Collapse to voice bar")

            Button { model.onDismiss?() } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(HUDIconButtonStyle())
            .help("Dismiss and stop speaking")
        }
        .padding(.horizontal, 14)
        .frame(height: 58)
    }

    @ViewBuilder
    private var conversation: some View {
        VStack(alignment: .leading, spacing: 12) {
            if shouldShowHeard {
                utterance
            }

            if shouldShowResponse {
                response
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var utterance: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("YOU")
                .font(.system(size: 9, weight: .bold, design: .rounded))
                .tracking(1.25)
                .foregroundStyle(HUDPalette.dim.opacity(0.72))

            Text(heardText)
                .font(.custom("Avenir Next", fixedSize: 13).weight(.medium))
                .foregroundStyle(model.heard.isEmpty ? HUDPalette.dim : HUDPalette.text.opacity(0.82))
                .lineLimit(model.phase == .listening ? 3 : 2)
                .truncationMode(.tail)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .topLeading)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(HUDPalette.raised.opacity(0.62), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var response: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(model.phase == .error ? "APIARY VOICE" : model.agentName.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .tracking(1.15)
                    .foregroundStyle(model.phase == .error ? HUDPalette.danger : HUDPalette.honey)
                Spacer()
                if !model.reply.isEmpty {
                    Button { copyReply() } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(HUDPalette.dim)
                    .help("Copy reply")
                }
            }

            if model.reply.isEmpty {
                HStack(spacing: 9) {
                    ActivityDots()
                    Text(waitingText)
                        .font(.custom("Avenir Next", fixedSize: 13))
                        .foregroundStyle(HUDPalette.dim)
                }
                .frame(minHeight: 28)
            } else {
                ScrollView {
                    Text(model.reply)
                        .font(.custom("Avenir Next", fixedSize: 13))
                        .foregroundStyle(HUDPalette.text)
                        .lineSpacing(2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 82)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            (model.phase == .error ? HUDPalette.danger.opacity(0.10) : HUDPalette.raised.opacity(0.34)),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(model.phase == .error ? HUDPalette.danger.opacity(0.38) : HUDPalette.line.opacity(0.32))
        }
    }

    private var footer: some View {
        HStack(spacing: 7) {
            if !footerText.isEmpty {
                Circle()
                    .fill(model.phase == .error ? HUDPalette.danger : HUDPalette.honey.opacity(0.78))
                    .frame(width: 4, height: 4)
                Text(footerText)
                    .font(.custom("Avenir Next", fixedSize: 10).weight(.medium))
                    .foregroundStyle(HUDPalette.dim.opacity(0.9))
                    .lineLimit(1)
            }
            Spacer()
            Text("AUDIO STAYS ON THIS MAC")
                .font(.system(size: 8, weight: .bold, design: .rounded))
                .tracking(0.9)
                .foregroundStyle(HUDPalette.dim.opacity(0.48))
        }
        .padding(.horizontal, 17)
        .frame(height: 34)
    }

    private var conversationHeight: CGFloat {
        switch model.phase {
        case .listening, .transcribing: return 96
        case .error: return 132
        default: return 166
        }
    }

    private var shouldShowHeard: Bool {
        !model.heard.isEmpty || model.phase == .listening || model.phase == .transcribing
    }

    private var shouldShowResponse: Bool {
        if !model.reply.isEmpty { return true }
        switch model.phase {
        case .thinking, .speaking, .error: return true
        default: return false
        }
    }

    private var heardText: String {
        if !model.heard.isEmpty { return model.heard }
        return model.phase == .transcribing ? "Finishing your sentence…" : "Start speaking…"
    }

    private var waitingText: String {
        switch model.phase {
        case .thinking(let detail):
            guard !detail.isEmpty else { return "Working on it…" }
            if detail.hasPrefix("tool: ") { return "Using \(detail.dropFirst(6))…" }
            return detail
        case .speaking: return "Preparing the reply…"
        case .error: return "Something interrupted this exchange."
        default: return "Working on it…"
        }
    }

    private var statusText: String {
        switch model.phase {
        case .idle: return "Ready"
        case .listening: return "Listening"
        case .transcribing: return "Finishing transcript"
        case .thinking(let detail):
            if detail.hasPrefix("tool: ") { return "Using \(detail.dropFirst(6))" }
            return "Thinking"
        case .speaking: return "Replying"
        case .error: return "Needs attention"
        }
    }

    private var footerText: String {
        if !model.interactionHint.isEmpty { return model.interactionHint }
        switch model.phase {
        case .listening: return "Release the talk key to send"
        case .transcribing: return "Your audio is being finalized locally"
        case .thinking: return "Waiting for \(model.agentName)"
        case .speaking: return "Talk again to interrupt"
        case .error: return "Review the message above"
        case .idle: return ""
        }
    }

    private var compactLine: String {
        let reply = model.reply.trimmingCharacters(in: .whitespacesAndNewlines)
        if !reply.isEmpty { return statusText + " · " + reply.replacingOccurrences(of: "\n", with: " ") }
        let heard = model.heard.trimmingCharacters(in: .whitespacesAndNewlines)
        if !heard.isEmpty { return statusText + " · “\(heard)”" }
        return statusText
    }

    private func copyReply() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(model.reply, forType: .string)
    }
}

private struct PhaseMark: View {
    let phase: HUDModel.Phase
    let level: Double

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(HUDPalette.raised.opacity(0.92))
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(accent.opacity(0.45))

            if phase == .error {
                Text("!")
                    .font(.system(size: 15, weight: .heavy, design: .rounded))
                    .foregroundStyle(HUDPalette.danger)
            } else if phase == .idle {
                Text("A")
                    .font(.system(size: 13, weight: .black, design: .monospaced))
                    .foregroundStyle(HUDPalette.honey)
            } else {
                SignalBars(phase: phase, level: level)
            }
        }
        .frame(width: 34, height: 34)
    }

    private var accent: Color { phase == .error ? HUDPalette.danger : HUDPalette.honey }
}

private struct SignalBars: View {
    let phase: HUDModel.Phase
    let level: Double

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20.0)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            HStack(alignment: .center, spacing: 2.5) {
                ForEach(0..<4, id: \.self) { index in
                    Capsule()
                        .fill(HUDPalette.honey)
                        .frame(width: 2.5, height: height(index, at: time))
                }
            }
            .frame(height: 19)
        }
    }

    private func height(_ index: Int, at time: TimeInterval) -> CGFloat {
        let speed: Double
        switch phase {
        case .thinking: speed = 4
        default: speed = 7
        }
        let wave = (sin(time * speed + Double(index) * 1.35) + 1) / 2
        let live = min(max(level, 0), 1)
        let energy = live > 0.02 ? live : (phase == .transcribing ? 0.22 : 0.38)
        return 4 + CGFloat(wave * (4 + energy * 9))
    }
}

private struct ActivityDots: View {
    var body: some View {
        TimelineView(.animation(minimumInterval: 0.12)) { timeline in
            let step = Int(timeline.date.timeIntervalSinceReferenceDate * 3) % 3
            HStack(spacing: 3) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(index == step ? HUDPalette.honey : HUDPalette.line)
                        .frame(width: 4, height: 4)
                }
            }
        }
    }
}

private struct HUDIconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(HUDPalette.dim)
            .frame(width: 27, height: 27)
            .background(HUDPalette.raised.opacity(configuration.isPressed ? 0.95 : 0.58))
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(HUDPalette.line.opacity(0.46))
            }
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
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
            let panel = NSPanel(contentRect: .zero,
                                styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                                backing: .buffered, defer: false)
            panel.level = .statusBar
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            panel.contentView = NSHostingView(rootView: HUDView(model: model))
            self.panel = panel
        }
        guard let panel else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? NSSize(width: 520, height: 240)
        let screen = NSScreen.main?.visibleFrame ?? NSScreen.screens[0].frame
        let origin = NSPoint(x: screen.midX - size.width / 2, y: screen.maxY - size.height - 24)
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
        panel.orderFrontRegardless()
        hideTimer?.invalidate()
    }

    func relayout() {
        guard let panel, panel.isVisible else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        let size = panel.contentView?.fittingSize ?? panel.frame.size
        var frame = panel.frame
        let top = frame.maxY
        frame.size = size
        frame.origin.y = top - size.height
        frame.origin.x = (NSScreen.main?.visibleFrame.midX ?? frame.midX) - size.width / 2
        if abs(frame.width - panel.frame.width) < 0.5,
           abs(frame.height - panel.frame.height) < 0.5,
           abs(frame.minX - panel.frame.minX) < 0.5,
           abs(frame.minY - panel.frame.minY) < 0.5 { return }
        panel.setFrame(frame, display: true, animate: true)
    }

    func hide(after seconds: TimeInterval = 0) {
        hideTimer?.invalidate()
        if seconds <= 0 { panel?.orderOut(nil); return }
        hideTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.panel?.orderOut(nil) }
        }
    }

    /// Off-screen snapshot used by the visual regression check. The product
    /// never calls this unless a developer supplied a preview output path.
    func renderPreview(to url: URL) throws {
        let view = NSHostingView(rootView: HUDView(model: model))
        view.layoutSubtreeIfNeeded()
        let size = view.fittingSize
        view.frame = NSRect(origin: .zero, size: size)
        view.layoutSubtreeIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw NSError(domain: "apiary-voice", code: 20,
                          userInfo: [NSLocalizedDescriptionKey: "could not allocate HUD preview"])
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "apiary-voice", code: 21,
                          userInfo: [NSLocalizedDescriptionKey: "could not encode HUD preview"])
        }
        try png.write(to: url)
    }
}
