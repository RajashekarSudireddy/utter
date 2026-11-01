import AppKit
import AVFoundation
import Observation

@MainActor @Observable final class PermissionManager {
    private(set) var microphone = false
    private(set) var accessibility = false
    private(set) var inputMonitoring = false
    private(set) var tapAvailable = false
    var onRefresh: (() -> Bool)?
    var onMicrophoneRequestCompleted: (() -> Void)?
    private var timer: Timer?
    var ready: Bool { microphone && accessibility && inputMonitoring && tapAvailable }

    func start() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
    func refresh() {
        microphone = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibility = AXIsProcessTrusted()
        inputMonitoring = CGPreflightListenEventAccess()
        tapAvailable = onRefresh?() ?? false
    }
    func requestMicrophone() {
        Task { _ = await AVCaptureDevice.requestAccess(for: .audio); refresh(); onMicrophoneRequestCompleted?() }
    }
    func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
        refresh()
    }
    func requestInputMonitoring() { _ = CGRequestListenEventAccess(); refresh() }
    func openPane(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }
}
