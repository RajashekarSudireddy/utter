import AppKit
import Observation
import SwiftUI

@MainActor @Observable final class OverlayModel {
    var state: DictationPipeline.State = .idle
    var level: Float = 0
    var locked = false
    var notice: String?
    var transcriptionNotice: String?
    var dismiss: (() -> Void)?
}

private final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class RecordingOverlay {
    static let noticeDuration: Duration = .seconds(2)
    let model = OverlayModel()
    private var panel: NSPanel?
    private var noticeTask: Task<Void, Never>?

    init() {}

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let created = OverlayPanel(
            contentRect: .init(x: 0, y: 0, width: 460, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        created.isFloatingPanel = true
        created.level = .floating
        created.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        created.isOpaque = false
        created.backgroundColor = .clear
        created.hasShadow = false
        created.hidesOnDeactivate = false
        created.contentView = NSHostingView(rootView: OverlayView(model: model))
        self.panel = created
        return created
    }

    func show(_ state: DictationPipeline.State) {
        noticeTask?.cancel()
        noticeTask = nil
        model.notice = nil
        if state != .recording, model.level != 0 {
            model.level = 0
        }
        if state == .recording || Self.isError(state) {
            model.transcriptionNotice = nil
        }
        model.state = state
        if state == .idle {
            if let transcriptionNotice = model.transcriptionNotice, !transcriptionNotice.isEmpty {
                model.transcriptionNotice = nil
                showNotice(transcriptionNotice)
            } else {
                panel?.orderOut(nil)
            }
            return
        }
        presentPanel()
    }

    func showNotice(_ message: String, duration: Duration? = nil) {
        guard model.state == .idle else { return }
        noticeTask?.cancel()
        model.notice = message
        presentPanel()
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: duration ?? Self.noticeDuration) } catch { return }
            guard let self, !Task.isCancelled, self.model.state == .idle else { return }
            self.model.notice = nil
            self.panel?.orderOut(nil)
        }
    }

    private static func isError(_ state: DictationPipeline.State) -> Bool {
        if case .error = state { return true }
        return false
    }

    private func presentPanel() {
        let panel = ensurePanel()
        // Skip redundant screen queries and WindowServer IPC when the panel is already visible.
        guard !panel.isVisible else { return }
        let screen = NSScreen.main
            ?? NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.screens.first
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(.init(x: frame.midX - panel.frame.width / 2, y: frame.minY + 32))
        }
        panel.orderFrontRegardless()
    }
}

/// Allocation-free organic waveform physics engine driven at display refresh rate inside `Canvas`.
@MainActor final class WaveformEngine {
    static let barCount = 19
    static let centerIndex = barCount / 2
    private static let trailCount = centerIndex + 1
    private static let trailStepInterval: TimeInterval = 0.028

    private(set) var smoothedLevel: Double = 0
    private(set) var bars: [Double] = Array(repeating: 0.12, count: barCount)
    private var radialTrail: [Double] = Array(repeating: 0, count: trailCount)
    private var lastTime: TimeInterval?
    private var trailAccumulator: TimeInterval = 0

    func reset() {
        smoothedLevel = 0
        lastTime = nil
        trailAccumulator = 0
        for i in 0..<Self.trailCount { radialTrail[i] = 0 }
        for i in 0..<Self.barCount { bars[i] = 0.12 }
    }

