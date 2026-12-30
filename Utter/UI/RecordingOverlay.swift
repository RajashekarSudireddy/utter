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
        created.isOpaque = false; created.backgroundColor = .clear
        created.hasShadow = false; created.hidesOnDeactivate = false
        created.contentView = NSHostingView(rootView: OverlayView(model: model))
        self.panel = created
        return created
    }

    func show(_ state: DictationPipeline.State) {
        noticeTask?.cancel(); noticeTask = nil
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
            panel.setFrameOrigin(.init(x: frame.midX - panel.frame.width / 2, y: frame.minY + 28))
        }
        panel.orderFrontRegardless()
    }
}

/// Isolated subview so 20 Hz microphone level updates only invalidate the ProgressView,
/// avoiding vibrant .regularMaterial background recomposition.
private struct LevelMeterView: View {
    let model: OverlayModel
    var body: some View {
        ProgressView(value: Double(model.level)).tint(.red).frame(width: 150)
            .accessibilityLabel("Microphone level")
    }
}

private struct OverlayView: View {
    let model: OverlayModel
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let notice = model.notice {
                    Image(systemName: "text.bubble")
                    Text(notice).font(.callout).fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.updatesFrequently)
                } else if model.state == .recording {
                    Image(systemName: "mic.fill").foregroundStyle(.red)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(model.locked ? "Recording locked · Tap to stop" : "Recording · Esc to cancel").font(.callout.weight(.medium))
                        LevelMeterView(model: model)
                    }
                } else if case .error = model.state {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(model.state.label).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Button { model.dismiss?() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss error")
                } else {
                    ProgressView().controlSize(.small)
                    Text(model.state.label).font(.callout)
                }
            }
            if let notice = model.transcriptionNotice, model.state != .idle {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.updatesFrequently)
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24))
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
