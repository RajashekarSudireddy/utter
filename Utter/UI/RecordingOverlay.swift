import AppKit
import SwiftUI
import Observation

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
    private let panel: NSPanel
    private var noticeTask: Task<Void, Never>?
    private var suspended = false
    init() {
        panel = OverlayPanel(contentRect: .init(x: 0, y: 0, width: 460, height: 150),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.isOpaque = false; panel.backgroundColor = .clear
        panel.hasShadow = false; panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: OverlayView(model: model))
    }
    func show(_ state: DictationPipeline.State) {
        guard !suspended else { return }
        noticeTask?.cancel(); noticeTask = nil
        model.notice = nil
        model.state = state
        if state == .recording { model.transcriptionNotice = nil }
        if state == .idle { panel.orderOut(nil); return }
        presentPanel()
    }
    func showNotice(_ message: String, duration: Duration? = nil) {
        guard !suspended else { return }
        noticeTask?.cancel()
        model.notice = message
        presentPanel()
        noticeTask = Task { [weak self] in
            do { try await Task.sleep(for: duration ?? Self.noticeDuration) } catch { return }
            self?.model.notice = nil
            self?.panel.orderOut(nil)
        }
    }
    func suspend() {
        suspended = true
        noticeTask?.cancel(); noticeTask = nil
        panel.orderOut(nil)
    }
    func resume() { suspended = false }
    private func presentPanel() {
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        if let frame = screen?.visibleFrame {
            panel.setFrameOrigin(.init(x: frame.midX - panel.frame.width / 2, y: frame.minY + 28))
        }
        panel.orderFrontRegardless()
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
                    ProgressView(value: Double(model.level)).tint(.red).frame(width: 150)
                        .accessibilityLabel("Microphone level")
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