    func step(targetLevel: Float, at time: TimeInterval, reduceMotion: Bool = false) {
        let raw = targetLevel.isFinite ? min(1.0, max(0.0, Double(targetLevel))) : 0.0
        // Perceptual lift so natural conversational voice produces expressive bar dynamics.
        let shaped = raw > 0 ? pow(raw, 0.72) : 0.0

        if reduceMotion {
            smoothedLevel = shaped
            for i in 0..<Self.barCount {
                let dist = abs(Double(i - Self.centerIndex)) / Double(Self.centerIndex)
                let envelope = exp(-dist * dist * 2.3)
                bars[i] = min(1.0, max(0.10, 0.10 + shaped * envelope * 0.90))
            }
            return
        }

        let dt: TimeInterval
        if let lastTime {
            dt = min(0.05, max(1.0 / 240.0, time - lastTime))
        } else {
            dt = 1.0 / 60.0
        }
        lastTime = time

        // Fast attack catches speech onset immediately; silky release prevents harsh flicker.
        let rate = shaped >= smoothedLevel ? 22.0 : 7.5
        let alpha = 1.0 - exp(-dt * rate)
        smoothedLevel += (shaped - smoothedLevel) * alpha

        // Propagate voice energy radially outward from the center bar like an acoustic ripple.
        trailAccumulator += dt
        while trailAccumulator >= Self.trailStepInterval {
            trailAccumulator -= Self.trailStepInterval
            for j in stride(from: Self.trailCount - 1, through: 1, by: -1) {
                radialTrail[j] = radialTrail[j - 1] * 0.92
            }
            radialTrail[0] = smoothedLevel
        }
        radialTrail[0] = max(radialTrail[0], smoothedLevel)

        for i in 0..<Self.barCount {
            let offset = abs(i - Self.centerIndex)
            let dist = Double(offset) / Double(Self.centerIndex)
            let envelope = exp(-dist * dist * 2.25)

            // Calm living idle breath when listening quietly.
            let idleWave = 0.095 + 0.055 * (0.5 + 0.5 * sin(time * 2.8 - dist * 3.9))
            let idleHeight = idleWave * (0.48 + 0.52 * envelope)

            // Multi-harmonic organic modulation breaks robotic symmetry during speech.
            let harmonicA = sin(time * 11.2 - Double(i) * 0.92)
            let harmonicB = cos(time * 5.7 + Double(i) * 0.61)
            let modulation = 0.78 + 0.22 * harmonicA * harmonicB

            let localEnergy = radialTrail[offset] * 0.68 + smoothedLevel * 0.32
            let speechHeight = localEnergy * envelope * modulation * 0.96
            bars[i] = min(1.0, max(0.09, idleHeight + speechHeight))
        }
    }

    static func processingBarHeight(index: Int, count: Int, time: TimeInterval, speed: Double) -> Double {
        guard count > 1 else { return 0.5 }
        let normalized = Double(index) / Double(count - 1)
        let travel = (time * speed).truncatingRemainder(dividingBy: 1.0)
        // Ping-pong smooth wave sweep across the capsule bars.
        let crest = 0.5 - 0.5 * cos(travel * .pi * 2.0)
        let delta = normalized - crest
        let gaussian = exp(-(delta * delta) / 0.055)
        let ambient = 0.16 + 0.07 * sin(time * 3.4 + normalized * 4.5)
        return min(1.0, max(0.14, ambient + gaussian * 0.76))
    }
}

/// Isolated 60/120 fps GPU Canvas for the live recording beacon and symmetric liquid waveform.
/// Reading `model.level` only inside this subview prevents `.regularMaterial` backdrop recomposition.
private struct RecordingWaveformStage: View {
    let model: OverlayModel
    let locked: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var engine = WaveformEngine()

    private static let beaconOuter = Color(red: 1.0, green: 0.27, blue: 0.34)
    private static let beaconCore = Color(red: 0.92, green: 0.11, blue: 0.23)
    private static let barEdge = Color(red: 1.0, green: 0.28, blue: 0.36)
    private static let barMid = Color(red: 1.0, green: 0.45, blue: 0.38)
    private static let barPeak = Color(red: 1.0, green: 0.80, blue: 0.74)

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let level = model.level
            let time = timeline.date.timeIntervalSinceReferenceDate
            let _ = engine.step(targetLevel: level, at: time, reduceMotion: reduceMotion)
            HStack(spacing: 12) {
                beaconView(time: time)
                waveformCanvas()
            }
        }
        .onAppear { engine.reset() }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Microphone level")
        .accessibilityValue("\(Int((min(1, max(0, model.level)) * 100).rounded())) percent")
    }

    private func beaconView(time: TimeInterval) -> some View {
        let energy = engine.smoothedLevel
        let pulsePhase = reduceMotion ? 0.0 : (time * 0.92).truncatingRemainder(dividingBy: 1.0)
        let secondaryPhase = reduceMotion ? 0.0 : (time * 0.92 + 0.5).truncatingRemainder(dividingBy: 1.0)

        return ZStack {
            if !reduceMotion {
                Circle()
                    .stroke(Self.beaconOuter.opacity((1.0 - pulsePhase) * (0.30 + energy * 0.45)), lineWidth: 1.5)
                    .frame(width: 24, height: 24)
                    .scaleEffect(0.95 + pulsePhase * (0.58 + energy * 0.25))
                Circle()
                    .stroke(Self.beaconOuter.opacity((1.0 - secondaryPhase) * (0.22 + energy * 0.32)), lineWidth: 1.0)
                    .frame(width: 24, height: 24)
                    .scaleEffect(0.95 + secondaryPhase * (0.58 + energy * 0.25))
            }

            Circle()
                .fill(Self.beaconOuter.opacity(0.22 + energy * 0.28))
                .frame(width: 28, height: 28)
                .scaleEffect(1.0 + energy * 0.16)

            Circle()
                .fill(
                    LinearGradient(
                        colors: [Self.beaconOuter, Self.beaconCore],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 24, height: 24)
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [.white.opacity(0.45), .white.opacity(0.05)],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: Self.beaconCore.opacity(0.45 + energy * 0.30), radius: 6, y: 1)

            Image(systemName: locked ? "lock.fill" : "mic.fill")
                .font(.system(size: locked ? 10 : 11, weight: .semibold))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 34, height: 34)
    }

    private func waveformCanvas() -> some View {
        Canvas { context, size in
            let count = WaveformEngine.barCount
            let barWidth: CGFloat = 3.2
            let totalBarsWidth = CGFloat(count) * barWidth
            let spacing = (size.width - totalBarsWidth) / CGFloat(max(1, count - 1))
            let midY = size.height * 0.5
            let maxBarHeight = size.height - 4.0
            let minBarHeight: CGFloat = 3.5
            let energy = engine.smoothedLevel

            // Soft horizontal ambient bloom behind the active center of the wave.
            if energy > 0.03 {
                let glowRect = CGRect(
                    x: size.width * 0.12,
                    y: midY - maxBarHeight * (0.28 + energy * 0.22),
                    width: size.width * 0.76,
                    height: maxBarHeight * (0.56 + energy * 0.44)
                )
                let glowPath = Path(ellipseIn: glowRect)
                context.fill(
                    glowPath,
                    with: .radialGradient(
                        Gradient(colors: [
                            Self.beaconOuter.opacity(0.16 + energy * 0.18),
                            Self.beaconOuter.opacity(0.0)
                        ]),
                        center: CGPoint(x: size.width * 0.5, y: midY),
                        startRadius: 2,
                        endRadius: size.width * 0.45
                    )
                )
            }

            for i in 0..<count {
                let amplitude = engine.bars[i]
                let barHeight = minBarHeight + CGFloat(amplitude) * (maxBarHeight - minBarHeight)
                let x = CGFloat(i) * (barWidth + spacing)
                let y = midY - barHeight * 0.5
                let rect = CGRect(x: x, y: y, width: barWidth, height: barHeight)
                let corner = barWidth * 0.5

                let dist = abs(Double(i - WaveformEngine.centerIndex)) / Double(WaveformEngine.centerIndex)
                let edgeFade = 0.52 + 0.48 * (1.0 - dist * 0.65)
                let barOpacity = min(1.0, edgeFade * (0.62 + amplitude * 0.52))

                // Subtle soft glow halo behind taller active bars.
                if amplitude > 0.34 {
                    let haloRect = rect.insetBy(dx: -1.6, dy: -1.5)
                    let haloPath = Path(roundedRect: haloRect, cornerRadius: corner + 1.5)
                    context.fill(
                        haloPath,
                        with: .color(Self.barEdge.opacity((amplitude - 0.34) * 0.32))
                    )
                }

                let barPath = Path(roundedRect: rect, cornerRadius: corner)
                let topColor = amplitude > 0.62 ? Self.barPeak : Self.barMid
                context.fill(
                    barPath,
                    with: .linearGradient(
                        Gradient(colors: [
                            topColor.opacity(barOpacity),
                            Self.barEdge.opacity(barOpacity),
                            topColor.opacity(barOpacity * 0.92)
                        ]),
                        startPoint: CGPoint(x: x, y: y),
                        endPoint: CGPoint(x: x, y: y + barHeight)
                    )
                )
            }
        }
        .frame(width: 146, height: 32)
    }
}

/// Shimmering traveling wave for transcribing, AI cleanup, and insertion stages.
private struct ProcessingWaveStage: View {
    let state: DictationPipeline.State
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var accentColors: [Color] {
        switch state {
        case .transcribing:
            [Color(red: 0.22, green: 0.74, blue: 0.97), Color(red: 0.38, green: 0.55, blue: 0.99)]
        case .cleaning:
            [Color(red: 0.66, green: 0.54, blue: 0.98), Color(red: 0.95, green: 0.45, blue: 0.72)]
        case .inserting:
            [Color(red: 0.20, green: 0.83, blue: 0.60), Color(red: 0.06, green: 0.72, blue: 0.51)]
        default:
            [.accentColor, .accentColor.opacity(0.7)]
        }
    }

    private var symbolName: String {
        switch state {
        case .transcribing: "waveform"
        case .cleaning: "sparkles"
        case .inserting: "checkmark"
        default: "ellipsis"
        }
    }

    var body: some View {
        TimelineView(.animation(paused: reduceMotion)) { timeline in
            let time = timeline.date.timeIntervalSinceReferenceDate
            let colors = accentColors
            HStack(spacing: 11) {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [colors[0].opacity(0.24), colors[1].opacity(0.14)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 26, height: 26)
                        .overlay(
                            Circle()
                                .strokeBorder(colors[0].opacity(0.45), lineWidth: 0.75)
                        )

                    Image(systemName: symbolName)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(
                            LinearGradient(
                                colors: colors,
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }

                Canvas { context, size in
                    let count = 9
                    let barWidth: CGFloat = 3.0
                    let totalBarsWidth = CGFloat(count) * barWidth
                    let spacing = (size.width - totalBarsWidth) / CGFloat(max(1, count - 1))
                    let midY = size.height * 0.5
                    let maxH = size.height - 2.0
                    let minH: CGFloat = 3.5

                    for i in 0..<count {
                        let amp = reduceMotion
                            ? (0.35 + 0.25 * sin(Double(i) * 0.9))
                            : WaveformEngine.processingBarHeight(index: i, count: count, time: time, speed: 0.68)
                        let h = minH + CGFloat(amp) * (maxH - minH)
                        let x = CGFloat(i) * (barWidth + spacing)
                        let y = midY - h * 0.5
                        let rect = CGRect(x: x, y: y, width: barWidth, height: h)
                        let path = Path(roundedRect: rect, cornerRadius: barWidth * 0.5)
                        let opacity = 0.38 + amp * 0.62
                        context.fill(
                            path,
                            with: .linearGradient(
                                Gradient(colors: [colors[0].opacity(opacity), colors[1].opacity(opacity)]),
                                startPoint: CGPoint(x: x, y: y),
                                endPoint: CGPoint(x: x, y: y + h)
                            )
                        )
                    }
                }
                .frame(width: 56, height: 20)
            }
        }
    }
}

private struct KeycapHint: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .rounded))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(.primary.opacity(0.12), lineWidth: 0.5)
            )
    }
}

private struct OverlayView: View {
    let model: OverlayModel
    @Environment(\.colorScheme) private var colorScheme

    private var accentColor: Color {
        if model.notice != nil { return .secondary }
        switch model.state {
        case .recording: return Color(red: 1.0, green: 0.27, blue: 0.34)
        case .transcribing: return Color(red: 0.22, green: 0.74, blue: 0.97)
        case .cleaning: return Color(red: 0.66, green: 0.54, blue: 0.98)
        case .inserting: return Color(red: 0.20, green: 0.83, blue: 0.60)
        case .error: return .orange
        case .idle: return .clear
        }
    }

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: 26, style: .continuous)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let notice = model.notice {
                    Image(systemName: "text.bubble.fill")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                    Text(notice)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.updatesFrequently)
                } else if model.state == .recording {
                    RecordingWaveformStage(model: model, locked: model.locked)
                    Divider()
                        .frame(height: 18)
                        .opacity(0.35)
                    if model.locked {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Locked")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Tap to stop")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        HStack(spacing: 5) {
                            KeycapHint(text: "esc")
                            Text("cancel")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if case .error = model.state {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.orange)
                    Text(model.state.label)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Button { model.dismiss?() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 20, height: 20)
                            .background(.primary.opacity(0.08), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss error")
                } else {
                    ProcessingWaveStage(state: model.state)
                    Text(model.state.label)
                        .font(.callout.weight(.medium))
                        .foregroundStyle(.primary)
                }
            }
            if let notice = model.transcriptionNotice, model.state != .idle {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 11)
        .background {
            ZStack {
                shape.fill(.regularMaterial)
                shape.fill(
                    LinearGradient(
                        colors: [
                            accentColor.opacity(colorScheme == .dark ? 0.10 : 0.06),
                            Color.clear
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            }
        }
        .overlay {
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(colorScheme == .dark ? 0.24 : 0.65),
                        accentColor.opacity(0.28),
                        Color.white.opacity(colorScheme == .dark ? 0.06 : 0.18)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 1
            )
        }
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.42 : 0.16), radius: 18, y: 8)
        .shadow(color: accentColor.opacity(colorScheme == .dark ? 0.18 : 0.10), radius: 12, y: 2)
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: model.state)
        .animation(.spring(response: 0.26, dampingFraction: 0.85), value: model.locked)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
